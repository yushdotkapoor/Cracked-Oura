# ring_activity_5min (own-scores design 3.8, WP-OS10): derive's hand vectors, then the pipeline: the re-derive of
# the DECODER_VERSION bump leaves every other derived row byte-identical, the chunk delete is per ring, and the
# interval-end check sees an activity row. Synthetic data only; every expected value is written out by hand.
from __future__ import annotations

import pytest

from test_ring_derive import NEW_YORK, L, run, utc_ms
from test_ring_pipeline import READINGS, jittered, planned, replay, rows, synthetic, synthetic_ring, tx

from backend.src.ring import derive, layouts, pipeline, store
from backend.src.ring.derive import Sample
from backend.src.ring.layouts import Motion, Temperatures

B = utc_ms(2026, 6, 1, 12, 0)   # a bin start (UTC, on the 5-minute grid)
S = 1_000
M = 60_000


def temp(at: int, celsius: float, rid: int) -> Sample:
    return Sample(at, rid, Temperatures((celsius - 1, celsius, 20.0)))


def motion(at: int, seconds: int, rid: int) -> Sample:
    return Sample(at, rid, Motion(seconds))


def bin_row(rows, at=L(2026, 6, 1, 12, 0)) -> tuple:
    found = [r for r in rows.activity if r[0] == at]
    assert len(found) == 1
    return found[0][1:]   # worn_min, moving_slots, known_slots, worn_mask, known_mask, motion15_mask


def test_worn_at_30_00_not_at_29_99():
    assert bin_row(run([temp(B + M, 30.0, 1)])) == (1, 0, 0, 0b1, 0, 0)
    assert bin_row(run([temp(B + M, 29.99, 1)])) == (0, 0, 0, 0, 0, 0)   # a cold 0x46 still writes its bin


def test_a_worn_span_is_t_minus_60_s_to_t_and_a_minute_must_be_covered_whole():
    assert bin_row(run([temp(B + 90 * S, 31.0, 1)])) == (0, 0, 0, 0, 0, 0)          # [30 s, 90 s): no whole minute
    # [30 s, 90 s) and [90 s, 150 s) join: minute 1 [60 s, 120 s) is whole, minutes 0 and 2 are not
    assert bin_row(run([temp(B + 90 * S, 31.0, 1), temp(B + 150 * S, 31.0, 2)])) == (1, 0, 0, 0b10, 0, 0)
    # A record at the bin end covers the bin's last minute and starts the next bin's row. The bin itself is written
    # only because it holds a record (here a cold one): a bin with no record has no row (3.8).
    assert [r[0] for r in run([temp(B + 5 * M, 31.0, 1)]).activity] == [L(2026, 6, 1, 12, 5)]
    rows = run([temp(B + M, 29.0, 2), temp(B + 5 * M, 31.0, 1)])
    assert bin_row(rows) == (1, 0, 0, 0b10000, 0, 0)
    assert bin_row(rows, L(2026, 6, 1, 12, 5)) == (0, 0, 0, 0, 0, 0)


@pytest.mark.parametrize("period, worn, mask", [
    (60_000, 5, 0b11111),   # spans [0, 60 s), [60 s, 120 s), ...: they touch
    (60_001, 5, 0b11111),   # gaps of 1 ms join (before D-1: only minute 0)
    (61_000, 5, 0b11111),   # gaps of 1 s join: [0, 304 s) (before D-1: only minute 0)
    (90_000, 5, 0b11111),   # gaps of exactly 30 s join: [0, 420 s)
    (90_001, 1, 0b00001),   # gaps of 30.001 s (a missing record) stay unworn: only [0, 60 s) is whole
])
def test_worn_spans_join_across_gaps_up_to_30_s(period, worn, mask):
    """D-1: five warm 0x46 records, the first at B + 60 s, then every `period` ms."""
    samples = [temp(B + M + k * period, 31.0, k + 1) for k in range(5)]
    assert bin_row(run(samples))[0] == worn and bin_row(run(samples))[3] == mask


def test_the_slot_masks():
    """D-2 (a): known_mask and motion15_mask bit k = slot k; the active rule is applied on read."""
    both = [motion(B + 15 * S, 15, 1), motion(B + 45 * S, 15, 2)]
    assert bin_row(run(both)) == (0, 2, 2, 0, 0b11, 0b11)
    assert bin_row(run([motion(B + 15 * S, 15, 1), motion(B + 45 * S, 14, 2)])) == (0, 2, 2, 0, 0b11, 0b01)
    assert bin_row(run([motion(B + 15 * S, 31, 1)])) == (0, 1, 1, 0, 0b1, 0b1)        # slot 1 unknown
    assert bin_row(run([motion(B + 4 * M + 45 * S, 0, 1)])) == (0, 0, 1, 0, 1 << 9, 0)  # the last slot, still


