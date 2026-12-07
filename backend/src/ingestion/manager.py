import json
import logging
import os
import re
import tempfile
import zipfile
from contextlib import contextmanager
from datetime import datetime
from pathlib import Path
from typing import Dict, FrozenSet, Iterable, List, Optional, Tuple

import pandas as pd
from sqlalchemy.orm import Session
from .base import IngestionBase
from .processors.sleep import SleepProcessor
from .processors.activity import ActivityProcessor
from .processors.readiness import ReadinessProcessor
from .processors.common import CommonProcessor
from .timezones import TimezoneMap

logger = logging.getLogger("OuraParser")

# Columns of each known export file that end up in the database. Everything else is listed as
# "unused" in the import report, so new data in the user's export is easy to spot.
USED_COLUMNS: Dict[str, FrozenSet[str]] = {
    "dailysleep.csv": frozenset({"id", "day", "score", "contributors"}),
    "sleeptime.csv": frozenset({"day", "optimal_bedtime", "recommendation", "status"}),
    "dailyspo2.csv": frozenset({"day", "spo2_percentage", "breathing_disturbance_index"}),
    "dailyreadiness.csv": frozenset({
        "id", "day", "score", "temperature_deviation", "temperature_trend_deviation", "contributors"}),
    "dailystress.csv": frozenset({"day", "stress_high", "recovery_high", "day_summary"}),
    "dailyactivity.csv": frozenset({
        "id", "day", "timestamp", "score", "steps", "total_calories", "active_calories", "average_met_minutes",
        "equivalent_walking_distance", "contributors", "class_5_min", "met", "high_activity_met_minutes",
        "high_activity_time", "inactivity_alerts", "low_activity_met_minutes", "low_activity_time",
        "medium_activity_met_minutes", "medium_activity_time", "meters_to_target", "non_wear_time",
        "resting_time", "sedentary_met_minutes", "sedentary_time", "target_calories", "target_meters"}),
    "dailyresilience.csv": frozenset({"id", "day", "level", "contributors"}),
    "daytimestress.csv": frozenset({"timestamp", "stress_value", "recovery_value"}),
    "sleepmodel.csv": frozenset({
        "id", "day", "bedtime_start", "bedtime_end", "type", "efficiency", "latency", "total_sleep_duration",
        "deep_sleep_duration", "rem_sleep_duration", "light_sleep_duration", "awake_time", "average_heart_rate",
        "average_hrv", "sleep_phase_5_min", "sleep_phase_30_sec", "movement_30_sec", "average_breath",
        "lowest_heart_rate", "low_battery_alert", "period", "restless_periods", "sleep_algorithm_version",
        "sleep_score_delta", "time_in_bed", "heart_rate", "hrv", "readiness", "readiness_score_delta"}),
    "workout.csv": frozenset({
        "id", "day", "start_datetime", "end_datetime", "activity", "calories", "distance", "intensity", "label",
        "source"}),
    "session.csv": frozenset({"id", "day", "start_datetime", "end_datetime", "type", "mood"}),
    "heartrate.csv": frozenset({"timestamp", "bpm", "source"}),
    "temperature.csv": frozenset({"timestamp", "skin_temp"}),
    "ringconfiguration.csv": frozenset({"id", "firmware_version", "size", "color", "hardware_type"}),
    "enhancedtag.csv": frozenset({"id", "start_time", "end_time", "tag_type_code", "comment"}),
    "dailycardiovascularage.csv": frozenset({"id", "day", "vascular_age"}),
    "ringbatterylevel.csv": frozenset({"timestamp", "level", "charging", "in_charger"}),
    # Time zone changes: used to convert every timestamp to local wall-clock time (see timezones.py).
    "timezone.csv": frozenset({"timestamp", "identifier", "offset"}),
}

# Columns we skip on purpose because they hold nothing new (a merged file's own record id, a
# daily file's midnight timestamp, tag dates derived from start/end time). Not reported as unused.
REDUNDANT_COLUMNS: Dict[str, FrozenSet[str]] = {
    "sleeptime.csv": frozenset({"id"}),
    "dailyspo2.csv": frozenset({"id"}),
    "dailystress.csv": frozenset({"id"}),
    "dailysleep.csv": frozenset({"timestamp"}),
    "dailyreadiness.csv": frozenset({"timestamp"}),
    "enhancedtag.csv": frozenset({"start_day", "end_day"}),
}

