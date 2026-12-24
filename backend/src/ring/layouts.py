"""
Byte layouts of Oura ring record bodies: the decoder and its inverse encoders.

This is the only file that knows how a ring record body is laid out. It is pure: no I/O, no clock,
no database and no project imports. Scoring, calibration and analysis do not belong here.

`decode_record(tag, body)` returns one of the frozen dataclasses below for the tags this decoder
version reads, None for every other tag, and raises `LayoutError` for a body that does not fit its
tag's layout. It raises nothing else for any `bytes` body.

- 0x42 -> TimeAnchor: unix_s = u32 LE at [0:4]; len >= 4; tz_byte = body[8] if len >= 9, else None.
- 0x85 -> TimeAnchor: unix_s = u32 LE at [0:4]; len >= 10; tz_byte None.
- 0x46 -> Temperatures, 0x75 -> SleepTemperatures: i16 LE centi-degrees Celsius each; even len >= 2;
  every value in [-40, 85] C.
- 0x5d -> HrvWindows: byte pairs (hr_bpm, rmssd_ms); even len >= 2.
- 0x80 -> Beats: per 2 bytes (b0, b1), ibi_ms = (b1 & 7) | (b0 << 3) and quality = (b1 >> 3) & 3;
  len >= 2; an odd trailing byte is ignored.
- 0x47 -> Motion: motion_seconds = body[0] & 0x1f; len >= 4; rejected when body[4] (len >= 5) or
  body[5] (len >= 6) has bit 0x40 set.
- 0x76 -> BedtimeWindow: start_ds, end_ds = u32 LE at [0:4], [4:8]; len >= 8; end_ds > start_ds.
- 0x61 -> Battery only when body[0] == 0x24, len >= 4 and some byte is neither 0x00 nor in 0x20-0x7e:
  percent = body[1], voltage_mv = u16 LE at [2:4]. Otherwise None, never an error.

0x72 -> SleepAcm is a decode_record tag since version 3 (derive's ring-motion-2 reads it) and 0x60 -> IbiAmplitude
since version 4 (derive's night heart rate reads it); `decode_sleep_acm` and `decode_ibi_amplitude` are the same
functions, which devtools/own_scores_count.py also calls. Both raise LayoutError for a body that does not fit.

- 0x72 -> SleepAcm: six statistics, len >= 12 (bytes past 12 are ignored). v0-v2 = body[2k+1] + body[2k]/255;
  v3-v5 = (lo | (hi & 0x0f) << 8)/4095 + (hi >> 4) with (lo, hi) = body[6+2j], body[7+2j]. Units and axes unknown
  (open_oura: "accelerometer MAD statistics" during sleep).
- 0x60 -> IbiAmplitude: len == 14, six (ibi_ms, amplitude) beats. ibi_k (11 bits) = (body[6+k] & 1) |
  body[k] << 3 | two bits from body[12] (k 0-3, bits 7-6, 5-4, 3-2, 1-0) or body[13] (k 4-5, bits 7-6, 5-4) at
  bits 2-1. amplitude_k = (body[6+k] >> 1) << shift, shift = (body[13] & 0x0f) + 1, or 0 when that nibble is 7.
  No captured body pins this layout; open_oura reports 7-13 % of night beats above 100 bpm with it.

- 0x50 -> ActivityMet (since version 5): state = body[0], then one MET byte b per one-minute bin; len >= 2.
  MET x 10 = b below 128, else 128 + 2 * (b - 128); 0 and 255 are no value (None). The scale is open_oura's
  (events.rs decode_activity_info at ef5d6c3), which calls it unconfirmed on a Ring 5: devtools/energy_check.py
  checks it before a number is shown. Which minute each byte is, is derive.met_minutes' business.

The layout facts were checked against open_oura (MIT) at e57c43c, crates/oura-protocol/src/events.rs.

The encoders (`encode_*`) are the inverse of each row, for tests and the synthetic generator. They
check only that each value fits its field; they do not apply the decoder's validity rules, so they
can build bodies that `decode_record` rejects (an implausible temperature, an empty or inverted
window) or ignores (a battery body whose bytes are all printable).
"""
from __future__ import annotations

