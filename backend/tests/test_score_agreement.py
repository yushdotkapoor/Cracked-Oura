"""
WP-OS4: the agreement script (backend/src/devtools/score_agreement.py). The score functions are faked here with a
small deterministic stand-in of the Scores interface; the script's own parts (allow-list, error rule, steps,
ledger, hash, read-only) are what is tested.
"""

import hashlib
import json
import math
import os
import re
import sqlite3
import subprocess
import sys
import types
from datetime import date, timedelta
from pathlib import Path

import numpy as np
import pytest
from sqlalchemy import create_engine

from backend.src import paths
from backend.src.devtools import score_agreement as sa
from backend.src.models import Base

REPO_ROOT = Path(__file__).resolve().parents[2]
FIRST = date(2025, 1, 1)


class FakeScores:
    def version(self):
        return "own-1"

    def features(self, conn, row, era):
        return {"tst_s": row["total_sleep_duration"], "efficiency": row["efficiency"], "latency_s": row["latency"],
                "waso_s": row["awake_time"], "lowest_hr": row["lowest_heart_rate"],
                "ln_rmssd": math.log(row["average_hrv"]), "early_ln_rmssd": math.log(row["average_hrv"]) + 0.1,
                "skin_plateau": 34 + row["total_sleep_duration"] % 7 / 10}

    def score(self, kind, day, nights):
        f = nights[day]
        if kind == "sleep":
            return f["tst_s"] / 360, {"total_sleep": f["tst_s"] / 300, "efficiency": f["efficiency"]}
        return 100 - f["lowest_hr"], {"resting_heart_rate": 110 - f["lowest_hr"]}

    def candidate(self, name, f):
        extra = 600 if name == "own-sw-1" else 0
        return {"tst_s": f["tst_s"] * 0.95 + extra, "efficiency": f["efficiency"] - 2, "latency_s": f["latency_s"],
                "waso_s": f["waso_s"] + extra, "moving_share": 0.1 + f["tst_s"] % 5 / 100}


@pytest.fixture(autouse=True)
def fake_scores(monkeypatch):
    monkeypatch.setattr(sa, "SCORES_FACTORY", FakeScores)
    monkeypatch.setattr(paths, "READ_ONLY", paths.READ_ONLY)  # main() sets it; keep it out of the session DB


def make_db(path: Path, oura: int = 100, ring: int = 0) -> Path:
    engine = create_engine(f"sqlite:///{path}")
    Base.metadata.create_all(engine)
    engine.dispose()
    rng = np.random.default_rng(0)
    conn = sqlite3.connect(path)
    for i in range(oura + ring):
        day = (FIRST + timedelta(days=i)).isoformat()
        sid = f"ring-x-{i}" if i >= oura else f"syn-{i}"
        tst = int(rng.normal(25_000, 2_000))
        low = int(rng.normal(50, 3))
        conn.execute("INSERT INTO sleep_session (id, day, type, total_sleep_duration, efficiency, latency, "
                     "awake_time, lowest_heart_rate, average_hrv, time_in_bed) "
                     "VALUES (?, ?, 'long_sleep', ?, ?, ?, ?, ?, ?, ?)",
                     (sid, day, tst, int(rng.normal(88, 4)), int(rng.normal(900, 300)), int(rng.normal(2400, 600)),
                      low, int(rng.normal(45, 6)), tst + 3000))
        if i < oura:
            conn.execute("INSERT INTO sleep (id, day, score, contributors) VALUES (?, ?, ?, ?)",
                         (f"s{i}", day, round(tst / 360 + rng.normal(0, 3)),
                          json.dumps({"total_sleep": round(tst / 300 + rng.normal(0, 4)), "efficiency": 80})))
            conn.execute("INSERT INTO readiness (id, day, score, contributors) VALUES (?, ?, ?, ?)",
                         (f"r{i}", day, round(100 - low + rng.normal(0, 2)), json.dumps({"resting_heart_rate": 60})))
    # A nap on a ring day never counts as that day's main night.
    conn.execute("INSERT INTO sleep_session (id, day, type, total_sleep_duration) VALUES ('nap', ?, 'sleep', 9)",
                 (FIRST.isoformat(),))
    conn.commit()
    conn.close()
    return path


def run(capsys, *argv):
    code = sa.main([str(a) for a in argv])
    out, err = capsys.readouterr()
    assert err == ""
    return code, [json.loads(line) for line in out.splitlines()]


def stats(lines, statistic):
    return [line for line in lines if line["statistic"] == statistic]


# --- The allow-list ---

