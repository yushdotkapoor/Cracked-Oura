"""
WP1 follow-up: `last_new_records_received_ms`, the field behind the dashboard's 36-hour warning
(amendment 19 section 2, "T S", which changes amendment 17 section S).

The field is the `received_at_ms` of the newest batch **by id** among the ring's `ring_upload_batch` rows
that inserted at least one `ring_record` row with a tag other than 0x42; null when there is none. The
store tests use T S's own list; the HTTP tests show it on every ring object. Records here are invented.
"""
import time

from backend.src.ring import db, service, store

from test_ring_api import BASE, REAL, api, batch, upload
from test_ring_store import (CREATED, DAY, HOUR, NOW, OTHER, SERIAL, env, ingest, one, rec,
                             register, ring_object, rows, tx)

# Fixtures shared with test_ring_api.py and test_ring_store.py, imported so pytest finds them here.
SHARED_FIXTURES = (api, env)

FIELD = "last_new_records_received_ms"
T1, T2, T3 = NOW - 3 * HOUR, NOW - 2 * HOUR, NOW - HOUR


def field(serial=SERIAL):
    return ring_object(serial)[FIELD]


# --- T S's tests (WP1) ------------------------------------------------------------------------------

def test_a_batch_that_inserted_only_a_0x42_does_not_count(env):
    register()
    assert field() is None
    ingest([rec(1000, tag=0x5d)], now=T1)
    assert field() == T1
    # A newer batch (greater id, later time) whose only inserted record is a 0x42 leaves the field.
    ingest([rec(2000, tag=0x42)], now=T2)
    assert field() == T1
    # So does one that re-sends the 0x5d (it inserts nothing: the record keeps its first batch) with a new
    # 0x42: "inserted" counts the rows this batch wrote, not the records it carried.
    ingest([rec(1000, tag=0x5d), rec(3000, tag=0x42)], now=T3)
    assert field() == T1
    assert rows("SELECT new_count FROM ring_upload_batch ORDER BY id") == [(1,), (1,), (1,)]


def test_a_batch_with_one_0x5d_record_counts(env):
    register()
    ingest([rec(1000, tag=0x42)], now=T1)
    ingest([rec(2000, tag=0x5d)], now=T2)
    assert field() == T2
    # One record other than 0x42 among 0x42s is enough.
    ingest([rec(3000, tag=0x42), rec(3001, tag=0x5d), rec(3002, tag=0x42)], now=T3)
    assert field() == T3


def test_a_tag_below_0x42_counts_too(env):
    """"Other than 0x42" includes 0x41, the one storable tag below it (wire.MIN_TAG), not only greater tags."""
    register()
    ingest([rec(1000, tag=0x41)], now=T1)
    assert field() == T1


def test_of_two_counting_batches_the_greater_id_wins_even_when_its_time_is_smaller(env):
    register()
    ingest([rec(1000, tag=0x46)], now=T3)          # id 1, a later time (a server clock that ran ahead)
    ingest([rec(2000, tag=0x5d)], now=T1)          # id 2, an earlier time
    assert rows("SELECT id, received_at_ms FROM ring_upload_batch ORDER BY id") == [(1, T3), (2, T1)]
    assert field() == T1
    # And a newer batch by id that counts replaces it again, whatever its time.
    ingest([rec(3000, tag=0x47)], now=T2)
    assert field() == T2


def test_only_0x42_batches_give_null(env):
    register()
    ingest([rec(1000, tag=0x42)], now=T1)
    ingest([rec(2000, tag=0x42), rec(2001, tag=0x42)], now=T2)
    ingest([], now=T3)                             # a batch with no records counts neither
    ingest([rec(1000, tag=0x42)], now=NOW)         # nor one that inserts nothing
    assert one("SELECT COUNT(*) FROM ring_upload_batch")[0] == 4
    assert field() is None


def test_another_rings_batches_do_not_count(env):
    register()
    ingest([rec(1000, tag=0x42)], now=T1)
    with tx() as conn:
        store.end_ownership(conn, SERIAL, CREATED + 2 * HOUR, NOW, force=False)
    register(OTHER, now=CREATED + 3 * HOUR)
    ingest([rec(1000, tag=0x5d), rec(5000, tag=0x46)], serial=OTHER, now=T2)
    assert field(SERIAL) is None
    assert field(OTHER) == T2
    # The same records for the first ring are new there (identity includes the ring), so they count.
    ingest([rec(1000, tag=0x5d)], now=T3)
    assert (field(SERIAL), field(OTHER)) == (T3, T2)


