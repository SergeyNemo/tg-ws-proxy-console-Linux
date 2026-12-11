#!/usr/bin/env bash
# autohunt.sh — подбор стратегии zapret под провайдера.
#
#   sudo ./autohunt.sh            подобрать и записать в strategy.conf
#   sudo ./autohunt.sh --verify   проверить текущую стратегию (ничего не пишет)
#   sudo ./autohunt.sh --apply N  применить вариант N без проверки
#   sudo ./autohunt.sh --dry-run  показать варианты
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN_DIR="$HERE/bin"
LIST_DIR="$HERE/lists"
STRATEGY="$HERE/strategy.conf"
RESULT="$HERE/.autohunt-result"
LOG="$HERE/../logs/autohunt.log"
WSCHECK="$HERE/wscheck.py"

QUEUE_NUM="${QUEUE_NUM:-200}"
TABLE="TGSWS"
DESYNC_MARK="0x40000000"
ATTEMPTS="${ATTEMPTS:-3}"

MODE="hunt"
APPLY=""
case "${1:-}" in
    --verify)  MODE="verify" ;;
    --dry-run) MODE="dry" ;;
    --apply)   MODE="apply"; APPLY="${2:-}"
               [ -n "$APPLY" ] || { echo "[x] --apply требует номер варианта" >&2; exit 1; } ;;
    "")        ;;
    *)         echo "[x] неизвестный аргумент: $1 (--verify | --apply N | --dry-run)" >&2; exit 1 ;;
esac

