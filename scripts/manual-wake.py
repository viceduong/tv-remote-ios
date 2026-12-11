"""Manually wake the BRAVIA from this machine, then watch for it to answer on adb.

This is the desktop counterpart to what the iOS app does: broadcast a Wake-on-LAN
magic packet to the TV's MAC, then poll the addresses it has been seen at and, if
they stay quiet, sweep the /24 for port 5555. It is a diagnostic, not part of the
build.
"""

from __future__ import annotations

import socket
import sys
import time
from concurrent.futures import ThreadPoolExecutor

MAC = "18:4f:32:9b:5b:df"
KNOWN = ["192.168.1.17", "192.168.1.25", "192.168.1.27"]
PORT = 5555


def parse_mac(text: str) -> bytes:
    digits = "".join(ch for ch in text if ch.isalnum())
    if len(digits) != 12:
        raise ValueError(f"not a MAC address: {text!r}")
    return bytes.fromhex(digits)


def magic_packet(mac: bytes) -> bytes:
    return b"\xff" * 6 + mac * 16


def broadcast(packet: bytes, targets: list[str], ports: list[int]) -> int:
    sent = 0
    for target in targets:
        for port in ports:
            sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            try:
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
                sock.sendto(packet, (target, port))
                sent += 1
            except OSError as error:
                print(f"  {target}:{port} failed: {error}")
            finally:
                sock.close()
    return sent


def probe(host: str, timeout: float = 1.0) -> str:
    """'adb-text' when something that speaks adb answers, 'open' for a bare port,
    'refused', 'timeout' or 'unreachable' otherwise."""
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.settimeout(timeout)
    try:
        sock.connect((host, PORT))
    except ConnectionRefusedError:
        return "refused"
    except socket.timeout:
        return "timeout"
    except OSError as error:
        return f"unreachable({error.errno})"
    try:
        # CNXN: 24-byte header, magic is the one's complement of the command.
        command = 0x4E584E43
        header = command.to_bytes(4, "little")
        header += (0x01000001).to_bytes(4, "little")
        header += (4096).to_bytes(4, "little")
        payload = b"host::\x00"
        header += len(payload).to_bytes(4, "little")
        header += sum(payload).to_bytes(4, "little")
        header += (command ^ 0xFFFFFFFF).to_bytes(4, "little")
        sock.sendall(header + payload)
        reply = sock.recv(1024)
    except OSError as error:
        return f"open-but-mute({error})"
    finally:
        sock.close()
    if len(reply) >= 24 and reply[:4] in (b"CNXN", b"AUTH"):
        banner = reply[24:].split(b"\x00")[0].decode("utf-8", "replace")
        return f"adb:{reply[:4].decode()}:{banner}"
    return f"byte-for-byte-not-adb:{reply[:16]!r}"


def sweep(prefix: str) -> list[str]:
    hosts = [f"{prefix}.{octet}" for octet in range(1, 255)]
    hits: list[str] = []
    with ThreadPoolExecutor(max_workers=64) as pool:
        for host, outcome in zip(hosts, pool.map(probe, hosts)):
            if outcome.startswith(("adb:", "open-but-mute", "byte-for-byte")):
                print(f"  {host}: {outcome}")
                hits.append(host)
    return hits


def main() -> int:
    mac = parse_mac(MAC)
    targets = ["255.255.255.255", "192.168.1.255"]
    print(f"waking {MAC} ({len(magic_packet(mac))}-byte packet) via {', '.join(targets)}")
    sent = broadcast(magic_packet(mac), targets, [9, 7])
    print(f"  {sent} packets sent")

    deadline = time.time() + 20
    print("polling the addresses the TV has had")
    while time.time() < deadline:
        results = {host: probe(host, 0.8) for host in KNOWN}
        line = "  " + "  ".join(f"{host}={outcome}" for host, outcome in results.items())
        print(line)
        for host, outcome in results.items():
            if outcome.startswith(("adb:", "open-but-mute")):
                print(f"\n{host} is answering: {outcome}")
                return 0
        if any(outcome == "refused" for outcome in results.values()):
            print("\n  a host is up with 5555 closed -- it is awake, adbd is not")
        time.sleep(2)

    print("\nnothing answered at the known addresses; sweeping 192.168.1.0/24 on 5555")
    hits = sweep("192.168.1")
    if not hits:
        print("  no adb endpoint anywhere on the subnet")
        return 1
    print(f"  candidates: {', '.join(hits)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
