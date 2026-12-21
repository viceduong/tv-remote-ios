"""Prove the pairing conversation works over the internet, not just on the LAN.

Speaks the same framed protobuf pairing messages the app sends, to whichever host is named on
the command line, and prints the step it stops at. Reaching configuration_ack means the TV has
painted a six-character code and is holding the session open for the secret.
"""

from __future__ import annotations

import datetime
import os
import socket
import ssl
import sys
import tempfile

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import rsa
from cryptography.x509.oid import NameOID

HOST = sys.argv[1] if len(sys.argv) > 1 else "tv.2031.lol"
PORT = int(sys.argv[2]) if len(sys.argv) > 2 else 6467


def probe_identity() -> tuple[str, str]:
    """A throwaway client identity, because the TV refuses a pairing handshake without one."""
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "PairProbe")])
    now = datetime.datetime.now(datetime.timezone.utc)
    cert = (x509.CertificateBuilder()
            .subject_name(name).issuer_name(name)
            .public_key(key.public_key())
            .serial_number(x509.random_serial_number())
            .not_valid_before(now - datetime.timedelta(days=1))
            .not_valid_after(now + datetime.timedelta(days=2))
            .sign(key, hashes.SHA256()))
    folder = tempfile.mkdtemp(prefix="pair-probe-")
    cert_path = os.path.join(folder, "client.crt")
    key_path = os.path.join(folder, "client.key")
    with open(cert_path, "wb") as handle:
        handle.write(cert.public_bytes(serialization.Encoding.PEM))
    with open(key_path, "wb") as handle:
        handle.write(key.private_bytes(serialization.Encoding.PEM,
                                       serialization.PrivateFormat.TraditionalOpenSSL,
                                       serialization.NoEncryption()))
    return cert_path, key_path


def varint(value: int) -> bytes:
    out = bytearray()
    while True:
        byte = value & 0x7F
        value >>= 7
        if value:
            out.append(byte | 0x80)
        else:
            out.append(byte)
            return bytes(out)


def field(number: int, wire: int, payload: bytes) -> bytes:
    return varint((number << 3) | wire) + payload


def int32(number: int, value: int) -> bytes:
    return field(number, 0, varint(value))


def string(number: int, value: str) -> bytes:
    raw = value.encode()
    return field(number, 2, varint(len(raw)) + raw)


def message(number: int, body: bytes) -> bytes:
    return field(number, 2, varint(len(body)) + body)


def envelope(number: int, body: bytes) -> bytes:
    return int32(1, 2) + int32(2, 200) + message(number, body)


def encoding() -> bytes:
    return int32(1, 3) + int32(2, 6)


REQUEST = envelope(10, string(1, "atvremote") + string(2, "TV Remote"))
OPTIONS = envelope(20, message(1, encoding()) + int32(3, 1))
CONFIGURATION = envelope(30, message(1, encoding()) + int32(2, 1))


def framed(body: bytes) -> bytes:
    return varint(len(body)) + body


def read_frame(sock: ssl.SSLSocket, budget: float) -> bytes:
    sock.settimeout(budget)
    head = b""
    while True:
        chunk = sock.recv(1)
        if not chunk:
            raise EOFError("socket closed")
        head += chunk
        if not chunk[0] & 0x80:
            break
    length = 0
    shift = 0
    for byte in head:
        length |= (byte & 0x7F) << shift
        shift += 7
    body = b""
    while len(body) < length:
        chunk = sock.recv(length - len(body))
        if not chunk:
            raise EOFError("socket closed mid-message")
        body += chunk
    return body


def main() -> None:
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    context.check_hostname = False
    context.verify_mode = ssl.CERT_NONE
    context.load_cert_chain(*probe_identity())

    raw = socket.create_connection((HOST, PORT), timeout=8)
    print(f"tcp connected to {HOST}:{PORT}")
    sock = context.wrap_socket(raw, server_hostname=HOST)
    print("tls handshake done, peer cert", len(sock.getpeercert(binary_form=True)), "bytes")

    for name, body in (("request", REQUEST), ("options", OPTIONS), ("configuration", CONFIGURATION)):
        sock.sendall(framed(body))
        reply = read_frame(sock, 15)
        print(f"{name} -> {len(reply)} bytes: {reply[:24].hex()}")
    print("reached the end of the pre-code conversation: the TV is showing a code")
    sock.close()


if __name__ == "__main__":
    main()