import math
import struct
from dataclasses import dataclass
from typing import Callable, Iterable, Optional, Union

__all__ = [
    "DECODER_VERSION",
    "DECODED_TAGS",
    "LayoutError",
    "TimeAnchor",
    "Temperatures",
    "SleepTemperatures",
    "HrvWindows",
    "Beats",
    "Motion",
    "BedtimeWindow",
    "Battery",
    "SleepAcm",
    "IbiAmplitude",
    "ActivityMet",
    "Decoded",
    "decode_record",
    "decode_sleep_acm",
    "decode_ibi_amplitude",
    "encode_time_anchor",
    "encode_temperatures",
    "encode_hrv",
    "encode_beats",
    "encode_motion",
    "encode_bedtime",
    "encode_battery",
    "encode_sleep_acm",
    "encode_ibi_amplitude",
    "encode_activity_met",
]

# Any change to this file that can change decoded output bumps this (design F1, "Versioning").
# 2: ring_activity_5min is derived, so every chunk since the cutover re-derives.
# 3: 0x72 decodes and derive's sleep sessions read it (ring-motion-2); the algorithm version has no trigger of its own.
# 4: 0x60 decodes and derive's 5-minute heart rate and session hr_data/hrv_data read it where 0x5d has no pair.
# 5: 0x50 decodes and derive writes ring_met_5min; no other derived row reads it.
DECODER_VERSION = 5

TAG_TIME_SYNC = 0x42
TAG_RTC_BEACON = 0x85
TAG_TEMPERATURE = 0x46
TAG_SLEEP_TEMPERATURE = 0x75
TAG_HRV = 0x5d
TAG_BEATS = 0x80
TAG_MOTION = 0x47
TAG_BEDTIME = 0x76
TAG_DEBUG_DATA = 0x61
TAG_SLEEP_ACM = 0x72
TAG_IBI_AMPLITUDE = 0x60
TAG_ACTIVITY_MET = 0x50

TIME_SYNC_MIN_LEN = 4
TIME_SYNC_TZ_OFFSET = 8
RTC_BEACON_MIN_LEN = 10
# The captured 0x42 body (open_oura events.rs:1318-1323) is 9 bytes: u32 seconds, four zero bytes, then the byte read
# as tz_byte. encode_time_anchor writes that shape: the seconds as 8 bytes LE, then the tz byte.
TIME_SYNC_SECONDS_LEN = 8

TEMPERATURE_MIN_C = -40
TEMPERATURE_MAX_C = 85
_TEMPERATURE_MIN_CENTI = TEMPERATURE_MIN_C * 100
_TEMPERATURE_MAX_CENTI = TEMPERATURE_MAX_C * 100

BEAT_IBI_MAX = 0x7ff  # 8 bits of b0 above 3 bits of b1
BEAT_QUALITY_MAX = 3

MOTION_MIN_LEN = 4
MOTION_SECONDS_MASK = 0x1f
MOTION_REJECT_BIT = 0x40
MOTION_FLAG_OFFSETS = (4, 5)
# encode_motion writes 6 bytes, the length of two of the three captured Ring 5 0x47 bodies (open_oura
# events.rs:1249-1260; the third has 5), all but byte 0 zero.
MOTION_ENCODED_LEN = 6

BEDTIME_MIN_LEN = 8

SLEEP_ACM_MIN_LEN = 12
_Q12_SCALE = 4095
_FP_SCALE = 255

IBI_AMPLITUDE_LEN = 14
IBI_AMPLITUDE_BEATS = 6
IBI_AMPLITUDE_NO_SHIFT = 7  # this shift nibble means amplitude is not shifted
# (byte, right shift) holding bits 2-1 of ibi_k, k = 0..5
_IBI_HIGH_BITS = ((12, 5), (12, 3), (12, 1), (12, -1), (13, 5), (13, 3))

