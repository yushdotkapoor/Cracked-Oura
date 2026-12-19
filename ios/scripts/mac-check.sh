#!/bin/bash
# The iPhone app's first build on the owner's Mac (docs/dev/mac-first-build.md).
#   ios/scripts/mac-check.sh [--device] [--sim-run] [--sim-test]   run every check; results in ios/mac-results/<sha>/
#   ios/scripts/mac-check.sh --save-summary          copy that run's summary.md to ios/mac-summaries/<sha>.md
#   ios/scripts/mac-check.sh --quick                 only the SwiftPM tests and xcodegen; results in <sha>-quick/
# --device: also signed builds for a real iPhone (the app, the J test build), with ios/Local.xcconfig's team and id.
# --sim-run: also boot an iPhone simulator, install the scripted-fakes build and take a screenshot of each screen.
# --sim-test: also run the app's test bundle on an iPhone simulator (its own Keychain; a few minutes).
#
# Every step runs whatever the one before it did, with its own log and exit code. A step that was asked
# for but cannot run here (no Xcode, no team, no simulator) is "unable" and counts as failed. The summary
# (mac_summary.py) is redacted for pasting into a chat; the logs and the screenshots stay on this Mac.
# Written for macOS's /bin/bash 3.2: no associative arrays, no mapfile, no ${x,,}, no "$@" under set -u.

set -u
export GIT_TERMINAL_PROMPT=0

usage() {
    sed -n '3,8p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
}

device=0 simrun=0 simtest=0 save=0 quick=0
for arg do # the portable form of `for arg in "$@"`
    case $arg in
    --device) device=1 ;;
    --sim-run) simrun=1 ;;
    --sim-test) simtest=1 ;;
    --save-summary) save=1 ;;
    --quick) quick=1 ;;
    -h | --help) usage ;;
    *)
        echo "unknown option: $arg" >&2
        usage
        ;;
    esac
done
if [ "$quick" = 1 ] && [ "$save" = 1 ]; then
    echo "--quick and --save-summary do not go together: a quick run's summary is not sent back" >&2
    usage
fi

here=$(cd "$(dirname "$0")" && pwd -P) || exit 1
repo=$(git -C "$here" rev-parse --show-toplevel) || {
    echo "mac-check: not inside the repository" >&2
    exit 1
}
ios=$repo/ios
sha=$(git -C "$repo" rev-parse --short=12 HEAD) || exit 1
run_name=$sha
# --quick (update-phone.sh) keeps its results apart, so a full run's summary stays.
[ "$quick" = 0 ] || run_name=$sha-quick
out=$ios/mac-results/$run_name
summary=$out/summary.md
# What the terminal shows: relative to the repository, as the path holds the user name.
shown=ios/mac-results/$run_name

if [ "$save" = 1 ]; then
    if [ ! -f "$summary" ]; then
        echo "mac-check: no summary for $sha yet; run ios/scripts/mac-check.sh first" >&2
        exit 1
    fi
    mkdir -p "$ios/mac-summaries"
    cp "$summary" "$ios/mac-summaries/$sha.md"
    echo "Copied the summary (and nothing else) to ios/mac-summaries/$sha.md."
    echo "The repository is PUBLIC: read that file before you commit and push it."
    exit 0
fi

dd=$ios/mac-results/DerivedData
project=$ios/OuraRing.xcodeproj
app=$dd/Build/Products/Debug-iphonesimulator/OuraRing.app
rm -rf "$out"
mkdir -p "$out" || exit 1
: >"$out/steps.tsv"
: >"$out/info.tsv"

info() { printf '%s\t%s\n' "$1" "$2" >>"$out/info.tsv"; }
note() {
    info note "$1"
    echo "   note: $1"
}
have() { command -v "$1" >/dev/null 2>&1; }

# step <name> <command...>: the command's output goes to <name>.log; its exit code and seconds to steps.tsv.
step() {
    name=$1
    shift
    echo "== $name"
    start=$(date +%s)
    "$@" >"$out/$name.log" 2>&1
    rc=$?
    secs=$(($(date +%s) - start))
    printf '%s\t%s\t%s\n' "$name" "$rc" "$secs" >>"$out/steps.tsv"
    echo "   exit $rc, ${secs}s"
    return $rc
}

