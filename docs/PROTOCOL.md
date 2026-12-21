# Protocol notes

What this app speaks, and why. The short version: **adb over TCP, implemented from the wire
up**, because that is the transport `D:/plex-tv/TV-DRIVING.md` already proves works on this
TV and iOS ships no adb client.

Target: Sony BRAVIA KD-49X8000C, Android TV 7.0 (API 24), `armeabi-v7a`, adbd listening on
`*:5555` with network debugging enabled.

```
iPhone ── TCP 5555 ── TV adbd ── shell:  input keyevent …
                            └── sync:   RECV /data/local/tmp/screenshot.png
```

## 1. Transport

Plain TCP, no TLS. The TLS flavour of adb (`STLS`, "wireless debugging") only exists on
Android 11+, so it is dead weight here; `STLS` is decoded but never sent.

Every message is a 24-byte little-endian header followed by `payload_length` bytes:

| offset | size | field |
|---|---|---|
| 0 | 4 | `command` (ASCII name read as a little-endian u32) |
| 4 | 4 | `arg0` |
| 8 | 4 | `arg1` |
| 12 | 4 | `payload_length` |
| 16 | 4 | `checksum` |
| 20 | 4 | `magic` = `command ^ 0xFFFFFFFF` |

Commands used: `CNXN 0x4E584E43`, `AUTH 0x48545541`, `OPEN 0x4E45504F`, `OKAY 0x59414B4F`,
`WRTE 0x45545257`, `CLSE 0x45534C43`, `SYNC 0x434E5953`.

Two details that break naive implementations:

* **`checksum` is a sum, not a CRC.** Unsigned 32-bit wrapping sum of the payload bytes.
* **`magic` is a complement check.** A frame whose `magic != command ^ 0xFFFFFFFF` is rejected,
  which is also the cheapest way to tell "adb device" from "something else on port 5555".

We advertise `version = 0x01000001` and `max_payload = 4096` — Android 7's adbd predates the
1 MiB window, and the services used here never need more than that.

## 2. Pairing (AUTH)

1. Host sends `CNXN` with payload `host::`.
2. Device replies `AUTH` `arg0=1` (token) with a 20-byte challenge.
3. Host signs the challenge with **RSA-2048, PKCS#1 v1.5, SHA-1** and sends `AUTH arg0=2`.
   If the TV already knows this key, the next message is `CNXN` — done.
4. Otherwise the device sends another token. The host answers `AUTH arg0=3` with
   `base64(public_key_blob) + " " + "tvremote@ios" + NUL`, and the TV pops up
   *"Allow USB debugging?"* showing **tvremote@ios** as the requesting computer.
   The NUL is mandatory — see *The terminator* below.
5. Approve once with the Sony remote, tick *Always allow*. The TV appends the key to
   `/data/misc/adb/adb_keys`, and every later connect is silent.

The host key lives in the iOS keychain, application tag `dev.pi.tvremote.adb.key`,
`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`. It is generated on first use and never
leaves the device.

### The 524-byte public key blob

adb does not accept a PEM or DER key; it wants Android's internal `RSAPublicKey` struct:

| bytes | content |
|---|---|
| 4 | `modulus_size_words` (64 for RSA-2048) |
| 4 | `n0inv` = `-1 / n mod 2^32`, five Newton iterations |
| 256 | modulus, **little-endian**, 64 u32 limbs |
| 256 | `rr` = `2^4096 mod n`, little-endian |
| 4 | exponent (65537) |