# CSV files the parser understands (see parse_directory).
KNOWN_EXPORT_FILES = frozenset(USED_COLUMNS)

# Refuse archives whose CSVs would expand beyond this (zip-bomb guard).
MAX_EXTRACTED_BYTES = 32 * 1024 ** 3

IMPORT_REPORT_FILENAME = "last_import_report.json"
IMPORT_STATUSES = ("imported", "unknown", "empty", "failed")

# What a column name looks like. A first line with any other cell is taken for data (a file
# without a header) and its columns are reported by position, so the report never carries a value.
_COLUMN_NAME = re.compile(r"^[A-Za-z_][A-Za-z0-9_ .\-]{0,79}$")


class InvalidExportError(ValueError):
    """The file is not a readable ZIP archive or does not contain an Oura data export."""


class ExportImportError(RuntimeError):
    """Some files of the export could not be imported (the others were). Names only, no values."""


def import_report_path() -> Path:
    """<data dir>/last_import_report.json"""
    from backend.src.paths import get_user_data_dir  # late: the data dir is resolved when needed

    return Path(get_user_data_dir()) / IMPORT_REPORT_FILENAME


# Oura splits big files into numbered parts: heartrate_0.csv, heartrate_1.csv, ...
_PART_FILE = re.compile(r"^(?P<base>.+)_(?P<n>\d+)\.csv$")


def _export_key(fname: str) -> Optional[str]:
    """The known export file (lower case) a file name is, or is a numbered part of; else None."""
    name = fname.lower()
    if name in KNOWN_EXPORT_FILES:
        return name
    match = _PART_FILE.match(name)
    if match and f"{match.group('base')}.csv" in KNOWN_EXPORT_FILES:
        return f"{match.group('base')}.csv"
    return None


def _part_order(fname: str) -> Tuple[int, int]:
    """Sort key: the unnumbered file first, then parts by number."""
    match = _PART_FILE.match(fname.lower())
    return (1, int(match.group("n"))) if match else (0, 0)


def _known_export_files(dir_path: str) -> Dict[str, List[str]]:
    """
    Known export file name (lower case) -> the paths in `dir_path` holding it: the file itself
    and/or its numbered parts, matching names case-insensitively. When two names differ only in
    case, the lower-case one is used.
    """
    chosen: Dict[str, Tuple[str, str]] = {}  # lower-case file name -> (key, actual file name)
    for fname in sorted(os.listdir(dir_path)):
        key = _export_key(fname)
        if key is None or not os.path.isfile(os.path.join(dir_path, fname)):
            continue
        lower = fname.lower()
        if lower not in chosen or fname == lower:
            chosen[lower] = (key, fname)
    found: Dict[str, List[str]] = {}
    for key, fname in sorted(chosen.values(), key=lambda kf: (kf[0], _part_order(kf[1]), kf[1])):
        found.setdefault(key, []).append(os.path.join(dir_path, fname))
    return found


def _scan_csv(path: str) -> Tuple[int, List[str]]:
    """(data rows, column names) of a ';'-separated export file, without parsing its values."""
    rows = 0
    with open(path, "rb") as f:
        header = f.readline().decode("utf-8", errors="replace").strip().lstrip("\ufeff")
        for line in f:
            if line.strip():
                rows += 1
    if not header:
        return rows, []
    sep = ";" if ";" in header or "," not in header else ","
    names = [raw.strip().strip('"').strip() for raw in header.split(sep)]
    if not all(_COLUMN_NAME.match(name) for name in names):
        # Not a header (a file without one starts with data): report positions, not the cells.
        return rows + 1, [f"column_{i + 1}" for i in range(len(names))]
    return rows, names


