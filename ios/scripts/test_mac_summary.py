"""mac_summary.py on synthetic logs of a Mac run (runs on Linux too):

    python3 -I ios/scripts/test_mac_summary.py

The logs hold a fake user, full name, host, computer name, team id, simulator and
device UDIDs, a provisioning profile and an Apple ID email; the summary must hold none
of them and must keep the repository-relative error lines, the failing test's
assertion line and the skipped tests.
"""

import ast
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(HERE, "mac_summary.py")
HOME = "/Users/jdoe-fake"
REPO = HOME + "/src/Oura"
TEAM = "Z9Y8X7W6V5"
SIM_UDID = "6F1A2B3C-4D5E-6F70-8192-A3B4C5D6E7F8"
DEVICE_UDID = "00008110-001A2B3C4D5E801E"
OLD_UDID = "0123456789abcdef0123456789abcdef01234567"
PROFILE_UUID = "1A2B3C4D-1111-2222-3333-444455556666"
EMAIL = "jane.doe@example.com"
HOST = "janes-mbp-fake.local"
COMPUTER = "Jane's MacBook Fake"
FULL_NAME = "Jane Quinn Doe"
# As mac-check.sh passes them: user, full name, git name and email, the name's parts,
# the host names, the team.
SECRETS = [
    "jdoe-fake",
    FULL_NAME,
    FULL_NAME,
    EMAIL,
    "Jane",
    "Quinn",
    "Doe",
    HOST,
    COMPUTER,
    "Janes-MacBook-Fake",
    TEAM,
]
CROSS = "CodecWireCrossCheckTests testSwiftEncodedBatchesParseWithTheServerParser"
NO_PYTHON = "set RINGCORE_PYTHON to the backend's Python to run the cross-check"
XCODE = "/Applications/Xcode.app/Contents/Developer"
SDK = (
    XCODE + "/Platforms/iPhoneSimulator.platform/Developer/SDKs/iPhoneSimulator26.0.sdk"
)
SWIFTUI = (
    SDK + "/System/Library/Frameworks/SwiftUI.framework/Modules/SwiftUI.swiftmodule"
)
APP = REPO + "/ios/App/Sources/UI/OuraRingApp.swift"

LOGS = {
    "ringcore-build.log": f"""\
Building for debugging...
{REPO}/ios/RingCore/Sources/RingCore/Frame.swift:10:5: \
warning: variable 'x' was never mutated
Build complete!
""",
    "ringcore-test.log": f"""\
Test Suite 'All tests' started at 2026-12-09 10:00:00.000.
Test Case '-[RingCoreTests.CodecFrameTests testSplit]' started.
{REPO}/ios/RingCore/Tests/RingCoreTests/CodecFrameTests.swift:42: \
error: -[RingCoreTests.CodecFrameTests testSplit] : \
XCTAssertEqual failed: ("3") is not equal to ("4")
Test Case '-[RingCoreTests.CodecFrameTests testSplit]' failed (0.002 seconds).
Test Case '-[RingCoreTests.{CROSS}]' started.
{REPO}/ios/RingCore/Tests/RingCoreTests/CodecWireCrossCheckTests.swift:75: \
-[RingCoreTests.{CROSS}] : Test skipped - {NO_PYTHON}
Test Case '-[RingCoreTests.{CROSS}]' skipped (0.001 seconds).
Test Suite 'All tests' failed at 2026-12-09 10:00:31.000.
\t Executed 470 tests, with 1 test skipped and 1 failure (0 unexpected) \
in 31.521 (31.600) seconds
""",
    "app-test.log": f"""\
{REPO}/ios/App/Tests/UploadWireCrossCheckTests.swift:23: \
UploadWireCrossCheckTests.testUploads : Test skipped - {NO_PYTHON}
Test Suite 'All tests' passed at 2026-12-09 10:01:00.000.
\t Executed 362 tests, with 1 test skipped and 0 failures (0 unexpected) \
in 30.684 (30.684) seconds
""",
    "xcode-sim-fakes.log": f"""\
Command line invocation:
    {XCODE}/usr/bin/xcodebuild -project {REPO}/ios/OuraRing.xcodeproj \
-scheme "OuraRing (scripted fakes)"
--- xcodebuild: WARNING: Using the first of multiple matching destinations:
{{ platform:iOS Simulator, id:{SIM_UDID}, OS:18.2, name:iPhone 16 }}
{APP}:13:5: error: cannot find type 'AppDelegate' in scope
{APP}:13:5: error: cannot find type 'AppDelegate' in scope
{SWIFTUI}/arm64-apple-ios-simulator.swiftinterface:120:3: error: something in the SDK
{HOME}/Library/Developer/Xcode/DerivedData/OuraRing-abc/Build/Foo.swift:1:1: \
warning: generated file
** BUILD FAILED **

The following build commands failed:
\tSwiftCompile normal arm64 {APP} (in target 'OuraRing' from project 'OuraRing')
(1 failure)
""",
    "xcode-device.log": f"""\
Build settings from command line:
    DEVELOPMENT_TEAM = {TEAM}
Signing Identity:     "Apple Development: {FULL_NAME} ({TEAM})"
Provisioning Profile: "iOS Team Provisioning Profile: org.crackedoura.ring"
                      ({PROFILE_UUID})
error: Provisioning profile "iOS Team Provisioning Profile: org.crackedoura.ring" \
doesn't include the currently selected device "Jane's iPhone" \
(identifier {DEVICE_UDID}).
error: No Account for Team "{TEAM}". Add a new account in Accounts settings or \
verify that your accounts have valid credentials. Apple ID {EMAIL}
{{ platform:iOS, arch:arm64e, id:{DEVICE_UDID}, name:Jane's iPhone }}
warning: built on {HOST} ({COMPUTER}, Janes-MacBook-Fake), old device {OLD_UDID}
error: TeamIdentifier={TEAM} for /private/var/folders/xy/T/OuraRing.app
""",
    "sim-stderr.log": f"""\
OuraRing/OuraRingApp.swift:44: Fatal error: scripted parts in \
{HOME}/Library/Developer/CoreSimulator/Devices/{SIM_UDID}/data/tmp
""",
    "xcode-settings.log": """\
Build settings for action build and target OuraRing:
    CONFIGURATION = Debug
    SWIFT_VERSION = 5.10
    EFFECTIVE_SWIFT_VERSION = 5
    SWIFT_ACTIVE_COMPILATION_CONDITIONS = DEBUG
    TARGETED_DEVICE_FAMILY = 1
Build settings for action build and target OuraRing:
    CONFIGURATION = Release
    SWIFT_VERSION = 5.10
    SWIFT_ACTIVE_COMPILATION_CONDITIONS =
""",
}