# --- on every ring object, over HTTP ----------------------------------------------------------------

def test_the_field_is_on_every_ring_object(api):
    _, client = api.ready()
    owner = api.owner()

    def seen():
        objects = [client.get(f"{BASE}/rings/{REAL}").json(), owner.get(f"{BASE}/rings/{REAL}").json(),
                   client.get(f"{BASE}/status").json()["rings"][0], owner.get(f"{BASE}/status").json()["rings"][0]]
        values = {repr(o[FIELD]) for o in objects}
        assert len(values) == 1, values
        return objects[0][FIELD]

    # Null, present (not absent), before any upload; also in the registration's answer.
    registered = api.register(client).json()
    assert FIELD in registered and registered[FIELD] is None
    assert seen() is None
    api.clock.now = NOW + HOUR
    assert upload(client, batch(records=[rec(1000, tag=0x42)])).status_code == 200
    assert seen() is None
    api.clock.now = NOW + 2 * HOUR
    assert upload(client, batch(records=[rec(2000, tag=0x5d)])).status_code == 200
    assert seen() == NOW + 2 * HOUR
    api.clock.now = NOW + 3 * HOUR
    assert upload(client, batch(records=[rec(3000, tag=0x42)])).status_code == 200
    assert seen() == NOW + 2 * HOUR
    assert api.register(client).json()[FIELD] == NOW + 2 * HOUR


# --- cost: an index for each step, and 10,000 batches ------------------------------------------------

def test_the_query_uses_the_two_indexes(env):
    conn = db.connect()
    try:
        plan = [row[3] for row in conn.execute("EXPLAIN QUERY PLAN " + store._LAST_NEW_RECORDS_SQL, (1, 0x42))]
    finally:
        conn.close()
    assert "SEARCH b USING INDEX ix_ring_batch_ring (ring_id=?)" in plan
    assert "SEARCH r USING INDEX ix_ring_record_batch (batch_pk=?)" in plan
    assert not any(step.startswith("SCAN") or "TEMP B-TREE" in step for step in plan), plan


def _many_batches(ring_id: int, count: int, counting_ids=()) -> None:
    """`count` stored batches of one record each: a 0x42, or a 0x5d for the ids in `counting_ids`."""
    with tx() as conn:
        conn.executemany(
            "INSERT INTO ring_upload_batch (id, batch_id, device_id, ring_id, session_id, session_seq, final, "
            "captured_at_ms, received_at_ms, record_count, new_count, max_ring_ms, body_sha256, cursor_start_ms, "
            "cursor_end_ms, header) VALUES (?,?,?,?,?,?,0,?,?,1,1,?,?,0,0,'{}')",
            ((i, f"00000000-0000-4000-8000-{i:012d}", "0a0b0c0d", ring_id, f"s-{i}", 0, NOW, NOW - DAY + i, i,
              "s" * 64) for i in range(1, count + 1)))
        conn.executemany(
            "INSERT INTO ring_record (ring_id, tag, ring_ms, body, ctl, flags, batch_pk, seq) "
            "VALUES (?,?,?,x'01',0,1,?,0)",
            ((ring_id, 0x5d if i in counting_ids else 0x42, i, i) for i in range(1, count + 1)))


def test_status_with_10000_batches_stays_fast(env):
    """The worst case for the walk: only the oldest of 10,000 batches counts, so every batch is probed."""
    ring_id = register()
    _many_batches(ring_id, 10_000, counting_ids={1})
    assert field() == NOW - DAY + 1
    timings = []
    for _ in range(3):
        start = time.perf_counter()
        body = service.status(True)
        timings.append(time.perf_counter() - start)
    assert body["rings"][0][FIELD] == NOW - DAY + 1
    conn = db.connect()
    try:
        start = time.perf_counter()
        assert store._last_new_records_received_ms(conn, ring_id) == NOW - DAY + 1
        alone = time.perf_counter() - start
    finally:
        conn.close()
    print(f"status with 10,000 batches: {[round(t * 1000, 1) for t in timings]} ms; the field alone "
          f"{alone * 1000:.1f} ms")
    # Generous bounds for a loaded test machine; a full scan of a large ring_record would not meet them.
    assert min(timings) < 2.0 and alone < 1.0
