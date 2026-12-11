from __future__ import annotations

import asyncio
import json
import logging
import logging.handlers
import signal
import sys
from pathlib import Path
from typing import Any, Dict, Optional

import proxy.tg_ws_proxy as tg_ws_proxy
from proxy.tg_ws_proxy import DomainCensorFilter

APP_DIR = Path(__file__).resolve().parent
CONFIG_FILE = APP_DIR / "config" / "config.json"
LOGS_DIR = APP_DIR / "logs"
LOG_FILE = LOGS_DIR / "proxy.log"

LOOPBACK_HOSTS = {'127.0.0.1', '::1', 'localhost', 'auto', ''}

DEFAULT_CONFIG = {
    "port": 1080,
    "host": "127.0.0.1",
    "username": "username",
    "password": "userpassword",
    "dc_ip": [
        "4:149.154.167.220"
    ],
    "cfproxy_enabled": True,
    "cfproxy_priority": True,
    "cfproxy_auto_refresh": True,
    "cfproxy_domains": [],
    "cfproxy_sni": "auto",
    "h2_media": True,
    "buf_kb": 256,
    "pool_size": 4,
    "verbose": False,
}


def setup_logging(verbose: bool = False) -> None:
    LOGS_DIR.mkdir(parents=True, exist_ok=True)
    fmt = logging.Formatter('%(asctime)s [%(levelname)s] %(name)s: %(message)s',
                            datefmt='%Y-%m-%d %H:%M:%S')

    proxy_logger = logging.getLogger('tg-ws-proxy')
    proxy_logger.setLevel(logging.DEBUG if verbose else logging.INFO)
    proxy_logger.propagate = False
    for handler in list(proxy_logger.handlers):
        proxy_logger.removeHandler(handler)

    console = logging.StreamHandler(sys.stdout)
    console.setFormatter(fmt)
    console.addFilter(DomainCensorFilter())
    proxy_logger.addHandler(console)

    file_handler = logging.handlers.RotatingFileHandler(
        LOG_FILE, maxBytes=10 * 1024 * 1024, backupCount=3, encoding='utf-8')
    file_handler.setFormatter(fmt)
    file_handler.addFilter(DomainCensorFilter())
    proxy_logger.addHandler(file_handler)

    root = logging.getLogger()
    root.setLevel(logging.INFO if verbose else logging.WARNING)
    for handler in list(root.handlers):
        root.removeHandler(handler)
    root_console = logging.StreamHandler(sys.stderr)
    root_console.setFormatter(fmt)
    root_console.addFilter(DomainCensorFilter())
    root.addHandler(root_console)


def load_config() -> Dict[str, Any]:
    log = logging.getLogger("tg-ws-proxy")
    if not CONFIG_FILE.exists():
        log.error("Config file not found: %s", CONFIG_FILE)
        print(json.dumps(DEFAULT_CONFIG, indent=2))
        sys.exit(1)
    try:
        with open(CONFIG_FILE, encoding='utf-8') as f:
            config = json.load(f)
    except json.JSONDecodeError as exc:
        log.error("Invalid JSON in config: %s", exc)
        sys.exit(1)

    missing = {"port", "host", "username", "password"} - set(config)
    if missing:
        log.error("Missing required config keys in %s: %s", CONFIG_FILE, missing)
        sys.exit(1)
    return config


def _detect_lan_ip() -> Optional[str]:
    import socket
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.settimeout(0.5)
            s.connect(('8.8.8.8', 80))
            ip = s.getsockname()[0]
            if ip and not ip.startswith('0.'):
                return ip
    except OSError:
        pass
    return None


def _resolve_host(host: str, log) -> str:
    if str(host).strip().lower() in ('auto', ''):
        detected = _detect_lan_ip()
        if detected:
            log.info("host=auto -> %s (local network IP)", detected)
            return detected
        log.warning("host=auto: no network interface detected, "
                    "falling back to 127.0.0.1")
        return '127.0.0.1'
    if host in ('127.0.0.1', '::1', 'localhost'):
        return host
    log.warning("Listening on %s — proxy is reachable from the local "
                "network; make sure SOCKS5 auth is enabled", host)
    return host