# skip: not asked for, or a failed step before it already says why.
skip() {
    printf '%s\tskipped\t0\t%s\n' "$1" "$2" >>"$out/steps.tsv"
    echo "== $1: skipped ($2)"
}

# unable: asked for (every run asks for the steps without a flag) but cannot run here; counts as failed.
unable() {
    printf '%s\tunable\t0\t%s\n' "$1" "$2" >>"$out/steps.tsv"
    echo "== $1: UNABLE ($2)"
}

in_dir() (
    cd "$1" || exit 1
    shift
    "$@"
)

first_line() { awk -v re="$1" '$0 ~ re { print; exit }'; }

# --- Preflight (preflight.log): versions, the tree, origin/main. Warnings only: nothing here stops the run.

preflight() {
    sw_vers
    echo "--- xcodebuild -version"
    xcodebuild -version
    echo "--- swift --version"
    swift --version
    echo "--- xcodegen --version"
    xcodegen --version
    echo "--- xcrun simctl list runtimes"
    xcrun simctl list runtimes
    echo "--- git status"
    git -C "$repo" status --short
}
echo "== preflight"
preflight >"$out/preflight.log" 2>&1
fetched=1
git -C "$repo" fetch --quiet origin main >>"$out/preflight.log" 2>&1 || fetched=0

xcode_ok=0
if xcodebuild -version >/dev/null 2>&1; then
    xcode_ok=1
    info xcode "$(xcodebuild -version | tr '\n' ' ')"
else
    note "xcodebuild does not run: install Xcode, open it once, then: sudo xcode-select -s /Applications/Xcode.app"
fi
info swift "$(swift --version 2>/dev/null | first_line 'Swift version')"
info macos "$(sw_vers -productVersion 2>/dev/null) ($(sw_vers -buildVersion 2>/dev/null))"
xcodegen_ok=0
if have xcodegen; then
    xcodegen_ok=1
    info xcodegen "$(xcodegen --version 2>/dev/null)"
else
    note "xcodegen is missing: brew install xcodegen"
fi
runtimes=$(xcrun simctl list runtimes 2>/dev/null | sed -n 's/^\(iOS [0-9.]*\).*/\1/p' | tr '\n' ' ')
info runtimes "${runtimes:-none}"
[ -n "$runtimes" ] || note "no iOS simulator runtime: Xcode > Settings > Components, or: xcodebuild -downloadPlatform iOS"

# Signing: the paid team and the live app's bundle id, from ios/Local.xcconfig, which Xcode reads through
# ios/Signing.xcconfig (so they survive `xcodegen generate`). Checked, never echoed; the summary removes them.
# value_of <file> <name> [<prefix>]: the value of its last `<name> = <value>` line (the one Xcode uses), after
# the optional prefix, without a `//` comment, a final `;` and the spaces around it. Quotes stay (and fail below).
value_of() {
    sed -n "s/^[[:space:]]*${3:-}$2[[:space:]]*=[[:space:]]*//p" "$1" 2>/dev/null | tail -n 1 | tr -d '\r' |
        sed 's#//.*##; s/[[:space:]]*$//; s/;$//; s/[[:space:]]*$//'
}
placeholder=org.crackedoura.ring # Signing.xcconfig's neutral id, which an iPhone build refuses
team=$(value_of "$ios/Local.xcconfig" DEVELOPMENT_TEAM)
printf '%s' "$team" | grep -Eq '^[A-Z0-9]{10}$' || team=
bundle_id=$(value_of "$ios/Local.xcconfig" CRACKED_OURA_BUNDLE_ID)
printf '%s' "$bundle_id" | grep -Eq '^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$' || bundle_id=
[ "$bundle_id" != "$placeholder" ] || bundle_id=
# An included file's values are neither checked here nor removed from the summary.
local_include=0
grep -Eq '^[[:space:]]*#include' "$ios/Local.xcconfig" 2>/dev/null && local_include=1
signing="ios/Local.xcconfig:"
if [ -n "$team" ]; then
    signing="$signing a team"
