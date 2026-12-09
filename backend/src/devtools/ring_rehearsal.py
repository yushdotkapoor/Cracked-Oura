"""
The ring rehearsal (design v3 section J, WP8; amendment 1 J-1): synthetic ring records through the real upload
path, against a scratch instance only. docs/ring-rehearsal.md has the whole command sequence.

    python -m backend.src.devtools.ring_rehearsal prepare --data-dir D
    CRACKED_OURA_API_TOKEN=... python -m backend.src.devtools.ring_rehearsal run --data-dir D \\
        --url http://127.0.0.1:PORT --token cor1_... --second-token cor1_... --nights 5

`prepare` runs while no server uses D. It refuses unless D's role marker says "scratch" and D is not the default
data directory (the one a live instance uses); it sets CRACKED_OURA_DATA_DIR before any backend module is imported
(the database path is fixed at import), takes the server lock, imports the synthetic export and authorises
SYNTHETIC0001 in-process with `store.authorise_ring`. Run again on a ring with readings, it is the re-import check.

`run` refuses unless D passes the same two checks and the server at --url reports role "scratch" through the API.
It then registers the ring and uploads the generator's batches over HTTP only, and prints PASS or FAIL for each
check of step b. It never imports the database module and writes nothing to the database itself. There is no
option to post to a live instance: the role is asked with the launch token (CRACKED_OURA_API_TOKEN, which the
Today and Sleep checks need anyway; a live instance's device tokens are bound to a client certificate), and a
server that does not answer role "scratch" gets nothing but that one GET, never a device token.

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
import sqlite3
import sys
import time
import urllib.error
import urllib.request
from contextlib import closing
from datetime import date, datetime, timedelta, timezone
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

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
# F3: the Today tiles a ring-only day fills, and those it leaves empty (temperature: see _check_tiles).
FILLED_TILES = ("night.average_hrv", "night.lowest_heart_rate", "night.total_sleep", "night.efficiency",
                "night.latency")
EMPTY_TILES = ("night.deep_sleep", "night.rem_sleep", "night.average_breath", "activity.steps",
               "readiness.temperature_deviation")
TEMP_FALLBACK_TILE = "body.skin_temp_deviation"
TEMP_FALLBACK_FIRST_NIGHT = 8   # raw_metrics.TEMP_BASELINE_MIN earlier nights of the ring's era, plus this one
NO_STAGES_TEXT = "Stages are not available for this night."   # frontend StageBreakdown.tsx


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
        with open(directory / MARKER_NAME, "rb") as f:
            raw = f.read(65)
    except OSError:
        return None
    word = raw.strip() if len(raw) <= 64 else b""
    return word.decode("ascii") if word in (b"live", b"scratch") else None


def scratch_dir(text: str) -> Path:
    """The resolved data directory, or Refused when it is a default (live) directory or not marked scratch."""
    directory = Path(text).expanduser().resolve()
    if directory in live_dirs():
        raise Refused(f"{directory} is the default data directory, the one a live instance uses. The rehearsal "
                      "never runs there, whatever its marker says.")
    marker = _marker(directory)
    if marker != "scratch":
        said = f'says "{marker}"' if marker else "is missing or not valid"
        raise Refused(f'the role marker of {directory} {said}; the rehearsal needs "scratch". For a new scratch '
                      f"directory: CRACKED_OURA_DATA_DIR={directory} python -m backend.src.cli ring init-role scratch")
    return directory


# --- Ring rows (the re-import check and the crash tests) ----------------------------------------------

# Every row the ring owns, without the columns that hold this server's clock or its run bookkeeping
# (received_at_ms, run times, lock stops, request counts) and with row ids replaced by what they point to, so that
# two data directories that received the same batches can be compared.
RING_ROW_QUERIES = {
    "ring_device": "SELECT serial, hardware_id, firmware_version, bootloader_version, api_version, created_at_ms, "
                   "registered_at_ms, cutover_utc_ms, cutover_at, cutover_clamped_from_ms, end_utc_ms, end_at, "
                   "battery_percent, battery_at_ms FROM ring_device ORDER BY serial",
    "ring_upload_batch": "SELECT batch_id, device_id, session_id, session_seq, final, captured_at_ms, record_count, "
                         "new_count, max_ring_ms, body_sha256, cursor_start_ms, cursor_end_ms, header "
                         "FROM ring_upload_batch ORDER BY batch_id",
    "ring_record": "SELECT r.tag, r.ring_ms, r.body, r.ctl, r.flags, b.batch_id, r.seq FROM ring_record r "
                   "JOIN ring_upload_batch b ON b.id = r.batch_pk ORDER BY r.tag, r.ring_ms, r.body",
    "ring_phone_anchor": "SELECT a.ring_ms, a.unix_ms, b.batch_id FROM ring_phone_anchor a "
                         "JOIN ring_upload_batch b ON b.id = a.batch_pk ORDER BY a.ring_ms, a.unix_ms",
    "ring_timezone": "SELECT t.at_ms, t.tz_name, t.utc_offset_s, t.device_id, b.batch_id FROM ring_timezone t "
                     "LEFT JOIN ring_upload_batch b ON b.id = t.batch_pk ORDER BY t.ring_id, t.at_ms",
    "ring_decode_state": "SELECT s.ring_id, s.decoder_version, s.pending, b.batch_id, s.redecode_from_ms, "
                         "s.failed_chunks, s.last_error, s.undated_records, s.outside_interval_records, "
                         "s.approx_dated_records, s.ambiguous_records, s.collided_rows, s.collided_by_chunk, "
                         "s.zone_data_version, s.undated_windows, s.far_windows FROM ring_decode_state s "
                         "LEFT JOIN ring_upload_batch b ON b.id = s.last_batch_pk ORDER BY s.ring_id",
    "ring_decode_error": "SELECT r.tag, r.ring_ms, r.body, e.decoder_version, e.error FROM ring_decode_error e "
                         "JOIN ring_record r ON r.id = e.record_id ORDER BY r.tag, r.ring_ms, r.body",
    "heart_rate": "SELECT * FROM heart_rate WHERE ring_id IS NOT NULL ORDER BY timestamp",
    "temperature": "SELECT * FROM temperature WHERE ring_id IS NOT NULL ORDER BY timestamp",
    "ring_battery": "SELECT * FROM ring_battery WHERE ring_id IS NOT NULL ORDER BY timestamp",
    "sleep_session": "SELECT * FROM sleep_session WHERE id LIKE 'ring-%' ORDER BY id",
}


def ring_rows(conn: sqlite3.Connection) -> Dict[str, List[tuple]]:
    return {table: conn.execute(sql).fetchall() for table, sql in RING_ROW_QUERIES.items()}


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

    if Path(database.BASE_DIR).resolve() != directory:  # the database module was loaded before, elsewhere
        raise Refused(f"this process opened the database in {database.BASE_DIR}, not in {directory}.")
    if role.read_role() != "scratch":
        raise Refused(f'the role marker of {directory} does not say "scratch".')
    role.take_server_lock()  # SystemExit with a message while a server (or another tool) uses the directory
    print(f"prepare: data directory {directory}, role scratch; the server lock is taken.")

    from backend.src.devtools import synthetic_export
    from backend.src.ring import db, store

    database.init_db()
    with closing(db.connect()) as conn:
        row = conn.execute("SELECT r.created_at_ms, r.registered_at_ms, r.cutover_utc_ms, t.tz_name FROM ring_device r "
                           "LEFT JOIN ring_timezone t ON t.ring_id = r.id AND t.at_ms = r.cutover_utc_ms "
                           "AND t.batch_pk IS NULL WHERE r.serial = ?", (SERIAL,)).fetchone()
        newest = conn.execute("SELECT MAX(timestamp) FROM heart_rate WHERE ring_id IS NOT NULL").fetchone()[0]
        before = ring_rows(conn)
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
    days = (export_end - export_first).days + 1
    synthetic_export.seed_data_dir(str(directory), days=days, end=export_end, seed=SEED)
    print(f"prepare: imported the synthetic export, {export_first} to {export_end} ({days} days).")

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


# --- run ---------------------------------------------------------------------------------------------

class Http:
    """
    JSON over HTTP with urllib, never through a proxy. Each call returns (status, parsed body or None); status 0
    when the server cannot be reached (a killed server is a FAIL of the checks, not a traceback).
    """

    def __init__(self, base_url: str) -> None:
        self.base = base_url.rstrip("/")
        self.opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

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
        raise Refused(f'the server at {http.base} reports role "{body.get("role")}", not "scratch"; nothing was sent.')
    return body["role"]


def _why(body: Any) -> str:
    """", <error code or detail>" of an error body; "" without one."""
    why = (body.get("code") or body.get("detail")) if isinstance(body, dict) else None
    return f", {why}" if isinstance(why, str) else ""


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


def run(args: argparse.Namespace) -> int:
    scratch_dir(args.data_dir)
    api_token = os.environ.get(API_TOKEN_ENV, "")
    if not api_token:
        raise Refused(f"set {API_TOKEN_ENV} to the launch token the server was started with: the Today and Sleep "
                      "checks read the dashboard's own endpoints, which a device token may not.")
    if args.token == args.second_token:
        raise Refused("--second-token must be the token of another device.")
    if args.nights < 1:
        raise Refused("--nights must be at least 1.")
    http = Http(args.url)
    server_role(http, api_token)
    report = Report()
    report.check(True, f'the server at {http.base} reports role "scratch"')

    status, ring = http.call("GET", f"{RING_API}/rings/{SERIAL}", args.token)
    if status != 200 or not isinstance(ring, dict) or ring.get("cutover_utc_ms") is None:
        raise Refused(f"ring {SERIAL} could not be read with --token, or has no start (HTTP {status}{_why(ring)}); "
                      "run `prepare` first, and check the token.")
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
    answers, second, pending_after, last_upload_ms = [], [], None, 0
    for i, planned in enumerate(plan, 1):
        token = args.second_token if is_second_device(synthetic, planned) else args.token
        status, body = http.post_batch(token, planned.body)
        answers.append(status)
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
                 and body.get("new") == 0,
                 f're-posting a batch gives "duplicate" (HTTP {status}, '
                 f'{body.get("status") if isinstance(body, dict) else body}, new = '
                 f'{body.get("new") if isinstance(body, dict) else "?"})')

    received = sum(b.get("received", 0) for s, b in second if isinstance(b, dict))
    new = sum(b.get("new", 0) for s, b in second if isinstance(b, dict))
    report.check(bool(second) and all(s == 200 for s, _ in second) and received > 0 and new == 0,
                 f"a second token posting the same records gives new = {new} ({len(second)} batches, "
                 f"{received} records)")

    report.check(pending_after is not None, f"status shows pending (after upload {pending_after})")
    done, waited = wait_for_decode(http, args.token, last_upload_ms)
    report.check(done is not None and done["last_error"] is None,
                 f"status then shows last_ok, decode.pending false (after {waited:.0f} s"
                 + (f", last_error {done['last_error']})" if done and done["last_error"] else ")"))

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
    """Step b, the Today and Sleep pages, through the endpoints they call (docs/ring-rehearsal.md)."""
    newest = synthetic.truth.nights[-1].day.isoformat()
    status, day = http.call("GET", "/api/day/latest", token)
    day = day if status == 200 and isinstance(day, dict) else {}
    report.check(day.get("day") == newest, "Today opens on the newest ring day "
                 f"(GET /api/day/latest: {day.get('day') or status}; ring: {newest})")
    _check_tiles(day, nights, report)

    status, night = http.call("GET", "/api/nights/latest", token)
    night = night if status == 200 and isinstance(night, dict) else {}
    main = next((s for s in night.get("sessions", []) if s.get("is_main")), {})
    hr, hrv = len(main.get("heart_rate", [])), len(main.get("hrv", []))
    report.check(night.get("day") == newest and str(main.get("id", "")).startswith(f"ring-{SERIAL}-")
                 and hr > 0 and hrv > 0,
                 f"Sleep shows the ring night of {night.get('day') or status} with its two charts "
                 f"(GET /api/nights/latest: {hr} heart-rate and {hrv} HRV points)")
    summary = main.get("summary", {})
    stages = {k: summary.get(k, "missing") for k in ("deep_s", "rem_s", "light_s")}
    report.check(bool(main) and all(v is None for v in stages.values()),
                 f'Sleep shows "{NO_STAGES_TEXT}" (deep, REM and light are {list(stages.values())})')


def _check_tiles(day: dict, nights: int, report: Report) -> None:
    """F3: which Today tiles a ring-only day fills; the three Oura scores stay empty."""
    metrics = day.get("metrics", {})
    filled = [t for t in FILLED_TILES if metrics.get(t) is None]
    empty = [t for t in EMPTY_TILES if metrics.get(t) is not None]
    scores = [k for k, v in day.get("scores", {}).items() if v.get("score") is not None]
    # The temperature tile falls back to the raw deviation, which needs TEMP_BASELINE_MIN earlier ring nights.
    want_temp = nights >= TEMP_FALLBACK_FIRST_NIGHT
    has_temp = metrics.get(TEMP_FALLBACK_TILE) is not None
    ok = bool(day) and not filled and not empty and not scores and has_temp == want_temp
    report.check(ok, "Today shows the ring tiles of F3 (filled: "
                 + ", ".join(f"{t}={metrics.get(t)}" for t in FILLED_TILES)
                 + f"; empty: {', '.join(EMPTY_TILES)}; Oura scores empty; {TEMP_FALLBACK_TILE} "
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
    args = parser.parse_args(argv)
    if args.command == "prepare":
        return prepare(args.data_dir)
    return run(args)


if __name__ == "__main__":
    sys.exit(main())
