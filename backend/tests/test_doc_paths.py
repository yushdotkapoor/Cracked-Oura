"""
WP-DOCS: the owner docs moved (docs/setup.md, docs/dev/, docs/disaster-restore.md). Every doc path named in code,
scripts, tests and docs (the app's own stop texts included, such as Pairing.swift's keyedProbeNotRefusedText) and
every relative link between the docs must still lead to a file, and a link's #anchor to a heading in it.
"""
import re
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
ROOTS = ("README.md", "ROADMAP.md", "docs", "deploy", "backend/src", "backend/tests", "ios")
SKIP_DIRS = {".build", "mac-results", "__pycache__", "node_modules"}
TEXT = {".md", ".py", ".sh", ".swift", ".yml", ".xcconfig", ".sql", ".service", ".timer", ".template"}
DOC_PATH = re.compile(r"\bdocs/[A-Za-z0-9_./-]*\.(?:md|sql)\b")
LINK = re.compile(r"\]\(([^)\s#]*)(?:#([^)\s]+))?\)")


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