else
    signing="$signing no team (a DEVELOPMENT_TEAM line of 10 capital letters or digits, no quotes)"
fi
if [ -n "$bundle_id" ]; then
    signing="$signing and a bundle id (neither shown)"
else
    signing="$signing and no bundle id (a CRACKED_OURA_BUNDLE_ID line, not $placeholder, no quotes)"
fi
[ "$local_include" = 0 ] || signing="$signing; it includes another file, which this script does not read"
info signing "$signing"
# Shell syntax (`export DEVELOPMENT_TEAM=…`, quotes): fine for the older ios/Local.env, not in an .xcconfig.
old_team=$(value_of "$ios/Local.env" DEVELOPMENT_TEAM '\(export[[:space:]]\{1,\}\)\{0,1\}' | sed 's/#.*//' |
    tr -d "\"' \t")
[ -n "$team" ] || [ -z "$old_team" ] ||
    note "Xcode does not read ios/Local.env: put its team in ios/Local.xcconfig as DEVELOPMENT_TEAM = <id> (docs/dev/mac-first-build.md)"

changed=$(git -C "$repo" status --porcelain | wc -l | tr -d ' ')
tree="tree clean"
[ "$changed" = 0 ] || tree="$changed changed or untracked files"
if origin=$(git -C "$repo" rev-parse --short=12 origin/main 2>/dev/null); then
    if [ "$origin" = "$sha" ]; then where="origin/main is HEAD"; else where="origin/main is $origin, not HEAD"; fi
else
    where="origin/main unknown"
fi
[ "$fetched" = 1 ] || where="$where (git fetch origin main failed: preflight.log)"
info git "HEAD $sha, $tree; $where"
[ "$where" = "origin/main is HEAD" ] || note "HEAD is not origin/main: the run checks HEAD as it is"
[ "$changed" = 0 ] || note "the tree has local changes: this run is not exactly $sha"

# --- a, b: the SwiftPM packages on macOS.
# The cross-check tests run the backend's Python: RINGCORE_PYTHON if set, else backend/venv/bin/python
# when it exists (the tests look for it themselves). Without either they skip; the summary lists them.

if [ -n "${RINGCORE_PYTHON:-}" ]; then
    python="RINGCORE_PYTHON"
elif [ -x "$repo/backend/venv/bin/python" ]; then
    python="backend/venv"
    RINGCORE_PYTHON=$repo/backend/venv/bin/python
else
    python=""
fi
if [ -n "$python" ]; then
    if "$RINGCORE_PYTHON" -I -c 'import pydantic' >/dev/null 2>&1; then
        info python "run with $python"
    else
        info python "run with $python, which cannot import pydantic: expect cross-check failures"
    fi
else
    info python "skipped: no RINGCORE_PYTHON and no backend/venv (docs/dev/mac-first-build.md)"
fi

# The tests run as you, on your real home. They run only from a test binary just built that links
# nothing able to reach your Keychain or ask you for Face ID, Bluetooth, notifications or background time
# (the app's live parts are iOS-only: KeychainStore.swift, ProtectedKeychain.swift, OwnerAuthentication.swift,
# BundleImport.swift, BLETransport.swift).
# shellcheck disable=SC2016 # a regex: its $ are literal
unsafe='_SecItem(Add|CopyMatching|Update|Delete)$|_SecPKCS12Import$|_SecKeychain|_SecAccessControlCreateWithFlags$|_OBJC_CLASS_\$_(CBCentralManager|CBPeripheralManager|UNUserNotificationCenter|BGTaskScheduler|LAContext)$'
# Only Mach-O files (thin or fat, by their first bytes): Xcode 26's SwiftPM puts <Name>.dSYM in
# Contents/MacOS too, whose Info.plist and .yml nm refuses, and whose DWARF copy is not the code.
guarded_test() (
    cd "$1" || exit 1
    files=$(find .build -path '*.xctest/Contents/MacOS/*' ! -path '*.dSYM/*' -type f) || {
        echo "mac-check: could not look for the test binary (find); the tests did not run"
        exit 1
    }
    symbols=
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        magic=$(od -An -tx1 -N 4 "$f") || {
            echo "mac-check: could not read $f; the tests did not run"
            exit 1
        }
        case ${magic//[[:space:]]/} in
        cffaedfe | cefaedfe | feedfacf | feedface | cafebabe | cafebabf) ;;
        *) continue ;;
        esac
        s=$(nm -u "$f") || {
            echo "mac-check: could not list the test binary's symbols (nm); the tests did not run"
            exit 1
        }
        [ -z "$s" ] || symbols="$symbols$s
