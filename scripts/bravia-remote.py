"""Drive a Sony BRAVIA from the network, so a dialog can be answered without the remote.

The BRAVIA exposes Sony's IP control on port 80. `system#getRemoteControllerInfo` lists
the key table and `ircc#X_SendIRCC` presses one of those keys, which is exactly what the
physical remote sends over infrared. On the TVs seen here that endpoint answers with no
PSK, so the remote's only role — navigating a modal system dialog — can be played from a
machine on the same LAN.

  python scripts/bravia-remote.py codes                     # the key table
  python scripts/bravia-remote.py send Down Confirm         # press keys in order
  python scripts/bravia-remote.py approve --dry-run         # the adb-approval sequence
  python scripts/bravia-remote.py --host 192.168.1.24 codes  # a different BRAVIA

`approve` presses what the "Allow USB debugging?" dialog needs: focus is pinned to the
top with repeat Up (extra presses saturate and do nothing once the first item has it),
Confirm ticks "Always allow from this computer", then repeat Down pins focus to the last
focusable — the positive button, Cancel being earlier in the traversal — and Confirm
accepts. Ticking the box is what writes the key to /data/misc/adb/adb_keys; without it
the authorisation lives only as long as that one session.
"""

from __future__ import annotations

import argparse
import json
import sys
import urllib.error
import urllib.request

DEFAULT_HOST = "192.168.1.24"
KEY_TIMEOUT = 3.0


def call(host: str, service: str, method: str, params=(), version: str = "1.0",
         timeout: float = KEY_TIMEOUT) -> dict:
    """POST one Sony JSON-RPC call and return the decoded body."""
    url = f"http://{host}/sony/{service}"
    body = json.dumps({"method": method, "params": list(params), "id": 1, "version": version})
    request = urllib.request.Request(
        url, data=body.encode("utf-8"), headers={"Content-Type": "application/json"}
    )
    with urllib.request.urlopen(request, timeout=timeout) as response:
        text = response.read().decode("utf-8", "replace")
    try:
        return json.loads(text)
    except json.JSONDecodeError:
        return {"unparsed": text}


def key_table(host: str) -> dict[str, str]:
    """Map each remote button name to the base64 IRCC code the TV expects."""
    reply = call(host, "system", "getRemoteControllerInfo")
    result = reply.get("result") or []
    if len(result) < 2 or not isinstance(result[1], list):
        raise SystemExit(f"the TV did not return a key table: {reply}")
    return {item["name"]: item["value"] for item in result[1] if "name" in item and "value" in item}


def press(host: str, keys: dict[str, str], names: list[str]) -> int:
    """Press each named key in order, reporting the TV's answer for each."""
    failures = 0
    for name in names:
        code = keys.get(name)
        if code is None:
            print(f"{name}: not in this TV's key table", file=sys.stderr)
            failures += 1
            continue
        try:
            reply = call(host, "ircc", "X_SendIRCC", [code])
            answer = "ok" if reply.get("result") == [] or "result" in reply else reply
        except urllib.error.HTTPError as error:
            answer = f"HTTP {error.code} {error.read().decode('utf-8', 'replace').strip()[:80]}"
            failures += 1
        except (urllib.error.URLError, TimeoutError) as error:
            answer = f"unreachable: {error}"
            failures += 1
        print(f"{name:<10} {answer}")
    return failures


APPROVAL_SEQUENCE = ["Up"] * 4 + ["Confirm"] + ["Down"] * 5 + ["Confirm"]


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("action", choices=["codes", "send", "approve"])
    parser.add_argument("--host", default=DEFAULT_HOST, help=f"TV address (default {DEFAULT_HOST})")
    parser.add_argument("keys", nargs="*", help="button names, for send")
    parser.add_argument("--dry-run", action="store_true", help="print the sequence, press nothing")
    arguments = parser.parse_args(argv)

    keys = key_table(arguments.host)

    if arguments.action == "codes":
        for name in sorted(keys):
            print(f"{name:<22} {keys[name]}")
        return 0

    if arguments.action == "approve":
        sequence = APPROVAL_SEQUENCE
    else:
        sequence = arguments.keys
        if not sequence:
            parser.error("send needs at least one key name")
        unknown = [name for name in sequence if name not in keys]
        if unknown:
            parser.error(f"unknown key(s): {', '.join(unknown)}")

    print(f"{arguments.host}: {' '.join(sequence)}")
    if arguments.dry_run:
        return 0
    return 1 if press(arguments.host, keys, sequence) else 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
