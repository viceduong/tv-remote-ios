# TV Remote

An iPhone remote for the Sony BRAVIA in the living room, over Wi-Fi. It drives the TV exactly
the way `D:/plex-tv/TV-DRIVING.md` does — **adb over TCP port 5555** — with the adb host
protocol implemented inside the app, since iOS has no adb client and the TV offers no modern
remote API (Android TV 7.0 predates the Google TV remote protocol v2).

```
iPhone ── TCP 5555 ── BRAVIA KD-49X8000C (Android TV 7.0)
        adb: CNXN / AUTH(RSA) / OPEN shell: / OPEN sync:
```

- D-pad (arrows repeat while held), back/home/menu/info, media transport, hold-to-repeat volume, wake/sleep
- App launcher by package (`monkey -c android.intent.category.LEANBACK_LAUNCHER`)
- Plex library deep links (`plex://libraries/<id>/source/<n>/<library|recommended>`)
- Live status: foreground app, power state, playback state — one `adb shell` round trip
- Screenshot of what is on screen
- Keyboard entry (`input text`), because searching a library with a D-pad is miserable
- Network scan for the TV (Bonjour first, then a /24 sweep on port 5555), since its address
  is DHCP and has already moved twice
- Wake-on-LAN as its own step: **Wake it now** in the connect sheet broadcasts a magic
  packet to the TV's MAC and polls until adbd answers, then says whether the TV came back. A
  scan also wakes the TV, but only when it is not already answering. Needs *Remote start* on
  the TV, and is unreliable from deep standby on this model
- Tells you *why* a scan came up empty — permission withheld, port closed, no route, nothing
  there — instead of the same "nothing found" for all four
- Raw `adb shell` console for everything without a button
- Reaches the TV from anywhere through `tv.2031.lol` (or any host, with `host:port` and
  separate pairing / adb port overrides for a tunnel), as well as at its LAN address

Protocol details, including the adb wire format and the 524-byte Android public key blob, are
in [docs/PROTOCOL.md](docs/PROTOCOL.md).

## Build

The app is plain SwiftUI with no third-party dependencies; the deployment target is **iOS 15.0**
(it is built to run on an iPhone on 15.6.1), and it needs Xcode 16+ (the project uses a
file-system-synchronized group).

Staying on SwiftUI 3 is a deliberate constraint, not an oversight: the UI avoids `@Observable`,
`NavigationStack`, `Grid`, `presentationDetents` and `.scrollIndicators` — all iOS 16/17 — in
favour of `ObservableObject`/`@Published`, `NavigationView`, hand-built stacks, plain `.sheet`
and `ScrollView(showsIndicators:)`. Nothing else in the app touches API newer than iOS 15:
Swift concurrency, `NWConnection` and `SecKey` are all back-deployed far enough.

| iOS | Works | How to install |
| --- | --- | --- |
| 15.0 – 15.8 | yes — the target | Sideloadly / AltStore / SideStore / Xcode |
| 16.0 – 18.x | yes | same |
| 15.0 – 16.6.1 | yes — also 17.0 on TrollStore | TrollStore (permanent signing) |

The `.ipa` is produced unsigned; a free Apple ID signs it for 7 days, a paid one for a year.

```bash
# macOS, Xcode 16+
brew install xcodegen        # optional; project.yml is the canonical definition
./scripts/build-ipa.sh       # → build/TVRemote.ipa (unsigned)
```

Without a Mac, push to GitHub and take the artifact from the **build-ipa** workflow
(*Actions ▸ build-ipa ▸ TVRemote-ipa*). That workflow installs XcodeGen and builds with
`CODE_SIGNING_ALLOWED=NO`, so it needs no certificates.

`scripts/fetch-ipa.py` does that download for you — it follows the newest run to completion,
then pulls the artifact and unpacks `TVRemote.ipa`:

```bash
python scripts/fetch-ipa.py                       # newest run on main → dist/TVRemote.ipa
python scripts/fetch-ipa.py --run 47636464442      # a specific run
python scripts/fetch-ipa.py --no-watch --branch main
```

It authenticates with the token git already stores for `github.com` (the one `git push` uses),
so there is no second secret to manage, and it only needs `repo` scope. Note that the artifact
endpoint redirects to signed blob storage, and forwarding the API token across that redirect
earns a `401` — hence the hand-rolled redirect handling inside the script.

### Sideload

The `.ipa` is unsigned, so sign it with your own identity:

- **Sideloadly / AltStore / SideStore** — drag the `.ipa` in, use a free Apple ID (re-sign every
  7 days) or a paid one (1 year).
- **Xcode** — open `TVRemote.xcodeproj`, set your team, run on the device.
- **TrollStore** (iOS 14.0–16.6.1, where it applies) — no signing at all.

Bundle id `dev.pi.tvremote`. If you change it, also change the keychain tag in
`TVRemote/ADB/ADBKey.swift` only if you want the TV to treat the phone as a *new* host — the tag,
not the bundle id, is what identifies this remote to the TV.

## First run

1. **On the TV:** enable network debugging — *Settings ▸ Device ▸ About ▸ tap **Build** five
   times*, then *Developer options ▸ Network debugging ▸ On*. Note the address under
   *Settings ▸ Device ▸ Network*. For waking it over the network, also turn on *Settings ▸
   Network ▸ Remote start ▸ On*, and check the MAC address the app shows under **Wake the
   TV** — an empty field is filled in from the TV on the first connect, and **Ask the TV for its
   MAC** asks again on purpose (that opens an adb shell session, so the TV may show its *Allow
   USB debugging?* dialog).
