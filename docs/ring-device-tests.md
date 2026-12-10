# Ring device tests before the reset (the J tests)

These tests run on the iPhone while the ring still belongs to the Oura app. They measure how the
ring really answers before the switch-over day, when the ring is reset and our app installs its own
key (design v3, section J). **They block the reset:** the reset-day wizard can tell a reset ring from
a keyed one only once test J3 has set `KEYED_PROBE_REPLY` to `.refused` (step R6). Until then the
wizard stops before its reset page (R2), with nothing sent to the ring.

| Test | What | Build | Ring needed |
|---|---|---|---|
| J1 to J4 | firmware, serial, hardware id; nonce; `0c 00`; the four read-only probes | **Ring J test** (this page) | yes, still keyed by Oura |
| J5 | background connections overnight | after the switch-over, the normal app (see J5) | yes, with our key |
| J6 | pairing bundle import and the server's status over mobile data | the normal app, **Ring Sync** | no |
| step d | one generated batch from the phone to the scratch server | not built (see step d) | no |

## What the J build can and cannot send

The J build ("Ring J test", Xcode scheme **OuraRing (J test)**) is a separate, probe-only app. It can
send exactly nine frames, and only these. Each one reads something; none changes the ring:

- three reads: firmware version (`08 03 00 00 00`), serial (`18 03 08 00 10`), hardware id
  (`18 03 18 00 10`);
- the battery read `0c 00`, which is the keyless probe of J3;
- a request for an authentication nonce (`2f 01 2b`). The app never answers it;
- the four read-only status probes (`2f 02 20 05`, `2f 02 20 02`, `2f 02 01 00`, `2f 02 01 01`).

It **cannot** install a key, authenticate, fetch or delete data, set the clock, change a setting
(bundling, daytime heart rate) or reset the ring. The code for those is not in the app at all: the
pairing wizard (PairingFlow), the sync (DrainEngine) and those commands are compiled out
(`RING_J_TEST`). The guard that checks every frame before it is written holds only the nine frames
above. It has no key, no saved state, no server and no background mode. It connects only when you
tap **Run**, and it disconnects when the run is over.

It has its own bundle id: the live app's, from `ios/Local.xcconfig`, plus `.jtest`. Installing or
deleting it never touches the **Ring Sync** app or its data.

## Before you start

- **Do not** reset the ring, tap **Start** on the Ring Sync app's Ring tab, or "Forget This
  Device" in iOS Settings. Nothing in these tests needs any of that.
- Let the Oura app sync one last time. The ring keeps recording while the Oura app is cut off,
  and the Oura app picks it up afterwards.
- Cut the Oura app off from Bluetooth for the length of the tests (decision K 7):
  1. Settings > Privacy & Security > Bluetooth > **Oura**: off.
  2. Force-quit the Oura app (swipe it away in the app switcher).
  3. Settings > Bluetooth: off, then on again. This drops any link iOS still holds for Oura. (The
     switch in Control Center is not enough.)
- On the Mac: `ios/Local.xcconfig` with your team and the live bundle id
  ([mac-first-build.md](mac-first-build.md) section 1), and Xcode, XcodeGen and the iPhone in
  Developer Mode, as in its section 4.

## Install the J build

1. Pull `main` and run `ios/scripts/mac-check.sh --device`. The steps **xcode-sim-jtest** and
   **xcode-device-jtest** must pass. (It runs `xcodegen generate`, which makes the J target. The
   second step signs the J build for an iPhone, so it registers the `.jtest` id with your team.)
2. Open `ios/OuraRing.xcodeproj` in Xcode. The target **OuraRingJTest** > Signing &
   Capabilities shows the team of `ios/Local.xcconfig` and the live bundle id plus `.jtest`; do
   not change them there. Like the app, it refuses to build for an iPhone while
   `ios/Local.xcconfig` has no `CRACKED_OURA_BUNDLE_ID`.
3. Choose the scheme **OuraRing (J test)** and your iPhone, then press Run. The app
   **Ring J test** opens and appears on the home screen.

If Xcode cannot register that `.jtest` id or make a profile for it, stop and send back the error
line, with your bundle id and team replaced by `<bundle id>` and `<team>`.

## J1 to J4: one run