"
    done <<EOF
$files
EOF
    # A test binary always has undefined symbols: none means nothing was checked.
    if [ -z "$symbols" ]; then
        echo "mac-check: no test binary under .build to check; the tests did not run"
        exit 1
    fi
    # grep: 1 is no match; above 1 is an error, after which nothing was checked.
    found=$(printf '%s' "$symbols" | grep -E "$unsafe") || [ $? = 1 ] || {
        echo "mac-check: could not check the test binary's symbols (grep); the tests did not run"
        exit 1
    }
    if [ -n "$found" ]; then
        echo "mac-check: the test binary links what can reach your Keychain or ask you for a permission:"
        printf '%s\n' "$found" | sort -u
        echo "mac-check: the tests did not run"
        exit 1
    fi
    swift test --skip-build
)
if step ringcore-build in_dir "$ios/RingCore" swift build --build-tests; then
    step ringcore-test guarded_test "$ios/RingCore"
else
    skip ringcore-test "its build failed"
fi
if step app-build in_dir "$ios/App" swift build --build-tests; then
    step app-test guarded_test "$ios/App"
else
    skip app-test "its build failed"
fi

# --- c: the Xcode project, and builds for the iOS Simulator without signing.

xb() { xcodebuild -project "$project" -derivedDataPath "$dd" "$@"; }
sim="generic/platform=iOS Simulator"
fakes="OuraRing (scripted fakes)"
jtest="OuraRing (J test)"

# Both configurations' settings; failing when either call fails.
settings() {
    xb -scheme OuraRing -configuration Debug -showBuildSettings
    debug=$?
    xb -scheme OuraRing -configuration Release -showBuildSettings && return $debug
}

# xcode_step <name> <command...>: a step that needs Xcode and the generated project; false unless it ran and passed.
xcode_step() {
    if [ "$quick" = 1 ]; then
        skip "$1" "not in --quick"
        return 1
    elif [ "$xcode_ok" = 0 ]; then
        unable "$1" "xcodebuild does not run (Xcode)"
        return 1
    elif [ "$project_ok" = 0 ]; then
        skip "$1" "no Xcode project (the xcodegen step)"
        return 1
    fi
    step "$@"
}

project_ok=0 fakes_ok=0
if [ "$xcodegen_ok" = 0 ]; then
    unable xcodegen "xcodegen missing: brew install xcodegen"
elif step xcodegen in_dir "$ios" xcodegen generate; then
    project_ok=1
fi
xcode_step xcode-settings settings
# Release: the app as it ships, without the DEBUG-only fakes. Debug: the scripted-fakes scheme.
xcode_step xcode-sim-release xb -scheme OuraRing -configuration Release -destination "$sim" CODE_SIGNING_ALLOWED=NO build
xcode_step xcode-sim-fakes xb -scheme "$fakes" -configuration Debug -destination "$sim" CODE_SIGNING_ALLOWED=NO build &&
    fakes_ok=1
xcode_step xcode-sim-tests xb -scheme OuraRing -configuration Debug -destination "$sim" CODE_SIGNING_ALLOWED=NO build-for-testing
# The probe-only J test build (docs/dev/ring-device-tests.md): RingCore compiled in with RING_J_TEST.
xcode_step xcode-sim-jtest xb -scheme "$jtest" -configuration Debug -destination "$sim" CODE_SIGNING_ALLOWED=NO build

# --- d: signed builds for a real iPhone, as Xcode's Run makes them: team and bundle id from ios/Local.xcconfig.
# Refused without both: with the placeholder it would install a second app (docs/setup.md).

