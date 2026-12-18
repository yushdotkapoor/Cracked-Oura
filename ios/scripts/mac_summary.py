"""The summary of a mac-check.sh run: ios/mac-results/<sha>/summary.md, to paste.

    python3 -I mac_summary.py <results dir> <repository root>

Reads the run's steps.tsv, info.tsv and *.log files. MAC_CHECK_SECRETS (environment,
one per line) holds the words to remove besides the patterns below: user, full and
host names, the team id. Whatever ios/Local.xcconfig sets goes too (the team, the live
bundle id). Every line of the summary is redacted: HOME becomes ~, paths
in the repository become relative, other absolute paths keep only their last part,
and team ids, signing identities, profile names, UUIDs, UDIDs and emails go.
Python 3.9 (the Command Line Tools' python3): no match statements, no X | Y types.
"""

import os
import plistlib
import re
import sys
from urllib.parse import unquote

# steps.tsv's exit column for a step that did not run: not asked for, or asked for but
# unable to run here (no Xcode, no team, no simulator), which counts as failed.
NOT_RUN = ("skipped", "unable")
MAX_ERRORS = 50
MAX_WARNINGS = 30
MAX_TESTS = 30
MAX_CRASHES = 10
TAIL = 5
MAX_LINE = 300
DETAIL = 6  # indented lines kept after an error that ends in ":"

UUID = re.compile(
    r"\b[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\b"
)
DEVICE_UDID = re.compile(r"\b[0-9A-Fa-f]{8}-[0-9A-Fa-f]{16}\b|\b[0-9A-Fa-f]{40}\b")
EMAIL = re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}")
IDENTITY = re.compile(
    r"\b((?:Apple|iPhone|Mac) (?:Development|Distribution|Developer)"
    r"|Developer ID Application)\s*:\s*[^\n\"']*"
)
PROFILE = re.compile(r"\b(Provisioning Profile)\s*:\s*[^\n\"'()]*", re.I)
PROFILE_SETTING = re.compile(r"\b(PROVISIONING_PROFILE\w*\s*=\s*)\S+")
TEAM_SETTING = re.compile(r"\b(DEVELOPMENT_TEAM\s*=\s*)\S+")
TEAM_WORDS = re.compile(
    r"\b(team(?: ?id(?:entifier)?)?\s*[:=]?\s*[\"']?)[A-Z0-9]{10}\b", re.I
)
TEAM_PARENS = re.compile(
    r"\((?=[A-Z0-9]{10}\))(?=[^)]*[0-9])(?=[^)]*[A-Z])[A-Z0-9]{10}\)"
)
# A physical device's name in xcodebuild's destinations: "{ platform:iOS, name:Jo's }".
DEVICE_NAME = re.compile(r"(\{ platform:iOS,[^}]*?name:)[^,}]*")
# Names Xcode quotes (device "Jo’s iPhone", Provisioning profile "Jo Dev", Wi-Fi
# network "Home") or names a device by ("Jo’s iPhone is busy: …"): redacted everywhere.
QUOTED_NAME = re.compile(r"\b(?:device|profile|network) \"([^\"<]+)\"", re.I)
DEVICE_STATE = re.compile(
    r"\berror: ?([^\":<>()]{3,64}?) is (?:not available because|busy: )"
)
# Signing.xcconfig's neutral bundle id: public, so not redacted.
PLACEHOLDER_ID = "org.crackedoura.ring"
XCCONFIG_SETTING = re.compile(r"^\s*\w+(?:\[[^\]]*\])?\s*=\s*(?P<value>.*)$")
XCCONFIG_INCLUDE = re.compile(r"^\s*#include")
# A bundle id's first label that is only a domain ending, and names no one.
DOMAIN_ENDINGS = {
    "com", "org", "net", "io", "dev", "app", "co", "me", "uk", "de", "fr", "eu", "us",
    "ca", "au", "nl", "ch", "se", "jp", "info", "biz", "edu",
}  # fmt: skip
# The words of a CamelCase label: "AcmeWidgets" -> Acme, Widgets; "ABCWidgets" -> ABC, Widgets.
CAMEL_PART = re.compile(r"[A-Z]+(?![a-z])|[A-Z]?[a-z]+|[0-9]+")
# A name that is only a product word names no one, and is in every simulator's name.
PRODUCT_WORDS = {"iphone", "ipad", "mac"}
# An absolute path (or one under ~) outside the repository; not in a URL.
ABS_PATH = re.compile(
    r"(?<![\w.~/:\-…])(~?)/(?:[^\s:'\"(),\[\]{}<>]+/)*([^\s:'\"(),\[\]{}<>/]+)"
)

