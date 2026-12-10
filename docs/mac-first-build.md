# The iPhone app's first build on the Mac

The iPhone app (`ios/`) was written and tested on Linux. Its Apple-only parts (the SwiftUI
screens, the app delegate, Bluetooth, Keychain) have never been compiled. One script on the
Mac builds and tests everything, then writes a short, redacted summary to send back. One run
should surface every problem at once.

## 1. One-time setup

- **Xcode 16.0 or later.** Both packages declare `swift-tools-version:6.0`, which Xcode 16
  introduced. The app targets iOS 17.0, which Xcode 15 already supports. The newest Xcode you
  have is best, because the code was developed with Swift 6.4. Open Xcode once to accept the
  licence. If `xcode-select -p` does not point into `Xcode.app`, run
  `sudo xcode-select -s /Applications/Xcode.app`.
- **An iOS simulator runtime:** Xcode > Settings > Components, or
  `xcodebuild -downloadPlatform iOS`.
- **macOS 15 or later**, if you can. On macOS 14 the wizard's simulation tests skip, because
  they need `TaskExecutor`. The summary lists every skipped test.
- **XcodeGen:** `brew install xcodegen`. It writes `ios/OuraRing.xcodeproj` from
  `ios/project.yml`. The generated project is not committed.
- **For the iPhone build only:**
  - Create `ios/Local.env` with one line:

        DEVELOPMENT_TEAM=ABCDE12345

    Use your team id, from Xcode > Settings > Accounts > your team, or from
    developer.apple.com > Membership. The file is gitignored, and the script never prints the
    id.
  - Sign Xcode in with that Apple ID (Xcode > Settings > Accounts).
- **Optional: the backend's Python, for 4 cross-check tests.** Without it, these tests skip:
  `CodecWireCrossCheckTests` (1), `UploadWireCrossCheckTests` (1) and
  `BundleCLICrossCheckTests` (2). They feed what Swift writes to the server's own parser and
  CLI. The backend needs Python 3.11 or later; the Command Line Tools' `python3` is 3.9.
  From the repository root:

      brew install python@3.12
      python3.12 -m venv backend/venv
      backend/venv/bin/pip install -r backend/requirements.txt

  The script uses `RINGCORE_PYTHON` if you set it, else `backend/venv/bin/python`.

## 2. Run the check, send back the summary

From the repository root:

    git pull
    ios/scripts/mac-check.sh --sim-run            # add --device once ios/Local.env exists

It takes a while: two SwiftPM test runs and four Xcode builds. Every step runs even when an
earlier one failed. The script itself works from any directory.

| step | what it does |
|---|---|
| preflight | Records the versions of Xcode, Swift, XcodeGen and macOS. Checks that the tree is clean and whether HEAD is `origin/main` (after a fetch). Only warns. |
| ringcore-build, ringcore-test | `swift build --build-tests` in `ios/RingCore`, then a check of the test binary (below), then `swift test --skip-build` |
| app-build, app-test | The same in `ios/App`. On macOS this compiles the TLS code for the first time; the live Keychain, Bluetooth and folder code is iOS-only and first compiles in the xcode-sim steps. |
| xcodegen | `xcodegen generate` in `ios/` |
| xcode-settings | The build settings Xcode derives: Swift version, `DEBUG`, deployment target |
| xcode-sim-release | Builds the `OuraRing` scheme in Release for the iOS Simulator: the app as it ships, without the fakes |
| xcode-sim-fakes | Builds the `OuraRing (scripted fakes)` scheme in Debug for the iOS Simulator |
| xcode-sim-tests | `build-for-testing`: compiles the app's test bundle for the simulator |
| xcode-sim-jtest | Builds the `OuraRing (J test)` scheme in Debug for the iOS Simulator: the probe-only J test build of docs/ring-device-tests.md |
| xcode-device (`--device`) | A signed Debug build for a real iPhone (`generic/platform=iOS`) |
| sim-run (`--sim-run`) | Boots an iPhone simulator, installs the fakes build, launches it with `-scriptedFakes` and saves a screenshot |