info() { echo -e "\033[1;32m[+]\033[0m $*"; }
warn() { echo -e "\033[1;33m[!]\033[0m $*"; }
die()  { echo -e "\033[1;31m[x]\033[0m $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "запустите через sudo:  sudo ./autohunt.sh"
[ -x "$BIN_DIR/nfqws" ] || die "nfqws не найден: соберите его через sudo ./install.sh"
[ -f "$WSCHECK" ] || die "нет $WSCHECK"
[ -f "$BIN_DIR/tls_clienthello_www_google_com.bin" ] || die "нет tls_clienthello_www_google_com.bin"

NFQWS="$BIN_DIR/nfqws"
FAKE_TLS="$BIN_DIR/tls_clienthello_www_google_com.bin"
chmod -R a+rX "$BIN_DIR" "$LIST_DIR" 2>/dev/null || true

mkdir -p "$(dirname "$LOG")"
exec > >(tee -a "$LOG") 2>&1

ZAPRET_WAS_ACTIVE=0
systemctl is-active --quiet zapret 2>/dev/null && ZAPRET_WAS_ACTIVE=1
FOREIGN_NFQWS=0
if [ "$ZAPRET_WAS_ACTIVE" -eq 0 ] && pgrep -f "nfqws.*--qnum=$QUEUE_NUM" >/dev/null 2>&1; then
    FOREIGN_NFQWS=1
fi
STOPPED_SERVICE=0
NFT_TOUCHED=0

cleanup() {
    if [ "$NFT_TOUCHED" -eq 1 ]; then
        nft delete table inet "$TABLE" 2>/dev/null || true
    fi
    if [ "$ZAPRET_WAS_ACTIVE" -eq 1 ]; then
        systemctl start zapret 2>/dev/null || true
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

CF_NETS="173.245.48.0/20 103.21.244.0/22 103.22.200.0/22 103.31.4.0/22
141.101.64.0/18 108.162.192.0/18 190.93.240.0/20 188.114.96.0/20
197.234.240.0/22 198.41.128.0/17 162.158.0.0/15 104.16.0.0/13
104.24.0.0/14 172.64.0.0/13 131.0.72.0/22"

is_cf_ip() {
    python3 - "$1" $CF_NETS <<'PY'
import ipaddress, sys
ip = ipaddress.ip_address(sys.argv[1])
sys.exit(0 if any(ip in ipaddress.ip_network(n) for n in sys.argv[2:]) else 1)
PY
}

TARGET=""
TARGET_HOST=""
TARGET_IP=""
while IFS= read -r base; do
    base="${base%$'\r'}"
    case "$base" in ''|\#*) continue ;; esac
    host="kws2.$base"
    ip="$(getent ahostsv4 "$host" 2>/dev/null | awk '{print $1; exit}')"
    [ -n "$ip" ] || continue
    is_cf_ip "$ip" || continue
    TARGET="$base" TARGET_HOST="$host" TARGET_IP="$ip"
    break
done < "$LIST_DIR/list-telegram.txt"

[ -n "$TARGET" ] || { warn "ни один CF-домен из list-telegram.txt не резолвится — автоподбор невозможен"; exit 2; }

nft_close() { nft delete table inet "$TABLE" 2>/dev/null || true; }

nft_open() {
    nft_close
    NFT_TOUCHED=1
    nft -f - 2>/dev/null <<EOF
table inet $TABLE {
    chain post {
        type filter hook postrouting priority 99; policy accept;
        meta mark and $DESYNC_MARK != 0 return
        oifname "lo" return
        tcp dport { 80, 443 } ct original packets 1-6 queue num $QUEUE_NUM bypass
    }
}
EOF
}

stop_nfqws() {
    if systemctl is-active --quiet zapret 2>/dev/null; then
        systemctl stop zapret 2>/dev/null || true
        STOPPED_SERVICE=1
    fi
    if [ "$FOREIGN_NFQWS" -eq 1 ]; then
        pkill -f "nfqws.*--qnum=$QUEUE_NUM" 2>/dev/null || true
        sleep 0.4
    fi
    nft_close
    NFT_TOUCHED=1
}

count_ws() {
    local n ws=0
    for n in $(seq 1 "$ATTEMPTS"); do
        python3 "$WSCHECK" "$TARGET_HOST" 1 >/dev/null 2>&1 && ws=$((ws + 1))
        sleep 0.2
    done
    echo "$ws"
}

run_variant() {
    local params=("$@") pid ws
    nft_open || { echo 0; return; }
    "$NFQWS" --qnum="$QUEUE_NUM" "${params[@]}" >/dev/null 2>&1 &
    pid=$!
    sleep 2
    if kill -0 "$pid" 2>/dev/null; then
        ws="$(count_ws)"
    else
        ws=0
    fi
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    nft_close
    echo "$ws"
}

strategy_args() {
    tr -d '\r' < "$STRATEGY" \
        | grep -v -e '^#' -e '^$' \
        | sed "s#{BIN}#$BIN_DIR#g; s#{LISTS}#$LIST_DIR#g"
}

write_result() { printf '%s\n' "$1" > "$RESULT" 2>/dev/null || true; }

variant_lines() {
    local common="--filter-tcp=80,443
--hostlist=$LIST_DIR/list-telegram.txt
--ip-id=zero"
    local fake_split="--dpi-desync=fake,multisplit
--dpi-desync-split-seqovl=681
--dpi-desync-split-pos=1
--dpi-desync-repeats=8
--dpi-desync-split-seqovl-pattern=$FAKE_TLS"
    case "$1" in
        1) printf '%s\n%s\n--dpi-desync-fooling=badseq\n--dpi-desync-badseq-increment=10000000\n--dpi-desync-fake-tls-mod=rnd,dupsid,sni=www.google.com\n' \
               "$common" "$fake_split" ;;
        2) printf '%s\n%s\n--dpi-desync-fooling=badseq\n--dpi-desync-badseq-increment=10000000\n--dpi-desync-fake-tls=%s\n' \
               "$common" "$fake_split" "$FAKE_TLS" ;;
        3) printf '%s\n%s\n--dpi-desync-fooling=ts\n--dpi-desync-fake-tls=%s\n' \
               "$common" "$fake_split" "$FAKE_TLS" ;;
        4) printf '%s\n--dpi-desync=multisplit\n--dpi-desync-split-pos=sniext+1\n--dpi-desync-fooling=badseq\n--dpi-desync-badseq-increment=10000000\n--dpi-desync-repeats=6\n' \
               "$common" ;;
        5) printf '%s\n--dpi-desync=disorder2\n--dpi-desync-split-pos=1\n--dpi-desync-fooling=badseq\n--dpi-desync-badseq-increment=10000000\n--dpi-desync-repeats=6\n' \
               "$common" ;;
        6) printf '%s\n%s\n--dpi-desync-fooling=md5sig\n--dpi-desync-fake-tls-mod=rnd,dupsid,sni=www.google.com\n' \
               "$common" "$fake_split" ;;
        7) printf '%s\n--dpi-desync=fake,hostfakesplit\n--dpi-desync-hostfakesplit-mod=host=www.google.com,altorder=1\n--dpi-desync-fooling=badseq\n--dpi-desync-badseq-increment=10000000\n--dpi-desync-repeats=6\n' \
               "$common" ;;
    esac
}

