"""
The agreement script's `activity` subcommand (amendment 2026-12-18 b): its own ledger and ledger_id, the same
split as `oura`, LedgerMismatch, and output disjoint from `oura`'s. The scores are faked as in
test_score_agreement.py; the e2e test there runs the real package.
"""

import hashlib
import json
import sqlite3
from datetime import date, timedelta

import numpy as np
import pytest

from test_score_agreement import FIRST, FakeScores, make_db, run

from backend.src import paths
from backend.src.devtools import score_agreement as sa


class FakeActivity(FakeScores):
    def activity_version(self):
        return "own-activity-1"

    def activity_days(self, conn, era):
        assert era == "oura"
        return {date.fromisoformat(d): {"x": x} for d, x in conn.execute("SELECT day, steps FROM activity")}

    def score(self, kind, day, nights):
        if kind != "activity":
            return super().score(kind, day, nights)
        x = nights[day]["x"]
        return x, {"meet_daily_targets": x, "move_every_hour": x - 5, "stay_active": x + 5}


@pytest.fixture(autouse=True)
def fake_scores(monkeypatch):
    monkeypatch.setattr(sa, "SCORES_FACTORY", FakeActivity)
    monkeypatch.setattr(paths, "READ_ONLY", paths.READ_ONLY)


def activity_db(path, oura=100):
    """make_db plus an Oura activity row a day: our fake reads `steps` as its score, Oura's is near it."""
    make_db(path, oura=oura)
    rng = np.random.default_rng(1)
    conn = sqlite3.connect(path)
    for i in range(oura):
        x = int(rng.normal(70, 10))
        conn.execute("INSERT INTO activity (id, day, score, steps, contributors) VALUES (?, ?, ?, ?, ?)",
                     (f"a{i}", (FIRST + timedelta(days=i)).isoformat(), round(x + rng.normal(0, 3)), x,
                      json.dumps({"meet_daily_targets": x, "move_every_hour": x, "stay_active": x,
                                  "training_volume": 50})))
    conn.commit()
    conn.close()
    return path


def meta(lines):
    return {x["statistic"]: x["value"] for x in lines if x["section"] == "meta"}


def test_development_prints_only_activity_lines(tmp_path, capsys):
    code, lines = run(capsys, "--db", activity_db(tmp_path / "db.sqlite"), "activity", "--part", "development")
    assert code == 0
    assert {x["section"] for x in lines} == {"meta", "V1"}
    v1 = {(x["component"], x["metric"]) for x in lines if x["section"] == "V1"}
    assert v1 == {("activity", m) for m in ("score", *sa.ACTIVITY_CONTRIBUTORS)}
    assert meta(lines) == {"package_sha256": meta(lines)["package_sha256"], "version": "own-activity-1",
                           "part": "development"}
    assert {"gate", "kappa"} <= {x["statistic"] for x in lines if x["metric"] == "score"}


def test_oura_and_activity_outputs_are_disjoint(tmp_path, capsys):
    db = activity_db(tmp_path / "db.sqlite")
    _, oura = run(capsys, "--db", db, "oura", "--part", "development")
    _, activity = run(capsys, "--db", db, "activity", "--part", "development")
    assert not [x for x in oura if x["component"] == "activity" or x["metric"] in sa.ACTIVITY_CONTRIBUTORS]
    assert all(x["component"] == "activity" for x in activity if x["section"] != "meta")
    key = lambda x: (x["section"], x["component"], x["metric"])  # noqa: E731
    assert not {key(x) for x in oura if x["section"] != "meta"} & {key(x) for x in activity}
    assert (meta(oura)["version"], meta(activity)["version"]) == ("own-1", "own-activity-1")
    assert {k: v for k, v in meta(oura).items() if k != "version"} == {
        k: v for k, v in meta(activity).items() if k != "version"}   # the same package and part