class ImportReport:
    """
    What one import found, per file: name, data rows, status and the columns we don't import.
    Names and counts only, never values. Written to <data dir>/last_import_report.json (0600).
    """

    def __init__(self) -> None:
        self.files: List[dict] = []
        self._known: Dict[str, List[dict]] = {}  # known file name -> entries (the file and/or its parts)

    def scan(self, root: str, export_dir: Optional[str]) -> None:
        """Lists every CSV under `root`; known files directly in `export_dir` are the imported ones."""
        export_dir = os.path.normpath(export_dir) if export_dir else None
        imported = (
            {path for paths in _known_export_files(export_dir).values() for path in paths}
            if export_dir else set()
        )
        for dirpath, dirs, files in os.walk(root):
            dirs[:] = sorted(d for d in dirs if d != "__MACOSX")  # macOS resource forks, not data
            in_export = export_dir is not None and os.path.normpath(dirpath) == export_dir
            for fname in sorted(files):
                if not fname.lower().endswith(".csv") or fname.startswith("."):
                    continue
                full = os.path.join(dirpath, fname)
                inside = export_dir is not None and os.path.commonpath([export_dir, full]) == export_dir
                name = os.path.relpath(full, export_dir).replace(os.sep, "/") if inside else fname
                try:
                    rows, columns = _scan_csv(full)
                except OSError as e:
                    self.files.append({"name": name, "rows": None, "status": "failed", "unused_columns": [],
                                       "error": e.__class__.__name__})
                    continue
                key = _export_key(fname)
                known = key is not None and in_export and os.path.join(export_dir, fname) in imported
                skip = USED_COLUMNS[key] | REDUNDANT_COLUMNS.get(key, frozenset()) if known else frozenset()
                unused = [c for c in columns if c not in skip]
                if rows == 0:
                    status = "empty"
                elif known:
                    status = "imported"  # until a failure says otherwise
                else:
                    status = "unknown"
                entry = {"name": name, "rows": rows, "status": status, "unused_columns": unused}
                self.files.append(entry)
                if known:
                    self._known.setdefault(key, []).append(entry)

    def add_other_files(self, names: Iterable[str], export_prefix: Optional[str]) -> None:
        """Non-CSV files of the archive (not extracted): listed as unknown, without a row count."""
        for member in names:
            parts = [p for p in member.replace("\\", "/").split("/") if p not in ("", ".", "..")]
            if not parts or parts[0] == "__MACOSX" or parts[-1].startswith("."):
                continue
            path = "/".join(parts)
            if export_prefix and path.startswith(export_prefix + "/"):
                name = path[len(export_prefix) + 1:]
            else:
                name = parts[-1]
            self.files.append({"name": name, "rows": None, "status": "unknown", "unused_columns": []})

    def mark_failed(self, names: Iterable[str], error: BaseException) -> None:
        for key in names:
            for entry in self._known.get(key, []):
                if entry["status"] != "empty":
                    entry["status"] = "failed"
                    entry["error"] = error.__class__.__name__

    def to_dict(self) -> dict:
        return {
            "generated_at": datetime.now().strftime("%Y-%m-%dT%H:%M:%S"),
            "files": sorted(self.files, key=lambda f: (f["name"].lower(), f["name"])),
        }

    def write(self, path: Optional[Path] = None) -> Optional[Path]:
        """Atomically writes the report, readable by the owner only. Never fails the import."""
        try:
            path = Path(path) if path else import_report_path()
            tmp = path.with_name(path.name + ".tmp")
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                json.dump(self.to_dict(), f, indent=2)
            os.chmod(tmp, 0o600)
            os.replace(tmp, path)
            return path
        except OSError as e:
            logger.warning("Could not write the import report: %s", e.__class__.__name__)
            return None