ACTIVITY_MET_MIN_LEN = 2
MET_COARSE_FROM = 0x80                    # from this byte on, steps of 0.2 MET instead of 0.1
MET_NO_VALUE = (0x00, 0xff)

BATTERY_SUBTYPE = 0x24
BATTERY_MIN_LEN = 4
_PRINTABLE_LO = 0x20
_PRINTABLE_HI = 0x7e

_U8_MAX = 0xff
_U16_MAX = 0xffff
_U32_MAX = 0xffffffff
_I16_MIN = -0x8000
_I16_MAX = 0x7fff


class LayoutError(ValueError):
    """A record body that does not fit its tag's layout. The message names the tag and the reason, never body bytes."""


@dataclass(frozen=True)
class TimeAnchor:
    """0x42 time sync or 0x85 RTC beacon: the ring's wall clock in Unix seconds when it wrote the record."""

    unix_s: int
    tz_byte: Optional[int]  # body[8] of a 0x42 of length >= 9; None for a shorter 0x42 and for every 0x85


@dataclass(frozen=True)
class Temperatures:
    """0x46: temperatures in degrees Celsius, in body order."""

    celsius: tuple[float, ...]


@dataclass(frozen=True)
class SleepTemperatures:
    """0x75: temperatures in degrees Celsius, in body order."""

    celsius: tuple[float, ...]


@dataclass(frozen=True)
class HrvWindows:
    """0x5d: (hr_bpm, rmssd_ms) pairs, one per window, in body order."""

    pairs: tuple[tuple[int, int], ...]


@dataclass(frozen=True)
class Beats:
    """0x80: (ibi_ms, quality) per beat, in body order. quality is 0-3."""

    beats: tuple[tuple[int, int], ...]


@dataclass(frozen=True)
class Motion:
    """0x47: seconds with motion in the record's window, 0-31."""

    motion_seconds: int


@dataclass(frozen=True)
class BedtimeWindow:
    """0x76: a sleep window in deciseconds of the ring's own counter; end_ds > start_ds."""

    start_ds: int
    end_ds: int


@dataclass(frozen=True)
class Battery:
    """0x61 with subtype 0x24: battery level in percent and voltage in millivolts."""

    percent: int
    voltage_mv: int


@dataclass(frozen=True)
class SleepAcm:
    """0x72: six accelerometer statistics written every 30 s in sleep, in body order. Units unknown."""

    values: tuple[float, ...]


@dataclass(frozen=True)
class IbiAmplitude:
    """0x60: six (ibi_ms, amplitude) beats, in body order. ibi_ms is 0-2047, read as absolute."""

    beats: tuple[tuple[int, int], ...]


@dataclass(frozen=True)
class ActivityMet:
    """0x50: a state byte (meaning unknown) and MET x 10 per one-minute bin, in body order; None = no value."""

    state: int
    met_x10: tuple[Optional[int], ...]


Decoded = Union[TimeAnchor, Temperatures, SleepTemperatures, HrvWindows, Beats, Motion, BedtimeWindow, Battery,
                SleepAcm, IbiAmplitude, ActivityMet]


def _u16(body: bytes, offset: int) -> int:
    return int.from_bytes(body[offset:offset + 2], "little")


def _u32(body: bytes, offset: int) -> int:
    return int.from_bytes(body[offset:offset + 4], "little")


def _need(tag: int, body: bytes, min_len: int) -> None:
    if len(body) < min_len:
        raise LayoutError(f"tag 0x{tag:02x}: body of {len(body)} bytes, needs at least {min_len}")


def _need_pairs(tag: int, body: bytes) -> None:
    _need(tag, body, 2)
    if len(body) % 2:
        raise LayoutError(f"tag 0x{tag:02x}: body of {len(body)} bytes, needs an even length")


