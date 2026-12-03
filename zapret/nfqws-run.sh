#!/usr/bin/env bash
# nfqws-run.sh — запуск zapret.
#
#   sudo ./nfqws-run.sh          запустить
#   sudo ./nfqws-run.sh --test   проверить
#   sudo ./nfqws-run.sh --stop   остановить
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN_DIR="$HERE/bin"
LIST_DIR="$HERE/lists"
STRATEGY="$HERE/strategy.conf"

QUEUE_NUM="${QUEUE_NUM:-200}"
TABLE="TGSWS"
DESYNC_MARK="0x40000000"
PORTS_TCP="80,443"

die() { echo "[!] $*" >&2; exit 1; }
need_root() { [ "$(id -u)" -eq 0 ] || die "нужен root (sudo)"; }

find_nfqws() {
    if [ -x "$BIN_DIR/nfqws" ]; then
        echo "$BIN_DIR/nfqws"
    elif command -v nfqws >/dev/null 2>&1; then
        command -v nfqws
    else
        return 1
    fi
}

ensure_readable() {
    [ "$(id -u)" -eq 0 ] || return 0
    chmod -R a+rX "$BIN_DIR" "$LIST_DIR" 2>/dev/null || true
}

check_strategy_files() {
    local f
    for f in "$STRATEGY" "$LIST_DIR"/* "$BIN_DIR"/*; do
        [ -e "$f" ] || continue
        setpriv --reuid=2147483647 --regid=2147483647 --clear-groups \
            test -r "$f" 2>/dev/null || { echo "$f"; return 1; }
    done
    return 0
}

nft_ruleset() {
    cat <<EOF
table inet $TABLE {
    chain post {
        type filter hook postrouting priority 99; policy accept;
        meta mark and $DESYNC_MARK != 0 return
        oifname "lo" return
        tcp dport { $PORTS_TCP } ct original packets 1-6 queue num $QUEUE_NUM bypass
    }
}
EOF
}

nft_close() { nft delete table inet "$TABLE" 2>/dev/null || true; }
nft_open() { nft_close; nft_ruleset | nft -f - || die "не удалось применить правила nftables"; }

build_args() {
    [ -f "$STRATEGY" ] || die "нет файла стратегии: $STRATEGY"

    ARGS=(--qnum="$QUEUE_NUM")
    local line
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        case "$line" in
            ''|'#'*) continue ;;
        esac
        line="${line//\{BIN\}/$BIN_DIR}"
        line="${line//\{LISTS\}/$LIST_DIR}"
        ARGS+=("$line")
    done < "$STRATEGY"

    [ "${#ARGS[@]}" -gt 1 ] || die "strategy.conf пуст: $STRATEGY"
}

print_args() { printf 'nfqws'; printf ' %q' "${ARGS[@]}"; echo; }

case "${1:-run}" in
    --test)
        build_args
        echo "[i] очередь: $QUEUE_NUM, tcp: $PORTS_TCP"
        echo "[i] аргументы nfqws:"
        print_args
        echo

        if ! command -v nft >/dev/null 2>&1; then
            die "nft не установлен: sudo apt install nftables"
        fi
        if [ "$(id -u)" -eq 0 ]; then
            nft_ruleset | nft -c -f - \
                && echo "[+] правила nftables корректны" \
                || die "правила nftables не прошли проверку"
        else
            echo "[!] без root правила nftables не проверяются"
        fi
        echo

        if NFQWS="$(find_nfqws)"; then
            ensure_readable
            "$NFQWS" --dry-run "${ARGS[@]}" \
                && echo "[+] стратегия корректна" \
                || die "nfqws отклонил стратегию"

            if [ "$(id -u)" -eq 0 ] && command -v setpriv >/dev/null 2>&1; then
                if ! bad="$(check_strategy_files)"; then
                    echo
                    echo "[!] файлы стратегии недоступны nfqws:"
                    printf '    %s\n' $bad
                    exit 1
                fi
                echo "[+] файлы стратегии читаются nfqws"
            fi
        else
            die "nfqws не найден: соберите его через sudo ./install.sh"
        fi
        exit 0
        ;;

    --stop)
        need_root
        nft_close
        pkill -f "nfqws.*--qnum=$QUEUE_NUM" 2>/dev/null || true
        echo "[i] zapret остановлен, правила сняты"
        exit 0
        ;;

    run)
        need_root
        NFQWS="$(find_nfqws)" || die "nfqws не найден: соберите его через sudo ./install.sh"
        build_args
        ensure_readable
        if ! bad="$(check_strategy_files)"; then
            die "файлы недоступны nfqws: $(echo $bad | head -c 200)"
        fi
        nft_open
        echo "[+] NFQUEUE $QUEUE_NUM открыта, запускаю nfqws"
        exec "$NFQWS" "${ARGS[@]}"
        ;;

    *)
        die "неизвестный аргумент: $1 (run|--test|--stop)"
        ;;
esac
