#!/usr/bin/env python3
"""Replicate exactly what the iOS app's adb client does, from the dev box.

The app's adb session (TVRemote/ADB/ADBDevice.swift) is a hand-written client, so when the
phone says the shell session keeps dying after "Allow USB debugging?" there are two suspects:
the TV's adbd, or our frames. This speaks the same protocol with the same numbers — version
0x01000001, maxPayload 4096, checksum on, the NUL-terminated public key field — and narrates
every frame with a timestamp, so the TV's own behaviour is visible without the phone.

    python scripts/adb-probe.py                     # handshake only, then sit still
    python scripts/adb-probe.py --shell "echo hi"   # ...then run a command and read it

The key is ~/.android/adbkey (an adb key this box already has), so if the TV remembers it the
handshake is silent; otherwise the TV will show its dialog and the script waits for a human.
"""

import argparse
import base64
import socket
import struct
import sys
import time

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding

VERSION = 0x01000001
MAX_PAYLOAD = 4096

A_CNXN = 0x4E584E43
A_AUTH = 0x48545541
A_OPEN = 0x4E45504F
A_OKAY = 0x59414B4F
A_CLSE = 0x45534C43
A_WRTE = 0x45545257

AUTH_TOKEN, AUTH_SIGNATURE, AUTH_RSAPUBLICKEY = 1, 2, 3


def adb_string(text):
    return text.encode() + b"\0"


def encode(cmd, arg0, arg1, payload):
    checksum = sum(payload) & 0xFFFFFFFF
    return struct.pack("<IIIIII", cmd, arg0, arg1, len(payload), checksum,
                       cmd ^ 0xFFFFFFFF) + payload


def hexdump(data, limit=48):
    head = data[:limit].hex()
    return head + ("...(%d bytes)" % len(data) if len(data) > limit else "")


class Session:
    def __init__(self, sock):
        self.sock = sock
        self.buf = b""
        self.t0 = time.time()

    def log(self, line):
        print("[%6.2f] %s" % (time.time() - self.t0, line), flush=True)

    def send(self, cmd, arg0, arg1, payload=b""):
        self.sock.sendall(encode(cmd, arg0, arg1, payload))

    def read_exact(self, n):
        while len(self.buf) < n:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise EOFError("the TV closed the connection")
            self.buf += chunk
        out, self.buf = self.buf[:n], self.buf[n:]
        return out

    def recv(self):
        header = self.read_exact(24)
        cmd, arg0, arg1, length, checksum, magic = struct.unpack("<IIIIII", header)
        payload = self.read_exact(length) if length else b""
        return cmd, arg0, arg1, payload

    def wait(self, timeout):
        self.sock.settimeout(timeout)
        return self.recv()


NAMES = {A_CNXN: "CNXN", A_AUTH: "AUTH", A_OPEN: "OPEN", A_OKAY: "OKAY",
         A_CLSE: "CLSE", A_WRTE: "WRTE"}


def name(cmd):
    return NAMES.get(cmd, "0x%08X" % cmd)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="192.168.1.32")
    ap.add_argument("--port", type=int, default=5555)
    ap.add_argument("--key", default=None, help="defaults to ~/.android/adbkey")
    ap.add_argument("--shell", action="append", default=[],
                    help="shell command to run once connected (repeatable)")
    ap.add_argument("--idle", type=float, default=15.0,
                    help="seconds to sit still after the last command, watching for a drop")
    args = ap.parse_args()

    import os
    home = os.path.expanduser("~")
    key_path = args.key or os.path.join(home, ".android", "adbkey")
    pub_path = key_path + ".pub"
    with open(key_path, "rb") as fh:
        private = serialization.load_pem_private_key(fh.read(), password=None)
    with open(pub_path, "r") as fh:
        pub_field = fh.read().strip()

    sock = socket.create_connection((args.host, args.port), timeout=10)
    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    s = Session(sock)
    s.log("connected to %s:%d" % (args.host, args.port))

    s.send(A_CNXN, VERSION, MAX_PAYLOAD, adb_string("host::"))
    s.log("-> CNXN version=0x%08x maxpayload=%d host::" % (VERSION, MAX_PAYLOAD))

    signed = False
    pub_attempts = 0
    remote_id = None
    while True:
        try:
            cmd, arg0, arg1, payload = s.wait(90 if pub_attempts else 12)
        except socket.timeout:
            s.log("TIMEOUT waiting for the TV (no dialog answered?)")
            return 2
        s.log("<- %s arg0=%d arg1=%d len=%d %s" % (name(cmd), arg0, arg1, len(payload),
                                                   hexdump(payload, 32)))
        if cmd == A_CNXN:
            s.log("banner: %r" % payload.split(b"\0")[0].decode("utf-8", "replace"))
            break
        if cmd == A_AUTH and arg0 == AUTH_TOKEN:
            if not signed:
                sig = private.sign(payload, padding.PKCS1v15(), hashes.SHA1())
                s.log("   signature: %d bytes, sha1 pkcs1v15" % len(sig))
                s.send(A_AUTH, AUTH_SIGNATURE, 0, sig)
                s.log("-> AUTH signature")
                signed = True
            else:
                pub_attempts += 1
                if pub_attempts > 3:
                    s.log("the TV rejected the key three times; giving up")
                    return 3
                s.log("   awaiting a human to press Allow on the TV...")
                s.send(A_AUTH, AUTH_RSAPUBLICKEY, 0, adb_string(pub_field))
                s.log("-> AUTH rsaPublicKey (%d bytes field)" % (len(pub_field) + 1))
        elif cmd == A_CLSE:
            s.log("the TV closed the connection during the handshake")
            return 4

    next_id = 1
    for command in args.shell:
        local = next_id
        next_id += 1
        s.send(A_OPEN, local, 0, adb_string("shell:" + command))
        s.log("-> OPEN local=%d shell:%s" % (local, command))
        # read until CLSE for this stream
        while True:
            cmd, arg0, arg1, payload = s.wait(20)
            if cmd == A_OKAY:
                s.log("<- OKAY arg0=%d arg1=%d" % (arg0, arg1))
                remote_id = arg1
            elif cmd == A_WRTE:
                s.log("<- WRTE arg0=%d arg1=%d len=%d %r" % (arg0, arg1, len(payload),
                                                            payload[:80]))
                s.send(A_OKAY, arg0, arg1)
            elif cmd == A_CLSE:
                s.log("<- CLSE arg0=%d arg1=%d  (stream done)" % (arg0, arg1))
                break
            else:
                s.log("<- %s arg0=%d arg1=%d len=%d" % (name(cmd), arg0, arg1, len(payload)))

    s.log("idle for %.0fs, watching for the TV to drop us..." % args.idle)
    sock.settimeout(args.idle)
    try:
        cmd, arg0, arg1, payload = s.recv()
        s.log("<- %s arg0=%d arg1=%d len=%d %s" % (name(cmd), arg0, arg1, len(payload),
                                                  hexdump(payload, 32)))
    except socket.timeout:
        s.log("still connected after %.0fs of silence" % args.idle)
    except EOFError as error:
        s.log("DROPPED: %s" % error)
        return 5
    s.log("closing our side")
    return 0


if __name__ == "__main__":
    sys.exit(main())
