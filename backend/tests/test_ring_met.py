# ring_met_5min (METRICS-2): derive's hand vectors for the ring's 0x50 records, then the pipeline: decoding 0x50 leaves
# every other row, the record counters and the own scores exactly as they were. Every record here is made up.
from __future__ import annotations

from datetime import date

import pytest

from test_ring_activity import env  # noqa: F401
from test_ring_derive import NEW_YORK, L, run, utc_ms
from test_ring_pipeline import COUNTERS, planned, replay, rows, state, synthetic, synthetic_ring, wrec

from backend.src import own_scores
from backend.src.ring import layouts
from backend.src.ring.derive import Sample
from backend.src.ring.layouts import ActivityMet

B = utc_ms(2026, 6, 1, 12, 0)   # a bin start
M = 60_000


def met(at: int, *values, rid: int = 1) -> Sample:
    return Sample(at, rid, ActivityMet(0, values))


def test_the_last_byte_is_the_minute_that_ends_at_the_record():
    # Dated 12:07: the last byte is 12:06, the first of seven 12:00.
    assert run([met(B + 7 * M, 10, 11, 12, 13, 14, 15, 16)]).met == [
        (L(2026, 6, 1, 12, 0), 10, 11, 12, 13, 14), (L(2026, 6, 1, 12, 5), 15, 16, None, None, None)]


def test_a_minute_without_a_value_keeps_its_place_and_an_empty_bin_has_no_row():
    assert run([met(B + 7 * M, None, None, None, None, None, 15, None)]).met == [
        (L(2026, 6, 1, 12, 5), 15, None, None, None, None)]


@pytest.mark.parametrize("late_ms, minute", [(-30_000, 0), (-1, 0), (0, 0), (29_999, 0), (30_000, 1), (-30_001, None)])
def test_a_jittered_record_time_goes_to_the_nearest_minute(late_ms, minute):
    found = run([met(B + M + late_ms, 20)]).met
    if minute is None:   # the minute before the bin
        assert found == [(L(2026, 6, 1, 11, 55), None, None, None, None, 20)]
    else:
        assert found == [(L(2026, 6, 1, 12, 0), *(20 if i == minute else None for i in range(5)))]


def test_of_two_values_for_one_minute_the_earlier_record_s_stays():
    a, b = met(B + 2 * M, 10, 20, rid=2), met(B + 3 * M, 30, 40, rid=1)   # both hold 12:01
    assert run([a, b]).met == run([b, a]).met == [(L(2026, 6, 1, 12, 0), 10, 20, 40, None, None)]


def test_the_interval_guard():
    # A minute before the cutover is dropped, and so is a bin that starts before it; a record after the end is not
    # passed to derive by the pipeline, and its minutes from the end on count in none.
    record = met(B + 7 * M, 10, 11, 12, 13, 14, 15, 16)
    assert run([record], interval=(B + 2 * M, None)).met == [(L(2026, 6, 1, 12, 5), 15, 16, None, None, None)]
    assert run([record], interval=(0, B + 2 * M)).met == [(L(2026, 6, 1, 12, 0), 10, 11, None, None, None)]


def test_dst_fall_back_keeps_the_first_bin():
    first, again = utc_ms(2026, 11, 1, 5, 1), utc_ms(2026, 11, 1, 6, 1)   # 01:01 EDT, then 01:01 EST
    assert run([met(first, 10), met(again, 20, rid=2)], tz=NEW_YORK).met == [
        (L(2026, 11, 1, 1, 0), 10, None, None, None, None)]


def test_0x50_records_change_no_other_derived_row():
    from test_ring_activity import motion, temp

    others = [motion(B + i * 30_000 + 15_000, i % 31, 100 + i) for i in range(40)] + [temp(B + M, 31.0, 200)]
    with_met = run([*others, met(B + 13 * M, *range(10, 23))])
    without = run(others)
    assert with_met.met and not without.met
    with_met.met = []
    assert with_met == without


# --- The pipeline ---

OTHER_TABLES = ("heart_rate", "temperature", "ring_battery", "ring_activity_5min")


def _everything_else(ring) -> dict:
    """Every row but ring_met_5min's that the decoder or an upload writes for this ring, the counters, and what the
    own scores make of them."""
    from backend.src.database import engine

    out = {t: rows(f"SELECT * FROM {t} WHERE ring_id = ? ORDER BY timestamp", (ring.id,)) for t in OTHER_TABLES}
    out["sleep_session"] = rows("SELECT * FROM sleep_session ORDER BY id")
    out["counters"] = {k: state(ring.id)[k] for k in (*COUNTERS, "collided_rows", "dropped_anchors")}
    days = [date.fromisoformat(r[0]) for r in rows("SELECT DISTINCT day FROM sleep_session ORDER BY day")]
    with engine.connect() as conn:
        nights = own_scores.nights(conn, days[0], days[-1])
        out["night features"] = repr(sorted(nights.items()))
        out["scores"] = {(k, d): own_scores.scores.score(k, d, nights) for k in own_scores.SCORED for d in nights}
        out["activity"] = {d: own_scores.activity(conn, d) for d in days}
    return out


