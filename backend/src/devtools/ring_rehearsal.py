"""
The ring rehearsal (design v3 section J, WP8; amendment 1 J-1): synthetic ring records through the real upload
path, against a scratch instance only. docs/dev/ring-rehearsal.md has the whole command sequence.

    python -m backend.src.devtools.ring_rehearsal prepare --data-dir D
    CRACKED_OURA_API_TOKEN=... python -m backend.src.devtools.ring_rehearsal run --data-dir D \\
        --url http://127.0.0.1:PORT --token cor1_... --second-token cor1_... --nights 5

`prepare` runs while no server uses D. It refuses unless D's role marker says "scratch" and D is not the default
data directory (the one a live instance uses); it sets CRACKED_OURA_DATA_DIR before any backend module is imported
(the database path is fixed at import), takes the server lock, imports the synthetic export and authorises
SYNTHETIC0001 in-process with `store.authorise_ring`. Run again on a ring with readings, it is the re-import check.

`run` refuses unless D passes the same checks and the server at --url reports role "scratch" through the API. It
proves that the server uses D or a copy of it before it sends anything else: both tokens are devices in D's device
file (read-only), the server accepts them, and its view of the ring (C, start, records, last upload) equals D's
database (read-only). After the uploads the two must still be equal, which a copy fails. It then registers the
ring and uploads the generator's batches over HTTP only, and prints PASS or FAIL for each check of step b. It never
imports the database module and writes nothing to the database itself. There is no option to post to a live
instance: the role is asked with the launch token (CRACKED_OURA_API_TOKEN, which the Today and Sleep checks need
anyway; a live instance's device tokens are bound to a client certificate), and a server that does not answer role
"scratch" gets nothing but that one GET, never a device token.

A deviation from J-1, decided by the project lead: the ring's start (cutover). Registration over HTTP sets it from
the server's clock, now, and the decoder dates no record more than 10 minutes after its upload (clock.py rule 1),
so a synthetic series registered over HTTP would lie wholly before its own start and decode to nothing. `prepare`
therefore also registers the ring in-process: `store.authorise_ring` and `store.register_ring` get a server clock C,
00:00 UTC LEAD_DAYS before today, through their own `now_ms` parameter (no clock is patched). A later `prepare`
reuses that ring and refuses one registered any other way. `run` still registers over HTTP, as an update that must
leave the start unchanged, and generates the series from that start, so the same --nights gives the same batches
every time. The synthetic export ends EXPORT_GAP_DAYS before the start, so the ring's days are ring-only days.
`prepare` writes only the import's rows and the ring's own tables: no ring-owned row of a shared table
(amendment 10, N16-1).
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import sqlite3
import stat
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import zipfile
from contextlib import closing
from datetime import date, datetime, timedelta, timezone
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

NOFOLLOW = getattr(os, "O_NOFOLLOW", 0)  # an open that never goes through a symbolic link

SERIAL = "SYNTHETIC0001"
ZONE = "Europe/Lisbon"
SEED = 7
DAY_MS = 86_400_000
LEAD_DAYS = 14                  # the ring's start: 00:00 UTC this many days before the first `prepare`
EXPORT_GAP_DAYS = 2             # the synthetic export ends this many days before the ring's start
EXPORT_DAYS = 60                # days of synthetic export before that gap
SERIES_OFFSET_MS = 3_600_000    # the synthetic series starts this long after the ring's start
DECODE_WAIT_S = 180             # how long `run` waits for the decode loop (it ticks every 30 s)
HTTP_TIMEOUT_S = 60
API_TOKEN_ENV = "CRACKED_OURA_API_TOKEN"
MARKER_NAME = "instance_role"   # ring/role.py MARKER_NAME
BATCH_MEDIA_TYPE = "application/vnd.cracked-oura.ring-batch"
RING_API = "/api/ring/v1"
APP_API = "/api/app/v1"   # the phone's screens (api/app_routes.py)
# F3: the Today tiles a ring-only day fills, and those it leaves empty (temperature: see _check_tiles).
FILLED_TILES = ("night.average_hrv", "night.lowest_heart_rate", "night.total_sleep", "night.efficiency",
                "night.latency")
EMPTY_TILES = ("night.deep_sleep", "night.rem_sleep", "night.average_breath", "activity.steps",
               "readiness.temperature_deviation")
TEMP_TILE = "readiness.temperature_deviation"
TEMP_FALLBACK_TILE = "body.skin_temp_deviation"   # the temperature tile's stand-in (app_view.TILE_FALLBACK)
SKIN_TEMP = "body.skin_temp"    # a night's skin temperature from the ring's raw readings (raw_metrics.py), any night
TEMP_FALLBACK_FIRST_NIGHT = 8   # raw_metrics.TEMP_BASELINE_MIN earlier nights of the ring's era, plus this one
STAGE_TOTALS = ("night.deep_sleep", "night.rem_sleep", "night.light_sleep")   # a ring night has none of them


class Refused(SystemExit):
    def __init__(self, message: str) -> None:
        print(f"REFUSED: {message}", file=sys.stderr)
        super().__init__(2)


# --- The data directory ------------------------------------------------------------------------------

def live_dirs() -> List[Path]:
    """
    The directories the backend uses when CRACKED_OURA_DATA_DIR is unset: paths.get_user_data_dir's default and its
    fallback. Computed here rather than by calling it, because it creates the directory and changes its mode.
    """
    home = Path.home()
    if sys.platform == "win32":
        default = Path(os.getenv("APPDATA", str(home))) / "CrackedOura"
    elif sys.platform == "darwin":
        default = home / "Library" / "Application Support" / "CrackedOura"
    else:
        default = home / ".local" / "share" / "CrackedOura"
    return [default.resolve(), (home / ".cracked_oura").resolve()]


def _marker(directory: Path) -> Optional[str]:
    """The role word of the marker, read as ring/role.read_role does, without importing the backend."""
    try:
        with os.fdopen(os.open(directory / MARKER_NAME, os.O_RDONLY | NOFOLLOW), "rb") as f:
            raw = f.read(65)
    except OSError:
        return None
    word = raw.strip() if len(raw) <= 64 else b""
    return word.decode("ascii") if word in (b"live", b"scratch") else None


def scratch_dir(text: str) -> Path:
    """
    The resolved data directory, or Refused when it is (or is inside) a default (live) directory, holds a link, or
    is not marked scratch.
    """
    directory = Path(text).expanduser().resolve()
    for live in live_dirs():
        if directory == live or live in directory.parents:
            inside = "" if directory == live else "inside "
            raise Refused(f"{directory} is {inside}the default data directory, the one a live instance uses. The "
                          "rehearsal never runs there, whatever its marker says.")
    if Path(text).expanduser().is_symlink():
        raise Refused(f"{text} is a symbolic link; give the data directory itself ({directory}).")
    _no_links(directory)  # before the marker is read: a linked marker is refused, never followed
    marker = _marker(directory)
    if marker != "scratch":
        said = f'says "{marker}"' if marker else "is missing or not valid"
        raise Refused(f'the role marker of {directory} {said}; the rehearsal needs "scratch". For a new scratch '
                      f"directory: CRACKED_OURA_DATA_DIR={directory} python -m backend.src.cli ring init-role scratch")
    return directory


def _no_links(directory: Path) -> None:
    """
    Refused when anything in the directory is a symbolic link, or a file with a second hard link. Either could make
    a file the tool or the backend writes there (the database and its journals, the marker, the lock, the ring's key
    and device files, the import's files) a file of another directory, a live one included. With neither, every
    path in the resolved directory stays in it.
    """
    for root, dirs, files in os.walk(directory):
        for name in dirs + files:
            path = Path(root, name)
            try:
                st = path.lstat()
            except FileNotFoundError:  # removed meanwhile (a server's temporary file)
                continue
            if stat.S_ISLNK(st.st_mode):
                raise Refused(f"{path} is a symbolic link. The rehearsal needs a data directory with no links in it, "
                              "so that it writes only there; use a new scratch directory.")
            if stat.S_ISREG(st.st_mode) and st.st_nlink > 1:
                raise Refused(f"{path} has {st.st_nlink} hard links, so it may be a file of another directory too; "
                              "use a new scratch directory.")


# --- Ring rows (the re-import check and the crash tests) ----------------------------------------------

# The rows the ring owns: every row of its own tables (None), and its rows of the shared reading tables (the
# condition). The decoder writes no other table. A test checks this list against the schema.
RING_TABLES = {
    "ring_device": None,
    "ring_upload_batch": None,
    "ring_record": None,
    "ring_phone_anchor": None,
    "ring_timezone": None,
    "ring_decode_state": None,
    "ring_decode_error": None,
    "heart_rate": "ring_id IS NOT NULL",
    "temperature": "ring_id IS NOT NULL",
    "ring_battery": "ring_id IS NOT NULL",
    "ring_activity_5min": None,
    "ring_met_5min": None,
    "sleep_session": "id LIKE 'ring-%'",
}
# The only tables all_rows leaves out, each for its reason. Every other table counts, the export's included.
SKIPPED_TABLES = {
    "schema_meta": "the migrations' bookkeeping (the schema version), not data",
    "sqlite_sequence": "SQLite's own AUTOINCREMENT counters, not data",
}
# The only columns left out of the digest: each is the server's wall-clock time, which differs between two
# directories that received the same batches (the crash tests) without any difference of data. Every other column
# counts: row and ring ids (ownership, raw), retry state and counters, completion (pending, last batch). The
# export's tables have no such column.
DIGEST_EXCLUDED = {
    ("ring_upload_batch", "received_at_ms"): "wall-clock time: when the server received the batch",
    ("ring_decode_state", "last_run_at_ms"): "wall-clock time: when the last decode run began",
    ("ring_decode_state", "last_ok_at_ms"): "wall-clock time: when the last decode run finished",
}


# Ids compare raw: clean and resumed runs insert in the same order at fixed kill points; else use natural keys here.
def table_rows(conn: sqlite3.Connection, table: str, condition: Optional[str] = None) -> List[tuple]:
    """The table's rows (those meeting the condition), with every column but DIGEST_EXCLUDED, sorted."""
    cursor = conn.execute(f"SELECT * FROM {table}" + (f" WHERE {condition}" if condition else ""))
    keep = [i for i, column in enumerate(cursor.description) if (table, column[0]) not in DIGEST_EXCLUDED]
    return sorted((tuple(row[i] for i in keep) for row in cursor), key=repr)


def ring_rows(conn: sqlite3.Connection) -> Dict[str, List[tuple]]:
    """Every row the ring owns (the re-import check: an import must leave all of them unchanged)."""
    return {table: table_rows(conn, table, condition) for table, condition in RING_TABLES.items()}


def all_rows(conn: sqlite3.Connection) -> Dict[str, List[tuple]]:
    """
    Every row of the database but SKIPPED_TABLES (the crash tests): the ring's rows, and all the rest (the export's
    tables, and the export's rows of the shared tables).
    """
    rows = ring_rows(conn)
    for (table,) in conn.execute("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name").fetchall():
        if table in SKIPPED_TABLES or (table in RING_TABLES and RING_TABLES[table] is None):
            continue
        ring_part = RING_TABLES.get(table)
        if ring_part:
            rows[f"{table}, not the ring's"] = table_rows(conn, table, f"NOT ({ring_part})")
        else:
            rows[table] = table_rows(conn, table)
    return rows


def digest(rows: Dict[str, List[tuple]]) -> Tuple[int, str]:
    """(number of rows, a short sha256 of all of them)."""
    count = sum(len(v) for v in rows.values())
    return count, hashlib.sha256(repr(sorted(rows.items())).encode("utf-8")).hexdigest()[:16]


def _utc_iso(ms: int) -> str:
    return datetime.fromtimestamp(ms / 1000, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


# --- prepare -----------------------------------------------------------------------------------------

def prepare(data_dir: str) -> int:
    directory = scratch_dir(data_dir)
    os.environ["CRACKED_OURA_DATA_DIR"] = str(directory)  # before the first backend import: it fixes the path
    from backend.src import database
    from backend.src.ring import role

    _still_scratch(directory)
    try:
        role.take_server_lock()  # held until this process ends
    except SystemExit as e:  # role.py's message: a server or another tool uses D, or the lock cannot be taken
        raise Refused(str(e.code)) from None  # exit 2, as every refusal; exit 1 is a FAIL of the re-import check
    _still_scratch(directory)  # what was checked before the lock may have changed until it was taken
    print(f"prepare: data directory {directory}, role scratch; the server lock is taken.")

    from backend.src.ring import db, store

    database.init_db()
    with closing(db.connect()) as conn:
        row = conn.execute("SELECT r.created_at_ms, r.registered_at_ms, r.cutover_utc_ms, t.tz_name FROM ring_device r "
                           "LEFT JOIN ring_timezone t ON t.ring_id = r.id AND t.at_ms = r.cutover_utc_ms "
                           "AND t.batch_pk IS NULL WHERE r.serial = ?", (SERIAL,)).fetchone()
        newest = conn.execute("SELECT MAX(timestamp) FROM heart_rate WHERE ring_id IS NOT NULL").fetchone()[0]
        before, everything = ring_rows(conn), all_rows(conn)
    if row is not None:
        created, registered, cutover, zone = row
        # Only a ring `prepare` registered is used again: created, registered and started at one UTC midnight C,
        # in ZONE. Anything else (an HTTP registration, `cli ring authorise`) is refused, never re-registered.
        if not (created == registered == cutover and cutover % DAY_MS == 0 and zone == ZONE):
            shown = _utc_iso(cutover) if cutover is not None else "none"
            raise Refused(f"ring {SERIAL} already exists in {directory} with start {shown} and zone {zone}, not as "
                          "`prepare` registers it; use a new scratch directory.")
    else:
        today_ms = int(datetime.now(timezone.utc).replace(hour=0, minute=0, second=0, microsecond=0).timestamp())
        cutover = today_ms * 1000 - LEAD_DAYS * DAY_MS
    first_day = datetime.fromtimestamp(cutover / 1000, timezone.utc).date() - timedelta(days=EXPORT_GAP_DAYS)
    export_first = first_day - timedelta(days=EXPORT_DAYS - 1)
    export_end = first_day
    if newest is not None:
        # The ring has readings: the export now runs to the ring's newest day, so this import overlaps every ring
        # reading and is the check of the import guard (WP4).
        export_end = max(first_day, date.fromisoformat(str(newest)[:10]))
        count, sha = digest(before)
        print(f"prepare: ring rows before the import: {count}, sha256 {sha}.")
        count, sha = digest(everything)
        print(f"prepare: all rows before the import (every table but {', '.join(SKIPPED_TABLES)}): {count}, "
              f"sha256 {sha}.")
    days = (export_end - export_first).days + 1
    _still_scratch(directory)
    import_export(directory, days, export_end)
    print(f"prepare: imported the synthetic export, {export_first} to {export_end} ({days} days).")

    _still_scratch(directory)
    with closing(db.connect()) as conn:
        if row is None:
            conn.execute("BEGIN IMMEDIATE")
            try:
                # The server clock C goes in through the functions' own now_ms parameter (see the module docstring).
                store.authorise_ring(conn, SERIAL, cutover)
                store.register_ring(conn, SERIAL, {}, ZONE, cutover)
                conn.execute("COMMIT")
            except BaseException:
                conn.execute("ROLLBACK")
                raise
        start = conn.execute("SELECT cutover_utc_ms FROM ring_device WHERE serial = ?", (SERIAL,)).fetchone()[0]
        after = ring_rows(conn)
    if start != cutover:  # cannot happen with the export ending before C; said rather than assumed
        raise Refused(f"the registration gave ring {SERIAL} the start {_utc_iso(start)}, not {_utc_iso(cutover)}.")
    done = "was already" if row is not None else "is now"
    print(f"prepare: ring {SERIAL} {done} authorised and registered with server clock C = {_utc_iso(cutover)}; "
          f"its start is {_utc_iso(start)}, zone {ZONE}.")
    count, sha = digest(after)
    if newest is None:
        print(f"prepare: ring rows: {count}, sha256 {sha}. Start the server, then `run`.")
        return 0
    ok = after == before
    print(f"{'PASS' if ok else 'FAIL'}  the re-import left every ring row unchanged ({count} rows, sha256 {sha})")
    return 0 if ok else 1


def import_export(directory: Path, days: int, end: date) -> None:
    """
    synthetic_export.seed_data_dir's import, but its zip goes to a new file in D created with O_EXCL|O_NOFOLLOW
    (tempfile.mkstemp) and written through that descriptor, so it never writes through a link; removed afterwards.
    """
    from backend.src.devtools import synthetic_export
    from backend.src.sync import ingest_export

    fd, zip_path = tempfile.mkstemp(prefix=".rehearsal-export-", suffix=".zip", dir=directory)
    try:
        with os.fdopen(fd, "wb") as f, zipfile.ZipFile(f, "w", zipfile.ZIP_DEFLATED) as z:
            for name, text in synthetic_export.generate(days=days, end=end, seed=SEED).items():
                z.writestr(f"oura_export/{name}", text)
        ingest_export(zip_path, keep_on_failure=False)  # a synthetic export is never kept for a retry
    finally:
        os.unlink(zip_path)


def _still_scratch(directory: Path) -> None:
    """
    Before the lock, after it and before each write: D passes every check of `scratch_dir` again, the database
    this process opened is D's, and the backend reads D's marker as "scratch".
    """
    from backend.src import database
    from backend.src.ring import role

    if scratch_dir(str(directory)) != directory:
        raise Refused(f"{directory} now resolves to another directory.")
    if Path(database.BASE_DIR).resolve() != directory:  # the database module was loaded before, elsewhere
        raise Refused(f"this process opened the database in {database.BASE_DIR}, not in {directory}.")
    if role.read_role() != "scratch":
        raise Refused(f'the role marker of {directory} no longer says "scratch".')


# --- run ---------------------------------------------------------------------------------------------

class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None  # a 3xx comes back as an HTTPError: no request ever follows a Location


class Http:
    """
    JSON over HTTP with urllib, never through a proxy and never following a redirect. Each call returns (status,
    parsed body or None); status 0 when the server cannot be reached (a killed server is a FAIL of the checks, not
    a traceback). A redirect is Refused: the tokens go to --url and nowhere else.
    """

    def __init__(self, base_url: str) -> None:
        self.base = base_url.rstrip("/")
        self.opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), _NoRedirect)

    def call(self, method: str, path: str, token: str, body: Optional[bytes] = None,
             content_type: Optional[str] = None) -> Tuple[int, Any]:
        request = urllib.request.Request(self.base + path, data=body, method=method)
        request.add_header("Authorization", f"Bearer {token}")
        if content_type:
            request.add_header("Content-Type", content_type)
        try:
            with self.opener.open(request, timeout=HTTP_TIMEOUT_S) as response:
                status, raw = response.status, response.read()
        except urllib.error.HTTPError as e:
            status, raw = e.code, e.read()
        except OSError:  # URLError, a refused or reset connection, a timeout
            return 0, None
        if 300 <= status < 400:
            raise Refused(f"the server at {self.base} answered {method} {path} with a redirect (HTTP {status}); the "
                          "rehearsal never follows one, and sent nothing more.")
        try:
            return status, json.loads(raw) if raw else None
        except ValueError:
            return status, None

    def post_batch(self, token: str, body: bytes) -> Tuple[int, Any]:
        return self.call("POST", f"{RING_API}/batches", token, body, BATCH_MEDIA_TYPE)

    def ring_status(self, token: str) -> Tuple[int, Any]:
        return self.call("GET", f"{RING_API}/status", token)


