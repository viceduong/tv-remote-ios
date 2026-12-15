"""Connect to the TV's remote port and log every message it sends, with timestamps.

Answers the question the app's idle timer depends on: does this TV really ping every
five seconds, or does a healthy session sometimes sit silent for longer than 30 s?
"""

import asyncio
import sys
import time

from androidtvremote2 import AndroidTVRemote
from androidtvremote2.remotemessage_pb2 import RemoteMessage
import androidtvremote2.remote as remote_mod


async def main() -> int:
    host = sys.argv[1] if len(sys.argv) > 1 else "192.168.1.32"
    seconds = float(sys.argv[2]) if len(sys.argv) > 2 else 14.0
    client = AndroidTVRemote("pi-harness", "dist/paircert/cert.pem",
                             "dist/paircert/key.pem", host)
    orig = remote_mod.RemoteProtocol._handle_message
    started = time.time()

    def sniff(self, raw):
        msg = RemoteMessage()
        msg.ParseFromString(raw)
        names = [field.name for field, _ in msg.ListFields()]
        print(f"{time.time() - started:6.2f}s  received {names}  raw={raw.hex()}", flush=True)
        return orig(self, raw)

    remote_mod.RemoteProtocol._handle_message = sniff

    def lost(exc):
        print(f"{time.time() - started:6.2f}s  CONNECTION LOST {exc}", flush=True)

    client.add_is_available_updated_callback(lambda up: lost(f"available={up}"))
    await client.async_connect()
    print(f"{time.time() - started:6.2f}s  connected, watching for {seconds:.0f}s", flush=True)
    await asyncio.sleep(seconds)
    client.disconnect()
    print("done", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))
