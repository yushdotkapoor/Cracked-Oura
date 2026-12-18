"""
WP-OS4, D6: the export anchor check (backend/src/devtools/export_anchor_check.py) and the importer following the
export's own series start. The check must answer exactly the importer's question: "yes" means importing this
export now gives the same rows as the importer before the fix; "no" means it does not. Synthetic exports only.
"""

import json
import re
import sqlite3
import subprocess
import sys
import zipfile
from datetime import date, datetime
from pathlib import Path
from zoneinfo import ZoneInfo

import pandas as pd
import pytest

from conftest import _empty_data_tables

from backend.src.devtools import export_anchor_check as ac
from backend.src.devtools.synthetic_export import generate
from backend.src.ingestion.base import IngestionBase
from backend.src.ingestion.processors.activity import ActivityProcessor

REPO_ROOT = Path(__file__).resolve().parents[2]
METRICS = ("sleep_heart_rate", "sleep_hrv", "activity_met")


def _cell(stamp):
    return '"' + json.dumps({"interval": 300.0, "items": [50, 51], "timestamp": stamp}).replace('"', '""') + '"'


def make_zip(path: Path, sleep: list, activity: list, zone="Etc/GMT-2", folder="oura_export",
             names=("sleepmodel.csv", "dailyactivity.csv", "timezone.csv")) -> Path:
    """sleep: (bedtime_start, hr timestamp, hrv timestamp); activity: (day, met timestamp); one zone for all."""
    sleep_csv = ["id;day;bedtime_start;heart_rate;hrv"]
    sleep_csv += [f"s{i};2026-01-02;{bed};{_cell(hr) if hr else ''};{_cell(hrv) if hrv else ''}"
                  for i, (bed, hr, hrv) in enumerate(sleep)]
    activity_csv = ["id;day;class_5_min;met"]
    activity_csv += [f"a{i};{day};1111;{_cell(met) if met else ''}" for i, (day, met) in enumerate(activity)]
    zone_csv = ["timestamp;identifier;offset", f"2025-01-01T00:00:00+00:00;{zone};0"]
    with zipfile.ZipFile(path, "w") as z:
        for name, lines in zip(names, (sleep_csv, activity_csv, zone_csv)):
            z.writestr(f"{folder}/{name}", "\n".join(lines) + "\n")
    return path


def run(capsys, *argv):
    code = ac.main([str(a) for a in argv])
    out, err = capsys.readouterr()
    assert err == ""
    return code, [json.loads(line) for line in out.splitlines()]


def verdicts(lines):
    assert all(x["section"] == "anchors" and x["statistic"] == "match" for x in lines)
    return {x["metric"]: x["value"] for x in lines}


BED = "2026-01-01T23:15:00+02:00"
MIDNIGHT = "2026-01-02T00:00:00+02:00"


@pytest.mark.parametrize("sleep, activity, expected", [
    ([(BED, BED, BED)], [("2026-01-02", MIDNIGHT)], ("yes", "yes", "yes")),
    # The same instants in other spellings, +01:00 included.
    ([(BED, "2026-01-01T23:15:00.000+02:00", "2026-01-01T21:15:00Z"), (BED, "2026-01-01T22:15:00+01:00", BED)],
     [("2026-01-02", "2026-01-01T23:00:00.000+01:00")], ("yes", "yes", "yes")),
    # Series that start elsewhere: 5 minutes later; Oura's day at 04:00; midnight of another day.
    ([(BED, BED, "2026-01-01T23:20:00+02:00")], [("2026-01-02", "2026-01-02T04:00:00+02:00")],
     ("yes", "no", "no")),
    ([(BED, BED, BED)], [("2026-01-02", MIDNIGHT), ("2026-01-03", MIDNIGHT)], ("yes", "yes", "no")),
    # A naive series start is kept as wall time, as the importer keeps it: the same wall time is a yes.
    ([(BED, "2026-01-01T23:15:00", "2026-01-01T23:20:00")], [], ("yes", "no", "n/a")),
    ([(BED, None, None)], [("2026-01-02", None)], ("n/a", "n/a", "n/a")),
])
def test_yes_no_and_n_a(tmp_path, capsys, sleep, activity, expected):
    code, lines = run(capsys, make_zip(tmp_path / "export.zip", sleep, activity))
    assert code == 0
    assert verdicts(lines) == dict(zip(METRICS, expected))