def series(cutover_ms: int, nights: int):
    """The synthetic series for this ring start, with a second device re-uploading every record, and its plan."""
    from backend.src.devtools import synthetic_ring

    start = datetime.fromtimestamp((cutover_ms + SERIES_OFFSET_MS) / 1000, timezone.utc)
    synthetic = synthetic_ring.generate(SEED, start, nights, tz=ZONE, serial=SERIAL, second_device=True)
    return synthetic, synthetic_ring.upload_plan(synthetic)


def is_second_device(synthetic, planned) -> bool:
    from backend.src.devtools import synthetic_ring

    return synthetic.sessions[planned.session].device == synthetic_ring.SECOND_DEVICE


def server_role(http: Http, token: str) -> str:
    """The role the server reports; Refused unless it is "scratch"."""
    status, body = http.ring_status(token)
    if status != 200 or not isinstance(body, dict):
        raise Refused(f"the server at {http.base} did not report its role (HTTP {status}{_why(body)}); "
                      "nothing was sent.")
    if body.get("role") != "scratch":
        raise Refused(f'the server at {http.base} reports role "{_shown(body.get("role"))}", not "scratch"; '
                      "nothing was sent.")
    return body["role"]


def _why(body: Any) -> str:
    """", <the server's error code>" of an error body; "" without one. Never its detail or anything else."""
    code = body.get("code") if isinstance(body, dict) else None
    return f", {_shown(code)}" if code is not None else ""