# At a file's line, or at a file without one (signing: "<project>.xcodeproj: error: …").
DIAG = re.compile(
    r"^(?P<loc>[^\s:][^:]*(?::\d+(?::\d+)?|\.[A-Za-z]\w*)): "
    r"(?P<kind>error|warning): (?P<msg>.*)$"
)
GLOBAL = re.compile(
    r"^(?:(?:xcodebuild|ld|clang|swift-build|xcodegen)\S*: )?"
    r"(?P<kind>error|warning)\s*: (?P<msg>.*)$",
    re.I,
)
LINKER = re.compile(
    r"^(?:ld: .*|Undefined symbols for architecture .*|clang: error: .*)$"
)
TEST_ISSUE = re.compile(
    r"^(?P<loc>[^\s:][^:]*:\d+): (?:error: )?"
    r"(?P<test>-\[[^\]]+\]|[\w.]+) : (?P<msg>.*)$"
)
CASE_END = re.compile(r"^Test Case '(?P<test>[^']+)' (?P<how>passed|failed|skipped)")
CASE_START = re.compile(r"^Test Case '(?P<test>[^']+)' started")
ALL_TESTS = re.compile(r"^Test Suite '(?:All|Selected) tests' (?:passed|failed)")
EXECUTED = re.compile(r"^\s*Executed \d+ tests?, with .*$")
SWIFT_TESTING = re.compile(r"Test run with (?P<n>\d+) tests? .*$")
FATAL = re.compile(
    r"(Fatal error|Precondition failed|Assertion failed|precondition failure)\b.*"
)


def secrets():
    """MAC_CHECK_SECRETS' words, and the first label of each host name."""
    found = set()
    for word in (
        w.strip() for w in os.environ.get("MAC_CHECK_SECRETS", "").splitlines()
    ):
        if "." in word and "@" not in word:
            found.add(word.split(".")[0])
        found.add(word)
    # shortcut: words under 3 characters stay (they would erase common text);
    # upgrade if a real name is that short
    return sorted((w for w in found if len(w) >= 3), key=len, reverse=True)


def local_values(repo):
    """Every value ios/Local.xcconfig assigns, and whether it includes another file
    (whose values are not read: mac-check.sh refuses --device then)."""
    values, includes = [], False
    for line in read_lines(os.path.join(repo, "ios", "Local.xcconfig")):
        if XCCONFIG_INCLUDE.match(line):
            includes = True
        m = XCCONFIG_SETTING.match(line.split("//")[0])
        if m:
            values.append(m.group("value").strip().rstrip(";").strip())
    return values, includes


def project_words(repo, step_names):
    """The names the repository shows anyway, lower case and split at dots and the like:
    project.yml's target and scheme names and its one-word values (the product name, the
    identifiers, the paths), the Swift sources' names and the step names. Not its
    comments or sentences, so a company label that is an ordinary word ("Home") stays
    redacted."""
    names = list(step_names)
    for top in ("App/Sources", "RingCore/Sources"):
        for _, _, files in os.walk(os.path.join(repo, "ios", top)):
            names += [f[: -len(".swift")] for f in files if f.endswith(".swift")]
    section = None
    for line in read_lines(os.path.join(repo, "ios", "project.yml")):
        text = re.sub(r"(^|\s)#.*$", "", line).strip()
        if not text:
            continue
        indent = len(line) - len(line.lstrip())
        if indent == 0:
            section = text.rstrip(":")
        if section in ("targets", "schemes") and indent == 2 and text.endswith(":"):
            names.append(text[:-1])  # "OuraRing", "OuraRing (scripted fakes)"
            continue
        value = text[2:] if text.startswith("- ") else text
        if ": " in value:
            value = value.split(": ", 1)[1]
        elif value.endswith(":"):
            continue
        value = value.strip().strip("\"'")
        if value and not re.search(r"\s", value):
            names.append(value)
    return {w.lower() for w in re.findall(r"[A-Za-z0-9]+", "\n".join(names))}


