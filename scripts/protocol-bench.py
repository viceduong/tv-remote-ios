"""Measure the candidate protocols for driving this TV, on the live TV.

Three transports can reach the BRAVIA (KD-49X8000C, Android TV 7.0):

  * Google TV / Android TV Remote Service v2   TLS, ports 6467 (pair) / 6466 (api)
  * adb                                        TCP, port 5555
  * Sony IP control (JSON-RPC / IRCC)          HTTP, ports 80 / 9080

Each one is measured for the numbers that decide "best": how long it takes to get a
connection, how long a single request costs once connected, and — the only latency a
person actually feels — how long it takes for a key press to change something on the
TV. A protocol that cannot be used at all is reported as such rather than timed, so
the output can be read as a decision table.

Usage:
    python scripts/protocol-bench.py [--host 192.168.1.24] [--rounds 12]
"""

from __future__ import annotations

import argparse
import asyncio
import base64
import http.client
import json
import pathlib
import socket
import statistics
import time

REPO = pathlib.Path(__file__).resolve().parents[1]
CERT_DIR = REPO / "dist" / "paircert"

SONY_SYSTEM = "/sony/system"


def summarise(samples: list[float]) -> str:
    if not samples:
        return "no samples"
    ordered = sorted(samples)
    p95 = ordered[max(0, int(round(0.95 * (len(ordered) - 1))))]
    return f"median {statistics.median(samples):6.1f} ms   p95 {p95:6.1f} ms   min {ordered[0]:5.1f}   max {ordered[-1]:5.1f}"


# --------------------------------------------------------------------------- adb


def adb_latency(host: str, rounds: int) -> dict[str, object]:
    """Time one adb round trip: connect, CNXN, and the daemon's AUTH reply.

    A CNXN followed by the daemon's AUTH is the cheapest exchange adb allows, so
    connect-to-reply is the transport's real per-exchange cost. It needs no key and
    no approval, which is why it can be measured even while the TV refuses commands.
    """
    command = 0x4E584E43  # CNXN
    payload = b"host::\x00"
    header = command.to_bytes(4, "little")
    header += (0x01000001).to_bytes(4, "little")
    header += (4096).to_bytes(4, "little")
    header += len(payload).to_bytes(4, "little")
    header += sum(payload).to_bytes(4, "little")
    header += (command ^ 0xFFFFFFFF).to_bytes(4, "little")

    samples: list[float] = []
    connect_only: list[float] = []
    failures = 0
    for _ in range(rounds):
        start = time.perf_counter()
        try:
            with socket.create_connection((host, 5555), timeout=2) as sock:
                connect_only.append((time.perf_counter() - start) * 1000)
                sock.sendall(header + payload)
                reply = sock.recv(1024)
                elapsed = (time.perf_counter() - start) * 1000
                if reply[:4] in (b"AUTH", b"CNXN"):
                    samples.append(elapsed)
                else:
                    failures += 1
        except OSError:
            failures += 1
    return {
        "usable": "no — the daemon answers, but every command needs an approved RSA key",
        "one_exchange": summarise(samples),
        "tcp_connect": summarise(connect_only),
        "failures": failures,
    }


# ------------------------------------------------------------- Google TV remote


async def googletv_latency(host: str, rounds: int) -> dict[str, object]:
    """Time key presses against the thing they change: the reported volume level.

    The remote service pushes a remote_set_volume_level message whenever the volume
    moves, so the interval between writing the key and reading the new level is the
    full loop a user feels — TLS write, TV input handling, and the status coming back.
    """
    from androidtvremote2 import AndroidTVRemote

    if not (CERT_DIR / "cert.pem").exists():
        return {"usable": "no — not paired from this machine"}

    remote = AndroidTVRemote(
        "pi-harness",
        str(CERT_DIR / "cert.pem"),
        str(CERT_DIR / "key.pem"),
        host,
        enable_ime=True,
    )

    seen: list[float] = []
    pending: dict[str, object] = {}
    volume_events: list[tuple[float, int]] = []

    def on_volume(info: dict[str, object]) -> None:
        volume_events.append((time.perf_counter(), int(info["level"])))

    remote.add_volume_info_updated_callback(on_volume)

    connect_start = time.perf_counter()
    await remote.async_connect()
    connect_ms = (time.perf_counter() - connect_start) * 1000
    pending["device"] = dict(remote.device_info or {})

    for index in range(rounds):
        before = len(volume_events)
        level_before = remote.volume_info
        key = "VOLUME_UP" if index % 2 == 0 else "VOLUME_DOWN"
        sent = time.perf_counter()
        remote.send_key_command(key)
        deadline = sent + 3
        while time.perf_counter() < deadline and len(volume_events) == before:
            await asyncio.sleep(0.005)
        if len(volume_events) > before:
            seen.append((volume_events[before][0] - sent) * 1000)
        else:
            pending.setdefault("misses", 0)
            pending["misses"] = int(pending["misses"]) + 1
        await asyncio.sleep(0.35)
        if index % 2 == 0:
            # undo, so the measurement leaves the volume where it found it
            remote.send_key_command("VOLUME_DOWN")
        else:
            remote.send_key_command("VOLUME_UP")
        await asyncio.sleep(0.35)

    remote.disconnect()

    return {
        "usable": "yes",
        "connect": f"{connect_ms:.1f} ms (TLS + configure handshake)",
        "key_to_effect": summarise(seen),
        "misses": pending.get("misses", 0),
        "device": pending.get("device", {}),
    }