VARIANT_NAMES=(
    "fake+multisplit badseq, SNI=www.google.com"
    "fake+multisplit badseq, fake TLS как есть"
    "fake+multisplit fooling=ts"
    "multisplit по SNI, badseq"
    "disorder2, badseq"
    "fake+multisplit fooling=md5sig"
    "hostfakesplit, badseq"
)
VARIANT_COUNT="${#VARIANT_NAMES[@]}"

strategy_norm() {
    tr -d '\r' \
        | grep -v -e '^#' -e '^$' \
        | sed -e 's/[[:space:]]*$//' \
              -e "s#{BIN}#$BIN_DIR#g" \
              -e "s#{LISTS}#$LIST_DIR#g" \
        | sort
}

strategy_variant() {
    local cur i
    cur="$(strategy_args | strategy_norm)"
    for i in $(seq 1 "$VARIANT_COUNT"); do
        if [ "$cur" = "$(variant_lines "$i" | strategy_norm)" ]; then
            echo "$i"
            return 0
        fi
    done
    return 1
}

strategy_title() {
    local id
    if id="$(strategy_variant 2>/dev/null)"; then
        echo "вариант $id — ${VARIANT_NAMES[$((id - 1))]}"
    else
        echo "своя (не совпадает с вариантами autohunt)"
    fi
}

strategy_signature() {
    local args
    args="$(strategy_args)"
    printf 'desync=%s; fooling=%s; repeats=%s; filter-tcp=%s' \
        "$(printf '%s\n' "$args" | sed -n 's/^--dpi-desync=//p' | head -n1)" \
        "$(printf '%s\n' "$args" | sed -n 's/^--dpi-desync-fooling=//p' | head -n1)" \
        "$(printf '%s\n' "$args" | sed -n 's/^--dpi-desync-repeats=//p' | head -n1)" \
        "$(printf '%s\n' "$args" | sed -n 's/^--filter-tcp=//p' | head -n1)"
}

build_strategy() {
    variant_lines "$1" | sed "s#$BIN_DIR#{BIN}#g; s#$LIST_DIR#{LISTS}#g"
}

install_strategy() {
    local new
    new="$(mktemp)"
    build_strategy "$1" > "$new"
    cp -a "$STRATEGY" "$STRATEGY.bak" 2>/dev/null || true
    mv -f "$new" "$STRATEGY"
    chmod 644 "$STRATEGY"
    write_result "применена стратегия $1: ${VARIANT_NAMES[$(($1 - 1))]} (WS $BEST_WS/$ATTEMPTS)"
}

info "цель проверки: $TARGET_HOST ($TARGET_IP), попыток: $ATTEMPTS"
BEST=0 BEST_SCORE=-1 BEST_WS=""

if [ "$MODE" = "verify" ]; then
    info "стратегия: $(strategy_title)"
    info "ключевые параметры: $(strategy_signature)"
    info "полные параметры ($STRATEGY):"
    strategy_args | sed 's/^/    /'
    info "сначала проверяю без zapret, затем с текущей стратегией; рабочая = не менее 2 из $ATTEMPTS"
    stop_nfqws
    before="$(count_ws)"
    if [ "$before" -ge "$ATTEMPTS" ]; then
        info "WS-путь открыт и без zapret ($before/$ATTEMPTS) — стратегия не нужна"
        info "ИТОГ: стратегия не требуется (WS $before/$ATTEMPTS без zapret)"
        exit 0
    fi
    info "без zapret WS: $before/$ATTEMPTS — проверяю текущую стратегию..."
    mapfile -t cur < <(strategy_args)
    after="$(run_variant "${cur[@]}")"
    if [ "$after" -ge 2 ]; then
        info "текущая стратегия работает (WS $after/$ATTEMPTS)"
        info "ИТОГ: стратегия работает (WS $after/$ATTEMPTS)"
        exit 0
    fi
    warn "текущая стратегия не спасает WS ($after/$ATTEMPTS) — нужен подбор"
    warn "ИТОГ: стратегия не работает (WS $after/$ATTEMPTS)"
    exit 1
