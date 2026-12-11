"""Find the TV now that it is up: adb sweep, media ports, SSDP advertisement, ARP MAC.

Reports the address, the NIC MAC, and what adbd wants, so the wake target can be pinned
to the real interface instead of a remembered address.
"""

from __future__ import annotations

import socket
import subprocess
import time
from concurrent.futures import ThreadPoolExecutor

LOCAL_IP = "192.168.1.27"


def tcp(host: str, port: int, timeout: float = 0.7) -> str:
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


def adb_fingerprint(host: str) -> str:
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.settimeout(3.0)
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
        buffer = b""
        deadline = time.time() + 2
        while time.time() < deadline and len(buffer) < 4096:
            try:
                chunk = sock.recv(4096)
            except socket.timeout:
                break
            if not chunk:
                break
            buffer += chunk
            if len(buffer) >= 24:
                length = int.from_bytes(buffer[12:16], "little")
                if len(buffer) >= 24 + length:
                    break
    finally:
        sock.close()
    if len(buffer) < 24:
        return f"port open, {len(buffer)} bytes back"
    name = buffer[:4].decode("ascii", "replace")
    length = int.from_bytes(buffer[12:16], "little")
    body = buffer[24:24 + length]
    if name == "CNXN":
        return f"CNXN banner {body.decode('utf-8', 'replace')[:120]}"
    if name == "AUTH":
        kind = int.from_bytes(body[:4], "little") if len(body) >= 4 else -1
        return f"AUTH type={kind} (1=wants a signature, 2=signature)"
    return f"{name} {body[:60]!r}"


def arp_table() -> dict[str, str]:
    out = subprocess.run(["arp", "-a"], capture_output=True, text=True).stdout
    table: dict[str, str] = {}
    for line in out.splitlines():
        parts = line.split()
        if len(parts) >= 2 and parts[0].count(".") == 3:
            table[parts[0]] = parts[1]
    return table


def ssdp(service: str, wait: float = 2.5) -> dict[str, str]:
    message = (
        "M-SEARCH * HTTP/1.1\r\n"
        "HOST: 239.255.255.250:1900\r\n"
        'MAN: "ssdp:discover"\r\n'
        f"MX: 2\r\nST: {service}\r\n\r\n"
    ).encode()
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_TTL, 2)
    sock.bind((LOCAL_IP, 0))
    sock.settimeout(1.0)
    sock.sendto(message, ("239.255.255.250", 1900))
    found: dict[str, str] = {}
    deadline = time.time() + wait
    while time.time() < deadline:
        try:
            data, address = sock.recvfrom(8192)
        except socket.timeout:
            continue
        text = data.decode("latin-1", "replace")
        server = location = ""
        for line in text.splitlines():
            lowered = line.lower()
            if lowered.startswith("server:"):
                server = line.split(":", 1)[1].strip()
            elif lowered.startswith("location:"):
                location = line.split(":", 1)[1].strip()
        found[address[0]] = f"{server}  {location}"
    sock.close()
    return found


def main() -> None:
    hosts = [f"192.168.1.{octet}" for octet in range(1, 255)]
    print("sweeping 5555 …")
    with ThreadPoolExecutor(max_workers=96) as pool:
        states = list(zip(hosts, pool.map(lambda h: tcp(h, 5555), hosts)))
    adb_hosts = [host for host, state in states if state == "open"]
    print(f"  open: {', '.join(adb_hosts) if adb_hosts else 'none'}")

    print("Android TV media ports:")
    for port, label in ((8009, "chromecast"), (6466, "androidtv-remote"), (6467, "androidtv-pair")):
        with ThreadPoolExecutor(max_workers=96) as pool:
            hits = [h for h, s in zip(hosts, pool.map(lambda h: tcp(h, port), hosts)) if s == "open"]
        print(f"  {port} {label}: {', '.join(hits) if hits else 'none'}")

    live = sorted(set(adb_hosts))
    table = arp_table()
    print("\nARP — Sony OUI 18:4f:32:")
    sony = {host: mac for host, mac in table.items() if mac.lower().startswith("18-4f-32")}
    print(f"  {sony if sony else 'none'}")

    print("\nSSDP (ssdp:all):")
    for host, detail in sorted(ssdp("ssdp:all").items()):
        if host in live or "sony" in detail.lower() or "bravia" in detail.lower():
            print(f"  {host}: {detail}")

    for host in live:
        print(f"\n{host}: {adb_fingerprint(host)}")
        print(f"  MAC: {table.get(host, 'not in ARP')}")

    if sony:
        for host, mac in sony.items():
            print(f"\nSony interface at {host}: {mac}")
            print(f"  adb: {tcp(host, 5555)}")


if __name__ == "__main__":
    main()