`AndroidRSAPublicKey.swift` builds this from `SecKeyCopyExternalRepresentation` (PKCS#1 DER).
Two traps worth recording:

* On the wire the blob is *little*-endian, but the DER modulus is big-endian: limb *i* is the
  big-endian read of bytes `[(63 - i) * 4 ..< (64 - i) * 4]`. Reading limbs little-endian gives
  a plausible-looking, wrong key, and the TV rejects it silently.
* `n0inv` is the *negated* inverse: `(n0 * n0inv) mod 2^32 == 0xFFFFFFFF`.

The blob is base64-encoded, the requester name is appended after a space, and the whole thing
is **NUL-terminated**.

### The terminator

That last byte is not decoration. `adb_auth_confirm_key` in `system/core/adb/adb_auth_client.cpp`
begins:

```c
if (key[len - 1] != '\0') {
    D("Key must be a null-terminated string");
    return;
}
```

`len` is the packet's `data_length`, so a key sent without the terminator takes that `return`:
the key is never written to the framework socket, SystemServer never raises the dialog, adbd
replies with nothing at all, and the host waits out its grace period against a TV that appears
to have gone to sleep. There is no error on either side — this failure is *silent by
construction*, which is why it cost a build.

`adb` on a PC gets this right by accident of its own convenience: `adb_auth_get_userkey` copies
the `.pub` file, writes `data[size] = '\0'`, and returns `size + 1`.

The requester name matters too: adbd forwards the whole string as `PK<key>` to SystemServer,
which parses base64 up to the first space and prints the remainder as the requesting computer.

## 3. Services

`OPEN` carries the service string in its own payload, so no write window is needed for the
common case:

* `shell:<command>` — the classic (v1) shell service. Output arrives as `WRTE` frames and the
  device closes with `CLSE` when the command exits. This is a **pty**, so `\r\n` is normalised
  and binary output would be corrupted.
* `sync:` — device-side file transfer. After `OKAY`, the host writes a request
  (`"RECV"` + little-endian u32 path length + path) as `WRTE`, and the device replies with
  `DATA` frames, then `DONE` (4-byte id + 4-byte length 0) or `FAIL` (id + length + message).

Invariants the session enforces:

* **Every inbound `WRTE` is answered with `OKAY`.** Without that the device stops after its
  first window and the command appears to hang.
* **Every request has a watchdog.** Shell 30 s, sync 30–60 s, handshake 10 s (90 s once a
  public key has been sent and a human has to press a button on the TV).
* **`CLSE` on completion**, so adbd does not leak the stream on a 1.5 GB device.
* A connection may die at any time (TV sleeps, Wi-Fi roams). `onClose` reports it once, and the
  UI stops pretending to be connected.

## 4. Screenshots

`screencap -p /data/local/tmp/tvremote-screen.png`, then `sync:` `RECV` that path, then
`rm -f`. Not `screencap -p` on stdout: the shell is a pty and would rewrite every `\n` inside
the PNG. `/data/local/tmp` is writable by the adbd shell user; `/sdcard` needs a permission
round trip on this build and is slower.

## 5. Discovery

No mDNS: adb-over-TCP on Android 7 advertises nothing. The app derives its own `/24` from
`getifaddrs` (preferring `en0`) and probes `1…254` on port 5555 with ~24 sockets in flight and
a 1 s timeout each.

A probe stops **one step short** of the handshake:

* send `CNXN` `host::` and read the first reply;
* `AUTH token` → an adb device that does not know us yet (`needsApproval`);
* `CNXN` → an adb device that does (`trusted`, model parsed out of `ro.product.model=`).

This never prompts the TV, because the approval dialog only appears after a public key has been
sent — and a probe never sends one. Sweeping the network several times a day therefore does not
put dialogs on the screen.

## 6. What was deliberately not implemented

* **Sony IRCC** (`POST /sony/ircc` with `X-Auth-PSK`, SOAP `X_SendIRCC`): real, and works, but it
  cannot launch an app by package, take a screenshot, or type text. It is the natural way to add
  IR power-on later if wake-on-LAN proves unreliable from deep standby.
* **Google TV remote protocol v2** (`com.google.android.tv.remote.service`): the modern path, and
  not available on Android TV 7.
* **Wake-on-LAN as a silent retry**: `TVWake.swift` sends the magic packet, but only as an
  explicit step the user takes, because `TV-DRIVING.md` records that this model's NIC often
  ignores it from deep standby — so the app reports what it did instead of pretending the TV
  is awake.

## 7. Panel power: the protocol's own keys are inert here

Measured on the KD-49X8000C over the paired 6466 session (2026-12-17), from the dev box with
`androidtvremote2`:

* `KEYCODE_WAKEUP` (224) sent while the TV reports `is_on == false` (the half-awake network
  standby that Wake-on-LAN leaves it in) changes nothing — `is_on` is still `false` four seconds
  later, and thirty seconds later.
* `KEYCODE_SLEEP` (223) sent while `is_on == true` likewise changes nothing: `is_on` stayed
  `true` for 28 s of polling.
* `KEYCODE_POWER` (26) does move the panel both ways, about three seconds after the frame:
  `is_on` flips and the foreground app is back at the launcher on wake.

So `PanelPower` in the app never sends 223 or 224. It sends 26 — the toggling key — and only
when the TV's own `remote_power` report says the toggle moves the panel towards the requested
state; when the request is already satisfied, or the TV has not reported yet, it presses nothing
and says so in the console.

## 8. Session liveness: the TV pings, and the socket decides when the session ends

Measured on the KD-49X8000C (2026-12-17): once the remote session is up, the TV sends
`remote_ping_request` every five seconds whenever it has nothing else to say, and it expects
`remote_ping_response` carrying the request's `val1` back. The reference client
(`androidtvremote2`) answers each ping and notes that the server closes a connection after three
unanswered ones — roughly fifteen seconds of a client that stops answering. The protocol has no
client-initiated ping: the client can answer the TV and send keys, and it can never ask the TV
whether it is still there.

That makes silence from the TV unreadable. Measured on 2026-12-21 (build 204b437): the TV went
quiet for thirty seconds — it does not answer key injections, and its pings stop when it powers
down or its panel sleeps — and the read loop's own thirty second deadline ended the session with
"the TV did not answer in time", which the app showed as "Session lost: No answer from the TV"
while the person was pressing keys. Earlier, `MessageInbox.next(timeout:)` had been worse still:
the timer was fire-and-forget with no record of which call armed it, so a stale deadline from an
answered receive killed the next waiter.

The session's read loop now waits with `timeout: nil` and no deadline at all. Nothing is lost by
waiting: the TV itself closes a client that stops answering its pings, and the link's kernel
socket is armed with TCP keepalive (15 s idle, then four probes 5 s apart), so a TV that vanished
mid-session becomes a socket error and reports a real closure through the same path. Per-exchange
deadlines remain where they belong — the TLS handshake, pairing steps, and the wait for
`remote_start` after connect — and `MessageInbox` still supports a deadline (with its waiter
identity) for those callers. `TVRemoteTests/InboxTests.swift` pins that a receive with no
deadline waits through silence, that an answered deadline cannot expire a later receive, while a
genuinely silent receive with a deadline still times out.

### A refusal is one message, not the end of the session

`remote_error` (field 3) carries a bool and a copy of the message the TV would not take, and the
reference client does exactly one thing with it: log it. The session carries on, because the
connection is still the TV's to close. The app used to throw on that event out of the read loop,
so one rejected message ended a live session and the pill said "Connection failed" over a link
the TV had not touched — the same symptom as a real drop with none of the cause. The pump now
reports it as `GoogleTVUpdate.note`, which lands in the activity log and changes no state, and
the socket closing is what ends the session if the TV does hang up.

## 9. Reaching the TV over the internet

The remote session is raw mutual TLS on 6466, pairing on 6467, adb on 5555. None of those can
travel through an HTTP proxy or a Cloudflare orange-cloud record: the middlebox has to forward
TCP untouched (a DNS-only record pointing at the home IP with port forwards, or a TCP proxy such
as `nginx stream`). The home uplink is named `tv.2031.lol`, so that name is what a fresh install
points at, while the TV's LAN address stays usable.

The app therefore treats the address as a host plus three ports (`TVEndpoint`):

- the address field accepts `host`, `host:port` or `[v6]:port`; a port typed there is the remote
  session's, so a tunnel that forwards 6466 elsewhere is one line;
- pairing and adb ports are separate fields in the connect sheet, persisted alongside the
  address, because one text field cannot honestly carry three ports;
- probes and waits widen their deadlines for a host that is not on the phone's own network
  (1.5 s → 3 s for a connect follow-up probe, 0.8 s → 2 s while polling, 3 s → 6 s for the manual
  test, 10 s → 20 s per pairing step), and the failure wording for a public name drops the LAN
  advice ("join the TV's Wi-Fi", "wake the TV's Wi-Fi") in favour of the phone's connection and
  the port forward;
- Bonjour discovery, the /24 sweep and Wake-on-LAN are LAN-only by nature and stay best-effort:
  a scan finds the TV on the phone's own network and never over the internet.

One operational trap, learned the hard way: a router port forward names the TV's LAN address,
and the TV takes its address from DHCP. When the lease moved (192.168.1.32 → 192.168.1.11) the
forwards kept pointing at the old one, and the symptom was not "wrong address" but "pairing
shows no code" — the phone dialled `tv.2031.lol`, the router accepted the connection, and then
forwarded it to a host that was no longer the TV. A static lease for the TV is what keeps the
internet path honest; the app cannot see this from the phone, because nothing about the failure
is different from a TV that is switched off.
