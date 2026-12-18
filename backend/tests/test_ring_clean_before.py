"""
PKG-7a's server part, rule CLEAN: `ring_device.clean_before_ms`, what may set it (registration and
`cli ring set-clean-before`) and what never does, and the server's clock on the ring object.

Every time, counter and record is invented.
"""

import re
import sqlite3
from datetime import datetime, timedelta, timezone
from pathlib import Path

import pytest
from fastapi.testclient import TestClient
from sqlalchemy import create_engine, event, inspect
from sqlalchemy import text as sql

from backend.src import cli, database
from backend.src.migrations import run_migrations
from backend.src.models import Base
from backend.src.ring import layouts, store, wire

from test_ring_api import BASE, REAL, api, assert_error, put_verified
from test_ring_cli import env, run
from test_ring_reset import NEW_SHA, pending, reported, t
from test_ring_store import (
    CREATED,
    DAY,
    DEVICE,
    HOUR,
    LISBON,
    NOW,
    OTHER,
    SECOND,
    SERIAL,
    authorise,
    make_body,
    make_header,
    ms,
    one,
    rec,
    register,
    rows,
    snapshot,
    tx,
)

# The fixtures of the other ring tests, imported so pytest finds them here.
SHARED_FIXTURES = (api, env, t)

SKEW = 300_000
CLEAN = NOW - HOUR


def stored():
    return one("SELECT clean_before_ms FROM ring_device WHERE serial = ?", (SERIAL,))[0]


def clean_times():
    return dict(rows("SELECT serial, clean_before_ms FROM ring_device"))


def offer(clean, phone_now, now=NOW, device=DEVICE):
    with tx() as conn:
        store.register_ring(
            conn,
            SERIAL,
            {},
            LISBON,
            now,
            device_id=device,
            clean_before_ms=clean,
            phone_now_ms=phone_now,
        )


# --- the column -------------------------------------------------------------------------------------


def test_the_migration_adds_the_column_once_and_keeps_the_rows(tmp_path):
    path = (
        tmp_path / "copy.db"
    )  # a database of its own: the session's shared one is never altered
    engine = create_engine(f"sqlite:///{path}")
    Base.metadata.create_all(engine)
    run_migrations(engine)
    conn = sqlite3.connect(path, isolation_level=None)
    try:
        conn.execute("ALTER TABLE ring_device DROP COLUMN clean_before_ms")
        conn.execute(
            "INSERT INTO ring_device (serial, created_at_ms, cutover_utc_ms) VALUES (?, 1, 2)",
            (SERIAL,),
        )

        first = run_migrations(engine)
        assert (
            first["added_columns"] == ["ring_device.clean_before_ms"]
            and first["errors"] == []
        )
        row = "SELECT serial, created_at_ms, cutover_utc_ms, clean_before_ms FROM ring_device"
        assert conn.execute(row).fetchall() == [(SERIAL, 1, 2, None)]

        store.register_ring(
            conn, SERIAL, {}, LISBON, NOW, clean_before_ms=CLEAN, phone_now_ms=NOW
        )
        again = run_migrations(engine)
        assert again["added_columns"] == [] and again["errors"] == []
        assert conn.execute(row).fetchall() == [(SERIAL, 1, 2, CLEAN)]
    finally:
        conn.close()
        engine.dispose()


def update_script_pattern():
    """The grep of deploy/update.sh over the journal: a line that matches makes it roll back."""
    script = Path(__file__).resolve().parents[2] / "deploy" / "update.sh"
    (pattern,) = re.findall(r"\| grep -E '([^']+)' \| head", script.read_text())
    return re.compile(pattern)


