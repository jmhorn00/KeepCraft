#!/usr/bin/env python3
"""Minimal Source RCON client (Minecraft dialect), stdlib only.

Packet: int32 length, int32 id, int32 type, payload, two null bytes (little endian).
Auth = type 3, command = type 2. Multi-packet replies are collected by sending an
empty follow-up packet and reading until its echo comes back.

Usage: rcon.py [--host H] [--port P] [--password PW | --properties FILE]
               [--timeout S] COMMAND...
Exit codes: 0 ok, 2 unreachable/timeout, 3 auth failed.
"""

from __future__ import annotations

import argparse
import os
import socket
import struct
import sys

AUTH, AUTH_RESPONSE, COMMAND, RESPONSE = 3, 2, 2, 0


class RconError(Exception):
    pass


class AuthError(RconError):
    pass


def _pack(req_id: int, kind: int, body: str) -> bytes:
    payload = body.encode("utf-8") + b"\x00\x00"
    return struct.pack("<iii", len(payload) + 8, req_id, kind) + payload


def _recv_exact(sock: socket.socket, n: int) -> bytes:
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise RconError("connection closed")
        buf += chunk
    return buf


def _read(sock: socket.socket) -> tuple[int, int, str]:
    (length,) = struct.unpack("<i", _recv_exact(sock, 4))
    data = _recv_exact(sock, length)
    req_id, kind = struct.unpack("<ii", data[:8])
    return req_id, kind, data[8:-2].decode("utf-8", "replace")


class Rcon:
    def __init__(self, host: str, port: int, password: str, timeout: float = 10.0) -> None:
        self.sock = socket.create_connection((host, port), timeout=timeout)
        self.sock.settimeout(timeout)
        self._id = 0
        self.sock.sendall(_pack(self._next(), AUTH, password))
        while True:
            req_id, kind, _ = _read(self.sock)
            if kind == AUTH_RESPONSE:
                break
        if req_id == -1:
            raise AuthError("authentication failed")

    def _next(self) -> int:
        self._id += 1
        return self._id

    def command(self, cmd: str) -> str:
        cid, marker = self._next(), self._next()
        self.sock.sendall(_pack(cid, COMMAND, cmd))
        self.sock.sendall(_pack(marker, COMMAND, ""))
        parts = []
        while True:
            req_id, _, body = _read(self.sock)
            if req_id == marker:
                break
            if req_id == cid:
                parts.append(body)
        return "".join(parts)

    def close(self) -> None:
        self.sock.close()


def password_from_properties(path: str) -> str:
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                if line.startswith("rcon.password="):
                    return line.split("=", 1)[1].strip()
    except OSError:
        pass
    return ""


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--host", default=os.environ.get("RCON_HOST", "127.0.0.1"))
    ap.add_argument("--port", type=int, default=int(os.environ.get("RCON_PORT", "25575")))
    ap.add_argument("--password", default=os.environ.get("RCON_PASSWORD") or None)
    ap.add_argument("--properties")
    ap.add_argument("--timeout", type=float, default=10.0)
    ap.add_argument("command", nargs="+")
    a = ap.parse_args(argv)
    pw = a.password
    if pw is None and a.properties:
        pw = password_from_properties(a.properties)
    if not pw:
        print("rcon: no password (set rcon.password in server.properties)", file=sys.stderr)
        return 3
    try:
        r = Rcon(a.host, a.port, pw, a.timeout)
        try:
            out = r.command(" ".join(a.command))
        finally:
            r.close()
    except AuthError as e:
        print(f"rcon: {e}", file=sys.stderr)
        return 3
    except (OSError, RconError) as e:
        print(f"rcon: {a.host}:{a.port}: {e}", file=sys.stderr)
        return 2
    if out:
        print(out)
    return 0


if __name__ == "__main__":
    sys.exit(main())