**What the run never touches.** The SwiftPM tests run as you, on your real home folder, so the
app's live parts are iOS-only: the Keychain store, the PKCS#12 import, Bluetooth, and the app's
Application Support and Documents folders. On the Mac the tests use in-memory stores, fakes and
folders under the temporary directory. Before each test run the script lists what the test
binary links (`nm -u`); if that includes the Keychain (`SecItem…`, `SecPKCS12Import`,
`SecKeychain…`), Bluetooth, notifications or background tasks, the tests do not run and the step
fails. So the tests never touch your login Keychain, Bluetooth, notifications, background
tasks, `UserDefaults` or the network, and write only under the temporary directory (SwiftPM
itself keeps its usual caches in `~/Library`). The cross-checks run the backend's Python on
files in the temporary directory; the CLI one gets a scratch `HOME` and `CRACKED_OURA_DATA_DIR`.
Only `--device` uses your Keychain: Xcode signs with your certificate and may fetch a profile
from Apple. The simulator builds are unsigned. Besides that, the network is used only by the
preflight's `git fetch`.

Everything goes to `ios/mac-results/<sha>/`, which is gitignored: one log per step,
`summary.md` and the screenshot. Send back **only the summary**, in one of two ways:

- **Paste it into the chat:** `pbcopy < ios/mac-results/<sha>/summary.md`
- **Commit it:** run `ios/scripts/mac-check.sh --save-summary`, which copies only
  `summary.md` to `ios/mac-summaries/<sha>.md`, then commit and push that file.

**The repository is public: read the summary first.** The script removes your home path, your
user, host and computer names, your full name, the team id, signing identities, provisioning
profiles, UUIDs, device and simulator ids, and email addresses. It also shortens every path
outside the repository. If anything personal is still there, delete it and say so. Keep the
logs and the screenshot on the Mac. If you are asked for a log, send only the lines asked for.

## 3. Walkthrough with the scripted fakes

The `-scriptedFakes` build runs the real app with a scripted ring (`RING0001`) and a scripted
server. It never touches Bluetooth, the network, the Keychain or the app's data folder.
Everything lives in a temporary folder. Nothing you tap here reaches a real ring or your
server, so tap freely.

After `--sim-run` the Simulator already shows the app. To run it again, use either of these:

- open `ios/OuraRing.xcodeproj`, pick the scheme **OuraRing (scripted fakes)** and an iPhone
  simulator, and press Run;
- run `xcrun simctl launch --terminate-running-process booted org.crackedoura.ring
  -scriptedFakes`.

Do not start it by tapping its icon. The icon launches the app without `-scriptedFakes`, and
that is the live app.

On first launch iOS asks about notifications; either answer is fine. The app has three tabs:
**Status**, **Ring** and **Server**.

1. **Status:** shows "Server: reachable." and "Your server's last backup is under 48 hours
   old.". Pull down to refresh.
2. **Server:** shows "Open a pairing bundle (.ouraring) with this app: …". There is nothing
   to do here.
3. **Ring:** shows a "Ring serial" field and **Start**. Type `RING0001` and tap **Start**.

Pages 4 to 24 follow, one by one. A page without buttons shows a spinner and moves on by
itself.