def test_moving_and_known_slots_and_two_records_in_one_slot():
    samples = [motion(B + 15 * S, 0, 1), motion(B + 45 * S, 1, 2), motion(B + 75 * S, 0, 3),
               motion(B + 80 * S, 20, 4)]   # slot 2 holds 0 s and 20 s: the larger counts
    assert bin_row(run(samples)) == (0, 2, 3, 0, 0b111, 0b100)


def test_a_record_outside_the_interval_counts_in_no_bin():
    end = B + 2 * M
    # The 0x46 at the end is outside: it would have made minute 1 worn.
    rows = run([temp(B + M, 31.0, 1), temp(end, 31.0, 2), motion(end + 15 * S, 20, 3)], interval=(0, end))
    assert bin_row(rows) == (1, 0, 0, 0b1, 0, 0)
    # A bin whose start is before the cutover is not written.
    assert run([motion(B + 15 * S, 20, 1)], interval=(B + 1, None)).activity == []
    # A record after the end starts no bin.
    assert run([motion(B + 5 * M + 15 * S, 20, 1)], interval=(0, B + 5 * M)).activity == []


def test_dst_fall_back_keeps_the_first_bin_and_spring_forward_has_no_rows():
    first = utc_ms(2026, 11, 1, 5, 0)    # 01:00 EDT
    again = utc_ms(2026, 11, 1, 6, 0)    # 01:00 EST, the same local start
    rows = run([motion(first + 15 * S, 20, 1), motion(again + 15 * S, 0, 2)], tz=NEW_YORK)
    assert [r[0] for r in rows.activity] == [L(2026, 11, 1, 1, 0)]
    assert rows.activity[0][1:] == (0, 1, 1, 0, 0b1, 0b1)    # the EDT bin's motion
    before, after = utc_ms(2026, 3, 8, 6, 55), utc_ms(2026, 3, 8, 7, 0)   # 01:55 EST, then 03:00 EDT
    rows = run([motion(before + 15 * S, 1, 1), motion(after + 15 * S, 1, 2)], tz=NEW_YORK)
    assert [r[0] for r in rows.activity] == [L(2026, 3, 8, 1, 55), L(2026, 3, 8, 3, 0)]


def test_activity_rows_change_no_other_derived_row(monkeypatch):
    """The same samples with and without the activity rows: every other output is equal (the derive side of P1)."""
    samples = [motion(B + i * 30 * S + 15 * S, i % 31, 100 + i) for i in range(40)]
    samples += [temp(B + i * M, 29.5 + i % 3, 200 + i) for i in range(20)]
    with_activity = run(samples)
    assert with_activity.activity
    monkeypatch.setattr(derive, "_activity_rows", lambda *a: [])
    assert run(samples) == derive.ChunkRows(with_activity.heart_rate, with_activity.temperature,
                                            with_activity.ring_battery, with_activity.sessions)


# --- The pipeline ---

DERIVED = tuple(t for t in READINGS if t != "ring_activity_5min")


@pytest.fixture
def env(ring_env, monkeypatch):
    """As test_ring_pipeline's: clean ring state, empty data tables, no pause between chunks."""
    from conftest import _empty_data_tables

    monkeypatch.setattr(pipeline, "CHUNK_PAUSE_S", 0)
    _empty_data_tables()
    yield ring_env
    _empty_data_tables()


def _dump(ring) -> dict:
    out = {t: rows(f"SELECT * FROM {t} WHERE ring_id = ? ORDER BY timestamp", (ring.id,)) for t in DERIVED}
    out["sleep_session"] = rows("SELECT * FROM sleep_session WHERE substr(id, 1, ?) = ? ORDER BY id",
                                (len(ring.prefix), ring.prefix))
    return out


