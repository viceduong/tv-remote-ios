"""SSDP/UPnP M-SEARCH across the LAN, and a quick look for a web UI on the adb host.

A media device answers M-SEARCH with a SERVER header and a description URL that names
its model, so this separates a phone from a TV without touching anything.
"""

from __future__ import annotations

import socket
import time


def m_search(target: str = "ssdp:all", wait: float = 3.0) -> None:
    message = (
        "M-SEARCH * HTTP/1.1\r\n"
        "HOST: 239.255.255.250:1900\r\n"
        'MAN: "ssdp:discover"\r\n'
        "MX: 2\r\n"
        f"ST: {target}\r\n"
        "\r\n"
    ).encode()
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_TTL, 2)
    sock.settimeout(1.0)
    sock.sendto(message, ("239.255.255.250", 1900))
    seen: dict[str, str] = {}
    deadline = time.time() + wait
    while time.time() < deadline:
        try:
            data, address = sock.recvfrom(8192)
        except socket.timeout:
            continue
        text = data.decode("latin-1", "replace")
        server = ""
        location = ""
        for line in text.splitlines():
            lowered = line.lower()
            if lowered.startswith("server:"):
                server = line.split(":", 1)[1].strip()
            elif lowered.startswith("location:"):
                location = line.split(":", 1)[1].strip()
        seen[address[0]] = f"{server or 'no server header'}  {location}"
    sock.close()
    if not seen:
        print("  nothing answered SSDP -- no media device is advertising itself")
    for host, detail in sorted(seen.items()):
        print(f"  {host}: {detail}")


def http_title(host: str, port: int) -> str:
    try:
        sock = socket.create_connection((host, port), timeout=1.5)
    except OSError as error:
        return f"no http on {port} ({error.__class__.__name__})"
    try:
        sock.sendall(f"GET / HTTP/1.0\r\nHost: {host}\r\n\r\n".encode())
        chunks = []
        while True:
            data = sock.recv(4096)
            if not data:
                break
            chunks.append(data)
            if sum(len(c) for c in chunks) > 3000:
                break
    except OSError as error:
        return f"{port} open but {error}"
    finally:
        sock.close()
    text = b"".join(chunks).decode("latin-1", "replace")
    first = text.splitlines()[0] if text else "(empty)"
    return f"{port}: {first}"


if __name__ == "__main__":
    print("SSDP:")
    m_search()
    print()
    for port in (80, 8080, 8008, 5555):
        print(f"192.168.1.101 {http_title('192.168.1.101', port)}")
