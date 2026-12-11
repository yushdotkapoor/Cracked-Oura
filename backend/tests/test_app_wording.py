"""
The Today wording of backend/src/app_view.py against the web app it is ported from: the cases of
fixtures/app_v1/wording_cases.json, whose expected strings frontend/src/components/today/wording.test.ts
checks against describe.ts, text.ts, format.ts and data.ts (`npm test`). Both pass, or the two have drifted.
"""
import json
from pathlib import Path

import pytest

from backend.src import app_view
from backend.src.metric_catalog import CATALOG

CASES = json.loads((Path(__file__).parent / "fixtures" / "app_v1" / "wording_cases.json").read_text(encoding="utf-8"))


def _info(mid):
    return CASES["metrics"][mid]


def test_the_case_metrics_are_the_catalogue_s():
    for mid, info in CASES["metrics"].items():
        assert info == app_view._info(mid)


def test_the_tiles_are_the_web_s():
    tiles = CASES["tiles"]
    assert list(app_view.TODAY_TILES) == tiles["ids"]
    assert app_view.TILE_FALLBACK == tiles["fallback"]
    assert app_view.TILE_LABELS == tiles["labels"]
    assert all(mid in CATALOG for mid in [*app_view.TODAY_TILES, *app_view.TILE_FALLBACK.values()])


@pytest.mark.parametrize("case", CASES["vs_usual"])
def test_vs_usual(case):
    assert app_view.vs_usual(case["b"]) == case["expect"]


@pytest.mark.parametrize("case", CASES["format"])
def test_format_metric_text(case):
    assert app_view.format_metric_text(_info(case["id"]), case["v"]) == case["expect"]


@pytest.mark.parametrize("case", CASES["range"])
def test_format_range(case):
    assert app_view.format_range(_info(case["id"]), case["low"], case["high"]) == case["expect"]


@pytest.mark.parametrize("case", CASES["describe"])
def test_describe_vs_usual(case):
    assert app_view.describe_vs_usual(_info(case["id"]), case["b"]) == case["expect"]


@pytest.mark.parametrize("case", CASES["diff"])
def test_diff_from_usual(case):
    assert app_view.diff_from_usual(_info(case["id"]), case["value"], case["baseline"]) == case["expect"]


@pytest.mark.parametrize("case", CASES["hero"])
def test_hero_sentence(case):
    assert app_view.hero_sentence(case["items"]) == case["expect"]


@pytest.mark.parametrize("case", CASES["measured"])
def test_measured_sentence(case):
    assert app_view.measured_sentence(case["items"]) == case["expect"]


def test_every_section_of_the_cases_is_run_by_both_sides():
    """A new kind of case needs a test here and a line in wording.test.ts."""
    assert set(CASES) == {"_about", "metrics", "tiles", "vs_usual", "format", "range", "describe", "diff", "hero",
                          "measured"}
    assert all("expect" in c for k in ("vs_usual", "format", "range", "describe", "diff", "hero", "measured")
               for c in CASES[k])