def test_every_line_passes_the_allow_list(tmp_path, capsys):
    db = make_db(tmp_path / "db.sqlite", oura=100, ring=56)
    lines = []
    for argv in (("oura", "--part", "development"), ("ring", "--candidate", "own-sw-1")):
        code, out = run(capsys, "--db", db, *argv)
        assert code == 0
        lines += out
    assert {line["section"] for line in lines} == {"meta", "V1", "V2", "V3"}
    date_like = re.compile(r"\d{4}-\d{2}-\d{2}|\d{1,2}:\d{2}")
    for line in lines:
        assert list(line) == list(sa.KEYS)
        sa.emit(line)  # raises if the line is outside the allow-list
        assert not date_like.search(json.dumps(line))
    sa._OUT.clear()
    # Spot checks: the V1 sleep score agrees, with its gate, and the rounding grid holds.
    v1 = {(x["component"], x["metric"], x["statistic"]): x for x in lines if x["section"] == "V1"}
    shown = {stat: v1[("sleep", "score", stat)]["value"] for stat in ("r", "rho", "kappa", "gate")}
    assert shown["rho"] >= 0.7
    assert shown["gate"] == ("pass" if shown["r"] >= 0.7 and shown["rho"] >= 0.7 and shown["kappa"] >= 0.4
                             else "fail")
    assert v1[("sleep", "score", "r")]["n_bin"] == "40-79"  # 60 development nights
    assert all(x["value"] % 5 == 0 for x in stats(lines, "within5"))
    tst = [x for x in lines if x["section"] == "V2" and x["metric"] == "tst" and x["statistic"] == "bias"]
    assert {x["component"]: x["value"] for x in tst} == {"items-motion-1": -20, "own-sw-1": -10}


@pytest.mark.parametrize("change", [
    {"extra": 1},
    {"component": "2026-11-03"},
    {"statistic": "max"},
    {"statistic": "version", "value": "2026-11-03"},
    {"statistic": "error", "value": "2026-11-03"},
    {"statistic": "error", "value": "Value Error"},
    {"statistic": "mean", "value": "61"},
    {"statistic": "mean", "value": float("nan")},
    {"statistic": "mean", "value": True},
    {"statistic": "lag", "value": 13},
    {"statistic": "ledger_id", "value": "ab" * 32},
    {"n_bin": "19"},
])
def test_emit_refuses_lines_outside_the_allow_list(change):
    line = {"section": "V1", "component": "sleep", "metric": "score", "statistic": "mean", "value": 61,
            "n_bin": "20-39"}
    sa.emit(dict(line))
    with pytest.raises(ValueError) as caught:
        sa.emit({**line, **change})
    assert str(caught.value) == ""
    sa._OUT.clear()


# --- The error rule ---

def test_a_forced_error_prints_only_its_class_name(tmp_path, capsys, monkeypatch):
    def boom():
        raise ValueError("2026-11-03")

    monkeypatch.setattr(sa, "SCORES_FACTORY", boom)
    code, lines = run(capsys, "--db", make_db(tmp_path / "db.sqlite"), "oura", "--part", "development")
    assert (code, lines) == (1, [{"section": "meta", "component": None, "metric": None, "statistic": "error",
                                  "value": "ValueError", "n_bin": None}])


def test_a_bad_argument_prints_only_the_class_name():
    done = subprocess.run([sys.executable, "-m", "backend.src.devtools.score_agreement", "oura", "--part",
                           "2026-11-03"], cwd=REPO_ROOT, capture_output=True, text=True, stdin=subprocess.DEVNULL)
    assert (done.returncode, done.stderr) == (1, "")
    assert json.loads(done.stdout) == {"section": "meta", "component": None, "metric": None, "statistic": "error",
                                       "value": "ArgumentError", "n_bin": None}


def test_load_scores_returns_the_real_package():
    from backend.src import scores

    assert sa.load_scores() is scores and scores.version() == "own-3"


# --- N and the 28-night steps ---

def test_n_19_refuses_and_20_reports():
    with pytest.raises(ValueError):
        sa.n_bin(19)
    assert sa.n_bin(20) == "20-39" and sa.n_bin(160) == "160+"
    for n, shown in ((19, 0), (20, 2)):
        days = [FIRST + timedelta(days=i) for i in range(n)]
        sa._agreement("V1", "sleep", "score", {d: i for i, d in enumerate(days)},
                      {d: 2 * i for i, d in enumerate(days)}, ("r", "rho"))
        assert len(sa._OUT) == shown
        sa._OUT.clear()


