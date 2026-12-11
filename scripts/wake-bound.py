"""Wake the BRAVIA with the packet bound to the LAN interface, then watch for it.

An unbound UDP socket sending to 255.255.255.255 can leave through any interface on this
machine (there is a Tailscale adapter on 169.254.83.107), so the packet must be bound to
192.168.1.27 and directed at the broadcast address of that subnet.
"""

from __future__ import annotations

import socket
import subprocess
import time

MAC = "18:4f:32:9b:5b:df"
LOCAL_IP = "192.168.1.27"
BROADCASTS = ["192.168.1.255", "255.255.255.255"]
PORTS = [9, 7]


def mac_bytes(text: str) -> bytes:
    digits = "".join(ch for ch in text if ch.isalnum())
    return bytes.fromhex(digits)


def send_packets() -> int:
    packet = b"\xff" * 6 + mac_bytes(MAC) * 16
    sent = 0
    for target in BROADCASTS:
        for port in PORTS:
            sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            try:
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
                sock.bind((LOCAL_IP, 0))
                sock.sendto(packet, (target, port))
                sent += 1
                print(f"  -> {target}:{port} from {LOCAL_IP} ({len(packet)} bytes)")
            except OSError as error:
                print(f"  -> {target}:{port} FAILED: {error}")
            finally:
                sock.close()
    return sent


def sony_in_arp() -> str | None:
    out = subprocess.run(["arp", "-a"], capture_output=True, text=True).stdout
    for line in out.splitlines():
        if "18-4f-32" in line.lower():
            return line.strip()
    return None


def adb_open(host: str, timeout: float = 0.8) -> bool:
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.settimeout(timeout)
    try:
        sock.connect((host, 5555))
        return True
    except OSError:
        return False
    finally:
        sock.close()


def main() -> int:
    print(f"waking {MAC}, bound to {LOCAL_IP}")
    for burst in range(1, 6):
        print(f" burst {burst}")
        send_packets()
        time.sleep(1)

    print("\nwatching for 90 s: ARP for a Sony OUI, and port 5555 at the old addresses")
    deadline = time.time() + 90
    while time.time() < deadline:
        hit = sony_in_arp()
        if hit:
            print(f"  Sony MAC appeared in ARP: {hit}")
            host = hit.split()[0]
            print(f"  adb on {host}: {'open' if adb_open(host) else 'not yet'}")
            if adb_open(host):
                return 0
        for host in ("192.168.1.17", "192.168.1.25"):
            if adb_open(host, 0.5):
                print(f"  adb answered at {host}")
                return 0
        time.sleep(3)

    print("  nothing came up")
    hit = sony_in_arp()
    print(f"  Sony MAC in ARP: {hit or 'no'}")
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
