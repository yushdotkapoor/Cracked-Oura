"""
Tests for backend/src/devtools/synthetic_ring.py: design v3 I1 WP3g and I2; amendment 1 F1-1 and I2-1; amendment 3
C3-I2; amendment 15 G-2 (`clock_records`). Synthetic data only.

Acceptance (v3 I1 WP3g): the same seed gives the same bytes; every batch parses with wire.parse_batch; the truth
object matches what was encoded. The bodies are read back with wire.parse_batch and layouts.decode_record, never with
the generator's own code, and every truth value is recomputed here from the decoded records by a small independent
reading of F2. One test also runs WP3d's derive over the decoded records.

The generator touches no database and no file, so this module does not use the ring_env fixture (amendment 1, I1-1).
"""
from __future__ import annotations

import bisect
import hashlib
import json
import math
import os
import random
import statistics
import subprocess
import sys
from collections import Counter
from dataclasses import dataclass, replace
from datetime import datetime, timedelta, timezone
from fractions import Fraction
from pathlib import Path
from typing import Optional
from zoneinfo import ZoneInfo

import pytest

from backend.src.devtools import synthetic_ring as sr
from backend.src.ingestion.timezones import TimezoneMap
from backend.src.ring import clock, derive, layouts, wire
from backend.src.ring.layouts import LayoutError, decode_record

REPO_ROOT = Path(__file__).resolve().parents[2]
START = datetime(2026, 3, 1, 12, 0, tzinfo=timezone.utc)
EPOCH = datetime(1970, 1, 1, tzinfo=timezone.utc)
MIN = 60_000
HOUR = 3_600_000
BIN = 300_000
DECODED = frozenset(layouts.DECODED_TAGS)


# --- Reading a series back --------------------------------------------------------------------------

@dataclass(frozen=True)
class Rec:
    session: int
    seq: int
    index: int          # position in the batch
    ring_ms: int
    tag: int
    ctl: int
    flags: int
    body: bytes

    @property
    def identity(self):
        return self.tag, self.ring_ms, self.body


@dataclass
class Read:
    batches: list       # (session, seq, wire.Batch)
    records: list       # Rec, sessions in list order, delivery order

    def session_records(self, session: int) -> list:
        return [r for r in self.records if r.session == session]

    def headers(self, session: int) -> list:
        return [b.header for s, _, b in self.batches if s == session]


def read(syn: sr.Synthetic) -> Read:
    batches, records = [], []
    for s, session in enumerate(syn.sessions):
        for q, body in enumerate(session.batches):
            batch = wire.parse_batch(body)
            batches.append((s, q, batch))
            for i, r in enumerate(batch.records):
                records.append(Rec(s, q, i, r.ring_ms, r.tag, r.ctl, r.flags, r.body))
    return Read(batches, records)


def phone_sessions(syn: sr.Synthetic) -> list[int]:
    return [i for i, s in enumerate(syn.sessions) if s.device == sr.PHONE_DEVICE]


def chronological(syn: sr.Synthetic, rd: Read) -> list[int]:
    """Phone session indexes by the time of their first batch."""
    return sorted(phone_sessions(syn), key=lambda s: rd.headers(s)[0].session.captured_at_ms)


def unique_records(syn: sr.Synthetic, rd: Read) -> list[Rec]:
    """Each record once, in true-time order (the phone sessions in time order, each in delivery order)."""
    out, seen = [], set()
    for s in chronological(syn, rd):
        for r in rd.session_records(s):
            if r.identity not in seen:
                seen.add(r.identity)
                out.append(r)
    return out


def utc_ms(moment: datetime) -> int:
    delta = moment - EPOCH
    return delta.days * 86_400_000 + delta.seconds * 1000 + delta.microseconds // 1000


def tz_entries(rd: Read) -> list[tuple[int, str]]:
    entries = {}
    for _, _, batch in rd.batches:
        for e in batch.header.tz_log:
            assert entries.setdefault(e.at_ms, e.tz) == e.tz
    return sorted(entries.items())


def zone_at(entries, t):
    best = entries[0][1]
    for at, zone in entries:
        if at <= t:
            best = zone
    return best


def stamped(record_ms: int, count: int, interval: int) -> list[int]:
    return [record_ms - (count - 1 - i) * interval for i in range(count)]


def merged_windows(windows):
    out = []
    for start, end in sorted(windows):
        if out and start - out[-1][1] < 60 * MIN:
            out[-1][1] = max(out[-1][1], end)
        else:
            out.append([start, end])
    return [tuple(w) for w in out]


def quantile(values, q):
    """pandas' default (linear) quantile, which raw_metrics uses for the skin plateau."""
    v = sorted(values)
    pos = q * (len(v) - 1)
    lo = math.floor(pos)
    hi = min(lo + 1, len(v) - 1)
    return v[lo] + (v[hi] - v[lo]) * (pos - lo)


def half_up(x: Fraction) -> int:
    return math.floor(x + Fraction(1, 2))


