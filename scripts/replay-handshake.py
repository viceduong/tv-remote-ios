"""Replay the app's handshake conversation against the TV and print every frame.

The app's own error text ("Connection error: ... NWError error 0") comes from a failed
NWConnection send/receive, not from a protocol violation, so the question is what the TV
does at each step. This speaks the same frames ADBDevice does and narrates the replies.
"""

from __future__ import annotations

import socket
import time

HOST = "192.168.1.24"
PORT = 5555
CONNECT, AUTH, CLOSE = 0x4E584E43, 0x48545541, 0x45534F4C
NAMES = {CONNECT: "CNXN", AUTH: "AUTH", CLOSE: "CLSE"}


def frame(command: int, arg0: int, arg1: int, payload: bytes = b"") -> bytes:
    header = command.to_bytes(4, "little")
    header += arg0.to_bytes(4, "little")
    header += arg1.to_bytes(4, "little")
    header += len(payload).to_bytes(4, "little")
    header += (sum(payload) & 0xFFFFFFFF).to_bytes(4, "little")
    header += (command ^ 0xFFFFFFFF).to_bytes(4, "little")
    return header + payload


def read_frame(sock: socket.socket, budget: float) -> bytes | None:
    deadline = time.time() + budget
    buffer = b""
    while len(buffer) < 24:
        sock.settimeout(max(0.1, deadline - time.time()))
        try:
            chunk = sock.recv(4096)
        except socket.timeout:
            return None
        if not chunk:
            return b""
        buffer += chunk
    command = int.from_bytes(buffer[:4], "little")
    length = int.from_bytes(buffer[12:16], "little")
    while len(buffer) < 24 + length:
        sock.settimeout(max(0.1, deadline - time.time()))
        try:
            chunk = sock.recv(4096)
        except socket.timeout:
            return buffer[:24]
        if not chunk:
            break
        buffer += chunk
    name = NAMES.get(command, buffer[:4].hex())
    body = buffer[24:24 + length]
    print(f"  <- {name} arg0={int.from_bytes(buffer[4:8], 'little')} "
          f"arg1={int.from_bytes(buffer[8:12], 'little')} len={length} "
          f"payload={body[:48].hex()}{'…' if length > 48 else ''}")
    return buffer


def main() -> None:
    print(f"{HOST}:{PORT}")
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.settimeout(5)
    try:
        sock.connect((HOST, PORT))
    except OSError as error:
        print(f"  connect failed: {error}")
        return
    print("  connected")

    payload = b"host::\x00"
    sock.sendall(frame(CONNECT, 0x01000001, 4096, payload))
    print(f"  -> CNXN host::")
    first = read_frame(sock, 5)
    if first is None:
        print("  TV said nothing in 5 s")
        sock.close()
        return
    if first == b"":
        print("  TV closed the socket immediately")
        sock.close()
        return

    print("  -> AUTH signature (256 zero bytes, a junk proof of key)")
    sock.sendall(frame(AUTH, 2, 0, b"\x00" * 256))
    second = read_frame(sock, 5)
    if second is None:
        print("  after a junk signature the TV said nothing in 5 s")
    elif second == b"":
        print("  after a junk signature the TV closed the socket")
    else:
        print("  the TV challenged again -- normal for an unknown key")

    print("  -> AUTH rsaPublicKey (not sent; that would pop the dialog on the TV)")
    sock.close()
    print("  closed cleanly")


if __name__ == "__main__":
    main()
