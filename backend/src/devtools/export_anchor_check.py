"""
WP-OS4, D6: where do the Oura export's sample series start? The owner runs it on their export zip; it reads only
the zip, never the database, and prints only yes / no / n/a through score_agreement.emit().

    backend/venv/bin/python -m backend.src.devtools.export_anchor_check PATH/TO/export.zip

- sleep_heart_rate, sleep_hrv: every sleepmodel row's heart_rate / hrv `timestamp` is the same instant as its
  `bedtime_start` (the importer stamps sample k at bedtime_start + 5k min, ingestion/base.py
  _parse_sequence_to_timestamped_list).
- activity_met: every dailyactivity row's `met` timestamp is 00:00:00 wall time at its own offset, on the row's
  day (the importer anchors met and class_5_min at local midnight, processors/activity.py).
Instants are compared parsed (datetime.fromisoformat), not as strings. A check with one side naive and the other
aware prints n/a, as does a check with no rows. An unparsable timestamp raises; on any error only the exception's
class name is printed (BadZipFile for a corrupt zip), and the exit code is 1.
"""

from __future__ import annotations

import csv
import io
import json
import re
import sys
import zipfile
from datetime import date, datetime, time
from typing import Iterator, Optional

from backend.src.devtools.score_agreement import _Parser, _line, wrapped

_PART = re.compile(r"(?:^|/)({})(?:_\d+)?\.csv$")


def _rows(z: zipfile.ZipFile, base: str) -> Iterator[dict]:
    """The rows of every part of `base` (sleepmodel.csv, sleepmodel_0.csv, ...) in the zip."""
    pattern = re.compile(_PART.pattern.format(re.escape(base)))
    for name in sorted(n for n in z.namelist() if pattern.search(n)):
        yield from csv.DictReader(io.StringIO(z.read(name).decode("utf-8")), delimiter=";")


def _series_start(cell: Optional[str]) -> Optional[datetime]:
    if not cell:
        return None
    stamp = json.loads(cell).get("timestamp")
    return datetime.fromisoformat(stamp) if stamp else None


def _verdict(results: list) -> str:
    """yes if every comparison holds, n/a if none ran or one mixed a naive and an aware time, else no."""
    if not results or "n/a" in results:
        return "n/a"
    return "yes" if all(r == "yes" for r in results) else "no"


def _same_instant(a: datetime, b: datetime) -> str:
    if (a.tzinfo is None) != (b.tzinfo is None):
        return "n/a"  # a naive and an aware datetime never compare equal
    return "yes" if a == b else "no"


def check(path: str) -> dict:
    with zipfile.ZipFile(path) as z:
        sleep = {"sleep_heart_rate": [], "sleep_hrv": []}
        for row in _rows(z, "sleepmodel"):
            for metric, column in (("sleep_heart_rate", "heart_rate"), ("sleep_hrv", "hrv")):
                start = _series_start(row.get(column))
                if start is not None:
                    sleep[metric].append(_same_instant(start, datetime.fromisoformat(row["bedtime_start"])))
        met = []
        for row in _rows(z, "dailyactivity"):
            start = _series_start(row.get("met"))
            if start is not None:
                midnight = start.time() == time(0) and start.date() == date.fromisoformat(row["day"])
                met.append("yes" if midnight else "no")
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
