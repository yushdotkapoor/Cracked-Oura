# The iPhone app's first build on the Mac

The iPhone app (`ios/`) was written and tested on Linux. Its Apple-only parts (the SwiftUI
screens, the app delegate, Bluetooth, Keychain) have never been compiled. One script on the
Mac builds and tests everything, then writes a short, redacted summary to send back. One run
should surface every problem at once.

## Keep the app, its team and its bundle id

> [!CAUTION]
> **After the switch-over (reset day, once this app has put its key on the ring), the app's
> data cannot be rebuilt yet.** The ring's entry, its sync position and its key live only in
> the app's data and Keychain on this iPhone. If they are lost, the app cannot sync this ring
> again: **Start** stops at its first step with "This ring is registered on your server, not
> authorised for a new pairing.", while the ring's memory fills up and overwrites its oldest
> data. A way to take the ring over again is planned (WP-R), but it does not exist yet.
>
> Until it does, **never**:
>
> - **delete the app** from the iPhone (and so never reinstall it);
> - **change the team or the bundle id** in `ios/Local.xcconfig`. Both are fixed from the
>   first install on the phone: iOS ties the app's data and Keychain to them. With another
>   bundle id, Xcode installs a second, empty app beside it. With another team and the same
>   bundle id, iOS refuses the install ("the application-identifier entitlement does not
>   match that of the installed application") and Xcode offers to delete the app and
>   install again: **do not accept**;
> - **restore the iPhone from a backup or move to a new iPhone** and expect the app to carry
>   on: its ring data is left out of backups;
> - **tap Forget This Device for the ring** in iOS Settings > Bluetooth: the phone loses its
>   bond with a ring that already holds the key, and this build cannot pair it again;
> - **reset the iPhone's settings or erase it:** Settings > General > Transfer or Reset iPhone >
>   Reset > **Reset All Settings** or **Reset Network Settings**, and Transfer or Reset iPhone >
>   **Erase All Content and Settings**. Each of them drops the phone's Bluetooth pairings, as
>   Forget This Device does, so the phone loses the ring in the same way. **Never try any of them
>   on this phone** to see whether the pairing survives: if it does not, there is no way back;
> - **run `cli ring end-ownership`** for the ring: an ended ring cannot be authorised again;
> - **give the Oura app Bluetooth access again** (Settings > Privacy & Security > Bluetooth >
>   **Oura** stays off; on a new install of the Oura app, tap **Don't Allow**): with it, the Oura
>   app could replace the ring's key with its own.
>
> Also don't force-quit the app (swipe it away in the app switcher): that does not lock you out, but
> iOS stops waking it for the ring, so it stops syncing until you open it again.
>
> **What to do instead:** install every new build *over* the app, from Xcode (Run) with the
> same team and bundle id. An update keeps the app's data and Keychain; so does the yearly
> renewal in section 1. If something seems to call for one of the steps above, stop and ask.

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
- **For the iPhone build only: a paid team and the app's bundle id.**
  - **A paid Apple Developer Program team.** A free Personal Team's profile lasts 7 days.
    After that iOS no longer starts the app, not even in the background, so the syncs stop
    without a warning. Never use a Personal Team for this app, not even once: a bundle id
    once registered to a Personal Team may then be refused to every other team.
  - Create `ios/Local.xcconfig` with two lines (these values are placeholders):

        DEVELOPMENT_TEAM = ABCDE12345
        CRACKED_OURA_BUNDLE_ID = com.example.ring

    `DEVELOPMENT_TEAM` is your paid team's id, from Xcode > Settings > Accounts > your team,
    or from developer.apple.com > Membership details. `CRACKED_OURA_BUNDLE_ID` is the live
    app's bundle id, the one you were given. The repository's neutral id,
    `org.crackedoura.ring`, is for the simulator only: a build for an iPhone refuses it, as
    it would install a second app. The app's test bundle gets the same id plus `.tests`, and
    the J test build ([ring-device-tests.md](ring-device-tests.md)) plus `.jtest`.
    (Before that refusal, Xcode's Run may already have registered `org.crackedoura.ring` as
    an App ID in your team. That is harmless: nothing is installed.)
  - **Settle both before the first install on the phone, then never change them** (see
    "Keep the app, its team and its bundle id" above). Keep both values in your password
    manager as well: this gitignored file is their only other copy, and a new Mac or a fresh
    clone needs exactly these two.
  - The file is gitignored. The script never prints either value, and the summary removes
    them. Xcode reads the file through `ios/Signing.xcconfig`, so `xcodegen generate` keeps
    the team and the bundle id. Do not choose a team in Xcode's Signing & Capabilities; the
    next `xcodegen generate` drops that choice anyway.
  - If you made `ios/Local.env` earlier, move its team into `ios/Local.xcconfig` (in the
    form above: no `export`, no quotes), then delete `ios/Local.env`. Xcode does not read
    it, and the script says so while it holds a team that `ios/Local.xcconfig` lacks.
  - Sign Xcode in with the Apple ID of that team (Xcode > Settings > Accounts).
  - **Once a year:** the paid team's development profile, and the membership itself, last a
    year. Before the profile runs out, connect the iPhone, open the project in Xcode, pick
    the scheme **OuraRing** and your iPhone, and press Run. Xcode renews the profile and
    installs the new build over the app, which keeps its data. If the profile has already
    run out, the app does not start until you do this. Never delete the app to fix a
    profile. Note the date of the first install on the phone, and set a reminder for a month
    before a year has passed.
- **Optional: the backend's Python, for 5 cross-check tests.** Without it, these tests skip:
  1 in RingCore, `CodecWireCrossCheckTests` (1), and 4 in the app, `UploadWireCrossCheckTests`
  (1), `ServerContractCrossCheckTests` (1) and `BundleCLICrossCheckTests` (2). The summary
  shows them as 1 skip in ringcore-test and 4 in app-test. They feed what Swift writes to the
  server's own parser and CLI, and what the server answers to Swift's decoder. The backend
  needs Python 3.11 or later; the Command Line Tools' `python3` is 3.9.
  From the repository root:

      brew install python@3.12
      python3.12 -m venv backend/venv
      backend/venv/bin/pip install -r backend/requirements.txt

  The script uses `RINGCORE_PYTHON` if you set it, else `backend/venv/bin/python`.

## 2. Run the check, send back the summary

From the repository root:

    git pull
    ios/scripts/mac-check.sh --sim-run --sim-test   # add --device once ios/Local.xcconfig exists

It takes a while: two SwiftPM test runs, four Xcode builds and, with `--sim-test`, the app's
tests in a simulator. Every step runs, whatever the step before it did; only a step that
needs an earlier one that failed is skipped, and says why. A step you asked for that cannot
run on this Mac (no Xcode, no simulator, or for `--device` no team or bundle id in
`ios/Local.xcconfig`) shows `unable` and counts as failed. The script itself works from any
directory.

| step | what it does |
|---|---|
| preflight | Records the versions of Xcode, Swift, XcodeGen and macOS. Checks that the tree is clean and whether HEAD is `origin/main` (after a fetch). Only warns. |
| ringcore-build, ringcore-test | `swift build --build-tests` in `ios/RingCore`, then a check of the test binary (below), then `swift test --skip-build` |
| app-build, app-test | The same in `ios/App`. On macOS this compiles the TLS code for the first time; the live Keychain, Bluetooth and folder code is iOS-only and first compiles in the xcode-sim steps. |
| xcodegen | `xcodegen generate` in `ios/` |
| xcode-settings | The build settings Xcode derives: Swift version, `DEBUG`, deployment target. Also `team=set` and a redacted bundle id once `ios/Local.xcconfig` reaches Xcode. |
| xcode-sim-release | Builds the `OuraRing` scheme in Release for the iOS Simulator: the app as it ships, without the fakes |
| xcode-sim-fakes | Builds the `OuraRing (scripted fakes)` scheme in Debug for the iOS Simulator |
| xcode-sim-tests | `build-for-testing`: compiles the app's test bundle for the simulator |
| xcode-sim-jtest | Builds the `OuraRing (J test)` scheme in Debug for the iOS Simulator: the probe-only J test build of docs/ring-device-tests.md |
| xcode-device (`--device`) | A signed Debug build for a real iPhone (`generic/platform=iOS`), with the team and bundle id of `ios/Local.xcconfig`. Without both it does not run. |
| xcode-device-jtest (`--device`) | The same for the `OuraRing (J test)` scheme: the J build as it goes on the phone, with the bundle id plus `.jtest`, which it registers with your team. Installs nothing. |
| sim-run (`--sim-run`) | Boots an iPhone simulator, installs the fakes build, launches it with `-scriptedFakes` and saves a screenshot |
| xcode-sim-test (`--sim-test`) | `xcodebuild test` on an iPhone simulator: the app's whole test bundle inside the app, including `SimulatorSecurityTests` (the real Keychain, PKCS#12 import and pinned server trust). A few minutes. |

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
from Apple. The simulator builds are unsigned, except `--sim-test`'s, which Xcode signs as it
signs any app it runs in a simulator. Its tests run inside the simulator, with the simulator's
own Keychain and folders, never the Mac's; `SimulatorSecurityTests` uses names of its own
there and removes what it adds. Besides that, the network is used only by the preflight's
`git fetch`.

Everything goes to `ios/mac-results/<sha>/`, which is gitignored: one log per step,
`summary.md` and the screenshot. Send back **only the summary**, in one of two ways:

- **Paste it into the chat:** `pbcopy < ios/mac-results/<sha>/summary.md`
- **Commit it:** run `ios/scripts/mac-check.sh --save-summary`, which copies only
  `summary.md` to `ios/mac-summaries/<sha>.md`, then commit and push that file.

**The repository is public: read the summary first.** The script removes your home path, your
user, host and computer names, your full name, whatever `ios/Local.xcconfig` sets (the team
id and the bundle id), signing identities, provisioning profiles, UUIDs, device and simulator
ids, and email addresses. It also shortens every path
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
- run `xcrun simctl launch --terminate-running-process booted <bundle id> -scriptedFakes`,
  with `org.crackedoura.ring`, or your `CRACKED_OURA_BUNDLE_ID` once `ios/Local.xcconfig`
  sets one.

Do not start it by tapping its icon. The icon launches the app without `-scriptedFakes`, and
that is the live app.

This build asks for no permission: no notification or Bluetooth prompt appears, not even on
page 9 (the live app asks for both there, on the wizard's page P5). The app has three tabs:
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
  again from the start of this step." with **Retry** and **Abandon this pairing**. Retry shows
  the key again.
- **Not done on page 11:** the page reads "The ring was not reset. Nothing has been changed."
  with **Retry**, **Start over** and **Abandon this pairing**. Retry goes on from R1.

An earlier version of this section said that iOS asks about notifications at launch and left
**Abandon this pairing** out of these two stops. The app is right and the old text was wrong:
neither is a difference to report.

Report the number of the first page that differs, and what you saw there: its text, its
buttons, or a crash.

## 4. Installing on the iPhone

> **Do not pair the real ring yet.** In the live build, do not tap **Start** on the Ring tab
> and do not import a pairing bundle. Leave the ring with the Oura app as it is. The device
> tests have their own plan, [ring-device-tests.md](ring-device-tests.md); they never pair. The
> first real pairing is the reset day of [ring-live-setup.md](ring-live-setup.md).

Read "Keep the app, its team and its bundle id" at the top first: the first install fixes
the team and the bundle id for good.

1. Connect the iPhone to the Mac, tap **Trust**, and open Xcode once with the iPhone
   connected. Then, on the iPhone, turn on Settings > Privacy & Security > Developer Mode (the
   switch appears only after that) and restart when asked.
2. Check `ios/Local.xcconfig` (section 1): your paid team and the live bundle id. Then open
   `ios/OuraRing.xcodeproj` in Xcode and pick your iPhone as the run destination. Target
   **OuraRing** > Signing & Capabilities shows that team and bundle id; do not change them
   there. If it offers **Register Device**, press it: a team's profile only covers the
   devices registered to it.
3. Run `ios/scripts/mac-check.sh --device`. The steps `xcode-device` and `xcode-device-jtest`
   should pass. The second signs the J test build for an iPhone, so it registers the bundle id
   plus `.jtest` with your team; it installs nothing. If either reports "no devices" or "No
   profiles", step 2 has not registered the iPhone yet. (A run with `--sim-run --sim-test
   --device` has 14 steps.)
4. Pick the scheme **OuraRing (scripted fakes)** and your iPhone, then press Run. If iOS says
   "Untrusted Developer", go to Settings > General > VPN & Device Management, open your
   developer app entry and tap **Trust**. Then go through section 3 on the phone. As in the
   Simulator, only Xcode's Run starts the fakes; the home-screen icon starts the live app.
   This is the app's first install: from here on its team and bundle id stay as they are, and
   every build goes over this app (the box at the top).
5. Pick the scheme **OuraRing** (the live app) and press Run. The Status tab should say "No
   server is set up on this phone. Import a pairing bundle on the Server screen."
   - **Bluetooth permission:** the live app asks for it on the wizard's page P5, "Ready for
     reset day. …", before the reset, together with the notifications. Nothing in this step
     reaches P5, so no Bluetooth prompt should appear now. If one appears anyway, report it
     and tap **Allow**. At P5, tap **Allow** for both
     ([ring-live-setup.md](ring-live-setup.md), "Reset day"). If you ever tap **Don't Allow**,
     turn it on before reset day in Settings > Privacy & Security > Bluetooth > **Ring Sync**:
     the wizard finds a refusal only at R5, after the ring has been reset.
   - The text of that prompt is "Reads your ring's recorded data.". The J test build asks
     with its own text, and the device tests answer **Allow** there too.

Send back the summary of the `--device` run, and one line per step above: what happened.