def test_v3_reports_from_28_ring_nights_and_holds_until_56(tmp_path, capsys):
    outputs = {}
    for ring in (27, 28, 55):
        db = make_db(tmp_path / f"db{ring}.sqlite", oura=100, ring=ring)
        code, lines = run(capsys, "--db", db, "ring", "--candidate", "items-motion-1")
        assert code == 0
        outputs[ring] = lines
    assert [x for x in outputs[27] if x["section"] == "V3"] == []
    assert len([x for x in outputs[28] if x["section"] == "V3"]) > 20
    assert outputs[28] == outputs[55]
    d = {x["metric"]: x["value"] for x in stats(outputs[28], "d")}
    assert set(d) == set(sa.V3_SLEEP + sa.V3_READINESS)


def test_v4_diary_needs_28_matched_nights(tmp_path, capsys):
    db = make_db(tmp_path / "db.sqlite", oura=100, ring=40)
    for matched, shown in ((27, False), (28, True)):
        diary = tmp_path / f"diary{matched}.csv"
        rows = ["day,bedtime,wake_time,latency_min"]
        rows += [f"{FIRST + timedelta(days=100 + i)},23:{10 + i % 40:02d},07:{i % 50:02d},{10 + i % 9}"
                 for i in range(matched)]
        diary.write_text("\n".join(rows) + "\n")
        code, lines = run(capsys, "--db", db, "ring", "--candidate", "items-motion-1", "--diary", diary)
        assert code == 0
        v4 = {(x["metric"], x["statistic"]) for x in lines if x["section"] == "V4"}
        assert v4 == ({("tst", "rho"), ("tst", "bias"), ("tst", "mae_debiased"), ("latency", "rho")} if shown
                      else set())


# --- The ledger ---

def test_ledger_openings(tmp_path, capsys, monkeypatch):
    monkeypatch.setenv("HOME", str(tmp_path / "home"))
    db = make_db(tmp_path / "db.sqlite")
    ledger = tmp_path / "ledger.json"

    def meta(lines):
        return {x["statistic"]: x["value"] for x in lines if x["section"] == "meta"}

    code, h1 = run(capsys, "--db", db, "oura", "--part", "h1", "--ledger", ledger)
    assert code == 0 and meta(h1)["opening"] == 1 and meta(h1)["part"] == "h1"
    assert os.stat(ledger).st_mode & 0o777 == 0o600
    assert meta(h1)["ledger_sha256"] == hashlib.sha256(ledger.read_bytes()).hexdigest()
    assert len([x for x in h1 if x["section"] == "V1"]) > 0

    code, again = run(capsys, "--db", db, "oura", "--part", "h1", "--ledger", ledger)
    assert (code, again[0]["value"]) == (1, "LedgerRefused") and len(again) == 1

    code, h2 = run(capsys, "--db", db, "oura", "--part", "h2", "--ledger", ledger)
    assert code == 0 and meta(h2)["opening"] == 2 and meta(h2)["ledger_id"] == meta(h1)["ledger_id"]

    code, other = run(capsys, "--db", db, "oura", "--part", "h1", "--ledger", tmp_path / "new-ledger.json")
    assert code == 0 and meta(other)["opening"] == 1 and meta(other)["ledger_id"] != meta(h1)["ledger_id"]

    # Without --ledger: the default ledger in the home directory, where h2 cannot open before h1.
    code, early = run(capsys, "--db", db, "oura", "--part", "h2")
    assert (code, early[0]["value"]) == (1, "H1NotOpened") and len(early) == 1


def test_h2_opens_for_own_3_on_a_ledger_whose_h1_was_own_1(tmp_path, capsys, monkeypatch):
    db, ledger = make_db(tmp_path / "db.sqlite"), tmp_path / "ledger.json"
    assert run(capsys, "--db", db, "oura", "--part", "h1", "--ledger", ledger)[0] == 0
    before = json.loads(ledger.read_bytes())
    monkeypatch.setattr(FakeScores, "version", lambda self: "own-3")
    monkeypatch.setattr(sa, "package_sha256", lambda root: "0" * 64)
    code, lines = run(capsys, "--db", db, "oura", "--part", "h2", "--ledger", ledger)
    assert code == 0 and [x["value"] for x in stats(lines, "opening")] == [2]
    after = json.loads(ledger.read_bytes())
    assert [(o["part"], o["version"]) for o in after["openings"]] == [("h1", "own-1"), ("h2", "own-3")]
    assert after["openings"][0] == before["openings"][0]
    assert (after["ledger_id"], after["boundaries"]) == (before["ledger_id"], before["boundaries"])


def refused(lines) -> bool:
    """Only the class name is printed."""
    return lines == [{"section": "meta", "component": None, "metric": None, "statistic": "error",
                      "value": "NoReadinessAnswer", "n_bin": None}]


