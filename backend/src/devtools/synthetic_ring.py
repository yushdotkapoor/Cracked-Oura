"""
Synthetic ring uploads for tests (design v3, section I2, extended by amendment 1 F1-1 and I2-1 and by amendment 3
C3-I2). Seeded and invented: no value here comes from a real ring, a real export or a real person.

    generate(seed, start_utc, nights, ...) -> Synthetic(sessions, truth)

Every body of a tag that `layouts.decode_record` reads is built by an encoder of ring/layouts.py, except 0x72 and
0x60: they are still IGNORED_TAGS, drawn as seeded random bytes so the pinned byte streams do not move, and since
decoder version 3 (WP-C, 0x72) and 4 (WP-E, 0x60) some of those bodies decode and the others are decode errors.
Bodies of the other tags are seeded random bytes (amendment 1, F1-1), and the one malformed 0x46 is
`encode_temperatures` output with its last byte removed. Every upload body is built by `wire.encode_batch`, with the
header in the canonical form of amendment 1, A2-2. Nothing here touches a database, the network or the wall clock;
the only file it reads is the zone database (through zoneinfo), and it writes none.

What is simulated
-----------------
The ring. A millisecond counter that starts near zero at the start (boot 0) and again at every reboot, and runs at
exactly one millisecond per millisecond: no drift, so the truth is exact. The ring writes, on fixed grids of true time
(all whole seconds): 0x41 at each boot; 0x42 at each phone sync (the app's `12 09`) and 0x85 every 10 minutes, both
carrying the true Unix seconds, unless `write_clock_records` is false, which leaves only the phone anchors (and see
`clock_records` below for a ring that writes the 0x42 but no 0x85); 0x46 every
minute (three values, the largest about 32 C by day and following the night's skin curve at night); 0x47 every 30 s;
0x5d every 30 minutes at night (six pairs, 5 minutes apart, stamped at the last); 0x75 at night (ten 30-second
samples per record, stamped at the last; a shorter last record); 0x80 once per 5-minute UTC bin by day (beats starting
1 to 2 minutes into the bin, about 10 % of them quality 0 or out of range, and in half the records a pair of plausible
outliers, half and double the typical interval, that F2's 30 % test removes); 0x76 once per night, a few minutes after
waking; 0x61 every hour; three records of ignored tags a day; and one malformed 0x46, in the first half hour.

Nights. Bedtime is 23:00 local time (+-45 minutes) in the zone of that night, at least 8 hours after the previous sync
(or the start); a night lasts 6.5 to 8.5 hours. Night bounds sit on the 0x47 grid, so each 30-second slot and each
5-minute epoch holds exactly one, resp. ten, 0x47 records, 15 s from the slot edges. The 0x76 bounds are deciseconds
of the counter, so a night's true bounds are the target instants floored to the counter's 100 ms grid.

Sessions. One phone session per night: a sync 20 to 60 minutes after waking uploads every record written since the
previous sync, in storage order (true time order), as one batch per fetch of at most 4,096 records, then the final
batch (0 records, with the phone anchor: the last record's ring_ms and the phone time at the summary of the fetch that
delivered it). The simulation ends at the last sync. Each record is uploaded with flags 0x03 and a seeded ctl byte that
depends only on the record.

Options (integer options are night indexes; reading of the design, where it leaves room, in brackets):

- `reboots`: the ring stops and boots again during the day before that night [1 to 10 minutes with no record; the new
  counter starts between 1 and 60 s]. Records of the old boot written before the reboot and the new boot's records are
  uploaded by the next sync, in storage order.
- `stalls`: the counter stops for 45 to 90 minutes during the day before that night and then continues from where it
  stopped [no record is written while it is stopped, so every record keeps a unique identity].
  KNOWN LIMIT (amendment 15, "G-1 (generator)"): the design's clock rule (amendment 3, C3-E1) cannot date the
  records written shortly before a stall to their true_unix_ms. The anchors after the stall form a new segment,
  later by the stall's length; the counter is continuous across the stall, so the batch's run of anchors touches
  both segments, and a bound record takes the later segment wherever rule 3 allows it: back to 30 minutes before
  the last anchor written before the stall, on the later segment's clock. So the records of the stall's length plus
  30 to 40 minutes before the stall are dated late by the stall's length. Measured with ring/clock.py as built:
  seed 7 from 2026-01-05T12:00Z, 6 nights, `stalls=(2,)`: 308 of 27,626 records, those of the last 92.8 minutes,
  are 53.7 minutes late and every other record is exact; `stalls=(1, 4)`: 275 and 367 records (82.5 and 110.7
  minutes), late by 46.7 and 77.2 minutes; over 80 stalls of 40 other seeds: 255 to 422 records over 76 to 127
  minutes, always the stall's length plus 29.8 to 39.6 minutes. The truth stays the simulated instant. Pipeline
  tests must not compare the dated records of a series with `stalls` to the truth.
- `tz_changes`: (night, zone): the wearer is in that zone from that night on. The phone records the tz_log entry 5 to
  25 minutes after the previous sync [the first time the app runs after landing]; the night is 23:00 in the new zone.
- `dst_fallback`: [a check, not a change: some night must span a fall-back transition of its zone, both copies of the
  repeated local hour inside the night; otherwise ValueError. The calendar comes from `start_utc`.]
- `second_device`: a second client connects 5 minutes after the last phone sync and uploads every record from cursor
  0 under its own device name: no clock set, no battery, an empty tz_log; its final batch has its own anchor. It is
  the last session in the list.
- `late_session`: that night's session is uploaded after every other session (`upload_after` = the last index).
- `unfinished_session`: that night's session has no final batch (the link was lost after the last fetch): its data
  batches are complete, it carries no phone anchor.
- `split_night`: that night has two 0x76 windows with a 15 to 40 minute awake gap between them, which merge into one
  session (gap under 60 minutes, F2) [one 0x76 per window, so this night has two].
- `upload_delay` (first, nights): the sessions of nights first .. first+nights-1 are uploaded only after the last
  session of that stretch [`upload_after` = its index; at least two nights].
- `out_of_order`: that night's session is listed after the next night's [the two sessions swap places in the list;
  `upload_after` stays their own index].
- `clock_records` (amendment 15, G-2): which clock records the ring writes. `"all"`, the default: the 0x42 at each
  sync and the 0x85 every 10 minutes, as described above. `"sync_only"`: the 0x42 at each sync and no 0x85, the ring
  whose only anchors are its syncs. Nothing else differs: the records are the default's with every 0x85 removed,
  `nights` and `hr_bins` are the default's, and `true_unix_ms` and `boot_of` lack only the 0x85 keys. The fetches
  are cut anew (still at most 4,096 records each), so batch boundaries and final anchors are not the default's.
  Any other value: ValueError. [`write_clock_records` stays the master switch and keeps its meaning: false means
  no 0x42 and no 0x85 whatever else is asked, so `clock_records="all"` with it false is what it always was, and
  `clock_records="sync_only"` with it false asks for a 0x42 that may not be written: ValueError.]

`late_session`, `out_of_order` (with the night after it) and `upload_delay` may not touch the same night. None of the
upload options changes a record: they only change how the sessions are packed and ordered.

tz_log. Every batch of a phone session carries the entries the phone has recorded by the session's sync and that no
earlier upload has delivered: an upload delivers when its first batch is received (see `upload_plan`), which is after
the session ends. The first entry is the starting zone at the start.

Uploading. `upload_order(synthetic)` lists the sessions in the order `upload_after` gives; `upload_plan(synthetic)`
lists every batch in that order with a server clock for it (`received_at_ms`), which the decoder takes as the records'
seen time. Neither is in the design's signature; they only apply `upload_after`, and refuse (ValueError) one that is
out of range or points back to an earlier session, rather than leave a session out.

Truth
-----
- `nights`: one NightTruth per night: `day`, the local date of the end in the zone the uploaded tz_log puts there;
  `start_utc`, `end_utc` (aware UTC) of the merged 0x76 window; `lowest_hr` and `mean_rmssd` over its 0x5d pairs
  (none has a zero value); `awake_epochs`, the full 5-minute epochs from the start whose 0x47 motion sums to 20 s or
  more (awake epochs sum to at least 30, the others to at most 15); `skin_plateau_c`, the night's plateau: the
  linear 0.95 quantile (as raw_metrics takes it) of the night's 0x75 values, and also of its 0x46 skin values (the
  largest value of each 0x46). In each stream the median is below it and the maximum above it: a ramp from 1.2 to
  2.5 C below over the first 30 to 70 minutes, then dips and a few peaks of up to 0.3 C. Of a stream's n values,
  n * 55 // 100 to n * 75 // 100 are below the plateau (measured over 384 streams: 54.8 % to 75.0 %; the floor
  takes the lower end just under 55 %) and 1 to n // 100 above it. The repeated-local-time rule of D3 is not
  applied.
- `hr_bins`: the heart rate F2 puts in each 5-minute UTC bin (key: the bin start, aware UTC): the 0x5d HR by night
  (one pair per bin) and half_up(60000 / median kept interval) by day, where the kept intervals of each 0x80 record have
  an exact median by construction. The repeated-local-time rule of D3 is not applied.
- `boot_of`, `true_unix_ms`: for every record, keyed by (tag, ring_ms, body), the boot that wrote it (0 at the start)
  and the true UTC instant in ms (the last sample of a 0x5d or 0x75; the first beat's reference time of a 0x80).
"""
from __future__ import annotations

