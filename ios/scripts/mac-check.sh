#!/bin/bash
# The iPhone app's first build on the owner's Mac (docs/mac-first-build.md).
#   ios/scripts/mac-check.sh [--device] [--sim-run]   run every check; results in ios/mac-results/<sha>/
#   ios/scripts/mac-check.sh --save-summary          copy that run's summary.md to ios/mac-summaries/<sha>.md
# --device: also a signed build for a real iPhone, with DEVELOPMENT_TEAM from ios/Local.env (untracked).
# --sim-run: also boot an iPhone simulator, install the scripted-fakes build, launch it and take a screenshot.
#
# Every step runs whatever the one before it did, with its own log and exit code. The summary
# (mac_summary.py) is redacted for pasting into a chat; the logs and the screenshot stay on this Mac.
# Written for macOS's /bin/bash 3.2: no associative arrays, no mapfile, no ${x,,}.

set -u
export GIT_TERMINAL_PROMPT=0

usage() {
    sed -n '3,6p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
}

device=0 simrun=0 save=0
for arg in "$@"; do
    case $arg in
    --device) device=1 ;;
    --sim-run) simrun=1 ;;
    --save-summary) save=1 ;;
    -h | --help) usage ;;
    *)
        echo "unknown option: $arg" >&2
        usage
        ;;
    esac
done

here=$(cd "$(dirname "$0")" && pwd -P) || exit 1
repo=$(git -C "$here" rev-parse --show-toplevel) || {
    echo "mac-check: not inside the repository" >&2
    exit 1
}
ios=$repo/ios
sha=$(git -C "$repo" rev-parse --short=12 HEAD) || exit 1
out=$ios/mac-results/$sha
summary=$out/summary.md
# What the terminal shows: relative to the repository, as the path holds the user name.
shown=ios/mac-results/$sha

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

