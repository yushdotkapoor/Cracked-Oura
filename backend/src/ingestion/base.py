import pandas as pd
import json
import uuid
import os
import logging
import re
from datetime import datetime, date, timedelta
from typing import List, Any, Type, Optional
from sqlalchemy import text
from sqlalchemy.orm import Session
from sqlalchemy.dialects.sqlite import insert
from backend.src.models import Base
from .timezones import TimezoneMap

# Configure Logger
logging.basicConfig(level=logging.INFO)
logger = logging.getLogger("IngestionBase")

# The import cannot change or delete a row that carries a ring id (see _upsert and _replace_readings).
# The ring decoder reads this before it writes: it never runs on a tree whose import lacks the guard.
IMPORT_GUARDS_RING_ROWS = True

_RING_ID = "ring_id"

# Written in the transaction of each phase-2 delete that removed a row. It can only lower an existing
# request, and the counter makes a request visible to a decode run already serving the same value.
_REDECODE_REQUEST = """
    UPDATE ring_decode_state SET pending = 1,
           redecode_from_ms = MIN(COALESCE(redecode_from_ms, c.cutover_utc_ms), c.cutover_utc_ms),
           redecode_requests = redecode_requests + 1
    FROM (SELECT id, cutover_utc_ms FROM ring_device WHERE cutover_utc_ms IS NOT NULL) AS c
    WHERE ring_decode_state.ring_id = c.id AND ring_decode_state.collided_rows > 0
"""

