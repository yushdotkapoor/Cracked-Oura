#!/bin/bash
# Puts the newest build of the app on the iPhone, over the app already there, in one command.
#
#   ios/scripts/update-phone.sh
#
# Run it on the Mac, from anywhere in the clone. In order, stopping at the first step that fails:
#   1. git pull --ff-only;
#   2. ios/scripts/mac-check.sh --quick: the SwiftPM builds and tests, and xcodegen generate;
#   3. reads the team and the bundle id Xcode will sign with (ios/Local.xcconfig, through Signing.xcconfig)
#      and REFUSES unless both are the ones of the last install by this script. Their SHA-256 hashes are
#      kept in ios/Local.phone-stamp (gitignored). Another team or bundle id orphans the ring: see "Keep the
#      app, its team and its bundle id" in docs/setup.md. Before this script's first install there is no
#      stamp yet: it asks you to confirm, and records one after the install;
#   4. builds the OuraRing scheme in Debug for an iPhone, as Xcode's Run does, and checks the built app's
#      bundle id and signing team against step 3;
#   5. xcrun devicectl device install app, to the one paired iPhone, over USB or the network. If that
#      fails, or there is not exactly one paired iPhone, it says to open Xcode and press Run instead.
# The team id and the bundle id are never printed: the stamp holds their hashes, and error lines are shown
# with both replaced (and with the clone's path and your home folder shortened). The full logs are in
# ios/mac-results/update-phone/ (gitignored); they do hold both, so never paste them whole.
# Exit code: 0 installed, 2 wrong usage (or this bash cannot parse the script), 3 refused (team or bundle
# id), 4 not installed (open Xcode and press Run), 1 any other failure.
# Written for macOS's /bin/bash 3.2: no associative arrays, no mapfile, no ${x,,}.

# The whole file is parsed before anything runs (bash reads a script one command at a time).
"$BASH" -n "$0" || { echo "update-phone: this bash ($BASH_VERSION) cannot parse $0; nothing was changed." >&2; exit 2; }

set -u
export GIT_TERMINAL_PROMPT=0