def test_the_server_does_not_start_without_the_column_and_starts_once_it_is_added(
    app, tmp_path, monkeypatch, caplog
):
    path = tmp_path / "old.db"
    engine = create_engine(f"sqlite:///{path}")
    Base.metadata.create_all(engine)
    with engine.begin() as conn:
        conn.execute(sql("ALTER TABLE ring_device DROP COLUMN clean_before_ms"))
        conn.execute(
            sql("INSERT INTO ring_device (serial, created_at_ms) VALUES ('X', 1)")
        )
    engine.dispose()
    denying = [True]

    @event.listens_for(engine, "connect")
    def refuse_the_alter(connection, _record):
        def authorizer(action, _database, table, *_rest):
            refused = action == sqlite3.SQLITE_ALTER_TABLE and table == "ring_device"
            return sqlite3.SQLITE_DENY if refused and denying else sqlite3.SQLITE_OK

        connection.set_authorizer(authorizer)

    def state():
        with engine.connect() as conn:
            names = [c["name"] for c in inspect(conn).get_columns("ring_device")]
            kept = conn.execute(sql("SELECT serial FROM ring_device")).scalars().all()
        return "clean_before_ms" in names, kept

    monkeypatch.setattr(database, "engine", engine)
    try:
        # As uvicorn starts it: the lifespan ends before any request is answered.
        with pytest.raises(RuntimeError, match="ring_device.clean_before_ms") as failed:
            with TestClient(app) as client:
                client.get("/api/health")
        for advice in ("no ring upload can be stored", "free disk space", "restart"):
            assert advice in str(failed.value)
        assert state() == (False, ["X"])
        logged = [r.getMessage() for r in caplog.records]
        alter = "Could not add column ring_device.clean_before_ms: DatabaseError"
        assert alter in logged and update_script_pattern().search(alter)
        assert any("Failed to initialize database" in m for m in logged)

        denying.clear()
        with TestClient(app) as client:
            assert client.get("/api/health").status_code == 200
        assert state() == (True, ["X"])
    finally:
        engine.dispose()


# --- registration: store.register_ring --------------------------------------------------------------


@pytest.mark.parametrize("registered", [False, True], ids=["first", "again"])
@pytest.mark.parametrize(
    "clean, phone_now, kept",
    [
        (CLEAN, NOW + SKEW, True),
        (CLEAN, NOW - SKEW, True),
        (CLEAN, NOW + SKEW + 1, False),
        (CLEAN, NOW - SKEW - 1, False),
        (NOW, NOW, True),
        (NOW + 1, NOW, False),
        (NOW + 1, NOW + SKEW, False),  # the server's clock decides, not the phone's
        (0, NOW, True),
        (None, NOW, False),
        (CLEAN, None, False),
        (None, None, False),
    ],
)
def test_registration_stores_a_clean_time_only_inside_its_bounds(
    env, registered, clean, phone_now, kept
):
    """On both branches of register_ring: a ring without a start, and one that already has it."""
    if registered:
        register()
    else:
        authorise()
    offer(clean, phone_now)
    assert stored() == (clean if kept else None)
    assert (
        one("SELECT cutover_utc_ms FROM ring_device")[0] is not None
    )  # a refused value refuses nothing else


@pytest.mark.parametrize(
    "first, second", [(CLEAN, CLEAN - 1), (CLEAN, CLEAN + 1), (0, CLEAN)]
)
def test_a_stored_clean_time_never_moves(env, first, second):
    register()
    offer(first, NOW)
    offer(second, NOW)
    offer(None, None)
    assert stored() == first


def test_a_recorded_reset_lets_the_next_registration_replace_it_under_the_same_checks(
    env,
):
    register()
    offer(CLEAN, NOW)
    with tx() as conn:
        store.record_reset(conn, SERIAL, DEVICE, DEVICE, NOW)
    for clean, phone_now in (
        (NOW, NOW + SKEW + 1),
        (NOW + 1, NOW),
        (None, NOW),
        (NOW, None),
    ):
        offer(clean, phone_now)
        assert stored() == CLEAN
    offer(NOW, NOW + SKEW)
    assert stored() == NOW
    with tx() as conn:
        store.clear_reset(conn, SERIAL)
    offer(CLEAN, NOW)
    assert stored() == NOW


@pytest.mark.parametrize("stored_before", [CLEAN, None])
@pytest.mark.parametrize("late, kept", [(SKEW, True), (SKEW + 1, False)])
def test_while_a_reset_is_recorded_the_clean_time_is_at_most_5_min_after_it(
    env, stored_before, late, kept
):
    """Also when none was stored yet: the record says when the buffer was emptied at the latest."""
    register()
    offer(stored_before, NOW)
    with tx() as conn:
        store.record_reset(conn, SERIAL, DEVICE, DEVICE, NOW)
    later = NOW + DAY
    offer(NOW + late, later, now=later)
    assert stored() == (NOW + late if kept else stored_before)


