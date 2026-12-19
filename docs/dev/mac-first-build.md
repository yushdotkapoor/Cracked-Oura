# The iPhone app's first build on the Mac (developer notes)

> **Project research, done once. Owners skip this.** The owner's steps for the app (Xcode, the team and
> the bundle id, the first install, updates) are step 4 of [setup.md](../setup.md). Read its box
> ["Keep the app, its team and its bundle id"](../setup.md#keep-the-app-its-team-and-its-bundle-id)
> before any build goes on the phone: the first install fixes the team and the bundle id for good.

The iPhone app (`ios/`) was written and tested on Linux. Its Apple-only parts (the SwiftUI
screens, the app delegate, Bluetooth, Keychain) were first compiled on the Mac. One script on the
Mac builds and tests everything, then writes a short, redacted summary to send back. One run
should surface every problem at once.

## 1. One-time setup

Set up the Mac as in step 4 of [setup.md](../setup.md) (Xcode, XcodeGen, the paid team and
`ios/Local.xcconfig`, Developer Mode). For development, also:

- **Xcode 16.0 or later.** Both packages declare `swift-tools-version:6.0`, which Xcode 16
  introduced. The app targets iOS 17.0, which Xcode 15 already supports. The newest Xcode you
  have is best, because the code was developed with Swift 6.4.
- **An iOS simulator runtime:** Xcode > Settings > Components, or
  `xcodebuild -downloadPlatform iOS`.
- **macOS 15 or later**, if you can. On macOS 14 the wizard's simulation tests skip, because
  they need `TaskExecutor`. The summary lists every skipped test.
- **XcodeGen** writes `ios/OuraRing.xcodeproj` from `ios/project.yml`. The generated project is
  not committed.
- **About `ios/Local.xcconfig`** (setup.md step 4.2): the app's test bundle gets the live bundle id
  plus `.tests`, and the J test build ([ring-device-tests.md](ring-device-tests.md)) plus `.jtest`.
  (Before the refusal of the neutral id `org.crackedoura.ring` on an iPhone, Xcode's Run may already
  have registered it as an App ID in your team. That is harmless: nothing is installed.) The script
  never prints either value, and the summary removes them.
  - If you made `ios/Local.env` earlier, move its team into `ios/Local.xcconfig` (in the
    form of setup.md step 4.2: no `export`, no quotes), then delete `ios/Local.env`. Xcode does not
    read it, and the script says so while it holds a team that `ios/Local.xcconfig` lacks.
- **Optional: the backend's Python, for 7 cross-check tests.** Without it, these tests skip:
  1 in RingCore, `CodecWireCrossCheckTests` (1), and 6 in the app, `UploadWireCrossCheckTests`
  (1), `ServerContractCrossCheckTests` (3) and `BundleCLICrossCheckTests` (2). The summary
  shows them as 1 skip in ringcore-test and 6 in app-test. They feed what Swift writes to the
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
| xcode-sim-jtest | Builds the `OuraRing (J test)` scheme in Debug for the iOS Simulator: the probe-only J test build of docs/dev/ring-device-tests.md |
| xcode-device (`--device`) | A signed Debug build for a real iPhone (`generic/platform=iOS`), with the team and bundle id of `ios/Local.xcconfig`. Without both it does not run. |
| xcode-device-jtest (`--device`) | The same for the `OuraRing (J test)` scheme: the J build as it goes on the phone, with the bundle id plus `.jtest`, which it registers with your team. Installs nothing. |
| sim-run (`--sim-run`) | Boots an iPhone simulator, installs the fakes build, launches it with `-scriptedFakes` once for each of 22 screens and saves a screenshot of each (below). About 5 minutes. |
| xcode-sim-test (`--sim-test`) | `xcodebuild test` on an iPhone simulator: the app's whole test bundle inside the app, including `SimulatorSecurityTests` (the real Keychain, PKCS#12 import and pinned server trust). A few minutes. |

**What the run never touches.** The SwiftPM tests run as you, on your real home folder, so the
app's live parts are iOS-only: the Keychain store, the PKCS#12 import, Bluetooth, and the app's
Application Support and Documents folders. On the Mac the tests use in-memory stores, fakes and
folders under the temporary directory. Before each test run the script lists what the test
binary links (`nm -u`); if that includes the Keychain (`SecItem…`, `SecPKCS12Import`,
`SecKeychain…`, `SecAccessControlCreateWithFlags`), Face ID (`LAContext`), Bluetooth,
notifications or background tasks, the tests do not run and the step fails. So the tests never touch your login Keychain, Bluetooth, notifications, background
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
`summary.md` and the screenshots. Send back **only the summary**, in one of two ways:

- **Paste it into the chat:** `pbcopy < ios/mac-results/<sha>/summary.md`
- **Commit it:** run `ios/scripts/mac-check.sh --save-summary`, which copies only
  `summary.md` to `ios/mac-summaries/<sha>.md`, then commit and push that file.

**The repository is public: read the summary first.** The script removes your home path, your
user, host and computer names, your full name, whatever `ios/Local.xcconfig` sets (the team
id and the bundle id), signing identities, provisioning profiles, UUIDs, device and simulator
ids, and email addresses. It also shortens every path
outside the repository. If anything personal is still there, delete it and say so. Keep the
logs and the screenshots on the Mac. If you are asked for a log, send only the lines asked for.

### The screenshots of `--sim-run`

They hold made-up values only. To look at them:

    open "ios/mac-results/$(git rev-parse --short=12 HEAD)"

Each has the tabs **Today**, **Sleep**, **Trends** and **Ring** at the bottom. Say which picture differs from its row, and how.

| picture | must show |
|---|---|
| `sim-launch.png` | Today, without a tap, on a dark page. A large "Today" title with a pill "Pair ring" (grey dot) at the top right; under the title "Thu, Dec 10, 2026" with a compact left arrow active and the right one grey, and no "Latest" pill; one card with three rings of equal size side by side, Sleep 88, Readiness 83 and Activity 80, each with its name and a chip under it, then "Sleep is above your usual; …" under a thin line. The "Great recovery" banner and the sections below it may need scrolling |
| `sim-tiles.png` | a pill with a green dot and the sync time (two hours before the run) and **Sync now** at the top right; under the title the day with its arrows; a green-tinted "Great recovery" banner; "STOOD OUT" with its first rows, each with an "Above usual" or "Below usual" chip. The rest of the stood-out rows and "KEY METRICS" with its tiles may need scrolling |
| `sim-rest.png` | "THIS WEEK" with its card and "See trends ›"; "TAGS · WORKOUTS" with one card holding both; "A section this app does not know yet." in a plain card; "Data up to Thu, Dec 10, 07:05" |
| `sim-locked.png` | a lock in a round accent-tinted circle, "Your health data is locked." and a wide filled **Unlock with Face ID**, down the middle; no day and no value |
| `sim-no-server.png` | "Connect this phone to your server first (Server screen)." and **Connect this phone** |
| `sim-no-access.png` | "Dashboard access is not set up. …" with the command, and **Get access** |
| `sim-code.png` | "Type the code your server printed.", an empty field with a grey "ABCD-EFGH", **Continue** and **Cancel** |
| `sim-stale.png` | a pill "Attention" with an orange dot at the top right; an orange-tinted banner "Not updated — loaded at …" with **Retry**; the page below it, dimmed |
| `sim-status.png` | the Ring tab on a dark page, "Ring" at the top and a ⋯ menu at the top right: a card headed "Ring" with "Ring RING0001", "Last sync: …", "Ring battery: 64% (…)", its other lines and **Sync now**; a card headed "Server" with "Server: reachable." |
| `sim-server.png` | Server on a dark page, with a way back to Ring: "Open a pairing bundle (.ouraring) with this app: …" |
| `sim-host-again.png` | Server, left and opened again while it asked: still "Connect to your server at scripted.example:27443?" with **Connect** and **Cancel** |
| `sim-wizard-waiting.png` | "Ring setup" pushed on the Ring tab, with a way back to Ring: a centred spinner over "Finishing a sync with your ring…", no button |
| `sim-wizard-left.png` | "Ring setup" still pushed on the Ring tab, after a visit to Trends during that page: "You left while a sync was finishing. Nothing more was sent to the ring." and a filled **Retry** |
| `sim-sleep.png` | the Sleep tab on a dark page: "Sun, Aug 9, 2026" (the captured night, not Today's Dec 10) between two active arrows; a card with a purple ring around 74 and "74 is a little below your usual range (77–87)." under it, and no "Estimated by the ring" (an export night); a card headed "00:16 → 07:01 · 6h 35m asleep" with the stage lane (rounded bars in four colours on the rows Awake, REM, Light and Deep) and "Heart rate" with a red line. The HRV line (blue) and the times under it, the stages, the numbers and the schedule may need scrolling |
| `sim-trends.png` | the Trends tab on a dark page: "Mon, Aug 3, 2026 – Sun, Aug 9, 2026" between two active arrows; one card with "A tough week for recovery." in large type over its first sentences, from "You slept 7 h 08 min a night on average, …" to at least "You averaged 10,697 steps a day, …", with a › after "Your sleep score averaged 78, …" and "Your readiness averaged 73, …" and after none of the other four; the later sentences may need scrolling |
| `sim-metric.png` | the metric screen over Today on a dark page, with a way back and "Sleep score" at the top: a card with a purple ring around 91, a chip "A little above usual", "91 is a little above your usual range (79–88)." and "Usual 79–88"; under it **30 days** chosen of 30 days, 90 days and 1 year; a card headed "30 days" with a purple line over a faint purple band. No "Touch the chart to read a day." line. The dates under the chart, the contributors (Restfulness 66 first) and the Best, Average and Worst cards may need scrolling |
| `sim-dark.png`, `sim-dark-tiles.png`, `sim-dark-sleep.png` | as `sim-launch.png`, `sim-tiles.png` and `sim-sleep.png`, dark; every text and line is easy to see. Since the app is dark only, each now looks like its default shot |
| `sim-large.png`, `sim-large-tiles.png`, `sim-large-metric.png` | `sim-launch.png`, `sim-tiles.png` and `sim-metric.png` at the largest text size, so less of each fits: no text is cut off or runs over another. On Today the rings stand one above the other (the first one or two on the first screen); on the tiles picture the banner comes first, and the stood-out rows and the tiles may need scrolling. On the metric screen the ring stops growing at about two thirds of the screen's width, with the chip and the start of the sentence under it; the rest of the sentence, the picker and the chart may need scrolling |

Sleep, Trends and the metric screen are longer than one screen, and `--sim-run` never scrolls: their rows name only
what the first screen shows. The rest of each (on Sleep the HRV line, the stages, the numbers and the schedule; on
Trends the week's later sentences, the "Events" banner, the "Unusual days" rows with their chips and the metric list,
a card per category; on the metric screen the contributors and the Best, Average and Worst cards) is below the fold
and not photographed.

## 3. Walkthrough with the scripted fakes

The `-scriptedFakes` build runs the real app with a scripted ring (`RING0001`) and a scripted
server. It never touches Bluetooth, the network, the Keychain or the app's data folder.
Everything lives in a temporary folder. Nothing you tap here reaches a real ring or your
server, so tap freely.

After `--sim-run` the Simulator already shows the app, on Today. To run it again, use either of these:

- open `ios/OuraRing.xcodeproj`, pick the scheme **OuraRing (scripted fakes)** and an iPhone
  simulator, and press Run;
- run `xcrun simctl launch --terminate-running-process booted <bundle id> -scriptedFakes`,
  with `org.crackedoura.ring`, or your `CRACKED_OURA_BUNDLE_ID` once `ios/Local.xcconfig`
  sets one.

Do not start it by tapping its icon. The icon launches the app without `-scriptedFakes`, and
that is the live app.

This build asks for no permission: no notification or Bluetooth prompt appears, not even on
page 9 (the live app asks for both there, on the wizard's page P5). The app has four tabs:
**Today** (it opens there, unlocked, as `sim-launch.png` above), **Sleep**, **Trends** and **Ring**.

1. **Ring:** the Server card shows "Server: reachable." and "Your server's last backup is under 48 hours
   old.". Pull down to refresh. **Send sync log** (in the ⋯ menu at the top right) says "There is no sync log yet.":
   this build keeps none.
2. **Server** (in the ⋯ menu): shows "Open a pairing bundle (.ouraring) with this app: …". There is nothing
   to do here; go back to Ring.
3. **Ring setup** (**Set up ring** on the Ring card, or the ⋯ menu): shows a "Ring serial" field and **Start**. Type
   `RING0001` and tap **Start**.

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
background sync to end; leave it be. Switching tabs or going back while it is up cancels the run, by design.

25. **Ring setup:** back on the start page. Go back to Ring.
26. **Ring** (pull down to refresh): "Ring RING0001" and "Last sync: …" on the Ring card, "Batches waiting: …"
    under **Details**, and under NEEDS ATTENTION "Ring RING0001: fewer than two copies of its key are confirmed …". The scripted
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

## 4. The scripted fakes on the iPhone

> **Do not pair the real ring from here.** In the live build, do not tap **Start** in Ring setup
> and do not import a pairing bundle as part of these checks. The device tests have their own plan,
> [ring-device-tests.md](ring-device-tests.md); they never pair. The real pairing is step 6 of
> [setup.md](../setup.md).

The scripted fakes are the same app as the live one, with the same team and bundle id. If they are
the first build on the phone, they are the app's first install: read "Keep the app, its team and its
bundle id" in [setup.md](../setup.md#keep-the-app-its-team-and-its-bundle-id) first.

1. Do steps 4.3 and 4.4 of [setup.md](../setup.md): Developer Mode, the registered iPhone, and
   `ios/scripts/mac-check.sh --device`. The steps `xcode-device` and `xcode-device-jtest` should
   pass. The second signs the J test build for an iPhone, so it registers the bundle id plus
   `.jtest` with your team; it installs nothing. (A run with `--sim-run --sim-test --device` has 14
   steps.)
2. Pick the scheme **OuraRing (scripted fakes)** and your iPhone, then press Run. If iOS says
   "Untrusted Developer", go to Settings > General > VPN & Device Management, open your
   developer app entry and tap **Trust**. Then go through section 3 on the phone. As in the
   Simulator, only Xcode's Run starts the fakes; the home-screen icon starts the live app.
   From the first install on, the app's team and bundle id stay as they are, and every build goes
   over this app.
3. The live app is step 4.5 of [setup.md](../setup.md).
   - **Bluetooth permission:** the live app asks for it on the wizard's page P5, "Ready for
     reset day. …", before the reset, together with the notifications. Nothing before P5 asks,
     so no Bluetooth prompt should appear earlier. If one appears anyway, report it and tap
     **Allow**. At P5, tap **Allow** for both ([setup.md](../setup.md) step 6.3). If you ever tap
     **Don't Allow**, turn it on before reset day in Settings > Privacy & Security > Bluetooth >
     **Cracked Oura**: the wizard finds a refusal only at R5, after the ring has been reset.
   - The text of that prompt is "Reads your ring's recorded data.". The J test build asks
     with its own text, and the device tests answer **Allow** there too.

Send back the summary of the `--device` run, and one line per step above: what happened.