def _decode_time_sync(body: bytes) -> TimeAnchor:
    _need(TAG_TIME_SYNC, body, TIME_SYNC_MIN_LEN)
    tz_byte = body[TIME_SYNC_TZ_OFFSET] if len(body) > TIME_SYNC_TZ_OFFSET else None
    return TimeAnchor(unix_s=_u32(body, 0), tz_byte=tz_byte)


def _decode_rtc_beacon(body: bytes) -> TimeAnchor:
    _need(TAG_RTC_BEACON, body, RTC_BEACON_MIN_LEN)
    return TimeAnchor(unix_s=_u32(body, 0), tz_byte=None)


def _celsius(tag: int, body: bytes) -> tuple[float, ...]:
    _need_pairs(tag, body)
    values = []
    for index, (centi,) in enumerate(struct.iter_unpack("<h", body)):
        if not _TEMPERATURE_MIN_CENTI <= centi <= _TEMPERATURE_MAX_CENTI:
            raise LayoutError(
                f"tag 0x{tag:02x}: value {index} outside [{TEMPERATURE_MIN_C}, {TEMPERATURE_MAX_C}] C"
            )
        values.append(centi / 100)
    return tuple(values)


def _decode_temperatures(body: bytes) -> Temperatures:
    return Temperatures(celsius=_celsius(TAG_TEMPERATURE, body))


def _decode_sleep_temperatures(body: bytes) -> SleepTemperatures:
    return SleepTemperatures(celsius=_celsius(TAG_SLEEP_TEMPERATURE, body))


def _decode_hrv(body: bytes) -> HrvWindows:
    _need_pairs(TAG_HRV, body)
    return HrvWindows(pairs=tuple(zip(body[0::2], body[1::2])))


def _decode_beats(body: bytes) -> Beats:
    _need(TAG_BEATS, body, 2)
    beats = []
    for i in range(0, len(body) - 1, 2):
        b0, b1 = body[i], body[i + 1]
        beats.append(((b1 & 0x07) | (b0 << 3), (b1 >> 3) & 0x03))
    return Beats(beats=tuple(beats))


def _decode_motion(body: bytes) -> Motion:
    _need(TAG_MOTION, body, MOTION_MIN_LEN)
    for offset in MOTION_FLAG_OFFSETS:
        if len(body) > offset and body[offset] & MOTION_REJECT_BIT:
            raise LayoutError(f"tag 0x{TAG_MOTION:02x}: bit 0x40 set in byte {offset}")
    return Motion(motion_seconds=body[0] & MOTION_SECONDS_MASK)


def _decode_bedtime(body: bytes) -> BedtimeWindow:
    _need(TAG_BEDTIME, body, BEDTIME_MIN_LEN)
    start_ds, end_ds = _u32(body, 0), _u32(body, 4)
    if end_ds <= start_ds:
        raise LayoutError(f"tag 0x{TAG_BEDTIME:02x}: window end is not after its start")
    return BedtimeWindow(start_ds=start_ds, end_ds=end_ds)


def _is_printable(byte: int) -> bool:
    return byte == 0 or _PRINTABLE_LO <= byte <= _PRINTABLE_HI


def _decode_debug_data(body: bytes) -> Optional[Battery]:
    if len(body) < BATTERY_MIN_LEN or body[0] != BATTERY_SUBTYPE:
        return None
    if all(_is_printable(byte) for byte in body):
        return None  # a text record that happens to start with "$"
    # shortcut: no value range defined (design v3:754); revisit with M13 device data
    return Battery(percent=body[1], voltage_mv=_u16(body, 2))


def decode_sleep_acm(body: bytes) -> SleepAcm:
    """A 0x72 body (see the module docstring); decode_record calls it for 0x72 since version 3. Raises LayoutError."""
    body = bytes(body)
    _need(TAG_SLEEP_ACM, body, SLEEP_ACM_MIN_LEN)
    fixed = [body[2 * k + 1] + body[2 * k] / _FP_SCALE for k in range(3)]
    q12 = [(lo | (hi & 0x0f) << 8) / _Q12_SCALE + (hi >> 4) for lo, hi in (body[6:8], body[8:10], body[10:12])]
    return SleepAcm(values=tuple(fixed + q12))