class IngestionBase:
    """
    Base class for Oura Data Ingestion.
    Provides robust CSV reading (handling bad quotes/mismatched columns) and batch upserting for SQLite.
    """
    def __init__(self, session: Session):
        self.session = session
        # Converts timestamps with an offset to local wall-clock time (set from the export's
        # timezone.csv by the parser; this machine's zone until then).
        self.tz = TimezoneMap()

    def _read_csv_robust(self, file_path: str) -> Optional[pd.DataFrame]:
        """Reads CSV handling Oura's sometimes malformed quoting and mismatched column counts."""
        if not os.path.exists(file_path):
            return None
            
        with open(file_path, 'r', encoding='utf-8') as f:
            lines = f.readlines()
        
        if not lines:
            return None

        # Parse header
        header = lines[0].strip().split(';')
        raw_data_lines = lines[1:]
        
        # Heuristic for specific Oura files known to have column alignment issues
        # (also for a numbered part such as sleepmodel_0.csv)
        base_name = re.sub(r'_\d+\.csv$', '.csv', os.path.basename(file_path).lower())
        if base_name in ('dailyactivity.csv', 'sleepmodel.csv'):
            # Check for column mismatch in first data row
            if raw_data_lines and len(header) > len(raw_data_lines[0].split(';')):
                # Data is often aligned to the end (missing start columns)
                offset = len(header) - len(raw_data_lines[0].split(';'))
                
                new_rows = []
                for line in raw_data_lines:
                    line = line.strip()
                    if not line: continue
                    
                    # Remove wrapping quotes
                    if line.startswith('"') and line.endswith('"'):
                        line = line[1:-1]
                        
                    parts = line.split(';')
                    # Pad missing start columns with None
                    padded_parts = [None] * offset + parts
                    new_rows.append(padded_parts)
                
                df = pd.DataFrame(new_rows, columns=header)
                self._clean_dataframe(df)
                return df

        # Standard processing for other files
        data = []
        for line in raw_data_lines:
            line = line.strip()
            if not line: continue
            
            if line.startswith('"') and line.endswith('"'):
                line = line[1:-1]
            
            parts = line.split(';')
            
            # Auto-generate ID if missing but header expects it
            if len(parts) == len(header) - 1 and header[0] == 'id':
                parts.insert(0, str(uuid.uuid4()))
            
            # Handle trailing empty columns
            if len(parts) < len(header):
                parts += [None] * (len(header) - len(parts))
            
            # Truncate extra columns
            if len(parts) > len(header):
                 parts = parts[:len(header)]
                 
            data.append(parts)
            
        df = pd.DataFrame(data, columns=header)
        self._clean_dataframe(df)
        return df

    def _clean_dataframe(self, df: pd.DataFrame):
        """Standardizes dataframe values (stripping extra quotes)."""
        for col in df.columns:
            df[col] = df[col].apply(lambda x: x.strip('"') if isinstance(x, str) else x)

    def _upsert(self, model: Type[Base], data: List[Any], index_elements: List[str]):
        """
        Generic SQLite upsert (INSERT ... ON CONFLICT DO UPDATE) implementation.

        A model with a `ring_id` column (heart_rate, temperature, ring_battery) is shared with the ring
        decoder. For it the statement never names `ring_id`, neither in the inserted values nor in the
        update, and it updates only `WHERE ring_id IS NULL`: a row that carries a ring id is left exactly as
        it is, and the export's reading for that timestamp is not written.
        """
        if not data:
            return

        guarded = _RING_ID in model.__table__.columns

        # Convert ORM objects to dicts if needed
        if isinstance(data[0], model):
            clean_data = []
            for obj in data:
                row_dict = {}
                for col in model.__table__.columns:
                    row_dict[col.name] = getattr(obj, col.name)
                clean_data.append(row_dict)
            data = clean_data
        if guarded:
            data = [{k: v for k, v in row.items() if k != _RING_ID} for row in data]

        try:
            stmt = insert(model).values(data)

            # Columns to update on conflict (all except the index/primary key, and never ring_id)
            update_dict = {
                col.name: col for col in stmt.excluded
                if col.name not in index_elements and not (guarded and col.name == _RING_ID)
            }

            if update_dict:
                stmt = stmt.on_conflict_do_update(
                    index_elements=index_elements,
                    set_=update_dict,
                    where=model.ring_id.is_(None) if guarded else None,
                )
            else:
                stmt = stmt.on_conflict_do_nothing(index_elements=index_elements)

            self.session.execute(stmt)
            self.session.commit()
        except Exception as e:
            self.session.rollback()
            logger.error(f"Error in _upsert for {model.__tablename__}: {e}")
            if data:
                logger.debug(f"First record sample: {data[0]}")
            raise e

    # Largest UTC offset: an older import may have stored a reading up to this far from where it belongs.
    _MAX_OFFSET = timedelta(hours=14)
    # Stamps per phase-2 delete: one bounded transaction each (5,000 binds are far below SQLite's limit,
    # and a transaction of this size was measured as not blocking readers).
    _DELETE_SLICE = 5000

    def _replace_readings(self, model: Type[Base], records: List[Any]) -> None:
        """
        Stores timestamped readings (heart rate, temperature, ...) and then removes the stored export
        readings in the period they cover that this export no longer has. Every export holds the full
        history, so this replaces earlier imports, including readings an older version stored at UTC
        instead of local time.

        Write first, delete last: phase 1 only writes, so a failure at any point leaves stale or doubled
        readings until the next import, never a reading that was deleted and not written back. Rows with
        a ring id are never written, changed or deleted (see _upsert; every delete has ring_id IS NULL).
        """
        def stamp(r):
            return r["timestamp"] if isinstance(r, dict) else r.timestamp

        records = sorted((r for r in records if stamp(r) is not None), key=stamp)
        if not records:
            return
        stamps = sorted({stamp(r) for r in records})
        lo, hi = stamps[0] - self._MAX_OFFSET, stamps[-1] + self._MAX_OFFSET

        # Phase 1: write. Nothing is deleted. One transaction per 1,000 rows.
        self._batch_upsert(model, records, ['timestamp'])

        # Phase 2: remove export rows the new export no longer has. One transaction per slice.
        for i in range(0, len(stamps), self._DELETE_SLICE):
            chunk = stamps[i:i + self._DELETE_SLICE]
            a = lo if i == 0 else chunk[0]
            nxt = i + self._DELETE_SLICE
            b = stamps[nxt] if nxt < len(stamps) else hi + timedelta(microseconds=1)
            self._delete_stale(model, a, b, chunk)

    def _delete_stale(self, model: Type[Base], a: datetime, b: datetime, keep: List[datetime]) -> int:
        """
        One phase-2 transaction: deletes the export rows (ring_id IS NULL) with a <= timestamp < b whose
        timestamp is not in `keep`. When it removed a row, the same transaction asks every ring that has
        collisions for a re-decode from its cutover: a ring reading that was not written because an export
        row held its timestamp must be written once that export row is gone.
        """
        try:
            removed = self.session.query(model).filter(
                model.ring_id.is_(None), model.timestamp >= a, model.timestamp < b,
                model.timestamp.notin_(keep),
            ).delete(synchronize_session=False)
            if removed:
                self.session.execute(text(_REDECODE_REQUEST))
            self.session.commit()
        except Exception as e:
            self.session.rollback()
            logger.error(f"Error removing stale rows from {model.__tablename__}: {e}")
            raise
        return removed

    def _batch_upsert(self, model: Type[Base], data: List[Any], index_elements: List[str], batch_size=1000):
        """Batch upsert wrapper to avoid SQLite limit restrictions."""
        if not data:
            return

        total_records = len(data)
        logger.info(f"Upserting {total_records} records into {model.__tablename__}...")
        
        for i in range(0, total_records, batch_size):
            batch = data[i : i + batch_size]
            self._upsert(model, batch, index_elements)

    # --- Parsing Helpers ---

    def _parse_json_col(self, val):
        if pd.isna(val) or val == "" or val == 'null':
            return None
        if isinstance(val, str):
            try:
                # Handle CSV double-quote escaping
                val = val.replace('""', '"')
                if val.startswith('"') and val.endswith('"'):
                    val = val[1:-1]
                return json.loads(val)
            except json.JSONDecodeError:
                return None
        return val

    def _parse_datetime(self, val):
        if pd.isna(val) or val == "":
            return None
        if isinstance(val, str):
            val = val.replace('"', '')
        try:
            dt = pd.to_datetime(val, format='ISO8601').to_pydatetime()
        except:
            return None
        # Stored as local wall-clock time: Oura writes some files in UTC and others in local time.
        return self.tz.to_local(dt) if dt.tzinfo is not None else dt

    def _parse_date(self, val):
        if pd.isna(val) or val == "":
            return None
        if isinstance(val, date):
            return val
        if isinstance(val, str):
            val = val.replace('"', '')
        try:
            return pd.to_datetime(val).date()
        except:
            return None

    def _parse_float(self, val):
        if val is None or val == "":
            return None
        try:
            return float(val)
        except ValueError:
            return None

    def _parse_int(self, val):
        if val is None or val == "":
            return None
        try:
            # Handle "100.0" strings as 100
            return int(float(val))
        except ValueError:
            return None

    def _parse_sequence_to_timestamped_list(self, val, start_time: datetime, interval_seconds: int):
        """
        Robustly parses various sequence formats (JSON, AST, comma-separated) 
        into a uniform list of timestamped objects for the frontend.
        """
        if pd.isna(val) or val == "":
            return None
        
        if isinstance(val, (int, float)):
            val = str(int(val))

        items = None
        # The export's own series start ("when the sample recording started"), if it gives one
        anchor = val.get('timestamp') if isinstance(val, dict) else None
        if isinstance(val, (dict, list)):
             if isinstance(val, dict) and 'items' in val:
                 items = val['items']
             elif isinstance(val, list):
                 items = val
        elif isinstance(val, str):
            val_str = val.strip()
            if not val_str:
                return None

            # Handle CSV double-quote escaping (e.g. ""key"" -> "key")
            val_str = val_str.replace('""', '"')
            if val_str.startswith('"') and val_str.endswith('"'):
                val_str = val_str[1:-1]

            # 1. JSON parse
            try:
                parsed = json.loads(val_str)
                if isinstance(parsed, dict) and 'items' in parsed:
                    items = parsed['items']
                    anchor = parsed.get('timestamp')
                elif isinstance(parsed, list):
                    items = parsed
            except json.JSONDecodeError:
                pass

            if items is None:
                # 2. Fallback: AST literal eval (only if it looks like a list)
                try:
                    if val_str.strip().startswith('['):
                        import ast
                        parsed = ast.literal_eval(val_str)
                        if isinstance(parsed, list):
                            items = parsed
                except:
                    pass

            if items is None:
                # 3. Fallback: Split/Clean (Handle digit strings "4422" or comma-separated)
                val_cleaned = val_str.replace('"', '').replace("'", "")
                if ',' in val_cleaned:
                        try:
                            items = [float(x.strip()) for x in val_cleaned.strip('[]').split(',') if x.strip()]
                        except:
                            pass
                else:
                    # Hypnogram string case: "4422233"
                    try:
                        items = [int(c) for c in val_cleaned if c.isdigit()]
                    except:
                        pass

        if not items:
            return None

        # Own-scores D6: stamp from the series' own timestamp, not the caller's guess (bedtime_start, midnight).
        start_time = (self._parse_datetime(anchor) if anchor else None) or start_time
        result = []
        for i, item in enumerate(items):
            ts = start_time + pd.Timedelta(seconds=i * interval_seconds)
            
            if isinstance(item, dict):
                val_to_store = item.copy()
                val_to_store['timestamp'] = ts.isoformat()
            else:
                val_to_store = {
                    "timestamp": ts.isoformat(),
                    "value": item
                }
            result.append(val_to_store)
            
        return result
