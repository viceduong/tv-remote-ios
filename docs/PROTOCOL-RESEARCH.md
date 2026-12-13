# Which protocol should drive this TV

The question was "the best, most stable, most responsive protocol". Answering it needs
three things kept apart: what a protocol *can* do, what it costs *per key press*, and how
likely it is to still work in six months. This note measures the first two on the actual
television and cites evidence for the third.

Everything below was measured from the Windows machine on the same LAN, with
`scripts/protocol-bench.py`, against the TV as it is wired today.

## The television, as it actually is

| | |
|---|---|
| Model | Sony BRAVIA KD-49X8000C ("BRAVIA 4K 2015") |
| Platform | Android TV 7.0, API 24, armeabi-v7a, no Play Store guarantees |
| Remote service | `com.google.android.tv.remote.service` **7.00.999235495** |
| Address now | `192.168.1.32`, Ethernet, MAC `AC-9B-0A-BA-AC-8D` |
| Address before | `192.168.1.24`, Wi-Fi, MAC `18-4F-32-9B-5B-DF` |
| Open ports | 80, 9080 (Sony IP control), 5555 (adbd), 52323 (DIAL/UPnP), 6466, 6467 (Remote v2) |
| Closed ports | 8009 (Google Cast) — this set does not offer casting |

Two facts fall out of that table and both matter more than any protocol detail:

1. **The address follows the interface.** Moving the TV from Wi-Fi to Ethernet changed
   both its IP and its MAC. Anything that stores an IP — the app as it stands, the wake
   script — silently points at nothing afterwards. Discovery has to be by name
   (`_androidtvremote2._tcp` → `KD-49X8000C`) and the MAC has to be the MAC of the
   interface currently in use.
2. **SSDP cannot identify this TV.** A `ssdp:all` search returns its description with
   `SERVER: FedoraCore/2 UPnP/1.0 MINT-X/1.8.1` — a Linux distro string, no "Sony",
   no model. mDNS announces `KD-49X8000C._androidtvremote2._tcp.local.` instead. So the
   discovery code should trust mDNS and treat SSDP as a fallback that can only report an
   address.

## The candidates

| # | Transport | What it is |
|---|---|---|
| 1 | **Android TV Remote v2** | TLS 6467 to pair, 6466 to control; protobuf messages; the protocol behind the Google TV phone app |
| 2 | adb | TCP 5555, RSA-approved host key, then `input keyevent` / `am start` / `screencap` |
| 3 | Sony IP control | HTTP JSON-RPC `X_SendIRCC` on 80/9080, IR codes replayed over IP |
| 4 | Sony DIAL / UPnP | HTTP on 52323, launches apps, nothing else |
| 5 | Google Cast | TCP 8009 — **closed on this TV** |
| 6 | Wake-on-LAN | UDP 9 magic packet, power-on only |

## Measured on the TV (Ethernet, 40 rounds)

| Transport | Connection cost | Per-exchange cost | Key press → visible effect | Usable? |
|---|---|---|---|---|
| Android TV Remote v2 | **96 ms** (TLS + configure) | ~1 protobuf write | **median 24.4 ms, p95 31.4 ms** (min 19.0, max 33.7) | yes |
| adb | — | median 16.3 ms one CNXN⇄AUTH exchange | not measurable: needs approval | **no** — the TV refuses commands |
| Sony IP control | 12–28 ms per HTTP request | median 10.9 ms per request | not measurable: `X_SendIRCC` → **HTTP 403** | read-only |
| Wake-on-LAN | 0.3 ms to send | — | power-on only | yes, for power |

Read those rows the way a user feels them:

* **The remote protocol's 24 ms is the whole loop** — write the key, the TV's input stack
  acts on it, and the TV pushes the resulting volume level back. Nothing else on this
  list can be timed end to end, because nothing else on this list can press a key.
* **adb's 16 ms is only the framing round trip.** A key press is not one exchange: it is
  `input keyevent`, which starts a shell and a Java process on a 2015 ARM TV. That cost is
  the well-known `adb shell input` delay — around a second on hardware of this vintage —
  and it is why projects that need low latency avoid it (see the scrcpy issue on `adb
  shell input tap` latency, and the Fire TV remote integration that advertises "~15 ms"
  precisely because it is *not* shelling out).
* **Sony IP control is fast at the HTTP layer and useless in practice**: the read methods
  answer without authentication, but the one method that presses keys is gated behind a
  Pre-Shared Key that has to be typed into Settings, and it then runs the code through
  the TV's IR receiver path — an emulated infrared remote, with no state feedback.
* **One miss in 40 rounds** on the remote protocol is worth recording: when the volume key
  is pressed faster than the TV ramps, it does not always emit a status message per press.
  State should be read from the latest pushed value, never inferred from "I sent one".

## What the evidence says about stability

The remote protocol is the one Google itself ships in the Google TV app, and it is the
one Home Assistant recommends: its `androidtv_remote` integration is rated Platinum and
is described as "Remote Protocol (recommended)", with the ADB integration kept as the
alternative; a 2025 core PR consolidating the two keeps that ordering. It needs no
developer options, no key approval, and no root — it is the only candidate here that
survives a TV restart without user action, which is exactly what adb failed to do on this
set (the "Allow USB debugging?" dialog returns on every app relaunch, so approval never
reaches `/data/misc/adb/adb_keys`).