STEPS = [
    ("ringcore-build", "0", "40"),
    ("ringcore-test", "1", "35"),
    ("app-test", "0", "33"),
    ("xcode-sim-fakes", "65", "120"),
    ("xcode-device", "65", "20"),
    ("sim-run", "1", "30"),
    ("xcode-settings", "0", "5"),
]

INFO = [
    ("xcode", "Xcode 26.1 Build version 17B55 "),
    ("git", "HEAD 924c0ee1a2b3, tree clean; origin/main is HEAD"),
    ("python", "skipped: no RINGCORE_PYTHON and no backend/venv"),
    ("sim_device", "iPhone 16 (iOS 18.2)"),
    ("sim_alive", "NO"),
    ("note", f"the tree of {FULL_NAME} on {HOST} has local changes"),
    ("sha", "924c0ee1a2b3"),
]

# The review of fe37d36's inputs (its attack.py and caps.py), with this file's names.
NICK_DEVICE = "Jay’s iPhone"  # not built from the full name
REVIEW_LOGS = {
    "app-build.log": """\
warning: module cache at %2FUsers%2Fjdoe-fake%2FLibrary%2FCaches is stale
warning: Jane%20Quinn%20Doe is not a valid package owner
""",
    "app-test.log": """\
Test Suite 'All tests' started at 2026-12-09 10:00:00.000.
Test Suite 'AlphaTests' started at 2026-12-09 10:00:00.000.
Test Case '-[OuraRingTests.AlphaTests testOne]' started.
Test Case '-[OuraRingTests.AlphaTests testOne]' passed (0.001 seconds).
Test Suite 'AlphaTests' passed at 2026-12-09 10:00:00.002.
\t Executed 1 test, with 0 failures (0 unexpected) in 0.001 (0.002) seconds
Test Suite 'BetaTests' started at 2026-12-09 10:00:00.002.
Test Case '-[OuraRingTests.BetaTests testCrashes]' started.
""",
    "xcode-device.log": f"""\
error: Provisioning profile "iOS Team Provisioning Profile: org.crackedoura.ring" \
doesn't include the currently selected device "{NICK_DEVICE}" \
(identifier {DEVICE_UDID}).
error: Provisioning profile "Jay Dev Profile" doesn't include signing certificate \
"Apple Development: {FULL_NAME} (7K3M9P2QXR)".
error: {NICK_DEVICE} is not available because it is unpaired. Pair with the device.
error: Jay's iPad is busy: Making Jay's iPad ready for development \
(connected via Wi-Fi network "Quinn-Doe-5G")
""",
    "sim-run.log": """\
Waiting on <private>...
An error was encountered processing the command \
(domain=com.apple.CoreSimulator.SimError, code=405):
Unable to boot device in current state: Booted
An error was encountered processing the command (domain=NSPOSIXErrorDomain, code=2):
Failed to install the requested application
The bundle identifier of the application could not be determined.
Ensure that the application's Info.plist contains a value for CFBundleIdentifier.
""",
    "xcodegen.log": f"""\
Loaded project:
  Name: OuraRing
Spec validation error: Target "OuraRing" has a missing source directory \
"{REPO}/ios/App/Sourcez"
""",
}
REVIEW_STEPS = [(name[: -len(".log")], "1", "3") for name in REVIEW_LOGS]


def summarize(results, logs, steps, info, repo=REPO):
    for name, text in logs.items():
        with open(os.path.join(results, name), "w", encoding="utf-8") as f:
            f.write(text)
    with open(os.path.join(results, "steps.tsv"), "w") as f:
        f.writelines("\t".join(row) + "\n" for row in steps)
    with open(os.path.join(results, "info.tsv"), "w") as f:
        f.writelines("\t".join(row) + "\n" for row in info)
    env = {
        "PATH": os.environ.get("PATH", ""),
        "HOME": HOME,
        "MAC_CHECK_SECRETS": "\n".join(SECRETS),
    }
    subprocess.run([sys.executable, "-I", SCRIPT, results, repo], env=env, check=True)
    with open(os.path.join(results, "summary.md"), encoding="utf-8") as f:
        return f.read()


class MacSummaryTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.summary = summarize(self.tmp.name, LOGS, STEPS, INFO)

    def test_no_secret_survives(self):
        lower = self.summary.lower()
        for secret in [
            TEAM,
            SIM_UDID,
            DEVICE_UDID,
            OLD_UDID,
            PROFILE_UUID,
            EMAIL,
            HOST,
            COMPUTER,
            "janes-macbook-fake",
            "janes-mbp-fake",
            "jdoe-fake",
            FULL_NAME,
            HOME,
            REPO,
            "iOS Team Provisioning Profile: org.crackedoura.ring",
        ]:
            self.assertNotIn(secret.lower(), lower, secret)
        for name in ["Jane", "Quinn", "Doe"]:  # as words: "doesn't" may stay
            self.assertIsNone(
                re.search(
                    r"(?<![A-Za-z0-9])" + name + r"(?![A-Za-z0-9])", self.summary, re.I
                ),
                name,
            )
        self.assertNotIn("/Applications/", self.summary)
        self.assertNotIn("/private/", self.summary)
        self.assertNotIn("/Users/", self.summary)

    def test_repo_relative_diagnostics_are_kept_once(self):
        line = (
            "ios/App/Sources/UI/OuraRingApp.swift:13:5: "
            "error: cannot find type 'AppDelegate' in scope"
        )
        self.assertEqual(self.summary.count(line), 1, self.summary)
        self.assertIn(
            "ios/RingCore/Sources/RingCore/Frame.swift:10:5: "
            "warning: variable 'x' was never mutated",
            self.summary,
        )
        self.assertIn(
            "/…/arm64-apple-ios-simulator.swiftinterface:120:3: "
            "error: something in the SDK",
            self.summary,
        )
        self.assertIn(
            "SwiftCompile normal arm64 ios/App/Sources/UI/OuraRingApp.swift",
            self.summary,
        )
        self.assertIn(
            'error: Provisioning profile "iOS Team Provisioning Profile: <profile>" '
            "doesn't include",
            self.summary,
        )

    def test_tests_are_reported(self):
        self.assertIn(
            "ringcore-test: Executed 470 tests, with 1 test skipped and 1 failure",
            self.summary,
        )
        self.assertIn("app-test: Executed 362 tests", self.summary)
        self.assertIn(
            "CodecFrameTests.testSplit [ringcore-test] "
            "ios/RingCore/Tests/RingCoreTests/CodecFrameTests.swift:42: "
            "XCTAssertEqual failed",
            self.summary,
        )
        self.assertIn("### Skipped (2)", self.summary)
        self.assertIn(
            "CodecWireCrossCheckTests.testSwiftEncodedBatchesParseWithTheServerParser",
            self.summary,
        )
        self.assertIn("UploadWireCrossCheckTests.testUploads", self.summary)
        self.assertIn("Fatal error: scripted parts in ~/…/tmp", self.summary)

    def test_settings_and_steps(self):
        self.assertIn(
            "- Debug: SWIFT_VERSION=5.10, EFFECTIVE_SWIFT_VERSION=5, "
            "SWIFT_ACTIVE_COMPILATION_CONDITIONS=DEBUG, TARGETED_DEVICE_FAMILY=1",
            self.summary,
        )
        self.assertIn(
            "| xcode-sim-fakes | 65 | 120 | xcode-sim-fakes.log |", self.summary
        )
        self.assertIn("4 of 7 steps failed.", self.summary)

    def test_a_step_unable_to_run_counts_as_failed(self):
        steps = STEPS[:3] + [
            ("xcode-device", "unable", "0", "ios/Local.xcconfig needs both"),
            ("sim-run", "skipped", "0", "not asked (--sim-run)"),
        ]
        with tempfile.TemporaryDirectory() as results:
            summary = summarize(results, LOGS, steps, INFO)
        self.assertIn(
            "| xcode-device | unable | 0 | ios/Local.xcconfig needs both |", summary
        )
        self.assertIn("2 of 4 steps failed (1 unable to run here).", summary)
        self.assertNotIn("- xcode-device:", summary)  # no log to show

    def test_errors_keep_their_cause(self):
        # As in the critic's runs: errors on the project file (signing), and errors
        # whose cause is on the indented lines after them.
        project = REPO + "/ios/OuraRing.xcodeproj"
        logs = {
            "xcode-device.log": f"""\
{project}: error: No profiles for 'org.crackedoura.ring' were found: Xcode couldn't \
find any iOS App Development provisioning profiles matching 'org.crackedoura.ring'. \
(in target 'OuraRing' from project 'OuraRing')
** BUILD FAILED **
""",
            "xcode-sim-release.log": """\
Undefined symbols for architecture arm64:
  "_OBJC_CLASS_$_BGTaskScheduler", referenced from:
       in AppDelegate.o
ld: symbol(s) not found for architecture arm64
xcodebuild: error: Unable to find a destination matching the provided \
destination specifier:
\t\t{ generic:1, platform:iOS Simulator }

\tIneligible destinations for the "OuraRing" scheme:
\t\t{ platform:iOS, id:dvtdevice-DVTiPhonePlaceholder-iphoneos:placeholder, \
name:Any iOS Device, error:iOS 26.6 is not installed. }
""",
            "xcode-sim-tests.log": f"""\
xcodebuild: error: Could not resolve package dependencies:
  package 'ringcore' is using Swift tools version 6.3.0 but the installed version \
is 6.2.0 in {REPO}/ios/RingCore
Next line
""",
        }
        steps = [(name[: -len(".log")], "65", "9") for name in logs]
        with tempfile.TemporaryDirectory() as results:
            summary = summarize(results, logs, steps, [("sha", "x")])
        for line in [
            "- ios/OuraRing.xcodeproj: error: No profiles for 'org.crackedoura.ring' "
            "were found",
            'Undefined symbols for architecture arm64: "_OBJC_CLASS_$_BGTaskScheduler",'
            " referenced from: in AppDelegate.o  [xcode-sim-release]",
            "the provided destination specifier: { generic:1, platform:iOS Simulator } "
            'Ineligible destinations for the "OuraRing" scheme:',
            "error:iOS 26.6 is not installed.",
            "xcodebuild: error: Could not resolve package dependencies: package "
            "'ringcore' is using Swift tools version 6.3.0 but the installed version "
            "is 6.2.0 in ios/RingCore  [xcode-sim-tests]",
        ]:
            self.assertIn(line, summary)
        self.assertNotIn("Next line", summary)  # not indented: not the cause
        self.assertNotIn("Failed steps without an error line", summary)

    def local_repo(self, local):
        """A repository with ios/Local.xcconfig, the real project.yml and the names of
        the real Swift sources: what mac_summary.py reads to know the project's words.
        """
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        ios = os.path.join(tmp.name, "ios")
        sources = os.path.join(ios, "App", "Sources")
        os.makedirs(sources)
        shutil.copy(os.path.join(HERE, "..", "project.yml"), ios)
        for name in os.listdir(os.path.join(HERE, "..", "App", "Sources")):
            if name.endswith(".swift"):
                open(os.path.join(sources, name), "w").close()
        with open(os.path.join(ios, "Local.xcconfig"), "w") as f:
            f.write(local)
        return tmp.name

    def test_what_local_xcconfig_sets_is_redacted_and_the_project_stays(self):
        # The realistic id: a company label, then the project's own name.
        repo = self.local_repo(
            "// the owner's\nDEVELOPMENT_TEAM = AAAAAAAAAA\n"
            "DEVELOPMENT_TEAM = Q1W2E3R4T5; // paid\n"
            "CRACKED_OURA_BUNDLE_ID = com.ExampleCo.CrackedOura;\n"
        )
        logs = {
            "xcode-settings.log": """\
Build settings for action build and target OuraRing:
    CONFIGURATION = Debug
    DEVELOPMENT_TEAM = Q1W2E3R4T5
    PRODUCT_BUNDLE_IDENTIFIER = com.ExampleCo.CrackedOura
""",
            "xcode-device.log": """\
ios/OuraRing.xcodeproj: error: No profiles for 'com.ExampleCo.CrackedOura' were found \
(in target 'OuraRing' from project 'OuraRing')
error: The app ID "com.exampleco.crackedoura.tests" cannot be registered; \
org.crackedoura.ring can
error: Failed to install COM-EXAMPLECO-CRACKEDOURA: the application-identifier \
entitlement does not match that of the installed application
error: Signing for "OuraRing" requires a development team (see developer.apple.com)
error: missing com%2EExampleCo%2ECrackedOura in CrackedOura.app
error: ExampleCo_CrackedOura.xcent: the team ExampleCo has no devices
""",
            "xcode-sim-release.log": """\
ld: framework not found CrackedOuraKit for architecture arm64
ios/App/Sources/UI/OuraRingApp.swift:12:5: error: cannot find 'RingCore' in scope
""",
        }
        steps = [
            ("xcode-settings", "0", "1"),
            ("xcode-device", "65", "1"),
            ("xcode-sim-release", "65", "1"),
        ]
        with tempfile.TemporaryDirectory() as results:
            summary = summarize(results, logs, steps, [("sha", "x")], repo)
        lower = summary.lower()
        for leak in ["exampleco", "q1w2e3r4t5", "aaaaaaaaaa", "%2e"]:
            self.assertNotIn(leak, lower)
        self.assertIn("## Errors (8 unique)", summary)
        for line in [
            "- Debug: PRODUCT_BUNDLE_IDENTIFIER=<redacted>, team=set",
            "- ios/OuraRing.xcodeproj: error: No profiles for '<redacted>' were found "
            "(in target 'OuraRing' from project 'OuraRing')  [xcode-device]",
            'error: The app ID "<redacted>.tests" cannot be registered; '
            "org.crackedoura.ring can  [xcode-device]",
            "error: Failed to install <redacted>: the application-identifier",
            'error: Signing for "OuraRing" requires a development team '
            "(see developer.apple.com)  [xcode-device]",
            "error: missing <redacted> in CrackedOura.app  [xcode-device]",
            "error: <redacted>_CrackedOura.xcent: the team <redacted> has no devices",
            "- ld: framework not found CrackedOuraKit for architecture arm64  "
            "[xcode-sim-release]",
            "- ios/App/Sources/UI/OuraRingApp.swift:12:5: error: cannot find "
            "'RingCore' in scope  [xcode-sim-release]",
            "| xcode-sim-release | 65 | 1 | xcode-sim-release.log |",
        ]:
            self.assertIn(line, summary)

    def test_the_words_of_local_xcconfig(self):
        sys.path.insert(0, HERE)
        sys.dont_write_bytecode = True
        try:
            import mac_summary
        finally:
            sys.path.remove(HERE)

        def words(local):
            return mac_summary.local_words(self.local_repo(local), ["xcode-device"])

        got = words("CRACKED_OURA_BUNDLE_ID = com.ExampleCo.CrackedOura\n")
        for word in [
            "com.ExampleCo.CrackedOura",
            "com-ExampleCo-CrackedOura",
            "ExampleCo",
        ]:
            self.assertIn(word, got)
        for word in ["com", "CrackedOura"]:  # a domain ending; the project's name
            self.assertNotIn(word, got)
        # privacy-frontend-2: a CamelCase label also as a display name with spaces.
        self.assertIn("Example Co", got)
        redact = mac_summary.Redactor(REPO, HOME, sorted(got, key=len, reverse=True))
        self.assertEqual(redact("Team: Example Co LLC"), "Team: <redacted> LLC")
        self.assertIn(
            "ABC Widgets", words("CRACKED_OURA_BUNDLE_ID = com.ABCWidgets.ring\n")
        )
        # A first label that is no domain ending; labels joined without their dots;
        # a final ";" and quotes are not part of the value.
        got = words('CRACKED_OURA_BUNDLE_ID = "Example.Co.Ring";\n')
        for word in [
            "Example.Co.Ring",
            "Example",
            "ExampleCo",
            "Example Co",
            "Example_Co",
        ]:
            self.assertIn(word, got)
        for word in ["Ring", "Example.Co.Ring;", "Co"]:  # "Co": too short alone
            self.assertNotIn(word, got)
        self.assertNotIn("dev", words("CRACKED_OURA_BUNDLE_ID = dev.ExampleCo.ring\n"))
        # A step name's words stay readable (the J build's step and bundle id suffix).
        got = mac_summary.local_words(
            self.local_repo("CRACKED_OURA_BUNDLE_ID = com.ExampleCo.jtest\n"),
            ["xcode-sim-jtest"],
        )
        self.assertIn("ExampleCo", got)
        self.assertNotIn("jtest", got)
        # Ordinary words of project.yml's comments and sentences ("your home network",
        # "The team and ...") are no project words: such a company label stays redacted.
        local = "CRACKED_OURA_BUNDLE_ID = com.Home.Ring\nX = com.Team.Ring\n"
        got = words(local)
        for word in ["com.Home.Ring", "Home", "com.Team.Ring", "Team"]:
            self.assertIn(word, got)
        self.assertNotIn("Ring", got)
        redact = mac_summary.Redactor(REPO, HOME, sorted(got, key=len, reverse=True))
        self.assertEqual(
            redact(
                "error: No profiles for 'com.Home.Ring' (Home, OuraRing) were found"
            ),
            "error: No profiles for '<redacted>' (<redacted>, OuraRing) were found",
        )
        # A value the project shows anyway, and the placeholder, stay.
        got = words(
            "CODE_SIGN_STYLE = Automatic\n"
            "CRACKED_OURA_BUNDLE_ID = org.crackedoura.ring\n"
        )
        self.assertEqual(got, set())

    def test_an_included_file_is_not_read_and_the_summary_says_so(self):
        repo = self.local_repo(
            '#include "Mine.xcconfig"\nDEVELOPMENT_TEAM = Q1W2E3R4T5\n'
        )
        with tempfile.TemporaryDirectory() as results:
            summary = summarize(results, {}, [], [("sha", "x")], repo)
        self.assertIn(
            "- ios/Local.xcconfig includes another file, whose values this summary "
            "does not remove",
            summary,
        )

    def test_size_is_capped(self):
        many = {name: text for name, text in LOGS.items()}
        many["app-build.log"] = "".join(
            f"{REPO}/ios/App/Sources/F{n}.swift:{n}:1: {kind}: problem {n}\n"
            for n in range(300)
            for kind in ("error", "warning")
        )
        steps = STEPS + [("app-build", "1", "9")]
        with tempfile.TemporaryDirectory() as results:
            summary = summarize(results, many, steps, INFO)
        self.assertLess(len(summary.splitlines()), 200)
        self.assertIn("and 255 more (see the logs)", summary)  # 305 errors, 50 shown

    def test_redaction_is_idempotent_and_reduces_other_paths(self):
        sys.path.insert(0, HERE)
        sys.dont_write_bytecode = True  # no __pycache__ next to the scripts
        try:
            import mac_summary
        finally:
            sys.path.remove(HERE)
        redact = mac_summary.Redactor(REPO, HOME, ["jdoe-fake"])
        self.assertEqual(redact(self.summary), self.summary)
        self.assertEqual(
            redact("see /Users/otheruser and /Users/otheruser/x/y.swift:3:4: error: e"),
            "see /Users/<user> and /…/y.swift:3:4: error: e",
        )
        self.assertEqual(
            redact(f"{REPO}-old/a.swift and {REPO} and https://github.com/x/y"),
            "~/…/a.swift and . and https://github.com/x/y",
        )  # a sibling, under HOME

    def review_summary(self):
        with tempfile.TemporaryDirectory() as results:
            return summarize(results, REVIEW_LOGS, REVIEW_STEPS, [("sha", "x")])

    def test_a_failed_step_without_an_error_line_shows_its_last_lines(self):
        summary = self.review_summary()
        for line in [
            "- xcodegen:",
            'Spec validation error: Target "OuraRing" has a missing source directory '
            '"ios/App/Sourcez"',
            "- sim-run:",
            "Unable to boot device in current state: Booted",
            "Failed to install the requested application",
        ]:
            self.assertIn(line, summary)
        self.assertNotIn("Waiting on", summary)  # 5 lines only
        self.assertNotIn("- xcode-device:", summary)  # it has error lines
        self.assertIn("- sim-run:\n```\n(the log is empty)\n```", self.summary)

    def test_a_crash_after_a_finished_suite_is_reported(self):
        summary = self.review_summary()
        self.assertIn(
            "crash [app-test]: ended inside BetaTests.testCrashes (crash or hang?)",
            summary,
        )
        self.assertIn("app-test: no totals for 'All tests'", summary)
        self.assertNotIn("Executed 1 test", summary)  # AlphaTests' alone

    def test_crashes_are_counted_and_capped(self):
        log = []
        for n in range(40):
            log.append(
                f"{REPO}/ios/App/Tests/T.swift:{n}: error: -[OuraRingTests.T test{n}] "
                ": XCTAssertTrue failed"
            )
            log.append(
                f"Test Case '-[OuraRingTests.T test{n}]' failed (0.001 seconds)."
            )
        log += [f"Fatal error: crash number {n}" for n in range(15)]
        with tempfile.TemporaryDirectory() as results:
            summary = summarize(
                results,
                {"app-test.log": "\n".join(log) + "\n"},
                [("app-test", "1", "9")],
                [("sha", "x")],
            )
        self.assertIn("### Failing (55)", summary)
        self.assertEqual(summary.count("- crash [app-test]"), 10)
        self.assertIn("- … and 5 more crashes", summary)

    def test_percent_encoded_names_are_redacted(self):
        summary = self.review_summary()
        self.assertIn("warning: module cache at ~/…/Caches is stale", summary)
        self.assertIn("warning: <redacted> is not a valid package owner", summary)
        self.assertNotIn("jdoe-fake", summary)
        self.assertNotIn("Quinn", summary)

    def test_quoted_and_named_devices_and_profiles_are_redacted(self):
        summary = self.review_summary()
        for leak in [
            NICK_DEVICE,
            "Jay's iPad",
            "Jay Dev Profile",
            "Quinn-Doe-5G",
            "Jay",
        ]:
            self.assertNotIn(leak, summary)
        for line in [
            'currently selected device "<redacted>" (identifier <udid>)',
            'error: Provisioning profile "<redacted>" doesn\'t include signing',
            "error: <redacted> is not available because it is unpaired",
            "error: <redacted> is busy: Making <redacted> ready for development",
            'Wi-Fi network "<redacted>"',
            # Xcode's own profile name stays (its bundle id is public).
            'Provisioning profile "iOS Team Provisioning Profile: <profile>"',
        ]:
            self.assertIn(line, summary)

    def test_the_terminal_shows_paths_relative_to_the_repository(self):
        with open(os.path.join(HERE, "mac-check.sh"), encoding="utf-8") as f:
            # What echo prints (not into a file), without its $(…) substitutions.
            shown = [
                re.sub(r"\$\([^)]*\)", "", ln)
                for ln in f
                if re.match(r"\s*echo\b", ln) and ">>" not in ln
            ]
        absolute = re.compile(r"\$\{?(summary|out|ios|repo|here|dd|app)\b")
        self.assertEqual([ln for ln in shown if absolute.search(ln)], [])
        self.assertIn('echo "Summary: $shown/summary.md', "".join(shown))
        self.assertIn("pbcopy < $shown/summary.md", "".join(shown))

    def redactor(self):
        sys.path.insert(0, HERE)
        sys.dont_write_bytecode = True
        try:
            import mac_summary
        finally:
            sys.path.remove(HERE)
        return mac_summary.Redactor(REPO, HOME, [])

    def test_a_name_that_is_only_a_product_word_is_not_learned(self):
        redact = self.redactor()  # N1: the simulators' names stay
        line = 'the currently selected device "iPhone" (identifier x)'
        self.assertEqual(redact(line), line)
        self.assertEqual(
            redact("- device: iPhone 16 (iOS 18.2)"), "- device: iPhone 16 (iOS 18.2)"
        )

    def test_a_device_named_after_error_without_a_space_is_learned(self):
        redact = self.redactor()  # N2: xcodebuild's destination form
        self.assertEqual(
            redact(
                "{ platform:iOS, name:Kai’s iPad, "
                "error:Kai’s iPad is busy: Making Kai’s iPad ready for development }"
            ),
            "{ platform:iOS, name:<device>, "
            "error:<redacted> is busy: Making <redacted> ready for development }",
        )
        self.assertEqual(redact("Kai’s iPad was found"), "<redacted> was found")

    def test_runs_on_the_command_line_tools_python(self):
        with open(SCRIPT, encoding="utf-8") as f:
            ast.parse(f.read(), feature_version=(3, 9))