import hashlib
import json
import random
import re
import uuid
import zoneinfo
from bisect import bisect_right
from dataclasses import dataclass, field
from datetime import date, datetime, time, timedelta, timezone
from functools import lru_cache
from typing import Optional, Sequence

from backend.src.ring import layouts, wire

__all__ = [
    "PHONE_DEVICE",
    "SECOND_DEVICE",
    "NightTruth",
    "Truth",
    "SyntheticSession",
    "Synthetic",
    "PlannedUpload",
    "generate",
    "upload_order",
    "upload_plan",
]

# --- Clients (made-up strings) ---------------------------------------------------------------------
PHONE_DEVICE = "synthetic-phone"
SECOND_DEVICE = "synthetic-second"
_RING_INFO = {"hardware_id": "SYNTHETICHW", "firmware": "0.0.0-synthetic", "bootloader": None, "api": "0.0"}
_PHONE_INFO = {"app": "synthetic 1.0", "os": "iOS 17.5", "model": "iPhone15,2"}
_SECOND_INFO = {"app": "synthetic 1.0", "os": "Linux", "model": "home-server"}
RECORD_FLAGS = 0x03                       # bit 0: millisecond ring_ms; bit 1: ctl holds the control byte

# --- Time ------------------------------------------------------------------------------------------
SECOND_MS = 1_000
MINUTE_MS = 60_000
HOUR_MS = 3_600_000
DAY_MS = 86_400_000
EARLIEST_START = datetime(2025, 1, 1, tzinfo=timezone.utc)  # the decoder ignores ring clocks before this (E1)
_UNIX_S_MAX = 2 ** 32 - 1                 # 0x42 and 0x85 hold u32 seconds
_UNIX_EPOCH = datetime(1970, 1, 1, tzinfo=timezone.utc)
_NOT_ZONES = frozenset({"localtime", "posixrules"})

# --- Ring counter ----------------------------------------------------------------------------------
BOOT_COUNTER_MIN_S = 1                    # the counter at a boot's first record: 1 to 60 s, any millisecond
BOOT_COUNTER_MAX_S = 59
REBOOT_GAP_S = (60, 600)                  # the ring is off this long
STALL_S = (45 * 60, 90 * 60)              # the counter stands still this long (more than E1's 30-minute tolerance)
COUNTER_MS_PER_DS = 100                   # a 0x76 bound is deciseconds of the counter

# --- Days, nights, syncs ---------------------------------------------------------------------------
MIN_DAY_MS = 8 * HOUR_MS                  # from the previous sync (or the start) to the next bedtime
EVENT_AFTER_SYNC_MS = 30 * MINUTE_MS      # a reboot or stall starts this long after the previous sync ...
EVENT_BEFORE_BED_MS = 60 * MINUTE_MS      # ... and ends this long before bedtime
BEDTIME = time(23, 0)
BEDTIME_JITTER_MIN = 45
EPOCH_MS = 300_000
NIGHT_EPOCHS = (78, 102)                  # 6.5 to 8.5 hours ...
NIGHT_EXTRA_SLOTS = (1, 9)                # ... plus a partial epoch of 1 to 9 slots of 30 s
SYNC_AFTER_WAKE_S = (20 * 60, 60 * 60)
BEDTIME_RECORD_DELAY_S = (60, 600)        # 0x76 is written this long after the window's end
SPLIT_FIRST_EPOCHS = (24, 48)             # split night: the first window, in epochs
SPLIT_GAP_EPOCHS = (3, 8)                 # and the awake gap: 15 to 40 minutes, under F2's 60-minute merge gap
SPLIT_RECORD_DELAY_S = (60, 120)
TZ_ENTRY_AFTER_SYNC_S = (5 * 60, 25 * 60)
DAY_BEATS_NIGHT_MARGIN_MS = 10 * MINUTE_MS  # no 0x80 bin closer than this to a night

# --- Phone session timing --------------------------------------------------------------------------
FETCH_MAX_RECORDS = 4096                  # the fetch asks for at most 4,096 events (G2)
CLOCK_TO_FETCH_MS = 2_000                 # `12 09`, 1 s, `0c 00`, then the first fetch
BATTERY_REPLY_MS = (1_000, 1_500)
FETCH_SUMMARY_MS = (1_500, 4_000)         # from one fetch's summary to the next
FINAL_AFTER_EMPTY_FETCH_MS = (100, 500)
SECOND_DEVICE_AFTER_MS = 5 * MINUTE_MS
UPLOAD_LATENCY_MS = 500                   # upload_plan: a batch is received this long after it is captured

# --- Streams (true time; phases relative to the start, except the 0x5d grid, which is UTC) ---------
MOTION_PERIOD_MS, MOTION_PHASE_MS = 30_000, 15_000
SLOT_MS = MOTION_PERIOD_MS
TEMPERATURE_PERIOD_MS, TEMPERATURE_PHASE_MS = 60_000, 5_000
BEACON_PERIOD_MS, BEACON_PHASE_MS = 600_000, 7_000
BATTERY_PERIOD_MS, BATTERY_PHASE_MS = HOUR_MS, 20 * MINUTE_MS + 3_000
HR_BIN_MS = 300_000
HRV_PAIR_PHASE_MS = 150_000               # pairs sit mid-bin
HRV_PAIRS_PER_RECORD = 6
HRV_EDGE_MS = 60_000                      # no pair closer than this to a night bound
SLEEP_TEMP_PERIOD_MS = 30_000
SLEEP_TEMP_SAMPLES_PER_RECORD = 10
BEATS_OFFSET_S = (60, 120)                # a 0x80 record starts this far into its bin
IGNORED_TAGS = (0x45, 0x50, 0x53, 0x60, 0x69, 0x72, 0x7E, 0x7F, 0x8B)
IGNORED_PER_DAY = 3
IGNORED_WITHIN_DAY_MS = 14 * HOUR_MS     # every series is longer (8 h + 6.5 h + 20 min), so day 0's are all in it
MALFORMED_AT_S = (60, 25 * 60)