@pytest.mark.parametrize("last, counted", [(date(2026, 11, 30), 20), (date(2026, 12, 1), 19)])
def test_readiness_statistics_stop_before_oura_s_december_2026_change(tmp_path, capsys, monkeypatch, last, counted):
    """100 nights to `last`: h2 is the newest 20. Up to 30 Nov all 20 count and h2 opens; with 1 Dec in it readiness
    has 19, below the 20 a statistic needs, so h2 is refused. Sleep and the ledger's boundaries keep all 20."""
    monkeypatch.setattr(sys.modules[__name__], "FIRST", last - timedelta(days=99))
    db, ledger = make_db(tmp_path / "db.sqlite"), tmp_path / "ledger.json"
    seen, real = {}, sa._agreement

    def spy(section, component, metric, ours, theirs, stats, gates=None, days=None):
        if section == "V1":
            seen[component, metric] = days
        return real(section, component, metric, ours, theirs, stats, gates, days)

    monkeypatch.setattr(sa, "_agreement", spy)
    assert run(capsys, "--db", db, "oura", "--part", "h1", "--ledger", ledger)[0] == 0
    before = ledger.read_bytes()
    seen.clear()
    code, lines = run(capsys, "--db", db, "oura", "--part", "h2", "--ledger", ledger)
    if counted == 20:
        assert code == 0 and [x["value"] for x in stats(lines, "opening")] == [2]
        assert {m for c, m in seen if c == "readiness"} == {"score", *sa.READINESS_CONTRIBUTORS}
    else:
        assert code == 1 and refused(lines) and ledger.read_bytes() == before
    assert ("sleep", "score") in seen and ("readiness", "score") in seen
    h2 = [last - timedelta(days=b) for b in range(19, -1, -1)]
    for (component, metric), days in seen.items():
        assert days == (h2 if component == "sleep" else [d for d in h2 if d <= date(2026, 11, 30)]), metric
    assert json.loads(ledger.read_bytes())["boundaries"] == {
        "development": [str(last - timedelta(days=99)), str(last - timedelta(days=40))],
        "h1": [str(last - timedelta(days=39)), str(last - timedelta(days=20))],
        "h2": [str(last - timedelta(days=19)), str(last)]}


@pytest.mark.parametrize("nights", [range(99, 100), range(0, 80)], ids=["19 pairs", "no kappa baseline"])
def test_h2_without_a_readiness_answer_is_refused_and_opens_later(tmp_path, capsys, nights):
    """h2 is nights 80-99. Without Oura's readiness on one of them 19 pairs are left; without it on every night
    before them, 20 pairs give r and rho but only the last 6 have the 14 baseline values kappa needs."""
    db, ledger = make_db(tmp_path / "db.sqlite"), tmp_path / "ledger.json"
    assert run(capsys, "--db", db, "oura", "--part", "h1", "--ledger", ledger)[0] == 0
    before = ledger.read_bytes()
    ids = [f"r{i}" for i in nights]
    marks = ",".join("?" * len(ids))
    with sqlite3.connect(db) as conn:
        kept = conn.execute(f"SELECT score, id FROM readiness WHERE id IN ({marks})", ids).fetchall()
        conn.execute(f"UPDATE readiness SET score = NULL WHERE id IN ({marks})", ids)
    code, lines = run(capsys, "--db", db, "oura", "--part", "h2", "--ledger", ledger)
    assert code == 1 and refused(lines)
    assert ledger.read_bytes() == before and not ledger.with_name("ledger.json.tmp").exists()
    for part in ("development", "h1"):                                # these never refuse for it
        assert run(capsys, "--db", db, "oura", "--part", part, "--ledger", tmp_path / "other.json")[0] == 0
    with sqlite3.connect(db) as conn:
        conn.executemany("UPDATE readiness SET score = ? WHERE id = ?", kept)
    code, lines = run(capsys, "--db", db, "oura", "--part", "h2", "--ledger", ledger)
    assert code == 0 and [x["value"] for x in stats(lines, "opening")] == [2]
    assert {"r", "rho", "kappa", "gate"} <= {x["statistic"] for x in lines
                                             if (x["component"], x["metric"]) == ("readiness", "score")}


def test_v3_after_h2_runs_and_leaves_the_ledger_alone(tmp_path, capsys):
    db = make_db(tmp_path / "db.sqlite", oura=100, ring=28)
    ledger = tmp_path / "ledger.json"
    for part in ("h1", "h2"):
        assert run(capsys, "--db", db, "oura", "--part", part, "--ledger", ledger)[0] == 0
    before = ledger.read_bytes()
    code, lines = run(capsys, "--db", db, "ring", "--candidate", "items-motion-1")
    assert code == 0 and any(x["section"] == "V3" for x in lines)
    assert not {x["statistic"] for x in lines} & {"part", "opening", "ledger_id", "ledger_sha256"}
    assert ledger.read_bytes() == before

    # The 0x72 calibration derive's ring-era slots were made with (WP-C) shows in V3 and in every ledger opening.
    from backend.src.ring import derive

    assert [x["value"] for x in lines if x["statistic"] == "calibration"] == [derive.RING_ACM_CALIBRATION]
    assert [o["ring_acm_calibration"] for o in json.loads(before)["openings"]] == [derive.RING_ACM_CALIBRATION] * 2