1. Put the ring on its charger, next to the iPhone.
2. Open **Ring J test** and tap **Run J1 to J4**.
3. The first time, iOS asks to use Bluetooth: tap **Allow**. If you need more than a minute for
   that, the run says "no ring within 60 s": tap **Run** again.
4. If iOS ever shows a **Bluetooth Pairing Request**, tap **Cancel**, stop the tests and report
   it. The phone already pairs with this ring for the Oura app, so a request means something is
   not as the design expects. Cancel changes nothing.
5. Keep the app open. The run takes about 20 seconds, then it disconnects and shows the report.
6. Above the report the page shows the ring's **serial**. Write it down for `cli ring authorise`
   in the switch-over steps. It is **not** in the report. Do not paste it anywhere public.
7. Tap **Copy the report** and paste it back to the Project Agent. Before you paste, check that
   the serial shown on the page appears nowhere in it.

If the report says `connect: failed`, `no ring within 60 s` or `the link was lost`:
- check Settings > Privacy & Security > Bluetooth > **Ring J test** is on;
- put the ring back on the charger;
- turn Bluetooth off and on in Settings;
- tap **Run** again.

Make at most three runs, and send every report.

**What the report holds.** It is written to be pasted into the public repository. Each frame sent,
then each reply with its time, tag, length and bytes. Three things are left out:
- the nonce bytes: J2 counts them and checks there are exactly 15;
- the serial: J1 gives only its shape, for example `AA9999999999`, and its padding; any run of
  bytes equal to the serial is cut from every other reply too. The serial is taken only from a
  reply that comes in the serial read's own window. If it comes later, the run cannot tell it
  from the hardware id's, so it takes no serial and shows no text at all: every `19` reply and
  every run of six or more printable bytes in any reply appear by their shape only;
- the Bluetooth address inside the firmware reply.

The last lines are `J3 result: KEYED_PROBE_REPLY = …` and the transport's notes (`ble: ready`, ATT
errors).

The order on the link is J1, then J3, then J4, then J2. `0c 00` comes straight after the three
reads because the reset-day wizard sends them in that order (R5, then R6). So J3 sees the keyed
ring as R6 will see the reset one. The nonce request comes last: should the keyed ring end the
link after a nonce that is not answered, the other tests have already run.

### Pass or fail

- **J1 passes** when the report has all three replies: the firmware reply (`09 …; api …, firmware
  …`), the serial reply under `J1 serial` (`19 …, status 00, text of … bytes shaped …`) and the
  hardware id reply (`19 …; text "…"`), and the page shows a serial. It fails when any of them is
  missing, the page shows no serial, or the report says `no serial was recognised`: then run
  again.
- **J2 passes** on `J2 wants 15: ok`. It fails on `J2 wants 15: NOT 15` or `no reply`.
- **J3** has no fail: every result is a measurement. Its table is in the next section.
- **J4 passes** when each of the four `J4 …` steps has at least one `after … ms:` reply line. It
  fails when any of them says `no reply`.

A run that ends early (`the write failed`, `the link was lost`) is neither: run again.

### Afterwards

1. Settings > Privacy & Security > Bluetooth > **Oura**: on. Open the Oura app and let it sync.
2. Report whether it synced as before. That shows the tests left the ring as it was.
3. Once the Project Agent has confirmed the report, delete **Ring J test** (touch and hold its
   icon > Remove App > Delete App). This deletes nothing of the Ring Sync app. Do not keep it
   around for the reset day.

### What to send back

- every report, whole, as copied;
- whether iOS showed a pairing request at any point;
- whether the Oura app synced afterwards;
- the iPhone model and iOS version.

Not the serial.

## J3 and `KEYED_PROBE_REPLY`

`KEYED_PROBE_REPLY` is in `ios/RingCore/Sources/RingCore/Probe.swift` and is `.unknown` until J3
has run. The J build never changes it. The Project Agent sets it in a separate commit, from the
`J3 result` line of your report, and runs the RingCore tests again. The J build's line maps the
reply to `0c 00` like this:

| Keyed ring's reply to `0c 00` | J3 result | What it means for the reset day |
|---|---|---|
| a refusal, `2f 02 2f 01` (or `03`) | `.refused` | Commit `.refused`. At R6 a battery reply from the reset ring is then evidence B, and `2f 02 2f 02` is evidence A. This is the expected result. |
| a battery frame (tag `0d`) | `.battery` | `0c 00` cannot tell a reset ring from a keyed one. By decision K 5 the wizard does not run. The switch-over waits for another measured discriminator (a design amendment). |
| `2f 02 2f 02`, anything else, or no reply | `.unknown` | Unexpected for a keyed ring. The constant stays `.unknown`, the switch-over stays blocked, and the report is looked at first. |