_WORD = re.compile(r"[\w.:+-]{1,40}")
SECRET_PIECE = 8  # a printed value never holds this many consecutive characters of a credential (a server's echo)


def _shown(value: Any) -> str:
    """
    A value from a response as printed: a number or a short word. "?" for anything else (free text), and for a value
    that holds SECRET_PIECE or more consecutive characters of a credential the tool was given.
    """
    if value is None or isinstance(value, (bool, int, float)):
        text = str(value)
    elif isinstance(value, str) and _WORD.fullmatch(value):
        text = value
    else:
        return "?"
    for secret in _SECRETS:
        n = min(SECRET_PIECE, len(secret))
        if any(secret[i:i + n] in text for i in range(len(secret) - n + 1)):
            return "?"
    return text


def _base_url(text: str) -> str:
    """--url as http(s)://host[:port]: with credentials, a path or a query it is Refused (and never printed)."""
    parts = urllib.parse.urlsplit(text)
    try:
        port_ok = parts.port is None or parts.port > 0
    except ValueError:
        port_ok = False
    if (parts.scheme not in ("http", "https") or not parts.hostname or "@" in parts.netloc or not port_ok
            or parts.path not in ("", "/") or parts.query or parts.fragment):
        raise Refused("--url must be http://HOST:PORT and nothing more (no credentials, path or query), "
                      "e.g. http://127.0.0.1:27537.")
    return text