2. **In the app:** open the status pill. If the TV is off, press **Wake it now** first, then
   **Search for the TV**; or type the address straight in once you know it. iOS will ask for
   **Local Network** access the first time — allow it. Denying it does not fail loudly: every
   connection simply never connects, so the scan reports an empty network forever.
3. **On the TV:** an *Allow USB debugging?* dialog appears showing **tvremote@ios** only when
   the app needs a shell session — launching apps, screenshots, the console, or learning the MAC
   for an empty wake field. The remote session itself needs no adb, so a plain connect raises no
   dialog and neither does switching away from the app and back. Accept it with the Sony remote
   and tick *Always allow*; no dialog within 20 s means the key never reached the TV, and the
   card says which setting to toggle.

Step 3 happens once per TV. The phone keeps an RSA-2048 key in the iOS keychain and the TV keeps
the matching entry in `/data/misc/adb/adb_keys`.

The keychain can hold a *public* half under the same tag as the private key — a key that
exists, decodes, and cannot sign — so nothing trusts a stored key by inspection: the app reads
the private item by class, proves it signs a throwaway challenge before opening a socket, and
replaces it (asking for a fresh approval on the TV) if it cannot.

### When a connection fails

A failed connect opens a **Why it failed** card with selectable text and a **Copy** button. It
has three parts: the error, the notes the socket reported (which interface and local address
it went out on, and whether it went through a tunnel), and one probe of the TV from the phone
to say whether the TV answers at all. "The session failed" and "nothing is reachable" read
identically on screen and want opposite fixes, so the last line names which one it is.

The same card — and the *First time* hint — shows `commit <sha>`, the build stamp. If it is
missing or is not the build you meant to install, you are running an older app.

## Layout

```
TVRemote/
  ADB/     the transport: wire format, RSA identity, session, sync pulls
  TV/      what to say to the TV: keys, commands, apps, discovery, controller
  UI/      five panels over that controller
  Assets.xcassets, TVRemoteApp.swift
Support/Info.plist          local-network permission, dark only, no encryption exemption needed
project.yml                 canonical project definition (XcodeGen)
scripts/                    build-ipa.sh, fetch-ipa.py, make-icon.py, check-braces.py,
                            plus the LAN/adb diagnostics from a PC: find-tv.py,
                            replay-handshake.py, manual-wake.py, wake-bound.py,
                            ssdp-look.py, mdns-browse.py, who-is-on-the-lan.py,
                            fingerprint-host.py
docs/PROTOCOL.md            adb wire format, pairing, sync, discovery
```

Design notes worth knowing before editing:

* **`ADBDevice` is an actor** owning one `NWConnection`; every request is a local-stream id with
  its own continuations and watchdog. There is no shared adb server, so a command can never leak
  to another device on the LAN — the connection *is* the selector, which is the exact hazard
  `TV-DRIVING.md` warns about on a PC.
* **Key presses are queued and paced** (≈120 ms apart, queue capped at 3, excess dropped). The TV
  is a 1.5 GB 2015 SoC; events sent faster than its input pipeline drains are simply lost, which
  reads as "the remote lags".
* **Status refresh is one round trip.** `echo @F; …; echo @W; …; echo @P; …` in a single shell
  command, because each `dumpsys` call costs about a second over Wi-Fi.
* **Nothing retries.** If the TV went to sleep, the honest answer is an error in the log, not a
  command silently replayed a second later.

## Troubleshooting

| Symptom | Cause |
|---|---|
| "Approve on the TV" never resolves | The dialog is behind the current app — press Home on the Sony remote. If it never appears at all, adbd dropped the key: builds before `e23abb6`+NUL sent the public key without the NUL terminator `adb_auth_confirm_key` requires, so the TV was never asked. The card now says so after 20 s; toggling *Developer options ▸ Network debugging* off and on forces a fresh request |
| "The TV refused this key" | Approval was declined three times; reconnect and accept the dialog |
| "This iPhone is not on Wi-Fi" | Scanning needs a Wi-Fi `en0` address; cellular-only cannot reach the TV |
| Keys work, screenshots time out | `screencap` on this SoC takes 2–4 s; it is slower than the 30 s guard only if the TV is asleep |
| Plex fails to load posters | The TV clock reset after a power cut — use *Plex ▸ Maintenance ▸ Re-sync the TV clock* |
| TV unreachable after a router reboot | The address moved; scan again, or reserve a DHCP lease for MAC `18:4f:32:9b:5b:df` |
| Scan finds nothing at all | Check *Settings ▸ TV Remote ▸ Local Network*. iOS withholds every connection until this is on, and a past "Don't Allow" is silent and permanent |
| Scan reports "host(s) up with port 5555 closed" | The TV is reachable but network debugging is off — re-check *Developer options ▸ Network debugging* |
| "Could not sign the adb challenge" with `OSStatus -50` | The keychain handed back a public key; no public key can sign. The app now loads the private half by class and replaces an unusable key, so this only reappears with a build older than `e23abb6` |
| Scans never find the TV until it is switched on by hand | Wake-on-LAN did not get through: turn on *Settings ▸ Network ▸ Remote start* and check the wake-up (MAC) address in the app. From deep standby this model's NIC often ignores the packet — that part is the TV, not the scan |

## Roadmap

- IRCC / `X-Auth-PSK` power control, for when the TV is off the network entirely.
- Saved macros over the console (`home; sleep 1; monkey -p com.netflix.ninja …`).