# As Apple's nm: it refuses what is not an object file, and reads thin and fat ones.
STUB_NM = """#!/bin/sh
case $(od -An -tx1 -N 4 "$2" | tr -d ' ') in cffaedfe | cafebabe | cafebabf) ;; *)
    echo "nm: error: $2: The file was not recognized as a valid object file" >&2
    exit 1 ;;
esac
case $(cat "$2") in
*NMFAIL*) echo "nm: error: $2: truncated" >&2; exit 1 ;;
*NOSYMBOLS*) exit 0 ;;
*DENIED*) echo "                 U _SecItemAdd" ;;
*ACCESS*) echo "                 U _SecAccessControlCreateWithFlags" ;;
*FACEID*) echo '                 U _OBJC_CLASS_$_LAContext' ;;
esac
echo "                 U _objc_msgSend"
"""
THIN, FAT, FAT64 = "\xcf\xfa\xed\xfe", "\xca\xfe\xba\xbe", "\xca\xfe\xba\xbf"


class GuardedTestTests(unittest.TestCase):
    """mac-check.sh's guarded_test on a fake .build, with stub nm and swift.

    With `bash` on PATH: /bin/bash 3.2 on a Mac; to try 3.2 elsewhere, put a bash
    3.2 first on PATH."""

    def guard(self, binary, dsym=True, magic=THIN, grep=None):
        with open(os.path.join(HERE, "mac-check.sh"), encoding="utf-8") as f:
            script = re.search(
                r"^unsafe=.*?^guarded_test\(\) \(\n.*?^\)$", f.read(), re.S | re.M
            )
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        bins = os.path.join(tmp.name, "bin")
        macos = os.path.join(tmp.name, "pkg/.build/debug/P.xctest/Contents/MacOS")
        res = os.path.join(macos, "P.dSYM/Contents/Resources")
        files = {"bin/nm": STUB_NM, "bin/swift": '#!/bin/sh\necho "SWIFT RAN: $*"\n'}
        files[os.path.join(macos, "notes.txt")] = "not an object file"
        if dsym:  # as Xcode 26 lays it out; its DWARF copy would be refused if read
            files[res + "/Relocations/aarch64/P.yml"] = "---\n"
            files[res + "/DWARF/P"] = THIN + " DENIED"
            files[os.path.join(macos, "P.dSYM/Contents/Info.plist")] = "<plist/>"
        if binary is not None:
            files[os.path.join(macos, "P")] = magic + " " + binary
        if grep is not None:
            files["bin/grep"] = grep
        for path, text in files.items():
            path = os.path.join(tmp.name, path)
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w", encoding="latin-1") as f:
                f.write(text)
            os.chmod(path, 0o755)
        env = dict(os.environ, PATH=bins + os.pathsep + os.environ.get("PATH", ""))
        run = subprocess.run(
            [
                "bash",
                "-c",
                script.group() + '\nguarded_test "$1"',
                "guard",
                tmp.name + "/pkg",
            ],
            env=env,
            capture_output=True,
            text=True,
        )
        return run.returncode, run.stdout + run.stderr

    def test_the_dsym_is_skipped_and_the_tests_run(self):
        for magic in [THIN, FAT, FAT64]:
            rc, out = self.guard("clean", magic=magic)
            self.assertEqual((rc, out), (0, "SWIFT RAN: test --skip-build\n"))

    def test_refusals(self):
        broken_grep = "#!/bin/sh\necho 'grep: out of memory' >&2\nexit 2\n"
        for binary, dsym, magic, grep, said in [
            ("DENIED", True, THIN, None, "links what can reach your Keychain"),
            ("DENIED", True, FAT, None, "links what can reach your Keychain"),
            ("DENIED", True, FAT64, None, "links what can reach your Keychain"),
            ("ACCESS", True, THIN, None, "_SecAccessControlCreateWithFlags"),
            ("FACEID", True, THIN, None, "_OBJC_CLASS_$_LAContext"),
            ("NMFAIL", True, THIN, None, "could not list the test binary's symbols"),
            ("NOSYMBOLS", True, THIN, None, "no test binary under .build"),
            (None, True, THIN, None, "no test binary under .build"),
            (None, False, THIN, None, "no test binary under .build"),
            ("clean", True, THIN, broken_grep, "could not check the test binary's"),
        ]:
            rc, out = self.guard(binary, dsym, magic, grep)
            self.assertEqual(rc, 1, out)
            self.assertIn(said, out)
            self.assertNotIn("SWIFT RAN", out)