| # | step | the page shows | tap |
|---|---|---|---|
| 4 | P1 | "Checking your server." | - |
| 5 | P2 | "Choosing the ring's key." | - |
| 6 | P3 | "Saving the key on your server." | - |
| 7 | P4 | "Write the key down, …", "This is the ring's key." and eight groups of four hex characters | Note the groups, then tap **I wrote it down** |
| 8 | P4 | "Type the key you wrote down." and a hidden Key field; the key page is no longer reachable | Type the 32 characters (spaces are fine), then tap **Check** |
| 9 | P5 | "Ready for reset day. You need: …" | **Continue** |
| 10 | R1 | "Checking your server again before the ring is touched." | - |
| 11 | R2 | "Sync the ring one last time in the Oura app, then reset the ring …" and "Done?" | **Done** (do nothing in the real Oura app) |
| 12 | R3 | "In iOS Settings, turn off Bluetooth for the Oura app, …" and "Done?" | **Done** (change nothing in Settings) |
| 13 | R4 | "In iOS Settings, Bluetooth: tap the ring and choose Forget This Device. …" and "Done?" | **Done** (change nothing) |
| 14 | R5 | "Connecting to the ring. If iOS asks to pair, tap Pair." then "Did iOS show a Bluetooth pairing request, and did you tap Pair?" | **Yes** (no real request appears) |
| 15 | R6 | "Checking that the ring is reset." | - |
| 16 | R7 | "Checking that the phone and the ring stay paired." then "Did iOS show a pairing request again?" | **No** |
| 17 | R8 | "Last checks before the key is installed. …" | - |
| 18 | R9 | "Installing the key." / "Checking whether the key arrived." | - |
| 19 | R10 | "Checking the key." | - |
| 20 | R11 | "Telling your server that the ring accepted the key." | - |
| 21 | R12 | "Reconnecting to the ring. This takes about a minute." | - |
| 22 | R13 | "Setting up the ring." then "The ring reports bundling off. Send the command that turns it on (2f 02 03 01)?" | **Turn it on** |
| 23 | R14 to R16 | "Setting the ring's clock.", "Registering the ring with your server.", "Reading the ring for the first time." | - |
| 24 | R17 | "The ring is set up. Its key is saved on this phone, on your server and in your written copy. …" | **Done** |

You may also see "Finishing a sync with your ring…" with only a spinner. That page waits for a
background sync to end; leave it be. Switching tabs while it is up cancels the run, by design.

25. **Ring:** back on the start page.
26. **Status** (pull down to refresh): "Ring RING0001", "Last sync: …", "Batches waiting: …"
    and "Ring RING0001: fewer than two copies of its key are confirmed …". The scripted
    server never confirms copies, so that warning is expected. More warnings about uploads
    can appear, because the fakes have no server to upload to.

Two stops are worth trying in a second run. Launch the app again as above first: each launch
starts empty.

- **A wrong key on page 8:** the page reads "The key you typed does not match. Write it down
  again from the start of this step." with **Retry**. Retry shows the key again.
- **Not done on page 11:** the page reads "The ring was not reset. Nothing has been changed."
  with **Retry** and **Start over**. Retry goes on from R1.

Report the number of the first page that differs, and what you saw there: its text, its
buttons, or a crash.

## 4. Installing on the iPhone

> **Do not pair the real ring yet.** In the live build, do not tap **Start** on the Ring tab
> and do not import a pairing bundle. Leave the ring with the Oura app as it is. The device
> tests have their own plan, [ring-device-tests.md](ring-device-tests.md), and that is where the
> first real pairing happens.

1. Connect the iPhone to the Mac, tap **Trust**, and open Xcode once with the iPhone
   connected. Then, on the iPhone, turn on Settings > Privacy & Security > Developer Mode (the
   switch appears only after that) and restart when asked.
2. Run `ios/scripts/mac-check.sh --device`. The `xcode-device` step should pass. If it reports
   "no devices" or "No profiles", open the project once in Xcode with the iPhone connected:
   Xcode registers the device.
3. In Xcode, open `ios/OuraRing.xcodeproj`. Select target **OuraRing** > Signing &
   Capabilities and choose your team. This only changes the generated project, and you
   repeat it after every `xcodegen generate`.
4. Pick the scheme **OuraRing (scripted fakes)** and your iPhone, then press Run. If iOS says
   "Untrusted Developer", go to Settings > General > VPN & Device Management, open your
   developer app entry and tap **Trust**. Then go through section 3 on the phone. As in the
   Simulator, only Xcode's Run starts the fakes; the home-screen icon starts the live app.
5. Pick the scheme **OuraRing** (the live app) and press Run. The Status tab should say "No
   server is set up on this phone. Import a pairing bundle on the Server screen."
   - **Bluetooth permission:** iOS asks the first time the app starts a Bluetooth connection.
     In this build that only happens when you tap Start, so no Bluetooth prompt should
     appear now. If one appears anyway, report it and tap **Don't Allow**. You can allow it
     later in Settings > Privacy & Security > Bluetooth.
   - The text of that prompt is "Reads your ring's recorded data.". The device tests answer
     **Allow**.

Send back the summary of the `--device` run, and one line per step above: what happened.