def _shifted(byte: int, shift: int) -> int:
    return byte >> shift if shift >= 0 else byte << -shift


def decode_ibi_amplitude(body: bytes) -> IbiAmplitude:
    """A 0x60 body (see the module docstring); decode_record calls it for 0x60 since version 4. Raises LayoutError."""
    body = bytes(body)
    if len(body) != IBI_AMPLITUDE_LEN:
        raise LayoutError(f"tag 0x{TAG_IBI_AMPLITUDE:02x}: length {len(body)}, expected {IBI_AMPLITUDE_LEN}")
    nibble = body[13] & 0x0f
    shift = 0 if nibble == IBI_AMPLITUDE_NO_SHIFT else nibble + 1
    beats = []
    for k, (at, right) in enumerate(_IBI_HIGH_BITS):
        ibi = (body[6 + k] & 1) | body[k] << 3 | (_shifted(body[at], right) & 6)
        beats.append((ibi, (body[6 + k] >> 1) << shift))
    return IbiAmplitude(beats=tuple(beats))


def _decode_activity_met(body: bytes) -> ActivityMet:
    _need(TAG_ACTIVITY_MET, body, ACTIVITY_MET_MIN_LEN)
    return ActivityMet(state=body[0], met_x10=tuple(
        None if b in MET_NO_VALUE else b if b < MET_COARSE_FROM else 2 * b - MET_COARSE_FROM for b in body[1:]))


_DECODERS: dict[int, Callable[[bytes], Optional[Decoded]]] = {
    TAG_TIME_SYNC: _decode_time_sync,
    TAG_RTC_BEACON: _decode_rtc_beacon,
    TAG_TEMPERATURE: _decode_temperatures,
    TAG_SLEEP_TEMPERATURE: _decode_sleep_temperatures,
    TAG_HRV: _decode_hrv,
    TAG_BEATS: _decode_beats,
    TAG_MOTION: _decode_motion,
    TAG_BEDTIME: _decode_bedtime,
    TAG_DEBUG_DATA: _decode_debug_data,
    TAG_SLEEP_ACM: decode_sleep_acm,
    TAG_IBI_AMPLITUDE: decode_ibi_amplitude,
    TAG_ACTIVITY_MET: _decode_activity_met,
}

# The tags decode_record reads. Every other tag (0x41, 0x45, 0x53, 0x69, 0x7e, 0x7f, 0x8b, ...)
# is stored raw and decodes to None.
DECODED_TAGS: frozenset[int] = frozenset(_DECODERS)


def decode_record(tag: int, body: bytes) -> Optional[Decoded]:
    """
    Decode one record body. Pure.

    Returns None for a tag this decoder version does not read (and for a 0x61 body that is not a battery
    record). Raises LayoutError for a body that does not fit its tag's layout, and nothing else for any
    bytes-like body. Raises TypeError if `tag` is not an int or `body` is not bytes-like.
    """
    if not isinstance(tag, int):
        raise TypeError("tag must be an int")
    if not isinstance(body, (bytes, bytearray, memoryview)):
        raise TypeError("body must be bytes")
    decoder = _DECODERS.get(tag)
    if decoder is None:
        return None
    return decoder(bytes(body))


def _check_int(name: str, value: int, lo: int, hi: int) -> int:
    if isinstance(value, bool) or not isinstance(value, int):
        raise TypeError(f"{name} must be an int")
    if not lo <= value <= hi:
        raise ValueError(f"{name} must be in [{lo}, {hi}]")
    return value