@pytest.mark.parametrize("stored_before", [CLEAN, None])
@pytest.mark.parametrize("reporter", [DEVICE, "cli"])
def test_while_a_reset_is_recorded_only_the_repair_device_stores_a_clean_time(
    env, stored_before, reporter
):
    """The record names two devices: the one that reported the reset, and the one that may set the ring up again."""
    register()
    offer(stored_before, NOW)
    with tx() as conn:
        store.record_reset(conn, SERIAL, reporter, SECOND, NOW)
    offer(NOW, NOW, device=DEVICE)
    assert stored() == stored_before
    offer(NOW, NOW, device=SECOND)
    assert stored() == NOW


def test_registration_writes_only_its_own_rings_clean_time(env):
    authorise(OTHER)
    register()
    offer(CLEAN, NOW)
    assert clean_times() == {OTHER: None, SERIAL: CLEAN}


def test_set_cutover_and_end_ownership_leave_the_clean_time(env):
    register()
    offer(CLEAN, NOW)
    with tx() as conn:
        store.set_cutover(conn, SERIAL, CREATED + DAY, NOW)
        store.end_ownership(conn, SERIAL, CREATED + 2 * DAY, NOW, force=False)
    assert one(
        "SELECT cutover_utc_ms, end_utc_ms, clean_before_ms FROM ring_device"
    ) == (
        CREATED + DAY,
        CREATED + 2 * DAY,
        CLEAN,
    )


# --- registration: PUT rings/{serial} ---------------------------------------------------------------


def test_the_put_stores_the_clean_time_and_every_ring_object_serves_it_with_the_servers_clock(
    api,
):
    _, client = api.device()
    api.authorise()
    ring = api.register(client, clean_before_ms=CLEAN, phone_now_ms=NOW + SKEW).json()
    assert (ring["clean_before_ms"], ring["server_now_ms"]) == (CLEAN, NOW)
    api.clock.now = NOW + DAY
    later = client.get(f"{BASE}/rings/{REAL}").json()
    assert (later["clean_before_ms"], later["server_now_ms"]) == (CLEAN, NOW + DAY)


def test_a_put_without_the_new_keys_changes_nothing_else_and_leaves_the_clean_time(api):
    _, client = api.ready()
    before = snapshot()
    ring = api.register(client).json()
    assert (
        ring["clean_before_ms"] is None and snapshot() == before
    )  # the same PUT again, as an older phone sends it
    assert (
        api.register(client, clean_before_ms=None, phone_now_ms=None).status_code == 200
    )
    assert snapshot() == before
    api.register(client, clean_before_ms=CLEAN, phone_now_ms=NOW)
    assert api.register(client).json()["clean_before_ms"] == CLEAN


@pytest.mark.parametrize("name", ["clean_before_ms", "phone_now_ms"])
@pytest.mark.parametrize("value", [-1, 1.5, "1", True, [1]])
def test_the_put_refuses_a_malformed_time(api, name, value):
    _, client = api.ready()
    before = snapshot()
    assert_error(
        api.register(
            client, **{"clean_before_ms": CLEAN, "phone_now_ms": NOW, name: value}
        ),
        400,
        "bad_body",
    )
    assert snapshot() == before


def test_the_re_pair_after_a_controlled_reset_replaces_it_while_the_record_stands(t):
    first = {"clean_before_ms": CLEAN, "phone_now_ms": NOW}
    second = {"clean_before_ms": NOW, "phone_now_ms": NOW}
    assert t.api.register(t.old, **first).json()["clean_before_ms"] == CLEAN
    assert t.api.register(t.new, **second).json()["clean_before_ms"] == CLEAN
    reported(t)
    assert t.api.register(t.new, **second).json()["clean_before_ms"] == NOW


def test_once_the_new_key_is_proved_the_record_is_gone_and_the_clean_time_stays(t):
    """The order matters to WP-RP: `key/verified` clears the reset record, so a PUT after it replaces nothing."""
    assert (
        t.api.register(t.old, clean_before_ms=CLEAN, phone_now_ms=NOW).json()[
            "clean_before_ms"
        ]
        == CLEAN
    )
    pending(t)
    assert put_verified(t.new, NEW_SHA).status_code == 204
    assert (
        t.api.register(t.new, clean_before_ms=NOW, phone_now_ms=NOW).json()[
            "clean_before_ms"
        ]
        == CLEAN
    )