# Defence in depth: every message the tool prints goes through _Masked (see the end of this file), which hides
# the launch token, the device tokens and anything that looks like one.
_SECRETS: List[str] = []
_TOKEN_LIKE = re.compile(r"cor1_[\w-]+|(?i:bearer)\s+\S+")


def mask(text: str) -> str:
    for secret in _SECRETS:
        text = text.replace(secret, "***")  # ASCII: any stdout encoding can print it
    return _TOKEN_LIKE.sub(lambda m: "cor1_***" if m.group(0).startswith("cor1_") else "Bearer ***", text)


class _Masked:
    """A text stream that masks credentials in everything written to it."""

    def __init__(self, stream) -> None:
        self.stream = stream

    def write(self, text: str) -> int:
        self.stream.write(mask(text))
        return len(text)

    def __getattr__(self, name: str) -> Any:
        return getattr(self.stream, name)


def _ring_of(body: Any) -> Optional[dict]:
    rings = body.get("rings") if isinstance(body, dict) else None
    return next((r for r in rings or [] if r.get("serial") == SERIAL), None)


class Report:
    def __init__(self) -> None:
        self.results: List[bool] = []

    def check(self, ok: bool, text: str) -> bool:
        self.results.append(bool(ok))
        print(f"{'PASS' if ok else 'FAIL'}  {text}", flush=True)
        return bool(ok)