def test_the_database_file_is_unchanged(tmp_path, capsys):
    db = make_db(tmp_path / "db.sqlite", oura=100, ring=28)
    before = hashlib.sha256(db.read_bytes()).hexdigest()
    for argv in (("oura", "--part", "development"), ("ring", "--candidate", "own-sw-1")):
        assert run(capsys, "--db", db, *argv)[0] == 0
    assert hashlib.sha256(db.read_bytes()).hexdigest() == before
    assert sorted(os.listdir(tmp_path)) == ["db.sqlite"]


# --- The hash ---

def test_the_hash_covers_tracked_files_only(tmp_path):
    root = tmp_path / "repo"
    scores = root / "backend/src/scores"
    scores.mkdir(parents=True)
    (root / sa.SCRIPT).parent.mkdir(parents=True)
    (root / sa.SCRIPT).write_text("script\n")
    (scores / "curves.py").write_text("A = 1\n")
    (scores / "notes.txt").write_text("not python\n")
    subprocess.run(["git", "init", "-q"], cwd=root, check=True)
    subprocess.run(["git", "add", "backend"], cwd=root, check=True)
    first = sa.package_sha256(root)

    (scores / "untracked.py").write_text("B = 2\n")
    (scores / "__pycache__").mkdir()
    (scores / "__pycache__" / "curves.cpython-312.pyc").write_bytes(b"\0compiled")
    assert sa.package_sha256(root) == first

    (scores / "curves.py").write_text("A = 2\n")
    assert sa.package_sha256(root) != first
    (scores / "curves.py").write_text("A = 1\n")
    (root / sa.SCRIPT).write_text("script edited\n")
    assert sa.package_sha256(root) != first

    (tmp_path / "not-a-repo").mkdir()
    with pytest.raises(subprocess.CalledProcessError):  # no git checkout: the script stops
        sa.package_sha256(tmp_path / "not-a-repo")


# --- The synthetic export's added columns leave every other byte alone ---

GOLDEN_SHA256 = "9faf7959b1404789c059949a0f756f22b08b9abb5ae1a0c0c776ed8b3e1391c0"  # seed 7, 240 days, before


def test_synthetic_export_golden_sha256_still_matches():
    from backend.src.devtools.synthetic_export import generate

    files = generate(days=240, end=date(2026, 11, 30), seed=7)
    h = hashlib.sha256()
    for name in sorted(files):
        text = files[name]
        if name in ("sleepmodel.csv", "dailyactivity.csv"):  # the added column is the last one
            text = "".join(line.rsplit(";", 1)[0] + "\n" for line in text.splitlines())
        h.update(name.encode() + b"\0" + text.encode() + b"\0")
    assert h.hexdigest() == GOLDEN_SHA256
    header, *rows = files["sleepmodel.csv"].splitlines()
    assert header.endswith(";movement_30_sec")
    for row in rows:
        cells = row.split(";")
        assert len(cells[-1]) == 10 * len(cells[21]) and set(cells[-1]) <= set("1234")  # 21: sleep_phase_5_min
    header, *rows = files["dailyactivity.csv"].splitlines()
    assert header.endswith(";met")
    met = json.loads(rows[0].rsplit(";", 1)[1][1:-1].replace('""', '"'))
    assert len(met["items"]) == 1440 and met["timestamp"].endswith("T00:00:00.000-05:00")


# --- Review e3ac142b: rounding, read-only, torn reads, ledger location, load order, gates, closed sets ---

def _number_line(statistic, value, metric="score", section="V3"):
    return {"section": section, "component": "ring_era", "metric": metric, "statistic": statistic, "value": value,
            "n_bin": "20-39"}