def independent_bins(records: list[Rec], true_ms: dict) -> dict[int, int]:
    """F2's heart-rate bins, written out again here: 0x5d by night (later pair wins), 0x80 by day, 0x5d wins."""
    night, beats = {}, {}
    for r in sorted(records, key=lambda r: (true_ms[r.identity], r.identity)):
        if r.tag == 0x5D:
            pairs = list(zip(r.body[0::2], r.body[1::2]))
            for t, (hr, rmssd) in zip(stamped(true_ms[r.identity], len(pairs), BIN), pairs):
                if hr and rmssd:
                    night[t // BIN] = hr
        elif r.tag == 0x80:
            decoded = decode_record(0x80, r.body).beats
            plausible = [ibi for ibi, q in decoded if q == 1 and 300 <= ibi <= 2000]
            if not plausible:
                continue
            m = Fraction(statistics.median(plausible))
            at = true_ms[r.identity]
            for ibi, q in decoded:
                at += ibi
                if q == 1 and 300 <= ibi <= 2000 and abs(ibi - m) <= Fraction(3, 10) * m:
                    beats.setdefault(at // BIN, []).append(ibi)
    day = {k: half_up(Fraction(60000) / Fraction(statistics.median(v))) for k, v in beats.items() if len(v) >= 20}
    day.update(night)
    return {k * BIN: v for k, v in day.items()}


def unfinished(syn: sr.Synthetic, options: dict) -> set[int]:
    """The list index of the unfinished session, if any (phone sessions are listed by night unless swapped)."""
    night = options.get("unfinished_session")
    if night is None:
        return set()
    swapped = options.get("out_of_order")
    if swapped is not None and night in (swapped, swapped + 1):
        night = swapped + 1 if night == swapped else swapped
    return {night}


def series(**options) -> sr.Synthetic:
    options.setdefault("seed", 7)
    options.setdefault("start_utc", START)
    options.setdefault("nights", 3)
    return sr.generate(options.pop("seed"), options.pop("start_utc"), options.pop("nights"), **options)


def digest(syn: sr.Synthetic) -> str:
    h = hashlib.sha256()
    for s in syn.sessions:
        h.update(f"{s.device}:{s.upload_after}:{len(s.batches)}".encode())
        for body in s.batches:
            h.update(len(body).to_bytes(4, "little") + body)
    return h.hexdigest()


ALL_OPTIONS = dict(reboots=(1,), stalls=(2,), tz_changes=((2, "America/St_Johns"),), second_device=True,
                   late_session=0, unfinished_session=3, split_night=1, nights=5)


# --- Same seed, same bytes ---------------------------------------------------------------------------

def test_the_same_seed_gives_the_same_bytes():
    a, b = series(**ALL_OPTIONS), series(**ALL_OPTIONS)
    assert digest(a) == digest(b)
    assert a.sessions == b.sessions
    assert a.truth == b.truth


def test_another_seed_gives_other_bytes():
    assert digest(series(seed=1)) != digest(series(seed=2))
    assert series(seed=1).truth.nights != series(seed=2).truth.nights


def test_the_bytes_do_not_depend_on_the_process():
    """Nothing depends on hash randomisation or the clock: two fresh interpreters give this process's bytes."""
    code = (
        "import hashlib, sys\n"
        "from datetime import datetime, timezone\n"
        "from backend.src.devtools import synthetic_ring as sr\n"
        "syn = sr.generate(7, datetime(2026, 3, 1, 12, tzinfo=timezone.utc), 5, reboots=(1,), stalls=(2,),\n"
        "                  tz_changes=((2, 'America/St_Johns'),), second_device=True, late_session=0,\n"
        "                  unfinished_session=3, split_night=1)\n"
        "h = hashlib.sha256()\n"
        "for s in syn.sessions:\n"
        "    h.update(f'{s.device}:{s.upload_after}:{len(s.batches)}'.encode())\n"
        "    for body in s.batches:\n"
        "        h.update(len(body).to_bytes(4, 'little') + body)\n"
        "print(h.hexdigest())\n"
    )
    expected = digest(series(**ALL_OPTIONS))
    for hash_seed in ("1", "4242"):
        env = dict(os.environ, PYTHONHASHSEED=hash_seed)
        out = subprocess.run([sys.executable, "-c", code], cwd=REPO_ROOT, env=env, capture_output=True, text=True,
                             check=True)
        assert out.stdout.strip() == expected


# --- The default mode is pinned (amendment 15, G-2) ---------------------------------------------------

def truth_digest(truth: sr.Truth) -> str:
    h = hashlib.sha256()
    for part in (truth.nights, sorted(truth.hr_bins.items()), sorted(truth.boot_of.items()),
                 sorted(truth.true_unix_ms.items())):
        h.update(repr(part).encode())
    return h.hexdigest()


VECTOR_START = datetime(2026, 1, 5, 12, 0, tzinfo=timezone.utc)   # the start of amendment 15's vectors
VECTOR = dict(seed=7, start_utc=VECTOR_START, nights=6, reboots=(2,), upload_delay=(1, 3))

# (options, digest of the upload bodies, digest of the truth), recorded from main at abb12a5, before the
# `clock_records` option existed. "Every existing call returns the same bytes" (G-2): these may never change.
PINNED = [
    (dict(),
     "c1f2f4a175f17047c7d1a86a266d1270c276dc17228da36840335149544bef70",
     "d759bab63b6555e299e7b93d41bc4d1683c38dd2617d818be1ced2e9675a1bb0"),
    (dict(seed=1, nights=1),
     "988af27d6e66795ca3c20f7716703bcb79d24c5d22e64b1389648fe96954ac70",
     "1f461a5e4f9bfe1ef9be4015855d67f133e985f67a192597a71aa5d90a55c81e"),
    (dict(seed=2),
     "e7c841856c5237f33e9cdc272e11b7b602b72f7e8600f2bf62ef7e8ee1f11959",
     "2b072b5287e667fc0007716c0d32737f4a428990d3265ca55b370d855eaf127a"),
    (ALL_OPTIONS,
     "29fac18e57598d6e7d659fb9060b93a338aab2e55b9168510c4b44a55f94ab8b",
     "523ad30616e3bac48538032189fc7dd17905eb947ae0554495d1c4341a255421"),
    (dict(ALL_OPTIONS, seed=11),
     "9973b83603c72f6f92710967585cff09f04588b17b2d8a46b50b91a496016196",
     "76bdd9e7792b9775660f6c8473c05718400320ebdd08f89b8ed9d2db63c99299"),
    (dict(write_clock_records=False, reboots=(0, 2), nights=4),
     "0f21fe28401130bce87206efff8100326418c3bdc46fe95c5df6a886576c69d5",
     "735684cd85430434a8657729b9f0bfbfa2226c242ecbd908f38f50091b470e28"),
    (dict(seed=3, upload_delay=(0, 3), out_of_order=3, nights=5, tz="Asia/Tokyo"),
     "dcc943732849ffafa9ebd38d2967c8cd70375d5899d71c20b938053c53d844eb",
     "63f660e564e5c54af98a326f5f19b83a418cf1504a03c6ef0cb1c5da789706ad"),
    (dict(seed=5, tz_changes=((1, "Pacific/Kiritimati"), (2, "Pacific/Pago_Pago")), nights=4),
     "8bcfe3d2e713ba8d946eeb2d9ec3e1966e947727452c358679453175afdc445f",
     "efb8fd000883ca64bbe1cba9c6a21823e8f68712950f4ed226792ea9f5db5936"),
    (VECTOR,
     "a5577ce6c92084117821add922c94336235e03519ea81eae0ace8965e1609138",
     "0368d2c3f21d66fe45142b8cb685209b84629cbfb859783ee23834dd59d5a3da"),
    (dict(seed=7, start_utc=VECTOR_START, nights=6, stalls=(2,)),
     "662aee5633b27b1f30cd5c4281907c20c1cefb07367e9e5be5dd9b54c9406b47",
     "987355670da8fcc2224338602e9fd3043bcbdf1683ff7d5ed3e795407dc14964"),
    (dict(seed=9, start_utc=datetime(2026, 10, 20, 12, 0, tzinfo=timezone.utc), nights=6, dst_fallback=True,
          serial="OTHER42"),
     "fd0d7009cf04a91227dce007335e350e52efacdca0f9caa64b0f4196d9aec90c",
     "a9d3f9b68fb46994a82423a2d384f639628be47575200b64a1c14d9ffa7a8686"),
]


@pytest.mark.parametrize("options, bodies, truth", PINNED)
def test_the_default_output_is_what_it_was_before_clock_records_existed(options, bodies, truth):
    syn = series(**options)
    assert digest(syn) == bodies
    assert truth_digest(syn.truth) == truth


# --- Every batch parses ------------------------------------------------------------------------------

CONFIGS = [
    {},
    dict(nights=1),
    ALL_OPTIONS,
    dict(write_clock_records=False, reboots=(0, 2), nights=4),
    dict(upload_delay=(0, 3), out_of_order=3, nights=5, tz="Asia/Tokyo"),
    dict(tz_changes=((1, "Pacific/Kiritimati"), (2, "Pacific/Pago_Pago")), nights=4),
]


@pytest.mark.parametrize("options", CONFIGS)
def test_every_batch_parses_and_re_encodes_to_the_same_bytes(options):
    syn = series(**options)
    batch_ids = set()
    for s, session in enumerate(syn.sessions):
        assert session.batches
        assert 0 <= s <= session.upload_after < len(syn.sessions)
        session_ids = set()
        for q, body in enumerate(session.batches):
            batch = wire.parse_batch(body)
            assert wire.encode_batch(batch.header_json, batch.records) == body
            # The canonical header form of amendment 1, A2-2.
            canonical = json.dumps(json.loads(batch.header_json), sort_keys=True, separators=(",", ":"),
                                   ensure_ascii=False).encode()
            assert batch.header_json == canonical
            h = batch.header
            assert h.ring.serial == "SYNTHETIC0001"
            assert h.session.seq == q
            last = q == len(session.batches) - 1
            if h.session.final:
                assert last and batch.records == []
            else:
                assert batch.records and h.anchor is None
                assert not last or session.device == sr.PHONE_DEVICE and s in unfinished(syn, options)
            assert len(batch.records) <= sr.FETCH_MAX_RECORDS
            assert all(r.flags == 0x03 for r in batch.records)
            session_ids.add(h.session.id)
            batch_ids.add(h.batch_id)
        assert len(session_ids) == 1
    assert len(batch_ids) == sum(len(s.batches) for s in syn.sessions)


def test_the_serial_and_zone_go_into_every_header():
    syn = series(serial="ABC123", tz="Asia/Tokyo")
    for _, _, batch in read(syn).batches:
        assert batch.header.ring.serial == "ABC123"
        assert batch.header.phone.tz == "Asia/Tokyo"
        assert batch.header.phone.utc_offset_s == 9 * 3600


# --- Record bodies -----------------------------------------------------------------------------------

@pytest.mark.parametrize("options", CONFIGS)
def test_every_body_decodes_except_the_one_malformed_0x46(options):
    syn = series(**options)
    rd = read(syn)
    records = unique_records(syn, rd)
    failures = []
    counts = Counter()
    for r in records:
        counts[r.tag] += 1
        try:
            decoded = decode_record(r.tag, r.body)
        except LayoutError:
            if r.tag in (0x72, 0x60):   # ignored-tag draws: random bytes, decoded since decoder version 3 / 4
                assert r.tag in sr.IGNORED_TAGS
                continue
            failures.append(r)
            continue
        if r.tag in (0x72, 0x60):
            continue
        if r.tag in DECODED:
            assert decoded is not None, hex(r.tag)  # every 0x61 is a battery record
        else:
            assert decoded is None
            assert r.tag in sr.IGNORED_TAGS + (0x41,)
    assert len(failures) == 1
    bad = failures[0]
    assert bad.tag == 0x46 and len(bad.body) == 5
    # F1-1: encode_temperatures output with its last byte removed: one more byte makes three plausible values.
    completions = [decode_record(0x46, bad.body + bytes([x])) for x in range(256)
                   if _decodes(0x46, bad.body + bytes([x]))]
    assert any(all(20 <= c <= 34 for c in d.celsius) for d in completions)
    ctls = Counter(r.ctl for r in records)
    assert len(ctls) > 100  # a seeded control byte per record, not one constant
    for tag in (0x41, 0x46, 0x47, 0x5D, 0x61, 0x75, 0x76, 0x80):
        assert counts[tag], hex(tag)
    assert sum(counts[t] for t in sr.IGNORED_TAGS) >= 3


def _decodes(tag, body):
    try:
        return decode_record(tag, body) is not None
    except LayoutError:
        return False


def test_stream_rates():
    syn = series(nights=3)
    rd = read(syn)
    true_ms = syn.truth.true_unix_ms
    records = unique_records(syn, rd)
    by_tag = {}
    for r in records:
        by_tag.setdefault(r.tag, []).append(true_ms[r.identity])
    span = max(true_ms.values()) - min(true_ms.values())
    assert len(by_tag[0x47]) == pytest.approx(span / 30_000, abs=2)
    assert len([r for r in records if r.tag == 0x46]) == pytest.approx(span / MIN + 1, abs=2)  # + the malformed one
    assert len(by_tag[0x85]) == pytest.approx(span / (10 * MIN), abs=2)
    assert len(by_tag[0x61]) == pytest.approx(span / HOUR, abs=2)
    assert len(by_tag[0x76]) == 3
    assert len(by_tag[0x42]) == 3            # one per phone sync
    assert len(by_tag[0x41]) == 1            # one boot
    assert len([r for r in records if r.tag in sr.IGNORED_TAGS]) >= 3
    for r in records:
        if r.tag == 0x5D:
            assert len(r.body) == 12         # six pairs
        if r.tag == 0x46 and len(r.body) == 6:
            assert len(decode_record(0x46, r.body).celsius) == 3
    for gap in (b - a for a, b in zip(sorted(by_tag[0x5D]), sorted(by_tag[0x5D])[1:])):
        assert gap == 30 * MIN or gap > 8 * HOUR  # every 30 minutes at night
    # 0x80: about 10 % of beats are quality 0 or out of range.
    beats = [b for r in records if r.tag == 0x80 for b in decode_record(0x80, r.body).beats]
    bad = [b for b in beats if b[1] != 1 or not 300 <= b[0] <= 2000]
    assert 0.07 < len(bad) / len(beats) < 0.14


# --- The truth matches what was encoded --------------------------------------------------------------

@pytest.mark.parametrize("options", CONFIGS)
def test_the_truth_holds_every_record_once(options):
    syn = series(**options)
    rd = read(syn)
    phone = [r for r in rd.records if r.session in phone_sessions(syn)]
    identities = [r.identity for r in phone]
    assert len(identities) == len(set(identities))            # the phone uploads each record once
    assert set(identities) == set(syn.truth.true_unix_ms) == set(syn.truth.boot_of)
    assert len(syn.truth.true_unix_ms) == len(identities)


@pytest.mark.parametrize("options", CONFIGS)
def test_anchors_carry_the_true_time(options):
    syn = series(**options)
    true_ms = syn.truth.true_unix_ms
    anchors = 0
    for r in unique_records(syn, read(syn)):
        if r.tag in (0x42, 0x85):
            anchor = decode_record(r.tag, r.body)
            assert anchor.unix_s * 1000 == true_ms[r.identity]
            anchors += 1
    if options.get("write_clock_records") is False:
        assert anchors == 0
    else:
        assert anchors > 6 * 24 * options.get("nights", 3) * 0.5


@pytest.mark.parametrize("options", CONFIGS)
def test_the_counter_runs_at_one_ms_per_ms_between_boots_and_stalls(options):
    """Within a boot, true time minus ring_ms only changes by a stall; ring_ms rises in delivery order."""
    syn = series(**options)
    true_ms, boot_of = syn.truth.true_unix_ms, syn.truth.boot_of
    records = unique_records(syn, read(syn))
    origins = Counter()
    previous = None
    for r in records:
        origin = true_ms[r.identity] - r.ring_ms
        origins[(boot_of[r.identity], origin)] += 1
        if previous is not None and boot_of[previous.identity] == boot_of[r.identity]:
            assert r.ring_ms >= previous.ring_ms
            assert true_ms[r.identity] >= true_ms[previous.identity]
        previous = r
    boots = Counter(boot for boot, _ in origins)
    expected_stalls = len(options.get("stalls", ()))
    assert sum(boots.values()) == len(boots) + expected_stalls
    assert sorted(boots) == list(range(1 + len(options.get("reboots", ()))))


@pytest.mark.parametrize("options", CONFIGS)
def test_night_truth_matches_the_records(options):
    syn = series(**options)
    rd = read(syn)
    true_ms = syn.truth.true_unix_ms
    records = unique_records(syn, rd)
    entries = tz_entries(rd)

    windows = []
    for r in records:
        if r.tag == 0x76:
            w = decode_record(0x76, r.body)
            origin = true_ms[r.identity] - r.ring_ms
            windows.append((origin + w.start_ds * 100, origin + w.end_ds * 100))
    nights = merged_windows(windows)
    assert len(nights) == len(syn.truth.nights) == options.get("nights", 3)
    pairs = []
    for r in records:
        if r.tag == 0x5D:
            decoded = decode_record(0x5D, r.body).pairs
            pairs += zip(stamped(true_ms[r.identity], len(decoded), BIN), decoded)
    motion = [(true_ms[r.identity], decode_record(0x47, r.body).motion_seconds) for r in records if r.tag == 0x47]
    skin = []
    for r in records:
        if r.tag == 0x75:
            decoded = decode_record(0x75, r.body).celsius
            skin += zip(stamped(true_ms[r.identity], len(decoded), 30_000), decoded)
    skin46 = [(true_ms[r.identity], max(decode_record(0x46, r.body).celsius))
              for r in records if r.tag == 0x46 and len(r.body) == 6]

    for (start, end), truth in zip(nights, syn.truth.nights):
        assert truth.start_utc == EPOCH + timedelta(milliseconds=start)
        assert truth.end_utc == EPOCH + timedelta(milliseconds=end)
        assert truth.start_utc.tzinfo is not None
        assert 20 * MIN <= end - start <= 20 * HOUR
        zone = ZoneInfo(zone_at(entries, end))
        assert truth.day == truth.end_utc.astimezone(zone).date()
        inside = [p for t, p in pairs if start <= t < end]
        assert inside and all(hr and rmssd for hr, rmssd in inside)
        assert truth.lowest_hr == min(hr for hr, _ in inside)
        assert [hr for hr, _ in inside].count(truth.lowest_hr) == 1  # a dip to one known minimum
        assert truth.mean_rmssd == sum(r for _, r in inside) / len(inside)
        epochs = (end - start) // BIN
        sums = [0] * epochs
        for t, m in motion:
            if start <= t < end and (t - start) // BIN < epochs:
                sums[(t - start) // BIN] += m
        assert truth.awake_epochs == sum(s >= 20 for s in sums)
        assert all(s >= 30 or s <= 15 for s in sums)  # clear of the threshold of 20
        slots = math.ceil((end - start) / 30_000)
        covered = {(t - start) // 30_000 for t, _ in motion if start <= t < end}
        assert len(covered) >= 0.8 * slots
        # The plateau is the 0.95 quantile of each stream, and neither its median nor its maximum (M23).
        night_skin = [c for t, c in skin if start <= t <= end]
        assert statistics.median(night_skin) < quantile(night_skin, 0.95) == truth.skin_plateau_c < max(night_skin)
        assert min(night_skin) >= 30.0
        night46 = [c for t, c in skin46 if start <= t <= end]
        assert statistics.median(night46) < quantile(night46, 0.95) == truth.skin_plateau_c < max(night46)
        assert min(night46) >= 30.0
        # How many values lie below and above the plateau: floors of 55 % and 75 % of n, so the share below can be
        # just under 55 % (measured 54.8 % to 75.0 %), and 1 to n // 100 above.
        for stream in (night_skin, night46):
            n = len(stream)
            below = sum(c < truth.skin_plateau_c for c in stream)
            assert n * 55 // 100 <= below <= n * 75 // 100
            assert 1 <= sum(c > truth.skin_plateau_c for c in stream) <= n // 100


@pytest.mark.parametrize("options", CONFIGS)
def test_hr_bins_match_the_records(options):
    syn = series(**options)
    records = unique_records(syn, read(syn))
    bins = independent_bins(records, syn.truth.true_unix_ms)
    truth = {utc_ms(k): v for k, v in syn.truth.hr_bins.items()}
    assert truth == bins
    for key in syn.truth.hr_bins:
        assert key.tzinfo is not None and utc_ms(key) % BIN == 0
    night_bins = sum(1 for r in records if r.tag == 0x5D) * 6
    assert len(truth) > night_bins  # day bins too


@pytest.mark.parametrize("options", CONFIGS)
def test_0x75_samples_fall_on_the_night_0x47_times(options):
    """M03: dated as F2 dates them (stamped at the last sample, 30 s apart), the 0x75 samples are exactly at the
    instants of the night's 0x47 records, one each."""
    syn = series(**options)
    true_ms = syn.truth.true_unix_ms
    records = unique_records(syn, read(syn))
    motion = sorted(true_ms[r.identity] for r in records if r.tag == 0x47)
    samples = sorted(t for r in records if r.tag == 0x75
                     for t in stamped(true_ms[r.identity], len(decode_record(0x75, r.body).celsius), 30_000))
    night_motion = [t for n in syn.truth.nights for t in motion if utc_ms(n.start_utc) <= t < utc_ms(n.end_utc)]
    assert len(night_motion) > 700 * len(syn.truth.nights)
    assert samples == night_motion


@pytest.mark.parametrize("options", [c for c in CONFIGS if c.get("write_clock_records", True)])
def test_every_0x42_carries_tz_byte_0(options):
    """M16: the app sends `12 09 <u64 LE seconds> <tz byte>` with tz byte 0 (v3 E1, "Ring clock"); the 0x42 is that."""
    syn = series(**options)
    clocks = [r for r in unique_records(syn, read(syn)) if r.tag == 0x42]
    assert len(clocks) == len(syn.truth.nights)
    for r in clocks:
        assert len(r.body) == 9 and r.body[8] == 0
        assert decode_record(0x42, r.body).tz_byte == 0


def test_derive_over_the_decoded_records_gives_the_truth():
    """WP3d's derive, fed the decoded records at their true times, writes the nights and bins of the truth."""
    syn = series(nights=4, split_night=2)
    rd = read(syn)
    true_ms = syn.truth.true_unix_ms
    records = unique_records(syn, rd)
    samples, origin = [], {}
    for k, r in enumerate(records):
        try:
            decoded = decode_record(r.tag, r.body)
        except LayoutError:
            continue
        if decoded is not None:
            samples.append(derive.Sample(unix_ms=true_ms[r.identity], record_id=k, decoded=decoded))
            origin[k] = true_ms[r.identity] - r.ring_ms
    tz = TimezoneMap([(EPOCH + timedelta(milliseconds=at), ZoneInfo(z)) for at, z in tz_entries(rd)])
    rows = derive.derive(samples, tz, "SYNTHETIC0001", lambda rid, ds: origin[rid] + ds * 100)

    assert len(rows.sessions) == len(syn.truth.nights) == 4
    for session, night in zip(rows.sessions, syn.truth.nights):
        assert session["day"] == night.day
        assert session["bedtime_start"] == tz.to_local(night.start_utc).replace(microsecond=0)
        assert session["bedtime_end"] == tz.to_local(night.end_utc).replace(microsecond=0)
        assert session["lowest_heart_rate"] == night.lowest_hr
        assert session["average_hrv"] == derive.half_up(Fraction(night.mean_rmssd).limit_denominator(1000))
        assert session["awake_time"] == 300 * night.awake_epochs
        assert session["type"] == "long_sleep"
    heart_rate = {ts: bpm for ts, bpm, _ in rows.heart_rate}
    assert heart_rate == {tz.to_local(k): v for k, v in syn.truth.hr_bins.items()}
    for night in syn.truth.nights:
        lo, hi = tz.to_local(night.start_utc), tz.to_local(night.end_utc)
        skin = [c for ts, c in rows.temperature if lo <= ts <= hi]
        assert statistics.median(skin) < quantile(skin, 0.95) == night.skin_plateau_c < max(skin)


# --- Options -----------------------------------------------------------------------------------------

def test_a_reboot_restarts_the_counter_and_the_truth_knows_each_boot():
    syn = series(nights=4, reboots=(1, 3))
    rd = read(syn)
    boot_of = syn.truth.boot_of
    records = unique_records(syn, rd)
    boots = [r for r in records if r.tag == 0x41]
    assert len(boots) == 3
    assert [boot_of[b.identity] for b in boots] == [0, 1, 2]
    assert all(1_000 <= b.ring_ms < 60_000 for b in boots)
    # Delivery order is storage order: each boot's records follow its 0x41, and the counter falls only there.
    current = -1
    for previous, r in zip(records, records[1:]):
        if r.tag == 0x41:
            current += 1
            assert r.ring_ms < previous.ring_ms
        else:
            assert r.ring_ms >= previous.ring_ms
    for r in records:
        assert boot_of[r.identity] == sum(1 for b in boots if syn.truth.true_unix_ms[b.identity] <=
                                          syn.truth.true_unix_ms[r.identity]) - 1
    # The session after a reboot holds the old boot's last records and the new boot's first, in one upload.
    for b in boots[1:]:
        session = [r for r in rd.records if r.identity == b.identity][0].session
        boots_in_session = {boot_of[r.identity] for r in rd.session_records(session)}
        assert boots_in_session == {boot_of[b.identity] - 1, boot_of[b.identity]}
    # A reboot during the day before night i: night i is entirely in the new boot.
    true_ms = syn.truth.true_unix_ms
    for i, boot in ((1, 1), (3, 2)):
        night = syn.truth.nights[i]
        inside = [r for r in records if utc_ms(night.start_utc) <= true_ms[r.identity] < utc_ms(night.end_utc)]
        assert {boot_of[r.identity] for r in inside} == {boot}


def test_a_stall_stops_the_counter_while_time_goes_on():
    syn = series(nights=3, stalls=(1,))
    records = unique_records(syn, read(syn))
    true_ms = syn.truth.true_unix_ms
    jumps = []
    for a, b in zip(records, records[1:]):
        shift = (true_ms[b.identity] - b.ring_ms) - (true_ms[a.identity] - a.ring_ms)
        if shift:
            jumps.append((a, b, shift))
    assert len(jumps) == 1
    a, b, shift = jumps[0]
    assert 45 * MIN <= shift <= 90 * MIN                     # beyond the 30-minute tolerance of E1
    assert true_ms[b.identity] - true_ms[a.identity] >= shift  # nothing is written while the counter stands still
    assert b.ring_ms - a.ring_ms <= 60_000
    assert syn.truth.boot_of[a.identity] == syn.truth.boot_of[b.identity] == 0
    night = syn.truth.nights[1]
    assert utc_ms(syn.truth.nights[0].end_utc) < true_ms[a.identity] < utc_ms(night.start_utc)


def test_a_time_zone_change():
    syn = series(nights=4, tz_changes=((2, "Asia/Tokyo"),))
    rd = read(syn)
    entries = tz_entries(rd)
    assert [z for _, z in entries] == ["Europe/Lisbon", "Asia/Tokyo"]
    change = entries[1][0]
    nights = syn.truth.nights
    assert utc_ms(nights[1].end_utc) < change < utc_ms(nights[2].start_utc)
    for night in nights[2:]:
        local = night.start_utc.astimezone(ZoneInfo("Asia/Tokyo"))
        assert (local.hour, local.minute) >= (22, 15) or local.hour == 0  # bedtime near 23:00 in Tokyo
        assert night.day == night.end_utc.astimezone(ZoneInfo("Asia/Tokyo")).date()
    # Each entry travels once when every upload succeeds at once: the first session after it is recorded.
    order = chronological(syn, rd)
    carried = [[e.at_ms for e in rd.headers(s)[0].tz_log] for s in order]
    assert carried == [[entries[0][0]], [], [change], []]
    for s in order:
        tz = {h.phone.tz for h in rd.headers(s)}
        assert len(tz) == 1
    assert rd.headers(order[2])[0].phone.tz == "Asia/Tokyo"
    for s in order:
        assert all(h.tz_log == rd.headers(s)[0].tz_log for h in rd.headers(s))  # every batch of a session


def test_an_undelivered_tz_entry_is_sent_again():
    syn = series(nights=5, tz_changes=((1, "America/New_York"),), upload_delay=(1, 3))
    rd = read(syn)
    entries = tz_entries(rd)
    order = chronological(syn, rd)
    carried = [[e.at_ms for e in rd.headers(s)[0].tz_log] for s in order]
    change = entries[1][0]
    # Sessions 1 to 3 are uploaded after session 3: the change recorded before night 1 travels in all three.
    assert carried == [[entries[0][0]], [change], [change], [change], []]


def test_a_large_offset_change():
    syn = series(nights=4, tz="Pacific/Kiritimati", tz_changes=((2, "Pacific/Pago_Pago"),))
    rd = read(syn)
    assert [z for _, z in tz_entries(rd)] == ["Pacific/Kiritimati", "Pacific/Pago_Pago"]
    offsets = {h.phone.utc_offset_s for _, _, b in rd.batches for h in [b.header]}
    assert offsets == {14 * 3600, -11 * 3600}
    days = [n.day for n in syn.truth.nights]
    assert days == sorted(days)
    starts = [n.start_utc for n in syn.truth.nights]
    assert all(b - a > timedelta(hours=8) for a, b in zip(starts, starts[1:]))


@pytest.mark.parametrize("options, wrong_reading", [
    # Lisbon is at +1 h at the start and at 0 by the first sync: the first entry's offset is not the batch's.
    (dict(start_utc=datetime(2026, 10, 24, tzinfo=timezone.utc), nights=2, dst_fallback=True), "at capture"),
    # Session 0 waits for session 2, so its Lisbon entry also travels in session 1, which is in Tokyo.
    (dict(upload_delay=(0, 3), tz_changes=((1, "Asia/Tokyo"),), nights=4), "phone's zone"),
])
def test_a_tz_log_offset_is_its_zone_at_its_own_instant(options, wrong_reading):
    """M35: utc_offset_s of a tz_log entry is the offset of the entry's zone at the entry's at_ms."""
    rd = read(series(**options))
    told_apart = set()
    for _, _, batch in rd.batches:
        header = batch.header
        for e in header.tz_log:
            zone = ZoneInfo(e.tz)
            assert e.utc_offset_s == zone.utcoffset(EPOCH + timedelta(milliseconds=e.at_ms)).total_seconds()
            captured = EPOCH + timedelta(milliseconds=header.session.captured_at_ms)
            if e.utc_offset_s != zone.utcoffset(captured).total_seconds():
                told_apart.add("at capture")
            if e.utc_offset_s != header.phone.utc_offset_s:
                told_apart.add("phone's zone")
    assert wrong_reading in told_apart  # the series has an entry that the wrong reading would get wrong


def test_dst_fallback_needs_a_night_across_the_transition():
    # Europe/Lisbon falls back at 02:00 WEST on Sunday 2026-10-25.
    syn = series(start_utc=datetime(2026, 10, 23, 12, tzinfo=timezone.utc), nights=3, dst_fallback=True)
    zone = ZoneInfo("Europe/Lisbon")
    crossing = [n for n in syn.truth.nights if n.start_utc.astimezone(zone).utcoffset() !=
                n.end_utc.astimezone(zone).utcoffset()]
    assert len(crossing) == 1
    night = crossing[0]
    repeated = datetime(2026, 10, 25, 0, 0, tzinfo=timezone.utc), datetime(2026, 10, 25, 2, 0, tzinfo=timezone.utc)
    assert night.start_utc <= repeated[0] and repeated[1] <= night.end_utc
    assert night.day.isoformat() == "2026-10-25"
    with pytest.raises(ValueError, match="dst_fallback"):
        series(dst_fallback=True)


def test_a_second_device_uploads_the_same_records_from_cursor_zero():
    base = series(nights=3)
    syn = series(nights=3, second_device=True)
    rd = read(syn)
    assert [s.device for s in syn.sessions] == [sr.PHONE_DEVICE] * 3 + [sr.SECOND_DEVICE]
    assert syn.sessions[:3] == base.sessions and syn.truth == base.truth
    second = rd.session_records(3)
    phone = [r for r in rd.records if r.session < 3]
    assert [(r.identity, r.ctl, r.flags) for r in second] == [(r.identity, r.ctl, r.flags) for r in phone]
    headers = rd.headers(3)
    assert headers[0].session.cursor_start_ms == 0
    assert all(h.tz_log == [] and h.clock_set is None and h.battery is None for h in headers)
    assert headers[-1].session.final and headers[-1].anchor.ring_ms == second[-1].ring_ms
    assert headers[-1].anchor.unix_ms > max(syn.truth.true_unix_ms.values())
    assert len({h.session.id for h in headers} & {h.session.id for s in range(3) for h in rd.headers(s)}) == 0


def test_the_phone_anchor_is_the_last_record_and_late():
    for options in ({}, dict(write_clock_records=False)):
        syn = series(nights=3, **options)
        rd = read(syn)
        for s in phone_sessions(syn):
            headers, records = rd.headers(s), rd.session_records(s)
            final = headers[-1]
            assert final.session.final and final.anchor is not None
            assert final.anchor.ring_ms == records[-1].ring_ms
            true = syn.truth.true_unix_ms[records[-1].identity]
            assert 0 < final.anchor.unix_ms - true < 2 * MIN  # late-biased, by seconds
            assert final.clock_set.unix_s * 1000 == final.clock_set.at_ms
            if not options:
                assert records[-1].tag == 0x42 and decode_record(0x42, records[-1].body).unix_s == (
                    final.clock_set.unix_s)
            assert all(h.anchor is None for h in headers[:-1])
            assert [h.session.cursor_start_ms for h in headers[1:]] == [h.session.cursor_end_ms for h in headers[:-1]]


def _binds(records, x, a):
    """Amendment 1, E1-2: x (index) binds to anchor a (index) in delivery order, forward or backward."""
    lo, hi = sorted((x, a))
    early, late = records[lo].ring_ms, records[hi].ring_ms
    if not 0 <= late - early <= HOUR:
        return False
    return all(early - 60_000 <= r.ring_ms <= late + 60_000 for r in records[lo + 1:hi])


@pytest.mark.parametrize("options", [dict(reboots=(1,), stalls=(2,), nights=4, second_device=True), ALL_OPTIONS])
def test_with_clock_records_every_record_binds_to_an_anchor_of_its_own_boot(options):
    """What WP3p's upload-delay test needs (amendment 1, F3-4): no record is left unbound, in any batch."""
    syn = series(**options)
    boot_of = syn.truth.boot_of
    earliest = utc_ms(datetime(2025, 1, 1, tzinfo=timezone.utc)) // 1000
    for _, _, batch in read(syn).batches:
        records = batch.records
        anchors = [i for i, r in enumerate(records)
                   if r.tag in (0x42, 0x85) and decode_record(r.tag, r.body).unix_s >= earliest]
        for x, r in enumerate(records):
            after = bisect.bisect_left(anchors, x)
            forward = anchors[after:after + 1]
            backward = anchors[max(bisect.bisect_right(anchors, x) - 1, 0):bisect.bisect_right(anchors, x)]
            bound = next((a for a in forward + backward if _binds(records, x, a)), None)
            assert bound is not None, (r.tag, r.ring_ms)
            a = records[bound]
            assert boot_of[(a.tag, a.ring_ms, a.body)] == boot_of[(r.tag, r.ring_ms, r.body)]


def test_without_clock_records_only_the_anchors_are_missing():
    full = series(nights=3, reboots=(1,))
    bare = series(nights=3, reboots=(1,), write_clock_records=False)
    full_ids = {k: v for k, v in full.truth.true_unix_ms.items() if k[0] not in (0x42, 0x85)}
    assert bare.truth.true_unix_ms == full_ids
    assert bare.truth.nights == full.truth.nights and bare.truth.hr_bins == full.truth.hr_bins
    assert not any(r.tag in (0x42, 0x85) for r in read(bare).records)


def test_packing_options_do_not_change_a_record():
    base = series(nights=5)
    for options in (dict(late_session=1), dict(out_of_order=2), dict(upload_delay=(1, 3)),
                    dict(unfinished_session=2), dict(second_device=True)):
        syn = series(nights=5, **options)
        assert syn.truth == base.truth, options


def test_late_session():
    base = series(nights=4)
    syn = series(nights=4, late_session=1)
    assert [s.upload_after for s in syn.sessions] == [0, 3, 2, 3]
    assert sr.upload_order(syn) == [0, 2, 3, 1]
    assert [s.batches for s in syn.sessions] == [s.batches for s in base.sessions]
    with_second = series(nights=4, late_session=3, second_device=True)
    assert [s.upload_after for s in with_second.sessions] == [0, 1, 2, 4, 4]
    assert sr.upload_order(with_second) == [0, 1, 2, 4, 3]


def test_unfinished_session():
    base = series(nights=3)
    syn = series(nights=3, unfinished_session=1)
    rd = read(syn)
    headers = rd.headers(1)
    assert not any(h.session.final for h in headers)
    assert all(h.anchor is None for h in headers)
    assert syn.sessions[1].batches == base.sessions[1].batches[:-1]
    assert syn.sessions[0] == base.sessions[0] and syn.sessions[2] == base.sessions[2]


def test_split_night():
    syn = series(nights=3, split_night=1)
    rd = read(syn)
    true_ms = syn.truth.true_unix_ms
    records = unique_records(syn, rd)
    windows = []
    for r in records:
        if r.tag == 0x76:
            w = decode_record(0x76, r.body)
            origin = true_ms[r.identity] - r.ring_ms
            windows.append((origin + w.start_ds * 100, origin + w.end_ds * 100))
    night = syn.truth.nights[1]
    mine = sorted(w for w in windows if utc_ms(night.start_utc) <= w[0] < utc_ms(night.end_utc))
    assert len(mine) == 2 and len(windows) == 4
    (s1, e1), (s2, e2) = mine
    assert 15 * MIN <= s2 - e1 <= 40 * MIN                     # merges: the gap is under 60 minutes
    assert e1 - s1 >= 20 * MIN and e2 - s2 >= 20 * MIN
    assert (utc_ms(night.start_utc), utc_ms(night.end_utc)) == (s1, e2)
    # The gap is awake.
    gap = [decode_record(0x47, r.body).motion_seconds for r in records
           if r.tag == 0x47 and e1 + 15_000 <= true_ms[r.identity] < s2 - 15_000]
    assert gap and min(gap) >= 3


def test_upload_delay():
    syn = series(nights=5, upload_delay=(1, 3))
    assert [s.upload_after for s in syn.sessions] == [0, 3, 3, 3, 4]
    assert sr.upload_order(syn) == [0, 3, 1, 2, 4]


def test_out_of_order():
    base = series(nights=4)
    syn = series(nights=4, out_of_order=1)
    assert [s.upload_after for s in syn.sessions] == [0, 1, 2, 3]
    assert [s.batches for s in syn.sessions] == [base.sessions[i].batches for i in (0, 2, 1, 3)]
    assert sr.upload_order(syn) == [0, 1, 2, 3]


def test_upload_plan_gives_a_server_clock_that_never_goes_back():
    syn = series(nights=5, upload_delay=(1, 3), second_device=True, unfinished_session=4)
    plan = sr.upload_plan(syn)
    assert [(p.session, p.seq) for p in plan] == [(j, q) for j in sr.upload_order(syn)
                                                  for q in range(len(syn.sessions[j].batches))]
    times = [p.received_at_ms for p in plan]
    assert times == sorted(times) and len(set(times)) == len(times)
    for p in plan:
        batch = wire.parse_batch(p.body)
        assert p.body == syn.sessions[p.session].batches[p.seq]
        assert p.received_at_ms >= batch.header.session.captured_at_ms + sr.UPLOAD_LATENCY_MS
    # The delayed sessions are received after session 3 was captured.
    last_of_3 = wire.parse_batch(syn.sessions[3].batches[-1]).header.session.captured_at_ms
    assert all(p.received_at_ms > last_of_3 for p in plan if p.session in (1, 2))


def with_upload_after(upload_after: list) -> sr.Synthetic:
    base = series(nights=len(upload_after))
    return sr.Synthetic([replace(s, upload_after=a) for s, a in zip(base.sessions, upload_after)], base.truth)


@pytest.mark.parametrize("upload_after, error, match", [
    ([0, 0, 2], ValueError, "listed before it"),   # a step back: session 1 used to be left out ([0, 2])
    ([1, 0], ValueError, "listed before it"),      # a cycle of two: both used to be left out ([])
    ([1, 2, 0], ValueError, "listed before it"),   # a cycle of three
    ([0, 5], ValueError, "no such session"),       # out of range: session 1 used to be left out ([0])
    ([0, 2], ValueError, "no such session"),       # one past the end
    ([0, -1], ValueError, "no such session"),
    ([0, True], TypeError, "must be an int"),
])
def test_upload_order_refuses_an_upload_after_that_would_leave_a_session_out(upload_after, error, match):
    syn = with_upload_after(upload_after)
    with pytest.raises(error, match=match):
        sr.upload_order(syn)
    with pytest.raises(error, match=match):
        sr.upload_plan(syn)


@pytest.mark.parametrize("upload_after, order", [
    ([0, 1, 2], [0, 1, 2]),
    ([1, 2, 2], [2, 1, 0]),                         # a chain of waits, all forward
    ([2, 2, 2], [2, 0, 1]),
    ([2, 1, 2], [1, 2, 0]),
])
def test_upload_order_of_valid_waits(upload_after, order):
    assert sr.upload_order(with_upload_after(upload_after)) == order


def recursive_order(upload_after):
    """The order as the docstring of `upload_order` states it, written with recursion."""
    order, waiting = [], {}

    def emit(j):
        order.append(j)
        for w in waiting.pop(j, []):
            emit(w)

    for j, after in enumerate(upload_after):
        if after == j:
            emit(j)
        else:
            waiting.setdefault(after, []).append(j)
    return order


def test_upload_order_of_random_valid_waits_is_the_stated_order():
    rng = random.Random(3)
    waits = 0
    for _ in range(500):
        n = rng.randint(1, 12)
        upload_after = [rng.choice([j, j, rng.randint(j, n - 1)]) for j in range(n)]
        order = sr._order(upload_after)
        assert order == recursive_order(upload_after)
        assert sorted(order) == list(range(n))
        for j, after in enumerate(upload_after):      # a session comes after the one it waits for
            assert after == j or order.index(after) < order.index(j)
        waits += sum(after != j for j, after in enumerate(upload_after))
    assert waits > 500


def test_upload_order_of_a_forward_chain_of_5000_sessions():
    """Each session waits for the next: valid, and as deep as the list. A recursive walk raised RecursionError."""
    n = 5_000
    assert n > sys.getrecursionlimit()
    chain = [min(j + 1, n - 1) for j in range(n)]
    assert sr._order(chain) == list(range(n - 1, -1, -1))
    with pytest.raises(RecursionError):                # control: the chain is deep enough to break recursion
        recursive_order(chain)
    base = series(nights=1)
    syn = sr.Synthetic([replace(base.sessions[0], upload_after=after) for after in chain], base.truth)
    assert sr.upload_order(syn) == list(range(n - 1, -1, -1))
    # every session waiting for the last one: wide instead of deep
    assert sr._order([n - 1] * n) == [n - 1] + list(range(n - 1))


def dated_by_the_clock(syn: sr.Synthetic) -> list[tuple[tuple, Optional[clock.Dated]]]:
    """
    Every record's date under ring/clock.py, as the raw store would hold the series: a record is inserted once, by
    the first batch that carries it in upload order; binding uses the rows a batch inserted; the seen time is the
    batch's `received_at_ms`; R anchors are the 0x42 and 0x85 records, P anchors the batch headers' anchors.
    """
    seen, batches, anchors = {}, [], []
    for pk, upload in enumerate(sr.upload_plan(syn), 1):
        batch = wire.parse_batch(upload.body)
        inserted = []
        for r in batch.records:
            identity = (r.tag, r.ring_ms, r.body)
            if identity in seen:
                continue
            seen[identity] = rid = len(seen) + 1
            anchor = None
            if r.tag in (layouts.TAG_TIME_SYNC, layouts.TAG_RTC_BEACON):
                anchor = decode_record(r.tag, r.body).unix_s * 1000
                anchors.append(clock.Anchor("R", r.ring_ms, anchor, rid))
            inserted.append((rid, r.ring_ms, anchor is not None, identity))
        if batch.header.anchor is not None:
            anchors.append(clock.Anchor("P", batch.header.anchor.ring_ms, batch.header.anchor.unix_ms, pk))
        batches.append((inserted, upload.received_at_ms))
    table = clock.build_segments(anchors)
    out = []
    for inserted, received in batches:
        bound = clock.bind_batch([clock.BatchRow(q, ring_ms, rid, anchor)
                                  for q, (rid, ring_ms, anchor, _) in enumerate(inserted)])
        out += [(identity, clock.date_record(table, ring_ms, received, bound[rid]))
                for rid, ring_ms, _, identity in inserted]
    return out


def late_groups(syn: sr.Synthetic) -> dict[int, list[int]]:
    """{error in ms: the true times of the records dated with that error}; no record may be undated."""
    truth, groups = syn.truth.true_unix_ms, {}
    for identity, dated in dated_by_the_clock(syn):
        assert dated is not None and not dated.approx
        groups.setdefault(dated.unix_ms - truth[identity], []).append(truth[identity])
    return groups


def test_without_a_stall_the_clock_dates_every_record_at_its_true_time():
    syn = sr.generate(7, datetime(2026, 1, 5, 12, tzinfo=timezone.utc), 6, reboots=(3,))
    groups = late_groups(syn)
    assert set(groups) == {0} and len(groups[0]) == len(syn.truth.true_unix_ms)


@pytest.mark.parametrize("stalls, records, late", [
    # (records dated late, seconds of true time they span, seconds late), one entry per stall:
    # 92.8 minutes late by 53.7; 82.5 by 46.7 and 110.7 by 77.2
    ((2,), 27_626, [(308, 5_565, 3_222)]),
    ((1, 4), 27_390, [(275, 4_950, 2_804), (367, 6_640, 4_630)]),
])
def test_the_known_limit_of_a_stall_as_the_built_clock_dates_it(stalls, records, late):
    """KNOWN LIMIT (amendment 15, "G-1 (generator)", its vector; the module docstring under `stalls`): the records
    of the stall's length plus 30 to 40 minutes before a stall are dated late by the stall's length; every other
    record is exact. This pins the limit so that a change of the dating rule shows here; it is not a wish."""
    syn = sr.generate(7, datetime(2026, 1, 5, 12, tzinfo=timezone.utc), 6, stalls=stalls)
    groups = late_groups(syn)
    assert sum(len(v) for v in groups.values()) == records
    measured = sorted((min(v), len(v), (max(v) - min(v)) // 1000, e // 1000) for e, v in groups.items() if e)
    assert [m[1:] for m in measured] == late
    for first, _, _, _ in measured:
        (error,) = [e for e, v in groups.items() if e and min(v) == first]
        span = max(groups[error]) - first
        assert 29 * MIN <= span - error <= 40 * MIN            # the stall's length plus 30 to 40 minutes
        # nothing else in that stretch is dated right: the late records are every record of the stretch
        assert not [t for t in groups[0] if first <= t <= first + span]


@pytest.mark.parametrize("options, error", [
    (dict(seed="1"), TypeError),
    (dict(seed=True), TypeError),
    (dict(start_utc=datetime(2026, 3, 1, 12)), ValueError),
    (dict(start_utc=datetime(2026, 3, 1, 12, 0, 0, 500, tzinfo=timezone.utc)), ValueError),
    (dict(start_utc=datetime(2024, 12, 31, 12, tzinfo=timezone.utc)), ValueError),
    (dict(nights=0), ValueError),
    (dict(nights=2.0), ValueError),
    (dict(tz="Mars/Olympus"), ValueError),
    (dict(tz="localtime"), ValueError),
    (dict(serial="SYN-1"), ValueError),
    (dict(serial="A" * 33), ValueError),
    (dict(reboots=(3,)), ValueError),
    (dict(reboots=(1, 1)), ValueError),
    (dict(stalls=(-1,)), ValueError),
    (dict(tz_changes=((1, "Nowhere/Town"),)), ValueError),
    (dict(tz_changes=((1, "Europe/Lisbon"),)), ValueError),
    (dict(tz_changes=((1, "Asia/Tokyo"), (1, "Europe/Paris"))), ValueError),
    (dict(tz_changes=(1,)), ValueError),
    (dict(late_session=2), ValueError),
    (dict(late_session=3), ValueError),
    (dict(unfinished_session=3), ValueError),
    (dict(split_night=3), ValueError),
    (dict(out_of_order=2), ValueError),
    (dict(upload_delay=(1, 1)), ValueError),
    (dict(upload_delay=(1, 3)), ValueError),
    (dict(upload_delay=1), ValueError),
    (dict(late_session=0, upload_delay=(0, 2)), ValueError),
    (dict(late_session=1, out_of_order=0), ValueError),
    (dict(out_of_order=0, upload_delay=(1, 2)), ValueError),
    (dict(second_device=1), TypeError),
    (dict(write_clock_records=None), TypeError),
    (dict(dst_fallback="yes"), TypeError),
])
def test_invalid_options_are_refused(options, error):
    with pytest.raises(error):
        series(**options)


def test_late_session_may_be_the_last_night_only_with_a_second_device():
    with pytest.raises(ValueError):
        series(nights=3, late_session=2)
    assert series(nights=3, late_session=2, second_device=True).sessions[2].upload_after == 3


def test_an_aware_start_in_another_zone_is_the_same_instant():
    local = START.astimezone(ZoneInfo("America/New_York"))
    assert digest(series(start_utc=local)) == digest(series())


def test_all_options_together():
    syn = series(**ALL_OPTIONS)
    rd = read(syn)
    assert len(syn.sessions) == 6
    assert syn.sessions[0].upload_after == 5
    assert not wire.parse_batch(syn.sessions[3].batches[-1]).header.session.final
    assert len(syn.truth.nights) == 5
    assert sorted(set(syn.truth.boot_of.values())) == [0, 1]
    assert independent_bins(unique_records(syn, rd), syn.truth.true_unix_ms) == {
        utc_ms(k): v for k, v in syn.truth.hr_bins.items()}


def test_bodies_come_from_the_layouts_encoders_and_containers_from_wire():
    """I2: record bodies come only from the encoders in layouts.py; F1-1: opaque bodies only for ignored tags."""
    import ast

    source = Path(sr.__file__).read_text(encoding="utf-8")
    tree = ast.parse(source)
    imported = {alias.name for node in ast.walk(tree) if isinstance(node, (ast.Import, ast.ImportFrom))
                for alias in node.names}
    assert "struct" not in imported
    assert ".to_bytes(" not in source and "pack(" not in source
    used = {node.attr for node in ast.walk(tree) if isinstance(node, ast.Attribute)
            and isinstance(node.value, ast.Name) and node.value.id == "layouts"}
    assert {"encode_time_anchor", "encode_temperatures", "encode_hrv", "encode_beats", "encode_motion",
            "encode_bedtime", "encode_battery"} <= used
    wire_used = {node.attr for node in ast.walk(tree) if isinstance(node, ast.Attribute)
                 and isinstance(node.value, ast.Name) and node.value.id == "wire"}
    assert "encode_batch" in wire_used


def test_no_value_of_optional_type_is_missing_from_the_truth():
    syn = series(**ALL_OPTIONS)
    for night in syn.truth.nights:
        for name in ("day", "start_utc", "end_utc", "lowest_hr", "mean_rmssd", "awake_epochs", "skin_plateau_c"):
            value: Optional[object] = getattr(night, name)
            assert value is not None
        assert isinstance(night.lowest_hr, int) and isinstance(night.awake_epochs, int)
        assert isinstance(night.mean_rmssd, float) and isinstance(night.skin_plateau_c, float)


# --- clock_records (amendment 15, G-2) ---------------------------------------------------------------

BEACON, TIME_SYNC = 0x85, 0x42
SYNC_ONLY_CONFIGS = [
    dict(clock_records="sync_only"),
    dict(clock_records="sync_only", nights=1),
    dict(clock_records="sync_only", **ALL_OPTIONS),
    dict(clock_records="sync_only", **{k: v for k, v in VECTOR.items()}),
    dict(clock_records="sync_only", upload_delay=(0, 3), out_of_order=3, nights=5, tz="Asia/Tokyo"),
    dict(clock_records="sync_only", seed=5, tz_changes=((1, "Pacific/Kiritimati"), (2, "Pacific/Pago_Pago")),
         nights=4),
]


def without_clock_mode(options: dict) -> dict:
    return {k: v for k, v in options.items() if k != "clock_records"}


def phone_identities(syn: sr.Synthetic) -> list:
    """The identity of every record the phone uploaded, read from the upload bodies."""
    rd = read(syn)
    phone = set(phone_sessions(syn))
    return [r.identity for r in rd.records if r.session in phone]


def c3_e1_bound(syn: sr.Synthetic) -> int:
    """How many uploaded rows C3-E1 binds (an R anchor to its own run; another row when it is continuous with the
    first R anchor after it or the last before it in its batch). No row is uploaded twice in the series it is used on,
    so "the rows a batch inserted" are the batch's rows."""
    bound = 0
    for _, _, batch in read(syn).batches:
        records = batch.records
        anchors = [i for i, r in enumerate(records) if r.tag in (TIME_SYNC, BEACON)]
        for x, r in enumerate(records):
            after = bisect.bisect_left(anchors, x)
            near = anchors[max(after - 1, 0):after] + anchors[after:after + 1]
            bound += x in near or any(_binds(records, x, a) for a in near)
    return bound


@pytest.mark.parametrize("options", [o for o, _, _ in PINNED])
def test_clock_records_all_is_the_default_byte_for_byte(options):
    """G-2: "the default mode's output is byte-identical with and without `clock_records="all"`". The PINNED set
    includes `write_clock_records=False`, with which "all" still means no clock record."""
    plain, named = series(**options), series(clock_records="all", **options)
    assert named.sessions == plain.sessions
    assert digest(named) == digest(plain)
    assert named.truth == plain.truth


@pytest.mark.parametrize("options", SYNC_ONLY_CONFIGS)
def test_sync_only_is_the_default_without_its_0x85(options):
    """G-2, "Expected behaviour, exactly", for the vector's arguments and for other option sets."""
    default, sync = series(**without_clock_mode(options)), series(**options)
    uploaded, default_uploaded = phone_identities(sync), phone_identities(default)
    assert len(uploaded) == len(set(uploaded))
    beacons = {i for i in default_uploaded if i[0] == BEACON}
    assert len(beacons) > 100 * options.get("nights", 3)
    assert set(uploaded) == set(default_uploaded) - beacons
    assert len(uploaded) == len(default_uploaded) - len(beacons)
    assert not any(i[0] == BEACON for i in uploaded)
    assert sync.truth.nights == default.truth.nights
    assert sync.truth.hr_bins == default.truth.hr_bins
    assert sync.truth.true_unix_ms == {k: v for k, v in default.truth.true_unix_ms.items() if k[0] != BEACON}
    assert sync.truth.boot_of == {k: v for k, v in default.truth.boot_of.items() if k[0] != BEACON}
    assert set(sync.truth.true_unix_ms) == set(uploaded)        # the truth is about exactly what was uploaded
    assert [s.upload_after for s in sync.sessions] == [s.upload_after for s in default.sessions]
    assert [s.device for s in sync.sessions] == [s.device for s in default.sessions]


@pytest.mark.parametrize("options", SYNC_ONLY_CONFIGS)
def test_sync_only_writes_one_0x42_at_each_sync(options):
    """G-2: "the ring writes a 0x42 at each phone sync": one per session, the session's last record, carrying the
    time the phone set (the header's clock_set) and the true time."""
    syn = series(**options)
    rd = read(syn)
    sessions = phone_sessions(syn)
    assert len(sessions) == len(syn.truth.nights)
    for s in sessions:
        records, headers = rd.session_records(s), rd.headers(s)
        clocks = [r for r in records if r.tag == TIME_SYNC]
        assert len(clocks) == 1 and clocks[0] is records[-1]
        anchor = decode_record(TIME_SYNC, clocks[0].body)
        assert anchor.unix_s == headers[0].clock_set.unix_s and anchor.tz_byte == 0
        assert anchor.unix_s * 1000 == syn.truth.true_unix_ms[clocks[0].identity]
        if headers[-1].session.final:
            assert headers[-1].anchor.ring_ms == clocks[0].ring_ms


@pytest.mark.parametrize("options", SYNC_ONLY_CONFIGS)
def test_sync_only_batches_are_cut_anew_in_storage_order(options):
    """G-2: "Batches are cut anew (at most 4,096 records a fetch)": every fetch but a session's last is full, and the
    records are delivered in the order the ring stored them (true time)."""
    syn = series(**options)
    rd = read(syn)
    true_ms = syn.truth.true_unix_ms
    for s in range(len(syn.sessions)):
        data = [b for q, _, b in rd.batches if q == s and b.records]
        assert all(len(b.records) == sr.FETCH_MAX_RECORDS for b in data[:-1])
        assert 0 < len(data[-1].records) <= sr.FETCH_MAX_RECORDS
        times = [true_ms[r.identity] for r in rd.session_records(s)]
        assert times == sorted(times)
    assert all(not b.records for _, _, b in rd.batches if b.header.session.final)


@pytest.mark.parametrize("options", [dict(clock_records="sync_only", reboots=(1,), nights=4),
                                     dict(clock_records="sync_only", **ALL_OPTIONS)])
def test_the_truth_matches_the_records_in_sync_only_too(options):
    """The checks that recompute the truth from the decoded records, run on the new mode (they do not look at 0x85)."""
    test_every_batch_parses_and_re_encodes_to_the_same_bytes(options)
    test_the_truth_holds_every_record_once(options)
    test_the_counter_runs_at_one_ms_per_ms_between_boots_and_stalls(options)
    test_night_truth_matches_the_records(options)
    test_hr_bins_match_the_records(options)
    test_0x75_samples_fall_on_the_night_0x47_times(options)
    test_every_0x42_carries_tz_byte_0(options)


def test_the_vector_of_amendment_15_g2():
    """The table of G-2 for seed 7, 2026-01-05T12:00Z, 6 nights, reboots=(2,), upload_delay=(1, 3): the record
    counts, the anchors of each boot (the two R segments) and the bound rows. The table's `ambiguous` and
    wrongly-dated columns need clock.py and belong to WP3p."""
    rows = {}
    for name, extra in (("default", {}), ("none", dict(write_clock_records=False)),
                        ("sync_only", dict(clock_records="sync_only"))):
        syn = series(**VECTOR, **extra)
        tags = Counter(i[0] for i in phone_identities(syn))
        by_boot = Counter(boot for identity, boot in syn.truth.boot_of.items() if identity[0] in (TIME_SYNC, BEACON))
        rows[name] = (sum(tags.values()), tags[TIME_SYNC], tags[BEACON], [by_boot[0], by_boot[1]], c3_e1_bound(syn))
    assert rows["default"] == (27_801, 6, 836, [284, 558], 27_801)
    assert rows["none"] == (26_959, 0, 0, [0, 0], 0)
    assert rows["sync_only"] == (26_965, 6, 0, [2, 4], 1_166)
    assert rows["sync_only"][0] == rows["default"][0] - rows["default"][2]      # 26,965 = 27,801 - 836


def test_sync_only_leaves_most_records_of_a_late_upload_unbound():
    """What a1 F3-4 as reworded by G-2 relies on: with an anchor only at each sync, a batch's records more than an hour
    from its 0x42 have nothing to bind to, while with the default's 0x85 every record binds."""
    sync = series(**VECTOR, clock_records="sync_only")
    total = len(phone_identities(sync))
    assert 0 < c3_e1_bound(sync) < total // 10
    default = series(**VECTOR)
    assert c3_e1_bound(default) == len(phone_identities(default))


@pytest.mark.parametrize("value", ["", "ALL", "Sync_only", "sync-only", "none", "beacons", " all", None, 1, True, False,
                                   b"all", ("all",), ["sync_only"]])
def test_an_unknown_clock_records_value_is_refused(value):
    with pytest.raises(ValueError, match="clock_records"):
        series(clock_records=value)
    with pytest.raises(ValueError, match="clock_records"):
        series(clock_records=value, write_clock_records=False)


def test_sync_only_without_clock_records_is_refused():
    """G-2: `clock_records="sync_only"` with `write_clock_records=False` is a ValueError; the message names both."""
    with pytest.raises(ValueError, match="sync_only.*write_clock_records"):
        series(clock_records="sync_only", write_clock_records=False)
    # The other three combinations are accepted, and "all" with no clock records writes none.
    bare = series(clock_records="all", write_clock_records=False)
    assert not any(i[0] in (TIME_SYNC, BEACON) for i in phone_identities(bare))
    assert Counter(i[0] for i in phone_identities(series(clock_records="sync_only")))[TIME_SYNC] == 3
    assert Counter(i[0] for i in phone_identities(series(clock_records="all", write_clock_records=True)))[BEACON] > 300


def test_write_clock_records_must_still_be_a_bool_whatever_the_clock_mode():
    for mode in ("all", "sync_only"):
        with pytest.raises(TypeError):
            series(clock_records=mode, write_clock_records=None)


def test_clock_records_is_keyword_only_and_defaults_to_all():
    import inspect

    parameter = inspect.signature(sr.generate).parameters["clock_records"]
    assert parameter.kind is inspect.Parameter.KEYWORD_ONLY and parameter.default == "all"
    assert list(inspect.signature(sr.generate).parameters)[-1] == "clock_records"   # added after every old option
