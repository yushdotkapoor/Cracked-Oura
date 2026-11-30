import os
import zipfile
import tempfile
import logging
from typing import Optional

import pandas as pd
from sqlalchemy.orm import Session
from .base import IngestionBase
from .processors.sleep import SleepProcessor
from .processors.activity import ActivityProcessor
from .processors.readiness import ReadinessProcessor
from .processors.common import CommonProcessor

logger = logging.getLogger("OuraParser")

# CSV files the parser understands (see parse_directory).
KNOWN_EXPORT_FILES = frozenset({
    "dailysleep.csv", "sleeptime.csv", "dailyspo2.csv", "dailyreadiness.csv", "dailystress.csv",
    "dailyactivity.csv", "dailyresilience.csv", "daytimestress.csv", "sleepmodel.csv", "workout.csv",
    "session.csv", "heartrate.csv", "temperature.csv", "ringconfiguration.csv", "enhancedtag.csv",
    "dailycardiovascularage.csv", "ringbatterylevel.csv",
})

# Refuse archives whose CSVs would expand beyond this (zip-bomb guard).
MAX_EXTRACTED_BYTES = 32 * 1024 ** 3


class InvalidExportError(ValueError):
    """The file is not a readable ZIP archive or does not contain an Oura data export."""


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

        Raises InvalidExportError if the file is not a ZIP or contains no Oura CSV files.
        """
        with tempfile.TemporaryDirectory(prefix="oura-extract-", dir=work_dir) as temp_dir:
            self._extract_csvs(zip_path, temp_dir)

            target_dir = self._find_export_dir(temp_dir)
            if target_dir is None:
                raise InvalidExportError(
                    "The ZIP file does not contain an Oura data export (no Oura CSV files found)."
                )
            logger.info("Found export data; ingesting...")
            self.parse_directory(target_dir)

    @staticmethod
    def _extract_csvs(zip_path: str, dest_dir: str):
        """Extracts only the CSV members (zipfile strips absolute paths and '..' components)."""
        try:
            with zipfile.ZipFile(zip_path, "r") as zip_ref:
                members = [
                    info for info in zip_ref.infolist()
                    if not info.is_dir() and info.filename.lower().endswith(".csv")
                ]
                if sum(info.file_size for info in members) > MAX_EXTRACTED_BYTES:
                    raise InvalidExportError("The ZIP file is too large to extract.")
                for info in members:
                    zip_ref.extract(info, dest_dir)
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
            count = len(KNOWN_EXPORT_FILES.intersection(f.lower() for f in files))
            if count > best_count:
                best_dir, best_count = root, count
        return best_dir

    def parse_directory(self, dir_path: str):
        """Parses all supported CSV files in the directory, merging related files."""
        
        # --- 1. Sleep Data ---
        # Merge dailysleep.csv + sleeptime.csv + dailyspo2.csv
        sleep_df = self._read_csv_robust(os.path.join(dir_path, "dailysleep.csv"))
        sleeptime_df = self._read_csv_robust(os.path.join(dir_path, "sleeptime.csv"))
        spo2_df = self._read_csv_robust(os.path.join(dir_path, "dailyspo2.csv"))
        
        merged_sleep = sleep_df
        
        # Merge sleeptime
        if sleeptime_df is not None and not sleeptime_df.empty:
            if merged_sleep is not None and not merged_sleep.empty:
                if 'day' in merged_sleep.columns and 'day' in sleeptime_df.columns:
                    merged_sleep = pd.merge(merged_sleep, sleeptime_df, on='day', how='outer', suffixes=('', '_time'))
            else:
                merged_sleep = sleeptime_df

        # Merge spo2
        if spo2_df is not None and not spo2_df.empty:
            if merged_sleep is not None and not merged_sleep.empty:
                if 'day' in merged_sleep.columns and 'day' in spo2_df.columns:
                    merged_sleep = pd.merge(merged_sleep, spo2_df, on='day', how='outer', suffixes=('', '_spo2'))
            else:
                merged_sleep = spo2_df

        if merged_sleep is not None and not merged_sleep.empty:
            logger.info("Processing Sleep Data...")
            self.sleep_processor.process_sleep(merged_sleep)

        # --- 2. Readiness Data ---
        # Merge dailyreadiness.csv + dailystress.csv
        readiness_df = self._read_csv_robust(os.path.join(dir_path, "dailyreadiness.csv"))
        stress_df = self._read_csv_robust(os.path.join(dir_path, "dailystress.csv"))

        if readiness_df is not None and not readiness_df.empty:
            if stress_df is not None and not stress_df.empty:
                if 'day' in readiness_df.columns and 'day' in stress_df.columns:
                    merged_readiness = pd.merge(readiness_df, stress_df, on='day', how='outer', suffixes=('', '_stress'))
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
        act_df = self._read_csv_robust(os.path.join(dir_path, "dailyactivity.csv"))
        if act_df is not None and not act_df.empty:
            logger.info("Processing Activity Data...")
            self.activity_processor.process_activity(act_df)

        # Resilience
        res_df = self._read_csv_robust(os.path.join(dir_path, "dailyresilience.csv"))
        if res_df is not None and not res_df.empty:
            self.readiness_processor.process_resilience(res_df)

        # Stress (Daytime) - Merged into Activity by processor
        day_stress_df = self._read_csv_robust(os.path.join(dir_path, "daytimestress.csv"))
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

        for filename, func in path_map.items():
            fpath = os.path.join(dir_path, filename)
            if os.path.exists(fpath):
                logger.info(f"Processing {filename}...")
                func(fpath)

        # DataFrame-based common processors
        common_map = {
            "ringconfiguration.csv": self.common_processor.process_ring_configuration,
            "enhancedtag.csv": self.common_processor.process_tag,
            "dailycardiovascularage.csv": self.common_processor.process_cardiovascular_age,
            "ringbatterylevel.csv": self.common_processor.process_ring_battery,
        }

        for filename, func in common_map.items():
            fpath = os.path.join(dir_path, filename)
            if os.path.exists(fpath):
                df = self._read_csv_robust(fpath)
                if df is not None and not df.empty:
                    func(df)
