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
from datetime import date, timedelta
from pathlib import Path

import numpy as np
import pytest
from sqlalchemy import create_engine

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


def test_without_the_scores_package_it_stops_with_a_class_name(tmp_path, capsys, monkeypatch):
    monkeypatch.setattr(sa, "SCORES_FACTORY", sa.load_scores)
    code, lines = run(capsys, "--db", make_db(tmp_path / "db.sqlite"), "oura", "--part", "development")
    assert (code, lines[0]["value"]) == (1, "ModuleNotFoundError")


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

def test_ledger_openings(tmp_path, capsys):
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

    code, missing = run(capsys, "--db", db, "oura", "--part", "h2")
    assert (code, missing[0]["value"]) == (1, "ArgumentError")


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
