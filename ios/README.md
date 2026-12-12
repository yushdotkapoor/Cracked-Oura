# ios/

Swift code for the ring bridge lives here and nowhere else in the repo.

- `ios/RingCore/` - SwiftPM package with all pure logic (codec, drain, outbox,
  pairing). It must build and pass its tests on Linux as well as on the Mac,
  so Apple-only imports (CoreBluetooth, UIKit, SwiftUI, BackgroundTasks,
  Security, CryptoKit) are guarded with `#if canImport(...)`.
- `ios/App/` - the iPhone app target (XcodeGen `ios/project.yml`), kept thin
  over RingCore. The app itself is built with Xcode on a Mac. Its system
  adapters (`ios/App/Sources`) are also a SwiftPM package (`ios/App/Package.swift`)
  so that their logic builds and is tested on Linux; the parts inside
  `#if canImport(CoreBluetooth / Security / os)` compile only with Apple's SDK.

## Never delete the app

> [!CAUTION]
> After the switch-over (once the app has put its key on the ring), the app's data cannot be
> rebuilt yet: lose it and the app cannot sync that ring again by itself (Take over, step
> 8.4 of docs/setup.md, is built but has not yet passed on a phone). Until these docs lift
> an item, **never** delete the app, change its team or bundle id (both are fixed from the
> first install on the phone), count on a backup restore or a new iPhone, tap Forget This
> Device for the ring in iOS Settings, reset or erase the iPhone (Settings >
> General > Transfer or Reset iPhone: Reset All Settings, Reset Network Settings, Erase All
> Content and Settings; each drops the Bluetooth pairings as Forget This Device does, so never
> try them on this phone), run `cli ring end-ownership`, or give the Oura app Bluetooth access
> again (with it, the Oura app could replace the ring's key with its own). Don't force-quit the
> app either: that does not lock you out, but it stops syncing until you open the app again.
> Install every new build over the app instead, with the same team and bundle id: an update
> keeps its data and Keychain. If Xcode offers to delete the app to install, refuse. The details:
> [docs/setup.md](../docs/setup.md#keep-the-app-its-team-and-its-bundle-id).

The team and the live bundle id live in the gitignored `ios/Local.xcconfig`, which
`ios/Signing.xcconfig` reads (`DEVELOPMENT_TEAM` and `CRACKED_OURA_BUNDLE_ID`; the
repository's `org.crackedoura.ring` is for the simulator only).

## Swift toolchain on the Linux server

A user-level toolchain is installed with swiftly (the official swift.org
installer); no sudo was used and no shell profile was modified, so it must be
loaded explicitly in each shell:

    source ~/.local/share/swiftly/env.sh
    swift --version      # Swift 6.4.3, x86_64-unknown-linux-gnu

Everything lives under `~/.local/share/swiftly` (swiftly itself in `bin/`,
toolchains in `toolchains/`). `swiftly list` shows what is installed,
`swiftly update` moves to a newer release, and deleting that directory removes
it all.

`ios/.swift-version` pins everything under `ios/` to the Swift of the owner's Xcode (Xcode 26.6 ships Swift 6.3.3); when the owner's Xcode moves, `swiftly install <its Swift>` and write that version to the file.

swiftly reported that `libcurl4-openssl-dev` is not installed on this server
(it also names `gnupg2` and `pkg-config`, which Ubuntu 24.04 already provides
as `gnupg` and `pkgconf`). Building and testing a package that uses
Foundation and FoundationNetworking works without it. If a later build fails
looking for curl headers, the fix is:

    sudo apt-get install libcurl4-openssl-dev

## Running the package tests

    source ~/.local/share/swiftly/env.sh
    cd ios/RingCore
    swift build
    swift test                          # all tests
    swift test --filter RingCoreTests.SomeTestClass

Build products go to `ios/RingCore/.build/`, which must stay untracked.

The J test build's configuration (`RING_J_TEST`; `docs/dev/ring-device-tests.md`)
leaves out the wizard, the sync and every command outside the J set. Its tests
are `Tests/RingCoreJTests`, in their own build directory:

    RING_J_TEST=1 swift test --scratch-path .build-jtest

`CodecWireCrossCheckTests` feeds Swift-encoded batches to the server's own
parser (`backend/src/ring/wire.py`) through
`ios/RingCore/Tests/CrossCheck/wire_crosscheck.py`. It needs the backend's
Python environment (pydantic) and is skipped without one. Point it at the
backend virtualenv:

    RINGCORE_PYTHON=/path/to/backend/venv/bin/python swift test

Without `RINGCORE_PYTHON` it uses `backend/venv/bin/python` of the same
checkout when that exists. Python runs with `-I -B`, so it writes nothing
next to `wire.py`. The script itself follows the backend's black and flake8
settings (`backend/pyproject.toml`, `backend/.flake8`).

### The drain engine's tests

The drain tests (`Drain*Tests`) run every task of a sync session on a test
executor with a virtual clock (`Tests/RingCoreTests/DrainSim.swift`) against
a simulated ring that answers the protocol and checks every write against the
Allowlist, so they are deterministic and take no real time. This works because
RingCore starts only structured child tasks (task groups), which inherit the
session task's executor; an unstructured `Task {}` in RingCore would escape it.

- `DrainOracleTests` compares the engine with the design check's Python model
  of the drain table (`drain14.py` / `g12.py`); the expected numbers, and the
  sizes they were produced at, are in the file's header.
- `DrainModelTests` runs random rings and server answers and checks the
  invariants listed in its header. `WP5B_SEEDS=500 swift test --filter
  DrainModelTests` runs more seeds than the default 40 (`WP5B_FIRST=<seed>`
  starts there, to run chunks side by side); `WP5B_TRACE=<seed>`
  runs one seed and prints every session; `WP5B_REPORT_REBOOT=1` prints what
  each seed whose ring rebooted lost (restart handling is still open).

What the app's implementations (WP6a) must do for RingCore:

- `RingClock.sleep(ms:)` returns early when its task is cancelled
  (`Task.sleep` does); the session's timers rely on it.
- `RingTransport.connect()` returns or throws soon after `disconnect()` is
  called while it is pending (cancelling a CoreBluetooth connection does).
- `FileStore.list` returns `[]` for a directory that does not exist yet, and
  `writeDurably` creates missing parent directories; a rename between
  `Outbox/` and `Outbox/rejected/` is atomic (one APFS volume).

The wizard's gate (`SessionGate`, amendment 17 G-5), for the pairing flow
(WP5c) and the app (WP6d):

- `await gate.enterPairing()` at the start of `PairingFlow.run` and before a
  retry of R16. From the call on no background session starts; it returns
  once no session of any ring runs, and sets the gate in that same step, so a
  background session never uses a transport while the gate is set; it
  returns `.entered` then (`SessionGate.Entry`, G-5 rule 8 as amendment 23
  section 2 states it). `run` calls `leavePairing()` exactly when its
  `enterPairing()` returned `.entered`, on every exit path: at once after
  R16's session, and on every exit, a cancelled one included. Leaving the
  waiting page cancels the waiting task: the call withdraws its request in
  one locked step, calls no observer, does not set the gate and returns
  `.withdrawn`; `run` then exits without `leavePairing()` and sends nothing.
  A cancel that comes after the grant still gives `.entered`. A task already
  cancelled when it calls gets `.withdrawn` at once.
- `gate.pairingSerial` is the ring whose connection the wizard holds.
  `PairingFlow.run`, and nothing else, calls `gate.setPairingSerial(serial)`
  when it takes the connection (R5, or R13 on a resume) and
  `setPairingSerial(nil)` at the hand-over before R16 and at every exit
  (rule 6). `leavePairing()` also clears it.
- While `enterPairing` waits (`gate.pairingWaits`), a running background
  session yields (G-5 rule 7 as amendment 20 section 2 states it): every
  row that would go to FLUSH or FETCH takes FINAL instead, without its action
  (no REBASE, cursor reset or back-off step), except a non-empty ACCEPT, which
  seals its records first. No fetch is sent after the call beyond the one in
  flight. The FINAL carries no anchor and never clears `replaying`. R16's own
  session (`fromPairing: true`) never yields.
- `runSession` asks the gate first. When it refuses (in this order: a session
  of that ring runs, the gate is set, `enterPairing` waits; R16's
  `fromPairing` call is refused only by the first) the session returns
  `.skipped(.alreadyRunning)`, `.skipped(.gateHeld)` or
  `.skipped(.pairingWaits)` with no transport call and no state change
  (rule 1; the order is the built one, which amendment 20 section 3 accepts).
  An engine already running a session returns `.skipped(.alreadyRunning)` the
  same way (T G-5). A START row's skip
  (state or key unreadable, latch, drain pause) is `.skipped(.other)` and
  calls `disconnect()` once. A ring key absent from the key store sets the
  latch instead ("this ring's key is not on this phone", `.latched`, one
  `disconnect()`): a deviation from a3:299-300 (audit critic-4). No rule reads the reason (amendment 18 G-5 (d)):
  it is for the log and the tests. The status screen matches the absent-key
  latch's reason to add the recovery: the key back with the wizard (P2), then
  the clear.
- `gate.addObserver` is called with `true` when the gate is set and `false`
  when it is cleared, before `enterPairing` or `leavePairing` returns.

What the app (WP6d) does with it (rules 3 to 5, as amendment 21 section 1
gathers them, with amendment 23 sections 3 and 4 point 8):

- Arming: no pending connect while `gate.pairingActive` or
  `gate.pairingWaits` is true; otherwise one for a ring only when `due` is
  true and `gate.sessionRunning(serial:)` is false.
- After `.skipped` (whatever the reason) it cancels that peripheral's
  connection, unless a session for that serial is running when it cancels or
  `gate.pairingSerial` equals that serial. This holds while the gate is set
  too.
- Its observer cancels every pending connect on `true`. On `false`, the
  release step: it cancels every connected peripheral for which no
  `runSession` call is in flight and which is not `gate.pairingSerial`, then
  re-checks the arming rule for every ring.
- When a waiting `enterPairing()` returns `.withdrawn` (no observer is
  called), it re-checks the arming rule for every ring.

`DrainGateTests` models this app around the engine and checks the rules over
random interleavings (`WP5B_GATE_SEEDS=<n>`, default 200).

On the Mac the same `swift test` works with the Xcode toolchain. The app
target is built there only:

    cd ios && xcodegen generate
    xcodebuild -scheme OuraRing ...

`ios/scripts/mac-check.sh` runs all of it on the Mac and writes a redacted
summary to send back; see `docs/dev/mac-first-build.md`. Its summarizer's test
runs anywhere: `python3 -I ios/scripts/test_mac_summary.py`.

## Reinstalling the toolchain

Follow https://www.swift.org/install/linux/ : download
`swiftly-x86_64.tar.gz` and its `.sig` from download.swift.org, import the
swift.org keys (`https://www.swift.org/keys/all-keys.asc`), check
`gpg --verify swiftly-x86_64.tar.gz.sig swiftly-x86_64.tar.gz` reports a good
signature, then:

    ./swiftly init --no-modify-profile --assume-yes --quiet-shell-followup

swiftly verifies the toolchain's own signature before extracting it.
