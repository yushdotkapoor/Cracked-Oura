"""
The agreement script end to end with the real scores package (WP-OS1-OS3) on a synthetic database: the synthetic
export for the Oura era, then 32 synthetic ring nights through the real ingest and decode. V1, V2 and V3 must run,
and every line they print must pass the allow-list (emit() raises on any other, which prints only the error line).
Synthetic data only; set SCORE_AGREEMENT_E2E_PRINT=1 with -s to see the lines.
"""

import json
import os
from datetime import date, datetime, timezone

import pytest

from conftest import _empty_data_tables, _seed_test_database
from test_ring_pipeline import Ring, rows

from backend.src import paths
from backend.src.devtools import score_agreement as sa
from backend.src.devtools import synthetic_ring as sr
from backend.src.ring import pipeline

SERIAL = "E2E00001"
START = datetime(2026, 12, 3, 12, 0, tzinfo=timezone.utc)   # after the export's last day (conftest SYNTHETIC_END)


@pytest.fixture
def both_eras(ring_env, monkeypatch, tmp_path):
    monkeypatch.setattr(pipeline, "CHUNK_PAUSE_S", 0)
    monkeypatch.setattr(sa, "SCORES_FACTORY", sa.load_scores)
    monkeypatch.setattr(paths, "READ_ONLY", paths.READ_ONLY)  # main() sets it; keep it out of the session DB
    _empty_data_tables()
    _seed_test_database(tmp_path)
    syn = sr.generate(3, START, nights=32, serial=SERIAL)
    ring = Ring(int(START.timestamp() * 1000) - 1000, tz="Europe/Lisbon", serial=SERIAL)
    for p in sr.upload_plan(syn):
        ring.upload_body(p.body, p.received_at_ms, syn.sessions[p.session].device)
    report = ring.run()
    assert not report.chunks_failed and not report.stopped_on_lock and not report.stopped_on_interval
    yield
    _empty_data_tables()


def run(capsys, *argv):
    from backend.src.database import DB_PATH

    code = sa.main(["--db", DB_PATH, *argv])
    out, err = capsys.readouterr()
    assert (code, err) == (0, ""), out
    lines = [json.loads(line) for line in out.splitlines()]
    if os.environ.get("SCORE_AGREEMENT_E2E_PRINT"):
        with capsys.disabled():
            print("\n$ score_agreement " + " ".join(argv))
            print(out, end="")
    return lines


def test_v1_v2_v3_run_on_both_eras(both_eras, capsys):
    ring_nights = rows("SELECT COUNT(*) FROM sleep_session WHERE id LIKE 'ring-%' AND type = 'long_sleep'")[0][0]
    assert ring_nights >= 28

    lines = run(capsys, "oura", "--part", "development")
    assert {line["section"] for line in lines} == {"meta", "V1", "V2"}
    v1 = {(line["component"], line["metric"]) for line in lines if line["section"] == "V1"}
    assert ("sleep", "score") in v1 and ("readiness", "score") in v1
    v2 = {(line["component"], line["metric"]) for line in lines if line["section"] == "V2"}
    assert {("items-motion-1", "tst"), ("own-sw-1", "tst")} <= v2
    assert {"value": "own-2", "statistic": "version"}.items() <= next(
        line for line in lines if line["statistic"] == "version").items()

    for candidate in sa.CANDIDATES:
        lines = run(capsys, "ring", "--candidate", candidate)
        v3 = {(line["component"], line["metric"], line["statistic"]) for line in lines if line["section"] == "V3"}
        assert {("sleep", "tst", "d"), ("sleep", "moving_share", "d"), ("readiness", "lowest_hr", "d"),
                ("readiness", "ln_rmssd", "d")} <= v3
        assert not [line for line in lines if line["statistic"] == "error"]


# --- Review 7de2b656: a sleeptime day without dailysleep, and a null sleep score, through the real importer ---

def _gapped_export(path):
    """generate()'s export with one day's dailysleep row removed (its sleeptime row stays: the importer's outer
    merge gives that day contributors None, stored 'null') and another day's sleep score blanked."""
    import zipfile

    from backend.src.devtools.synthetic_export import generate

    files = generate(days=120, end=date(2026, 11, 30), seed=7)
    rows = files["dailysleep.csv"].splitlines()
    assert rows[0].startswith("id;day;score;")
    gone, blank = rows[20].split(";")[1], rows[30].split(";")[1]
    cells = rows[30].split(";")
    rows[30] = ";".join(cells[:2] + [""] + cells[3:])
    files["dailysleep.csv"] = "\n".join(rows[:20] + rows[21:]) + "\n"
    assert f";{gone};" in files["sleeptime.csv"] and f";{gone};" not in files["dailysleep.csv"]
    with zipfile.ZipFile(path, "w") as z:
        for name, text in files.items():
            z.writestr(f"oura_export/{name}", text)
    return path, gone, blank


def test_development_part_runs_on_an_import_with_a_missing_dailysleep_day_and_a_null_score(
        app, tmp_path, monkeypatch, capsys):
    from backend.src.devtools import export_anchor_check as ac
    from backend.src.sync import ingest_export

    monkeypatch.setattr(sa, "SCORES_FACTORY", sa.load_scores)
    monkeypatch.setattr(paths, "READ_ONLY", paths.READ_ONLY)
    path, gone, blank = _gapped_export(tmp_path / "export.zip")
    _empty_data_tables()
    try:
        ingest_export(str(path), keep_on_failure=False)
        stored = dict(rows("SELECT day, contributors FROM sleep WHERE day IN (?, ?)", (gone, blank)))
        assert stored[gone] == "null"                                     # the case that broke oura_scores
        assert rows("SELECT score FROM sleep WHERE day = ?", (gone,)) == [(None,)]
        assert rows("SELECT score FROM sleep WHERE day = ?", (blank,)) == [(None,)]
        lines = run(capsys, "oura", "--part", "development")              # exit 0, stderr empty (run asserts)
        assert not [x for x in lines if x["statistic"] == "error"]
        assert {x["section"] for x in lines} == {"meta", "V1", "V2"}
        for line in lines:
            sa.emit(line)                                                 # every printed line is allow-listed
        sa._OUT.clear()
        assert ac.main([str(path)]) == 0
        capsys.readouterr()
    finally:
        _empty_data_tables()
