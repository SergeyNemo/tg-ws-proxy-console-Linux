#!/usr/bin/env bash
# install.sh — установка tg-ws-proxy.
#
#   sudo ./install.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

TARGET_DIR="${TARGET_DIR:-/opt/tg-ws-proxy}"
ZAPRET_VERSION="${ZAPRET_VERSION:-v72.13}"
ZAPRET_URL="https://github.com/bol-van/zapret/archive/refs/tags/${ZAPRET_VERSION}.tar.gz"

info() { echo -e "\033[1;32m[+]\033[0m $*"; }
warn() { echo -e "\033[1;33m[!]\033[0m $*"; }
die()  { echo -e "\033[1;31m[x]\033[0m $*" >&2; exit 1; }

confirm() {
    local prompt="$1" default="${2:-n}" ans
    if [ ! -t 0 ]; then
        case "$default" in y|Y) return 0 ;; *) return 1 ;; esac
    fi
    case "$default" in
        y|Y) prompt="$prompt [Y/n]: " ;;
        *)   prompt="$prompt [y/N]: " ;;
    esac
    printf "  %s" "$prompt"
    read -r ans || ans=""
    ans="${ans:-$default}"
    case "$ans" in y|Y|yes|YES|да|ДА|Д) return 0 ;; *) return 1 ;; esac
}