async def run_proxy(config: Dict[str, Any]) -> None:
    log = logging.getLogger("tg-ws-proxy")

    port = config.get("port", 1080)
    host = config.get("host", "127.0.0.1")
    username = config.get("username", "telegram")
    password = config.get("password", "")
    dc_ip = config.get("dc_ip", [])
    cfproxy_domains = config.get("cfproxy_domains", [])
    buf_kb = config.get("buf_kb", 256)
    pool_size = config.get("pool_size", 4)
    verbose = config.get("verbose", False)

    if not isinstance(dc_ip, list):
        log.error("Invalid config: 'dc_ip' must be a list")
        sys.exit(1)
    if not isinstance(cfproxy_domains, list):
        log.error("Invalid config: 'cfproxy_domains' must be a list")
        sys.exit(1)
    if not isinstance(buf_kb, int):
        log.error("Invalid config: 'buf_kb' must be an integer")
        sys.exit(1)
    if not isinstance(pool_size, int):
        log.error("Invalid config: 'pool_size' must be an integer")
        sys.exit(1)

    cfproxy_domains = [d.strip().lower() for d in cfproxy_domains
                       if isinstance(d, str) and d.strip()]
    cfproxy_sni = config.get("cfproxy_sni", "auto")
    if cfproxy_sni not in ('auto', 'apex', 'sub'):
        log.warning("Invalid cfproxy_sni=%r, falling back to 'auto'", cfproxy_sni)
        cfproxy_sni = 'auto'

    primary_ips = {e.split(':', 1)[1] for e in dc_ip
                   if isinstance(e, str) and ':' in e}
    if len(primary_ips) == 1:
        fill_ip = next(iter(primary_ips))
        present = {e.split(':', 1)[0] for e in dc_ip
                   if isinstance(e, str) and ':' in e}
        for needed_dc in ('1', '2', '3', '4', '5', '203'):
            if needed_dc not in present:
                dc_ip = list(dc_ip) + [f"{needed_dc}:{fill_ip}"]
                log.info("Auto-added DC%s -> %s (single reachable DC address)",
                         needed_dc, fill_ip)

    exposed = str(host).strip().lower() not in LOOPBACK_HOSTS
    host = _resolve_host(str(host), log)
    if exposed and not password:
        log.error("host=%s exposes the proxy to the local network, but "
                  "no password is set. Set 'password' in config/config.json", host)
        sys.exit(1)

    tg_ws_proxy.SOCKS5_USERNAME = username
    tg_ws_proxy.SOCKS5_PASSWORD = password
    tg_ws_proxy.SOCKS5_AUTH_ENABLED = bool(password)
    tg_ws_proxy.CFPROXY_ENABLED = bool(config.get("cfproxy_enabled", False))
    tg_ws_proxy.CFPROXY_PRIORITY = bool(config.get("cfproxy_priority", False))
    tg_ws_proxy.CFPROXY_DOMAINS = cfproxy_domains
    tg_ws_proxy.CFPROXY_CUSTOM_DOMAINS = bool(cfproxy_domains)
    tg_ws_proxy.CFPROXY_AUTO_REFRESH = bool(config.get("cfproxy_auto_refresh", True))
    tg_ws_proxy.CFPROXY_SNI_MODE = cfproxy_sni
    tg_ws_proxy.H2_MEDIA_ENABLED = bool(config.get("h2_media", True))
    tg_ws_proxy.SOCKET_BUFFER_SIZE = max(4, int(buf_kb)) * 1024
    tg_ws_proxy.WS_POOL_SIZE = max(0, int(pool_size))

    try:
        dc_opt = tg_ws_proxy.parse_dc_ip_list(dc_ip)
    except ValueError as exc:
        log.error("Invalid DC IP list: %s", exc)
        sys.exit(1)

    try:
        log.info("Starting TG WS Proxy on %s:%s", host, port)
        if password:
            log.info("Authentication enabled (username: %s)", username)
            if password == DEFAULT_CONFIG["password"]:
                log.warning("[!] Default password in use - change it in config/config.json")
        else:
            log.warning("[!] No password: proxy is reachable without authentication")

        if dc_ip:
            log.info("DC addresses: %d DataCenters configured", len(dc_opt))
        if tg_ws_proxy.CFPROXY_ENABLED:
            order = "CF-first" if tg_ws_proxy.CFPROXY_PRIORITY else "direct-first"
            if tg_ws_proxy.CFPROXY_CUSTOM_DOMAINS:
                mode = "custom-domains"
            elif tg_ws_proxy.CFPROXY_AUTO_REFRESH:
                mode = "auto-refresh"
            else:
                mode = "default-pool"
            log.info("CF proxy enabled: %s, mode=%s", order, mode)
        log.info("Performance: buf_kb=%d, pool_size=%d",
                 max(4, int(buf_kb)), max(0, int(pool_size)))
        log.info("Verbose logging: %s", 'ON' if verbose else 'OFF')
        log.info("Proxy is running. Press Ctrl+C to stop.\n")

        stop_event = asyncio.Event()
        _install_stop_handlers(stop_event, log)
        await tg_ws_proxy._run(port, dc_opt, stop_event=stop_event, host=host)

    except KeyboardInterrupt:
        log.info("\nShutting down...")
    except Exception as exc:
        log.error("Fatal error: %s", exc, exc_info=verbose)
        sys.exit(1)


def _install_stop_handlers(stop_event: "asyncio.Event", log) -> None:
    loop = asyncio.get_running_loop()

    def _set_stop(signum, frame=None):
        log.info("Signal %s received, shutting down...", signum)
        stop_event.set()

    for sig_name in ("SIGINT", "SIGTERM"):
        sig = getattr(signal, sig_name, None)
        if sig is None:
            continue
        try:
            loop.add_signal_handler(sig, _set_stop, sig, None)
        except (NotImplementedError, RuntimeError, ValueError):
            try:
                signal.signal(sig, _set_stop)
            except (ValueError, OSError, RuntimeError):
                pass


def main() -> None:
    config = load_config()
    setup_logging(verbose=bool(config.get("verbose", False)))

    log = logging.getLogger("tg-ws-proxy")
    log.info("=" * 70)
    log.info("TG WS Proxy")
    log.info("=" * 70)
    log.info("Config loaded: %s", CONFIG_FILE)

    loop = asyncio.new_event_loop()
    asyncio.set_event_loop(loop)
    try:
        loop.run_until_complete(run_proxy(config))
    except KeyboardInterrupt:
        pass
    finally:
        loop.close()
        log.info("TG WS Proxy stopped.")


if __name__ == "__main__":
    main()