def test_the_version_bump_re_derives_every_other_row_byte_identical(env, monkeypatch):
    """A ring decoded without activity (as version 1 did), then the current version's re-derive: heart_rate,
    temperature, ring_battery and sleep_session are byte-identical, and ring_activity_5min is filled."""
    syn = synthetic("plain", 1)
    ring = synthetic_ring("plain")
    real = derive._activity_rows
    current = layouts.DECODER_VERSION
    monkeypatch.setattr(derive, "_activity_rows", lambda *a: [])
    monkeypatch.setattr(layouts, "DECODER_VERSION", 1)
    replay(syn, ring, planned(syn, "plan", 1), check=False)
    before = _dump(ring)
    assert before["heart_rate"] and before["sleep_session"] and before["temperature"]
    assert rows("SELECT COUNT(*) FROM ring_activity_5min")[0][0] == 0
    monkeypatch.setattr(derive, "_activity_rows", real)
    monkeypatch.setattr(layouts, "DECODER_VERSION", current)
    report = ring.run()
    assert report.full and not report.chunks_failed
    assert _dump(ring) == before
    worn, fast, known = rows("SELECT SUM(worn_min), SUM(motion15_mask > 0), SUM(known_slots) FROM ring_activity_5min "
                             "WHERE ring_id = ?", (ring.id,))[0]
    assert worn > 0 and fast > 0 and known > 0
    ring.check()   # incremental equals the reference, activity included


def test_the_version_bump_re_derives_sessions_as_ring_motion_2(env, monkeypatch):
    """A ring decoded as version 2 (no 0x72 decoder, sessions ring-motion-1), then version 3: every chunk re-derives,
    so the sessions say ring-motion-2. The synthetic ring writes a 0x47 in every slot, so its random 0x72 bodies fill
    nothing: every row, activity included, is otherwise byte-identical."""
    assert layouts.DECODER_VERSION == 5 and derive.SLEEP_ALGORITHM_VERSION == "ring-motion-2"
    syn = synthetic("plain", 2)
    ring = synthetic_ring("plain")
    v3 = {t: f for t, f in layouts._DECODERS.items() if t != layouts.TAG_IBI_AMPLITUDE}
    v2 = {t: f for t, f in v3.items() if t != layouts.TAG_SLEEP_ACM}
    monkeypatch.setattr(layouts, "_DECODERS", v2)
    monkeypatch.setattr(layouts, "DECODER_VERSION", 2)
    monkeypatch.setattr(derive, "SLEEP_ALGORITHM_VERSION", "ring-motion-1")
    replay(syn, ring, planned(syn, "plan", 2), check=False)

    def dump():
        out = {**_dump(ring), "activity": rows("SELECT * FROM ring_activity_5min WHERE ring_id = ? ORDER BY timestamp",
                                               (ring.id,))}
        out["versions"] = sorted({r[0] for r in rows("SELECT sleep_algorithm_version FROM sleep_session WHERE "
                                                     "substr(id, 1, ?) = ?", (len(ring.prefix), ring.prefix))})
        return out

    before = dump()
    assert before["activity"] and before["sleep_session"] and before["heart_rate"]
    assert before["versions"] == ["ring-motion-1"]
    monkeypatch.setattr(layouts, "_DECODERS", v3)
    monkeypatch.setattr(layouts, "DECODER_VERSION", 3)
    monkeypatch.setattr(derive, "SLEEP_ALGORITHM_VERSION", "ring-motion-2")
    assert ring.run().full
    after = dump()
    assert after["versions"] == ["ring-motion-2"]
    swap = [tuple("ring-motion-2" if v == "ring-motion-1" else v for v in r) for r in before["sleep_session"]]
    assert after["sleep_session"] == swap
    assert {k: v for k, v in after.items() if k not in ("versions", "sleep_session")} == {
        k: v for k, v in before.items() if k not in ("versions", "sleep_session")}
    assert rows("SELECT COUNT(*) FROM ring_record WHERE tag = 114 AND ring_id = ?", (ring.id,))[0][0]


def test_the_version_4_bump_re_derives_every_row_byte_identical_without_night_beats(env, monkeypatch):
    """Version 3 (no 0x60 decoder), then version 4 (WP-E): every chunk re-derives, and a ring without night beats
    (the synthetic ring writes none that decode) gets every row, activity included, byte-identical."""
    syn = synthetic("plain", 2)
    ring = synthetic_ring("plain")
    v4 = layouts._DECODERS
    monkeypatch.setattr(layouts, "_DECODERS", {t: f for t, f in v4.items() if t != layouts.TAG_IBI_AMPLITUDE})
    monkeypatch.setattr(layouts, "DECODER_VERSION", 3)
    replay(syn, ring, planned(syn, "plan", 2), check=False)

    def dump():
        return {**_dump(ring), "activity": rows("SELECT * FROM ring_activity_5min WHERE ring_id = ? ORDER BY "
                                                "timestamp", (ring.id,))}

    before = dump()
    assert before["activity"] and before["sleep_session"] and before["heart_rate"]
    monkeypatch.setattr(layouts, "_DECODERS", v4)
    monkeypatch.setattr(layouts, "DECODER_VERSION", 4)
    assert ring.run().full
    assert dump() == before


