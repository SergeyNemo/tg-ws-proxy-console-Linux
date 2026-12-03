#!/usr/bin/env bash
# start-proxy.sh — запуск zapret и прокси без systemd.
#
#   sudo ./start-proxy.sh          # zapret + прокси (zapret гасится при выходе)
#   ./start-proxy.sh --no-zapret   # только прокси (zapret уже запущен)
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"

export PYTHONPATH="$HERE${PYTHONPATH:+:$PYTHONPATH}"
export PYTHONUNBUFFERED=1

PY="${PYTHON:-}"
NO_ZAPRET=0
ZPID=""
STARTED_ZAPRET=0

if [ -z "$PY" ]; then
    if [ -x "$HERE/venv/bin/python3" ]; then
        PY="$HERE/venv/bin/python3"
    else
        PY="python3"
    fi
fi

for arg in "$@"; do
    case "$arg" in
        --no-zapret) NO_ZAPRET=1 ;;
        -h|--help)
            sed -n '2,5p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) echo "[!] неизвестный аргумент: $arg" >&2; exit 2 ;;
    esac
done

[ -f "config/config.json" ] || { echo "[!] нет config/config.json"; exit 1; }
command -v "$PY" >/dev/null 2>&1 || { echo "[!] $PY не найден"; exit 1; }

cleanup() {
    if [ "$STARTED_ZAPRET" -eq 1 ] && [ -n "$ZPID" ] \
            && kill -0 "$ZPID" 2>/dev/null; then
        echo "[i] останавливаю zapret (PID $ZPID)"
        kill "$ZPID" 2>/dev/null || true
        wait "$ZPID" 2>/dev/null || true
    fi
    if [ "$STARTED_ZAPRET" -eq 1 ] && [ "$(id -u)" -eq 0 ]; then
        ./zapret/nfqws-run.sh --stop >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [ "$NO_ZAPRET" -eq 0 ]; then
    if [ ! -f "zapret/nfqws-run.sh" ]; then
        echo "[!] zapret/nfqws-run.sh не найден — стартую без zapret"
    elif [ ! -x "zapret/bin/nfqws" ]; then
        echo "[!] nfqws не собран — стартую без zapret (sudo ./install.sh)"
    elif [ "$(id -u)" -ne 0 ]; then
        echo "[!] для zapret нужен root: sudo ./start-proxy.sh"
        echo "    (или только прокси: ./start-proxy.sh --no-zapret)"
        exit 1
    else
        mkdir -p logs
        echo "[+] старт zapret..."

        if [ -f "zapret/autohunt.sh" ]; then
            if bash zapret/autohunt.sh --verify >/tmp/tgws-verify.log 2>&1; then
                echo "[+] стратегия актуальна (см. logs/autohunt.log)"
            else
                echo "[!] стратегия устарела — подбираю заново..."
                if bash zapret/autohunt.sh; then
                    echo "[+] стратегия подобрана заново (logs/autohunt.log)"
                else
                    echo "[!] подобрать не удалось — стартую с прежней стратегией"
                fi
            fi
        fi

        bash ./zapret/nfqws-run.sh >logs/zapret.log 2>&1 &
        ZPID=$!
        STARTED_ZAPRET=1
        sleep 2
        if ! kill -0 "$ZPID" 2>/dev/null; then
            echo "[!] zapret не запустился:"
            tail -n 20 logs/zapret.log | sed 's/^/    /'
            ZPID=""
        elif ! nft list table inet TGSWS >/dev/null 2>&1; then
            echo "[!] nfqws работает, но правила NFQUEUE не созданы — см. logs/zapret.log"
        else
            echo "[+] zapret запущен (PID $ZPID), правила NFQUEUE на месте"
        fi
    fi
fi

echo
"$PY" main.py