Its failure modes are known and are all addressable in our client, which is what "stable"
means once the choice is made:

| Behaviour (from the service's own code, build 7.00.999235495) | What the client must do |
|---|---|
| The TV pings every 5 s while active and drops a client after three late answers (1.5 s budget) | Answer pings promptly; reconnect on foreground rather than expecting a suspended socket to survive |
| A requested feature bit that the TV did not offer → error 3 and disconnect | Negotiate only the intersection of offered features |
| Pairing hashes **both RSA certificates' modulus and exponent** | The client identity must be **RSA**, not EC |
| On pairing the TV deletes any trusted certificate with the same subject DN | Give every install a **unique CN** (append a UUID), or a re-install silently evicts the previous one |
| Failed pairings make the TV refuse TLS for 30 s at the fifth attempt, doubling thereafter | Do not retry pairing in a loop; surface a wait |
| TLS 1.0/1.1 and all `_CBC_` suites disabled | TLS 1.2+ with AEAD only (iOS 15 negotiates 1.3, which this TV accepted in testing) |
| App links fail with error 7 and close the connection for links no app handles | Prefer `https://play.google.com/apps/launch?id=<pkg>` with the Play Store package, or an app's own scheme |
| Clearing the Remote Service app data wipes the paired certificate | Treat "TLS handshake fails on 6466" as "re-pair", not as a network fault |

The remote protocol also cannot be trusted to power the TV on from deep standby, which is
why Wake-on-LAN stays: mDNS only advertises the TV while its network stack is up, and a
set that is truly off needs the magic packet first. Send it to the **Ethernet** MAC
(`AC-9B-0A-BA-AC-8D`), not the Wi-Fi one.

Sources: [libremote PROTOCOL.md](https://github.com/sonalder-darlene/libremote-android-tv/blob/main/PROTOCOL.md)
(static analysis of service 7.00.999235495 — the exact build this TV runs),
[androidtvremote2](https://github.com/tronikos/androidtvremote2),
[Home Assistant Android TV Remote](https://www.home-assistant.io/integrations/androidtv_remote/),
[HA core PR #158014](https://github.com/home-assistant/core/pull/158014),
[scrcpy #231 on `adb shell input` latency](https://github.com/Genymobile/scrcpy/issues/231).

## Verdict

**Android TV Remote v2 is the transport.** It is the only candidate that is fast
(24 ms), authorised once instead of every launch, independent of developer options, and
able to both read and set state. So the app should treat it as primary and adb as an
optional extra behind an explicit switch.

| Transport | Verdict |
|---|---|
| Android TV Remote v2 | **Primary.** ~24 ms key-to-effect, one-time pairing, push state, works after reboot |
| adb | **Secondary, opt-in.** Unbeatable for `am start`, `screencap`, shell; unusable as the remote because approval does not persist here and `input keyevent` is ~an order of magnitude slower |
| Sony IP control (IRCC) | **Rejected.** 403 without a user-set PSK, and even with one it is emulated IR: no state, no app list, slower |
| Sony DIAL | **Rejected as a remote.** Launch-only; keep the URL form as a fallback for app launching |
| Google Cast | **Unavailable.** Port 8009 closed |
| Wake-on-LAN | **Kept.** Power-on path only, Ethernet MAC |

## What this means for the iOS app

The transport is clear; the implementation risk is entirely in the client identity,
because the TV will not talk to us without one.

* **Key and certificate**: RSA 2048, `CommonName` = client name plus a per-install suffix,
  self-signed, valid ten years, exported as DER. X.509 has to be encoded by hand — there
  is no OpenSSL on iOS — so this is the piece to build carefully and test against a known
  good encoding first.
* **Turning that into a `SecIdentity`** is the fiddly part, and worth stating plainly
  because the obvious API does not exist on iOS: `SecIdentityCreateWithCertificate` is
  macOS-only, while `sec_identity_create_with_certificates` needs a `SecIdentity` already.
  Two workable routes:
  1. Build a PKCS#12 in-app and `SecPKCS12Import` it — public API, returns
     `kSecImportItemIdentity` directly. More encoding work (the PFX structure), no
     non-public symbols.
  2. `SecIdentityCreate(allocator, certificate, privateKey)`, declared in Apple's
     `SecIdentity.h` and available on iOS since 2.0, which does exactly this in one call.
     It is a non-public symbol, which matters only for App Store review — irrelevant for a
     sideloaded personal build, and it keeps the risky part to a single line.
* **TLS**: `NWProtocolTLS` with `sec_protocol_options_set_local_identity`. The TV's own
  certificate is self-signed, so verification must be replaced — accept it, or pin the
  certificate captured during pairing.
* **Framing**: every message is a varint length prefix plus a protobuf body; the reader
  must tolerate a split landing inside the varint.
* **Lifecycle**: connect on foreground (96 ms), answer pings, disconnect on background,
  and never hold a socket open expecting iOS to keep it alive.

## Reproducing the numbers

```
python scripts/protocol-bench.py --host 192.168.1.32 --rounds 40
```

The script measures each transport only in the ways it can be used: adb up to the AUTH
boundary, Sony IP control on the read methods it will answer, and the remote protocol end
to end through the TV's own volume feedback. It leaves the volume where it found it.
