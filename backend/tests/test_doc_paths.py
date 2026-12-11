"""
WP-DOCS: the owner docs moved (docs/setup.md, docs/dev/, docs/disaster-restore.md). Every doc path named in code,
scripts, tests and docs (the app's own stop texts included, such as Pairing.swift's keyedProbeNotRefusedText) and
every relative link between the docs must still lead to a file, and a link's #anchor to a heading in it.
"""
import re
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
ROOTS = ("README.md", "ROADMAP.md", "docs", "deploy", "backend/src", "backend/tests", "ios")
SKIP_DIRS = {".build", "mac-results", "mac-summaries", "__pycache__", "node_modules"}
TEXT = {".md", ".py", ".sh", ".swift", ".yml", ".xcconfig", ".sql", ".service", ".timer", ".template"}
DOC_PATH = re.compile(r"\bdocs/[A-Za-z0-9_./-]*\.(?:md|sql)\b")
LINK = re.compile(r"\]\(([^)\s#]*)(?:#([^)\s]+))?\)")
# "docs/setup.md step 6.1", "setup.md, section 7.1", "[docs/setup.md](docs/setup.md), step 4"; not ring-live-setup.md.
STEP_REF = re.compile(r"(?<![\w-])setup\.md\)?,? (?:steps?|section) (\d+(?:\.\d+)?)")


def _files():
    for root in ROOTS:
        path = REPO / root
        for f in [path] if path.is_file() else path.rglob("*"):
            if f == Path(__file__).resolve():  # its own examples name a moved path on purpose
                continue
            if f.is_file() and f.suffix in TEXT and not SKIP_DIRS & set(f.relative_to(REPO).parts):
                yield f


def _anchors(md: Path) -> set:
    text = re.sub(r"```.*?```", "", md.read_text(), flags=re.S)
    heads = re.findall(r"^#{1,6} (.+)$", text, flags=re.M)
    return {re.sub(r"[^\w\- ]", "", h.replace("`", "").strip().lower()).replace(" ", "-") for h in heads}


def test_every_doc_path_and_relative_link_leads_to_a_file():
    missing = []
    for f in _files():
        text = f.read_text(errors="replace")
        missing += [f"{f.relative_to(REPO)}: {p}" for p in DOC_PATH.findall(text) if not (REPO / p).is_file()]
        if f.suffix != ".md":
            continue
        for target, anchor in LINK.findall(text):
            if target.startswith(("http:", "https:", "mailto:")):
                continue
            dest = (f.parent / target).resolve() if target else f
            if not dest.exists():
                missing.append(f"{f.relative_to(REPO)}: link {target}")
            elif anchor and dest.suffix == ".md" and anchor not in _anchors(dest):
                missing.append(f"{f.relative_to(REPO)}: anchor {target}#{anchor}")
    assert not missing, "\n".join(missing)


def test_the_check_sees_the_app_text_and_a_moved_path():
    pairing = REPO / "ios/RingCore/Sources/RingCore/Pairing.swift"
    assert pairing in set(_files())
    assert "docs/dev/ring-device-tests.md" in DOC_PATH.findall(pairing.read_text())
    assert DOC_PATH.findall("see docs/ring-device-tests.md.") == ["docs/ring-device-tests.md"]
    assert not (REPO / "docs/ring-device-tests.md").exists()


def _setup_steps() -> set:
    """The numbers setup.md's headings start with: "## 6. The ring" gives 6, "### 6.1 Server: ..." gives 6.1."""
    return set(re.findall(r"^#{2,3} (\d+(?:\.\d+)?)\.? ", (REPO / "docs/setup.md").read_text(), flags=re.M))


def test_every_setup_step_named_elsewhere_is_a_heading_of_setup_md():
    """Scripts and docs cite setup.md by step number; renumbering a heading must not leave them pointing nowhere."""
    steps = _setup_steps()
    missing = [f"{f.relative_to(REPO)}: setup.md step {n}"
               for f in _files() for n in STEP_REF.findall(f.read_text(errors="replace")) if n not in steps]
    assert not missing, "\n".join(missing)


def test_the_step_check_reads_the_forms_the_scripts_use():
    assert {"3", "4.2", "5.1", "6", "6.1", "7.1"} <= _setup_steps()
    assert "6.12" not in _setup_steps()
    assert STEP_REF.findall("see docs/setup.md section 7.1.") == ["7.1"]
    assert STEP_REF.findall("(docs/setup.md, step 4.2)") == ["4.2"]
    assert STEP_REF.findall("[docs/setup.md](docs/setup.md), step 6") == ["6"]
    assert STEP_REF.findall("docs/ring-live-setup.md step 3") == []
