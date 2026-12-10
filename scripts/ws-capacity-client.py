#!/usr/bin/env python3
"""Minimal WebSocket capacity client for GitHub #14 soak recipes.

Opens N connections to a single URL, optionally sends 1 text frame per second
per connection, holds for --hold seconds, then prints summary JSON on stdout.

stdlib only (no websockets pip package). Speaks RFC6455 client handshake +
masked frames. For Linux 10k/50k evidence — not a macOS 10k claim driver.

Examples:
  python3 scripts/ws-capacity-client.py --url ws://127.0.0.1:8080/ws --conns 100 --hold 30
  python3 scripts/ws-capacity-client.py --url ws://127.0.0.1:8080/ws --conns 10000 --rate 1 --hold 600
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
import selectors
import socket
import struct
import sys
import time
import urllib.parse
from typing import List, Optional, Tuple


GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


def _mask_key() -> bytes:
    return os.urandom(4)


def _frame(opcode: int, payload: bytes) -> bytes:
    key = _mask_key()
    masked = bytes(b ^ key[i % 4] for i, b in enumerate(payload))
    header = bytearray()
    header.append(0x80 | (opcode & 0x0F))
    n = len(payload)
    if n < 126:
        header.append(0x80 | n)
    elif n < 65536:
        header.append(0x80 | 126)
        header.extend(struct.pack("!H", n))
    else:
        header.append(0x80 | 127)
        header.extend(struct.pack("!Q", n))
    header.extend(key)
    header.extend(masked)
    return bytes(header)


def _handshake(sock: socket.socket, host: str, path: str, timeout: float) -> None:
    key = base64.b64encode(os.urandom(16)).decode("ascii")
    req = (
        f"GET {path} HTTP/1.1\r\n"
        f"Host: {host}\r\n"
        f"Upgrade: websocket\r\n"
        f"Connection: Upgrade\r\n"
        f"Sec-WebSocket-Key: {key}\r\n"
        f"Sec-WebSocket-Version: 13\r\n"
        f"\r\n"
    ).encode("ascii")
    sock.settimeout(timeout)
    sock.sendall(req)
    buf = b""
    while b"\r\n\r\n" not in buf:
        chunk = sock.recv(4096)
        if not chunk:
            raise ConnectionError("EOF during handshake")
        buf += chunk
        if len(buf) > 65536:
            raise ConnectionError("handshake response too large")
    head, _, _ = buf.partition(b"\r\n\r\n")
    status = head.split(b"\r\n", 1)[0]
    if b"101" not in status:
        raise ConnectionError(f"handshake failed: {status!r}")
    expect = base64.b64encode(hashlib.sha1((key + GUID).encode("ascii")).digest())
    if expect not in head:
        raise ConnectionError("bad Sec-WebSocket-Accept")
    sock.setblocking(False)


def _parse_url(url: str) -> Tuple[str, int, str]:
    u = urllib.parse.urlparse(url)
    if u.scheme not in ("ws", "http"):
        raise ValueError("only ws:// or http:// (no TLS in this client; terminate at LB)")
    host = u.hostname or "127.0.0.1"
    port = u.port or 80
    path = u.path or "/"
    if u.query:
        path = f"{path}?{u.query}"
    return host, port, path


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--url", required=True, help="ws://host:port/path")
    ap.add_argument("--conns", type=int, default=100, help="concurrent connections")
    ap.add_argument("--rate", type=float, default=0.0, help="text frames per second per conn (0 = idle soak)")
    ap.add_argument("--hold", type=float, default=30.0, help="seconds to hold after all handshakes")
    ap.add_argument("--connect-timeout", type=float, default=5.0)
    ap.add_argument("--payload", default="ping", help="text frame body when --rate > 0")
    ap.add_argument("--ramp", type=float, default=0.0, help="seconds to spread handshake starts (0 = ASAP)")
    args = ap.parse_args()

    host, port, path = _parse_url(args.url)
    socks: List[socket.socket] = []
    hs_ok = 0
    hs_err = 0
    hs_lat_ms: List[float] = []
    send_ok = 0
    send_err = 0
    dropped = 0

    t0 = time.perf_counter()
    for i in range(args.conns):
        if args.ramp > 0 and args.conns > 1:
            time.sleep(args.ramp / args.conns)
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            t_hs = time.perf_counter()
            s.connect((host, port))
            _handshake(s, f"{host}:{port}", path, args.connect_timeout)
            hs_lat_ms.append((time.perf_counter() - t_hs) * 1000.0)
            socks.append(s)
            hs_ok += 1
        except Exception:
            hs_err += 1
            try:
                s.close()
            except OSError:
                pass

    connect_s = time.perf_counter() - t0
    sel = selectors.DefaultSelector()
    for s in socks:
        try:
            sel.register(s, selectors.EVENT_READ)
        except Exception:
            pass

    deadline = time.perf_counter() + args.hold
    next_send = time.perf_counter()
    interval = (1.0 / args.rate) if args.rate > 0 else None
    payload = args.payload.encode("utf-8")

    while time.perf_counter() < deadline and socks:
        # Drain inbound (pong/close/data) without blocking the schedule.
        for key, _ in sel.select(0.05):
            s = key.fileobj
            try:
                data = s.recv(4096)
                if not data:
                    sel.unregister(s)
                    socks.remove(s)
                    dropped += 1
                    s.close()
            except BlockingIOError:
                pass
            except Exception:
                try:
                    sel.unregister(s)
                except Exception:
                    pass
                if s in socks:
                    socks.remove(s)
                dropped += 1
                try:
                    s.close()
                except OSError:
                    pass

        if interval is not None and time.perf_counter() >= next_send:
            frame = _frame(0x1, payload)
            live = list(socks)
            for s in live:
                try:
                    s.sendall(frame)
                    send_ok += 1
                except Exception:
                    send_err += 1
                    try:
                        sel.unregister(s)
                    except Exception:
                        pass
                    if s in socks:
                        socks.remove(s)
                    dropped += 1
                    try:
                        s.close()
                    except OSError:
                        pass
            next_send = time.perf_counter() + interval

    alive_at_end = len(socks)
    for s in socks:
        try:
            sel.unregister(s)
        except Exception:
            pass
        try:
            s.close()
        except OSError:
            pass

    def pct(xs: List[float], p: float) -> Optional[float]:
        if not xs:
            return None
        ys = sorted(xs)
        i = min(len(ys) - 1, max(0, int(round((p / 100.0) * (len(ys) - 1)))))
        return ys[i]

    summary = {
        "url": args.url,
        "requested": args.conns,
        "handshake_ok": hs_ok,
        "handshake_err": hs_err,
        "connect_seconds": round(connect_s, 3),
        "hold_seconds": args.hold,
        "rate_per_conn": args.rate,
        "handshake_p50_ms": pct(hs_lat_ms, 50),
        "handshake_p99_ms": pct(hs_lat_ms, 99),
        "send_ok": send_ok,
        "send_err": send_err,
        "dropped_during_hold": dropped,
        "alive_at_end": alive_at_end,
    }
    print(json.dumps(summary, indent=2))
    return 0 if hs_err == 0 and send_err == 0 and dropped == 0 else 2


if __name__ == "__main__":
    sys.exit(main())
