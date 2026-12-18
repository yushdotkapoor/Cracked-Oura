"""
WP-OS4, D6: the export anchor check (backend/src/devtools/export_anchor_check.py) on small zips, and the importer
following the export's own series start.
"""

import json
import subprocess
import sys
import zipfile
from datetime import datetime
from pathlib import Path

import pytest

from backend.src.devtools import export_anchor_check as ac
from backend.src.ingestion.base import IngestionBase
from backend.src.ingestion.processors.activity import ActivityProcessor

REPO_ROOT = Path(__file__).resolve().parents[2]


def _cell(stamp):
    return '"' + json.dumps({"interval": 300.0, "items": [50, 51], "timestamp": stamp}).replace('"', '""') + '"'


def make_zip(path: Path, sleep: list, activity: list, sleep_name="sleepmodel.csv") -> Path:
    """sleep: (bedtime_start, hr timestamp, hrv timestamp); activity: (day, met timestamp)."""
    sleep_csv = ["id;day;bedtime_start;heart_rate;hrv"]
    sleep_csv += [f"s{i};2026-01-02;{bed};{_cell(hr) if hr else ''};{_cell(hrv) if hrv else ''}"
                  for i, (bed, hr, hrv) in enumerate(sleep)]
    activity_csv = ["id;day;class_5_min;met"]
    activity_csv += [f"a{i};{day};1111;{_cell(met) if met else ''}" for i, (day, met) in enumerate(activity)]
    with zipfile.ZipFile(path, "w") as z:
        z.writestr(f"oura_export/{sleep_name}", "\n".join(sleep_csv) + "\n")
        z.writestr("oura_export/dailyactivity.csv", "\n".join(activity_csv) + "\n")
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


@pytest.mark.parametrize("sleep, activity, expected", [
    ([(BED, BED, BED)], [("2026-01-02", "2026-01-02T00:00:00-05:00")], ("yes", "yes", "yes")),
    # The same instants in other spellings.
    ([(BED, "2026-01-01T23:15:00.000+02:00", "2026-01-01T21:15:00Z"), (BED, "2026-01-01T23:15:00+0200", BED)],
     [("2026-01-02", "2026-01-02T00:00:00.000+01:00")], ("yes", "yes", "yes")),
    # Series that start elsewhere: 5 minutes later; Oura's day at 04:00; midnight of another day.
    ([(BED, BED, "2026-01-01T23:20:00+02:00")], [("2026-01-02", "2026-01-02T04:00:00-05:00")],
     ("yes", "no", "no")),
    ([(BED, BED, BED)], [("2026-01-02", "2026-01-02T00:00:00-05:00"), ("2026-01-03", "2026-01-02T00:00:00-05:00")],
     ("yes", "yes", "no")),
    # A naive vs an aware time: n/a, never a false "no". No rows: n/a.
    ([(BED, "2026-01-01T23:15:00", BED)], [], ("n/a", "yes", "n/a")),
    ([(BED, None, None)], [("2026-01-02", None)], ("n/a", "n/a", "n/a")),
])
def test_yes_no_and_n_a(tmp_path, capsys, sleep, activity, expected):
    code, lines = run(capsys, make_zip(tmp_path / "export.zip", sleep, activity))
    assert code == 0
    assert verdicts(lines) == dict(zip(("sleep_heart_rate", "sleep_hrv", "activity_met"), expected))


def test_numbered_parts_are_read(tmp_path, capsys):
    path = make_zip(tmp_path / "export.zip", [(BED, "2026-01-01T23:20:00+02:00", BED)], [],
                    sleep_name="sleepmodel_0.csv")
    assert verdicts(run(capsys, path)[1])["sleep_heart_rate"] == "no"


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
