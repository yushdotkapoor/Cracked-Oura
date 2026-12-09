"""
The generator's `clock_records="sync_only"` mode (amendment 15, G-2) with the options test_ring_generator.py does
not combine it with: a second device, and two or more reboots. The bodies are read back with wire.parse_batch and
layouts.decode_record (the helpers of test_ring_generator.py), never with the generator's own code.
"""
from collections import Counter

import pytest

import test_ring_generator as gen
from backend.src.devtools import synthetic_ring as sr
from backend.src.ring.layouts import decode_record

TIME_SYNC = 0x42


def boots_in_storage_order(syn: sr.Synthetic) -> list:
    """(boot, record) for each record once in true-time order; a boot starts where the counter goes back."""
    out, boot, previous = [], 0, None
    for r in gen.unique_records(syn, gen.read(syn)):
        if previous is not None and r.ring_ms < previous:
            boot += 1
        out.append((boot, r))
        previous = r.ring_ms
    return out


def test_sync_only_second_device_uploads_every_record_from_cursor_zero():
    """`second_device`: "uploads every record from cursor 0"; in sync_only that includes the 0x42 of every sync."""
    base = gen.series(nights=3, clock_records="sync_only")
    syn = gen.series(nights=3, clock_records="sync_only", second_device=True)
    rd = gen.read(syn)
    assert [s.device for s in syn.sessions] == [sr.PHONE_DEVICE] * 3 + [sr.SECOND_DEVICE]
    assert syn.sessions[:3] == base.sessions and syn.truth == base.truth
    second = rd.session_records(3)
    phone = [r for r in rd.records if r.session < 3]
    assert [(r.identity, r.ctl, r.flags) for r in second] == [(r.identity, r.ctl, r.flags) for r in phone]
    assert {r.identity for r in second} == set(syn.truth.true_unix_ms)
    clocks = [r for r in second if r.tag == TIME_SYNC]
    assert len(clocks) == 3                                   # one per phone sync, as the phone uploaded them
    assert [decode_record(TIME_SYNC, r.body).unix_s * 1000 for r in clocks] == [
        syn.truth.true_unix_ms[r.identity] for r in clocks]
    headers = rd.headers(3)
    assert headers[0].session.cursor_start_ms == 0
    assert headers[-1].session.final and headers[-1].anchor.ring_ms == second[-1].ring_ms
    assert second[-1].tag == TIME_SYNC                        # the last sync's 0x42 is the last record


@pytest.mark.parametrize("options", [
    dict(clock_records="sync_only", reboots=(1, 3), nights=5),
    dict(clock_records="sync_only", reboots=(1, 2, 4), nights=5, second_device=True),
])
def test_sync_only_with_several_reboots_writes_a_0x42_at_every_sync_of_every_boot(options):
    """G-2: "the ring writes a 0x42 at each phone sync", in every boot: each reboot's boot has the 0x42 of each sync
    it lived through, and nothing else differs from the default but the 0x85."""
    gen.test_sync_only_writes_one_0x42_at_each_sync(dict(options))
    gen.test_sync_only_is_the_default_without_its_0x85(dict(options))
    syn = gen.series(**options)
    nights, reboots = options["nights"], options["reboots"]
    expected = Counter(sum(1 for r in reboots if r <= night) for night in range(nights))   # boot of each night's sync
    by_boot = boots_in_storage_order(syn)
    assert max(boot for boot, _ in by_boot) == len(reboots)
    assert Counter(boot for boot, r in by_boot if r.tag == TIME_SYNC) == expected
    assert Counter(b for (tag, _, _), b in syn.truth.boot_of.items() if tag == TIME_SYNC) == expected
