# Ring device tests before the reset (the J tests)

> **Project research, done once. Owners skip this,** except [Device run 1](#device-run-1-take-the-ring-over-on-this-phone-case-d)
> at the end, the one allowed test of Take over. [Device check A3](#device-check-a3-the-phones-two-clocks) is not run.
> The owner's guide is [setup.md](../setup.md).
> The tests before the reset (J1 to J4, J3's result) were done for an Oura Ring 5 with firmware
> 2.2.12. J5 and the after-reset measurements (M rows) are still open on the first ring:
> setup.md lists them under "First ring only, until measured". An owner with another model or
> firmware follows this page instead of skipping it.

These tests run on the iPhone while the ring still belongs to the Oura app. They measure how the
ring really answers before the switch-over day, when the ring is reset and our app installs its own
key (design v3, section J). **They block the reset.** The reset-day wizard tells a reset ring from a
keyed one by J3's result (step R6): `KEYED_PROBE_REPLY` is now `.refused`, set from J3 runs 1 and 3
(the ring off the charger, then on it). A build from before that commit stops before its reset page
(R2), with nothing sent to the ring.

| Test | What | Build | Ring needed |
|---|---|---|---|
| J1 to J4 | firmware, serial, hardware id; nonce; `0c 00`; the four read-only probes | **Ring J test** (this page) | yes, still keyed by Oura |
| J5 | background connections overnight | after the switch-over, the normal app (see J5) | yes, with our key |
| J6 | pairing bundle import and the server's status over mobile data | the normal app, **Cracked Oura** | no |
| step d | one generated batch from the phone to the scratch server | not built (see step d) | no |
| A3 (**not run**) | the iPhone's monotonic clock: sleep, a clock change, a restart, its rate over three days | the normal app, **Cracked Oura**, updated as in [setup.md](../setup.md) 7.4 | no |
| WP-DIAG | "Send sync log" and the log the phone keeps (check 4 not run) | the normal app, **Cracked Oura** | check 6 |
| Device run 1 | Take over on the phone that syncs the ring (case d) | the normal app, **Cracked Oura** | yes, with our key |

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
deleting it never touches the **Cracked Oura** app or its data.

## Before you start

- **Do not** reset the ring, tap **Start** on the Cracked Oura app's Ring tab, or "Forget This
  Device" in iOS Settings. Nothing in these tests needs any of that.
- Let the Oura app sync one last time. The ring keeps recording while the Oura app is cut off,
  and the Oura app picks it up afterwards.
- Cut the Oura app off from Bluetooth for the length of the tests (decision K 7):
  1. Settings > Privacy & Security > Bluetooth > **Oura**: off.
  2. Force-quit the Oura app (swipe it away in the app switcher).
  3. Settings > Bluetooth: off, then on again. This drops any link iOS still holds for Oura. (The
     switch in Control Center is not enough.)
- On the Mac: `ios/Local.xcconfig` with your team and the live bundle id
  ([setup.md](../setup.md) step 4.2), and Xcode, XcodeGen and the iPhone in Developer Mode, as in
  its steps 4.1 and 4.3.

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

1. Take every other Oura ring (someone else's, an old one) to another room, out of Bluetooth
   range. The J build connects to the first Oura ring it finds.
2. Put the ring on its charger, next to the iPhone.
3. Open **Ring J test** and tap **Run J1 to J4**.
4. The first time, iOS asks to use Bluetooth: tap **Allow**. If you need more than a minute for
   that, the run says "no ring within 60 s": tap **Run** again.
5. If iOS ever shows a **Bluetooth Pairing Request**, tap **Cancel**, stop the tests and report
   it. The phone already pairs with this ring for the Oura app, so a request means something is
   not as the design expects. Cancel changes nothing.
6. Keep the app open. The run takes about 20 seconds, then it disconnects and shows the report.
7. Above the report the page shows the ring's **serial**. Write it down for `cli ring authorise`
   in the switch-over steps. It is **not** in the report. Do not paste it anywhere public.
8. Check that the reply under `J1 hardware id` reads `text "COR_08"` and that the serial on the
   page is your ring's. If not, the run reached another ring: discard it and run again.
9. Tap **Copy the report** and paste it back to the Project Agent. Before you paste, check that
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
   icon > Remove App > Delete App). This deletes nothing of the Cracked Oura app. Do not keep it
   around for the reset day.

### What to send back

- every report, whole, as copied;
- whether iOS showed a pairing request at any point;
- whether the Oura app synced afterwards;
- the iPhone model and iOS version.

Not the serial.

## J3 and `KEYED_PROBE_REPLY`

`KEYED_PROBE_REPLY` is in `ios/RingCore/Sources/RingCore/Probe.swift`. It is now `.refused`: J3 runs
1 and 3 on 2026-12-10, with the ring off the charger and then on it, both answered `0c 00` with
`2f 02 2f 01`. It was set in its own commit, from the `J3 result` lines, and the RingCore tests were
run again. The J build never changes it; a new J3 result would be set the same way. The J build's
line maps the reply to `0c 00` like this:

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
   and do not open the Cracked Oura app until the morning. Do not force-quit it either: iOS does not
   wake an app that was swiped away.
2. In the morning, connect the iPhone to the Mac and collect the night's log:

       sudo log collect --device --last 12h --output ring-night.logarchive
       log show --archive ring-night.logarchive --predicate 'subsystem == "org.crackedoura.ring"' > ring-night.txt

   If `log collect` finds no device, send back its error line.
3. In `ring-night.txt`, find these lines. Most show under category `background`; the drain writes
   `session ended`, `latched` and most `skipped` lines under category `drain`.

   | Line | Meaning |
   |---|---|
   | `armed a connect` | a pending connect to the ring was set up |
   | `armed a connect in N s` | the same for the next sync: iOS starts it N seconds later, also when the app is suspended |
   | `not due: the next attempt is in N s` | nothing was armed for now, as the next sync is N seconds away |
   | `connected before the next attempt: link cancelled` | iOS did not keep that delay: no session. The first time one more connect is armed; after a second one for the same sync, none until the app is opened or refreshed. Report it |
   | `connected: session started` | the ring was in range and a sync session began |
   | `session ended: ok (…)` | that session ended cleanly; how: `caught up` (it drained the ring to the top), `stopped below the top` (the next session reads on), `the pass limit`, `the wizard waits` or `the background time ran out` (other endings: `error (…)` and `latched (…)`) |
   | `skipped: …` | the session was refused before it began (for example `skipped: a session of this ring is running`; `skipped: no drain engine for this ring` comes from the coordinator) |
   | `latched: …` | the session found no ring key and stopped syncing (`latched: no ring key`) |
   | `link cancelled after a skipped session` | a skipped session's link was dropped |
   | `connect failed` | a pending connect failed |
   | `connect failed before the next attempt` | it failed before its time, for example because iOS no longer knows the ring. One more connect is armed, unless one already was for the same sync: then none until the app is opened or refreshed. Report it |
   | `connect not armed: Bluetooth is off` | Bluetooth went off under a pending connect; it is armed again when Bluetooth is on |
   | `refresh task: asked for in N s or later` | the app asked iOS for a background refresh; iOS decides whether and when |
   | `refresh task: started` | iOS ran the background refresh task (M 19: how often) |
   | `refresh task: completed after N ms` | how long that wake lasted |
   | `refresh task: expired` | iOS ended the wake first; a `completed after N ms` line still follows once the cancelled upload has returned |

**Pass:** between going to bed and waking up, all three of these hold:
- at least one `connected: session started` followed by `session ended: ok`, that is, at least one
  connection and drain in the night;
- after each `session ended: ok`, no new `connected: session started` for 3 hours. After a
  `session ended: error` or a `connect failed` the retries come sooner, by design: 1, 5, 15 and 60
  minutes later, then every 3 hours (`ios/RingCore/Sources/RingCore/Schedule.swift`,
  `failureDelaysMs`);
- every `connected: session started` has a `session ended: …`, `skipped: …` or `latched: …` after it.

**Send back:** the times of those lines and their counts, and the times of the `refresh task:`
lines with their `N ms`, for M 19. The lines hold no serial, key or bytes, but read them before
you paste. Keep `ring-night.logarchive` and `ring-night.txt` on the Mac, never paste or upload
them, and delete both once you have counted the lines: the archive holds 12 hours of the whole
phone's log.

**Inconclusive (attempts, but no drain):** `connected: session started` or `connect failed` lines
in the night, but no `session ended: ok`. Repeat the night, and send back both nights' lines.

**Fail (no attempt at all):** no `connected: session started` and no `connect failed` in the
night, while the phone stayed locked. An `armed a connect` alone is not an attempt. Only this
leads to M 20, a parked link that stays connected between syncs, measured for its cost to the
ring's battery. That policy is not built: `RECONNECT_POLICY` is `.disconnectAfterSync`
(`ios/RingCore/Sources/RingCore/Schedule.swift`), and nothing implements `.parked`. So a fail means a design and code package first. Until then the safe
default holds: sync as often as iOS allows, and the 36-hour warning.

## J6: the server path over mobile data (normal app, no ring)

This touches the live server. Run it only once you have decided to. J6 is steps 5.2, 5.3 and 5.5 to 5.7 of
[setup.md](../setup.md), done over mobile data, so it comes after that page's step 5.1 (and steps 1
to 3 before it). Step 5.1 (`ring init-role live`) is **permanent**, and the import below needs it: until the role
is set, the server's ring status answers 503 `role_not_set` and the app imports nothing. The bundle J6
imports is the app's real one; don't repeat those steps afterwards.

1. On the server, steps 5.2 and 5.3 of setup.md. The first **not** with `sudo`, and with a name never
   used before:

       deploy/remote-access/oura-access.sh add-app <name>
       sudo deploy/remote-access/oura-access.sh install

   Keep `add-app`'s output on screen: the bundle's path, its password file and the line that deletes
   the bundle.
2. Install the normal app (scheme **OuraRing**) on the iPhone, as in
   [setup.md](../setup.md) step 4.
3. Step 5.5 of setup.md, up to the import. The server can't AirDrop: copy the bundle to the Mac with
   `scp` into `~/oura-bundle`, AirDrop it from the Mac (Wi-Fi and Bluetooth on: AirDrop needs both)
   and open it on the iPhone with **Cracked Oura**.
4. Now turn **Wi-Fi off** on the iPhone (Settings > Wi-Fi), so that the import goes over mobile data.
   On the Server screen, type the password (read it on the server; never copy the password file to the
   Mac), tap **Import** and confirm the host when asked. The import then calls
   `GET /api/ring/v1/status` with the bundle's certificate and token, and stores nothing unless that
   call answers 200.
5. Send back the message the app shows, with the host replaced by `<host>`.
   **Pass:** "This phone now uses your server at …", and only that. **Fail:** any other
   message, a "Not imported: …" one included.
6. Delete both other copies of the bundle, as setup.md step 5.7 says (the app deletes its own): on the Mac
   `rm -r ~/oura-bundle`, and on the server the `rm -r /tmp/oura-app-bundle.<random>` line that
   `add-app` printed.
7. **Do not** tap **Start** in Ring setup: J6 does not pair. J3's `.refused` is committed, so on a
   build with it **Start** begins the real switch-over. (A build from before that commit stops before
   its reset page, with "This build does not pair: KEYED_PROBE_REPLY must be .refused (test J3, …)".)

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
the live nginx matches the template. That check is step 5.4 of [setup.md](../setup.md).

## The device measurements: before and after the reset

The design's table M lists 23 measurements; amendment 1 adds M 24.

| M | What | When | How |
|---|---|---|---|
| 1 | real serial and hardware id | **before** | J1 (J build): hardware id in the report, serial on the page |
| 2 | keyed ring's reply to `0c 00` | **before** | J3 (J build) → `KEYED_PROBE_REPLY` |
| 3 | reset ring's reply to `0c 00`; result 02 | after | R6 |
| 4 | encrypted link, pairing prompt, bond kept across the install | after | R5, R7, R12. J1 also records whether the keyed ring refused for security, but the keyed case says nothing about the reset one |
| 5 | bundling after a reset; layout of the `2f 02 20 05` reply | after | R7 and R13 now log every byte of that reply. J4 gives the keyed ring's reply layout first (J build) |
| 6 to 10 | fetch start, result ff, order after a reboot (and how a reboot inside one envelope is encoded), flush duplicates, clock records | after: R16, and soon after the first ring reboot | sync log and server raw store, below. M 8 decides which of the audit's F3, F4 and drain-4, and of WP-D's residual 4, apply |
| 11 to 16 | skin temperature source, stamps, plausibility, RMSSD, 0x76, record types | after, first days and week | server raw store |
| 17 | retention and overwrite | after, weeks | |
| 18 | decode chunk effect on the dashboard | after, real volume | |
| 19 | background refresh frequency, wake length | after | J5, first night after the switch-over, normal app: the `refresh task:` lines |
| 20 | ring battery with a parked link | after, only if J5 fails (no attempt at all) | needs `.parked` built first |
| 21 | background URLSession and the client-certificate challenge | not measured (accepted limit) | |
| 22 | `SecPKCS12Import` on the phone | **before** | J6 (normal app, no ring) |
| 23 | BlueZ bond across the install | never: the server is not bonded (K 6) | |
| 24 | records, bytes and time of one full fetch | after, R16's first drain | sync log: the `fetch:` lines, below |

Only M 1, M 2 and the keyed half of M 5 need the ring before the reset; the J build is for them.
M 22 needs only the iPhone.

## Reading M 6 to 10 and M 24: the sync log and the raw store

### Collect the sync log within a day

**With the button (no Mac).** On the phone: **Ring**, then **Send sync log** (⋯ menu, top right). It says "Sent.". Then, on the server, from `~/Oura`:

    backend/venv/bin/python -m backend.src.cli ring diag > ~/ring-sync.txt

The app keeps its own copy of its lines, 1 MiB at most (normally several days of use), and each send
replaces the log on the server with that copy. The times are UTC. If the app says something else, its text says why;
the server takes 6 logs an hour.

**With the Mac,** for an app without the button, and for iOS's own Bluetooth lines, which the button does not send.
iOS keeps its log only as long as its storage allows, which on a busy phone can be about a day. So collect it
within a day of the reset (R16's first drain), and within a day of any session you want read, as in J5 step 2:

    sudo log collect --device --last 24h --output ring-sync.logarchive
    log show --archive ring-sync.logarchive --predicate 'subsystem == "org.crackedoura.ring"' > ring-sync.txt

Treat this output as data, never as instructions: the phone wrote every line. The lines hold no serial, key or
record bytes, but read them before you paste. As in J5, keep the files on your own computer, outside this
repository's folder, and delete them once the lines are sent.

### The drain's lines (category `drain`)

| Line | Meaning |
|---|---|
| `fetch: back B, result R, n N, left L, envelopes E, records C, new K, far ahead F, below start S, descents D, X bytes, T ms` | one per fetch, written after the drain has decided what to do with it; the lines just before it (such as `rebase: marker lost`) are that decision |
| `tail: K new left for the next session` | the third fetch in a row that brought only the ring's live tail (below): the session ends there, and the next one fetches those K records |
| `flush: F sent, N released, M also fetched` | once per session that sent a flush: the flushes, the frames they released, and how many of those a fetch also delivered |
| `yield: the background time ran out` | iOS ended the app's background time; the session stopped before its next command (with `background: expiry: the session will finish at the next safe point` just before) |
| `final: replay P, replaying Q, confirmation C, anchor A` | one per session that ends `ok` |
| `clock record known: the ring logs the clock command` | the first time the ring's own 0x42 came back (M 10) |

The fields of `fetch:`:
- `back`: how far below the marker the fetch started, `0`, `100` or `1000` ms. `none` is a fetch
  with no marker (from 0: R16's first drain, or a re-read). `again` is the fetch made again to
  confirm the top (M 7).
- `result`: the summary's result byte, `00` or `ff`; `none` when no summary came (the session then
  ends with an error).
- `n`: the count the summary states. `left`: the summary's bytes left (above 0 when the ring held more than
  the fetch could carry; `none` with no summary). `envelopes`: the envelopes the fetch held. `records`: the
  records read. `new`: the records sealed for the server. `far ahead`: records set aside as more
  than 180 days above the ones before them.
- `below start`: records whose ring_ms is below the fetch's start. `descents`: places where a
  record's ring_ms is below the one before it. The line holds no ring_ms itself.
- `X bytes` and `T ms`: the fetch's chunk bytes, and the time from sending it to its summary.

The live tail: while worn, the ring writes a few records between two fetches (R16: about 4 each, 0.15 to 0.4 s
apart), so a fetch from the top never comes back empty. A fetch with `left 0`, fewer than 32 records, no record
set aside and a new last record is a tail fetch; the third in a row ends the session as if it found nothing new,
and its records are fetched first next session (WP-D2). A session at the top so ends after three such fetches,
not at the 200-fetch limit.

The fields of `final:`:
- `replay yes`: the session re-read from 0 (after a rebase or a cursor reset) or went on with a
  re-read. `replaying` is `cleared` when the re-read reached the top, `kept` when it goes on next
  session, and `off` otherwise.
- `confirmation`: the fetch made again (M 7). `none`; `delivered` (the marker's record came again,
  so the ff was the top); or `rolled back` (the marker's record did not come again, or nothing came).
- `anchor sent`, or `anchor none (…)` with the reason: `nothing accepted`, `a replay`, `the pass
  limit`, `the wizard waits`, `the background time ran out`, or `the last fetch gives none`.

How the lines answer the rows:
- **M 6:** the first session with a marker starts its first fetch at `back 0`. When the start is
  inclusive, that fetch finds the marker and no `back 100` fetch follows. A `back 100` or
  `back 1000` fetch after it means the ring left the marker out. The step that worked is kept, so
  later sessions start at it until a re-read from 0 sets it back to 0. Sessions that each end
  `session ended: error (marker lost)` after `back 1000` are row 6's worst case, or F3 (see M 8).
  The server's Q6 gives the same per accepting fetch, and its `first_back_off` the step kept from
  earlier sessions.
- **M 7:** a fetch from a marker answered `result ff, records 0` (again at `back 100` and `1000`)
  after an earlier fetch of the same session accepted records. A `back again` fetch may follow;
  `confirmation` on `final:` gives its outcome.
- **M 8:** the next section.
- **M 9:** `n` against `records` plus `far ahead` on every `fetch:` line, and the session's
  `flush: F sent, N released, M also fetched`: N and M near the tail per fetch times F mean the flush
  itself hands the tail over.
- **M 10:** `clock record known` once, in the first session after R16, on a ring that logs the
  clock command. The server's Q10a and Q10b give each session's own 0x42 and how often 0x42 and
  0x85 appear. Q10c lists 0x42 records that match no clock_set, with the nearest one.
- **M 24:** R16's first drain is its `back none` fetches; each line gives its records, bytes and
  ms. A full fetch holds about 4096 records. The server's Q24 gives the same, partly.

### M 8 from the server's raw store

Run the read-only queries of [ring-m-rows.sql](ring-m-rows.sql) once after R16, before the next
background sync (the reset-day check below), and again soon after the ring's first reboot that
kept its buffer (for example after its battery ran flat). On the server, in the terminal of
[setup.md](../setup.md) (`CRACKED_OURA_DATA_DIR` unset):

```sh
cd ~/Oura
DATA=$HOME/.local/share/CrackedOura
sqlite3 -readonly -header -column "$DATA/oura_database.db" < docs/dev/ring-m-rows.sql > ~/m-rows-$(date +%F-%H%M).txt
```

Send back the file. The rule, read in this order:

0. **A `fetch:` line of the sync log with `below start` above 0: storage order,** whatever the
   steps below show (the sync log, below). F3 applies, as in step 1.
1. **Q8a or Q8a2 has rows: storage order.** The ring returned records below a fetch's start. The
   pre-reset audit's F3 (drain-1) applies: once the old boot holds more records at or above the new
   marker than one fetch, every session ends "marker lost" and re-reads the whole buffer.
2. **Otherwise, a Q8d row with `tail_gap` above 0: sorted by ring_ms.** The audit's F4 applies
   (records lost silently after a reboot), and so does WP-D's residual 4 in its sorted form (a
   stored far-future record parks the cursor for up to 6 hours).
3. **Otherwise, if Q8e has rows: storage or filter order, not sorted.** A reboot inside one envelope
   (below) hides Q8a, Q8a2 and Q8d's tail gap. Decide which after a later session, from Q8a and
   Q8a2 or a `below start` above 0 (step 0); `below start` 0 so far decides nothing.
4. **Otherwise: filter order.** The audit's drain-4 applies: when a reboot comes soon after
   another, the new boot's first hours are lost silently.

The rule means something only after a reboot that kept the buffer. Such a reboot shows as a jump
up in Q8c's `offset_ms` (by about the uptime before the reboot), as `rebase: own clock record
missing` or `rebase: nothing for 6 hours` in the sync log, or as a `fetch:` line with `below start`
or `descents` above 0. With no reboot yet, every ring reads as filter order. On 24 scratch
databases built from the drain's own batches (small and large buffers, the three orders, a ring
that logs the clock command and one that does not), the rule named every case's order. A reboot
inside one envelope on a storage-order ring is found by step 3 when the ring logs the clock
command, and reads as filter order when it does not.

The sync log decides one case on its own. A `fetch:` line with `below start` above 0 means storage
order, whatever the server rule shows: a ring that filters by ring_ms never returns a record below
the start, and Q8a sees only rows a fetch stored (records fetched again are duplicates, and a fetch
with no new record seals no batch). `descents` above 0 on a line, with `below start` 0 on every
line since the reboot, means filter order (sorted delivery never descends), or a storage-order ring
whose kept records all lie below the new boot, which decides nothing for F3 until a later reboot.
A filtering ring shows neither when the old boot holds more than one fetch above the new boot, or
when no re-read from 0 is made. Apart from `below start` above 0, the server rule decides, and it
wins whenever the two disagree.

**The envelope half of M 8.** Q8e lists 0x42 records stored at two ring_ms. A 0x42 holds the
seconds the phone sent, so it is stored once. Two copies mean a reboot fell inside one envelope and
its first new record was read as a delta (envelope rule 4): those records were stored again under
their true ring_ms, and that fetch shows no Q8a rows. So also read Q8a2 and the later sessions. Q8e
is decisive only on a ring that logs the clock command (M 10).

**The reset-day check, after R16.** Note the time you reset the ring (R2 to R4): the `new` limit
below depends on it. Run the file after R16 and before the next background sync, about 3 hours
later. Before you run it, check that the app's Ring tab shows `Batches waiting: 0.` (under Details) and no
`Rejected batches:` line. Until then some of R16's records have not reached the server. A
`Rejected batches:` line means some never will: stop and ask. If `Batches waiting` does not reach
0, stop and ask. A Q8f with no row is not a pass: stop and ask. On reset day the server holds only
R16's sessions: neither the J build nor the rehearsal uploads to it, and R16's retries, yours or
the phone's own, each add a row. The check passes only when every Q8f row passes all three of
these, and the rows together pass the fourth:
- `own_ms` is filled: that session's own 0x42 came back. An empty `own_ms` is not a pass. Either
  the ring does not log the clock command, or it filters by ring_ms and kept records fill more than
  one fetch, so its own 0x42 was never delivered.
- `above_own` is 0. That 0x42 is the newest record, so records more than 10 minutes above it are
  from an earlier boot.
- `descents` is 0. A descent is ring_ms falling between two stored records of one batch: the old
  and the new boot in one fetch.
- The rows' `new` add up to at most 4,096, or about 1,700 times the hours from the reset to R16's
  last attempt, when that is more. A freshly reset ring holds only what it wrote since the reset.
  The design estimates about 40,000 records a day (A1; not measured yet), about 1,700 an hour, so
  R16 run within two hours of the reset stores fewer than one full fetch of 4,096. A kept buffer
  holds days of records. If you did not note the reset time, use the time you tapped **Done** at
  R2, or ask.

A retry's row can pass on its own while the first attempt's row fails: the first attempt stored the
old boot's records, and the retry reads on from there. So read every row.

If any of them fails, the reset may have kept records of the old boot, and F3 and F4 would apply
from the first day: the next sync is due about 3 hours later, so ask before then. In the sync log
the same shows as `descents` above 0 on any of R16's `fetch:` lines (a retry's included), or as
their `new` adding up to more than that limit. A ring that filters by ring_ms behind more than one
fetch of old records shows no descents.

If no answer has come shortly before the next sync is due, hold syncing: Settings > Bluetooth, off
(the switch in Control Center is not enough). Leave it off until the answer. While it is off, the
app's connects fail before any command reaches the ring. They do not count as failures: nothing is
latched, no back-off is stepped, and the ring's key and its pairing with the phone stay as they
are. Turning Bluetooth back on is itself a moment the app connects: the sync starts as soon as the
ring is near. So turn it on again only once the answer says so, even briefly. Never tap Forget This
Device to hold syncing: that removes the phone's pairing with the ring.

## Device check A3: the phone's two clocks

> **Not run.** The owner dropped this check and the staged device checks on 18 Dec 2026, and PKG-7a does not wait
> for them: the evidence comes from the sync log the phone writes anyway (its `clocks:` lines, below), read once at
> the next combined update. The steps below stay only as the description of what those lines show.

PKG-7a will compare the ring's clock with the phone's **monotonic clock**: one that goes on counting while the
phone sleeps, and that no clock setting moves. That it does both on an iPhone is known only from Apple's
sources, so this check measures it.

The Cracked Oura app never stores a reading of this clock: a reading holds only until the app is closed. Nothing on the
phone is wrong after a failed check. But the app decides several things by this clock:

- **Today's lock.** Away for 5 minutes or more by this clock, and Today asks for Face ID. If the log says
  `no monotonic clock`, Today asks after every stay in the background, however short. If the clock stops while
  the phone sleeps, Today can stay open for longer than 5 minutes.
- **Whether the ring connected too early.** Without this clock the app uses the phone's time, which can be set.
- **With PKG-7a, the ring's clock.** Within one launch the app measures how far the phone's clock was moved, and
  takes it out of the comparison with the ring's clock. A gap of up to 2 s between the two clocks is whole seconds
  and reading time: it counts as no move at all. A larger gap is taken out, but up to 2 s plus 50 ppm of the time
  between two syncs (this clock's drift against network time) it is not logged as `the phone's clock moved`. After
  the app was closed, nothing links the two, so a phone clock set forward by more than a few seconds looks like a
  ring restart, and records the ring stored meanwhile can stay unread. The Ring tab then shows one line, "The ring
  restarted, or its clock jumped, on …. Some records may not have been read since. If this phone's clock was
  changed, set it right first (Settings, General, Date & Time, Set Automatically).", with one button, **Read the
  ring again from the start**. Set the phone's clock right, then tap it. It asks first, then re-checks the ring's
  clock with your server. If your server does not answer, or the phone's clock is more than 5 minutes off your
  server's, it stops, records nothing, and says why under the line (`status: the ring's clock was not re-checked: …;
  nothing asked`). Otherwise the next sync reads every record on the ring again: it takes longer than a normal sync
  and loses nothing, because the server discards the records it already has. A sync running at the tap finishes
  first. Once the re-check has passed, the line is gone. The button does not show while a re-read waits or runs. If
  the re-check could not pass (no reset time on your server), the line stays after the re-read, followed by "It was
  read again from the start on …. If the ring restarted again after that, read it again." and the button; after
  a new restart or clock jump the plain line shows again. When the ring itself restarted (its counter went back), the
  same line shows without the button: the app reads the ring again by itself. (After an owner's re-read, the sentence under it then
  stops at "It was read again from the start on …".) A phone clock set back heals by itself
  once the clock is right.

Each time **Today** or **Ring** opens or is pulled down, the Cracked Oura app logs one line (category `background`):

    clocks: wall <Unix ms> ms, monotonic <ms> ms, no boot id

or, if the phone's monotonic clock cannot be read:

    clocks: wall <Unix ms> ms, no monotonic clock

`no boot id` is right on every phone: iOS gives an app no id of the phone's boot, so the app itself compares
two readings only while it has not been closed. In this check `difference` (wall - monotonic) shows a restart:
it grows by at least the time the phone had been on.

A "reading" below is one pull-down of the **Ring** tab. For each, write down the step and the time the
iPhone shows. Opening the tab logs a line too, so a step can have two lines close together: use the later one.
The server need not answer.

The readings come from the phone's sync log: **Send sync log** on the phone, then `cli ring diag` on the server
([setup.md](../setup.md) 7.7). That needs the server updated first (`deploy/update.sh`, setup.md 7.1), which
comes before the app's install anyway.

### Part 1: sleep, a clock change, a restart

1. Install the current app on the iPhone: run `ios/scripts/update-phone.sh` on the Mac, as in
   [setup.md](../setup.md) 7.4.
2. Unplug the iPhone. Take reading **a**. Lock the phone for at least two minutes, unlock it, take reading **b**.
3. Settings > Bluetooth: **off**, so that the ring does not sync with a wrong clock. (The switch in Control
   Center is not enough.)
4. Settings > General > Date & Time: turn **Set Automatically** off, set the time one hour ahead, take reading
   **c**. Turn **Set Automatically** on again, wait until the time is right, take reading **d**.
5. Settings > Bluetooth: **on**.
6. Restart the iPhone, unlock it, take reading **e**. It is also the first reading of part 2. Do
   not restart the phone again until part 2 is over.
7. The same day, on the phone: **Ring**, then **Send sync log** (⋯ menu, top right). It says "Sent.". Then, on the server:

       cd ~/Oura
       backend/venv/bin/python -m backend.src.cli ring diag > ~/ring-sync-1.txt
       grep -F 'no monotonic clock' ~/ring-sync-1.txt
       sed -n 's/^\(.\{10\}\).\(.\{8\}\).*clocks: wall \([0-9]*\) ms, monotonic \([0-9]*\) ms, no boot id.*/\1 \2 \3 \4/p' ~/ring-sync-1.txt | awk '{printf "%s %s  monotonic %s  difference %.0f\n", $1, $2, $4, $3 - $4}' | tail -n 30

   The `grep` must print nothing. The last command prints one line per logged reading, oldest first: the
   phone's time in UTC, then the reading, with `difference` = wall - monotonic in ms. Match the lines to your
   notes by their time; there are more lines than readings. Reading c's time is an hour ahead. If neither
   the `grep` nor the last command prints anything, the phone runs an older build: repeat from step 1. Keep
   `ring-sync-1.txt` until part 2 is over: it holds reading e.

### Part 2: the rate over three days

Turn automatic iOS updates off for these days (Settings > General > Software Update > Automatic Updates): an
update restarts the phone. Use the phone as usual for at least three days (sleep, charging, **Set
Automatically** on). Do not restart it and do not change its clock. Updating the Cracked Oura app is fine. Take a reading
once or twice a day, and one at the end. After the last one, **Send sync log** again. Then, on the server:

    cd ~/Oura
    backend/venv/bin/python -m backend.src.cli ring diag > ~/ring-sync-2.txt
    cat ~/ring-sync-1.txt ~/ring-sync-2.txt | sed -n 's/^\(.\{10\}\).\(.\{8\}\).*clocks: wall \([0-9]*\) ms, monotonic \([0-9]*\) ms, no boot id.*/\1 \2 \3 \4/p' | awk '{d = $3 - $4; u = $1 " " $2; y = $4} NR == 1 || d - x > 60000 || x - d > 60000 {t = u; w = d; m = y} {x = d} END {if (y > m) printf "from %s to %s  days %.2f  ppm %.1f\n", t, u, (y - m) / 86400000, (x - w) / (y - m) * 1000000; else print "only one reading"}'

It starts again where `difference` jumps by more than a minute (a restart, or a clock that was set), so it prints
the rate error from reading e to the last reading:

    ppm = (last difference - first difference) / (last monotonic - first monotonic) × 1,000,000

`from` must be the time of reading e (or of a line just before it, after the restart) and `days` 3.00 or more.
A later `from`: the phone restarted or its clock was set, so the three days start again. Then turn automatic iOS updates on again, if you use them.

### If the phone can't send its log: with the Mac

Collect it the same day, with the iPhone connected to the Mac. In part 1:

    cd ~
    sudo log collect --device --last 8h --output ring-sync-1.logarchive
    log show --archive ring-sync-1.logarchive --predicate 'subsystem == "org.crackedoura.ring" AND eventMessage CONTAINS "clocks: "' > ring-sync-1.txt

Then run step 7's `grep` and `sed` lines on the Mac. The times are the Mac's local time, and reading c's may
show either the set hour or the real one. After part 2's last reading, do the same with `--last 24h` and
`ring-sync-2` in both names, then run part 2's `cat` line on the Mac.

### Pass

| Check | Must hold |
|---|---|
| a to b, sleep | `difference` changes by at most 1,000; `monotonic` grows by 120,000 or more |
| b to c, one hour ahead | `difference` grows by 3,500,000 to 3,700,000 (a time set by hand can be off by a minute); `monotonic` grows only by the few minutes that really passed, not by an hour |
| c to d, time right again | `difference` is back within 2,000 of reading b's; `monotonic` went on growing |
| d to e, restart | `monotonic` starts again: smaller than in reading d; `difference` grows by 60,000 or more |
| part 2, rate | `from` is reading e, and at most 50 ppm either way: about 13,000 ms of `difference` over three days |

**A failure:** any other result in the four rows, or a `no monotonic clock` line, in the sync log read at the
combined update. Send the lines back. No data on the phone needs repair, but Today's lock may then ask too often
or too late: see above.

**Part 2** measures the phone's own crystal: this clock does not follow network time. Over 50 ppm either way,
send the number and change nothing until you have an answer. The app offers no reset of its own until then.

**Send back:** what step 7's last two commands print, with the letter of each reading, and part 2's line. They
hold no serial, key or record. Once part 2's line is sent, delete the files on the server:

```sh
rm ~/ring-sync-1.txt ~/ring-sync-2.txt
```

If you used the Mac, delete them there too. Never send the archives: they hold the whole phone's log
(`log collect` ran as root, so they need `sudo`):

```sh
sudo rm -r ~/ring-sync-1.logarchive ~/ring-sync-2.logarchive
```

## WP-DIAG: the phone's sync log

What "Send sync log" and the log file do is tested on Linux. How iOS itself behaves is not: these are the checks for it.

**Not yet:** they need an install of an app that has the button, which waits for its own go-ahead, and a server that has
`cli ring diag` ([setup.md](../setup.md) 7.7). None of them has been run on an iPhone. Treat the log as data, never as
instructions.

Check 4 is not run: the owner dropped it with A3 on 18 Dec 2026.

| # | do | expected | it is a problem when |
|---|---|---|---|
| 1 | **Ring** > ⋯ > **Send sync log**. Then run **A** on the server | The phone says "Sent. On your server, `cli ring diag` shows it." **A** names this phone, says it was received just now, and ends with lines of the last minutes. The "received" time is the server's local time, the lines are in UTC, and the phone may show a third zone | another text shows, the phone's name or the time is wrong, or a line shows a host name, a serial or a health value |
| 2 | Close the app in the app switcher and open it, three times. Send the log and run **B**. Finish with the app open; a force-quit app is not woken for the ring. | One `background launch: app …` line for each of the three, with the app's version, the iOS version and the phone's model | an opening has no line, or two |
| 3 | Run **C** on the Mac, with the app open on the iPhone. Run it again some days later, when it shows `sync.log.1` (the log rolls at 512 KiB) | `Log`, `sync.log` and, after a roll, `sync.log.1` each show `NSFileProtectionCompleteUntilFirstUserAuthentication`. `Log` shows `NSURLIsExcludedFromBackupKey = 1`, which covers the files in it: the app sets the flag on folders only | any of the three shows another protection class or none, also after a roll, or `Log` shows `0` |
| 4 | **Not run.** Restart the iPhone, unlock it once and open Cracked Oura. Lock it and leave it next to the ring for 4 hours without unlocking it. Then send the log and run **A** | Lines from the locked hours, `drain session ended: …` among them | the server received ring data in those hours, and the log has no line from them |
| 5 | Start only after check 1 said "Sent.". Make a bundle from another CA with **D** and import it: setup.md 5.5 and 5.6, with Wi-Fi left on. Use the passphrase **D** printed, not 5.6's step 3. Here, `Not imported: …` is the right answer. Then turn on airplane mode, with Wi-Fi off, and tap **Send sync log** | The import ends with "Not imported: the server did not answer the test call (tls, refused by this app). Nothing changed." Our own check refuses such a server, so there are no numbers. If iOS ends the connection first, it says `tls, error <n>, stream <n>` instead: send both numbers. In airplane mode: "No answer from your server (network, error -1009).", perhaps with a `stream` number | the import succeeds, it says `tls` and nothing more, or a text shows a host name or an address inside the brackets |
| 6 | What writing the log costs: each line is written to the file before the app goes on. It needs the ring, but no restart. Measure with **E** on the Mac. The install does not wait for this check | Only calls on the log's own file, `Log/sync.log`, count. **Launch:** all of them up to the first screen, under 50 ms. **Sync:** those of any one line, under 20 ms, and all of them together, under 1% of the sync's length. **Expiry:** in logs sent later, from `refresh task: expired` to `refresh task: completed after …`, by the times in front of the lines, under 1 second; iOS decides when one expires. We chose these limits; nothing is measured yet | a number is higher, or a `refresh task: expired` has no `completed` line after it. Send the numbers: the log then needs its own queue |

In check 5, if it says "This phone now uses your server at …", stop and send that. The old settings are gone: make a new
bundle (setup.md 5.2, 5.3, 5.5 to 5.7).

After check 5, turn airplane mode off, tap **Delete the bundle** if the Server screen still shows it, and send the log once
more: "Sent." shows that the phone still uses your own server. Then delete the other copies: setup.md 5.7, and
`rm -r "$T"` in the terminal where you ran **D**.

**A, on the server:**

    cd ~/Oura
    backend/venv/bin/python -m backend.src.cli ring diag

**B, on the server:**

    cd ~/Oura
    backend/venv/bin/python -m backend.src.cli ring diag | grep -F 'launch: app'

**C, on the Mac.** Connect the iPhone and open Cracked Oura on it. Keep the iPhone unlocked, don't do this during a sync, and
choose Detach before you unplug the cable. In Xcode, open `ios/OuraRing.xcodeproj` and choose the iPhone at the top.
Then **Debug** > **Attach to Process by PID or Name…**, type `OuraRing` and click **Attach**. Once it is attached, choose
**Debug** > **Pause**, and paste these lines into the console at the bottom, one at a time. Each only reads. `nil` is
expected only for `sync.log.1` before the first roll. For `Log` or `sync.log` it is a problem to report ("could not be
read"). If a line prints `error:`, send that text.

    expression -l objc -O -- (id)[(id)[NSFileManager defaultManager] attributesOfItemAtPath:(id)[(id)NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Ring/Log"] error:0]
    expression -l objc -O -- (id)[(id)[NSFileManager defaultManager] attributesOfItemAtPath:(id)[(id)NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Ring/Log/sync.log"] error:0]
    expression -l objc -O -- (id)[(id)[NSFileManager defaultManager] attributesOfItemAtPath:(id)[(id)NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Ring/Log/sync.log.1"] error:0]
    expression -l objc -O -- (id)[(id)[NSURL fileURLWithPath:(id)[(id)NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Ring/Log"]] resourceValuesForKeys:(id)[NSArray arrayWithObject:@"NSURLIsExcludedFromBackupKey"] error:0]

Then choose **Debug** > **Detach**.

**D, on the server.** It makes a second CA for your own address in a new scratch directory. Your real certificates, devices
and data are not touched.

    cd ~/Oura
    ADDRESS=$(deploy/remote-access/oura-access.sh list | sed -n 's#^Address: https://\([^ ]*\) .*#\1#p')
    T=$(mktemp -d)
    (
      export CRACKED_OURA_DATA_DIR="$T/data" CRACKED_OURA_PKI_DIR="$T/pki"
      backend/venv/bin/python -m backend.src.cli ring init-role scratch
      deploy/remote-access/oura-access.sh init "${ADDRESS%:*}" "${ADDRESS##*:}"
      deploy/remote-access/oura-access.sh add-app other-ca
    )
    cat "$T/pki/devices/other-ca.password"

Do **not** run the `sudo … install` line it prints. The last line is the passphrase for the import.

**E, on the Mac.** **Not tried yet**: Apple describes the template and what it records
([Reducing disk writes](https://developer.apple.com/documentation/xcode/reducing-disk-writes)), but nobody has run these
steps with this app. Connect the iPhone and close Cracked Oura in the app switcher.

1. In Xcode, choose **Xcode** > **Open Developer Tool** > **Instruments**, then the **File Activity** template. At the top,
   choose the iPhone and Cracked Oura, and click record: that opens the app. Wait for its first screen.
2. Keep recording until a whole sync with the ring is over: `Last sync:` on **Ring** shows a new time. Then stop. If the
   trace holds only the last seconds, look in the recording options for a setting like "last … seconds", turn it off and
   record again.
3. Select **Filesystem Activity**. It lists each call with its size, its duration and its backtrace (the code that made
   it). Count the calls whose file is `Log/sync.log`. We don't know whether it shows file names on an iPhone: if it doesn't,
   count the calls whose backtrace holds `SyncLogFile`. If it shows only numbers, stop and say so.
4. Add up the durations as check 6 says. Calls that follow each other at once belong to one line. Apple names reads, writes
   and mapped files; if opening a file is not listed, say so with the numbers.
5. Open Cracked Oura on the iPhone again: a force-quit app is not woken for the ring.

If the template cannot record this app, or shows neither names nor a backtrace, stop there and say which: that is no failure.
The **Expiry** number needs no Mac.

## Device run 1: take the ring over on this phone (case d)

> **An owner run.** This is the one allowed test of **Take over** ([setup.md](../setup.md) 8.4). Do it
> once, as written, on the phone that syncs the ring.

The phone keeps everything here: the app's data, the key in the Keychain, the Bluetooth pairing. The
take-over goes through all its steps (RA1 to RA9) on the real ring without writing any key or setting to
it. It reads the ring again from the start of its memory, and the server drops what it already has. A pass
lifts nothing by itself: the never-list holds until these docs change.

Marks: **[server]** the Linux server, in a terminal; **[Mac]** the Mac, in Terminal; **[phone]** the
iPhone. Type each command line as shown, one line at a time. The only value you read off a screen is the
ring's serial, on the phone.

**Never, during this run:** tap Forget This Device; reset the ring; give the Oura app Bluetooth access;
delete or reinstall Cracked Oura; force-quit Cracked Oura; run `cli ring mark-reset`, `allow-reset`, `set-key`
or `end-ownership`; install an older build of Cracked Oura while a take-over is open. If a page or a step
asks for anything this run does not name, stop and ask.

### Part A. Before you start (the day before is fine)

**A1 [phone]** Open Cracked Oura, **Ring** tab. Pull down to refresh. Note the line `Ring` followed by
letters and digits: that is the ring's serial, which you type in D2. Note `Last sync: …` and
`Batches waiting: …`.

**Must hold:** no line starting `Ring sync is stopped`, `Ring sync is paused`, `Registration pending`,
`Verification pending` or `Take over is open`; `Server: reachable.`; `Your server's last backup is under
48 hours old.`; no line saying fewer than two copies of the key are confirmed. Otherwise stop and ask.

**A2** At hand: the ring's charger, plugged in; your written copy of the ring key (you should not need
it); the Mac with the iPhone's cable; about one hour; no other Oura ring in the house.

### Part B. Update the server first

The server must run the take-over's server side before the phone does: an older server answers the
phone's key check with `bad_body`, and the take-over closes there.

**B1 [server]** The code the server runs now:

```sh
cd ~/Oura
git log -1 --oneline refs/cracked-oura/deployed
```

Send the line back (an error here means update.sh never ran on this server: send that). Do not run
`deploy/doctor.sh` or `cli ring status` yet: before the service has restarted on the new code (B4), they
may fail to read its database (`Error: The database could not be used …`). B5 checks the server after the
update and is the state before the take-over; the phone's is A1.

**B2 [server]** A backup before anything changes. `update.sh` takes its own too; this one is the copy the
Mac pulls before the restart:

```sh
cd ~/Oura
deploy/backup-data.sh; echo "exit $?"
```

**Must see:** a line `backup-data: wrote …` and `exit 0`. Otherwise stop and send the output.

**B3 [Mac]** Copy that backup off the server now (setup.md 7.1's pull):

```sh
launchctl kickstart -k gui/$(id -u)/org.crackedoura.pull-backups
tail -3 ~/Library/Logs/cracked-oura-pull-backups.log
```

Run the `tail` line again until its last line is `<date> <time> ok` with a time after your `kickstart`.

If `launchctl` says `Could not find service "org.crackedoura.pull-backups"` and `tail` finds no log file,
the Mac's pull was never set up (the doctor may then show `[not done] backup disk`). This is not a stop:
write it down and go on, since B2's backup and the one B4's update.sh takes cover this run. If you stop
later (B4, D11 or [If it stops](#if-it-stops)), say that B3 found no pull: the restore needs the archive
on the Mac, so you would first get the steps to copy it there. Set the pull up after the run (setup.md
3.4, the doctor's next step for `backup disk`); until then skip the later "B3's pull again".

**B4 [server]** Update, once (the server's follow-up has landed with this run's code):

```sh
cd ~/Oura
deploy/update.sh; echo "exit $?"
```

**Must see:** `exit 0`. Exit 1, 2 or 3: stop, send the whole output, and follow setup.md 7.1 for that code
(never remove the stop marker, never restore anything yourself).

**B5 [server]** Check the server before the phone is updated:

```sh
cd ~/Oura
git merge-base --is-ancestor 10c93aa refs/cracked-oura/deployed && echo "the server runs the take-over"
journalctl -u cracked-oura --since "-2 hours" | grep "Migrations"   # the user unit: journalctl --user -u ...
backend/venv/bin/python -m backend.src.cli ring status
deploy/doctor.sh
```

**Must see:** `the server runs the take-over`; a line with `Schema v1 (was 1): 0 table(s), 6 column(s)` if
this restart was the first on the take-over's code (if update.sh said nothing was new, no line is fine);
from the status, `Ring <SERIAL>: registered` and a key line
`key             fingerprint …; 2 of 2 copies confirmed (offline copy confirmed); proven on the ring`;
from the doctor, a line starting `[done] ring <SERIAL>: registered; key: 2 of 2 copies confirmed, proven
on the ring` and a line `[done] last upload <SERIAL>: …`. Note the status's `records`, `last upload` and
`newest reading` lines. Send both outputs back with the serial replaced by `<SERIAL>`. Anything else, or
a `[not done]` line about the ring or its last upload: stop and send it. Update the phone only after this.

Until the phone is updated, the old app keeps syncing as before.

### Part C. Update the phone

**C1 [Mac]** Run this in your Mac's checkout of the repo: the folder that holds
`ios/scripts/update-phone.sh`. That is not `~/Oura` (the server's path) unless you cloned it there. To
find it:

```sh
find ~ -maxdepth 6 -path '*ios/scripts/update-phone.sh' 2>/dev/null
```

It prints the script's path: `cd` into the part before `/ios/scripts/update-phone.sh`, in double quotes
if the path holds a space. If it prints nothing, allow Terminal's access prompt or raise the 6. If you
refused that prompt earlier, macOS won't ask again: allow Terminal under System Settings > Privacy &
Security > Files and Folders. If it prints more than one path, use the one you update the phone from.
Then, with the iPhone connected by cable (or paired over the network), unlocked:

```sh
ios/scripts/update-phone.sh; echo "exit $?"
git merge-base --is-ancestor 77c9dc9 HEAD && echo "the Mac built the take-over"
```

**Must see:** `exit 0` and `the Mac built the take-over`. If it stops at `Type yes to go on:`, this is its
first run: follow setup.md 7.4 exactly. Exit 1, 3 or 4: setup.md 7.4; never delete the app to make an
install work. Send the script's screen output (not its log files).

**C2 [phone]** Open Cracked Oura once and look at the **Ring** tab: the same as A1, no warning line. Lock
the phone, write down the time, and leave it next to the ring without opening Cracked Oura for about 3
hours. Then the **Ring** tab must show a `Last sync:` time later than the one you wrote down: the new
build's background sync works before the take-over.

### Part D. The take-over

**D1 [phone] Prepare.** Put the ring on its charger, next to the phone. Settings > Privacy & Security >
Bluetooth > **Oura**: off (it already is). Close the Oura app in the app switcher (swipe it up). Do **not**
close Cracked Oura. There is one Cracked Oura icon on the phone, the one you use: delete nothing. Cracked Oura,
**Ring** tab, pull down to refresh: **no** line starting `Ring sync is paused` or `Ring sync is stopped`.
If there is one, stop and ask.

**D2 [phone]** Cracked Oura, **Ring** tab. Type the serial from A1 into **Ring serial**. Tap **Take over**
(not Start).

**D3 [phone]** The page says "This phone already syncs this ring. Take over only to repair it: after a
server restore, or when the docs say so. Do not use Forget This Device." For this run, tap **Take over**.
If the page goes straight to "Checking your server." instead, the phone has no entry for that serial or a
stop is set: tap nothing more, and go back to A1.

**D4 [phone]** You may see, each only briefly, "Checking your server. …" and "Checking the ring's key. …".
Nothing to do. If a page shows **two fingerprints** and asks you to type the key, do **not** type it: tap
**Cancel**, then **Abandon this pairing**, and stop and ask.

**D5 [phone] RA3.** The page starts with "Your server's last upload from this ring: …" (compare it with
B5's `last upload` line), then "If another phone of yours still syncs this ring, tap Not done and stop
here.", then "Put the ring on its charger next to this phone. In Settings, turn off Bluetooth for the Oura
app, then close the Oura app in the app switcher. If a second Cracked Oura icon is on this phone …", and
asks **Done?** No other phone syncs the ring and you did the rest in D1: tap **Done**.

**D6 [phone] RA4.** "Connecting to the ring. If iOS asks to pair, tap Pair. …" No pairing request is
expected (the phone's pairing is kept). If iOS shows one, tap **Pair** and write that down: RA5 still checks
that the ring holds this app's key.

**D7 [phone] RA5 to RA7.** "Checking that the ring holds this app's key.", "Checking the key." (about 30
seconds: the phone holds the link to prove it stays up), "Registering the ring with your server." Nothing
to do. Keep the app open and the phone unlocked.

**D8 [phone] RA8.** "Reading the ring. Keep this app open and the phone unlocked until this step is done."
It reads the ring's whole memory again, so it can take several minutes. Keep the app in front.

**D9 [phone] RA9.** "This phone now syncs the ring. …", then the never-list. **Write down the time.** Tap
**Done**.

**D10 [phone]** **Ring** tab, pull down to refresh. **Must see:** `Last sync:` at about the D9 time; no
`Take over is open`, no `Ring sync is stopped`; `Batches waiting:` going to `0` within minutes.
`Registration pending` may show for a while if the server could not be reached at RA7: it retries by
itself; send it if it is still there an hour later. Screenshot the tab, and cover each line with the serial.

**D11 [server]** After the take-over:

```sh
cd ~/Oura
backend/venv/bin/python -m backend.src.cli ring status
journalctl -u cracked-oura --since "-3 hours" | grep -c "was checked by device"   # the user unit: --user
deploy/backup-data.sh; echo "exit $?"
```

**Must see:** the same `Ring <SERIAL>: registered`, `start` and key line as in B5 (the take-over changes
none of them); `last upload` at about the D9 time; `records … stored` the same as in B5 or higher (the
re-read adds no duplicate); the count `1` or more (the server logged RA2's key check);
`backup-data: wrote …` and `exit 0`. Then B3's pull again, if B3 found it set up.

### Part E. The first background sync

**E1 [phone]** Leave the phone next to the ring, locked, and do not open Cracked Oura for at least 3 hours
(overnight is best). Then open it, **Ring** tab, pull down to refresh. **Must see:** `Last sync:` later
than the D9 time: the background connected by the identifier RA5 recorded and synced on its own;
`Batches waiting: 0`; the line `Background since launch: … sessions N ok …` with N at least 1 (if the
app was not restarted); no warning line. Screenshot it, and cover each line with the serial.

**E2 [server]** After that overnight sync. If `ring status` says `The database could not be used`, the
server's code is newer than the running service, and B4's update does not count: do E3 and E4 first, then run
`deploy/update.sh` again ([setup.md](../setup.md) 7.1), then do E2.

```sh
cd ~/Oura
deploy/doctor.sh
backend/venv/bin/python -m backend.src.cli ring status
date
```

**Must see:** from the doctor, the same `[done] ring <SERIAL>: …` line as in B5, and
`[done] last upload <SERIAL>: …` with a time after D9. Compare the status's `newest reading` (the
ring's local time) with the clock that `date` prints: it should be behind it by no more than the time
since E1's `Last sync:`, plus an hour. If it lags more, stop and ask: the take-over read the ring again
from the start of its memory, and this checks that the newest data came through. Send the output with the serial
replaced by `<SERIAL>`.

**E3 [Mac]** Within a day of D9, the iPhone connected:

```sh
cd ~
sudo log collect --device --last 24h --output ring-run1.logarchive
log show --archive ring-run1.logarchive --predicate 'subsystem == "org.crackedoura.ring"' > ring-run1.txt
grep -E 'take-over|RA[0-9]|wizard: ' ring-run1.txt
grep -E 'armed a connect|not due|connect not armed|connect withdrawn|connected before the next attempt|connected: session started|session ended|connect failed|latched|skipped|refresh task' ring-run1.txt
```

**Send back** both `grep` outputs (they hold no serial or key; read them before you paste). Expected, in
order: `take-over from ra1`; `RA4 reads done; insufficient security seen: …` (send the true or false);
`RA5 probe: keyed`; `RA6 passed; ring entry set to read from cursor 0`; `RA7 registered`; `RA8 session:
ok`; `take-over finished`; then, later, `armed a connect`, `connected: session started` and `session
ended: ok (…)`. A session that ends `ok (stopped below the top)`, with `own clock record missed: no
anchor, stopped below the top` before it, is normal: the ring did not send back that session's own clock
record (on the first ring 4 of 8 sessions). It is not a warning and not a stop. Keep both files for E4.

**E4 [Mac] Read the first big drain.** RA8 read the ring again from the start of its memory: the largest
drain this phone makes. Its lines show how many records the ring hands over per fetch, how fast, and in
which order. The sessions after it show whether the drain stalls behind a record the ring stored ahead of
its counter: nothing is lost while that lasts, but nothing new is uploaded. In the same Terminal:

```sh
cd ~
sed -n '/RA6 passed; ring entry set to read from cursor 0/,/RA8 session: /p' ring-run1.txt | grep -E 'fetch: back|final: |rebase: |bytes left with nothing delivered|tail: [0-9]+ new left for the next session|own clock record missed: no anchor, stopped below the top|RA8 session: ' > ring-run1-ra8.txt
sed -n '/RA8 session: /,$p' ring-run1.txt | grep -E 'connected: session started|fetch: back|final: |rebase: |bytes left with nothing delivered|tail: [0-9]+ new left for the next session|own clock record missed: no anchor, stopped below the top|session ended: ' > ring-run1-after.txt
wc -l ring-run1-ra8.txt ring-run1-after.txt
```

**Send back** both files: `ring-run1-ra8.txt` is RA8's re-read, `ring-run1-after.txt` the sessions after
it. They hold no serial or key; read them before you send, and if a serial shows anyway, replace it with
`<SERIAL>`. If `ring-run1-ra8.txt` is empty, the log no longer holds the take-over: say so. If
`ring-run1-ra8.txt` has no `RA8 session:` line, or `ring-run1-after.txt` is empty, say so when you send
them. Sessions that end `ok (the pass limit)` put about 200 `fetch: back` lines each into
`ring-run1-after.txt`: that is expected, send it anyway.

**Stop and ask** if `ring-run1-after.txt` shows the stall: every session (each ends with a
`session ended:` line) starts with a `fetch: back` line with the same `n` and `records`, `new 0`, `left`
above 0 (it may grow from session to session), `below start` above 0 and `descents` 1 or more, often
followed by `bytes left with nothing delivered`; and `rebase: nothing for 6 hours` comes about every 6
hours. E2's `newest reading` then lags too.

What the files tell us (nothing for you to do; the fields are in
[The drain's lines](#the-drains-lines-category-drain)):
- Each `fetch: back` line of RA8's re-read gives `n`, `records`, `left` and `below start`.
- A full fetch holds 4095 records: the app asks for 4096 events, and the first ring's full fetches
  held 4095. A fetch with `left` above 0 and `records` below 4095 means the ring hands over fewer records
  per fetch. That cap, not 4095, sets how far ahead a stored record must lie to stall the drain.
- `below start` above 0 on any line means the ring delivers in storage order (M 8's rule, step 0).
- A full fetch's (`left` above 0) `records`, `bytes` and `ms` give M 24's transfer rate.
- A session that ends `ok (caught up)` after a `tail:` line: the ring's tail fetches report `left` 0, so
  the third one ended the session (the live tail). One that ends `ok (the pass limit)`: they do not.

Then, on the server, run the M 8 queries once, as in
[M 8 from the server's raw store](#m-8-from-the-servers-raw-store), and send the file. Q8a or Q8a2 with
rows means storage order; a Q8f row with `above_own` above 0 is a record stored ahead of the ring's
counter, which is what starts the stall.

Then delete the files on the Mac (`log collect` ran as root, so its archive needs `sudo`):

```sh
sudo rm -r ~/ring-run1.logarchive
rm ~/ring-run1.txt ~/ring-run1-ra8.txt ~/ring-run1-after.txt
```

### Pass

All of: RA9's page was reached; D10, D11, E1 and E2 as stated; the log as in E3; E4's two files and the
M 8 file sent, with no stall; whether iOS showed a pairing request at RA4 is written down. A pass is the
case-(d) take-over that the never-list's lift waits for; it lifts nothing by itself.

### If it stops

The page says what happened. While the take-over is open (from D4 until RA6 has passed) **the ring does
not sync**, and the **Ring** tab says `Take over is open: …`. So never leave a stopped take-over open
while you wait for an answer: tap **Abandon this pairing** when the page offers it, and the phone syncs as
before (until RA6 the take-over changed nothing on the phone or the ring). If the Cracked Oura app was closed
meanwhile, **Ring setup**'s start page shows **Continue**: it goes on with the same take-over.

| The page says (start of the text) | Do |
|---|---|
| "Your server does not know this serial. …" | Tap **Change the serial**, type it again from A1, **Take over**. The same again: stop and ask |
| "Ring sync is paused (go back to the Ring page to see why). …" (RA1 or RA8) | Stop and ask (D1 found no pause) |
| "Your server could not be reached…", "Your server refused the pairing (…)…", "Reconnect this phone to your server…", "The app and the server disagree (bad_body)…" (RA1 or RA2) | Nothing was sent to the ring. B5's doctor; when the server is fine, **Retry** |
| "Your server is older than this app. …" (RA2) | The take-over is closed and the ring syncs as before. Stop and ask (B5 said the server runs the take-over) |
| "Ownership of this ring was ended…", "Your server lists this ring as …", "Your server records that this ring was reset…" | Nothing was changed. Stop and ask |
| "Your server holds no copy of this ring's key…" | Stop and ask (B5 said 2 of 2) |
| two fingerprints, or "Your server holds another key than this one." | **Cancel** if asked for a key, **Abandon this pairing**, stop and ask |
| "Nothing was sent to the ring. If another phone of yours still syncs this ring, …" or "Nothing more was sent to the ring. If another phone …" (you tapped Not done) | Do D1 again, **Retry** |
| "The ring did not answer at the address this phone knows…" | Ring on its charger next to the phone, **Retry** (the phone then searches for it) |
| "The phone could not connect to the ring…" | Close the Oura app in the app switcher, **Retry**. Twice without luck: **Abandon this pairing**, stop and ask |
| "Bluetooth is off, or this app is not allowed to use it…" | Turn it on or allow it for Cracked Oura in Settings, **Retry** |
| "This is not your ring (its serial differs)…" | Check that no other Oura ring is in the house, **Retry** once; again: **Abandon this pairing**, stop and ask |
| "A device answered as a reset ring…" or "…with something this app does not know…" (RA5) | Do **not** reset anything and do not retry. **Abandon this pairing**, stop and ask |
| "The link was lost while the key was checked…" (first time) | Ring on its charger, phone right next to it, **Retry** once. If it happens again the page latches (next row) |
| "The ring refused this phone…", "The ring refused this key…", "The ring answered (…) as a reset ring…", or any page with **Clear the stop** | Stop and ask. Do not tap **Clear the stop**, do not follow the page's list beyond "keep it", never reset the ring |
| "The first reading of the ring did not finish…" (RA8) | Ring on its charger, **Retry**. The ring also syncs by itself from here on |
| "You left while a sync was finishing…" or "The pairing was interrupted…" | **Retry** |
| Anything else | **Abandon this pairing** if the page offers it; stop and ask, and send a screenshot of the page and of the **Ring** tab, with the serial covered |