fi

if [ "$MODE" = "apply" ]; then
    case "$APPLY" in
        ''|*[!0-9]*) die "--apply: нужен номер варианта 1-$VARIANT_COUNT" ;;
    esac
    [ "$APPLY" -ge 1 ] && [ "$APPLY" -le "$VARIANT_COUNT" ] \
        || die "--apply: номер варианта 1-$VARIANT_COUNT"
    BEST="$APPLY" BEST_WS=""
    info "применяю вариант $BEST без проверки"
elif [ "$MODE" = "dry" ]; then
    for v in $(seq 1 "$VARIANT_COUNT"); do
        info "вариант $v — ${VARIANT_NAMES[$((v - 1))]}"
        variant_lines "$v" | sed 's/^/    /'
    done
    info "--dry-run: strategy.conf не изменён"
    exit 0
else
    stop_nfqws
    baseline="$(count_ws)"
    if [ "$baseline" -ge "$ATTEMPTS" ]; then
        info "WS-путь открыт и без zapret ($baseline/$ATTEMPTS) — стратегия не требуется"
        write_result "стратегия не требуется: WS-путь открыт без zapret"
        exit 0
    fi
    info "без zapret: $baseline/$ATTEMPTS — DPI режет, подбираю"

    for v in $(seq 1 "$VARIANT_COUNT"); do
        info "вариант $v — ${VARIANT_NAMES[$((v - 1))]}"
        mapfile -t params < <(variant_lines "$v")
        ws="$(run_variant "${params[@]}")"
        echo "    WS $ws/$ATTEMPTS"
        if [ "$ws" -gt "$BEST_SCORE" ]; then
            BEST="$v" BEST_SCORE="$ws" BEST_WS="$ws"
        fi
        [ "$ws" -ge "$ATTEMPTS" ] && { info "вариант $v работает полностью"; break; }
    done

    if [ "$BEST_SCORE" -le 0 ]; then
        warn "ни один вариант не дал результата ($BEST_SCORE/$ATTEMPTS)."
        warn "Возможные причины: провайдер режет и по IP, либо CF-пул недоступен."
        warn "Точный подбор: blockcheck.sh из bol-van/zapret,"
        warn "затем: sudo ./zapret/autohunt.sh --apply N"
        warn "прежняя стратегия в strategy.conf не изменена."
        write_result "стратегия НЕ подобрана"
        exit 1
    fi
    [ "$BEST_SCORE" -lt "$ATTEMPTS" ] \
        && warn "полного успеха нет, беру лучший частичный: вариант $BEST ($BEST_SCORE/$ATTEMPTS)"
fi

install_strategy "$BEST"
info "применена стратегия $BEST: ${VARIANT_NAMES[$((BEST - 1))]}${BEST_WS:+ (WS $BEST_SCORE/$ATTEMPTS)}"
info "strategy.conf обновлён (старый — strategy.conf.bak)"

if command -v systemctl >/dev/null 2>&1; then
    if [ "$STOPPED_SERVICE" -eq 1 ]; then
        NFT_TOUCHED=0
        systemctl restart zapret 2>/dev/null && info "сервис zapret перезапущен"
        systemctl restart tg-ws-proxy 2>/dev/null && info "сервис tg-ws-proxy перезапущен"
    elif [ "$MODE" = "apply" ]; then
        if systemctl is-active --quiet zapret 2>/dev/null; then
            systemctl restart zapret 2>/dev/null && info "сервис zapret перезапущен"
        fi
        if systemctl is-active --quiet tg-ws-proxy 2>/dev/null; then
            systemctl restart tg-ws-proxy 2>/dev/null && info "сервис tg-ws-proxy перезапущен"
        fi
    fi
fi