def local_view(directory: Path) -> Optional[dict]:
    """
    SYNTHETIC0001 as D's own database holds it, opened read-only (`run` writes nothing there): what the server's
    ring view must report. None when there is no such ring (or no database). sqlite3.Error when the database cannot
    be read, which `prepare` would not cure: a hot journal of a server killed while it wrote (audit gap-g2-4), a
    lock held past the timeout, damage.
    """
    uri = (directory / "oura_database.db").as_uri() + "?mode=ro"
    try:
        with closing(sqlite3.connect(uri, uri=True, timeout=30)) as conn:
            ring = conn.execute("SELECT id, registered_at_ms, cutover_utc_ms FROM ring_device WHERE serial = ?",
                                (SERIAL,)).fetchone()
            if ring is None:
                return None
            records = conn.execute("SELECT COALESCE(SUM(new_count), 0) FROM ring_upload_batch WHERE ring_id = ?",
                                   (ring[0],)).fetchone()[0]
            last = conn.execute("SELECT received_at_ms FROM ring_upload_batch WHERE ring_id = ? ORDER BY id DESC "
                                "LIMIT 1", (ring[0],)).fetchone()
    except sqlite3.Error as e:
        if e.sqlite_errorname in ("SQLITE_CANTOPEN", "SQLITE_ERROR"):  # no database, or no ring table in it
            return None
        raise
    return {"registered_at_ms": ring[1], "cutover_utc_ms": ring[2], "records_total": records,
            "last_upload_ms": last[0] if last else None}