@pytest.mark.parametrize("statistic, metric, on_grid, off_grid", [
    ("r", "score", 0.7, 0.705), ("rho", "tst", -0.33, 0.333), ("kappa", "score", 0.41, 0.415),
    ("d", "tst", -0.5, -0.55), ("d", "tst", 7.6, 7.65), ("within5", "score", 15, 12), ("within10", "score", 100, 99),
    ("accuracy", "tst", 85, 86), ("sensitivity", "tst", 5, 2.5), ("opening", None, 2, 1.5),
    ("mean", "score", 61, 61.5), ("mean", "tst", 380, 385), ("sd", "latency", 40, 41),
    ("q1", "efficiency", 90, 92), ("median", "moving_share", 25, 27), ("q3", "lowest_hr", 48, 48.5),
    ("bias", "ln_rmssd", 3.95, 3.92), ("ba_low", "early_ln_rmssd", -0.05, -0.04), ("mae_debiased", "waso", 0, 5),
    ("mean", "skin_plateau", 35.1, 35.15), ("bias", "latency", -10, -9), ("r", "efficiency", 0.5, 0.555),
])
def test_emit_refuses_numbers_off_their_grid(statistic, metric, on_grid, off_grid):
    sa.emit(_number_line(statistic, on_grid, metric))
    with pytest.raises(ValueError):
        sa.emit(_number_line(statistic, off_grid, metric))
    sa._OUT.clear()


@pytest.mark.parametrize("metric", ["total_sleep", "latency", "efficiency", "score"])
def test_v1_contributors_take_the_score_grid(metric):
    """In V1 "latency" and "efficiency" are contributors (grid 1); elsewhere the measures (10 min, 5 points)."""
    sa.emit(_number_line("bias", 7, metric, "V1"))
    with pytest.raises(ValueError):
        sa.emit(_number_line("bias", 7.5, metric, "V1"))
    if metric != "score":
        with pytest.raises(ValueError):
            sa.emit(_number_line("bias", 7, metric, "V2"))
    sa._OUT.clear()


def test_emit_refuses_a_number_without_a_grid():
    with pytest.raises(ValueError):
        sa.emit(_number_line("mean", 1, metric=None))
    sa._OUT.clear()


def test_unrounded_v3_and_d_are_refused(tmp_path, capsys, monkeypatch):
    """Mutants M14 / M16: V3's distribution or d printed unrounded now stop the run with a class name."""
    db = make_db(tmp_path / "db.sqlite", oura=100, ring=28)
    monkeypatch.setattr(sa, "grid", lambda x, step: x)
    code, lines = run(capsys, "--db", db, "ring", "--candidate", "items-motion-1")
    assert (code, [x["value"] for x in lines]) == (1, ["ValueError"])


def test_the_connection_is_read_only(tmp_path, monkeypatch):
    db = make_db(tmp_path / "db.sqlite", oura=1)
    conn = sa.connect(db)
    with pytest.raises(sqlite3.OperationalError):
        conn.execute("CREATE TABLE x (a)")
    conn.close()
    seen = []
    monkeypatch.setattr(sa.sqlite3, "connect",
                        lambda target, **kw: seen.append((target, kw)) or types.SimpleNamespace())
    sa.connect(db)
    target, kw = seen[0]
    assert kw == {"uri": True} and target.startswith("file:")
    assert set(target.split("?", 1)[1].split("&")) == {"mode=ro", "immutable=1"}


@pytest.mark.parametrize("fail", [False, True])
def test_a_database_changed_during_the_run_prints_only_the_class_name(tmp_path, capsys, monkeypatch, fail):
    db = make_db(tmp_path / "db.sqlite")
    real = sa._v1_v2

    def v1_v2_then_write(*args):
        st = os.stat(db)
        os.utime(db, ns=(st.st_atime_ns, st.st_mtime_ns + 1_000_000_000))
        if fail:
            raise KeyError("2026-11-03")
        real(*args)

    monkeypatch.setattr(sa, "_v1_v2", v1_v2_then_write)
    code, lines = run(capsys, "--db", db, "oura", "--part", "development")
    assert (code, lines) == (1, [{"section": "meta", "component": None, "metric": None, "statistic": "error",
                                  "value": "DatabaseChanged", "n_bin": None}])


def _torn_or_failing(monkeypatch, db, how):
    """The review's probe (c823757e A1): the database's mtime moves (or an error is raised) during features()."""
    real, calls = FakeScores.features, []

    def features(self, conn, row, era):
        if not calls:
            calls.append(1)
            if how == "torn":
                st = os.stat(db)
                os.utime(db, ns=(st.st_atime_ns, st.st_mtime_ns + 1_000_000_000))
            else:
                raise KeyError("2026-11-03")
        return real(self, conn, row, era)

    monkeypatch.setattr(FakeScores, "features", features)