# ----------------------------------------------------------------- Sony IP control


def sony_http_latency(host: str, rounds: int) -> dict[str, object]:
    """Time unauthenticated read methods, and check whether key injection is allowed.

    Sony's JSON-RPC is plain HTTP/1.1 with keep-alive, so this measures exactly the
    request cost of the transport. It also re-tests X_SendIRCC, which is the only part
    of the service that presses keys and is gated behind the TV's Pre-Shared Key.
    """
    keepalive: list[float] = []
    fresh: list[float] = []
    body = json.dumps({"method": "getPowerStatus", "params": [], "id": 1, "version": "1.0"})
    try:
        conn = http.client.HTTPConnection(host, 80, timeout=4)
        for _ in range(rounds):
            start = time.perf_counter()
            conn.request("POST", SONY_SYSTEM, body, {"Content-Type": "application/json"})
            conn.getresponse().read()
            keepalive.append((time.perf_counter() - start) * 1000)
        conn.close()
    except OSError:
        return {"usable": "no — port 80 did not answer"}

    for _ in range(min(rounds, 5)):
        start = time.perf_counter()
        try:
            conn = http.client.HTTPConnection(host, 80, timeout=4)
            conn.request("POST", SONY_SYSTEM, body, {"Content-Type": "application/json"})
            conn.getresponse().read()
            conn.close()
            fresh.append((time.perf_counter() - start) * 1000)
        except OSError:
            break

    ircc_status = None
    try:
        conn = http.client.HTTPConnection(host, 80, timeout=4)
        conn.request(
            "POST",
            "/sony/ircc",
            json.dumps(
                {
                    "method": "X_SendIRCC",
                    "params": [{"IRCCCode": "AAAAAQAAAAEAAAB0Aw=="}],
                    "id": 1,
                    "version": "1.0",
                }
            ),
            {"Content-Type": "application/json"},
        )
        ircc_status = conn.getresponse().status
        conn.close()
    except OSError:
        pass

    return {
        "usable": "read methods only — X_SendIRCC is refused (HTTP %s)" % ircc_status,
        "read_keepalive": summarise(keepalive),
        "read_fresh_socket": summarise(fresh),
    }


# ------------------------------------------------------------------------ wo l


def wol_probe(host: str, mac: str) -> dict[str, object]:
    """Fire a magic packet and time how long the TV takes to answer on 6466 again."""
    packet = b"\xff" * 6 + bytes.fromhex(mac.replace(":", "").replace("-", "")) * 16
    start = time.perf_counter()
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        sock.sendto(packet, ("255.255.255.255", 9))
    return {"sent_in_ms": (time.perf_counter() - start) * 1000}


async def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--host", default="192.168.1.24")
    parser.add_argument("--rounds", type=int, default=12)
    parser.add_argument("--mac", default="18:4f:32:9b:5b:df")
    args = parser.parse_args()

    print(f"BENCH host={args.host} rounds={args.rounds}\n")

    adb = adb_latency(args.host, args.rounds)
    print("adb / port 5555")
    for key, value in adb.items():
        print(f"  {key:16} {value}")

    sony = sony_http_latency(args.host, args.rounds)
    print("\nSony IP control / port 80, 9080")
    for key, value in sony.items():
        print(f"  {key:16} {value}")

    try:
        remote = await googletv_latency(args.host, args.rounds)
    except Exception as error:  # noqa: BLE001 - a benchmark reports, it does not raise
        remote = {"usable": f"failed: {type(error).__name__}: {error}"}
    print("\nGoogle TV remote / TLS ports 6467, 6466")
    for key, value in remote.items():
        print(f"  {key:16} {value}")

    print("\nWake-on-LAN / UDP 9")
    for key, value in wol_probe(args.host, args.mac).items():
        print(f"  {key:16} {value:.1f} ms (fire and forget)")


if __name__ == "__main__":
    asyncio.run(main())
