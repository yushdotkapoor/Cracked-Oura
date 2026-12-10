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


def summarize(results, logs, steps, info):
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
    subprocess.run([sys.executable, "-I", SCRIPT, results, REPO], env=env, check=True)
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
            "SWIFT_ACTIVE_COMPILATION_CONDITIONS=DEBUG",
            self.summary,
        )
        self.assertIn(
            "| xcode-sim-fakes | 65 | 120 | xcode-sim-fakes.log |", self.summary
        )
        self.assertIn("4 of 7 steps failed.", self.summary)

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


if __name__ == "__main__":
    unittest.main()