## J5: background connections overnight (after the switch-over, with the normal app)

The design asks for one night with the test build before the reset, to count connections
(measurement M 19). The J build has no background mode and no arming: it is the single page above.
J5 therefore runs **after the switch-over, with the normal app**, which has its real arming rules
and its real sync. It does not block the reset.

1. On the first night after the wizard has finished, leave the iPhone next to the ring. Lock it
   and do not open the Ring Sync app until the morning. Do not force-quit it either: iOS does not
   wake an app that was swiped away.
2. In the morning, connect the iPhone to the Mac and collect the night's log:

       sudo log collect --device --last 12h --output ring-night.logarchive
       log show --archive ring-night.logarchive --predicate 'subsystem == "org.crackedoura.ring"' > ring-night.txt

   If `log collect` finds no device, send back its error line.
3. In `ring-night.txt`, find these lines of the background coordinator. They show under category
   `background`.

   | Line | Meaning |
   |---|---|
   | `armed a connect` | a pending connect to the ring was set up |
   | `connected: session started` | the ring was in range and a sync session began |
   | `session ended: ok` | that session drained the ring (other endings: `skipped (…)`, `latched`, `error`, any of them with `; link cancelled`) |
   | `connect failed` | a pending connect failed |

**Pass:** between going to bed and waking up, all three of these hold:
- at least one `connected: session started` followed by `session ended: ok`, that is, at least one
  connection and drain in the night;
- after each `session ended: ok`, no new `connected: session started` for 3 hours. After a
  `session ended: error` or a `connect failed` the retries come sooner, by design: 1, 5, 15 and 60
  minutes later, then every 3 hours (`ios/RingCore/Sources/RingCore/Schedule.swift`,
  `failureDelaysMs`);
- every `connected: session started` has a `session ended: …` after it.

**Send back:** the times of those lines and their counts. The lines hold no serial, key or
bytes, but read them before you paste. Keep `ring-night.logarchive` and `ring-night.txt` on the
Mac, never paste or upload them, and delete both once you have counted the lines: the archive
holds 12 hours of the whole phone's log.

**Inconclusive (attempts, but no drain):** `connected: session started` or `connect failed` lines
in the night, but no `session ended: ok`. Repeat the night, and send back both nights' lines.

**Fail (no attempt at all):** no `connected: session started` and no `connect failed` in the
night, while the phone stayed locked. An `armed a connect` alone is not an attempt. Only this
leads to M 20, a parked link that stays connected between syncs, measured for its cost to the
ring's battery. That policy is not built: `RECONNECT_POLICY` is `.disconnectAfterSync`
(`ios/RingCore/Sources/RingCore/Schedule.swift`), and nothing implements `.parked`. So a fail means a design and code package first. Until then the safe
default holds: sync as often as iOS allows, and the 36-hour warning.

## J6: the server path over mobile data (normal app, no ring)

This touches the live server. Run it only once you have decided to. J6 is steps 6, 7 and 9 of
[ring-live-setup.md](ring-live-setup.md), done over mobile data, so it comes after that page's steps
1 to 4. Step 4 (`ring init-role live`) is **permanent**, and the import below needs it: until the role
is set, the server's ring status answers 503 `role_not_set` and the app imports nothing. The bundle J6
imports is the app's real one; don't repeat steps 6, 7 and 9 afterwards.

1. On the server, steps 6 and 7 of the runbook. The first **not** with `sudo`, and with a name never
   used before:

       deploy/remote-access/oura-access.sh add-app <name>
       sudo deploy/remote-access/oura-access.sh install

   Keep `add-app`'s output on screen: the bundle's path, its password file and the line that deletes
   the bundle.
2. Install the normal app (scheme **OuraRing**) on the iPhone, as in
   [mac-first-build.md](mac-first-build.md) section 4.
3. Step 9 of the runbook, up to the import. The server can't AirDrop: copy the bundle to the Mac with
   `scp` into `~/oura-bundle`, AirDrop it from the Mac (Wi-Fi and Bluetooth on: AirDrop needs both)
   and open it on the iPhone with **Ring Sync**.