die() {
    echo "update-phone: $*" >&2
    exit 1
}
if [ $# -gt 0 ]; then
    sed -n '4p' "$0" | sed 's/^# \{0,1\}//' >&2
    exit 2
fi

here=$(cd "$(dirname "$0")" && pwd -P) || exit 1
repo=$(git -C "$here" rev-parse --show-toplevel) || die "not inside the repository"
ios=$repo/ios
stamp=$ios/Local.phone-stamp
logs=$ios/mac-results/update-phone
dd=$ios/mac-results/DerivedData
app=$dd/Build/Products/Debug-iphoneos/OuraRing.app
placeholder=org.crackedoura.ring # Signing.xcconfig's neutral id, which an iPhone build refuses
tilde='~'
team=
bundle=

# redact: stdin to stdout, with the bundle id and the team replaced (the bundle id first: it may hold the
# team), the clone's path dropped and the home folder shown as ~.
redact() {
    while IFS= read -r line || [ -n "$line" ]; do
        [ -z "$bundle" ] || line=${line//"$bundle"/<bundle id>}
        [ -z "$team" ] || line=${line//"$team"/<team>}
        # "$repo"\/, not "$repo/": bash 3.2 takes a quoted / for the separator.
        line=${line//"$repo"\//}
        [ -z "$HOME" ] || line=${line//"$HOME"/"$tilde"}
        printf '   %s\n' "$line"
    done
}
# show_errors <log>: its error lines, at most 15, redacted.
show_errors() { grep -iE 'error|fail|unable|could not' "$1" 2>/dev/null | head -n 15 | redact; }
sha() { printf '%s' "$1" | shasum -a 256 | cut -c 1-64; }
stamp_value() { sed -n "s/^$1 //p" "$stamp" 2>/dev/null; }

xcode_run_hint() {
    echo "Open ios/OuraRing.xcodeproj in Xcode, pick the scheme OuraRing and your iPhone, and press Run."
    echo "If Xcode offers to delete the app and install it again, DO NOT accept (docs/setup.md, \"Keep the app,"
    echo "its team and its bundle id\")."
}

# --- 1, 2: the newest code, and mac-check's quick steps.

echo "== git pull --ff-only"
git -C "$repo" pull --ff-only || die "git pull --ff-only failed (above); nothing was built or installed."
echo "== mac-check --quick"
"$here/mac-check.sh" --quick ||
    die "mac-check.sh --quick failed (above; its summary is under ios/mac-results/); nothing was installed."

# --- 3: the team and the bundle id, against the stamp.

mkdir -p "$logs" || die "cannot create ios/mac-results/update-phone."
xb() {
    xcodebuild -project "$ios/OuraRing.xcodeproj" -scheme OuraRing -configuration Debug \
        -destination generic/platform=iOS -derivedDataPath "$dd" "$@"
}
xb -showBuildSettings >"$logs/settings.log" 2>&1 ||
    die "xcodebuild -showBuildSettings failed (ios/mac-results/update-phone/settings.log); nothing was installed."
# setting <name>: its value in the OuraRing target's section.
setting() {
    awk -v name="$1" '/^Build settings for action build and target / { app = ($NF == "OuraRing:"); next }
        app && $1 == name && $2 == "=" { print $3; exit }' "$logs/settings.log"
}
team=$(setting DEVELOPMENT_TEAM)
bundle=$(setting PRODUCT_BUNDLE_IDENTIFIER)
printf '%s' "$team" | grep -Eq '^[A-Z0-9]{10}$' || team=
printf '%s' "$bundle" | grep -Eq '^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$' || bundle=
[ "$bundle" != "$placeholder" ] || bundle=
if [ -z "$team" ] || [ -z "$bundle" ]; then
    die "Xcode sees no team or no bundle id: ios/Local.xcconfig needs DEVELOPMENT_TEAM and CRACKED_OURA_BUNDLE_ID (docs/setup.md step 4.2). Nothing was installed."
fi
# Hashed here, at the top level, so that a failing shasum stops the run (die in $(...) would not).
team_sha=$(sha "$team")
bundle_sha=$(sha "$bundle")
if ! { printf '%s' "$team_sha" | grep -Eq '^[0-9a-f]{64}$' && printf '%s' "$bundle_sha" | grep -Eq '^[0-9a-f]{64}$'; }; then
    die "cannot compute SHA-256 with shasum; nothing was built or installed."
fi

refuse() {
    echo "update-phone: REFUSED: $1 that Xcode would sign with is not the one of the last install (ios/Local.phone-stamp)." >&2
    echo "Installing would put a second, empty app on the phone or orphan the ring: see \"Keep the app, its team" >&2
    echo "and its bundle id\" in docs/setup.md. Put the value of the first install back into" >&2
    echo "ios/Local.xcconfig (your password manager has it). Nothing was built or installed." >&2
    echo "If ios/Local.xcconfig is right and the stamp is wrong, do not delete the stamp: send this output and ask." >&2
    exit 3
}
if [ -e "$stamp" ]; then
    [ "$(stamp_value team)" = "$team_sha" ] || refuse "the team"
    [ "$(stamp_value bundle)" = "$bundle_sha" ] || refuse "the bundle id"
    echo "== the team and the bundle id are the ones of the last install"
else
    echo "There is no ios/Local.phone-stamp yet: this script has not installed on the phone from this clone."
    echo "After this install it records the team and the bundle id, and from then on refuses any other."
    echo "Only type yes if this is the same Mac and the same ios/Local.xcconfig you used to install Cracked Oura,"
    echo "and you have not changed the team or bundle id since. If unsure, type no and use Xcode Run once."
    printf 'Type yes to go on: '
    read -r answer || answer=
    [ "$answer" = yes ] || die "nothing was built or installed."
fi

# --- 4: the build, as Xcode's Run makes it.

echo "== xcodebuild: OuraRing, Debug, for iPhone (log: ios/mac-results/update-phone/build.log)"
if ! xb -allowProvisioningUpdates build >"$logs/build.log" 2>&1; then
    show_errors "$logs/build.log"
    die "the build failed; nothing was installed."
fi
built_bundle=$(python3 -I -c 'import plistlib, sys; print(plistlib.load(open(sys.argv[1], "rb"))["CFBundleIdentifier"])' \
    "$app/Info.plist" 2>/dev/null)
built_team=$(codesign -d --verbose=2 "$app" 2>&1 | sed -n 's/^TeamIdentifier=//p')
if [ "$built_bundle" != "$bundle" ] || [ "$built_team" != "$team" ]; then
    die "the built app's bundle id or signing team is not the one in the build settings; nothing was installed."
fi

# --- 5: the install.

# The identifier of the one paired iPhone, from devicectl's JSON; nothing when there is not exactly one.
# Simulators are listed as paired iPhones too; their transport is sameMachine.
device=
if xcrun devicectl list devices --json-output "$logs/devices.json" >"$logs/devices.log" 2>&1; then
    device=$(python3 -I -c 'import json, sys
found = []
for d in json.load(open(sys.argv[1]))["result"]["devices"]:
    hw, conn = d.get("hardwareProperties") or {}, d.get("connectionProperties") or {}
    if hw.get("platform") == "iOS" and hw.get("deviceType") == "iPhone" and conn.get("pairingState") == "paired" \
            and conn.get("transportType") != "sameMachine":
        found.append(d.get("identifier") or "")
if len(found) == 1 and found[0]:
    print(found[0])' "$logs/devices.json" 2>/dev/null)
fi
if [ -z "$device" ]; then
    echo "update-phone: devicectl finds not exactly one paired iPhone, so this script cannot install." >&2
    show_errors "$logs/devices.log" >&2
    xcode_run_hint
    exit 4
fi
echo "== devicectl: installing over the app on the iPhone (log: ios/mac-results/update-phone/install.log)"
if ! xcrun devicectl device install app --device "$device" "$app" >"$logs/install.log" 2>&1; then
    echo "update-phone: devicectl could not install on the iPhone (not reachable over USB or the network?):" >&2
    show_errors "$logs/install.log" >&2
    xcode_run_hint
    exit 4
fi
if ! { printf 'team %s\nbundle %s\n' "$team_sha" "$bundle_sha" >"$stamp.tmp" && mv -f "$stamp.tmp" "$stamp"; }; then
    die "installed, but cannot write ios/Local.phone-stamp."
fi
echo "Installed over the app on the iPhone: $(git -C "$repo" rev-parse --short=12 HEAD)."
