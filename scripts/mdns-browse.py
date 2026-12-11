"""Browse mDNS for the service types the app declares, and decode the answers.

The app tries Bonjour before sweeping. If the TV publishes _androidtvremote2._tcp (or
_googlecast._tcp) and the A record comes back, discovery is instant; if not, the /24 sweep
is the only path. This says which.
"""

from __future__ import annotations

import socket
import struct
import time

TYPES = ["_androidtvremote2._tcp.local", "_googlecast._tcp.local", "_adb-tls-connect._tcp.local"]


def encode_name(name: str) -> bytes:
    return b"".join(bytes([len(label)]) + label.encode() for label in name.split(".")) + b"\x00"


def read_name(data: bytes, offset: int) -> tuple[str, int]:
    labels: list[str] = []
    while True:
        if offset >= len(data):
            return ".".join(labels), offset
        length = data[offset]
        if length == 0:
            return ".".join(labels), offset + 1
        if length & 0xC0 == 0xC0:
            pointer = struct.unpack(">H", data[offset:offset + 2])[0] & 0x3FFF
            tail, _ = read_name(data, pointer)
            labels.append(tail)
            return ".".join(filter(None, labels)), offset + 2
        labels.append(data[offset + 1:offset + 1 + length].decode("utf-8", "replace"))
        offset += 1 + length


def parse(data: bytes) -> list[tuple[str, str]]:
    if len(data) < 12:
        return []
    _ident, _flags, questions, answers, additional, _extra = struct.unpack(">HHHHHH", data[:12])
    offset = 12
    for _ in range(questions):
        _, offset = read_name(data, offset)
        offset += 4
    records: list[tuple[str, str]] = []
    for _ in range(answers + additional):
        if offset >= len(data):
            break
        name, offset = read_name(data, offset)
        if offset + 10 > len(data):
            break
        rtype, _rclass, _ttl, length = struct.unpack(">HHIH", data[offset:offset + 10])
        offset += 10
        body = data[offset:offset + length]
        if rtype == 12:
            target, _ = read_name(data, offset)
            records.append((name, f"PTR -> {target}"))
        elif rtype == 1 and length == 4:
            records.append((name, "A -> " + socket.inet_ntoa(body)))
        elif rtype == 33 and length >= 6:
            port = struct.unpack(">H", body[4:6])[0]
            target, _ = read_name(data, offset + 6)
            records.append((name, f"SRV -> {target}:{port}"))
        elif rtype in (16, 47):
            records.append((name, f"TXT/NSEC ({length} bytes)"))
        offset += length
        records[-1:] = records[-1:]
    return records


def main() -> None:
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind(("", 0))
    sock.settimeout(1.0)
    for service in TYPES:
        query = struct.pack(">HHHHHH", 0, 0, 1, 0, 0, 0) + encode_name(service) + struct.pack(">HH", 12, 1)
        sock.sendto(query, ("224.0.0.251", 5353))
    deadline = time.time() + 5
    seen: set[str] = set()
    while time.time() < deadline:
        try:
            data, address = sock.recvfrom(9000)
        except socket.timeout:
            continue
        for name, detail in parse(data):
            line = f"{address[0]}  {name}  {detail}"
            if line not in seen:
                seen.add(line)
                print(line)
    sock.close()
    if not seen:
        print("no mDNS answers at all")


if __name__ == "__main__":
    main()
