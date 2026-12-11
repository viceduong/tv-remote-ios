"""Ask the LAN who it is: mDNS browse for the service types a BRAVIA publishes, plus a
few tell-tale ports across the /24, plus the raw adb AUTH bytes and the ICMP TTL.

Nothing here writes to the TV. It is only used to settle which address is the TV.
"""

from __future__ import annotations

import socket
import struct
import subprocess
import time
from concurrent.futures import ThreadPoolExecutor

SERVICE_TYPES = [
    "_googlecast._tcp.local",
    "_androidtvremote2._tcp.local",
    "_adb-tls-connect._tcp.local",
    "_airplay._tcp.local",
    "_raop._tcp.local",
]


def encode_name(name: str) -> bytes:
    out = b""
    for label in name.split("."):
        out += bytes([len(label)]) + label.encode()
    return out + b"\x00"


def mdns_query() -> None:
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind(("", 0))
    sock.settimeout(1.0)
    for service in SERVICE_TYPES:
        query = struct.pack(">HHHHHH", 0, 0, 1, 0, 0, 0) + encode_name(service) + struct.pack(">HH", 12, 1)
        sock.sendto(query, ("224.0.0.251", 5353))
    deadline = time.time() + 4
    seen: set[str] = set()
    while time.time() < deadline:
        try:
            data, address = sock.recvfrom(4096)
        except socket.timeout:
            continue
        text = data.decode("latin-1")
        readable = "".join(ch if ch.isprintable() else " " for ch in text)
        for token in readable.split(" "):
            cleaned = token.strip()
            if cleaned and cleaned not in seen and any(cleaned.startswith(t) for t in ("_", "google", "android", "BRAVIA", "Sony", "sony", "Chromecast", "KD-")):
                seen.add(cleaned)
                print(f"  {address[0]}: {cleaned}")
    sock.close()
    if not seen:
        print("  no readable mDNS names (nothing is advertising, or all responses are binary-only)")


def port_state(host: str, port: int, timeout: float = 0.7) -> str:
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.settimeout(timeout)
    try:
        sock.connect((host, port))
        return "open"
    except ConnectionRefusedError:
        return "closed"
    except socket.timeout:
        return "filtered"
    except OSError as error:
        return f"err{error.errno}"
    finally:
        sock.close()


def sweep_ports(ports: list[int]) -> None:
    hosts = [f"192.168.1.{octet}" for octet in range(1, 255)]
    print("hosts with a media-service port open:")
    for port in ports:
        with ThreadPoolExecutor(max_workers=64) as pool:
            hits = [h for h, s in zip(hosts, pool.map(lambda h: port_state(h, port), hosts)) if s == "open"]
        print(f"  {port}: {', '.join(hits) if hits else 'none'}")


def adb_auth_bytes(host: str) -> None:
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.settimeout(2.0)
    try:
        sock.connect((host, 5555))
        command = 0x4E584E43
        payload = b"host::\x00"
        header = command.to_bytes(4, "little")
        header += (0x01000001).to_bytes(4, "little")
        header += (4096).to_bytes(4, "little")
        header += len(payload).to_bytes(4, "little")
        header += sum(payload).to_bytes(4, "little")
        header += (command ^ 0xFFFFFFFF).to_bytes(4, "little")
        sock.sendall(header + payload)
        reply = sock.recv(4096)
    finally:
        sock.close()
    print(f"{host} adb reply: {len(reply)} bytes")
    print(f"  header : {reply[:24].hex(' ')}")
    print(f"  payload: {reply[24:].hex(' ')}")
    if len(reply) >= 28:
        kind = int.from_bytes(reply[24:28], "little")
        print(f"  AUTH type field = {kind} "
              f"({'token: it wants a signature' if kind == 1 else 'signature/publickey' if kind in (2, 3) else 'unexpected'})")


def ttl(host: str) -> None:
    out = subprocess.run(["ping", "-n", "1", host], capture_output=True, text=True).stdout
    print(f"{host} ping:\n{out.strip()}")


if __name__ == "__main__":
    print("mdns:")
    mdns_query()
    print()
    sweep_ports([8009, 6466, 62078, 32400])
    print()
    adb_auth_bytes("192.168.1.101")
    print()
    ttl("192.168.1.101")