def server_view(ring: Any) -> dict:
    """The same four values from the server's GET /rings/SYNTHETIC0001 (store.ring_status_json)."""
    ring = ring if isinstance(ring, dict) else {}
    last = ring.get("last_upload")
    return {"registered_at_ms": ring.get("registered_at_ms"), "cutover_utc_ms": ring.get("cutover_utc_ms"),
            "records_total": ring.get("records_total"),
            "last_upload_ms": last.get("at_ms") if isinstance(last, dict) else None}


def _described(view: dict) -> str:
    return ", ".join(f"{k} {_shown(v)}" for k, v in view.items())


def device_file_has(directory: Path, token: str) -> bool:
    """
    Whether D's device file (ring_devices.json, opened read-only, never through a link) holds this token, as an
    unrevoked ring device: checked by the backend's own parsing and hash comparison (ring/devices.py).
    """
    from backend.src.ring import devices  # imports no database module

    path = directory / devices.FILE_NAME
    device_id = devices._parse_token(token)
    try:
        with os.fdopen(os.open(path, os.O_RDONLY | NOFOLLOW), "rb") as f:
            data = devices._parse_bytes(f.read(), path)
    except (OSError, devices.DeviceFileError):
        return False
    return device_id is not None and devices._entry_accepts(data["devices"].get(device_id), token, None)


def run(args: argparse.Namespace) -> int:
    directory = scratch_dir(args.data_dir)
    api_token = os.environ.get(API_TOKEN_ENV, "")
    if not api_token:
        raise Refused(f"set {API_TOKEN_ENV} to the launch token the server was started with: the Today and Sleep "
                      "checks read the dashboard's own endpoints, which a device token may not.")
    if args.token == args.second_token:
        raise Refused("--second-token must be the token of another device.")
    if args.nights < 1:
        raise Refused("--nights must be at least 1.")
    url = _base_url(args.url)
    # Bound to D, before anything but the role request is sent: (a) both tokens are devices of D's device file,
    # (b) the server accepts them, so its device file holds them too, and (c) it reports D's ring exactly. A byte
    # copy of D passes; a directory prepared on its own (other tokens) does not.
    try:
        local = local_view(directory)
    except sqlite3.Error as e:
        raise Refused(f"the database of {directory} cannot be read ({e}). If a server was killed while it wrote "
                      "there, start a server on that directory (docs/dev/ring-rehearsal.md, step 3) and run again: the "
                      "server's first read rolls the interrupted write back. Nothing was sent.") from None
    if local is None or local["cutover_utc_ms"] is None:
        raise Refused(f"the database of {directory} has no ring {SERIAL} with a start; run `prepare` first. "
                      "Nothing was sent.")
    for option, token in (("--token", args.token), ("--second-token", args.second_token)):
        if not device_file_has(directory, token):
            raise Refused(f"{option} is not a device of {directory} (its ring_devices.json); use the tokens "
                          "`cli ring add-device` printed for that directory. Nothing was sent.")
    http = Http(url)
    server_role(http, api_token)
    report = Report()
    report.check(True, f'the server at {http.base} reports role "scratch"')

    status, ring = http.call("GET", f"{RING_API}/rings/{SERIAL}", args.token)
    if status in (401, 403):
        raise Refused(f"the server at {http.base} does not accept --token (HTTP {status}{_why(ring)}), a device "
                      f"of {directory}: it uses another data directory. Nothing more was sent.")
    if status != 200 or not isinstance(ring, dict) or ring.get("cutover_utc_ms") is None:
        raise Refused(f"ring {SERIAL} could not be read with --token, or has no start (HTTP {status}{_why(ring)}); "
                      "run `prepare` first. Nothing more was sent.")
    status, _ = http.ring_status(args.second_token)
    if status != 200:
        raise Refused(f"the server at {http.base} does not accept --second-token (HTTP {status}), a device of "
                      f"{directory}: it uses another data directory. Nothing more was sent.")
    if server_view(ring) != local:
        raise Refused(f"the server at {http.base} does not serve the ring of {directory}: it reports "
                      f"{_described(server_view(ring))}; {directory} holds {_described(local)}. Nothing more "
                      "was sent.")
    print(f"run: the server at {http.base} serves the ring of {directory} ({_described(local)}).")
    cutover, clock_c = ring["cutover_utc_ms"], ring.get("registered_at_ms")
    synthetic, plan = series(cutover, args.nights)
    if max(p.received_at_ms for p in plan) >= time.time() * 1000:
        raise Refused(f"{args.nights} nights from the ring's start ({_utc_iso(cutover)}) would end after now; "
                      "use fewer nights.")
    times = synthetic.truth.true_unix_ms.values()
    print(f"run: registered by prepare with server clock C = {_utc_iso(clock_c) if clock_c else None}; "
          f"cutover {_utc_iso(cutover)}; series of {args.nights} nights, records {_utc_iso(min(times))} to "
          f"{_utc_iso(max(times))}, {len(plan)} batches.")

    status, after = register(http, args.token)
    same = isinstance(after, dict) and (after.get("cutover_utc_ms"), after.get("registered_at_ms")) == (
        cutover, clock_c)
    report.check(status == 200 and same, f"registration over HTTP answers {status} and is an update: the cutover "
                 f"stays {_utc_iso(cutover)} and the registration time stays C")

    # Step b: every batch 200, and status pending after an upload.
    answers, second, pending_after, last_upload_ms, first_new = [], [], None, 0, None
    for i, planned in enumerate(plan, 1):
        token = args.second_token if is_second_device(synthetic, planned) else args.token
        status, body = http.post_batch(token, planned.body)
        answers.append(status)
        if i == 1:
            first_new = body.get("new") if isinstance(body, dict) else None
        if isinstance(body, dict):
            last_upload_ms = max(last_upload_ms, body.get("server_time_ms") or 0)
        if token == args.second_token:
            second.append((status, body))
        elif pending_after is None:
            ring = _ring_of(http.ring_status(args.token)[1])
            if ring and ring["decode"]["pending"]:
                pending_after = i
    stored = sum(1 for s in answers if s == 200)
    report.check(stored == len(plan), f"every batch answers 200 ({stored} of {len(plan)})")

    status, body = http.post_batch(args.token, plan[0].body)
    report.check(status == 200 and isinstance(body, dict) and body.get("status") == "duplicate"
                 and isinstance(first_new, int) and body.get("new") == first_new,
                 f're-posting a batch gives "duplicate" with its stored count (HTTP {status}, '
                 f'{_shown(body.get("status")) if isinstance(body, dict) else "?"}, new = '
                 f'{_shown(body.get("new")) if isinstance(body, dict) else "?"}, first answer new = '
                 f'{_shown(first_new)})')

    received = sum(b.get("received", 0) for s, b in second if isinstance(b, dict))
    new = sum(b.get("new", 0) for s, b in second if isinstance(b, dict))
    report.check(bool(second) and all(s == 200 for s, _ in second) and received > 0 and new == 0,
                 f"a second token posting the same records gives new = {new} ({len(second)} batches, "
                 f"{received} records)")

    report.check(pending_after is not None, f"status shows pending (after upload {pending_after})")
    done, waited = wait_for_decode(http, args.token, last_upload_ms)
    report.check(done is not None and done["last_error"] is None,
                 f"status then shows last_ok, decode.pending false (after {waited:.0f} s"
                 + (", last_error is set: see GET /api/ring/v1/status)" if done and done["last_error"] else ")"))

    status, ring = http.call("GET", f"{RING_API}/rings/{SERIAL}", args.token)
    try:
        after, unread = local_view(directory), "no ring"
    except sqlite3.Error as e:  # the server was killed while it wrote (the doc's kill between batches)
        after, unread = None, f"its database cannot be read: {e}"
    report.check(status == 200 and after is not None and server_view(ring) == after,
                 f"the uploads are in {directory}: the server's ring view matches its database "
                 f"({_described(after) if after else unread})")

    _check_pages(http, api_token, synthetic, args.nights, report)
    passed = sum(report.results)
    print(f"RESULT: {passed} PASS, {len(report.results) - passed} FAIL")
    return 0 if all(report.results) else 1


