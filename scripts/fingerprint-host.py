"""Fingerprint the hosts that answered, so a found adb port can be identified as the TV.

Ports: 5555 adb, 62078 Apple lockdownd, 8009 Chromecast, 6466/6467 Android TV remote v2,
3000/32400 Plex, 80/443 web UI, 7 ICMP-ish. Also parses the adb AUTH payload type, which
says whether the TV wants a token signed (real adbd) or is replaying junk.
"""

from __future__ import annotations

import socket

PORT_NAMES = {
    5555: "adb",
    62078: "apple-lockdownd",
    8009: "chromecast",
    6466: "androidtv-remote-v2",
    6467: "androidtv-remote-v2-pair",
    3000: "plex-web",
    32400: "plex",
    80: "http",
    443: "https",
    9100: "printer",
    22: "ssh",
}


def probe(host: str, port: int, timeout: float = 1.0) -> str:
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


def adb_auth(host: str) -> str:
    """Speak just enough adb to see what the device wants."""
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
    if len(reply) < 24:
        return f"short reply {reply[:16]!r}"
    name = reply[:4].decode("ascii", "replace")
    length = int.from_bytes(reply[12:16], "little")
    body = reply[24:24 + length]
    if name == "AUTH":
        kind = int.from_bytes(body[:4], "little") if len(body) >= 4 else -1
        label = {0: "TOKEN", 1: "SIGNATURE", 2: "RSAPUBLICKEY"}.get(kind, str(kind))
        return f"AUTH type={label} ({length} byte payload)"
    if name == "CNXN":
        return f"CNXN banner {body.split(b'device::')[0][:80]!r}"
    return f"{name} len={length} {body[:40]!r}"


def main() -> None:
    hosts = ["192.168.1.101", "192.168.1.17", "192.168.1.25"]
    for host in hosts:
        results = {port: probe(host, port) for port in PORT_NAMES}
        open_ports = [f"{port}/{PORT_NAMES[port]}" for port, state in results.items() if state == "open"]
        print(f"{host}: {', '.join(open_ports) if open_ports else 'nothing open'}")
    print()
    for host in hosts:
        if probe(host, 5555) == "open":
            try:
                print(f"{host}: adb -> {adb_auth(host)}")
            except OSError as error:
                print(f"{host}: adb -> {error}")


if __name__ == "__main__":
    main()