def test_the_zone_map_converts_the_series_start(tmp_path):
    """The reviewer's case: met at local midnight with a DST offset, the zone map a fixed UTC-5. The importer
    moves met to 23:00 the day before, so this is a "no" (mutant M31 compared the offset's own wall time)."""
    activity = [("2026-07-02", "2026-07-02T00:00:00-04:00")]
    assert ac.check(make_zip(tmp_path / "a.zip", [], activity, zone="Etc/GMT+5"))["activity_met"] == "no"
    assert ac.check(make_zip(tmp_path / "b.zip", [], activity, zone="America/New_York"))["activity_met"] == "yes"


def test_numbered_parts_are_read(tmp_path, capsys):
    path = make_zip(tmp_path / "export.zip", [(BED, "2026-01-01T23:20:00+02:00", BED)], [],
                    names=("sleepmodel_0.csv", "dailyactivity.csv", "timezone.csv"))
    assert verdicts(run(capsys, path)[1])["sleep_heart_rate"] == "no"


def test_nested_and_upper_case_members_are_read(tmp_path, capsys):
    path = make_zip(tmp_path / "export.zip", [(BED, BED, "2026-01-01T23:20:00+02:00")], [("2026-01-02", MIDNIGHT)],
                    folder="My Export/inner", names=("SleepModel.csv", "DAILYACTIVITY.CSV", "Timezone.csv"))
    assert verdicts(run(capsys, path)[1]) == {"sleep_heart_rate": "yes", "sleep_hrv": "no", "activity_met": "yes"}


def test_a_forced_error_prints_only_its_class_name(tmp_path, monkeypatch):
    done = subprocess.run([sys.executable, "-c", (
        "import sys\n"
        "from backend.src.devtools import export_anchor_check as ac\n"
        "def boom(path):\n    raise ValueError('2026-11-03')\n"
        "ac.check = boom\n"
        "sys.exit(ac.main(['x.zip']))\n")], cwd=REPO_ROOT, capture_output=True, text=True, stdin=subprocess.DEVNULL)
    assert (done.returncode, done.stderr) == (1, "")
    assert done.stdout.splitlines() == [json.dumps({"section": "meta", "component": None, "metric": None,
                                                    "statistic": "error", "value": "ValueError", "n_bin": None})]


def test_a_corrupt_zip_prints_only_bad_zip_file(tmp_path):
    bad = tmp_path / "export.zip"
    bad.write_bytes(b"PK\x03\x04 2026-11-03 not a zip")
    done = subprocess.run([sys.executable, "-m", "backend.src.devtools.export_anchor_check", str(bad)],
                          cwd=REPO_ROOT, capture_output=True, text=True, stdin=subprocess.DEVNULL)
    assert (done.returncode, done.stderr) == (1, "")
    assert [json.loads(line)["value"] for line in done.stdout.splitlines()] == ["BadZipFile"]


def test_an_unparsable_timestamp_gives_no_partial_answer(tmp_path, capsys):
    path = make_zip(tmp_path / "export.zip", [(BED, BED, BED)], [("2026-01-02", "yesterday")])
    code, lines = run(capsys, path)
    assert code == 1 and [x["value"] for x in lines] == ["ValueError"]


# --- The importer follows the export's own series start (the fix a "no" asks for) ---

def test_sleep_series_start_at_their_own_timestamp():
    base = IngestionBase(None)
    bedtime = datetime(2026, 1, 1, 23, 15)
    cell = json.dumps({"interval": 300.0, "items": [50, 51], "timestamp": "2026-01-01T23:20:00"})
    stamps = [p["timestamp"] for p in base._parse_sequence_to_timestamped_list(cell, bedtime, 300)]
    assert stamps == ["2026-01-01T23:20:00", "2026-01-01T23:25:00"]
    # Without a timestamp of its own, a series still starts at the caller's time.
    assert base._parse_sequence_to_timestamped_list("4422", bedtime, 300)[0]["timestamp"] == "2026-01-01T23:15:00"