[ "$(id -u)" -eq 0 ] || die "запустите через sudo:  sudo ./install.sh"
case "$TARGET_DIR" in
    /*) ;;
    *) die "TARGET_DIR должен быть абсолютным путём: $TARGET_DIR" ;;
esac

PROCS=()
while IFS= read -r line; do
    [ -n "$line" ] && PROCS+=("$line")
done < <(pgrep -a -f "nfqws|$TARGET_DIR/main.py" 2>/dev/null \
         | grep -v -e "install.sh" -e "pgrep" || true)

SERVICES=()
for svc in zapret tg-ws-proxy; do
    systemctl is-active --quiet "$svc" 2>/dev/null && SERVICES+=("$svc")
done

if [ "${#SERVICES[@]}" -gt 0 ] || [ "${#PROCS[@]}" -gt 0 ]; then
    echo
    warn "Уже запущено:"
    for svc in "${SERVICES[@]}"; do echo "    сервис:  $svc"; done
    for p in "${PROCS[@]}"; do echo "    процесс: $p"; done
    confirm "Остановить и продолжить установку?" n || die "установка отменена"
    if [ "${#SERVICES[@]}" -gt 0 ]; then
        systemctl stop "${SERVICES[@]}" 2>/dev/null || true
        info "сервисы остановлены: ${SERVICES[*]}"
    fi
    if [ "${#PROCS[@]}" -gt 0 ]; then
        for p in "${PROCS[@]}"; do kill "${p%% *}" 2>/dev/null || true; done
        sleep 1
        for p in "${PROCS[@]}"; do kill -9 "${p%% *}" 2>/dev/null || true; done
        info "процессы остановлены"
    fi
    nft delete table inet TGSWS 2>/dev/null || true
fi

PREV_CFG="/tmp/tgws-prev-config.json"
if [ "$HERE" != "$TARGET_DIR" ] && [ -d "$TARGET_DIR" ] && [ -n "$(ls -A "$TARGET_DIR" 2>/dev/null)" ]; then
    echo
    warn "Папка $TARGET_DIR уже существует и не пуста:"
    du -sh "$TARGET_DIR" 2>/dev/null | sed 's/^/    /'
    ls -1 "$TARGET_DIR" 2>/dev/null | head -n 12 | sed 's/^/    /'
    confirm "Удалить её содержимое и установить заново?" n \
        || die "установка отменена: $TARGET_DIR не тронут"
    [ -f "$TARGET_DIR/config/config.json" ] && cp -a "$TARGET_DIR/config/config.json" "$PREV_CFG"
    info "чищу $TARGET_DIR"
    find "$TARGET_DIR" -mindepth 1 -delete 2>/dev/null || die "не удалось очистить $TARGET_DIR"
fi

if [ "$HERE" != "$TARGET_DIR" ]; then
    info "Копирую проект в $TARGET_DIR"
    mkdir -p "$TARGET_DIR"
    if command -v rsync >/dev/null 2>&1; then
        rsync -a "$HERE"/ "$TARGET_DIR"/
    else
        cp -a "$HERE"/. "$TARGET_DIR"/
    fi
    chmod +x "$TARGET_DIR/install.sh" "$TARGET_DIR/start-proxy.sh" \
        "$TARGET_DIR/zapret/nfqws-run.sh" "$TARGET_DIR/zapret/autohunt.sh" 2>/dev/null || true
    exec "$TARGET_DIR/install.sh" "$@"
fi

cd "$HERE"
chmod 755 "$HERE"
chmod -R a+rX "$HERE/zapret" 2>/dev/null || true
chmod +x "$HERE/install.sh" "$HERE/start-proxy.sh" \
    "$HERE/zapret/nfqws-run.sh" "$HERE/zapret/autohunt.sh" 2>/dev/null || true

command -v apt-get >/dev/null 2>&1 || die "нужен Debian/Ubuntu (apt-get не найден)"
info "Система: $(. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME" || echo unknown)"

info "Ставлю системные пакеты..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends \
    python3 python3-venv python3-pip \
    nftables \
    libnetfilter-queue1 libnfnetlink0 libmnl0 \
    build-essential libnetfilter-queue-dev libnfnetlink-dev libmnl-dev \
    libcap-dev zlib1g-dev \
    curl ca-certificates tar >/dev/null

NFQWS="$HERE/zapret/bin/nfqws"
mkdir -p "$HERE/zapret/bin"

if [ -x "$NFQWS" ]; then
    info "nfqws уже собран: $NFQWS"
else
    info "Собираю nfqws из bol-van/zapret $ZAPRET_VERSION..."
    TMP="$(mktemp -d)"
    trap 'rm -rf "$TMP"' EXIT

    curl -fsSL "$ZAPRET_URL" -o "$TMP/zapret.tar.gz" \
        || die "не удалось скачать zapret (проверьте интернет/прокси)"
    tar -xzf "$TMP/zapret.tar.gz" -C "$TMP"
    SRC="$(find "$TMP" -maxdepth 1 -type d -name 'zapret-*' | head -n1)"
    [ -n "$SRC" ] || die "не удалось распаковать архив zapret"

    make -C "$SRC/nfq" -j"$(nproc)" >/dev/null 2>&1 \
        || die "ошибка сборки nfqws (см. вывод: make -C $SRC/nfq)"
    [ -x "$SRC/nfq/nfqws" ] || die "nfqws не собрался"
    install -m 0755 "$SRC/nfq/nfqws" "$NFQWS"

    if [ -d "$SRC/files/fake" ]; then
        cp -n "$SRC/files/fake/"*.bin "$HERE/zapret/bin/" 2>/dev/null || true
    fi
    info "nfqws установлен: $NFQWS"
fi

if [ ! -x "$HERE/venv/bin/python3" ]; then
    info "Создаю venv..."
    python3 -m venv "$HERE/venv"
fi
info "Ставлю Python-зависимости..."
"$HERE/venv/bin/pip" install -q --upgrade pip
"$HERE/venv/bin/pip" install -q -r "$HERE/requirements.txt"

DEFAULT_IP="$(python3 - <<'PY'
import socket
try:
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(0.5)
    s.connect(("8.8.8.8", 80)); print(s.getsockname()[0])
except Exception:
    print("127.0.0.1")
PY
)"

if [ -f "$PREV_CFG" ]; then
    mapfile -t PREV < <(python3 - "$PREV_CFG" <<'PY'
import json, sys
try:
    c = json.load(open(sys.argv[1], encoding='utf-8'))
except Exception:
    c = {}
print(c.get('host', '') or '-')
print(c.get('port', '') or '-')
print(c.get('username', '') or '-')
print(c.get('password', '') or '-')
PY
)
    case "${PREV[0]:--}" in ''|auto|127.0.0.1|::1|localhost|-) ;; *) DEFAULT_IP="${PREV[0]}" ;; esac
fi

DEF_PORT="${PORT:-${PREV[1]:-}}"
DEF_USER="${USERNAME:-${PREV[2]:-}}"
DEF_PASS="${PASSWORD:-${PREV[3]:-}}"
case "$DEF_PORT" in ''|-) DEF_PORT=1080 ;; esac
case "$DEF_USER" in ''|-) DEF_USER=username ;; esac
case "$DEF_PASS" in ''|-) DEF_PASS=userpassword ;; esac
ASK_IP="${IP:-$DEFAULT_IP}"
ASK_PORT="$DEF_PORT"
ASK_USER="$DEF_USER"
ASK_PASS="$DEF_PASS"

if [ -t 0 ]; then
    echo
    info "Настройка подключения (Enter — значение по умолчанию)"
    while :; do
        printf "  IP для прокси [%s]: " "$DEFAULT_IP"
        read -r ans || ans=""
        ans="${ans:-$DEFAULT_IP}"
        if python3 -c 'import ipaddress,sys; ipaddress.ip_address(sys.argv[1])' "$ans" 2>/dev/null; then
            ASK_IP="$ans"; break
        fi
        warn "это не IP-адрес, попробуйте снова"
    done
    while :; do
        printf "  Порт [%s]: " "$DEF_PORT"
        read -r ans || ans=""
        ans="${ans:-$DEF_PORT}"
        if [ "$ans" -ge 1 ] 2>/dev/null && [ "$ans" -le 65535 ] 2>/dev/null; then
            ASK_PORT="$ans"; break
        fi
        warn "порт должен быть числом 1..65535"
    done
    printf "  Логин [%s]: " "$DEF_USER"
    read -r ans || ans=""
    ASK_USER="${ans:-$DEF_USER}"
    printf "  Пароль [%s]: " "$DEF_PASS"
    read -r ans || ans=""
    ASK_PASS="${ans:-$DEF_PASS}"
else
    warn "нет терминала — беру значения по умолчанию: $ASK_IP:$ASK_PORT, логин $ASK_USER"
fi

if [ ! -f "$HERE/config/config.json" ]; then
    cp "$HERE/config/config.example.json" "$HERE/config/config.json"
    info "Создан config/config.json"
else
    info "config/config.json уже есть — обновляю адрес и доступ"
fi
python3 - "$HERE/config/config.json" "$ASK_IP" "$ASK_PORT" "$ASK_USER" "$ASK_PASS" <<'PY'
import json, sys
path, host, port, user, password = sys.argv[1:6]
with open(path, encoding='utf-8') as f:
    cfg = json.load(f)
cfg['host'] = host
cfg['port'] = int(port)
cfg['username'] = user
cfg['password'] = password
with open(path, 'w', encoding='utf-8') as f:
    json.dump(cfg, f, indent=2, ensure_ascii=False)
    f.write('\n')
PY
rm -f "$PREV_CFG"
chmod 600 "$HERE/config/config.json"
mkdir -p "$HERE/logs"

if command -v systemctl >/dev/null 2>&1; then
    info "Ставлю systemd-сервисы..."
    sed "s#/opt/tg-ws-proxy#$HERE#g" "$HERE/deploy/zapret.service" \
        > /etc/systemd/system/zapret.service
    sed "s#/opt/tg-ws-proxy#$HERE#g" "$HERE/deploy/tg-ws-proxy.service" \
        > /etc/systemd/system/tg-ws-proxy.service
    systemctl daemon-reload
    info "Сервисы установлены"
else
    warn "systemd не найден — запускайте вручную: sudo ./start-proxy.sh"
fi

echo
STRATEGY_STATE="ok"
STRATEGY_MSG=""
STRATEGY_NAME=""
if ! tr -d '\r' < "$HERE/zapret/strategy.conf" 2>/dev/null \
        | grep -v -e '^#' -e '^$' >/dev/null; then
    info "Стратегии ещё нет — подбираю под провайдера (может занять ~1 минуту)..."
    if ./zapret/autohunt.sh; then
        STRATEGY_MSG="$(cat "$HERE/zapret/.autohunt-result" 2>/dev/null || true)"
    else
        STRATEGY_STATE="failed"
    fi
else
    info "Стратегия уже есть — проверяю, что она работает..."
    VERIFY_OK=1
    ./zapret/autohunt.sh --verify 2>&1 | tee /tmp/tgws-verify.log || VERIFY_OK=0
    VERIFY_PLAIN="$(sed 's/\x1b\[[0-9;]*m//g' /tmp/tgws-verify.log)"
    STRATEGY_NAME="$(printf '%s\n' "$VERIFY_PLAIN" \
        | sed -n 's/^\[+\] стратегия: //p' | head -1)"
    if [ "$VERIFY_OK" -eq 1 ]; then
        if printf '%s\n' "$VERIFY_PLAIN" | grep -q 'стратегия не требуется'; then
            STRATEGY_MSG="не требуется (WS открыт без zapret)"
        else
            STRATEGY_MSG="$(printf '%s\n' "$VERIFY_PLAIN" \
                | grep -oE 'работает \(WS [0-9]+/[0-9]+\)' | tail -1)"
            [ -n "$STRATEGY_MSG" ] || STRATEGY_MSG="работает"
        fi
    else
        STRATEGY_STATE="recheck"
    fi
fi

if command -v systemctl >/dev/null 2>&1; then
    NEED_START=0
    systemctl is-active --quiet zapret 2>/dev/null || NEED_START=1
    systemctl is-active --quiet tg-ws-proxy 2>/dev/null || NEED_START=1
    if [ "$NEED_START" -eq 1 ]; then
        echo
        info "Запускаю сервисы..."
        systemctl enable --now zapret tg-ws-proxy >/dev/null 2>&1 || true
        sleep 4
    fi
fi

echo
if ./zapret/nfqws-run.sh --test >/tmp/tgws-selftest.log 2>&1; then
    info "Самопроверка пройдена (правила nftables и стратегия корректны)"
else
    warn "Самопроверка не прошла:"
    sed 's/^/    /' /tmp/tgws-selftest.log | tail -20
fi

if [ "$STRATEGY_STATE" = "recheck" ]; then
    info "Проверяю работу прокси через zapret..."
    sleep 3
    CF_OK="$(grep -o 'cf=[0-9]*' "$HERE/logs/proxy.log" 2>/dev/null | tail -1 | cut -d= -f2)"
    CF_OK="${CF_OK:-0}"
    if [ "$CF_OK" -gt 0 ]; then
        STRATEGY_STATE="ok"
        STRATEGY_MSG="работает (прокси ходит через CF, cf=$CF_OK)"
    else
        STRATEGY_STATE="failed"
        STRATEGY_MSG="прокси не ходит через CF — см. $HERE/logs/proxy.log"
    fi
fi

echo
info "Установка завершена."
echo
echo "  Каталог:       $HERE"
echo "  Адрес прокси:  $ASK_IP:$ASK_PORT"
echo "  Логин/пароль:  $ASK_USER / $ASK_PASS"
echo "                 (меняются в $HERE/config/config.json)"

case "$STRATEGY_STATE" in
    ok)
        if [ -n "$STRATEGY_NAME" ]; then
            echo "  Стратегия:     $STRATEGY_NAME"
            echo "                 $STRATEGY_MSG"
        else
            echo "  Стратегия:     ${STRATEGY_MSG:-см. $HERE/zapret/strategy.conf}"
        fi
        ;;
    *)
        echo "  Стратегия:     ${STRATEGY_MSG:-не работает}"
        echo "                 Точный подбор: blockcheck.sh из bol-van/zapret,"
        echo "                 затем: sudo $HERE/zapret/autohunt.sh --apply N"
        ;;
esac

if command -v systemctl >/dev/null 2>&1; then
    ZAP_STATE="$(systemctl is-active zapret 2>/dev/null)"
    PX_STATE="$(systemctl is-active tg-ws-proxy 2>/dev/null)"
    if [ "$ZAP_STATE" = "active" ] && [ "$PX_STATE" = "active" ]; then
        echo "  Сервисы:       zapret + tg-ws-proxy — active"
    else
        echo "  Сервисы:       zapret=$ZAP_STATE, tg-ws-proxy=$PX_STATE"
        echo "                 журнал: journalctl -u zapret -n 20 / -u tg-ws-proxy -n 20"
    fi
fi

echo
echo "  Запуск вручную:   cd $HERE && sudo ./start-proxy.sh"
echo "  Статус:           systemctl status zapret tg-ws-proxy"
echo "  Логи прокси:      journalctl -u tg-ws-proxy -f"
echo "  Логи zapret:      journalctl -u zapret -f"
echo "  Проверка zapret:  sudo $HERE/zapret/nfqws-run.sh --test"
echo "  Показать стратегию: sudo $HERE/zapret/autohunt.sh --verify"
echo "  Подбор стратегии: sudo $HERE/zapret/autohunt.sh"
echo