def test_decoding_0x50_changes_no_other_row_and_no_score(env, monkeypatch):  # noqa: F811
    """
    A ring with a 0x50 record every 13 minutes and one malformed one, decoded by version 4 (no 0x50 decoder), then by
    version 5: the whole re-derive leaves every other row, the counters, the night features and the scores equal.
    """
    syn = synthetic("plain", 10, nights=16)
    ring = synthetic_ring("plain")
    v5 = layouts._DECODERS
    monkeypatch.setattr(layouts, "_DECODERS", {t: f for t, f in v5.items() if t != layouts.TAG_ACTIVITY_MET})
    monkeypatch.setattr(layouts, "DECODER_VERSION", 4)
    replay(syn, ring, planned(syn, "plan", 10), group=1000, check=False)
    stamps = [r[0] for r in rows("SELECT ring_ms FROM ring_record WHERE ring_id = ? AND tag = ? ORDER BY ring_ms",
                                 (ring.id, layouts.TAG_MOTION))][::26]
    body = layouts.encode_activity_met(range(9, 22))
    records = [wrec(at, layouts.TAG_ACTIVITY_MET, body) for at in stamps]
    records[len(records) // 2] = wrec(stamps[len(records) // 2], layouts.TAG_ACTIVITY_MET, b"\x01")
    ring.upload(records)
    ring.run()
    before = _everything_else(ring)
    assert all(before[t] for t in OTHER_TABLES)
    assert {k for (k, _), (score, _) in before["scores"].items() if score is not None} == {"sleep", "readiness"}
    assert rows("SELECT COUNT(*) FROM ring_met_5min") == [(0,)]

    monkeypatch.setattr(layouts, "_DECODERS", v5)
    monkeypatch.setattr(layouts, "DECODER_VERSION", 5)
    report = ring.run()
    assert report.full and not report.chunks_failed
    assert _everything_else(ring) == before
    assert rows("SELECT COUNT(*) FROM ring_met_5min")[0][0] > 4000    # 16 nights hold about 4700 bins
    errors = rows("SELECT r.tag, e.error FROM ring_decode_error e JOIN ring_record r ON r.id = e.record_id "
                  "WHERE length(r.body) = 1 AND r.body = x'01'")
    assert errors == [(layouts.TAG_ACTIVITY_MET, "LayoutError")]
    ring.check()                                                      # incremental equals a decode from scratch


def test_a_failure_in_the_met_rows_holds_back_nothing_else(env, monkeypatch):  # noqa: F811
    """_met_rows raises in every chunk of 16 nights: every other row is as without the failure, no chunk fails, and
    each 0x50 record has an error row, also one that a neighbouring chunk loads as well. The next decode clears them."""
    from backend.src.ring import derive

    syn = synthetic("plain", 10, nights=16)
    ring = synthetic_ring("plain")
    replay(syn, ring, planned(syn, "plan", 10), group=1000, check=False)
    stamps = [r[0] for r in rows("SELECT ring_ms FROM ring_record WHERE ring_id = ? AND tag = ? ORDER BY ring_ms",
                                 (ring.id, layouts.TAG_MOTION))][::26]
    ring.upload([wrec(at, layouts.TAG_ACTIVITY_MET, layouts.encode_activity_met([12] * 13)) for at in stamps])
    ring.run()
    good, met_rows = _everything_else(ring), rows("SELECT * FROM ring_met_5min ORDER BY timestamp")
    errors = "SELECT DISTINCT r.tag, e.error FROM ring_decode_error e JOIN ring_record r ON r.id = e.record_id"
    before = rows(errors)
    assert met_rows and layouts.TAG_ACTIVITY_MET not in dict(before)

    def broken(*args):
        raise ZeroDivisionError

    with monkeypatch.context() as patch:
        patch.setattr(derive, "_met_rows", broken)
        report = ring.reference()
        assert report.chunks_written > 2 and not report.chunks_failed
        assert _everything_else(ring) == good
        assert rows("SELECT COUNT(*) FROM ring_met_5min") == [(0,)]
        assert (layouts.TAG_ACTIVITY_MET, "ZeroDivisionError") in rows(errors)
        assert rows("SELECT COUNT(*) FROM ring_decode_error WHERE error = 'ZeroDivisionError'") == rows(
            "SELECT COUNT(*) FROM ring_record WHERE tag = ?", (layouts.TAG_ACTIVITY_MET,))   # the generator sends a few
    # One chunk fails at a time: the error rows are its own records' only, though it loads its neighbours' nearest days
    # as well, and the chunk after it leaves them.
    real = derive._met_rows

    def failed_with(chunk):
        calls = []
        with monkeypatch.context() as patch:
            patch.setattr(derive, "_met_rows",
                          lambda *args: broken() if calls.append(1) or len(calls) == chunk else real(*args))
            ring.reference()
        return {r[0] for r in rows("SELECT record_id FROM ring_decode_error WHERE error = 'ZeroDivisionError'")}

    second, third = failed_with(2), failed_with(3)
    assert second and third and not second & third
    ring.reference()
    assert rows(errors) == before and rows("SELECT * FROM ring_met_5min ORDER BY timestamp") == met_rows


def test_a_later_0x50_upload_is_decoded_incrementally(env):  # noqa: F811
    syn = synthetic("plain", 2)
    ring = synthetic_ring("plain")
    replay(syn, ring, planned(syn, "plan", 2), group=1000, check=False)
    at = rows("SELECT MAX(ring_ms) FROM ring_record WHERE ring_id = ? AND tag = ?", (ring.id, layouts.TAG_MOTION))[0][0]
    ring.upload([wrec(at, layouts.TAG_ACTIVITY_MET, layouts.encode_activity_met([33] * 13))])
    assert not ring.run().full
    found = rows("SELECT met0_x10, met1_x10, met2_x10, met3_x10, met4_x10 FROM ring_met_5min")
    assert sum(r.count(33) for r in found) == 13
    ring.check()


def test_the_scores_package_does_not_read_the_met_table():
    from pathlib import Path

    src = Path(own_scores.__file__).parent
    for path in (*(src / "scores").glob("*.py"), src / "own_scores.py", src / "devtools" / "score_agreement.py"):
        assert "ring_met" not in path.read_text() and "energy" not in path.read_text(), path.name