skip() {
    printf '%s\tskipped\t0\t%s\n' "$1" "$2" >>"$out/steps.tsv"
    echo "== $1: skipped ($2)"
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
    info python "skipped: no RINGCORE_PYTHON and no backend/venv (docs/mac-first-build.md)"
fi

# The tests run as you, on your real home. They run only from a test binary just built that links
# nothing able to reach your Keychain or ask you for Bluetooth, notifications or background time
# (the app's live parts are iOS-only: KeychainStore.swift, BundleImport.swift, BLETransport.swift).
# shellcheck disable=SC2016 # a regex: its $ are literal
unsafe='_SecItem(Add|CopyMatching|Update|Delete)$|_SecPKCS12Import$|_SecKeychain|_OBJC_CLASS_\$_(CBCentralManager|CBPeripheralManager|UNUserNotificationCenter|BGTaskScheduler)$'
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

settings() {
    xb -scheme OuraRing -configuration Debug -showBuildSettings
    xb -scheme OuraRing -configuration Release -showBuildSettings
}

project_ok=0 fakes_ok=0
if [ "$xcodegen_ok" = 0 ]; then
    skip xcodegen "xcodegen missing: brew install xcodegen"
elif step xcodegen in_dir "$ios" xcodegen generate; then
    project_ok=1
fi
if [ "$project_ok" = 1 ] && [ "$xcode_ok" = 1 ]; then
    step xcode-settings settings
    # Release: the app as it ships, without the DEBUG-only fakes. Debug: the scripted-fakes scheme.
    step xcode-sim-release xb -scheme OuraRing -configuration Release -destination "$sim" CODE_SIGNING_ALLOWED=NO build
    step xcode-sim-fakes xb -scheme "$fakes" -configuration Debug -destination "$sim" CODE_SIGNING_ALLOWED=NO build &&
        fakes_ok=1
    step xcode-sim-tests xb -scheme OuraRing -configuration Debug -destination "$sim" CODE_SIGNING_ALLOWED=NO build-for-testing
    # The probe-only J test build (docs/ring-device-tests.md): RingCore compiled in with RING_J_TEST.
    step xcode-sim-jtest xb -scheme "$jtest" -configuration Debug -destination "$sim" CODE_SIGNING_ALLOWED=NO build
else
    for s in xcode-settings xcode-sim-release xcode-sim-fakes xcode-sim-tests xcode-sim-jtest; do
        skip "$s" "no Xcode project or no Xcode"
    done
fi

# --- d: a signed build for a real iPhone. The team id is never echoed; the summary removes it.

team=$(sed -n 's/^[[:space:]]*DEVELOPMENT_TEAM[[:space:]]*=[[:space:]]*//p' "$ios/Local.env" 2>/dev/null | head -n 1 | tr -d "\"' \r\t")
if [ "$device" = 0 ]; then
    skip xcode-device "not asked (--device)"
elif ! printf '%s' "$team" | grep -Eq '^[A-Z0-9]{10}$'; then
    skip xcode-device "ios/Local.env has no DEVELOPMENT_TEAM=<10-character team id>"
elif [ "$project_ok" = 0 ] || [ "$xcode_ok" = 0 ]; then
    skip xcode-device "no Xcode project or no Xcode"
else
    step xcode-device xb -scheme OuraRing -configuration Debug -destination "generic/platform=iOS" \
        -allowProvisioningUpdates DEVELOPMENT_TEAM="$team" build
fi

# --- e: the scripted-fakes build on a simulator: boot, install, launch with -scriptedFakes, screenshot.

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

sim_run() {
    bundle=$(python3 -I -c 'import plistlib, sys; print(plistlib.load(open(sys.argv[1], "rb"))["CFBundleIdentifier"])' \
        "$app/Info.plist") || return 1
    xcrun simctl bootstatus "$udid" -b || return 1 # boots it unless it is booted
    open -a Simulator || true
    xcrun simctl install "$udid" "$app" || return 1
    xcrun simctl launch --terminate-running-process --stdout="$out/sim-stdout.log" --stderr="$out/sim-stderr.log" \
        "$udid" "$bundle" -scriptedFakes || return 1
    sleep 8
    xcrun simctl io "$udid" screenshot "$out/sim-launch.png" || return 1
    if xcrun simctl spawn "$udid" launchctl list | grep -q "$bundle"; then
        info sim_alive "yes, 8 s after launch"
    else
        info sim_alive "NO: it was not running 8 s after launch (see its stderr below)"
        return 1
    fi
}

if [ "$simrun" = 0 ]; then
    skip sim-run "not asked (--sim-run)"
elif [ "$fakes_ok" = 0 ] || [ ! -d "$app" ]; then
    # DerivedData outlives a run: an app left by an earlier run is not this run's build.
    skip sim-run "no scripted-fakes build from this run (xcode-sim-fakes failed or did not run)"
else
    picked=$(pick_simulator)
    if [ -z "$picked" ]; then
        skip sim-run "no available iPhone simulator with iOS 17 or later"
    else
        udid=$(printf '%s\n' "$picked" | cut -f 1)
        info sim_device "$(printf '%s\n' "$picked" | cut -f 2)"
        step sim-run sim_run
    fi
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
    printf '%s\n' "$team"
}

info sha "$sha"
MAC_CHECK_SECRETS=$(secrets 2>/dev/null) python3 -I "$here/mac_summary.py" "$out" "$repo" || {
    echo "mac-check: the summary could not be written; the logs are in $shown" >&2
    exit 1
}

failed=$(awk -F '\t' '$2 != "0" && $2 != "skipped"' "$out/steps.tsv" | wc -l | tr -d ' ')
echo
echo "Summary: $shown/summary.md ($(wc -l <"$summary" | tr -d ' ') lines; $failed failed steps)"
echo "Send it back in one of two ways:"
echo "  1. paste it into the chat, from the repository root:   pbcopy < $shown/summary.md"
echo "  2. ios/scripts/mac-check.sh --save-summary, then commit ios/mac-summaries/$sha.md"
echo "The repository is PUBLIC: read the summary before you paste or commit it."
[ "$failed" = 0 ]