SIM = "6F1A2B3C-4D5E-6F70-8192-A3B4C5D6E7F8"
# Apple's tools as mac-check.sh calls them; xcodebuild logs its arguments to $STUB_LOG.
STUBS = {
    "sw_vers": "#!/bin/sh\necho 15.5\n",
    "open": "#!/bin/sh\nexit 0\n",
    "nm": STUB_NM,
    "xcodegen": '#!/bin/sh\n[ "$1" != --version ] || echo "Version: 2.42.0"\n',
    "swift": r"""#!/bin/sh
case $1 in
--version) echo "Apple Swift version 6.3.3 (swiftlang-6.3.3.1.1)" ;;
build) mkdir -p .build/debug/P.xctest/Contents/MacOS &&
    printf '\317\372\355\376 clean' >.build/debug/P.xctest/Contents/MacOS/P ;;
test) echo "Executed 1 test, with 0 failures (0 unexpected) in 0.1 (0.1) seconds" ;;
esac
""",
    "xcrun": f"""#!/bin/sh
[ -n "${{STUB_SIM:-}}" ] || exit 0
case "$*" in
"simctl list runtimes") echo "iOS 18.2 (18.2 - 22C150) - com.apple.iOS-18-2" ;;
"simctl list devices available") printf '%s\\n' "-- iOS 18.2 --" \\
    "    iPhone 16 ({SIM}) (Shutdown)" ;;
"simctl ui {SIM} appearance") echo dark ;;
"simctl ui {SIM} content_size") echo small ;;
"simctl spawn {SIM} launchctl list") echo "1 0 UIKitApplication:org.crackedoura.ring[1]" ;;
"simctl ui"* | "simctl launch"* | "simctl io"*) echo "$*" >>"$STUB_LOG"
    case "$*" in *"${{STUB_NO_SHOT:-never}}"*) exit 1 ;; esac ;;
esac
""",
    "xcodebuild": r"""#!/bin/sh
echo "xcodebuild $*" >>"$STUB_LOG"
if [ -n "${STUB_NO_XCODE:-}" ]; then
    echo "xcode-select: error: tool 'xcodebuild' requires Xcode" >&2
    exit 1
fi
case "$*" in
-version) printf 'Xcode 26.6\nBuild version 17F42\n' ;;
*-showBuildSettings*)
    config=Release
    case "$*" in *Debug*) config=Debug ;; esac
    [ -z "${STUB_DEBUG_FAILS:-}" ] || [ $config = Release ] || exit 65
    printf '%s\n' "Build settings for action build and target OuraRing:" \
        "    CONFIGURATION = $config" "    DEVELOPMENT_TEAM = ${STUB_TEAM:-}" \
        "    PRODUCT_BUNDLE_IDENTIFIER = ${STUB_BUNDLE:-org.crackedoura.ring}" ;;
*"scripted fakes"*) [ -z "${STUB_NO_APP:-}" ] || exit 0
    mkdir -p "$STUB_APP" &&
    echo '<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>org.crackedoura.ring</string></dict></plist>' \
        >"$STUB_APP/Info.plist" ;;
*"J test"*"generic/platform=iOS -allowProvisioningUpdates"*)
    echo "error: No profiles for '${STUB_BUNDLE:-}.jtest' were found (team ${STUB_TEAM:-})"
    exit 65 ;;
*"generic/platform=iOS -allowProvisioningUpdates"*)
    echo "error: No profiles for '${STUB_BUNDLE:-}' were found (team ${STUB_TEAM:-})"
    exit 65 ;;
esac
""",
}