4. Now turn **Wi-Fi off** on the iPhone (Settings > Wi-Fi), so that the import goes over mobile data.
   On the Server tab, type the password (read it on the server; never copy the password file to the
   Mac), tap **Import** and confirm the host when asked. The import then calls
   `GET /api/ring/v1/status` with the bundle's certificate and token, and stores nothing unless that
   call answers 200.
5. Send back the message the app shows, with the host replaced by `<host>`.
   **Pass:** "This phone now uses your server at …", and only that. **Fail:** any other
   message, a "Not imported: …" one included.
6. Delete both other copies of the bundle, as step 9 says (the app deletes its own): on the Mac
   `rm -r ~/oura-bundle`, and on the server the `rm -r /tmp/oura-app-bundle.<random>` line that
   `add-app` printed.
7. **Do not** tap **Start** on the Ring tab: J6 does not pair. Until J3's `.refused` is committed, the
   wizard stops before its reset page anyway, with "This build does not pair: KEYED_PROBE_REPLY must be
   .refused (test J3, …)"; after that, **Start** begins the real switch-over.

This covers M 22 (`SecPKCS12Import` of the bundle on the phone) and the certificate path through
nginx over mobile data. It does not cover M 21: the app uploads in a foreground session (its
accepted limit), so whether a background session gets the client-certificate challenge is not
measured.

## Step d: one batch from the phone to the scratch server (not built)

The design's step d: a debug-only button in the app posts one generated batch through the real
upload client to the scratch instance. A second nginx server block exposes that instance, and the
button checks for role "scratch" first. Neither the button nor the second server block is built,
and the J build cannot upload.

What covers the path instead:
- **J6** covers the client certificate and the network path: the phone, mobile data, nginx and
  mutual TLS, up to `GET /api/ring/v1/status`.
- The rehearsal ([ring-rehearsal.md](ring-rehearsal.md)) covers the server side of an upload
  with synthetic records.
- The first real `POST` from the phone happens at the first sync after the switch-over.

**Remaining risk:** a proxy limit on that `POST`, either body size or timeout. The repo's nginx
template allows it: `client_max_body_size 2100m` and 300 s read and send timeouts
(`deploy/remote-access/nginx-site.conf.template`, lines 61 to 66). What is left to check is that
the live nginx matches the template. That check is step 8 of [ring-live-setup.md](ring-live-setup.md).

## The device measurements: before and after the reset

The design's table M lists 23 measurements; amendment 1 adds M 24.

| M | What | When | How |
|---|---|---|---|
| 1 | real serial and hardware id | **before** | J1 (J build): hardware id in the report, serial on the page |
| 2 | keyed ring's reply to `0c 00` | **before** | J3 (J build) → `KEYED_PROBE_REPLY` |
| 3 | reset ring's reply to `0c 00`; result 02 | after | R6 |
| 4 | encrypted link, pairing prompt, bond kept across the install | after | R5, R7, R12. J1 also records whether the keyed ring refused for security, but the keyed case says nothing about the reset one |
| 5 | bundling after a reset; layout of the `2f 02 20 05` reply | after | R7 and R13 now log every byte of that reply. J4 gives the keyed ring's reply layout first (J build) |
| 6 to 10 | fetch start, result ff, order after a reboot, flush duplicates, clock records | after | sync log |
| 11 to 16 | skin temperature source, stamps, plausibility, RMSSD, 0x76, record types | after, first days and week | server raw store |
| 17 | retention and overwrite | after, weeks | |
| 18 | decode chunk effect on the dashboard | after, real volume | |
| 19 | background refresh frequency, wake length | after | J5, first night after the switch-over, normal app |
| 20 | ring battery with a parked link | after, only if J5 fails (no attempt at all) | needs `.parked` built first |
| 21 | background URLSession and the client-certificate challenge | not measured (accepted limit) | |
| 22 | `SecPKCS12Import` on the phone | **before** | J6 (normal app, no ring) |
| 23 | BlueZ bond across the install | never: the server is not bonded (K 6) | |
| 24 | records, bytes and time of one full fetch | after | sync log |

Only M 1, M 2 and the keyed half of M 5 need the ring before the reset; the J build is for them.
M 22 needs only the iPhone.