# device_step <name> <scheme>
device_step() {
    if [ "$device" = 0 ]; then
        skip "$1" "not asked (--device)"
    elif [ "$local_include" = 1 ]; then
        unable "$1" "ios/Local.xcconfig includes another file: put the values directly in ios/Local.xcconfig"
    elif [ -z "$team" ] || [ -z "$bundle_id" ]; then
        unable "$1" "ios/Local.xcconfig needs both DEVELOPMENT_TEAM and CRACKED_OURA_BUNDLE_ID (docs/setup.md)"
    else
        xcode_step "$1" xb -scheme "$2" -configuration Debug -destination "generic/platform=iOS" \
            -allowProvisioningUpdates build
    fi
}
device_step xcode-device OuraRing
# The J test build as it goes on the phone (docs/dev/ring-device-tests.md): its .jtest id, profile and iPhone guard.
device_step xcode-device-jtest "$jtest"

# --- e, f: on an iPhone simulator, the scripted-fakes build (--sim-run) and the test bundle (--sim-test).

# The newest iOS (17 or later) iPhone simulator, a booted one first: "<udid>\t<name> (iOS <version>)".
pick_simulator() {
    xcrun simctl list devices available |
        awk '/^-- iOS /{v=$3; next} /^-- /{v=""; next}
             v != "" && v+0 >= 17 && /iPhone/ {
                 line=$0; sub(/^ +/, "", line)
                 if (match(line, /\([0-9A-Fa-f-]+\)/) == 0) next
                 udid=substr(line, RSTART+1, RLENGTH-2); name=substr(line, 1, RSTART-2)
                 rank=(line ~ /\(Booted\)/) ? 1 : 0
                 print rank "\t" v "\t" udid "\t" name " (iOS " v ")"
             }' |
        sort -t "$(printf '\t')" -k1,1n -k2,2n | tail -n 1 | cut -f 3,4
}

# shoot <name> [<argument>...]: the scripted app anew, its screenshot as sim-<name>.png 8 s later, and whether it still
# runs. One that fails is named in the summary, and the others still come.
shoot() {
    shot=$1
    shift
    launches=$((launches + 1))
    echo "--- sim-$shot.png"
    if xcrun simctl launch --terminate-running-process --stdout="$out/sim-$shot-stdout.log" \
        --stderr="$out/sim-$shot-stderr.log" "$udid" "$bundle" -scriptedFakes ${1+"$@"} &&
        sleep "${MAC_CHECK_SETTLE:-8}" &&
        xcrun simctl io "$udid" screenshot "$out/sim-$shot.png" &&
        xcrun simctl spawn "$udid" launchctl list | grep -q "$bundle"; then
        return 0
    fi
    broken="$broken $shot"
    cat "$out/sim-$shot-stderr.log" >>"$out/sim-stderr.log" 2>/dev/null
}

# Each screen of App/Sources/UI/Debug/ScriptedScreens.swift, then Today, Sleep and the metric screen dark or at the
# largest text size, and last Today as it is, which stays open. docs/dev/mac-first-build.md says what each picture must show.
shots="tiles rest locked no-server no-access code stale status server host-again wizard-waiting wizard-left sleep trends metric"

sim_run() {
    bundle=$(python3 -I -c 'import plistlib, sys; print(plistlib.load(open(sys.argv[1], "rb"))["CFBundleIdentifier"])' \
        "$app/Info.plist") || return 1
    xcrun simctl bootstatus "$udid" -b || return 1 # boots it unless it is booted
    open -a Simulator || true
    xcrun simctl install "$udid" "$app" || return 1
    launches=0 broken=
    for screen in $shots; do shoot "$screen" -scriptedScreen "$screen"; done
    # The simulator's own look is put back after the dark and the large pictures.
    appearance=$(xcrun simctl ui "$udid" appearance)
    text_size=$(xcrun simctl ui "$udid" content_size)
    xcrun simctl ui "$udid" appearance dark || broken="$broken (dark)"
    shoot dark
    shoot dark-tiles -scriptedScreen tiles
    shoot dark-sleep -scriptedScreen sleep
    xcrun simctl ui "$udid" appearance light || broken="$broken (light)"
    xcrun simctl ui "$udid" content_size accessibility-extra-extra-extra-large || broken="$broken (text size)"
    shoot large
    shoot large-tiles -scriptedScreen tiles
    shoot large-metric -scriptedScreen metric
    xcrun simctl ui "$udid" appearance "${appearance:-light}"
    xcrun simctl ui "$udid" content_size "${text_size:-large}"
    shoot launch
    if [ -n "$broken" ]; then
        info sim_alive "NO: no screenshot, or not running 8 s after the launch, for:$broken (stderr below)"
        return 1
    fi
    info sim_alive "yes, 8 s after each of $launches launches"
}