# --- cli ring set-clean-before ----------------------------------------------------------------------

ZERO = ms(2027, 1, 5, 9)  # the ring's counter zero, in the phone's clock
RESET = ms(2027, 1, 6, 11)  # the buffer was emptied
FIRST = RESET + 99_000 - ZERO  # the counter at the first record after it
OWN_S = (
    ms(2027, 1, 6, 12) // 1000
)  # the second the phone set the clock to in the first session
OWN = OWN_S * 1000 - ZERO  # the counter at that session's own clock record
BOUND = RESET + 99_000 - HOUR
YEAR_2020 = 1_577_836_800_000
TYPED = ("--at-ms", str(YEAR_2020))


def noted(at_ms, hours=-8):
    """--reset-at with this instant, written in the zone `hours` from UTC."""
    at = datetime(1970, 1, 1, tzinfo=timezone.utc) + timedelta(milliseconds=at_ms)
    return ("--reset-at", at.astimezone(timezone(timedelta(hours=hours))).isoformat())


# The reset noted at the first record itself, so the first upload's own bound is what counts.
NOTE = noted(BOUND + HOUR)
WRITE = (*NOTE, "--write")
MODES = [(), NOTE, WRITE, TYPED, (*TYPED, *WRITE)]
MODE_IDS = ["print", "print noted", "write", "typed", "typed write"]
NO_OWN = (
    "the ring's first upload holds no clock record of its own (it took more than one read, or the ring did not log "
    "that session's clock), so the time of its first record after the reset is not known"
)


def clock_rec(ring_ms, unix_s):
    return rec(
        ring_ms, tag=layouts.TAG_TIME_SYNC, body=layouts.encode_time_anchor(unix_s)
    )


def upload(records, clock_s=OWN_S, received=NOW, **header_args):
    """One stored batch whose session set the ring's clock to `clock_s` (None: it did not)."""
    header = make_header(**header_args)
    if clock_s is not None:
        # As a phone sends it: at_ms has the milliseconds that the second lacks.
        at_ms = clock_s * 1000 + 437
        header["clock_set"] = {"unix_s": clock_s, "tz_byte": 0, "at_ms": at_ms}
    with tx() as conn:
        store.ingest(
            conn,
            DEVICE,
            "s" * 64,
            wire.parse_batch(make_body(header, records)),
            received,
        )


def set_clean(capsys, monkeypatch, *argv):
    r = run(capsys, monkeypatch, "ring", "set-clean-before", SERIAL, *argv)
    assert r.prompts == 0
    return r


def refused(capsys, monkeypatch, text, *argv):
    before = snapshot()
    r = set_clean(capsys, monkeypatch, *argv)
    assert (
        r.code == 1
        and r.out == ""
        and text in r.err
        and "Nothing was changed." in r.err
    )
    assert snapshot() == before


def first_upload():
    """
    A first fetch in filter order, so its smallest counter is not first. Beside the session's own clock record it
    holds one of another second, and a damaged one that no decoder reads.
    """
    register()
    upload(
        [
            rec(FIRST + 5_000),
            clock_rec(FIRST + 7_000, OWN_S - 1),
            rec(FIRST + 8_000, tag=layouts.TAG_TIME_SYNC, body=b"\x01"),
            clock_rec(OWN, OWN_S),
            rec(FIRST, tag=0x53),
            rec(OWN + 1_000),
        ]
    )
    return one("SELECT id FROM ring_upload_batch")[0]