def register(http: Http, token: str) -> Tuple[int, Any]:
    """Registration as the app sends it (endpoint 3). A ring that has a start keeps it."""
    from zoneinfo import ZoneInfo

    offset_s = int(datetime.now(ZoneInfo(ZONE)).utcoffset().total_seconds())
    body = json.dumps({"hardware_id": None, "firmware": None, "bootloader": None, "api": None,
                       "tz": ZONE, "utc_offset_s": offset_s}).encode()
    return http.call("PUT", f"{RING_API}/rings/{SERIAL}", token, body, "application/json")


def wait_for_decode(http: Http, token: str, after_ms: int) -> Tuple[Optional[dict], float]:
    """
    The ring's decode object once a run that saw every upload has finished; None after DECODE_WAIT_S, or at once
    when the server cannot be reached.
    """
    began = time.monotonic()
    while True:
        status, body = http.ring_status(token)
        ring = _ring_of(body)
        decode = ring["decode"] if ring else None
        if decode and not decode["pending"] and (decode["last_ok_at_ms"] or 0) >= after_ms:
            return decode, time.monotonic() - began
        if status == 0 or time.monotonic() - began > DECODE_WAIT_S:
            return None, time.monotonic() - began
        time.sleep(2)


def _check_pages(http: Http, token: str, synthetic, nights: int, report: Report) -> None:
    """Step b, the phone's Today and Sleep screens, through the /api/app/v1 routes they call."""
    newest = synthetic.truth.nights[-1].day.isoformat()
    status, day = http.call("GET", f"{APP_API}/today", token)
    day = day if status == 200 and isinstance(day, dict) else {}
    report.check(day.get("day") == newest, "Today opens on the newest ring day "
                 f"(GET {APP_API}/today: {_shown(day.get('day') or status)}; ring: {newest})")
    _check_tiles(day, nights, report)
    _check_temperature(http, token, synthetic, report)

    status, night = http.call("GET", f"{APP_API}/night/latest", token)
    night = night if status == 200 and isinstance(night, dict) else {}
    main = night.get("session") if isinstance(night.get("session"), dict) else {}
    hr, hrv = (sum(v is not None for v in (main.get(k) or {}).get("v", [])) for k in ("heart_rate", "hrv"))
    report.check(night.get("day") == newest and main.get("source") == "ring" and main.get("is_main") is True
                 and hr > 0 and hrv > 0,
                 f"Sleep shows the ring night of {_shown(night.get('day') or status)} with its two charts "
                 f"(GET {APP_API}/night/latest: {hr} heart-rate and {hrv} HRV points)")
    totals = {t.get("id") for t in main.get("totals", []) if isinstance(t, dict)}
    stages = [m for m in STAGE_TOTALS if m in totals]
    report.check(bool(main) and not stages, "Sleep shows no deep, REM or light sleep for the ring night "
                 f"({', '.join(stages) or 'none'} of its totals)")