class MacCheckRunTests(unittest.TestCase):
    """mac-check.sh end to end in a scratch repository, with the stub tools above first
    on PATH (bash as in GuardedTestTests)."""

    def run_check(self, *args, local=None, env_file=None, **stub_env):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        repo = os.path.join(tmp.name, "repo")
        bins = os.path.join(tmp.name, "bin")
        files = {os.path.join(bins, name): text for name, text in STUBS.items()}
        for name in ("mac-check.sh", "mac_summary.py"):
            with open(os.path.join(HERE, name), encoding="utf-8") as f:
                files[os.path.join(repo, "ios", "scripts", name)] = f.read()
        for name, text in (("Local.xcconfig", local), ("Local.env", env_file)):
            if text is not None:
                files[os.path.join(repo, "ios", name)] = text
        for path, text in files.items():
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w", encoding="utf-8") as f:
                f.write(text)
            os.chmod(path, 0o755)
        for d in ("RingCore", "App"):
            os.makedirs(os.path.join(repo, "ios", d))
        env = dict(
            PATH=bins + os.pathsep + os.environ.get("PATH", ""),
            HOME=tmp.name,
            GIT_CONFIG_NOSYSTEM="1",
            GIT_AUTHOR_NAME="t",
            GIT_AUTHOR_EMAIL="t@example.invalid",
            GIT_COMMITTER_NAME="t",
            GIT_COMMITTER_EMAIL="t@example.invalid",
            STUB_LOG=os.path.join(tmp.name, "xcodebuild.log"),
            STUB_APP=os.path.join(
                repo,
                "ios/mac-results/DerivedData/Build/Products",
                "Debug-iphonesimulator/OuraRing.app",
            ),
            **stub_env,
        )
        for git in (["init", "-q"], ["add", "ios/scripts"], ["commit", "-qm", "x"]):
            subprocess.run(["git"] + git, cwd=repo, env=env, check=True)
        script = os.path.join(repo, "ios", "scripts", "mac-check.sh")
        run = subprocess.run(
            ["bash", "-u", script] + list(args),
            cwd=tmp.name,
            env=env,
            capture_output=True,
            text=True,
        )
        results = os.path.join(repo, "ios", "mac-results")
        # A refused run writes no results at all.
        runs = (
            [d for d in os.listdir(results) if d != "DerivedData"]
            if os.path.isdir(results)
            else []
        )
        (sha,) = runs or [""]

        def read(path):
            try:
                with open(path, encoding="utf-8") as f:
                    return f.read()
            except OSError:
                return ""

        steps = {
            row[0]: row[1:]
            for row in (
                line.split("\t")
                for line in read(os.path.join(results, sha, "steps.tsv")).splitlines()
            )
        }
        summary = read(os.path.join(results, sha, "summary.md"))
        return run, steps, summary, read(env["STUB_LOG"])

    def test_a_bare_run_under_set_u_passes(self):
        run, steps, summary, calls = self.run_check(STUB_SIM="1")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertNotIn("unbound", run.stderr)
        self.assertEqual(
            [name for name, row in steps.items() if row[0] != "0"],
            ["xcode-device", "xcode-device-jtest", "sim-run", "xcode-sim-test"],
        )
        # Any seconds: `date +%s` gives 1 to a step that crosses a second boundary.
        self.assertRegex(
            summary, r"\| xcode-sim-jtest \| 0 \| \d+ \| xcode-sim-jtest\.log \|"
        )
        self.assertIn(
            "-scheme OuraRing (J test) -configuration Debug -destination generic/platform=iOS "
            "Simulator CODE_SIGNING_ALLOWED=NO build\n",
            calls,
        )
        self.assertIn("0 of 10 steps failed.", summary)
        self.assertIn("; 0 failed steps)", run.stdout)

    def test_a_step_asked_for_that_cannot_run_fails_the_run(self):
        run, steps, summary, _ = self.run_check(
            "--device", "--sim-run", "--sim-test", STUB_NO_XCODE="1"
        )
        self.assertEqual(run.returncode, 1)
        for name in [
            "xcode-settings",
            "xcode-sim-release",
            "xcode-sim-fakes",
            "xcode-sim-tests",
            "xcode-sim-jtest",
            "xcode-sim-test",
        ]:
            self.assertEqual(
                steps[name][0:3:2], ["unable", "xcodebuild does not run (Xcode)"]
            )
        self.assertEqual(steps["xcode-device"][0], "unable")
        self.assertEqual(steps["xcode-device-jtest"][0], "unable")
        self.assertEqual(steps["sim-run"][0], "skipped")  # xcode-sim-fakes says why
        self.assertIn("8 of 13 steps failed (8 unable to run here).", summary)

    def test_quick_runs_only_the_swiftpm_steps_and_xcodegen(self):
        # What update-phone.sh runs before its own device build. Its results stay
        # apart from a full run's.
        run, steps, _, calls = self.run_check("--quick", STUB_SIM="1")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual(
            [name for name, row in steps.items() if row[0] == "0"],
            ["ringcore-build", "ringcore-test", "app-build", "app-test", "xcodegen"],
        )
        for name in [
            "xcode-settings",
            "xcode-sim-release",
            "xcode-sim-fakes",
            "xcode-sim-tests",
            "xcode-sim-jtest",
        ]:
            self.assertEqual(steps[name][0:3:2], ["skipped", "not in --quick"])
        self.assertEqual(calls.count("xcodebuild"), calls.count("xcodebuild -version"))
        self.assertRegex(
            run.stdout, r"Summary: ios/mac-results/[0-9a-f]{12}-quick/summary\.md"
        )
        # A quick run's summary is not sent back.
        self.assertNotIn("Send it back", run.stdout)
        self.assertNotIn("--save-summary", run.stdout)

    def test_quick_and_save_summary_together_are_refused(self):
        run, steps, _, calls = self.run_check("--quick", "--save-summary")
        self.assertEqual(run.returncode, 2)
        self.assertIn("--quick and --save-summary do not go together", run.stderr)
        self.assertEqual((steps, calls), ({}, ""))

    def test_the_simulator_steps(self):
        run, steps, _, _ = self.run_check("--sim-run", "--sim-test")
        self.assertEqual(run.returncode, 1)
        for name in ["sim-run", "xcode-sim-test"]:
            self.assertEqual(
                steps[name][0:3:2],
                ["unable", "no available iPhone simulator with iOS 17 or later"],
            )
        run, steps, _, calls = self.run_check("--sim-test", STUB_SIM="1")
        self.assertEqual(run.returncode, 0, run.stdout)
        self.assertEqual(steps["xcode-sim-test"][0], "0")
        self.assertIn(
            f"-configuration Debug -destination platform=iOS Simulator,id={SIM} test\n",
            calls,
        )

    def test_a_passed_scripted_build_without_its_app_fails_sim_run(self):
        # apple-4: counted as unable, not skipped, so the run fails.
        run, steps, _, _ = self.run_check("--sim-run", STUB_SIM="1", STUB_NO_APP="1")
        self.assertEqual(steps["xcode-sim-fakes"][0], "0")
        self.assertEqual(steps["sim-run"][0], "unable")
        self.assertIn(
            "its app is not at ios/mac-results/DerivedData/", steps["sim-run"][2]
        )
        self.assertEqual(run.returncode, 1)

    def test_the_screenshots_and_the_simulator_left_as_it_was(self):
        for broken in ("", "sim-large.png"):
            stub = {"STUB_NO_SHOT": broken} if broken else {}
            run, steps, summary, calls = self.run_check(
                "--sim-run", STUB_SIM="1", MAC_CHECK_SETTLE="0", **stub
            )
            self.assertEqual(steps["sim-run"][0], "1" if broken else "0", run.stdout)
            shots = re.findall(r"screenshot \S*/sim-([\w-]+)\.png", calls)
            self.assertEqual(len(set(shots)), 17)  # a broken one stops no other
            played = re.findall(r"-scriptedFakes -scriptedScreen ([\w-]+)", calls)
            self.assertEqual(shots[:12], played[:12])
            self.assertEqual(
                shots[12:], ["dark", "dark-tiles", "large", "large-tiles", "launch"]
            )
            ui = [ln for ln in calls.splitlines() if ln.startswith("simctl ui")]
            self.assertTrue(ui[-2].endswith(" appearance dark"), ui)
            self.assertTrue(ui[-1].endswith(" content_size small"), ui)
            if broken:
                self.assertIn("8 s after the launch, for: large (stderr", summary)
            else:
                self.assertIn("yes, 8 s after each of 17 launches", summary)
                self.assertIn("screenshots: kept on the Mac only", summary)

    def test_the_settings_step_fails_when_debug_fails(self):
        run, steps, _, _ = self.run_check(STUB_DEBUG_FAILS="1")
        self.assertEqual(run.returncode, 1)
        self.assertEqual(steps["xcode-settings"][0], "65")
        self.assertEqual(steps["xcode-sim-release"][0], "0")

    def test_the_device_build_needs_team_and_bundle_id_in_local_xcconfig(self):
        team, bundle = "Q1W2E3R4T5", "com.acmefake.ring"
        needs = (
            "ios/Local.xcconfig needs both DEVELOPMENT_TEAM and CRACKED_OURA_BUNDLE_ID"
        )
        include = "ios/Local.xcconfig includes another file: put the values directly"
        both = f"DEVELOPMENT_TEAM = {team}\nCRACKED_OURA_BUNDLE_ID = {bundle}\n"
        for local, env_file, why in [
            (None, None, needs),
            (None, f'export DEVELOPMENT_TEAM="{team}"\n', needs),
            (f"DEVELOPMENT_TEAM = {team}\n", None, needs),
            (f"CRACKED_OURA_BUNDLE_ID = {bundle}\n", None, needs),
            (both + "CRACKED_OURA_BUNDLE_ID = org.crackedoura.ring\n", None, needs),
            (
                f"DEVELOPMENT_TEAM = ABC\nCRACKED_OURA_BUNDLE_ID = {bundle}\n",
                None,
                needs,
            ),
            # The last assignment counts (as in Xcode); spaces and quotes stay.
            (both + "DEVELOPMENT_TEAM = Q1W2E R4T5X\n", None, needs),
            (both + f'DEVELOPMENT_TEAM = "{team}"\n', None, needs),
            ('#include "Mine.xcconfig"\n' + both, None, include),
        ]:
            run, steps, summary, calls = self.run_check(
                "--device", local=local, env_file=env_file
            )
            shown = run.stdout + run.stderr + summary
            self.assertEqual(run.returncode, 1, local)
            for name in ("xcode-device", "xcode-device-jtest"):
                self.assertEqual(steps[name][0], "unable", local)
                self.assertIn(why, steps[name][2])
            self.assertNotIn("-allowProvisioningUpdates", calls)
            self.assertNotIn(team, shown)
            self.assertNotIn("acmefake", shown)
            if env_file:
                self.assertIn("Xcode does not read ios/Local.env", run.stdout)

    def test_the_device_build_takes_local_xcconfig_and_never_shows_it(self):
        team, bundle = "Q1W2E3R4T5", "com.acmefake.ring"
        local = (
            "DEVELOPMENT_TEAM = AAAAAAAAAA\n"
            "CRACKED_OURA_BUNDLE_ID = org.crackedoura.ring\n"
            f"DEVELOPMENT_TEAM = {team}; // the paid team\n"
            f"CRACKED_OURA_BUNDLE_ID = {bundle} ;\n"
        )
        run, steps, summary, calls = self.run_check(
            "--device", local=local, STUB_TEAM=team, STUB_BUNDLE=bundle
        )
        self.assertEqual(steps["xcode-device"][0], "65")
        self.assertEqual(steps["xcode-device-jtest"][0], "65")
        device = [c for c in calls.splitlines() if "ProvisioningUpdates" in c]
        self.assertEqual(
            [c.split(" -configuration ")[0].split(" -scheme ")[1] for c in device],
            ["OuraRing", "OuraRing (J test)"],
        )
        for call in device:
            self.assertTrue(
                call.endswith(
                    " -configuration Debug -destination generic/platform=iOS"
                    " -allowProvisioningUpdates build"
                ),
                call,
            )
            self.assertNotIn("DEVELOPMENT_TEAM", call)  # Xcode reads Local.xcconfig
        for shown in (run.stdout, run.stderr, summary):
            self.assertNotIn(team, shown)
            self.assertNotIn("AAAAAAAAAA", shown)
            self.assertNotIn("acmefake", shown.lower())
        for line in [
            "- Signing: ios/Local.xcconfig: a team and a bundle id (neither shown)",
            "- Debug: PRODUCT_BUNDLE_IDENTIFIER=<redacted>, team=set",
            "error: No profiles for '<redacted>' were found",
            "error: No profiles for '<redacted>.jtest' were found",
        ]:
            self.assertIn(line, summary)


if __name__ == "__main__":
    unittest.main()