# --- Physiology (centi-degrees, bpm, ms) -----------------------------------------------------------
PLATEAU_CENTI = (3450, 3580)
RAMP_DROP_CENTI = (120, 250)
RAMP_MS = (30 * MINUTE_MS, 70 * MINUTE_MS)
SKIN_BELOW_SHARE = (55, 75)               # % of a night's skin values below the plateau: the ramp and the dips
DIP_CENTI = (1, 30)
PEAK_CENTI = (1, 30)                      # and 1 to n // 100 of them above it
DAY_SKIN_CENTI = (3100, 3300)
SECOND_CHANNEL_BELOW_CENTI = (50, 300)
AMBIENT_CENTI = (2000, 2800)
NIGHT_HR_START = (60, 72)
NIGHT_HR_LOWEST = (44, 54)
NIGHT_HR_END = (55, 66)
NIGHT_HR_LOWEST_AT = (0.35, 0.65)
NIGHT_HR_NOISE = 2
RMSSD_MEAN = (30, 70)
RMSSD_SPREAD = 15
LATENCY_EPOCHS = (1, 4)
RESTLESS_STRETCHES = (2, 3)
RESTLESS_EPOCHS = (1, 3)
WAKE_EPOCHS = (1, 2)
AWAKE_MOTION_S = (3, 31)                  # ten records of at least 3 s: an awake epoch sums to at least 30
ASLEEP_MOVES = (0, 3)                     # an asleep epoch has at most three records of 1-5 s: at most 15
ASLEEP_MOVE_S = (1, 5)
DAY_MOTION_S = (0, 31)
DAY_IBI_MS = (632, 1000)                  # 60 to 95 bpm
GOOD_BEAT_PAIRS = (15, 20)                # 31 to 41 good beats: 2 n + 1
GOOD_BEAT_SPREAD = 0.08
BAD_BEATS = (3, 5)
BATTERY_LOW, BATTERY_FULL = 20, 100       # 1 % an hour, recharged at 20 %
BATTERY_START = (60, 95)
BATTERY_MV_BASE, BATTERY_MV_PER_PERCENT = 3400, 8
CLOCK_RECORDS_ALL, CLOCK_RECORDS_SYNC_ONLY = "all", "sync_only"   # the values of `clock_records` (amendment 15, G-2)
_PRIORITY = {0x41: 0, 0x42: 2}            # same instant: a boot record first, the clock record last


# --- Public types ----------------------------------------------------------------------------------

@dataclass(frozen=True)
class NightTruth:
    day: date
    start_utc: datetime
    end_utc: datetime
    lowest_hr: int
    mean_rmssd: float
    awake_epochs: int
    skin_plateau_c: float


@dataclass(frozen=True)
class Truth:
    nights: list[NightTruth]
    hr_bins: dict[datetime, int]
    boot_of: dict[tuple[int, int, bytes], int]
    true_unix_ms: dict[tuple[int, int, bytes], int]


@dataclass(frozen=True)
class SyntheticSession:
    device: str
    batches: list[bytes]                  # ORB1 bodies, in session order
    upload_after: int                     # the index of the session after which it is uploaded; normally its own


@dataclass(frozen=True)
class Synthetic:
    sessions: list[SyntheticSession]
    truth: Truth


@dataclass(frozen=True)
class PlannedUpload:
    session: int                          # index in Synthetic.sessions
    seq: int                              # index in that session's batches
    body: bytes
    received_at_ms: int                   # a server clock for the upload: never before the batch was captured


# --- Internal types --------------------------------------------------------------------------------

@dataclass(frozen=True)
class _Stretch:
    """Over [begin_ms, end_ms) the counter runs steadily: ring_ms = t - origin_ms."""

    begin_ms: int
    end_ms: int
    origin_ms: int
    boot: int


@dataclass
class _Night:
    index: int
    zone: str
    targets: list[tuple[int, int]]        # target windows on the motion grid; two for a split night
    record_ms: list[int]                  # when each window's 0x76 is written
    sync_ms: int
    start_ms: int = 0                     # the true merged window, on the counter's 100 ms grid
    end_ms: int = 0
    full_epochs: int = 0
    motion: dict[int, int] = field(default_factory=dict)   # 0x47 value at each motion-grid time of the night
    curve: tuple[int, int, int, int] = (0, 0, 0, 0)        # see _skin_curve
    skin_rng: Optional[random.Random] = None               # the dips and peaks of the night's 0x46 values


@dataclass(frozen=True)
class _Record:
    t: int
    tag: int
    body: bytes
    ring_ms: int
    boot: int

    @property
    def identity(self) -> tuple[int, int, bytes]:
        return self.tag, self.ring_ms, self.body


@dataclass
class _Session:
    device: str
    index: int                            # chronological, per device
    night: Optional[int]
    sync_ms: int
    records: list[_Record]
    cursor_ms: int                        # the marker's ring_ms before the session (0: from the start)
    final: bool
    clock_set: Optional[dict]
    battery: Optional[dict]
    zone: str
    info: dict
    summaries: list[int]                  # phone time at each data fetch's summary
    final_at_ms: int
    ids: list[str]                        # session id, then one batch id per batch
    tz_log: list[dict]

    @property
    def captured(self) -> list[int]:
        return self.summaries + ([self.final_at_ms] if self.final else [])


# --- Helpers ---------------------------------------------------------------------------------------

def _rng(seed: int, *parts: object) -> random.Random:
    # A string seed is hashed with SHA-512 by random.Random: independent of PYTHONHASHSEED and stable across runs.
    return random.Random(":".join(["synthetic_ring", str(seed), *(str(p) for p in parts)]))


def _ms(moment: datetime) -> int:
    delta = moment - _UNIX_EPOCH
    return (delta.days * DAY_MS) + delta.seconds * SECOND_MS + delta.microseconds // 1000


def _utc(ms: int) -> datetime:
    return _UNIX_EPOCH + timedelta(milliseconds=ms)


def _ceil_to(value: int, base: int, phase: int = 0) -> int:
    """The smallest x >= value with x = phase (mod base)."""
    return value + (phase - value) % base


@lru_cache(maxsize=1)
def _known_zones() -> frozenset:
    return frozenset(z for z in zoneinfo.available_timezones() if z.rsplit("/", 1)[-1] not in _NOT_ZONES)


def _offset_s(zone: str, ms: int) -> int:
    return int(_utc(ms).astimezone(zoneinfo.ZoneInfo(zone)).utcoffset().total_seconds())


def _ctl(seed: int, tag: int, ring_ms: int, body: bytes) -> int:
    digest = hashlib.sha256(f"synthetic_ring:{seed}:{tag}:{ring_ms}:".encode() + body).digest()
    return digest[0]


def _uuid4(rng: random.Random) -> str:
    return str(uuid.UUID(int=rng.getrandbits(128), version=4))


