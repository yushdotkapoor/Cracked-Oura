"""
WP-OS4, D6: does the importer's own-series-start fix change this export's import? The owner runs it on their
export zip; it reads only the zip (its CSVs go to a temporary folder, as the importer's do), never the database,
and prints only yes / no / n/a through score_agreement.emit().

    backend/venv/bin/python -m backend.src.devtools.export_anchor_check PATH/TO/export.zip

It runs the importer's own code on the export: the same CSV members (ingestion/manager.py: lower-cased names,
numbered parts, the folder holding the most known files), the same reader, the export's own time zone map, and
the same parsing of each row's start. For each series it compares the first stamp the importer writes now (from
the series' own `timestamp`, through the zone map) with the one the importer wrote before the fix:
- sleep_heart_rate, sleep_hrv: every sleepmodel row's heart_rate / hrv against its parsed `bedtime_start`;
- activity_met: every dailyactivity row's `met` against local midnight of its day (class_5_min follows met).
"yes" means re-importing changes nothing; "no" means the fix applies: re-import. A check with no series prints
n/a. A series `timestamp` the importer cannot parse raises; on any error only the exception's class name is
printed (BadZipFile for a corrupt zip), and the exit code is 1.
"""

from __future__ import annotations

import json
import logging
import sys
import tempfile
import zipfile
from datetime import datetime
from typing import Optional

from backend.src.devtools.score_agreement import _Parser, _line, wrapped


def _verdict(results: list) -> str:
    """yes if every comparison holds, n/a if none ran, else no."""
    if not results:
        return "n/a"
    return "yes" if all(r == "yes" for r in results) else "no"


def _anchor(cell) -> Optional[str]:
    """The series' own `timestamp`, read the way the importer reads a JSON cell, or None."""
    if isinstance(cell, dict):
        return cell.get("timestamp")
    if not isinstance(cell, str):
        return None
    text = cell.strip().replace('""', '"')
    if text.startswith('"') and text.endswith('"'):
        text = text[1:-1]
    try:
        data = json.loads(text)
    except json.JSONDecodeError:
        return None
    return data.get("timestamp") if isinstance(data, dict) and "items" in data else None


def _compare(base, cell, start: datetime, interval_s: int) -> Optional[str]:
    """yes / no: the importer's first stamp now vs before the fix (the caller's start); None without a series."""
    import pandas as pd

    stamped = base._parse_sequence_to_timestamped_list(cell, start, interval_s)
    if not stamped:
        return None
    anchor = _anchor(cell)
    if anchor and base._parse_datetime(anchor) is None:
        raise ValueError  # the importer would silently fall back; never answer for a series it cannot read
    return "yes" if stamped[0]["timestamp"] == (start + pd.Timedelta(seconds=0)).isoformat() else "no"


def check(path: str) -> dict:
    """The three verdicts; the importer's modules log to stderr (base.py basicConfig), so logging is off here."""
    logging.disable(logging.CRITICAL)
    try:
        return _check(path)
    finally:
        logging.disable(logging.NOTSET)


def _check(path: str) -> dict:
    import pandas as pd

    from backend.src.ingestion.base import IngestionBase
    from backend.src.ingestion.manager import OuraParser, _known_export_files
    from backend.src.ingestion.timezones import TimezoneMap

    with zipfile.ZipFile(path):
        pass  # a corrupt zip raises BadZipFile here (the importer re-raises it as InvalidExportError)
    sleep: dict = {"sleep_heart_rate": [], "sleep_hrv": []}
    met: list = []
    with tempfile.TemporaryDirectory(prefix="anchor-check-") as tmp:
        OuraParser._extract_csvs(path, tmp)
        target = OuraParser._find_export_dir(tmp)
        files = _known_export_files(target) if target else {}
        base = IngestionBase(None)

        def read(name: str):
            frames = [df for df in (base._read_csv_robust(p) for p in files.get(name, [])) if df is not None]
            return None if not frames else frames[0] if len(frames) == 1 else pd.concat(frames, ignore_index=True)

        base.tz = TimezoneMap.from_frame(read("timezone.csv"))
        sessions = read("sleepmodel.csv")
        for _, row in (sessions.iterrows() if sessions is not None else ()):
            if pd.isna(row.get("day")):  # as SleepProcessor.process_sleep_session
                continue
            start = base._parse_datetime(row.get("bedtime_start"))
            if not start:
                day = base._parse_date(row.get("day"))
                start = datetime.combine(day, datetime.min.time()) if day else None
            if not start:
                continue
            for metric, column in (("sleep_heart_rate", "heart_rate"), ("sleep_hrv", "hrv")):
                result = _compare(base, row.get(column), start, 300)
                if result is not None:
                    sleep[metric].append(result)
        activity = read("dailyactivity.csv")
        if activity is not None and "day" in activity.columns:
            activity = activity.drop_duplicates(subset=["day"], keep="last")
        for _, row in (activity.iterrows() if activity is not None else ()):
            day = base._parse_date(row.get("day"))  # as ActivityProcessor.process_activity
            if not day and row.get("timestamp"):
                stamp = base._parse_datetime(row.get("timestamp"))
                day = stamp.date() if stamp else None
            if not day:
                continue
            result = _compare(base, row.get("met"), datetime.combine(day, datetime.min.time()), 60)
            if result is not None:
                met.append(result)
    return {"sleep_heart_rate": _verdict(sleep["sleep_heart_rate"]), "sleep_hrv": _verdict(sleep["sleep_hrv"]),
            "activity_met": _verdict(met)}


def _work(argv: list) -> None:
    parser = _Parser(add_help=False)
    parser.add_argument("export")
    result = check(parser.parse_args(argv).export)
    for metric, value in result.items():
        _line("anchors", None, metric, "match", value)


def main(argv: Optional[list] = None) -> int:
    return wrapped(_work, argv)


if __name__ == "__main__":
    sys.exit(main())