def local_words(repo, step_names=()):
    """Words to redact for what ios/Local.xcconfig sets. Each value the repository does
    not show, with and without quotes; for a bundle id also with "-", "_" or " " for its
    dots, and its labels the repository does not show (a company name: never the first
    label when it is a domain ending like "com"), alone and joined."""
    known = project_words(repo, step_names)
    words = set()
    for value in local_values(repo)[0]:
        bare = value.strip("\"'")
        if not bare or bare == PLACEHOLDER_ID or bare.lower() in known:
            continue
        words |= {value, bare}
        labels = bare.split(".")
        if len(labels) < 2:
            continue
        words |= {sep.join(labels) for sep in "-_ "}
        private = [
            label
            for i, label in enumerate(labels)
            if label.lower() not in known
            and not (i == 0 and label.lower() in DOMAIN_ENDINGS)
        ]
        words |= set(private)
        if len(private) > 1:
            words |= {sep.join(private) for sep in ("", " ", "_", "-")}
        # A label in CamelCase is also a display name with spaces ("AcmeWidgets": "Acme Widgets").
        for label in private:
            parts = CAMEL_PART.findall(label)
            if len(parts) > 1:
                words |= {sep.join(parts) for sep in (" ", "_", "-")}
    return {w for w in words if len(w) >= 3}


class Redactor:
    def __init__(self, repo, home, words):
        roots = {repo, os.path.realpath(repo)}
        roots |= {
            "/private" + r
            for r in list(roots)
            if r.startswith("/var/") or r.startswith("/tmp/")
        }
        self.repos = sorted(
            (r.rstrip("/") for r in roots if r and r != "/"), key=len, reverse=True
        )
        homes = {home, os.path.realpath(home)} if home else set()
        self.homes = sorted(
            (h.rstrip("/") for h in homes if h and h != "/"), key=len, reverse=True
        )
        self.words = [word_pattern(w) for w in words]
        self.learned = {}  # a name seen in the logs -> its pattern

    def __call__(self, text):
        text = unquote(text)  # %2FUsers%2Fjo, Jo%20Doe
        for repo in self.repos:
            text = text.replace(repo + "/", "")
            text = re.sub(re.escape(repo) + r"(?![\w.-])", ".", text)
        for home in self.homes:
            text = re.sub(re.escape(home) + r"(?![\w.-])", "~", text)
        # Before the patterns: their <placeholders> would cut a path in two.
        text = ABS_PATH.sub(reduce_path, text)
        text = IDENTITY.sub(r"\1: <identity>", text)
        text = PROFILE.sub(r"\1: <profile>", text)
        text = PROFILE_SETTING.sub(r"\1<profile>", text)
        text = TEAM_SETTING.sub(r"\1<team>", text)
        text = TEAM_WORDS.sub(r"\1<team>", text)
        text = TEAM_PARENS.sub("(<team>)", text)
        text = DEVICE_NAME.sub(r"\1<device>", text)
        text = EMAIL.sub("<email>", text)
        text = UUID.sub("<uuid>", text)
        text = DEVICE_UDID.sub("<udid>", text)
        found = QUOTED_NAME.findall(text) + DEVICE_STATE.findall(text)
        for name in (n.strip() for n in found):
            if (
                len(name) >= 3
                and name.lower() not in PRODUCT_WORDS
                and name not in self.learned
            ):
                self.learned[name] = word_pattern(name)
        learned = sorted(self.learned.items(), key=lambda kv: -len(kv[0]))
        for word in [p for _, p in learned] + self.words:
            text = word.sub("<redacted>", text)
        return text


def word_pattern(word):
    return re.compile(r"(?<![A-Za-z0-9])" + re.escape(word) + r"(?![A-Za-z0-9])", re.I)


def reduce_path(m):
    """/a/b/c.swift -> /…/c.swift, ~/a/b -> ~/…/b, a bare /Users/jo -> /Users/<user>."""
    path = m.group(0)
    if path == "/Users":
        return path
    if path.startswith("/Users/") and path.count("/") == 2:
        return "/Users/<user>"
    return m.group(1) + "/…/" + m.group(2)