@pytest.mark.parametrize("how, error", [("torn", "DatabaseChanged"), ("error", "KeyError")])
@pytest.mark.parametrize("opened", [False, True])
def test_a_failed_held_out_run_leaves_the_ledger_byte_identical(tmp_path, capsys, monkeypatch, how, error, opened):
    """A1: the opening is written only after the guard's after-check, so "run it again" opens the part."""
    db, ledger = make_db(tmp_path / "db.sqlite"), tmp_path / "ledger.json"
    if opened:
        assert run(capsys, "--db", db, "oura", "--part", "h1", "--ledger", ledger)[0] == 0
    part = "h2" if opened else "h1"
    before = ledger.read_bytes() if opened else None
    _torn_or_failing(monkeypatch, db, how)
    code, lines = run(capsys, "--db", db, "oura", "--part", part, "--ledger", ledger)
    assert (code, [x["value"] for x in lines]) == (1, [error])
    assert (ledger.read_bytes() if ledger.exists() else None) == before
    assert not ledger.with_name("ledger.json.tmp").exists()
    code, lines = run(capsys, "--db", db, "oura", "--part", part, "--ledger", ledger)
    meta = {x["statistic"]: x["value"] for x in lines if x["section"] == "meta"}
    assert (code, meta["part"], meta["opening"]) == (0, part, 2 if opened else 1)
    assert meta["ledger_sha256"] == hashlib.sha256(ledger.read_bytes()).hexdigest()


def test_a_change_to_the_wal_alone_is_a_database_change(tmp_path, capsys, monkeypatch):
    """N6: immutable=1 ignores the -wal, so a write that lands only there must still stop the run."""
    db = make_db(tmp_path / "db.sqlite")
    wal = Path(str(db) + "-wal")
    wal.write_bytes(b"\0" * 32)
    real, calls = FakeScores.features, []

    def features(self, conn, row, era):
        if not calls:
            calls.append(1)
            with wal.open("ab") as f:
                f.write(b"\0" * 32)
        return real(self, conn, row, era)

    monkeypatch.setattr(FakeScores, "features", features)
    code, lines = run(capsys, "--db", db, "oura", "--part", "development")
    assert (code, [x["value"] for x in lines]) == (1, ["DatabaseChanged"])


def _store_through_the_orm(db: Path, day: str, **values) -> None:
    """Sets columns of one sleep row through the ORM, so None is stored as the importer stores it ('null')."""
    from sqlalchemy.orm import Session

    from backend.src.models import Sleep

    engine = create_engine(f"sqlite:///{db}")
    with Session(engine) as orm:
        row = orm.query(Sleep).filter(Sleep.day == date.fromisoformat(day)).one()
        for key, value in values.items():
            setattr(row, key, value)
        orm.commit()
    engine.dispose()


def test_contributors_stored_as_null_read_as_empty(tmp_path, capsys):
    """Review 7de2b656: contributors=None is stored as the text 'null'; oura_scores used to return None for it and
    V1's c.get(key) raised AttributeError, so the whole run printed only that."""
    db = make_db(tmp_path / "db.sqlite")
    first, second, third = ((FIRST + timedelta(days=i)).isoformat() for i in (10, 11, 12))
    _store_through_the_orm(db, first, contributors=None)
    _store_through_the_orm(db, second, score=None)
    _store_through_the_orm(db, third, contributors=[1, 2])
    with sqlite3.connect(db) as conn:
        assert conn.execute("SELECT contributors FROM sleep WHERE day = ?", (first,)).fetchone() == ("null",)
    conn = sa.connect(db)
    scores_ = sa.oura_scores(conn, "sleep")
    conn.close()
    assert scores_[date.fromisoformat(first)][1] == {} and scores_[date.fromisoformat(second)][0] is None
    assert scores_[date.fromisoformat(third)][1] == {}
    code, lines = run(capsys, "--db", db, "oura", "--part", "development")
    assert code == 0 and not [x for x in lines if x["statistic"] == "error"]


def test_an_opening_recorded_by_another_run_meanwhile_is_refused(tmp_path):
    ledger = tmp_path / "ledger.json"
    parts = {"development": [date(2026, 1, 1)], "h1": [date(2026, 2, 1)], "h2": [date(2026, 3, 1)]}
    *_, first = sa.open_part(ledger, "h1", parts, "own-1", "0" * 64)
    *_, second = sa.open_part(ledger, "h1", parts, "own-1", "0" * 64)
    first()
    body = ledger.read_bytes()
    with pytest.raises(sa.LedgerRefused):
        second()
    assert ledger.read_bytes() == body


def test_the_ledger_never_lies_inside_the_repository(tmp_path, capsys, monkeypatch):
    db = make_db(tmp_path / "db.sqlite")
    monkeypatch.chdir(REPO_ROOT)
    for ledger in ("own-ledger.json", "backend/own-ledger.json", REPO_ROOT / "own-ledger.json"):
        code, lines = run(capsys, "--db", db, "oura", "--part", "h1", "--ledger", ledger)
        assert (code, [x["value"] for x in lines]) == (1, ["LedgerInRepo"])
    assert not (REPO_ROOT / "own-ledger.json").exists() and not (REPO_ROOT / "backend/own-ledger.json").exists()
    with pytest.raises(sa.LedgerInRepo):    # a ledger outside whose .tmp would land inside: impossible, but checked
        sa.check_ledger_path(REPO_ROOT / "x" / ".." / "own-ledger.json")


