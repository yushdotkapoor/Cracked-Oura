import pandas as pd
import uuid
import logging
from typing import Optional, Sequence, Union
from backend.src.models import HeartRate, Temperature, RingConfiguration, Tag, CardiovascularAge, RingBattery
from backend.src.ingestion.base import IngestionBase

logger = logging.getLogger("CommonProcessor")

class CommonProcessor(IngestionBase):
    def _read_parts(self, paths: Union[str, Sequence[str]]) -> Optional[pd.DataFrame]:
        """One file, or all numbered parts of one (heartrate_0.csv, heartrate_1.csv, ...), as one frame."""
        frames = [df for df in (self._read_csv_robust(p) for p in ([paths] if isinstance(paths, str) else paths))
                  if df is not None and not df.empty]
        if not frames:
            return None
        return frames[0] if len(frames) == 1 else pd.concat(frames, ignore_index=True)

    def _readings(self, df: pd.DataFrame, value_column: str, numeric) -> pd.DataFrame:
        """timestamp (local wall-clock time) and value columns, rows without either dropped."""
        if "timestamp" not in df.columns or value_column not in df.columns:
            return pd.DataFrame(columns=["timestamp", "value"])
        out = pd.DataFrame({
            "timestamp": self.tz.to_local_series(df["timestamp"]),
            "value": numeric(df[value_column]),
        }, index=df.index)
        return out.dropna(subset=["timestamp", "value"]).drop_duplicates(subset="timestamp", keep="last")

    def process_heart_rate(self, paths: Union[str, Sequence[str]]):
        df = self._read_parts(paths)
        if df is None:
            return
        readings = self._readings(df, "bpm", lambda c: pd.to_numeric(c, errors="coerce").round())
        source = df["source"].fillna("").astype(str) if "source" in df.columns else pd.Series("", index=df.index)
        records = [
            {"timestamp": ts.to_pydatetime(), "bpm": int(bpm), "source": src}
            for ts, bpm, src in zip(readings["timestamp"], readings["value"], source.loc[readings.index])
        ]
        self._replace_readings(HeartRate, records)

    def process_temperature(self, paths: Union[str, Sequence[str]]):
        df = self._read_parts(paths)
        if df is None:
            return
        readings = self._readings(df, "skin_temp", lambda c: pd.to_numeric(c, errors="coerce"))
        records = [
            {"timestamp": ts.to_pydatetime(), "skin_temp": float(v)}
            for ts, v in zip(readings["timestamp"], readings["value"])
        ]
        self._replace_readings(Temperature, records)

    def process_ring_battery(self, df: pd.DataFrame):
        records = []
        for _, row in df.iterrows():
            try:
                batt = RingBattery(
                    timestamp=self._parse_datetime(row.get('timestamp')),
                    level=self._parse_int(row.get('level')),
                    charging=bool(self._parse_int(row.get('charging'))),
                    in_charger=bool(self._parse_int(row.get('in_charger')))
                )
                if batt.timestamp is not None:
                    records.append(batt)
            except Exception:
                pass

        self._replace_readings(RingBattery, records)

    def process_ring_configuration(self, df: pd.DataFrame):
        records = []
        for _, row in df.iterrows():
            try:
                conf = RingConfiguration(
                    id=str(row.get('id', uuid.uuid4())),
                    firmware_version=row.get('firmware_version'),
                    size=self._parse_int(row.get('size')),
                    color=row.get('color'),
                    hardware_type=row.get('hardware_type')
                )
                records.append(conf)
            except:
                pass
        self._upsert(RingConfiguration, records, ['id'])

    def process_tag(self, df: pd.DataFrame):
        records = []
        for _, row in df.iterrows():
            try:
                tag = Tag(
                    id=str(row.get('id', uuid.uuid4())),
                    start_time=self._parse_datetime(row.get('start_time')),
                    end_time=self._parse_datetime(row.get('end_time')),
                    tag_type_code=row.get('tag_type_code'),
                    comment=row.get('comment')
                )
                records.append(tag)
            except:
                pass
        self._upsert(Tag, records, ['id'])

    def process_cardiovascular_age(self, df: pd.DataFrame):
        records = []
        for _, row in df.iterrows():
            try:
                rec = CardiovascularAge(
                    id=str(row.get('id', uuid.uuid4())),
                    day=self._parse_date(row.get('day')),
                    vascular_age=self._parse_int(row.get('vascular_age'))
                )
                records.append(rec)
            except:
                pass
        self._upsert(CardiovascularAge, records, ['day'])