def test_set_clean_before_works_the_time_out_from_the_first_upload(
    env, capsys, monkeypatch
):
    batch_pk = first_upload()
    # A later batch changes nothing, though it reaches further back and holds its own clock record.
    upload(
        [rec(1), clock_rec(OWN + DAY, OWN_S + DAY // 1000)], clock_s=OWN_S + DAY // 1000
    )
    before = snapshot()
    shown = set_clean(capsys, monkeypatch)
    assert shown.code == 0 and shown.err == "" and BOUND < RESET
    assert f"{BOUND} (2027-01-06 10:01:39 UTC)" in shown.out
    assert f"(batch {batch_pk})" in shown.out
    assumption = "assumes the ring wrote that record within an hour of its reset"
    assert assumption in shown.out and "Nothing was written." in shown.out
    assert snapshot() == before

    others = "SELECT cutover_utc_ms, cutover_at, registered_at_ms, created_at_ms FROM ring_device"
    kept = one(others)
    r = set_clean(capsys, monkeypatch, *WRITE)
    assert r.code == 0 and r.err == "" and stored() == BOUND
    assert f"now set to {BOUND} (2027-01-06 10:01:39 UTC)" in r.out
    assert assumption in r.out and "Nothing was written" not in r.out
    assert one(others) == kept


@pytest.mark.parametrize("write", [(), NOTE, WRITE], ids=["print", "noted", "write"])
def test_only_write_holds_the_database_against_other_writers(
    env, capsys, monkeypatch, write
):
    """An upload's transaction, at the moment the command works the bound out."""
    first_upload()
    other = sqlite3.connect(database.DB_PATH, timeout=0, isolation_level=None)
    real, outcome = cli._clean_before_bound, []

    def bound(conn, ring_id):
        assert conn.in_transaction  # the preview reads one state of the database too
        found = real(conn, ring_id)
        try:
            other.execute("BEGIN IMMEDIATE")
            other.execute("UPDATE ring_device SET created_at_ms = created_at_ms")
            outcome.append("written")
        except sqlite3.OperationalError as e:
            outcome.append(str(e))
        return found

    monkeypatch.setattr(cli, "_clean_before_bound", bound)
    try:
        assert set_clean(capsys, monkeypatch, *write).code == 0
        if write == WRITE:
            assert outcome == ["database is locked"] and stored() == BOUND
        else:
            assert outcome == ["written"]
            other.execute("COMMIT")
            assert stored() is None
    finally:
        other.close()


def test_at_ms_sets_an_earlier_time_and_the_bound_itself_but_nothing_later(
    env, capsys, monkeypatch
):
    first_upload()
    late = "is later than an hour before the ring's first record after its reset"
    for write in ((), WRITE):
        for n in (BOUND + 1, RESET + 2 * HOUR):
            refused(capsys, monkeypatch, f"{n} {late}", "--at-ms", str(n), *write)
    for n in (BOUND, BOUND - DAY):
        before = snapshot()
        shown = set_clean(capsys, monkeypatch, "--at-ms", str(n))
        assert shown.code == 0 and "Nothing was written." in shown.out
        assert str(BOUND) in shown.out
        assert snapshot() == before
        r = set_clean(capsys, monkeypatch, "--at-ms", str(n), *WRITE)
        assert r.code == 0 and stored() == n and f"now set to {n} (" in r.out
        with tx() as conn:
            conn.execute("UPDATE ring_device SET clean_before_ms = NULL")


@pytest.mark.parametrize("write", [(), WRITE], ids=["print", "write"])
def test_at_ms_refuses_a_time_before_2020_as_seconds(env, capsys, monkeypatch, write):
    first_upload()
    for n in (YEAR_2020 - 1, BOUND // 1000, 0, -1):
        text = f"--at-ms {n} is before 2020: it looks like seconds, not milliseconds."
        refused(capsys, monkeypatch, text, "--at-ms", str(n), *write)
    assert set_clean(capsys, monkeypatch, *TYPED, *write).code == 0
    assert stored() == (YEAR_2020 if write else None)


@pytest.mark.parametrize("order", [1, -1], ids=["earlier first", "later first"])
def test_of_several_own_clock_records_the_latest_counter_gives_the_bound(
    env, capsys, monkeypatch, order
):
    register()
    own = [clock_rec(OWN, OWN_S), clock_rec(OWN + 900, OWN_S)][::order]
    upload([rec(FIRST), *own])
    assert set_clean(capsys, monkeypatch, *WRITE).code == 0
    assert stored() == BOUND - 900


def test_set_clean_before_reads_and_writes_only_the_named_ring(
    env, capsys, monkeypatch
):
    """The other ring's first batch is older and would give another time."""
    register(OTHER)
    upload([rec(FIRST - HOUR), clock_rec(OWN, OWN_S)], serial=OTHER)
    with tx() as conn:
        store.end_ownership(conn, OTHER, CREATED + 2 * HOUR, NOW, force=False)
    register(now=CREATED + 3 * HOUR)
    upload([rec(FIRST), clock_rec(OWN, OWN_S)])
    assert set_clean(capsys, monkeypatch, *WRITE).code == 0
    assert clean_times() == {OTHER: None, SERIAL: BOUND}


@pytest.mark.parametrize("argv", MODES, ids=MODE_IDS)
def test_set_clean_before_never_moves_a_stored_time(env, capsys, monkeypatch, argv):
    first_upload()
    offer(0, NOW)  # zero is a time too
    refused(capsys, monkeypatch, "it already has one, 0 (", *argv)


@pytest.mark.parametrize("argv", MODES, ids=MODE_IDS)
def test_set_clean_before_refuses_a_first_upload_that_does_not_show_the_reset(
    env, capsys, monkeypatch, argv
):
    refused(capsys, monkeypatch, "it is not authorised on this server", *argv)
    register()
    refused(capsys, monkeypatch, "the ring has uploaded nothing yet", *argv)


@pytest.mark.parametrize("argv", MODES, ids=MODE_IDS)
def test_set_clean_before_refuses_a_first_upload_not_read_from_the_start(
    env, capsys, monkeypatch, argv
):
    register()
    upload([rec(FIRST), clock_rec(OWN, OWN_S)], cursor_start=1)
    refused(
        capsys,
        monkeypatch,
        "the ring's first upload did not read it from the start",
        *argv,
    )


@pytest.mark.parametrize("argv", MODES, ids=MODE_IDS)
def test_set_clean_before_refuses_a_split_first_fetch_whose_second_part_arrived_first(
    env, capsys, monkeypatch, argv
):
    register()
    session = "00000000-0000-4000-8000-00000000000a"
    upload([rec(FIRST + 9_702_000), clock_rec(OWN, OWN_S)], session_id=session, seq=1)
    upload([rec(FIRST)], session_id=session, seq=0)
    text = (
        "the ring's first upload reached the server out of order, so the time of its first record after the reset "
        "is not known"
    )
    refused(capsys, monkeypatch, text, *argv)


@pytest.mark.parametrize("argv", MODES, ids=MODE_IDS)
@pytest.mark.parametrize(
    "case",
    ["two reads", "clock not set", "only damaged", "no records", "nonsense clock"],
)
def test_set_clean_before_refuses_a_first_upload_without_its_own_clock_record(
    env, capsys, monkeypatch, case, argv
):
    register()
    session = "00000000-0000-4000-8000-00000000000b"
    if case == "two reads":  # the own record came with the second read
        upload(
            [rec(FIRST), clock_rec(FIRST + 1, OWN_S - 60)], session_id=session, seq=0
        )
        upload(
            [rec(FIRST + 5_000), clock_rec(OWN, OWN_S)],
            session_id=session,
            seq=1,
            cursor_start=FIRST,
        )
    elif case == "clock not set":
        upload([rec(FIRST), clock_rec(OWN, OWN_S)], clock_s=None)
    elif case == "only damaged":
        upload([rec(FIRST), rec(OWN, tag=layouts.TAG_TIME_SYNC, body=b"\x01\x02\x03")])
    elif case == "no records":
        upload([])
    else:  # the bound would lie before 1970
        upload([rec(FIRST), clock_rec(OWN, 1)], clock_s=1)
    refused(capsys, monkeypatch, NO_OWN, *argv)


# --- --reset-at: the owner's note of the reset caps the clean time (z7i) ------------------------------


def test_write_needs_the_owners_note_of_the_reset(env, capsys, monkeypatch):
    first_upload()
    for argv in (("--write",), (*TYPED, "--write")):
        refused(capsys, monkeypatch, "--write needs --reset-at", *argv)
    for write in ((), ("--write",)):
        for text, says in (
            ("2027-01-06T11:00:00", "has no UTC offset"),
            ("yesterday", "is not an ISO 8601 time"),
            ("2019-12-31T23:59:59Z", "is before 2020: check its year"),
            ("0001-01-01T00:00:00Z", "is before 2020: check its year"),
        ):
            refused(capsys, monkeypatch, says, "--reset-at", text, *write)
    assert set_clean(capsys, monkeypatch).code == 0 and stored() is None


def test_the_earlier_of_the_note_and_the_first_upload_counts(env, capsys, monkeypatch):
    first_upload()
    before = snapshot()
    shown = set_clean(capsys, monkeypatch, *noted(RESET))
    cap = RESET - HOUR
    assert shown.code == 0 and "Nothing was written." in shown.out
    assert f"would be {cap} (2027-01-06 10:00:00 UTC)" in shown.out
    assert f"is {BOUND} (2027-01-06 10:01:39 UTC)" in shown.out
    assert "the reset you gave (2027-01-06 11:00:00 UTC)" in shown.out
    assert snapshot() == before

    late = "is later than an hour before the reset you gave"
    for write in ((), ("--write",)):
        argv = ("--at-ms", str(cap + 1), *noted(RESET), *write)
        refused(capsys, monkeypatch, f"{cap + 1} {late} ({cap})", *argv)
    argv = ("--at-ms", str(cap), *noted(RESET), "--write")
    assert set_clean(capsys, monkeypatch, *argv).code == 0 and stored() == cap


@pytest.mark.parametrize("write", [(), ("--write",)], ids=["print", "write"])
def test_a_note_more_than_10_min_after_the_first_record_is_refused(
    env, capsys, monkeypatch, write
):
    first_upload()
    latest = RESET + 99_000 + 600_000
    text = "the ring's first upload holds records from before the reset you gave"
    for late in (latest + 1, RESET + 3 * HOUR):  # 3 h: the note in the wrong zone
        refused(capsys, monkeypatch, text, *noted(late), *write)
    assert set_clean(capsys, monkeypatch, *noted(latest), *write).code == 0
    assert stored() == (BOUND if write else None)


FAST = "the phone's clock was more than 5 minutes ahead of this server's in the ring's first upload"


@pytest.mark.parametrize(
    "received, kept",
    [
        (OWN_S * 1000 - SKEW, True),
        (OWN_S * 1000 - SKEW - 1, False),
        (OWN_S * 1000 + 3 * HOUR, True),  # it waited offline
    ],
)
@pytest.mark.parametrize("argv", MODES, ids=MODE_IDS)
def test_a_first_upload_from_a_fast_clock_is_refused(
    env, capsys, monkeypatch, argv, received, kept
):
    register()
    upload([rec(FIRST), clock_rec(OWN, OWN_S)], received=received)
    if kept:
        assert set_clean(capsys, monkeypatch, *argv).code == 0
        assert (stored() is not None) == ("--write" in argv)
    else:
        refused(capsys, monkeypatch, FAST, *argv)


NOTED = 1_799_964_000_000  # the reviewer's reset
MINUTE = 60_000


@pytest.mark.parametrize(
    "first, own, counter_off, clock_off, bound",
    [
        (MINUTE, 12 * HOUR, 0, 0, 1_799_960_460_000),
        (5 * HOUR + MINUTE, 12 * HOUR, 0, 0, 1_799_978_460_000),
        (MINUTE, 12 * HOUR, -4 * HOUR, 0, 1_799_974_860_000),
        (MINUTE, HOUR, 0, 3 * HOUR, None),
    ],
    ids=["normal", "older records dropped", "counter 4 h low", "phone 3 h fast"],
)
def test_the_reviewers_cases_never_give_a_time_after_the_reset(
    env, capsys, monkeypatch, first, own, counter_off, clock_off, bound
):
    """`first` and `own` are times after the reset; the counter started a day before it."""
    register()
    clock_s = (NOTED + own + clock_off) // 1000
    records = [rec(DAY + first), clock_rec(DAY + own + counter_off, clock_s)]
    upload(records, clock_s=clock_s, received=NOTED + own)
    if bound is None:
        refused(capsys, monkeypatch, FAST, *noted(NOTED), "--write")
        return
    assert f"is {bound} (" in set_clean(capsys, monkeypatch).out
    assert set_clean(capsys, monkeypatch, *noted(NOTED), "--write").code == 0
    assert stored() == 1_799_960_400_000 == NOTED - HOUR