def test_activity_series_start_at_the_met_timestamp(monkeypatch):
    import pandas as pd

    saved = []
    processor = ActivityProcessor(None)
    monkeypatch.setattr(processor, "_upsert", lambda model, records, keys: saved.extend(records))
    met = json.dumps({"interval": 60.0, "items": [1.0, 1.1], "timestamp": "2026-01-02T04:00:00"})
    processor.process_activity(pd.DataFrame([{"id": "a", "day": "2026-01-02", "class_5_min": "12", "met": met},
                                             {"id": "b", "day": "2026-01-03", "class_5_min": "12", "met": None}]))
    first, second = saved
    assert [p["timestamp"] for p in first.met] == ["2026-01-02T04:00:00", "2026-01-02T04:01:00"]
    assert [p["timestamp"] for p in first.class_5_min] == ["2026-01-02T04:00:00", "2026-01-02T04:05:00"]
    assert second.met is None and second.class_5_min[0]["timestamp"] == "2026-01-03T00:00:00"


# --- "yes" imports identically to the importer before the fix ---

_STAMP = re.compile(r'""timestamp"": ""([^"]+)""')
END = date(2026, 7, 20)  # summer: the New York zone is at -04:00


def _old_rule(original):
    """The importer before the fix: every series stamped from the caller's start, its own timestamp ignored."""
    def old(self, val, start_time, interval_seconds):
        out = original(self, val, start_time, interval_seconds)
        for i, item in enumerate(out or []):
            item["timestamp"] = (start_time + pd.Timedelta(seconds=i * interval_seconds)).isoformat()
        return out
    return old


def _scenario(name: str) -> dict:
    files = generate(days=30, end=END, seed=7)
    if name == "spelling":       # every series start as the same instant at +01:00
        for key in ("sleepmodel.csv", "dailyactivity.csv"):
            files[key] = _STAMP.sub(lambda m: '""timestamp"": ""%s""' % datetime.fromisoformat(m.group(1)).astimezone(
                ZoneInfo("Etc/GMT-1")).isoformat(), files[key])
    elif name == "dst_agrees":   # a New York zone map, met at New York midnight (-04:00 in July)
        files["timezone.csv"] = files["timezone.csv"].replace("Etc/GMT+5", "America/New_York")
        files["dailyactivity.csv"] = files["dailyactivity.csv"].replace("T00:00:00.000-05:00", "T00:00:00.000-04:00")
    elif name == "counter_example":  # the same met stamps with the fixed UTC-5 zone map
        files["dailyactivity.csv"] = files["dailyactivity.csv"].replace("T00:00:00.000-05:00", "T00:00:00.000-04:00")
    elif name == "no_timestamp":
        for key in ("sleepmodel.csv", "dailyactivity.csv"):
            files[key] = re.sub(r', ""timestamp"": ""[^"]+""', "", files[key])
    return files


def _write(files: dict, path: Path) -> Path:
    with zipfile.ZipFile(path, "w") as z:
        for name, text in files.items():
            z.writestr(f"oura_export/{name}", text)
    return path


def _import_rows(path: Path) -> dict:
    from backend.src.database import DB_PATH
    from backend.src.sync import ingest_export

    _empty_data_tables()
    ingest_export(str(path), keep_on_failure=False)
    conn = sqlite3.connect(DB_PATH)
    try:
        return {t: conn.execute(f"SELECT * FROM {t} ORDER BY id").fetchall()
                for t in ("sleep_session", "activity", "sleep", "readiness")}
    finally:
        conn.close()


@pytest.mark.parametrize("name, expected", [
    ("as_is", ("yes", "yes", "yes")),
    ("spelling", ("yes", "yes", "yes")),
    ("dst_agrees", ("yes", "yes", "yes")),
    ("no_timestamp", ("yes", "yes", "yes")),     # stamped from the start, as before the fix
    ("counter_example", ("yes", "yes", "no")),
])
def test_a_yes_export_imports_as_before_the_fix(app, tmp_path, monkeypatch, name, expected):
    path = _write(_scenario(name), tmp_path / "export.zip")
    assert ac.check(str(path)) == dict(zip(METRICS, expected))
    try:
        now = _import_rows(path)
        monkeypatch.setattr(IngestionBase, "_parse_sequence_to_timestamped_list",
                            _old_rule(IngestionBase._parse_sequence_to_timestamped_list))
        before = _import_rows(path)
    finally:
        _empty_data_tables()
    assert all(now[t] for t in now)
    assert (now == before) == ("no" not in expected)
    if name == "counter_example":   # only activity changes; on every row
        assert {t for t in now if now[t] != before[t]} == {"activity"}
        assert all(a != b for a, b in zip(now["activity"], before["activity"]))