def test_the_chunk_delete_removes_only_this_rings_activity_rows(env, monkeypatch):
    syn = synthetic("plain", 2)
    ring = synthetic_ring("plain")
    replay(syn, ring, planned(syn, "plan", 2), check=False)
    stamps = [r[0] for r in rows("SELECT timestamp FROM ring_activity_5min WHERE ring_id = ? ORDER BY timestamp",
                                 (ring.id,))]
    other = stamps[len(stamps) // 2][:15] + "1:00"   # minute x1, off the 5-minute grid: no ring row takes it
    assert other not in stamps
    with tx() as c:
        c.execute("INSERT INTO ring_activity_5min VALUES (?, 5, 10, 10, 31, 1023, 1023, ?)", (other, ring.id + 99))
        c.execute("UPDATE ring_activity_5min SET worn_min = 9 WHERE ring_id = ?", (ring.id,))
    monkeypatch.setattr(layouts, "DECODER_VERSION", layouts.DECODER_VERSION + 1)
    assert ring.run().full                                                   # every chunk deleted and rewritten
    assert rows("SELECT ring_id FROM ring_activity_5min WHERE timestamp = ?", (other,)) == [(ring.id + 99,)]
    assert [r[0] for r in rows("SELECT timestamp FROM ring_activity_5min WHERE ring_id = ? ORDER BY timestamp",
                               (ring.id,))] == stamps
    assert rows("SELECT COUNT(*) FROM ring_activity_5min WHERE worn_min = 9")[0][0] == 0
    with tx() as c:
        c.execute("DELETE FROM ring_activity_5min WHERE ring_id = ?", (ring.id + 99,))


def test_the_interval_end_check_sees_an_activity_row(env):
    from datetime import datetime

    syn = synthetic("plain", 1)
    ring = synthetic_ring("plain")
    replay(syn, ring, planned(syn, "plan", 1)[:1], check=False)
    newest = rows("SELECT MAX(timestamp) FROM ring_activity_5min WHERE ring_id = ?", (ring.id,))[0][0]
    with tx() as c:
        for table in DERIVED:
            c.execute(f"DELETE FROM {table} WHERE ring_id = ?", (ring.id,))
        c.execute("DELETE FROM sleep_session WHERE substr(id, 1, ?) = ?", (len(ring.prefix), ring.prefix))
        assert store._has_decoded_rows_from(c, ring.id, ring.serial, datetime.fromisoformat(newest))
        c.execute("DELETE FROM ring_activity_5min WHERE ring_id = ?", (ring.id,))
        assert not store._has_decoded_rows_from(c, ring.id, ring.serial, datetime.fromisoformat(newest))


@pytest.mark.parametrize("table", ["ring_activity_5min", "ring_met_5min"])
def test_the_table_is_in_the_rehearsal_and_test_lists(table):
    from conftest import _DATA_TABLES

    from backend.src.devtools.ring_rehearsal import RING_TABLES

    assert RING_TABLES[table] is None and table in _DATA_TABLES


def _activity_totals(name: str, seed: int, jitter: bool) -> tuple:
    from conftest import _clear_ring_state, _empty_data_tables

    _clear_ring_state()
    _empty_data_tables()
    syn = synthetic(name, seed)
    ring = synthetic_ring(name)
    uploads = planned(syn, "plan", seed)
    replay(syn, ring, [(s, jittered(b), r) for s, b, r in uploads] if jitter else uploads, check=False)
    return rows("SELECT SUM(worn_min), SUM(known_slots) FROM ring_activity_5min")[0]


@pytest.mark.parametrize("name, seed", [("plain", 1), ("reboot_and_zone_change", 1)])
def test_jittered_anchors_keep_worn_minutes_and_known_slots(env, name, seed):
    """D-1 / D-1b: interpolated record times (anchors 0-999 ms after their second) keep >= 98 % of the worn minutes
    and known slots of the exact-anchor case (before D-1: about 65 % of the worn minutes)."""
    exact_worn, exact_known = _activity_totals(name, seed, False)
    worn, known = _activity_totals(name, seed, True)
    assert exact_worn > 1000 and exact_known > 1000
    assert worn >= 0.98 * exact_worn and known >= 0.98 * exact_known