udid=
if [ "$simrun" = 1 ] || [ "$simtest" = 1 ]; then
    picked=$(pick_simulator)
    udid=$(printf '%s\n' "$picked" | cut -f 1)
    [ -z "$udid" ] || info sim_device "$(printf '%s\n' "$picked" | cut -f 2)"
fi
no_simulator="no available iPhone simulator with iOS 17 or later"

if [ "$simrun" = 0 ]; then
    skip sim-run "not asked (--sim-run)"
elif [ "$fakes_ok" = 0 ]; then
    # DerivedData outlives a run: an app left by an earlier run is not this run's build.
    skip sim-run "no scripted-fakes build from this run (xcode-sim-fakes failed or did not run)"
elif [ ! -d "$app" ]; then
    # The build passed but its app is not where this script looks (a renamed product or scheme): counted.
    unable sim-run "the scripted-fakes build passed, but its app is not at ${app#"$repo/"}"
elif [ -z "$udid" ]; then
    unable sim-run "$no_simulator"
else
    step sim-run sim_run
fi

# `xcodebuild test` installs the app and runs the test bundle inside it, in the simulator: the simulator's
# own Keychain, folders and permission prompts, never this Mac's, so the SwiftPM steps' nm guard is not
# needed. Signed, as Xcode signs any app it runs in a simulator: the simulator's Keychain needs the app's
# entitlements. App/Tests/SimulatorSecurityTests.swift uses the real Keychain, PKCS#12 import and SecTrust.
if [ "$simtest" = 0 ]; then
    skip xcode-sim-test "not asked (--sim-test)"
elif [ -z "$udid" ] && [ "$xcode_ok" = 1 ]; then
    unable xcode-sim-test "$no_simulator"
else
    xcode_step xcode-sim-test xb -scheme OuraRing -configuration Debug -destination "platform=iOS Simulator,id=$udid" test
fi

# --- The summary: redacted of these words (and of the patterns in mac_summary.py).

secrets() {
    id -un
    id -F 2>/dev/null
    git -C "$repo" config user.name
    git -C "$repo" config user.email
    # The full names' parts, one per line.
    # shellcheck disable=SC2046
    printf '%s\n' $(id -F 2>/dev/null) $(git -C "$repo" config user.name)
    hostname
    scutil --get ComputerName
    scutil --get LocalHostName
    scutil --get HostName
    printf '%s\n' "$team" "$old_team" # mac_summary.py also reads ios/Local.xcconfig itself
}

info sha "$sha"
MAC_CHECK_SECRETS=$(secrets 2>/dev/null) python3 -I "$here/mac_summary.py" "$out" "$repo" || {
    echo "mac-check: the summary could not be written; the logs are in $shown" >&2
    exit 1
}

failed=$(awk -F '\t' '$2 != "0" && $2 != "skipped"' "$out/steps.tsv" | wc -l | tr -d ' ')
echo
echo "Summary: $shown/summary.md ($(wc -l <"$summary" | tr -d ' ') lines; $failed failed steps)"
# A quick run (update-phone.sh) is not sent back.
if [ "$quick" = 0 ]; then
    echo "Send it back in one of two ways:"
    echo "  1. paste it into the chat, from the repository root:   pbcopy < $shown/summary.md"
    echo "  2. ios/scripts/mac-check.sh --save-summary, then commit ios/mac-summaries/$sha.md"
    echo "The repository is PUBLIC: read the summary before you paste or commit it."
fi
[ "$failed" = 0 ]