def _check_temperature(http: Http, token: str, synthetic, report: Report) -> None:
    """
    The ring's temperature readings (0x46, 0x75) were decoded for every rehearsed night: each night has a skin
    temperature in the daily series of its metric screen (GET /api/app/v1/metric/body.skin_temp). The Today
    tile needs 7 earlier nights; this needs none.
    """
    days = [n.day.isoformat() for n in synthetic.truth.nights]
    # shortcut: the screen's longest span is 365 days, so a rehearsal of more nights fails this check; none does.
    span = next((n for n in (30, 90, 365) if n >= len(days)), 365)
    status, body = http.call("GET", f"{APP_API}/metric/{SKIN_TEMP}?end={days[-1]}&days={span}", token)
    series = body.get("series") if status == 200 and isinstance(body, dict) else None
    values = {}
    if isinstance(series, dict) and isinstance(series.get("v"), list) and isinstance(series.get("start"), str):
        try:
            start = date.fromisoformat(series["start"])
        except ValueError:
            start = None
        if start is not None:
            values = {(start + timedelta(days=i)).isoformat(): v for i, v in enumerate(series["v"])}
    found = [d for d in days if isinstance(values.get(d), (int, float))]
    report.check(len(found) == len(days), f"the ring's temperature readings give a skin temperature for every ring "
                 f"night (GET {APP_API}/metric/{SKIN_TEMP}: {len(found)} of {len(days)} nights)")


def _check_tiles(day: dict, nights: int, report: Report) -> None:
    """F3: which Today tiles a ring-only day fills with its own value; the three Oura scores stay empty."""
    sections = {x.get("kind"): x for x in day.get("sections", []) if isinstance(x, dict)}
    tiles = {t.get("id"): t for t in sections.get("tiles", {}).get("items", []) if isinstance(t, dict)}

    def own_value(tid: str):
        tile = tiles.get(tid, {})
        return tile.get("value") if tile.get("source") == tid else None

    filled = [t for t in FILLED_TILES if own_value(t) is None]
    empty = [t for t in EMPTY_TILES if own_value(t) is not None]
    scores = [_shown(x.get("kind")) for x in sections.get("verdict", {}).get("scores", [])
              if isinstance(x, dict) and x.get("value") is not None]
    # The temperature tile falls back to the raw deviation, which needs TEMP_BASELINE_MIN earlier ring nights.
    want_temp = nights >= TEMP_FALLBACK_FIRST_NIGHT
    temp = tiles.get(TEMP_TILE, {})
    has_temp = temp.get("source") == TEMP_FALLBACK_TILE and temp.get("value") is not None
    ok = bool(day) and not filled and not empty and not scores and has_temp == want_temp
    report.check(ok, "Today shows the ring tiles of F3 (filled: "
                 + ", ".join(f"{t}={_shown(own_value(t))}" for t in FILLED_TILES)
                 + f"; empty: {', '.join(EMPTY_TILES)}; Oura scores empty; {TEMP_TILE} from {TEMP_FALLBACK_TILE} "
                 + f"{'present' if has_temp else 'empty'}, expected {'present' if want_temp else 'empty'} "
                 + f"for {nights} nights)"
                 + (f"; NOT FILLED {filled}" if filled else "") + (f"; NOT EMPTY {empty}" if empty else "")
                 + (f"; SCORES {scores}" if scores else ""))


# --- command line ------------------------------------------------------------------------------------

def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(prog="python -m backend.src.devtools.ring_rehearsal",
                                     description=__doc__.split("\n\n")[0])
    commands = parser.add_subparsers(dest="command", required=True)
    p = commands.add_parser("prepare", help="import the synthetic export and authorise the ring (no server running)")
    p.add_argument("--data-dir", required=True)
    r = commands.add_parser("run", help="upload over HTTP to the scratch server and run the checks")
    r.add_argument("--data-dir", required=True)
    r.add_argument("--url", required=True, help="the scratch server, e.g. http://127.0.0.1:27537")
    r.add_argument("--token", required=True, help="a device token of the scratch instance (cor1_...)")
    r.add_argument("--second-token", required=True, help="the token of a second device, for the new = 0 check")
    r.add_argument("--nights", type=int, default=5)
    _SECRETS[:] = [s for s in (os.environ.get(API_TOKEN_ENV),) if s]  # before argparse, which may print an error
    args = parser.parse_args(argv)
    _SECRETS.extend(s for s in (getattr(args, "token", None), getattr(args, "second_token", None)) if s)
    if args.command == "prepare":
        return prepare(args.data_dir)
    return run(args)


if __name__ == "__main__":
    sys.stdout, sys.stderr = _Masked(sys.stdout), _Masked(sys.stderr)  # every message, tracebacks included
    sys.exit(main())