def test_the_activity_ledger_is_its_own(tmp_path, capsys):
    db = activity_db(tmp_path / "db.sqlite")
    ledger, activity_ledger = tmp_path / "ledger.json", tmp_path / "activity-ledger.json"
    code, oura_h1 = run(capsys, "--db", db, "oura", "--part", "h1", "--ledger", ledger)
    assert code == 0
    before = ledger.read_bytes()

    code, h1 = run(capsys, "--db", db, "activity", "--part", "h1", "--ledger", activity_ledger)
    assert code == 0 and meta(h1)["opening"] == 1 and meta(h1)["ledger_id"] != meta(oura_h1)["ledger_id"]
    assert meta(h1)["ledger_sha256"] == hashlib.sha256(activity_ledger.read_bytes()).hexdigest()
    code, again = run(capsys, "--db", db, "activity", "--part", "h1", "--ledger", activity_ledger)
    assert (code, [x["value"] for x in again]) == (1, ["LedgerRefused"])
    assert [o["version"] for o in json.loads(activity_ledger.read_bytes())["openings"]] == ["own-activity-1"]
    assert [o["version"] for o in json.loads(ledger.read_bytes())["openings"]] == ["own-1"]
    code, h2 = run(capsys, "--db", db, "activity", "--part", "h2", "--ledger", activity_ledger)
    assert code == 0 and meta(h2)["opening"] == 2 and meta(h2)["ledger_id"] == meta(h1)["ledger_id"]
    assert ledger.read_bytes() == before                     # the sleep/readiness ledger is byte-identical

    # The same split, so the same boundaries in both ledgers.
    assert json.loads(ledger.read_bytes())["boundaries"] == json.loads(activity_ledger.read_bytes())["boundaries"]
    # The oura ledger is not opened by activity: its h1 is still refused once, its h2 still opens as opening 2.
    code, oura_h2 = run(capsys, "--db", db, "oura", "--part", "h2", "--ledger", ledger)
    assert code == 0 and meta(oura_h2)["opening"] == 2


def test_the_default_activity_ledger_sits_beside_the_other(tmp_path, capsys, monkeypatch):
    home = tmp_path / "home"
    home.mkdir()
    monkeypatch.setenv("HOME", str(home))
    assert sa.default_activity_ledger() == home / "own-scores-activity-ledger.json"
    assert sa.default_activity_ledger().parent == sa.default_ledger().parent
    db = activity_db(tmp_path / "db.sqlite")
    code, early = run(capsys, "--db", db, "activity", "--part", "h2")
    assert (code, [x["value"] for x in early]) == (1, ["H1NotOpened"])
    code, _ = run(capsys, "--db", db, "activity", "--part", "h1")
    assert code == 0 and (home / "own-scores-activity-ledger.json").exists()
    assert not (home / "own-scores-ledger.json").exists()


def test_a_moved_split_is_a_ledger_mismatch(tmp_path, capsys):
    ledger = tmp_path / "activity-ledger.json"
    code, _ = run(capsys, "--db", activity_db(tmp_path / "a.sqlite", oura=100), "activity", "--part", "h1",
                  "--ledger", ledger)
    assert code == 0
    body = ledger.read_bytes()
    code, lines = run(capsys, "--db", activity_db(tmp_path / "b.sqlite", oura=110), "activity", "--part", "h2",
                      "--ledger", ledger)
    assert (code, [x["value"] for x in lines]) == (1, ["LedgerMismatch"])
    assert ledger.read_bytes() == body


def test_a_failed_activity_run_leaves_its_ledger_and_the_other_byte_identical(tmp_path, capsys, monkeypatch):
    db = activity_db(tmp_path / "db.sqlite")
    ledger, activity_ledger = tmp_path / "ledger.json", tmp_path / "activity-ledger.json"
    assert run(capsys, "--db", db, "oura", "--part", "h1", "--ledger", ledger)[0] == 0
    assert run(capsys, "--db", db, "activity", "--part", "h1", "--ledger", activity_ledger)[0] == 0
    bodies = ledger.read_bytes(), activity_ledger.read_bytes()
    monkeypatch.setattr(FakeActivity, "activity_days", lambda self, conn, era: {}[0])
    code, lines = run(capsys, "--db", db, "activity", "--part", "h2", "--ledger", activity_ledger)
    assert (code, [x["value"] for x in lines]) == (1, ["KeyError"])
    assert (ledger.read_bytes(), activity_ledger.read_bytes()) == bodies


def test_the_activity_metrics_are_allow_listed():
    assert set(sa.ACTIVITY_CONTRIBUTORS) <= sa.METRICS
    for metric in sa.ACTIVITY_CONTRIBUTORS:
        sa.emit({"section": "V1", "component": "activity", "metric": metric, "statistic": "r", "value": 0.5,
                 "n_bin": "20-39"})
    with pytest.raises(ValueError):
        sa.emit({"section": "V1", "component": "activity", "metric": "training_volume", "statistic": "r",
                 "value": 0.5, "n_bin": "20-39"})
    sa._OUT.clear()