def _header_bytes(header: dict) -> bytes:
    # Canonical form (amendment 1, A2-2): sorted keys, no whitespace, raw UTF-8.
    return json.dumps(header, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")


# --- Options ---------------------------------------------------------------------------------------

def _is_int(value: object) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def _night_index(name: str, value: object, nights: int) -> int:
    if not _is_int(value) or not 0 <= value < nights:
        raise ValueError(f"{name} must be a night index in [0, {nights})")
    return value


def _night_set(name: str, values: Sequence[int], nights: int) -> frozenset:
    indexes = [_night_index(name, v, nights) for v in values]
    if len(set(indexes)) != len(indexes):
        raise ValueError(f"{name} names a night twice")
    return frozenset(indexes)


def _zone(name: str, value: object) -> str:
    if not isinstance(value, str) or value not in _known_zones():
        raise ValueError(f"{name} must be an IANA time zone name")
    return value


def _validate(seed, start_utc, nights, tz, serial, reboots, stalls, tz_changes, second_device, late_session,
              unfinished_session, split_night, upload_delay, out_of_order) -> dict:
    if not _is_int(seed):
        raise TypeError("seed must be an int")
    if not isinstance(start_utc, datetime) or start_utc.tzinfo is None or start_utc.utcoffset() is None:
        raise ValueError("start_utc must be a timezone-aware datetime")
    if start_utc.microsecond:
        raise ValueError("start_utc must be a whole second")
    if start_utc < EARLIEST_START:
        raise ValueError("start_utc must not be before 2025-01-01")
    if not _is_int(nights) or nights < 1:
        raise ValueError("nights must be an int >= 1")
    _zone("tz", tz)
    if not isinstance(serial, str) or not re.fullmatch(r"[A-Za-z0-9]{1,32}", serial):
        raise ValueError("serial must match ^[A-Za-z0-9]{1,32}$")
    reboot_set = _night_set("reboots", reboots, nights)
    stall_set = _night_set("stalls", stalls, nights)

    changes = {}
    for change in tz_changes:
        if not isinstance(change, (tuple, list)) or len(change) != 2:
            raise ValueError("tz_changes holds (night index, zone name) pairs")
        night = _night_index("tz_changes", change[0], nights)
        if night in changes:
            raise ValueError("tz_changes names a night twice")
        changes[night] = _zone("tz_changes", change[1])
    if len(changes) + 1 > wire.MAX_TZ_LOG:
        raise ValueError(f"at most {wire.MAX_TZ_LOG - 1} tz_changes")
    zone, zones = tz, []
    for night in range(nights):
        if night in changes:
            if changes[night] == zone:
                raise ValueError("a tz_changes entry must change the zone")
            zone = changes[night]
        zones.append(zone)

    if not isinstance(second_device, bool):
        raise TypeError("second_device must be a bool")
    late = None if late_session is None else _night_index("late_session", late_session, nights)
    unfinished = None if unfinished_session is None else _night_index("unfinished_session", unfinished_session, nights)
    split = None if split_night is None else _night_index("split_night", split_night, nights)
    swapped = None if out_of_order is None else _night_index("out_of_order", out_of_order, nights)
    if swapped is not None and swapped + 1 >= nights:
        raise ValueError("out_of_order needs a next night")
    delay = None
    if upload_delay is not None:
        if not isinstance(upload_delay, (tuple, list)) or len(upload_delay) != 2:
            raise ValueError("upload_delay is (first night, nights)")
        first = _night_index("upload_delay", upload_delay[0], nights)
        length = upload_delay[1]
        if not _is_int(length) or length < 2 or first + length > nights:
            raise ValueError("upload_delay must cover at least two nights inside the series")
        delay = (first, length)
    if late is not None and late == nights - 1 and not second_device:
        raise ValueError("late_session cannot be the last session")
    touched = []
    if late is not None:
        touched.append({late})
    if swapped is not None:
        touched.append({swapped, swapped + 1})
    if delay is not None:
        touched.append(set(range(delay[0], delay[0] + delay[1])))
    for i, a in enumerate(touched):
        for b in touched[i + 1:]:
            if a & b:
                raise ValueError("late_session, out_of_order and upload_delay may not touch the same night")
    return {
        "start_ms": _ms(start_utc.astimezone(timezone.utc)), "reboots": reboot_set, "stalls": stall_set,
        "changes": changes, "zones": zones, "late": late, "unfinished": unfinished, "split": split,
        "swapped": swapped, "delay": delay,
    }


# --- Schedule --------------------------------------------------------------------------------------

def _bedtime_ms(not_before_ms: int, zone: str, jitter_min: int) -> int:
    """The first local BEDTIME (+ jitter) in `zone` at or after `not_before_ms`."""
    tzinfo = zoneinfo.ZoneInfo(zone)
    day = _utc(not_before_ms).astimezone(tzinfo).date() - timedelta(days=1)
    while True:
        local = datetime.combine(day, BEDTIME, tzinfo=tzinfo) + timedelta(minutes=jitter_min)  # wall-clock addition
        candidate = _ms(local.astimezone(timezone.utc))
        if candidate >= not_before_ms:
            return candidate
        day += timedelta(days=1)


def _schedule(seed: int, nights: int, tz: str, o: dict) -> tuple[list[_Night], list[tuple], list[tuple[int, str]]]:
    """Nights, ring events (("reboot", off, on) or ("stall", at, length)) and the phone's tz entries (at_ms, zone)."""
    start = o["start_ms"]
    prev = start
    plan, events = [], []
    tz_entries = [(start, tz)]
    for i in range(nights):
        zone = o["zones"][i]
        rng = _rng(seed, "night", i)
        jitter = rng.randint(-BEDTIME_JITTER_MIN, BEDTIME_JITTER_MIN)
        epochs = rng.randint(*NIGHT_EPOCHS)
        extra = rng.randint(*NIGHT_EXTRA_SLOTS)
        sync_delay = rng.randint(*SYNC_AFTER_WAKE_S) * SECOND_MS
        record_delay = rng.randint(*BEDTIME_RECORD_DELAY_S) * SECOND_MS
        if i in o["changes"]:
            at = prev + _rng(seed, "tz", i).randint(*TZ_ENTRY_AFTER_SYNC_S) * SECOND_MS
            tz_entries.append((at, zone))
        bed = _ceil_to(_bedtime_ms(prev + MIN_DAY_MS, zone, jitter), MOTION_PERIOD_MS, start % MOTION_PERIOD_MS)
        lo, hi = prev + EVENT_AFTER_SYNC_MS, bed - EVENT_BEFORE_BED_MS
        if i in o["reboots"]:
            r = _rng(seed, "reboot", i)
            off = lo + r.randint(0, (hi - lo) // 3 // SECOND_MS) * SECOND_MS
            events.append(("reboot", off, off + r.randint(*REBOOT_GAP_S) * SECOND_MS))
        if i in o["stalls"]:
            r = _rng(seed, "stall", i)
            length = r.randint(*STALL_S) * SECOND_MS
            first = lo + (hi - lo) // 2 // SECOND_MS * SECOND_MS
            events.append(("stall", first + r.randint(0, (hi - length - first) // SECOND_MS) * SECOND_MS, length))
        wake = bed + epochs * EPOCH_MS + extra * SLOT_MS
        targets, record_ms = [(bed, wake)], [wake + record_delay]
        if i == o["split"]:
            r = _rng(seed, "split", i)
            first_end = bed + r.randint(*SPLIT_FIRST_EPOCHS) * EPOCH_MS
            second_start = first_end + r.randint(*SPLIT_GAP_EPOCHS) * EPOCH_MS
            targets = [(bed, first_end), (second_start, wake)]
            record_ms = [first_end + r.randint(*SPLIT_RECORD_DELAY_S) * SECOND_MS, wake + record_delay]
        sync = wake + sync_delay
        plan.append(_Night(index=i, zone=zone, targets=targets, record_ms=record_ms, sync_ms=sync))
        prev = sync
    return plan, events, tz_entries


def _zone_at(tz_entries: list[tuple[int, str]], t: int) -> str:
    """The zone the server's map gives at t: the entry with the greatest at_ms <= t, else the first (E2)."""
    i = bisect_right([at for at, _ in tz_entries], t) - 1
    return tz_entries[max(i, 0)][1]


def _clock(seed: int, start: int, events: list[tuple]) -> list[_Stretch]:
    used: set[int] = set()

    def counter(boot: int) -> int:
        r = _rng(seed, "boot", boot)
        whole = r.randint(BOOT_COUNTER_MIN_S, BOOT_COUNTER_MAX_S)
        ms = r.randrange(SECOND_MS)
        while ms in used:  # distinct milliseconds: no two boots give one identity (true times are whole seconds)
            ms = (ms + 1) % SECOND_MS
        used.add(ms)
        return whole * SECOND_MS + ms

    stretches = [_Stretch(start, 2 ** 62, start - counter(0), 0)]
    boot = 0
    for event in sorted(events, key=lambda e: e[1]):
        last = stretches.pop()
        if event[0] == "reboot":
            _, off, on = event
            boot += 1
            stretches += [_Stretch(last.begin_ms, off, last.origin_ms, last.boot),
                          _Stretch(on, 2 ** 62, on - counter(boot), boot)]
        else:
            _, at, length = event
            stretches += [_Stretch(last.begin_ms, at, last.origin_ms, last.boot),
                          _Stretch(at + length, 2 ** 62, last.origin_ms + length, last.boot)]
    return stretches


class _Ring:
    def __init__(self, stretches: list[_Stretch], end_ms: int) -> None:
        self.stretches = stretches
        self.begins = [s.begin_ms for s in stretches]
        self.end_ms = end_ms

    def stretch(self, t: int) -> Optional[_Stretch]:
        i = bisect_right(self.begins, t) - 1
        if i < 0 or t > self.end_ms:
            return None
        s = self.stretches[i]
        return s if t < s.end_ms else None

    def floor_ds(self, t: int) -> int:
        """The instant of the counter's 100 ms tick at or before t."""
        s = self.stretch(t)
        return s.origin_ms + (t - s.origin_ms) // COUNTER_MS_PER_DS * COUNTER_MS_PER_DS

    def ds(self, t: int) -> int:
        s = self.stretch(t)
        return (t - s.origin_ms) // COUNTER_MS_PER_DS

    def recording_at_or_after(self, t: int) -> Optional[int]:
        """t if the ring records at t, else a second after the gap or stall that holds t; None after the end."""
        if self.stretch(t) is None:
            i = bisect_right(self.begins, t)
            t = self.begins[i] + SECOND_MS if i < len(self.begins) else t
        return t if self.stretch(t) is not None else None

    def recording(self, begin: int, end: int) -> bool:
        """True when the ring records over the whole of [begin, end]."""
        a, b = self.stretch(begin), self.stretch(end)
        return a is not None and a is b


# --- Records ---------------------------------------------------------------------------------------

class _Builder:
    def __init__(self, seed: int, ring: _Ring) -> None:
        self.seed = seed
        self.ring = ring
        self.records: list[_Record] = []

    def add(self, t: int, tag: int, body: bytes) -> Optional[_Record]:
        s = self.ring.stretch(t)
        if s is None:
            return None  # the ring was off or its counter stood still
        record = _Record(t=t, tag=tag, body=bytes(body), ring_ms=t - s.origin_ms, boot=s.boot)
        self.records.append(record)
        return record


def _grid(start: int, end: int, period: int, phase: int) -> range:
    first = _ceil_to(start, period, (start + phase) % period)
    return range(first, end + 1, period)


def _skin_curve(night: _Night, rng: random.Random) -> tuple[int, int, int, int]:
    """(plateau, drop at the start, ramp end, bed target), all centi-degrees or ms."""
    plateau = rng.randint(*PLATEAU_CENTI)
    drop = rng.randint(*RAMP_DROP_CENTI)
    ramp = rng.randint(RAMP_MS[0] // SECOND_MS, RAMP_MS[1] // SECOND_MS) * SECOND_MS
    return plateau, drop, night.targets[0][0] + ramp, night.targets[0][0]


def _skin_values(curve: tuple[int, int, int, int], times: Sequence[int], rng: random.Random) -> list[int]:
    """
    One stream's skin values at `times` (sorted, all in the night): the ramp, then the plateau with dips below it and
    a few peaks above it. The counts are fixed so that the linear 0.95 quantile is the plateau exactly while the
    median is below it and the maximum above it: with n values, `below` (ramp and dips) is n * 55 // 100 to
    n * 75 // 100 (so 54.8 % to 75.0 % of n as measured, not a full 55 % at the low end), more than half and at most
    the quantile's lower index, and `above` is 1 to n // 100, fewer than the values past its upper index. That holds
    for n >= 27; a night has at least 390 values in each stream.
    """
    plateau, drop, ramp_end, bed = curve
    n = len(times)
    ramp = [plateau - drop + drop * (t - bed) // (ramp_end - bed) for t in times if t < ramp_end]  # all below
    below = rng.randint(max(len(ramp), n // 2 + 1, n * SKIN_BELOW_SHARE[0] // 100), n * SKIN_BELOW_SHARE[1] // 100)
    above = rng.randint(1, max(1, n // 100))
    kinds = [-1] * (below - len(ramp)) + [1] * above + [0] * (n - below - above)
    rng.shuffle(kinds)
    return ramp + [plateau + k * rng.randint(*(DIP_CENTI if k < 0 else PEAK_CENTI)) for k in kinds]


def _awake_plan(epochs: int, rng: random.Random, gap: Optional[tuple[int, int]]) -> list[bool]:
    awake = [False] * epochs
    for e in range(rng.randint(*LATENCY_EPOCHS)):
        awake[e] = True
    for _ in range(rng.randint(*RESTLESS_STRETCHES)):
        length = rng.randint(*RESTLESS_EPOCHS)
        first = rng.randint(LATENCY_EPOCHS[1] + 2, epochs - WAKE_EPOCHS[1] - length - 1)
        for e in range(first, first + length):
            awake[e] = True
    for e in range(epochs - rng.randint(*WAKE_EPOCHS), epochs):
        awake[e] = True
    if gap is not None:
        for e in range(*gap):
            awake[e] = True
    return awake


def _night_records(b: _Builder, night: _Night, tz_entries: list[tuple[int, str]],
                   truth_bins: dict[int, int]) -> NightTruth:
    seed, ring = b.seed, b.ring
    bed, wake = night.targets[0][0], night.targets[-1][1]
    night.start_ms, night.end_ms = ring.floor_ds(bed), ring.floor_ds(wake)
    night.full_epochs = (night.end_ms - night.start_ms) // EPOCH_MS
    rng = _rng(seed, "body", night.index)

    # 0x76, one per window
    for (w_start, w_end), at in zip(night.targets, night.record_ms):
        b.add(at, layouts.TAG_BEDTIME, layouts.encode_bedtime(ring.ds(w_start), ring.ds(w_end)))

    # 0x5d: pairs mid-bin, groups of six, stamped at the last pair
    first_pair = _ceil_to(night.start_ms + HRV_EDGE_MS, HR_BIN_MS, HRV_PAIR_PHASE_MS)
    pair_times = list(range(first_pair, night.end_ms - HRV_EDGE_MS + 1, HR_BIN_MS))
    pair_times = pair_times[:len(pair_times) // HRV_PAIRS_PER_RECORD * HRV_PAIRS_PER_RECORD]
    count = len(pair_times)
    h_start, lowest, h_end = rng.randint(*NIGHT_HR_START), rng.randint(*NIGHT_HR_LOWEST), rng.randint(*NIGHT_HR_END)
    at_min = int(rng.uniform(*NIGHT_HR_LOWEST_AT) * (count - 1))
    rmssd_mean = rng.randint(*RMSSD_MEAN)
    pairs = []
    for k in range(count):
        if k <= at_min:
            base = h_start + (lowest + 3 - h_start) * k / max(at_min, 1)
        else:
            base = lowest + 3 + (h_end - lowest - 3) * (k - at_min) / (count - 1 - at_min)
        hr = max(lowest + 1, int(base) + rng.randint(-NIGHT_HR_NOISE, NIGHT_HR_NOISE))
        pairs.append([hr, max(5, rmssd_mean + rng.randint(-RMSSD_SPREAD, RMSSD_SPREAD))])
    pairs[at_min][0] = lowest
    for g in range(0, count, HRV_PAIRS_PER_RECORD):
        group = [tuple(p) for p in pairs[g:g + HRV_PAIRS_PER_RECORD]]
        b.add(pair_times[g + HRV_PAIRS_PER_RECORD - 1], layouts.TAG_HRV, layouts.encode_hrv(group))
    for at, (hr, _) in zip(pair_times, pairs):
        truth_bins[at // HR_BIN_MS * HR_BIN_MS] = hr

    # 0x75: 30-second samples on the motion grid, ten to a record, stamped at the last
    curve = _skin_curve(night, rng)
    sample_times = range(bed + MOTION_PHASE_MS, wake, SLEEP_TEMP_PERIOD_MS)
    samples = list(zip(sample_times, _skin_values(curve, sample_times, rng)))
    for g in range(0, len(samples), SLEEP_TEMP_SAMPLES_PER_RECORD):
        group = samples[g:g + SLEEP_TEMP_SAMPLES_PER_RECORD]
        body = layouts.encode_temperatures([c / 100 for _, c in group], tag=layouts.TAG_SLEEP_TEMPERATURE)
        b.add(group[-1][0], layouts.TAG_SLEEP_TEMPERATURE, body)

    # 0x47 at night: motion by plan, ten records per epoch
    gap = None
    if len(night.targets) == 2:
        gap = ((night.targets[0][1] - bed) // EPOCH_MS, (night.targets[1][0] - bed) // EPOCH_MS)
    awake = _awake_plan(night.full_epochs, rng, gap)
    night_motion = {}
    for epoch in range(night.full_epochs + 1):
        times = [t for t in range(bed + epoch * EPOCH_MS + MOTION_PHASE_MS, bed + (epoch + 1) * EPOCH_MS, SLOT_MS)
                 if t < wake]
        if epoch >= night.full_epochs or awake[epoch]:
            values = [rng.randint(*AWAKE_MOTION_S) for _ in times]
        else:
            values = [0] * len(times)
            for slot in rng.sample(range(len(times)), rng.randint(*ASLEEP_MOVES)):
                values[slot] = rng.randint(*ASLEEP_MOVE_S)
        night_motion.update(zip(times, values))
    night.motion = night_motion
    night.curve = curve
    night.skin_rng = _rng(seed, "skin46", night.index)

    zone = _zone_at(tz_entries, night.end_ms)
    return NightTruth(
        day=_utc(night.end_ms).astimezone(zoneinfo.ZoneInfo(zone)).date(),
        start_utc=_utc(night.start_ms),
        end_utc=_utc(night.end_ms),
        lowest_hr=lowest,
        mean_rmssd=sum(p[1] for p in pairs) / count,
        awake_epochs=sum(awake),
        skin_plateau_c=curve[0] / 100,
    )


def _day_records(b: _Builder, nights: list[_Night], start: int, end: int, write_beacons: bool,
                 truth_bins: dict[int, int]) -> None:
    seed, ring = b.seed, b.ring
    bounds = [(n.start_ms, n.end_ms, n) for n in sorted(nights, key=lambda n: n.start_ms)]
    starts = [s for s, _, _ in bounds]

    def night_at(t: int) -> Optional[_Night]:
        i = bisect_right(starts, t) - 1
        if i >= 0 and t < bounds[i][1]:
            return bounds[i][2]
        return None

    # 0x47 every 30 s: a day value is drawn for every slot, so the day stream does not depend on the nights
    rng = _rng(seed, "motion")
    for t in _grid(start, end, MOTION_PERIOD_MS, MOTION_PHASE_MS):
        value = rng.randint(*DAY_MOTION_S)
        night = night_at(t)
        if night is not None:
            value = night.motion.get(t, value)
        b.add(t, layouts.TAG_MOTION, layouts.encode_motion(value))

    # 0x46 every minute: three values, the largest the skin; at night the skin follows the night's curve
    rng = _rng(seed, "temperature")
    points = [(t, night_at(t), rng.randint(*DAY_SKIN_CENTI), rng.randint(*SECOND_CHANNEL_BELOW_CENTI),
               rng.randint(*AMBIENT_CENTI)) for t in _grid(start, end, TEMPERATURE_PERIOD_MS, TEMPERATURE_PHASE_MS)]
    night_skin: dict[int, int] = {}
    for night in nights:
        times = [t for t, at, *_ in points if at is night]
        night_skin.update(zip(times, _skin_values(night.curve, times, night.skin_rng)))
    for t, _, skin, second, ambient in points:
        skin = night_skin.get(t, skin)
        body = layouts.encode_temperatures([(skin - second) / 100, skin / 100, ambient / 100])
        b.add(t, layouts.TAG_TEMPERATURE, body)

    # 0x85 every 10 minutes. No other stream draws from a generator this loop uses, so leaving it out changes no
    # other record.
    if write_beacons:
        for t in _grid(start, end, BEACON_PERIOD_MS, BEACON_PHASE_MS):
            b.add(t, layouts.TAG_RTC_BEACON, layouts.encode_time_anchor(t // SECOND_MS, tag=layouts.TAG_RTC_BEACON))

    # 0x61 every hour
    for t in _grid(start, end, BATTERY_PERIOD_MS, BATTERY_PHASE_MS):
        level = _battery(seed, start, t)
        b.add(t, layouts.TAG_DEBUG_DATA,
              layouts.encode_battery(level, BATTERY_MV_BASE + BATTERY_MV_PER_PERCENT * level))

    # 0x80 by day: one record per UTC bin, drawn for every bin
    rng = _rng(seed, "beats")
    first_bin = _ceil_to(start, HR_BIN_MS)
    for bin_ms in range(first_bin, end - HR_BIN_MS + 1, HR_BIN_MS):
        offset = rng.randint(*BEATS_OFFSET_S) * SECOND_MS
        target = rng.randint(*DAY_IBI_MS)
        beats = _beats(rng, target)
        day = all(bin_ms + HR_BIN_MS <= s - DAY_BEATS_NIGHT_MARGIN_MS or bin_ms >= e + DAY_BEATS_NIGHT_MARGIN_MS
                  for s, e, _ in bounds)
        if day and ring.recording(bin_ms, bin_ms + HR_BIN_MS - 1):
            b.add(bin_ms + offset, layouts.TAG_BEATS, layouts.encode_beats(beats))
            truth_bins[bin_ms] = (2 * 60_000 + target) // (2 * target)  # half_up(60000 / target)


def _beats(rng: random.Random, target: int) -> list[tuple[int, int]]:
    """
    Beats whose plausible ones (quality 1, 300-2000 ms) have the median `target` exactly, and whose kept ones (also
    within 30 % of that median) are exactly the good ones: 2 n + 1 good intervals symmetric about the target, maybe
    one pair of plausible outliers (half and double), and 3 to 5 bad beats (quality 0 or an interval out of range).
    """
    spread = int(target * GOOD_BEAT_SPREAD)
    good = [target]
    for _ in range(rng.randint(*GOOD_BEAT_PAIRS)):
        d = rng.randint(0, spread)
        good += [target - d, target + d]
    rng.shuffle(good)
    beats = [(ibi, 1) for ibi in good]
    extra = []
    if rng.random() < 0.5:
        extra += [(target // 2, 1), (min(2 * target, 2000), 1)]
    for _ in range(rng.randint(*BAD_BEATS)):
        kind = rng.randrange(3)
        if kind == 0:
            extra.append((rng.randint(400, 1200), 0))
        elif kind == 1:
            extra.append((rng.randint(100, 299), 1))
        else:
            extra.append((rng.randint(2001, layouts.BEAT_IBI_MAX), 1))
    for beat in extra:
        beats.insert(rng.randint(0, len(beats)), beat)
    return beats


def _battery(seed: int, start: int, t: int) -> int:
    first = _rng(seed, "battery").randint(*BATTERY_START)
    cycle = BATTERY_FULL - BATTERY_LOW + 1
    hours = (t - start) // HOUR_MS
    return BATTERY_FULL - (hours + BATTERY_FULL - first) % cycle


def _other_records(b: _Builder, start: int, end: int, boot_starts: list[int]) -> None:
    seed = b.seed
    for boot, at in enumerate(boot_starts):
        b.add(at, 0x41, _rng(seed, "boot-body", boot).randbytes(8))
    for day in range((end - start) // DAY_MS + 1):
        rng = _rng(seed, "ignored", day)
        seconds = sorted(rng.sample(range(IGNORED_WITHIN_DAY_MS // SECOND_MS), IGNORED_PER_DAY))
        for s in seconds:
            tag = rng.choice(IGNORED_TAGS)
            body = rng.randbytes(rng.randint(1, 24))
            t = b.ring.recording_at_or_after(start + day * DAY_MS + s * SECOND_MS)
            if t is not None:
                b.add(t, tag, body)
    rng = _rng(seed, "malformed")
    t = start + rng.randint(*MALFORMED_AT_S) * SECOND_MS
    t = _ceil_to(t, TEMPERATURE_PERIOD_MS, (start + TEMPERATURE_PHASE_MS + 30 * SECOND_MS) % TEMPERATURE_PERIOD_MS)
    values = [rng.randint(*DAY_SKIN_CENTI) / 100, rng.randint(*DAY_SKIN_CENTI) / 100, rng.randint(*AMBIENT_CENTI) / 100]
    b.add(t, layouts.TAG_TEMPERATURE, layouts.encode_temperatures(values)[:-1])


# --- Sessions --------------------------------------------------------------------------------------

def _timing(rng: random.Random, sync_ms: int, fetches: int) -> tuple[int, list[int], int]:
    battery_at = sync_ms + rng.randint(*BATTERY_REPLY_MS)
    t = sync_ms + CLOCK_TO_FETCH_MS
    summaries = []
    for _ in range(fetches):
        t += rng.randint(*FETCH_SUMMARY_MS)
        summaries.append(t)
    t += rng.randint(*FETCH_SUMMARY_MS)   # the fetch that finds nothing new
    return battery_at, summaries, t + rng.randint(*FINAL_AFTER_EMPTY_FETCH_MS)


def _fetches(records: list[_Record]) -> list[list[_Record]]:
    return [records[i:i + FETCH_MAX_RECORDS] for i in range(0, len(records), FETCH_MAX_RECORDS)]


def _make_session(seed: int, device: str, index: int, night: Optional[int], sync_ms: int, records: list[_Record],
                  cursor_ms: int, final: bool, zone: str, clock_set: bool, battery: Optional[int]) -> _Session:
    rng = _rng(seed, "session", device, index)
    fetches = len(_fetches(records))
    battery_at, summaries, final_at = _timing(rng, sync_ms, fetches)
    ids = [_uuid4(rng) for _ in range(fetches + 2)]
    return _Session(
        device=device, index=index, night=night, sync_ms=sync_ms, records=records, cursor_ms=cursor_ms, final=final,
        clock_set={"unix_s": sync_ms // SECOND_MS, "tz_byte": 0, "at_ms": sync_ms} if clock_set else None,
        battery=None if battery is None else {
            "percent": battery, "charging_progress": 0, "charging_recommended": 0, "at_ms": battery_at},
        zone=zone, info=_PHONE_INFO if device == PHONE_DEVICE else _SECOND_INFO,
        summaries=summaries, final_at_ms=final_at, ids=ids, tz_log=[],
    )


def _bodies(session: _Session, serial: str, seed: int) -> list[bytes]:
    ring = dict(_RING_INFO, serial=serial)
    bodies = []
    cursor = session.cursor_ms
    fetches = _fetches(session.records)
    parts: list[tuple[list[_Record], int, bool]] = [(f, at, False) for f, at in zip(fetches, session.summaries)]
    if session.final:
        parts.append(([], session.final_at_ms, True))
    for seq, (records, captured, final) in enumerate(parts):
        anchor = None
        if final and session.records:
            anchor = {"ring_ms": session.records[-1].ring_ms, "unix_ms": session.summaries[-1]}
        end = records[-1].ring_ms if records else cursor
        header = {
            "v": 1,
            "batch_id": session.ids[1 + seq],
            "ring": ring,
            "session": {"id": session.ids[0], "seq": seq, "final": final, "cursor_start_ms": cursor,
                        "cursor_end_ms": end, "captured_at_ms": captured},
            "phone": dict(session.info, time_ms=captured, tz=session.zone,
                          utc_offset_s=_offset_s(session.zone, captured)),
            "battery": session.battery,
            "clock_set": session.clock_set,
            "anchor": anchor,
            "tz_log": session.tz_log,
        }
        wire_records = [wire.WireRecord(r.ring_ms, r.tag, _ctl(seed, r.tag, r.ring_ms, r.body), RECORD_FLAGS, r.body)
                        for r in records]
        bodies.append(wire.encode_batch(_header_bytes(header), wire_records))
        cursor = end
    return bodies


def _order(upload_after: Sequence[int]) -> list[int]:
    """
    Every index once. Each `upload_after[j]` must be j itself or a later index: a session waits only for one listed
    after it, so no cycle can form (a cycle needs a step back). Anything else would leave a session out: ValueError.
    """
    for j, after in enumerate(upload_after):
        if not _is_int(after):
            raise TypeError(f"upload_after of session {j} must be an int")
        if not 0 <= after < len(upload_after):
            raise ValueError(f"upload_after of session {j} is {after}: there is no such session")
        if after < j:
            raise ValueError(f"upload_after of session {j} is {after}, which is listed before it: a session may "
                             "only wait for a later one (a step back is how a cycle or a lost session arises)")
    order: list[int] = []
    waiting: dict[int, list[int]] = {}
    for j, after in enumerate(upload_after):
        if after != j:
            waiting.setdefault(after, []).append(j)
            continue
        # j, then the sessions waiting for it in list order, each followed at once by those waiting for it.
        # A stack and not recursion: a chain of waits can be as long as the list.
        stack = [j]
        while stack:
            k = stack.pop()
            order.append(k)
            stack.extend(reversed(waiting.pop(k, [])))
    return order


def _received(order: list[int], captured: Sequence[Sequence[int]]) -> list[tuple[int, int, int]]:
    """(session, seq, received_at_ms) in upload order; the server clock never goes back."""
    out, now = [], None
    for j in order:
        for seq, at in enumerate(captured[j]):
            now = at + UPLOAD_LATENCY_MS if now is None else max(now + 1, at + UPLOAD_LATENCY_MS)
            out.append((j, seq, now))
    return out


# --- The generator ---------------------------------------------------------------------------------

def generate(seed: int, start_utc: datetime, nights: int, *, tz: str = "Europe/Lisbon",
             serial: str = "SYNTHETIC0001", reboots: Sequence[int] = (), stalls: Sequence[int] = (),
             tz_changes: Sequence[tuple[int, str]] = (), dst_fallback: bool = False,
             second_device: bool = False, late_session: Optional[int] = None,
             unfinished_session: Optional[int] = None, split_night: Optional[int] = None,
             write_clock_records: bool = True, upload_delay: Optional[tuple[int, int]] = None,
             out_of_order: Optional[int] = None, clock_records: str = CLOCK_RECORDS_ALL) -> Synthetic:
    """A seeded synthetic series of `nights` nights from `start_utc`; see the module docstring."""
    o = _validate(seed, start_utc, nights, tz, serial, reboots, stalls, tz_changes, second_device, late_session,
                  unfinished_session, split_night, upload_delay, out_of_order)
    if not isinstance(dst_fallback, bool) or not isinstance(write_clock_records, bool):
        raise TypeError("dst_fallback and write_clock_records must be bools")
    if clock_records not in (CLOCK_RECORDS_ALL, CLOCK_RECORDS_SYNC_ONLY):  # by equality: any other type too
        raise ValueError(f'clock_records must be "{CLOCK_RECORDS_ALL}" or "{CLOCK_RECORDS_SYNC_ONLY}"')
    if clock_records == CLOCK_RECORDS_SYNC_ONLY and not write_clock_records:
        raise ValueError('clock_records="sync_only" asks for a 0x42 at each sync and write_clock_records=False for '
                         "no clock record at all: choose one")
    write_beacons = write_clock_records and clock_records == CLOCK_RECORDS_ALL
    start = o["start_ms"]
    plan, events, tz_entries = _schedule(seed, nights, tz, o)
    end = plan[-1].sync_ms
    if end // SECOND_MS + DAY_MS // SECOND_MS > _UNIX_S_MAX:
        raise ValueError("the series must end before 2106")
    stretches = _clock(seed, start, events)
    ring = _Ring(stretches, end)
    b = _Builder(seed, ring)

    bins: dict[int, int] = {}
    night_truth = [_night_records(b, night, tz_entries, bins) for night in plan]
    if dst_fallback and not any(_spans_fallback(n) for n in plan):
        raise ValueError("dst_fallback: no night spans a fall-back transition of its zone")
    _day_records(b, plan, start, end, write_beacons, bins)
    boot_starts = [start] + [e[2] for e in sorted(events, key=lambda e: e[1]) if e[0] == "reboot"]
    _other_records(b, start, end, boot_starts)
    if write_clock_records:
        for night in plan:
            b.add(night.sync_ms, layouts.TAG_TIME_SYNC, layouts.encode_time_anchor(night.sync_ms // SECOND_MS, 0))

    records = sorted(b.records, key=lambda r: (r.t, _PRIORITY.get(r.tag, 1), r.tag, r.body))
    identities = {r.identity for r in records}
    if len(identities) != len(records):
        raise RuntimeError("two synthetic records share an identity")  # cannot happen: see _clock
    truth = Truth(
        nights=night_truth,
        hr_bins={_utc(k): v for k, v in sorted(bins.items())},
        boot_of={r.identity: r.boot for r in records},
        true_unix_ms={r.identity: r.t for r in records},
    )

    # Phone sessions, one per night, then the second device.
    times = [r.t for r in records]
    sessions: list[_Session] = []
    lo, cursor = 0, 0
    for night in plan:
        hi = bisect_right(times, night.sync_ms)
        part = records[lo:hi]
        sessions.append(_make_session(
            seed, PHONE_DEVICE, night.index, night.index, night.sync_ms, part, cursor,
            final=night.index != o["unfinished"], zone=night.zone, clock_set=True,
            battery=_battery(seed, start, night.sync_ms)))
        cursor = part[-1].ring_ms if part else cursor
        lo = hi
    listed = list(range(nights))
    if o["swapped"] is not None:
        i = o["swapped"]
        listed[i], listed[i + 1] = listed[i + 1], listed[i]
    if second_device:
        sessions.append(_make_session(seed, SECOND_DEVICE, 0, None, end + SECOND_DEVICE_AFTER_MS, records, 0,
                                      final=True, zone=tz, clock_set=False, battery=None))
        listed.append(nights)
    position = {chrono: pos for pos, chrono in enumerate(listed)}
    upload_after = list(range(len(listed)))
    if o["late"] is not None:
        upload_after[position[o["late"]]] = len(listed) - 1
    if o["delay"] is not None:
        first, length = o["delay"]
        for n in range(first, first + length):
            upload_after[position[n]] = position[first + length - 1]

    # tz_log: the entries the phone has recorded by each sync that no upload has delivered before it. An upload
    # delivers its entries when its first batch is received, which is after the session's own sync.
    uploaded_at: dict[int, int] = {}  # chronological session -> when its first batch is received
    for pos, _, at in _received(_order(upload_after), [sessions[c].captured for c in listed]):
        uploaded_at.setdefault(listed[pos], at)
    delivered: dict[int, int] = {}  # tz entry index -> the earliest upload that carried it
    for chrono in range(nights):
        s = sessions[chrono]
        carried = [k for k, (at, _) in enumerate(tz_entries)
                   if at <= s.sync_ms and delivered.get(k, s.sync_ms + 1) > s.sync_ms]
        s.tz_log = [{"at_ms": tz_entries[k][0], "tz": tz_entries[k][1],
                     "utc_offset_s": _offset_s(tz_entries[k][1], tz_entries[k][0])} for k in carried]
        for k in carried:
            delivered[k] = min(delivered.get(k, uploaded_at[chrono]), uploaded_at[chrono])

    out = [SyntheticSession(device=sessions[c].device, batches=_bodies(sessions[c], serial, seed),
                            upload_after=upload_after[pos]) for pos, c in enumerate(listed)]
    return Synthetic(sessions=out, truth=truth)


def _spans_fallback(night: _Night) -> bool:
    """True when the night holds both copies of a repeated local time of a fall-back in its zone."""
    tzinfo = zoneinfo.ZoneInfo(night.zone)

    def offset(ms: int) -> timedelta:
        return _utc(ms).astimezone(tzinfo).utcoffset()

    lo, hi = night.start_ms, night.end_ms
    if offset(lo) <= offset(hi):
        return False
    while hi - lo > SECOND_MS:  # the transition: the last instant at the old offset
        mid = (lo + hi) // 2
        if offset(mid) == offset(night.start_ms):
            lo = mid
        else:
            hi = mid
    shift = int((offset(night.start_ms) - offset(night.end_ms)).total_seconds() * SECOND_MS)
    return night.start_ms <= hi - shift and hi + shift <= night.end_ms


# --- Uploading -------------------------------------------------------------------------------------

def upload_order(synthetic: Synthetic) -> list[int]:
    """
    Session indexes in upload order: the list order, except that a session whose `upload_after` is another session
    is uploaded right after that one (after the sessions waiting for it that come before it in the list).
    ValueError when an `upload_after` is out of range or points back to an earlier session (which includes every
    cycle); TypeError when it is not an int. `generate` never produces either.
    """
    return _order([s.upload_after for s in synthetic.sessions])


def upload_plan(synthetic: Synthetic) -> list[PlannedUpload]:
    """
    Every batch in upload order with a server clock for it: the batch's capture time plus UPLOAD_LATENCY_MS, but never
    before the previous upload (so a session uploaded late is received when the session it waited for was).
    Refuses what `upload_order` refuses.
    """
    captured = [[wire.parse_batch(body).header.session.captured_at_ms for body in s.batches]
                for s in synthetic.sessions]
    return [PlannedUpload(j, seq, synthetic.sessions[j].batches[seq], at)
            for j, seq, at in _received(upload_order(synthetic), captured)]