class OuraParser(IngestionBase):
    def __init__(self, session: Session):
        super().__init__(session)
        self.sleep_processor = SleepProcessor(session)
        self.activity_processor = ActivityProcessor(session)
        self.readiness_processor = ReadinessProcessor(session)
        self.common_processor = CommonProcessor(session)

    def parse_zip(self, zip_path: str, work_dir: Optional[str] = None):
        """
        Extracts the export's CSVs and ingests them, handling nested folders.
        Extraction happens in a temporary folder inside `work_dir` (system temp by default).
        Writes the import report (see ImportReport) whenever the archive could be read.

        Raises InvalidExportError if the file is not a ZIP or contains no Oura CSV files, and
        ExportImportError if some files failed (the others are imported).
        """
        with tempfile.TemporaryDirectory(prefix="oura-extract-", dir=work_dir) as temp_dir:
            other_files = self._extract_csvs(zip_path, temp_dir)

            target_dir = self._find_export_dir(temp_dir)
            report = ImportReport()
            report.scan(temp_dir, target_dir)
            prefix = os.path.relpath(target_dir, temp_dir).replace(os.sep, "/") if target_dir else None
            report.add_other_files(other_files, None if prefix == "." else prefix)
            if target_dir is None:
                report.write()
                raise InvalidExportError(
                    "The ZIP file does not contain an Oura data export (no Oura CSV files found)."
                )
            logger.info("Found export data; ingesting...")
            try:
                self.parse_directory(target_dir, report=report)
            finally:
                report.write()

    @staticmethod
    def _extract_csvs(zip_path: str, dest_dir: str) -> List[str]:
        """
        Extracts only the CSV members (zipfile strips absolute paths and '..' components).
        Returns the names of the other (non-CSV) files in the archive, for the import report.
        """
        try:
            with zipfile.ZipFile(zip_path, "r") as zip_ref:
                files = [info for info in zip_ref.infolist() if not info.is_dir()]
                members = [info for info in files if info.filename.lower().endswith(".csv")]
                if sum(info.file_size for info in members) > MAX_EXTRACTED_BYTES:
                    raise InvalidExportError("The ZIP file is too large to extract.")
                for info in members:
                    zip_ref.extract(info, dest_dir)
                return [info.filename for info in files if not info.filename.lower().endswith(".csv")]
        except zipfile.BadZipFile as e:
            raise InvalidExportError("The file is not a valid ZIP archive.") from e
        except (NotImplementedError, RuntimeError) as e:
            # Unsupported compression method or an encrypted archive.
            raise InvalidExportError(f"The ZIP file cannot be read: {e}") from e

    @staticmethod
    def _find_export_dir(root_dir: str) -> Optional[str]:
        """Returns the extracted folder that holds the most known Oura CSV files, if any."""
        best_dir, best_count = None, 0
        for root, _dirs, files in os.walk(root_dir):
            count = len({_export_key(f) for f in files} - {None})
            if count > best_count:
                best_dir, best_count = root, count
        return best_dir

    def parse_directory(self, dir_path: str, report: Optional[ImportReport] = None):
        """
        Parses all supported CSV files in the directory, merging related files.
        A file that fails is marked "failed" in the import report and the others are still
        imported; ExportImportError is raised at the end. Without a `report` (not called from
        parse_zip) the report is created for this directory and written here.
        """
        own_report = report is None
        if own_report:
            report = ImportReport()
            report.scan(dir_path, dir_path)
        files = _known_export_files(dir_path)
        errors: List[Tuple[str, BaseException]] = []

        def read(name: str) -> Optional[pd.DataFrame]:
            """The file's rows, all its parts concatenated; None if the export doesn't have it."""
            frames = [df for df in (self._read_csv_robust(p) for p in files.get(name, [])) if df is not None]
            if not frames:
                return None
            return frames[0] if len(frames) == 1 else pd.concat(frames, ignore_index=True)

        @contextmanager
        def step(*names: str):
            try:
                yield
            except Exception as e:  # noqa: BLE001 - one bad file must not stop the others
                logger.exception("Importing %s failed", ", ".join(n for n in names if n in files))
                self.session.rollback()
                report.mark_failed(names, e)
                errors.append((", ".join(n for n in names if n in files), e))

        try:
            with step("timezone.csv"):
                self._set_timezones(TimezoneMap.from_frame(read("timezone.csv")))
            self._parse_known_files(files, read, step)
        finally:
            if own_report:
                report.write()

        if errors:
            summary = "; ".join(f"{names} ({e.__class__.__name__})" for names, e in errors)
            raise ExportImportError(
                f"Some export files could not be imported: {summary}. The other files were imported; "
                "see the import report."
            ) from errors[0][1]

    def _set_timezones(self, tz: TimezoneMap) -> None:
        """Every processor converts timestamps with an offset using the export's time zone history."""
        for processor in (self, self.sleep_processor, self.activity_processor, self.readiness_processor,
                          self.common_processor):
            processor.tz = tz

    def _parse_known_files(self, files: Dict[str, List[str]], read, step) -> None:
        # --- 1. Sleep Data ---
        # Merge dailysleep.csv + sleeptime.csv + dailyspo2.csv
        with step("dailysleep.csv", "sleeptime.csv", "dailyspo2.csv"):
            sleep_df = read("dailysleep.csv")
            sleeptime_df = read("sleeptime.csv")
            spo2_df = read("dailyspo2.csv")

            merged_sleep = sleep_df

            # Merge sleeptime
            if sleeptime_df is not None and not sleeptime_df.empty:
                if merged_sleep is not None and not merged_sleep.empty:
                    if 'day' in merged_sleep.columns and 'day' in sleeptime_df.columns:
                        merged_sleep = pd.merge(merged_sleep, sleeptime_df, on='day', how='outer',
                                                suffixes=('', '_time'))
                else:
                    merged_sleep = sleeptime_df

            # Merge spo2
            if spo2_df is not None and not spo2_df.empty:
                if merged_sleep is not None and not merged_sleep.empty:
                    if 'day' in merged_sleep.columns and 'day' in spo2_df.columns:
                        merged_sleep = pd.merge(merged_sleep, spo2_df, on='day', how='outer',
                                                suffixes=('', '_spo2'))
                else:
                    merged_sleep = spo2_df

            if merged_sleep is not None and not merged_sleep.empty:
                logger.info("Processing Sleep Data...")
                self.sleep_processor.process_sleep(merged_sleep)

        # --- 2. Readiness Data ---
        # Merge dailyreadiness.csv + dailystress.csv
        with step("dailyreadiness.csv", "dailystress.csv"):
            readiness_df = read("dailyreadiness.csv")
            stress_df = read("dailystress.csv")

            if readiness_df is not None and not readiness_df.empty:
                if stress_df is not None and not stress_df.empty:
                    if 'day' in readiness_df.columns and 'day' in stress_df.columns:
                        merged_readiness = pd.merge(readiness_df, stress_df, on='day', how='outer',
                                                    suffixes=('', '_stress'))
                        logger.info("Processing Readiness Data...")
                        self.readiness_processor.process_readiness(merged_readiness)
                    else:
                        self.readiness_processor.process_readiness(readiness_df)
                else:
                    logger.info("Processing Readiness Data...")
                    self.readiness_processor.process_readiness(readiness_df)
            elif stress_df is not None and not stress_df.empty:
                logger.info("Processing dailystress.csv as Readiness...")
                self.readiness_processor.process_readiness(stress_df)

        # --- 3. Activity & Other Data ---

        # Activity
        with step("dailyactivity.csv"):
            act_df = read("dailyactivity.csv")
            if act_df is not None and not act_df.empty:
                logger.info("Processing Activity Data...")
                self.activity_processor.process_activity(act_df)

        # Resilience
        with step("dailyresilience.csv"):
            res_df = read("dailyresilience.csv")
            if res_df is not None and not res_df.empty:
                self.readiness_processor.process_resilience(res_df)

        # Stress (Daytime) - Merged into Activity by processor
        with step("daytimestress.csv"):
            day_stress_df = read("daytimestress.csv")
            if day_stress_df is not None and not day_stress_df.empty:
                self.activity_processor.process_stress(day_stress_df)

        # File-based processors
        path_map = {
            "sleepmodel.csv": self.sleep_processor.process_sleep_session,
            "workout.csv": self.activity_processor.process_workout,
            "session.csv": self.activity_processor.process_meditation,
            "heartrate.csv": self.common_processor.process_heart_rate,
            "temperature.csv": self.common_processor.process_temperature,
        }

        # Readings files are imported in one go (all numbered parts together), since importing
        # replaces the stored readings of the period they cover.
        all_parts_at_once = {"heartrate.csv", "temperature.csv"}
        for filename, func in path_map.items():
            paths = files.get(filename, [])
            if paths:
                with step(filename):
                    if filename in all_parts_at_once:
                        logger.info(f"Processing {', '.join(os.path.basename(p) for p in paths)}...")
                        func(paths)
                        continue
                    for fpath in paths:  # the file, or each of its numbered parts
                        logger.info(f"Processing {os.path.basename(fpath)}...")
                        func(fpath)

        # DataFrame-based common processors
        common_map = {
            "ringconfiguration.csv": self.common_processor.process_ring_configuration,
            "enhancedtag.csv": self.common_processor.process_tag,
            "dailycardiovascularage.csv": self.common_processor.process_cardiovascular_age,
            "ringbatterylevel.csv": self.common_processor.process_ring_battery,
        }

        for filename, func in common_map.items():
            if filename in files:
                with step(filename):
                    df = read(filename)
                    if df is not None and not df.empty:
                        func(df)