def encode_time_anchor(unix_s: int, tz_byte: Optional[int] = 0, tag: int = TAG_TIME_SYNC) -> bytes:
    """
    The body of a 0x42 or 0x85 record.

    0x42: 8 bytes of seconds (u64 LE; unix_s must fit the u32 the decoder reads), then tz_byte; with
    tz_byte None the body ends after the seconds. 0x85: u32 LE seconds and six zero bytes; it has no tz
    byte, so tz_byte must be 0 (the default) or None.
    """
    _check_int("unix_s", unix_s, 0, _U32_MAX)
    if tag == TAG_TIME_SYNC:
        body = unix_s.to_bytes(TIME_SYNC_SECONDS_LEN, "little")
        if tz_byte is None:
            return body
        return body + bytes([_check_int("tz_byte", tz_byte, 0, _U8_MAX)])
    if tag == TAG_RTC_BEACON:
        if tz_byte not in (0, None):
            raise ValueError("a 0x85 body has no tz byte")
        return unix_s.to_bytes(4, "little") + bytes(RTC_BEACON_MIN_LEN - 4)
    raise ValueError("tag must be 0x42 or 0x85")


def encode_temperatures(values: Iterable[float], tag: int = TAG_TEMPERATURE) -> bytes:
    """
    The body of a 0x46 or 0x75 record: each value in degrees Celsius as i16 LE centi-degrees.

    Each value becomes round(value * 100): the nearest centi-degree, ties to even, and the float error of the
    multiplication is kept (36.125 gives 36.12 by the tie rule; 0.285 gives 0.28 because 0.285 * 100 is
    28.4999...). Pass values on the 0.01 grid for an exact round trip through decode_record.

    Any value that fits an i16 of centi-degrees (-327.68 to 327.67) is accepted, including values the
    decoder rejects as implausible.
    """
    if tag not in (TAG_TEMPERATURE, TAG_SLEEP_TEMPERATURE):
        raise ValueError("tag must be 0x46 or 0x75")
    out = bytearray()
    for value in values:
        if isinstance(value, bool) or not isinstance(value, (int, float)):
            raise TypeError("temperatures must be numbers")
        if not math.isfinite(value):
            raise ValueError("temperatures must be finite")
        centi = round(value * 100)
        if not _I16_MIN <= centi <= _I16_MAX:
            raise ValueError("temperature does not fit an i16 of centi-degrees")
        out += struct.pack("<h", centi)
    return bytes(out)


def encode_hrv(pairs: Iterable[tuple[int, int]]) -> bytes:
    """The body of a 0x5d record: one (hr_bpm, rmssd_ms) byte pair per window, each 0-255."""
    out = bytearray()
    for hr_bpm, rmssd_ms in pairs:
        out.append(_check_int("hr_bpm", hr_bpm, 0, _U8_MAX))
        out.append(_check_int("rmssd_ms", rmssd_ms, 0, _U8_MAX))
    return bytes(out)


def encode_beats(beats: Iterable[tuple[int, int]]) -> bytes:
    """The body of a 0x80 record: two bytes per (ibi_ms 0-2047, quality 0-3); the three flag bits of b1 are 0."""
    out = bytearray()
    for ibi_ms, quality in beats:
        _check_int("ibi_ms", ibi_ms, 0, BEAT_IBI_MAX)
        _check_int("quality", quality, 0, BEAT_QUALITY_MAX)
        out.append(ibi_ms >> 3)
        out.append((ibi_ms & 0x07) | (quality << 3))
    return bytes(out)


def encode_motion(motion_seconds: int) -> bytes:
    """The body of a 0x47 record: motion_seconds (0-31) in the low 5 bits of byte 0, the other bytes 0."""
    _check_int("motion_seconds", motion_seconds, 0, MOTION_SECONDS_MASK)
    return bytes([motion_seconds]) + bytes(MOTION_ENCODED_LEN - 1)


def encode_bedtime(start_ds: int, end_ds: int) -> bytes:
    """The body of a 0x76 record: start and end deciseconds as u32 LE. end <= start is encoded (decode rejects it)."""
    _check_int("start_ds", start_ds, 0, _U32_MAX)
    _check_int("end_ds", end_ds, 0, _U32_MAX)
    return start_ds.to_bytes(4, "little") + end_ds.to_bytes(4, "little")