def test_the_default_ledger_is_in_the_home_directory(tmp_path, capsys, monkeypatch):
    home = tmp_path / "home"
    home.mkdir()
    monkeypatch.setenv("HOME", str(home))
    assert sa.default_ledger() == home / "own-scores-ledger.json"
    code, lines = run(capsys, "--db", make_db(tmp_path / "db.sqlite"), "oura", "--part", "h1")
    assert code == 0 and (home / "own-scores-ledger.json").exists()
    assert os.stat(home / "own-scores-ledger.json").st_mode & 0o777 == 0o600


def test_read_only_is_set_before_the_scores_load(tmp_path, capsys, monkeypatch):
    monkeypatch.setattr(paths, "READ_ONLY", False)
    seen = []

    def factory():
        seen.append(paths.READ_ONLY)
        return FakeScores()

    monkeypatch.setattr(sa, "SCORES_FACTORY", factory)
    assert run(capsys, "--db", make_db(tmp_path / "db.sqlite"), "oura", "--part", "development")[0] == 0
    assert seen == [True]


def test_the_scripts_create_nothing_in_a_fresh_data_dir(tmp_path):
    fresh = tmp_path / "fresh"
    env = {**os.environ, "CRACKED_OURA_DATA_DIR": str(fresh)}
    for argv in (["score_agreement", "oura", "--part", "development"], ["score_agreement", "ring", "--candidate",
                 "own-sw-1"], ["export_anchor_check", str(tmp_path / "missing.zip")], ["own_scores_count"]):
        done = subprocess.run([sys.executable, "-m", f"backend.src.devtools.{argv[0]}", *argv[1:]], cwd=REPO_ROOT,
                              env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=120)
        assert (done.returncode, done.stderr) == (1, ""), argv
        assert "FileNotFoundError" in done.stdout
        assert not fresh.exists(), argv


def test_gates_are_decided_on_unrounded_values():
    assert (sa.v3_gate(-0.55), sa.v3_gate(0.55), sa.v3_gate(-0.5), sa.v3_gate(0.5)) == ("fail",) * 2 + ("pass",) * 2
    seen = []
    days = [date(2025, 1, 1) + timedelta(days=i) for i in range(25)]
    ours = {d: float(i) + (i % 3) * 0.37 for i, d in enumerate(days)}
    theirs = {d: float(i) for i, d in enumerate(days)}
    sa._agreement("V1", "sleep", "score", ours, theirs, ("r",), {"r": lambda v: seen.append(v) or True})
    printed = [json.loads(line)["value"] for line in sa._OUT if json.loads(line)["statistic"] == "r"]
    sa._OUT.clear()
    assert seen and seen[0] != printed[0] and printed[0] == round(seen[0], 2)


def test_the_closed_sets():
    assert sa.SECTIONS == {"V1", "V2", "V3", "V4", "meta", "anchors"}
    assert sa.METRICS == {None, "score", "total_sleep", "efficiency", "latency", "restfulness", "timing",
                          "resting_heart_rate", "hrv_balance", "body_temperature", "early_hrv", "recovery_index",
                          "sleep_balance", "previous_night", "tst", "waso", "moving_share", "lowest_hr", "ln_rmssd",
                          "early_ln_rmssd", "skin_plateau", "sleep_heart_rate", "sleep_hrv", "activity_met",
                          "meet_daily_targets", "move_every_hour", "stay_active"}
    assert sa.COMPONENTS == {None, "sleep", "readiness", "activity", "stages", "oura_era", "ring_era",
                             "items-motion-1", "own-sw-1"}
    for section in sorted(sa.SECTIONS):
        sa.emit({"section": section, "component": None, "metric": None, "statistic": "error", "value": "X",
                 "n_bin": None})
    with pytest.raises(ValueError):
        sa.emit({"section": "V5", "component": None, "metric": None, "statistic": "error", "value": "X",
                 "n_bin": None})
    with pytest.raises(ValueError):  # M10: a metric outside the set, on a line without a number grid
        sa.emit({"section": "V1", "component": "sleep", "metric": "steps", "statistic": "gate", "value": "pass",
                 "n_bin": "20-39"})
    sa._OUT.clear()


def test_warnings_are_errors(capsys):
    import warnings

    def work(argv):
        warnings.warn("2026-11-03")

    assert sa.wrapped(work, []) == 1
    out, err = capsys.readouterr()
    assert err == "" and json.loads(out)["value"] == "UserWarning"
