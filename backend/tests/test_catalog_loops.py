"""
The catalogue-loop guard (own scores): no code outside metric_catalog.py may load the whole CATALOG, so the own
ids (metric_catalog's `own=True` entries) never reach a picker, a correlation or the advisor's metric list.
Catalogue-wide loops use SHARED. Allowed: CATALOG[mid], CATALOG.get(mid) and `mid in CATALOG` / `not in`.
"""

import ast
from pathlib import Path

SRC = Path(__file__).resolve().parents[1] / "src"


def _is_catalog(node: ast.AST) -> bool:
    return (isinstance(node, ast.Name) and node.id == "CATALOG") or \
        (isinstance(node, ast.Attribute) and node.attr == "CATALOG")


def _allowed(node: ast.AST, parent: ast.AST, grandparent: ast.AST) -> bool:
    if isinstance(parent, ast.Subscript) and parent.value is node:
        return True
    if isinstance(parent, ast.Attribute) and parent.attr == "get" and isinstance(grandparent, ast.Call) \
            and grandparent.func is parent:
        return True
    return isinstance(parent, ast.Compare) and any(
        isinstance(op, (ast.In, ast.NotIn)) and right is node for op, right in zip(parent.ops, parent.comparators))


def flagged(source: str, name: str = "<string>") -> list:
    """'name:line' of every load of CATALOG the guard refuses, and of every import that renames it."""
    tree = ast.parse(source)
    parents = {child: node for node in ast.walk(tree) for child in ast.iter_child_nodes(node)}
    out = []
    for node in ast.walk(tree):
        if isinstance(node, ast.ImportFrom) and any(a.name == "CATALOG" and a.asname for a in node.names):
            out.append(f"{name}:{node.lineno}")
        elif _is_catalog(node) and isinstance(getattr(node, "ctx", None), ast.Load):
            parent = parents.get(node)
            if not _allowed(node, parent, parents.get(parent)):
                out.append(f"{name}:{node.lineno}")
    return sorted(out, key=lambda site: (site.rsplit(":", 1)[0], int(site.rsplit(":", 1)[1])))


def test_no_catalogue_wide_load_outside_the_catalogue():
    files = [p for p in sorted(SRC.rglob("*.py")) if p.name != "metric_catalog.py"]
    assert any(p.name == "app_detail.py" for p in files) and any(p.name == "app_view.py" for p in files)
    found = [site for p in files for site in flagged(p.read_text(encoding="utf-8"), str(p.relative_to(SRC)))]
    assert found == []


def test_the_guard_flags_aliases_lists_and_values_but_not_lookups():
    source = (
        "from backend.src.metric_catalog import CATALOG\n"             # 1 a plain import: not a load
        "from backend.src.metric_catalog import CATALOG as cat\n"      # 2 renamed: flagged
        "catalog = CATALOG\n"                                          # 3 alias
        "ids = list(CATALOG)\n"                                        # 4 list(...)
        "ms = mc.CATALOG.values()\n"                                   # 5 .values()
        "for mid in CATALOG: pass\n"                                   # 6 a loop
        "m = CATALOG[mid]\n"                                           # 7 [ ]
        "m = mc.CATALOG.get(mid)\n"                                    # 8 .get(...)
        "ok = mid in CATALOG and mid not in mc.CATALOG\n"              # 9 in / not in
        "bad = CATALOG in things\n"                                    # 10 on the left: flagged
        "f = CATALOG.get\n"                                            # 11 .get not called: flagged
    )
    assert flagged(source) == [f"<string>:{n}" for n in (2, 3, 4, 5, 6, 10, 11)]
