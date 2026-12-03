#!/usr/bin/env python3
import socket
import ssl
import sys
import time

UA = "tg-ws-proxy-check"
CTX = ssl.create_default_context()


def resolve(host):
    infos = socket.getaddrinfo(host, 443, type=socket.SOCK_STREAM,
                               proto=socket.IPPROTO_TCP)
    for fam, _, _, _, addr in infos:
        if fam == socket.AF_INET:
            return addr[0]
    return infos[0][4][0]


def probe(host):
    t = time.monotonic()
    try:
        ip = resolve(host)
        sock = socket.create_connection((ip, 443), timeout=6)
        try:
            tls = CTX.wrap_socket(sock, server_hostname=host)
            req = (
                f"GET /apiws HTTP/1.1\r\n"
                f"Host: {host}\r\n"
                f"User-Agent: {UA}\r\n"
                f"Upgrade: websocket\r\n"
                f"Connection: Upgrade\r\n"
                f"Sec-WebSocket-Version: 13\r\n"
                f"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
                f"Sec-WebSocket-Protocol: binary\r\n"
                f"Origin: https://web.telegram.org\r\n\r\n"
            )
            tls.sendall(req.encode())
            data = tls.recv(512).decode("latin-1")
            tls.close()
        finally:
            sock.close()
        first = data.split("\r\n", 1)[0]
        ms = int((time.monotonic() - t) * 1000)
        return first.startswith("HTTP/1.1 101"), ms, first
    except ssl.SSLError as exc:
        return False, int((time.monotonic() - t) * 1000), f"TLS: {exc.reason or exc}"
    except Exception as exc:
        return False, int((time.monotonic() - t) * 1000), type(exc).__name__


def main():
    if len(sys.argv) < 2:
        print("usage: wscheck.py host1[,host2] [attempts]", file=sys.stderr)
        return 2
    hosts = [h.strip() for h in sys.argv[1].split(",") if h.strip()]
    attempts = int(sys.argv[2]) if len(sys.argv) > 2 else 3
    best = False
    for host in hosts:
        for _ in range(attempts):
            ok, ms, info = probe(host)
            if ok:
                best = True
                print(f"ok {host} {ms}")
            else:
                print(f"fail {host} {ms} {info}")
    return 0 if best else 1


if __name__ == "__main__":
    sys.exit(main())