def encode_battery(percent: int, voltage_mv: int) -> bytes:
    """
    The body of a 0x61 battery record: 0x24, percent (0-255), voltage_mv (0-65535) as u16 LE.

    If every byte of the result is printable or 0x00 (only possible when voltage_mv is below 256 or in
    8,192-32,511), decode_record reads it as text and returns None.
    """
    _check_int("percent", percent, 0, _U8_MAX)
    _check_int("voltage_mv", voltage_mv, 0, _U16_MAX)
    return bytes([BATTERY_SUBTYPE, percent]) + voltage_mv.to_bytes(2, "little")


def encode_sleep_acm(values: Iterable[float]) -> bytes:
    """
    The 12-byte body of a 0x72 record from six non-negative values: v0-v2 as int byte + frac/255 (int 0-255),
    v3-v5 as nibble + 12-bit/4095 (nibble 0-15). Each fraction rounds to its nearest step.
    """
    values = list(values)
    if len(values) != 6:
        raise ValueError("a 0x72 body holds six values")
    out = bytearray()
    for k, v in enumerate(values):
        if isinstance(v, bool) or not isinstance(v, (int, float)) or not math.isfinite(v) or v < 0:
            raise ValueError(f"value {k} must be a finite number >= 0")
        scale = _FP_SCALE if k < 3 else _Q12_SCALE
        whole = min(int(v), _U8_MAX if k < 3 else 0x0f)  # the top whole part takes a full fraction: 255 + 255/255
        frac = round((v - whole) * scale)
        if frac > scale:
            raise ValueError(f"value {k} is above the field's range")
        out += bytes([frac, whole]) if k < 3 else bytes([frac & 0xff, whole << 4 | frac >> 8])
    return bytes(out)


def encode_ibi_amplitude(beats: Iterable[tuple[int, int]], shift_nibble: int = IBI_AMPLITUDE_NO_SHIFT) -> bytes:
    """
    The 14-byte body of a 0x60 record from six (ibi_ms 0-2047, amplitude) beats. amplitude must be a 7-bit value
    shifted left by the shift shift_nibble (0-15) gives: (shift_nibble + 1), or 0 when shift_nibble is 7.
    """
    beats = list(beats)
    if len(beats) != IBI_AMPLITUDE_BEATS:
        raise ValueError("a 0x60 body holds six beats")
    _check_int("shift_nibble", shift_nibble, 0, 0x0f)
    shift = 0 if shift_nibble == IBI_AMPLITUDE_NO_SHIFT else shift_nibble + 1
    out = bytearray(IBI_AMPLITUDE_LEN)
    out[13] = shift_nibble
    for k, ((ibi, amplitude), (at, right)) in enumerate(zip(beats, _IBI_HIGH_BITS)):
        _check_int("ibi_ms", ibi, 0, BEAT_IBI_MAX)
        if amplitude < 0 or amplitude & ((1 << shift) - 1) or amplitude >> shift > 0x7f:
            raise ValueError(f"amplitude {k} does not fit 7 bits shifted by {shift}")
        out[k] = ibi >> 3
        out[6 + k] = (amplitude >> shift) << 1 | (ibi & 1)
        out[at] |= _shifted(ibi & 6, -right)
    return bytes(out)


def encode_activity_met(met_x10: Iterable[Optional[int]], state: int = 0) -> bytes:
    """
    The body of a 0x50 record: the state byte, then one byte per MET x 10 value: 1-127, an even 128-380, or None
    (written as 0). An odd value from 129 on has no byte.
    """
    out = bytearray([_check_int("state", state, 0, _U8_MAX)])
    for value in met_x10:
        if value is None:
            out.append(0)
            continue
        _check_int("met_x10", value, 1, 2 * (_U8_MAX - 1) - MET_COARSE_FROM)
        if value >= MET_COARSE_FROM and value % 2:
            raise ValueError("met_x10 must be even from 128 on")
        out.append(value if value < MET_COARSE_FROM else (value + MET_COARSE_FROM) // 2)
    return bytes(out)