def read_lines(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read().splitlines()
    except OSError:
        return []


def read_tsv(path):
    return [line.split("\t") for line in read_lines(path) if line.strip()]


def short(text, cap=MAX_LINE):
    text = text.strip()
    return text if len(text) <= cap else text[: cap - 1] + "…"


def test_name(raw):
    """-[RingCoreTests.Foo testBar], RingCoreTests.Foo.testBar -> Foo.testBar"""
    m = re.match(r"^-\[(?:[\w]+\.)?([\w]+) ([\w]+)\]$", raw)
    if m:
        return m.group(1) + "." + m.group(2)
    parts = raw.split(".")
    return ".".join(parts[-2:]) if len(parts) >= 2 else raw


class Run:
    def __init__(self, redact):
        self.redact = redact
        self.diags = {}  # (kind, text) -> [steps]
        self.order = []
        self.tests = []  # (step, totals line)
        self.skipped = {}  # reason -> [names]
        self.failed = []  # (step, name, loc, msg)
        self.crashes = []  # (step, text)
        self.failing_commands = {}  # step -> [lines]
        self.tails = {}  # step -> its log's last non-empty lines

    def note(self, kind, text, step):
        key = (kind, short(text, 2 * MAX_LINE))
        if key not in self.diags:
            self.diags[key] = []
            self.order.append(key)
        if step not in self.diags[key]:
            self.diags[key].append(step)

    def scan(self, step, path):
        lines = [self.redact(line) for line in read_lines(path)]
        self.tails[step] = [short(line) for line in lines if line.strip()][-TAIL:]
        totals = None
        all_done = False  # the next totals line is the whole run's
        executed = False
        started = None
        failed_here = set()
        issues = set()
        in_failed_commands = False
        for i, line in enumerate(lines):
            text = line.rstrip()
            stripped = text.strip()
            if stripped == "The following build commands failed:":
                in_failed_commands = True
                continue
            if in_failed_commands:
                if (
                    not stripped
                    or stripped.startswith("(")
                    or stripped.startswith("**")
                ):
                    in_failed_commands = False
                else:
                    self.failing_commands.setdefault(step, []).append(short(stripped))
                continue
            m = TEST_ISSUE.match(stripped)
            if m:
                name = test_name(m.group("test"))
                msg = m.group("msg")
                if msg.startswith("Test skipped"):
                    why = msg.split(" - ", 1)[1] if " - " in msg else "no reason given"
                    self.skipped.setdefault(short(why), []).append(name)
                else:
                    key = (name, m.group("loc"))
                    if key not in issues:
                        issues.add(key)
                        self.failed.append((step, name, m.group("loc"), short(msg)))
                continue
            m = DIAG.match(stripped) or GLOBAL.match(stripped)
            kind = m.group("kind").lower() if m else "error"
            if m or LINKER.match(stripped):
                self.note(kind, with_detail(stripped, lines[i + 1 :]), step)
                continue
            m = CASE_START.match(stripped)
            if m:
                started = m.group("test")
                continue
            m = CASE_END.match(stripped)
            if m:
                if m.group("how") == "failed":
                    failed_here.add(test_name(m.group("test")))
                started = None
                continue
            if ALL_TESTS.match(stripped):
                all_done = True
                continue
            if EXECUTED.match(text):
                executed = True
                if all_done:
                    totals = stripped
                continue
            m = SWIFT_TESTING.search(stripped)
            if m and m.group("n") != "0":
                self.tests.append((step, "Swift Testing: " + short(m.group(0))))
                continue
            m = FATAL.search(stripped)
            if m:
                self.crashes.append((step, short(stripped)))
        if totals:
            self.tests.append((step, totals))
        elif executed:
            self.tests.append((step, "no totals for 'All tests' (stopped early?)"))
        if started:
            self.crashes.append(
                (step, "ended inside " + test_name(started) + " (crash or hang?)")
            )
        named = {name for (s, name, _, _) in self.failed if s == step}
        for name in sorted(failed_here - named):
            self.failed.append(
                (step, name, "", "failed (no assertion line in the log)")
            )


def with_detail(text, after):
    """An error that ends in ":" with the indented lines that follow it, which hold its
    cause: the undefined symbols, the package that does not resolve, the platform that
    is not installed."""
    if not text.endswith(":"):
        return text
    detail = []
    for line in after:
        if line.strip() and not line[0].isspace():
            break
        if line.strip():
            detail.append(line.strip())
    return " ".join([text] + detail[:DETAIL])


# DEVELOPMENT_TEAM shows as "team=set" or "team=none" ("DEVELOPMENT_TEAM=" is redacted).
SHOWN = {"DEVELOPMENT_TEAM": "team"}


def settings_lines(path):
    """The OuraRing target's settings of interest, per configuration."""
    keys = [
        "SWIFT_VERSION",
        "EFFECTIVE_SWIFT_VERSION",
        "SWIFT_ACTIVE_COMPILATION_CONDITIONS",
        "SWIFT_STRICT_CONCURRENCY",
        "IPHONEOS_DEPLOYMENT_TARGET",
        "TARGETED_DEVICE_FAMILY",
        "PRODUCT_BUNDLE_IDENTIFIER",
        "INFOPLIST_FILE",
        "CODE_SIGN_STYLE",
        "DEVELOPMENT_TEAM",
    ]
    out = []
    target = None
    values = {}

    def flush():
        if target == "OuraRing" and values:
            config = values.pop("CONFIGURATION", "?")
            out.append(
                "- {}: {}".format(
                    config,
                    ", ".join(
                        "{}={}".format(SHOWN.get(k, k), values[k])
                        for k in keys
                        if k in values
                    ),
                )
            )

    for line in read_lines(path):
        m = re.match(
            r"^Build settings for action \w+ and target \"?([^\":]+)\"?:", line.strip()
        )
        if m:
            flush()
            target, values = m.group(1).strip(), {}
            continue
        m = re.match(r"^\s+(\w+) = (.*)$", line)
        if m and target and (m.group(1) in keys or m.group(1) == "CONFIGURATION"):
            values[m.group(1)] = m.group(2).strip()
            if m.group(1) == "DEVELOPMENT_TEAM":  # whether there is one, not which
                values[m.group(1)] = "set" if values[m.group(1)] else "none"
    flush()
    return out


def plist_lines(repo, results, built_now):
    """The app's Info.plist as built, else as XcodeGen wrote it: keys, some values.
    `built_now`: this run's fakes build passed (DerivedData may hold an older app)."""
    built = os.path.join(
        results,
        "..",
        "DerivedData",
        "Build",
        "Products",
        "Debug-iphonesimulator",
        "OuraRing.app",
        "Info.plist",
    )
    for path, label in (
        (built if built_now else "", "built app (Debug simulator)"),
        (os.path.join(repo, "ios", "App", "Info.plist"), "XcodeGen's App/Info.plist"),
    ):
        try:
            with open(path, "rb") as f:
                info = plistlib.load(f)
        except Exception:
            continue
        out = ["- from the " + label + ": " + ", ".join(sorted(info))]
        for key in (
            "CFBundleIdentifier",
            "MinimumOSVersion",
            "UIBackgroundModes",
            "BGTaskSchedulerPermittedIdentifiers",
            "UIApplicationSceneManifest",
        ):
            if key in info:
                out.append("- {}: {}".format(key, info[key]))
        return out
    return ["- no Info.plist found (XcodeGen did not run?)"]


def summarize(results, repo):
    steps = read_tsv(os.path.join(results, "steps.tsv"))
    local = local_words(repo, [row[0] for row in steps])
    words = sorted(set(secrets()) | local, key=len, reverse=True)
    redact = Redactor(repo, os.environ.get("HOME", ""), words)
    info = {}
    notes = []
    for row in read_tsv(os.path.join(results, "info.tsv")):
        if row[0] == "note":
            notes.append(row[1] if len(row) > 1 else "")
        elif len(row) > 1:
            info[row[0]] = row[1].strip()
    if local_values(repo)[1]:
        notes.append(
            "ios/Local.xcconfig includes another file, whose values this summary does "
            "not remove: read it with care, and put the values in ios/Local.xcconfig"
        )
    run = Run(redact)
    for row in steps:
        if len(row) >= 2 and row[1] not in NOT_RUN:
            run.scan(row[0], os.path.join(results, row[0] + ".log"))

    out = ["# mac-check {}".format(info.get("sha", "?")), ""]
    for key, label in (
        ("xcode", "Xcode"),
        ("swift", "Swift"),
        ("xcodegen", "XcodeGen"),
        ("macos", "macOS"),
        ("git", "Git"),
        ("signing", "Signing"),
        ("python", "Cross-checks"),
        ("runtimes", "Simulator runtimes"),
    ):
        if key in info:
            out.append("- {}: {}".format(label, info[key]))
    out += [
        "",
        "## Steps",
        "",
        "| step | exit | seconds | log or reason |",
        "|---|---|---|---|",
    ]
    failed_steps = 0
    for row in steps:
        name, code = row[0], row[1]
        seconds = row[2] if len(row) > 2 else ""
        detail = row[3] if len(row) > 3 else name + ".log"
        if code not in ("0", "skipped"):
            failed_steps += 1
        out.append("| {} | {} | {} | {} |".format(name, code, seconds, detail))
    unable = len([r for r in steps if r[1] == "unable"])
    out.append("")
    out.append(
        "{} of {} steps failed{}.".format(
            failed_steps,
            len([r for r in steps if r[1] != "skipped"]),
            " ({} unable to run here)".format(unable) if unable else "",
        )
    )

    out += ["", "## Tests", ""]
    out += ["- {}: {}".format(step, line) for step, line in run.tests] or [
        "- no test totals found"
    ]
    skipped_count = sum(len(v) for v in run.skipped.values())
    out += ["", "### Skipped ({})".format(skipped_count), ""]
    if not run.skipped:
        out.append("- none")
    shown = 0
    for why, names in sorted(run.skipped.items()):
        unique = sorted(set(names))
        listed = unique[: max(0, MAX_TESTS - shown)]
        shown += len(listed)
        more = (
            " and {} more".format(len(unique) - len(listed))
            if len(listed) < len(unique)
            else ""
        )
        out.append("- {} ({}): {}{}".format(why, len(unique), ", ".join(listed), more))
    out += ["", "### Failing ({})".format(len(run.failed) + len(run.crashes)), ""]
    if not run.failed and not run.crashes:
        out.append("- none")
    for step, name, loc, msg in run.failed[:MAX_TESTS]:
        out.append("- {} [{}] {}{}".format(name, step, loc + ": " if loc else "", msg))
    if len(run.failed) > MAX_TESTS:
        out.append("- … and {} more".format(len(run.failed) - MAX_TESTS))
    for step, text in run.crashes[:MAX_CRASHES]:
        out.append("- crash [{}]: {}".format(step, text))
    if len(run.crashes) > MAX_CRASHES:
        out.append("- … and {} more crashes".format(len(run.crashes) - MAX_CRASHES))

    for kind, cap, title in (
        ("error", MAX_ERRORS, "Errors"),
        ("warning", MAX_WARNINGS, "Warnings"),
    ):
        keys = [k for k in run.order if k[0] == kind]
        out += ["", "## {} ({} unique)".format(title, len(keys)), ""]
        for key in keys[:cap]:
            out.append("- {}  [{}]".format(key[1], ", ".join(run.diags[key])))
        if len(keys) > cap:
            out.append("- … and {} more (see the logs)".format(len(keys) - cap))
    if run.failing_commands:
        out += ["", "### Failed build commands", ""]
        for step, lines in run.failing_commands.items():
            for line in lines[:8]:
                out.append("- [{}] {}".format(step, line))
            if len(lines) > 8:
                out.append("- [{}] … and {} more".format(step, len(lines) - 8))

    # A failed step that left no error line (XcodeGen's "Spec validation error: …",
    # simctl's "Unable to boot …"): its log's last lines say why.
    explained = {s for key, ss in run.diags.items() if key[0] == "error" for s in ss}
    explained |= {f[0] for f in run.failed} | {c[0] for c in run.crashes}
    explained |= set(run.failing_commands)
    quiet = [
        row[0]
        for row in steps
        if len(row) > 1 and row[1] not in ("0",) + NOT_RUN and row[0] not in explained
    ]
    if quiet:
        out += ["", "## Failed steps without an error line: their logs' last lines"]
        for step in quiet:
            tail = run.tails.get(step) or ["(the log is empty)"]
            out += ["", "- " + step + ":", "```"] + tail + ["```"]

    settings = settings_lines(os.path.join(results, "xcode-settings.log"))
    if settings:
        out += ["", "## Build settings (target OuraRing)", ""] + settings
    built_now = ["xcode-sim-fakes", "0"] in [row[:2] for row in steps]
    out += ["", "## Info.plist", ""] + plist_lines(repo, results, built_now)
    if "sim_device" in info:
        out += [
            "",
            "## Simulator run",
            "",
            "- device: " + info["sim_device"],
            "- app running after launch: " + info.get("sim_alive", "?"),
        ]
        tail = [
            line
            for line in read_lines(os.path.join(results, "sim-stderr.log"))
            if line.strip()
        ][-15:]
        if tail:
            out += (
                ["- the app's stderr, last lines:", "```"]
                + [short(line) for line in tail]
                + ["```"]
            )
        out.append("- screenshots: kept on the Mac only (sim-*.png)")
    if notes:
        out += ["", "## Notes", ""] + ["- " + n for n in notes]
    text = "\n".join(redact(line) for line in out) + "\n"
    with open(os.path.join(results, "summary.md"), "w", encoding="utf-8") as f:
        f.write(text)
    return text


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit("usage: python3 -I mac_summary.py <results dir> <repository root>")
    summarize(sys.argv[1], sys.argv[2])
