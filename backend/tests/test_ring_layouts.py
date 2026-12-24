# Tests for backend/src/ring/layouts.py (design v3, F1 and I1 WP3l).
#
# Test vectors marked "open_oura" are test data taken from open_oura, https://github.com/Th0rgal/open_oura at commit
# e57c43ce5fe0cf9a646afa790bda3731be767507, file crates/oura-protocol/src/events.rs (line numbers at that commit):
#   :1294-1303  0x46 seven-value body 1c0dec0b8d0aa90e1f0dae0c9c0c (7 values; [0] = 33.56, [3] = 37.53)
#   :1305-1309  single-value body 6c0d -> 34.36
#   :1311-1315  implausible temperature body ff7f is rejected
#   :1317-1323  0x42 body 4fd2376a0000000000 -> 1782043215
#   :1432-1446  real Ring 5 0x80 body 9d09940b9d0d9a099a09a62e946e (7 beats, first interval 1257 ms, quality-1 HR 40-60)
#   :1497-1504  real 0x76 body 74376100e6366500 -> 6,371,188 and 6,633,190
#   :1159-1166  0x61 body 245f6810 -> 95 %, 4200 mV
#   :1421-1430  synthetic 0x5d body 3c283e2d3a32 -> (60, 40), (62, 45), (58, 50)
#   :1506-1515  synthetic 0x47 body 6f0c1d070c07 (accepted; low 5 bits of byte 0 = 15)
#   :1488-1494  real 0x72 body b1004601f0001e003e000200 -> v0 0.6941, v1 1.2745
#   :1246-1280  real Ring 5 bundle: 0x46 body cf0bb80bdd0c and 0x47 bodies 3daf114d15, 3ab8054f1002, 3cd0ec600b01
# Expected values not asserted by open_oura itself (the other five of the seven 0x46 values, beats 2-7, the motion
# seconds of the bundle's 0x47 bodies, the bundle's 0x46 values, 0x72 v2-v5) were computed by hand from the layout in
# design F1 or events.rs. open_oura has no captured 0x60 body: every 0x60 test here is synthetic, built by hand from
# the layout at events.rs:426-460, so it pins our reading of that layout, not the ring's.
#
# The open_oura test vectors are used under this licence:
#
# MIT License
#
# Copyright (c) 2026 Thomas Marchand
#
# Permission is hereby granted, free of charge, to any person obtaining a copy
# of this software and associated documentation files (the "Software"), to deal
# in the Software without restriction, including without limitation the rights
# to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the Software is
# furnished to do so, subject to the following conditions:
#
# The above copyright notice and this permission notice shall be included in all
# copies or substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
# AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
# OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
# SOFTWARE.
"""Record layouts: decode_record, the result dataclasses and the encoders. Synthetic and published vectors only."""
import ast
import dataclasses
import math
import random
import typing
from collections import Counter
from pathlib import Path
from typing import Optional

import pytest

from backend.src.ring import layouts
from backend.src.ring.layouts import (
    ActivityMet,
    DECODED_TAGS,
    DECODER_VERSION,
    Battery,
    Beats,
    BedtimeWindow,
    HrvWindows,
    IbiAmplitude,
    LayoutError,
    Motion,
    SleepAcm,
    SleepTemperatures,
    Temperatures,
    TimeAnchor,
    decode_ibi_amplitude,
    decode_record,
    decode_sleep_acm,
    encode_battery,
    encode_beats,
    encode_bedtime,
    encode_hrv,
    encode_ibi_amplitude,
    encode_motion,
    encode_sleep_acm,
    encode_temperatures,
    encode_time_anchor,
)

H = bytes.fromhex

RESULT_TYPES = {
    0x42: TimeAnchor,
    0x85: TimeAnchor,
    0x46: Temperatures,
    0x75: SleepTemperatures,
    0x5d: HrvWindows,
    0x80: Beats,
    0x47: Motion,
    0x76: BedtimeWindow,
    0x61: Battery,
    0x72: SleepAcm,
    0x60: IbiAmplitude,
    0x50: ActivityMet,
}
TEMPERATURE_TAGS = [(0x46, Temperatures), (0x75, SleepTemperatures)]
# Design F1, "Not decoded (stored raw)".
NOT_DECODED_TAGS = [0x41, 0x45, 0x53, 0x69, 0x7e, 0x7f, 0x8b]


@pytest.fixture(autouse=True)
def _ring_env(request):
    """
    Every ring test module uses WP1a's ring_env fixture (design I1). This module touches no database and no file;
    until WP1a's conftest is merged the fixture does not exist yet, and it is requested whenever it does.
    """
    try:
        request.getfixturevalue("ring_env")
    except pytest.FixtureLookupError:
        pass


_OWN_FUNCTIONS: dict = {}  # tags read only outside decode_record: none since 0x60 joined it (version 4)


def _raises_layout(tag: int, body: bytes) -> LayoutError:
    with pytest.raises(LayoutError) as info:
        _OWN_FUNCTIONS[tag](body) if tag in _OWN_FUNCTIONS else decode_record(tag, body)
    return info.value


# ---------------------------------------------------------------------------------------------------------------------
# Module contract


def test_decoder_version_is_5():
    # 2: ring_activity_5min (own-scores 3.8); 3: 0x72 for ring-motion-2; 4: 0x60 for night heart rate (WP-E);
    # 5: 0x50 for ring_met_5min (METRICS-2)
    assert DECODER_VERSION == 5


def test_decoded_tags_are_the_nine_of_f1_0x72_0x60_and_0x50():
    assert DECODED_TAGS == frozenset(RESULT_TYPES)


def test_layout_error_is_a_value_error():
    assert issubclass(LayoutError, ValueError)


@pytest.mark.parametrize(
    "cls, hints",
    [
        (TimeAnchor, {"unix_s": int, "tz_byte": Optional[int]}),
        (Temperatures, {"celsius": tuple[float, ...]}),
        (SleepTemperatures, {"celsius": tuple[float, ...]}),
        (HrvWindows, {"pairs": tuple[tuple[int, int], ...]}),
        (Beats, {"beats": tuple[tuple[int, int], ...]}),
        (Motion, {"motion_seconds": int}),
        (BedtimeWindow, {"start_ds": int, "end_ds": int}),
        (Battery, {"percent": int, "voltage_mv": int}),
        (SleepAcm, {"values": tuple[float, ...]}),
        (IbiAmplitude, {"beats": tuple[tuple[int, int], ...]}),
        (ActivityMet, {"state": int, "met_x10": tuple[Optional[int], ...]}),
    ],
)
def test_result_dataclasses_have_the_design_fields_and_are_frozen(cls, hints):
    assert dataclasses.is_dataclass(cls)
    assert [f.name for f in dataclasses.fields(cls)] == list(hints)
    assert typing.get_type_hints(cls) == hints
    instance = cls(*([0] * len(hints)))
    with pytest.raises(dataclasses.FrozenInstanceError):
        setattr(instance, next(iter(hints)), 1)


def test_decoded_is_the_union_of_the_result_types():
    assert set(typing.get_args(layouts.Decoded)) == set(RESULT_TYPES.values())


def test_module_is_pure():
    """Only the standard library modules below are imported, and nothing does I/O or evaluates code."""
    tree = ast.parse(Path(layouts.__file__).read_text())
    imported = set()
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            imported.update(alias.name.split(".")[0] for alias in node.names)
        elif isinstance(node, ast.ImportFrom):
            assert node.level == 0, "no relative imports"
            imported.add(node.module.split(".")[0])
    assert imported <= {"__future__", "dataclasses", "math", "struct", "typing"}
    names = {node.id for node in ast.walk(tree) if isinstance(node, ast.Name)}
    assert not names & {"open", "print", "input", "eval", "exec", "compile", "__import__", "globals"}


@pytest.mark.parametrize("tag", NOT_DECODED_TAGS + [0x00, 0x40, 0x43, 0xff, 0x100, -1])
def test_tags_not_decoded_return_none(tag):
    for body in (b"", H("245f6810"), H("1c0dec0b"), H("74376100e6366500"), H("4fd2376a0000000000"), bytes(64)):
        assert decode_record(tag, body) is None


def test_bytes_like_bodies_decode_like_bytes():
    body = H("1c0dec0b8d0aa90e1f0dae0c9c0c")
    expected = decode_record(0x46, body)
    assert decode_record(0x46, bytearray(body)) == expected
    assert decode_record(0x46, memoryview(body)) == expected


def test_wrong_argument_types_raise_type_error():
    with pytest.raises(TypeError):
        decode_record(0x46, "6c0d")
    with pytest.raises(TypeError):
        decode_record(0x46, None)
    with pytest.raises(TypeError):
        decode_record(0x46, [0x6c, 0x0d])
    with pytest.raises(TypeError):
        decode_record("0x46", H("6c0d"))


@pytest.mark.parametrize(
    "tag, body",
    [
        (0x42, H("deadbe")),
        (0x85, H("deadbeefcafe")),
        (0x46, H("deadbeefca")),
        (0x46, H("ff7fdead")),
        (0x75, H("beef")),
        (0x5d, H("deadbe")),
        (0x80, H("de")),
        (0x47, H("deadbeef40")),
        (0x76, H("deadbeefdeadbeef")),
        (0x72, H("deadbeefcafe")),
        (0x60, H("deadbeefcafebabe")),
    ],
)
def test_layout_error_messages_carry_no_body_bytes(tag, body):
    message = str(_raises_layout(tag, body))
    assert f"0x{tag:02x}" in message
    assert body.hex() not in message.lower()
    assert body.hex()[:4] not in message.lower()


# ---------------------------------------------------------------------------------------------------------------------
# 0x42 time sync and 0x85 RTC beacon


def test_0x42_open_oura_vector():
    # open_oura events.rs:1317-1323
    assert decode_record(0x42, H("4fd2376a0000000000")) == TimeAnchor(unix_s=1_782_043_215, tz_byte=0)


@pytest.mark.parametrize("length", [0, 1, 2, 3])
def test_0x42_shorter_than_4_is_rejected(length):
    _raises_layout(0x42, H("4fd2376a")[:length])


@pytest.mark.parametrize("length", [4, 5, 6, 7, 8])
def test_0x42_without_byte_8_has_no_tz_byte(length):
    body = H("4fd2376a0102030405")[:length]
    assert decode_record(0x42, body) == TimeAnchor(unix_s=1_782_043_215, tz_byte=None)


def test_0x42_tz_byte_is_body_8_and_later_bytes_are_ignored():
    assert decode_record(0x42, H("4fd2376affffffff07")) == TimeAnchor(1_782_043_215, 7)
    assert decode_record(0x42, H("4fd2376a00000000ff")) == TimeAnchor(1_782_043_215, 255)
    assert decode_record(0x42, H("4fd2376a000000002a" + "ee" * 20)) == TimeAnchor(1_782_043_215, 0x2a)


def test_0x42_seconds_are_unsigned_little_endian():
    assert decode_record(0x42, H("01000000")).unix_s == 1
    assert decode_record(0x42, H("00000001")).unix_s == 1 << 24
    assert decode_record(0x42, H("ffffffff")).unix_s == 0xffffffff


@pytest.mark.parametrize("length", [0, 4, 8, 9])
def test_0x85_shorter_than_10_is_rejected(length):
    _raises_layout(0x85, H("4fd2376a0000000000aa")[:length])


@pytest.mark.parametrize("tail", ["000000000000", "ffffffffffff", "0000000007ff", "0102030405060708090a"])
def test_0x85_reads_only_the_seconds(tail):
    assert decode_record(0x85, H("4fd2376a" + tail)) == TimeAnchor(unix_s=1_782_043_215, tz_byte=None)
    assert decode_record(0x85, H("ffffffff" + tail)).unix_s == 0xffffffff


# ---------------------------------------------------------------------------------------------------------------------
# 0x46 temperatures and 0x75 sleep temperatures (same layout and checks)


@pytest.mark.parametrize("tag, cls", TEMPERATURE_TAGS)
def test_temperature_open_oura_seven_value_vector(tag, cls):
    # open_oura events.rs:1294-1303 asserts 7 values, [0] = 33.56 and [3] = 37.53; the others are hand-computed.
    result = decode_record(tag, H("1c0dec0b8d0aa90e1f0dae0c9c0c"))
    assert type(result) is cls
    assert result.celsius == (33.56, 30.52, 27.01, 37.53, 33.59, 32.46, 32.28)


@pytest.mark.parametrize("tag, cls", TEMPERATURE_TAGS)
def test_temperature_open_oura_single_value_vector(tag, cls):
    # open_oura events.rs:1305-1309. The reference labels this body temp_period (events.rs:1306), which is tag
    # 0x69 (events.rs:938) and is left undecoded by design v3; the design's I2 lists the vector under 0x46. The
    # layout is identical for 0x46, 0x69 and 0x75 (one dispatch arm at events.rs:85), so the body is used here as
    # a 0x46 and a 0x75 vector.
    assert decode_record(tag, H("6c0d")) == cls(celsius=(34.36,))


@pytest.mark.parametrize("tag, cls", TEMPERATURE_TAGS)
def test_temperature_open_oura_implausible_value_is_rejected(tag, cls):
    # open_oura events.rs:1311-1315: 0x7fff = 327.67 C
    _raises_layout(tag, H("ff7f"))


@pytest.mark.parametrize("tag, cls", TEMPERATURE_TAGS)
def test_temperature_real_ring5_bundle_body(tag, cls):
    # open_oura events.rs:1246-1280 (also the golden vector of design A4); values hand-computed
    assert decode_record(tag, H("cf0bb80bdd0c")) == cls(celsius=(30.23, 30.0, 32.93))


@pytest.mark.parametrize("tag, cls", TEMPERATURE_TAGS)
@pytest.mark.parametrize("length", [0, 1, 3, 5, 13])
def test_temperature_empty_or_odd_length_is_rejected(tag, cls, length):
    _raises_layout(tag, H("1c0dec0b8d0aa90e1f0dae0c9c0c")[:length])


@pytest.mark.parametrize("tag, cls", TEMPERATURE_TAGS)
@pytest.mark.parametrize(
    "centi, accepted",
    [(-4001, False), (-4000, True), (-3999, True), (0, True), (8499, True), (8500, True), (8501, False),
     (-32768, False), (32767, False), (-1, True)],
)
def test_temperature_bounds_are_inclusive_minus_40_to_85(tag, cls, centi, accepted):
    body = centi.to_bytes(2, "little", signed=True)
    if accepted:
        assert decode_record(tag, body) == cls(celsius=(centi / 100,))
    else:
        _raises_layout(tag, body)


@pytest.mark.parametrize("tag, cls", TEMPERATURE_TAGS)
def test_temperature_values_are_signed(tag, cls):
    assert decode_record(tag, H("ffff")).celsius == (-0.01,)
    assert decode_record(tag, H("60f0")).celsius == (-40.0,)
    assert decode_record(tag, H("3421")).celsius == (85.0,)


@pytest.mark.parametrize("tag, cls", TEMPERATURE_TAGS)
@pytest.mark.parametrize("bad_index", [0, 3, 6])
def test_temperature_one_bad_value_rejects_the_record(tag, cls, bad_index):
    body = bytearray(H("1c0dec0b8d0aa90e1f0dae0c9c0c"))
    body[2 * bad_index:2 * bad_index + 2] = (8501).to_bytes(2, "little")
    _raises_layout(tag, bytes(body))


def test_temperature_results_are_floats_in_a_tuple():
    result = decode_record(0x46, H("0000a00f"))
    assert result.celsius == (0.0, 40.0)
    assert all(type(value) is float for value in result.celsius)


def test_0x46_and_0x75_results_differ_by_type():
    assert decode_record(0x46, H("6c0d")) != decode_record(0x75, H("6c0d"))


# ---------------------------------------------------------------------------------------------------------------------
# 0x5d HRV windows


def test_0x5d_open_oura_synthetic_vector():
    # open_oura events.rs:1421-1430
    assert decode_record(0x5d, bytes([60, 40, 62, 45, 58, 50])) == HrvWindows(pairs=((60, 40), (62, 45), (58, 50)))


@pytest.mark.parametrize("length", [0, 1, 3, 5, 7])
def test_0x5d_empty_or_odd_length_is_rejected(length):
    _raises_layout(0x5d, bytes([60, 40, 62, 45, 58, 50, 61, 44])[:length])


def test_0x5d_minimum_length_and_unsigned_bytes():
    assert decode_record(0x5d, bytes([0, 255])) == HrvWindows(pairs=((0, 255),))
    assert decode_record(0x5d, bytes([255, 0])) == HrvWindows(pairs=((255, 0),))
    assert decode_record(0x5d, bytes(12)).pairs == ((0, 0),) * 6


# ---------------------------------------------------------------------------------------------------------------------
# 0x80 beats


def test_0x80_open_oura_real_ring5_vector():
    # open_oura events.rs:1432-1446: 7 beats, first interval 1257 ms, quality-1 beats give 40-60 bpm.
    result = decode_record(0x80, H("9d09940b9d0d9a099a09a62e946e"))
    assert len(result.beats) == 7
    assert result.beats[0] == (1257, 1)
    for ibi, quality in result.beats:
        if quality == 1 and 300 <= ibi <= 2000:
            assert 40 <= 60_000 // ibi <= 60
    # The full list, hand-computed from the layout (bits 5-7 of b1 are set in beats 6 and 7 and ignored).
    assert result.beats == ((1257, 1), (1187, 1), (1261, 1), (1233, 1), (1233, 1), (1334, 1), (1190, 1))


@pytest.mark.parametrize("length", [0, 1])
def test_0x80_shorter_than_2_is_rejected(length):
    _raises_layout(0x80, H("9d09")[:length])


def test_0x80_odd_trailing_byte_is_ignored():
    assert decode_record(0x80, H("9d09")) == Beats(beats=((1257, 1),))
    assert decode_record(0x80, H("9d09ff")) == Beats(beats=((1257, 1),))
    assert decode_record(0x80, H("9d09940b9d0d9a099a09a62e946e" + "77")).beats == decode_record(
        0x80, H("9d09940b9d0d9a099a09a62e946e")
    ).beats


@pytest.mark.parametrize(
    "pair, expected",
    [
        ("0000", (0, 0)),
        ("0007", (7, 0)),       # low 3 bits of b1 are the low bits of the interval
        ("0100", (8, 0)),       # b0 is shifted left by 3
        ("ff07", (2047, 0)),    # largest interval
        ("0008", (0, 1)),       # quality is bits 3-4 of b1
        ("0010", (0, 2)),
        ("0018", (0, 3)),
        ("00e0", (0, 0)),       # bits 5-7 of b1 are not decoded
        ("00ff", (7, 3)),
        ("ffff", (2047, 3)),
    ],
)
def test_0x80_bit_masks(pair, expected):
    assert decode_record(0x80, H(pair)) == Beats(beats=(expected,))


# ---------------------------------------------------------------------------------------------------------------------
# 0x47 motion


@pytest.mark.parametrize(
    "body, seconds",
    [
        ("3daf114d15", 29),        # open_oura events.rs:1246-1280, real Ring 5 bundle (5 bytes)
        ("3ab8054f1002", 26),      # same bundle; also design A4's golden vector
        ("3cd0ec600b01", 28),      # same bundle
        ("6f0c1d070c07", 15),      # open_oura events.rs:1506-1515, synthetic
    ],
)
def test_0x47_open_oura_vectors(body, seconds):
    assert decode_record(0x47, H(body)) == Motion(motion_seconds=seconds)


@pytest.mark.parametrize("length", [0, 1, 2, 3])
def test_0x47_shorter_than_4_is_rejected(length):
    _raises_layout(0x47, H("3ab8054f")[:length])


@pytest.mark.parametrize(
    "byte0, seconds", [(0x00, 0), (0x1f, 31), (0x20, 0), (0xe0, 0), (0xff, 31), (0x3a, 26)]
)
def test_0x47_motion_seconds_are_the_low_5_bits(byte0, seconds):
    assert decode_record(0x47, bytes([byte0, 0xff, 0xff, 0xff])) == Motion(motion_seconds=seconds)


@pytest.mark.parametrize(
    "tail, accepted",
    [
        ("", True),
        ("00", True),
        ("bf", True),          # every bit but 0x40 in byte 4
        ("40", False),         # 0x40 in byte 4 (length 5)
        ("ff", False),
        ("0000", True),
        ("bfbf", True),
        ("4000", False),       # 0x40 in byte 4 (length 6)
        ("0040", False),       # 0x40 in byte 5
        ("00ff", False),
        ("000040", True),      # byte 6 is not checked
        ("0000ff" + "40" * 5, True),
        ("0040ff", False),
    ],
)
def test_0x47_bit_0x40_in_byte_4_or_5_is_rejected(tail, accepted):
    body = H("1a000000" + tail)
    if accepted:
        assert decode_record(0x47, body) == Motion(motion_seconds=26)
    else:
        _raises_layout(0x47, body)


# ---------------------------------------------------------------------------------------------------------------------
# 0x76 bedtime window


def test_0x76_open_oura_real_vector():
    # open_oura events.rs:1497-1504
    assert decode_record(0x76, H("74376100e6366500")) == BedtimeWindow(start_ds=6_371_188, end_ds=6_633_190)


@pytest.mark.parametrize("length", [0, 4, 7])
def test_0x76_shorter_than_8_is_rejected(length):
    _raises_layout(0x76, H("74376100e6366500")[:length])


def test_0x76_bytes_after_8_are_ignored():
    assert decode_record(0x76, H("74376100e6366500" + "ff" * 9)) == BedtimeWindow(6_371_188, 6_633_190)


@pytest.mark.parametrize(
    "start, end, accepted",
    [(100, 101, True), (100, 100, False), (100, 99, False), (0, 0, False), (0, 1, True),
     (0, 0xffffffff, True), (0xffffffff, 0, False), (0xfffffffe, 0xffffffff, True)],
)
def test_0x76_end_must_be_after_start(start, end, accepted):
    body = start.to_bytes(4, "little") + end.to_bytes(4, "little")
    if accepted:
        assert decode_record(0x76, body) == BedtimeWindow(start_ds=start, end_ds=end)
    else:
        _raises_layout(0x76, body)


# ---------------------------------------------------------------------------------------------------------------------
# 0x61 battery


def test_0x61_open_oura_vector():
    # open_oura events.rs:1159-1166; also design F1's reference check
    assert decode_record(0x61, bytes([0x24, 95, 0x68, 0x10])) == Battery(percent=95, voltage_mv=4200)


@pytest.mark.parametrize(
    "body, expected",
    [
        ("", None),
        ("24", None),
        ("245f10", None),                          # shorter than 4
        ("115f6810", None),                        # another subtype
        ("005f6810", None),
        ("255f6810", None),
        ("245f6868", None),                        # "$_hh": all printable, a text record
        ("24000000", None),                        # 0x00 counts as printable
        ("2420207e", None),                        # 0x20 and 0x7e are printable
        ("2420207f", Battery(0x20, 0x7f20)),       # 0x7f is not
        ("24201f20", Battery(0x20, 0x201f)),       # 0x1f is not
        ("24ff2020", Battery(255, 0x2020)),
        ("2441414101", Battery(0x41, 0x4141)),     # the non-printable byte may be past byte 3
        ("24414141", None),
        ("24414141" + "41" * 20, None),
        ("24006810ffff", Battery(0, 4200)),        # bytes after 3 are not decoded
        ("24ffffff", Battery(255, 0xffff)),
    ],
)
def test_0x61_battery_only_for_a_binary_0x24_body(body, expected):
    assert decode_record(0x61, H(body)) == expected


# ---------------------------------------------------------------------------------------------------------------------
# Totality: any body, any tag


def _printable(rng: random.Random, length: int) -> bytes:
    return bytes(0x20 + b % 0x5f for b in rng.randbytes(length))


def _bodies(rng: random.Random, length: int):
    yield bytes(length)
    yield b"\xff" * length
    yield _printable(rng, length)
    if length:
        yield b"\x24" + rng.randbytes(length - 1)
        yield b"\x24" + _printable(rng, length - 1)
    for _ in range(6):
        yield rng.randbytes(length)


def _assert_well_formed(result) -> None:
    if isinstance(result, TimeAnchor):
        assert type(result.unix_s) is int and 0 <= result.unix_s <= 0xffffffff
        assert result.tz_byte is None or (type(result.tz_byte) is int and 0 <= result.tz_byte <= 255)
    elif isinstance(result, (Temperatures, SleepTemperatures)):
        assert type(result.celsius) is tuple and result.celsius
        assert all(type(v) is float and -40 <= v <= 85 for v in result.celsius)
    elif isinstance(result, HrvWindows):
        assert type(result.pairs) is tuple and result.pairs
        assert all(type(p) is tuple and len(p) == 2 and all(0 <= x <= 255 for x in p) for p in result.pairs)
    elif isinstance(result, Beats):
        assert type(result.beats) is tuple and result.beats
        assert all(0 <= ibi <= 2047 and 0 <= q <= 3 for ibi, q in result.beats)
    elif isinstance(result, Motion):
        assert 0 <= result.motion_seconds <= 31
    elif isinstance(result, BedtimeWindow):
        assert 0 <= result.start_ds < result.end_ds <= 0xffffffff
    elif isinstance(result, SleepAcm):
        assert type(result.values) is tuple and len(result.values) == 6
        assert all(type(v) is float and 0 <= v <= 256 for v in result.values[:3])
        assert all(type(v) is float and 0 <= v <= 16 for v in result.values[3:])
    elif isinstance(result, IbiAmplitude):
        assert type(result.beats) is tuple and len(result.beats) == 6
        assert all(0 <= ibi <= 0x7ff and amplitude >= 0 for ibi, amplitude in result.beats)
    elif isinstance(result, ActivityMet):
        assert 0 <= result.state <= 255 and type(result.met_x10) is tuple and result.met_x10
        assert all(v is None or (type(v) is int and 1 <= v <= 380) for v in result.met_x10)
    elif isinstance(result, Battery):
        assert 0 <= result.percent <= 255 and 0 <= result.voltage_mv <= 0xffff
    else:
        raise AssertionError(f"unexpected result type {type(result).__name__}")


def test_decode_record_is_total_over_random_bodies():
    """Every tag 0-255, every length 0-64 and a few longer: a dataclass of the tag's type, None, or LayoutError."""
    rng = random.Random(20261208)
    outcomes = Counter()
    for tag in range(256):
        for length in list(range(65)) + [65, 66, 127, 128, 255, 1024]:
            for body in _bodies(rng, length):
                try:
                    result = decode_record(tag, body)
                except LayoutError:
                    assert tag in DECODED_TAGS and tag != 0x61
                    outcomes[(tag, "error")] += 1
                    continue
                if result is None:
                    assert tag not in DECODED_TAGS or tag == 0x61
                    outcomes[(tag, "none")] += 1
                else:
                    assert type(result) is RESULT_TYPES[tag]
                    _assert_well_formed(result)
                    outcomes[(tag, "decoded")] += 1
    # Every decoded tag was both decoded and rejected (0x61 never raises; it returns None instead).
    for tag in DECODED_TAGS:
        assert outcomes[(tag, "decoded")] > 0
        assert outcomes[(tag, "none" if tag == 0x61 else "error")] > 0


def test_decode_record_is_deterministic():
    rng = random.Random(7)
    for _ in range(2000):
        tag = rng.choice(sorted(DECODED_TAGS))
        body = rng.randbytes(rng.randrange(0, 40))
        first = second = None
        try:
            first = decode_record(tag, body)
        except LayoutError as exc:
            first = type(exc)
        try:
            second = decode_record(tag, body)
        except LayoutError as exc:
            second = type(exc)
        assert first == second


# ---------------------------------------------------------------------------------------------------------------------
# 0x50 activity: every body here is made up


@pytest.mark.parametrize("body, state, met_x10", [
    ("0a0a", 0x0a, (10,)),                                     # 1.0 MET
    ("03 01 7f 80 81 fe", 3, (1, 127, 128, 130, 380)),         # 0.1, 12.7, 12.8, 13.0 and 38.0 MET
    ("00 00 09 ff 0f", 0, (None, 9, None, 15)),                # 0x00 and 0xff are no value, and keep their place
])
def test_0x50_golden_bodies(body, state, met_x10):
    assert decode_record(0x50, H(body.replace(" ", ""))) == ActivityMet(state, met_x10)


def test_0x50_round_trips_for_every_byte():
    decoded = decode_record(0x50, bytes(range(256)))           # state 0, then the bytes 1-255
    assert layouts.encode_activity_met(decoded.met_x10) == bytes(range(255)) + b"\x00"   # 0xff comes back as 0x00
    assert list(decoded.met_x10[:-1]) == sorted(decoded.met_x10[:-1])                     # the scale rises throughout
    assert decode_record(0x50, layouts.encode_activity_met(decoded.met_x10, state=7)) == ActivityMet(7, decoded.met_x10)


def test_0x50_malformed_bodies_and_values():
    for body in (b"", b"\x03"):
        assert "0x50" in str(_raises_layout(0x50, body))
    for bad in (0, 129, 382, -1):
        with pytest.raises(ValueError):
            layouts.encode_activity_met([bad])
    with pytest.raises(TypeError):
        layouts.encode_activity_met([1.0])


# ---------------------------------------------------------------------------------------------------------------------
# 0x72 sleep accelerometer statistics and 0x60 IBI/amplitude: decode_record calls decode_sleep_acm and
# decode_ibi_amplitude


def test_0x60_is_decode_ibi_amplitude_and_0x72_is_decode_sleep_acm():
    assert decode_record(0x60, bytes(14)) == decode_ibi_amplitude(bytes(14))
    with pytest.raises(LayoutError):
        decode_record(0x60, bytes(13))
    body = H("b1004601f0001e003e000200")
    assert decode_record(0x72, body) == decode_sleep_acm(body)
    with pytest.raises(LayoutError):
        decode_record(0x72, body[:11])


def test_the_own_functions_return_their_types_for_bytes_like_bodies():
    body = H("b1004601f0001e003e000200")
    assert type(decode_sleep_acm(body)) is SleepAcm
    assert decode_sleep_acm(bytearray(body)) == decode_sleep_acm(memoryview(body)) == decode_sleep_acm(body)
    assert type(decode_ibi_amplitude(bytes(14))) is IbiAmplitude
    assert all(type(v) is float for v in decode_sleep_acm(body).values)


def test_0x72_open_oura_real_vector():
    values = decode_sleep_acm(H("b1004601f0001e003e000200")).values
    assert round(values[0], 4) == 0.6941 and round(values[1], 4) == 1.2745  # open_oura asserts these two
    assert values[2] == 240 / 255
    assert values[3:] == (30 / 4095, 62 / 4095, 2 / 4095)


@pytest.mark.parametrize("length", range(12))
def test_0x72_shorter_than_12_is_rejected(length):
    _raises_layout(0x72, bytes(length))


def test_0x72_bytes_after_12_are_ignored():
    body = H("b1004601f0001e003e000200")
    assert decode_sleep_acm(body + H("ffff")) == decode_sleep_acm(body)


def test_0x72_q12_high_nibble_is_the_whole_part():
    # v3: lo 0xff, hi 0x3f -> (0xff | 0xf << 8)/4095 + 3 = 4.0; v4: lo 0, hi 0xa1 -> (1 << 8)/4095 + 10
    body = bytes(6) + H("ff3f00a10000")
    assert decode_sleep_acm(body).values[3:] == (4.0, 256 / 4095 + 10, 0.0)


# ---------------------------------------------------------------------------------------------------------------------
# 0x60 IBI and amplitude (synthetic bodies only: no captured body exists)


def test_0x60_synthetic_hand_built_body():
    # ibi0 = 1000: b0 125, no low bits. ibi1 = 2047: b1 255, b7 bit 0, b12 bits 5-4. ibi4 = 6: b13 bits 7-6.
    # amplitudes: b6 >> 1 = 3, b7 >> 1 = 1; shift nibble 1 -> shift 2.
    body = bytes([125, 255, 0, 0, 0, 0, 6, 3, 0, 0, 0, 0, 0b00110000, 0b11000001])
    beats = decode_ibi_amplitude(body).beats
    assert beats == ((1000, 12), (2047, 4), (0, 0), (0, 0), (6, 0), (0, 0))


def test_0x60_synthetic_every_high_bit_pair_lands_on_its_own_beat():
    for k in range(6):
        ibi = [0] * 6
        ibi[k] = 6
        body = encode_ibi_amplitude([(i, 0) for i in ibi])
        assert body[:12] == bytes(12)  # only byte 12 or 13 carries the pair
        assert [b for b, _ in decode_ibi_amplitude(body).beats] == ibi


@pytest.mark.parametrize("nibble, shift", [(0, 1), (6, 7), (7, 0), (8, 9), (15, 16)])
def test_0x60_synthetic_amplitude_shift(nibble, shift):
    body = bytes(6) + bytes([0xfe] * 6) + bytes([0, nibble])
    assert all(amp == 127 << shift for _, amp in decode_ibi_amplitude(body).beats)


@pytest.mark.parametrize("length", [0, 1, 12, 13, 15, 28])
def test_0x60_length_other_than_14_is_rejected(length):
    _raises_layout(0x60, bytes(length))


# ---------------------------------------------------------------------------------------------------------------------
# Encoders


def test_encoders_reproduce_the_published_bodies():
    assert encode_time_anchor(1_782_043_215) == H("4fd2376a0000000000")
    assert encode_temperatures([33.56, 30.52, 27.01, 37.53, 33.59, 32.46, 32.28]) == H("1c0dec0b8d0aa90e1f0dae0c9c0c")
    assert encode_temperatures([34.36], tag=0x75) == H("6c0d")
    assert encode_hrv([(60, 40), (62, 45), (58, 50)]) == bytes([60, 40, 62, 45, 58, 50])
    assert encode_beats([(1257, 1), (1187, 1), (1261, 1), (1233, 1), (1233, 1)]) == H("9d09940b9d0d9a099a09")
    assert encode_motion(26) == H("1a0000000000")
    assert encode_bedtime(6_371_188, 6_633_190) == H("74376100e6366500")
    assert encode_battery(95, 4200) == bytes([0x24, 95, 0x68, 0x10])
    assert encode_sleep_acm([177 / 255, 1 + 70 / 255, 240 / 255, 30 / 4095, 62 / 4095, 2 / 4095]) == H(
        "b1004601f0001e003e000200")


def test_sleep_acm_round_trip():
    rng = random.Random(72)
    for _ in range(2000):
        body = bytes(rng.randrange(256) for _ in range(6)) + bytes(
            b for _ in range(3) for b in (rng.randrange(256), rng.randrange(256)))
        values = decode_sleep_acm(body).values
        # A full fraction (255/255, 4095/4095) reads like the next whole number, so the body is not always unique.
        assert decode_sleep_acm(encode_sleep_acm(values)).values == values
        if 255 not in body[0:6:2] and all(body[i] | (body[i + 1] & 0x0f) << 8 != 4095 for i in (6, 8, 10)):
            assert encode_sleep_acm(values) == body
    assert encode_sleep_acm([256.0] * 3 + [16.0] * 3) == H("ffff" * 3 + "ffff" * 3)


def test_ibi_amplitude_synthetic_round_trip():
    rng = random.Random(60)
    for _ in range(2000):
        nibble = rng.randrange(16)
        shift = 0 if nibble == 7 else nibble + 1
        beats = [(rng.randrange(2048), rng.randrange(128) << shift) for _ in range(6)]
        body = encode_ibi_amplitude(beats, shift_nibble=nibble)
        assert decode_ibi_amplitude(body).beats == tuple(beats)
        assert decode_ibi_amplitude(bytes(body)) == decode_ibi_amplitude(body)
    # and every 14-byte body re-encodes to itself
    for _ in range(2000):
        body = rng.randbytes(14)
        decoded = decode_ibi_amplitude(body)
        assert encode_ibi_amplitude(decoded.beats, shift_nibble=body[13] & 0x0f) == body


def test_encoders_return_bytes():
    for body in (
        encode_time_anchor(1), encode_time_anchor(1, tag=0x85), encode_temperatures([1.0]), encode_hrv([(1, 2)]),
        encode_beats([(800, 1)]), encode_motion(3), encode_bedtime(1, 2), encode_battery(1, 2),
        encode_sleep_acm([0.0] * 6), encode_ibi_amplitude([(800, 0)] * 6),
    ):
        assert type(body) is bytes


def test_time_anchor_round_trip():
    rng = random.Random(1)
    for unix_s in [0, 1, 1_782_043_215, 0xffffffff] + [rng.randrange(1 << 32) for _ in range(200)]:
        for tz_byte in (0, 1, 0x7f, 0xff):
            assert decode_record(0x42, encode_time_anchor(unix_s, tz_byte)) == TimeAnchor(unix_s, tz_byte)
        assert decode_record(0x42, encode_time_anchor(unix_s, None)) == TimeAnchor(unix_s, None)
        for tz_byte in (0, None):
            body = encode_time_anchor(unix_s, tz_byte, tag=0x85)
            assert len(body) == 10
            assert decode_record(0x85, body) == TimeAnchor(unix_s, None)


@pytest.mark.parametrize("tag, cls", TEMPERATURE_TAGS)
def test_temperature_round_trip_over_every_accepted_value(tag, cls):
    values = [centi / 100 for centi in range(-4000, 8501)]
    assert decode_record(tag, encode_temperatures(values, tag=tag)) == cls(celsius=tuple(values))


def test_temperature_encoder_rounds_to_hundredths():
    assert decode_record(0x46, encode_temperatures([33.561, 33.559, 36, -0.004])).celsius == (33.56, 33.56, 36.0, 0.0)


def test_temperature_encoder_can_build_the_implausible_body():
    assert encode_temperatures([327.67]) == H("ff7f")
    _raises_layout(0x46, encode_temperatures([36.5, 85.01]))
    _raises_layout(0x75, encode_temperatures([-40.01], tag=0x75))
    _raises_layout(0x46, encode_temperatures([]))


def test_hrv_round_trip_over_every_pair():
    pairs = [(hr, rmssd) for hr in range(256) for rmssd in range(256)]
    assert decode_record(0x5d, encode_hrv(pairs)) == HrvWindows(pairs=tuple(pairs))


def test_beats_round_trip_over_every_beat():
    beats = [(ibi, quality) for ibi in range(2048) for quality in range(4)]
    assert decode_record(0x80, encode_beats(beats)) == Beats(beats=tuple(beats))


def test_motion_round_trip_over_every_value():
    for seconds in range(32):
        body = encode_motion(seconds)
        assert len(body) == 6
        assert decode_record(0x47, body) == Motion(motion_seconds=seconds)


def test_bedtime_round_trip():
    rng = random.Random(2)
    windows = [(0, 1), (0xfffffffe, 0xffffffff), (6_371_188, 6_633_190)]
    for _ in range(300):
        start = rng.randrange(0xffffffff)
        windows.append((start, rng.randrange(start + 1, 0x100000000)))
    for start, end in windows:
        assert decode_record(0x76, encode_bedtime(start, end)) == BedtimeWindow(start, end)
    _raises_layout(0x76, encode_bedtime(5, 5))
    _raises_layout(0x76, encode_bedtime(6, 5))


def test_battery_round_trip_and_the_printable_case():
    def printable(byte):
        return byte == 0 or 0x20 <= byte <= 0x7e

    for percent in range(256):
        assert decode_record(0x61, encode_battery(percent, 4200)) == Battery(percent, 4200)
    for voltage_mv in range(0x10000):
        body = encode_battery(95, voltage_mv)
        expected = None if all(printable(b) for b in body) else Battery(95, voltage_mv)
        assert decode_record(0x61, body) == expected
    # Every realistic voltage (below 8,192 mV and at least 256) has a non-printable high byte.
    for voltage_mv in range(256, 8192):
        assert decode_record(0x61, encode_battery(100, voltage_mv)) == Battery(100, voltage_mv)


@pytest.mark.parametrize(
    "call",
    [
        lambda: encode_time_anchor(-1),
        lambda: encode_time_anchor(1 << 32),
        lambda: encode_time_anchor(1, tz_byte=256),
        lambda: encode_time_anchor(1, tz_byte=-1),
        lambda: encode_time_anchor(1, tag=0x46),
        lambda: encode_time_anchor(1, tz_byte=1, tag=0x85),
        lambda: encode_temperatures([327.68]),
        lambda: encode_temperatures([-327.69]),
        lambda: encode_temperatures([math.nan]),
        lambda: encode_temperatures([math.inf]),
        lambda: encode_temperatures([36.5], tag=0x69),
        lambda: encode_hrv([(256, 1)]),
        lambda: encode_hrv([(1, -1)]),
        lambda: encode_beats([(2048, 1)]),
        lambda: encode_beats([(-1, 1)]),
        lambda: encode_beats([(800, 4)]),
        lambda: encode_motion(32),
        lambda: encode_motion(-1),
        lambda: encode_bedtime(-1, 5),
        lambda: encode_bedtime(1, 1 << 32),
        lambda: encode_battery(256, 4200),
        lambda: encode_battery(95, 0x10000),
        lambda: encode_sleep_acm([0.0] * 5),
        lambda: encode_sleep_acm([256.01] + [0.0] * 5),
        lambda: encode_sleep_acm([0.0] * 3 + [16.001, 0.0, 0.0]),
        lambda: encode_sleep_acm([-0.1] + [0.0] * 5),
        lambda: encode_sleep_acm([math.nan] + [0.0] * 5),
        lambda: encode_ibi_amplitude([(800, 0)] * 5),
        lambda: encode_ibi_amplitude([(2048, 0)] + [(800, 0)] * 5),
        lambda: encode_ibi_amplitude([(800, 128)] + [(800, 0)] * 5),
        lambda: encode_ibi_amplitude([(800, 3)] + [(800, 0)] * 5, shift_nibble=0),
        lambda: encode_ibi_amplitude([(800, 0)] * 6, shift_nibble=16),
    ],
)
def test_encoders_refuse_values_that_do_not_fit_their_field(call):
    with pytest.raises(ValueError):
        call()


@pytest.mark.parametrize(
    "call",
    [
        lambda: encode_motion(1.5),
        lambda: encode_motion(True),
        lambda: encode_time_anchor("1"),
        lambda: encode_temperatures(["36.5"]),
        lambda: encode_hrv([(60.0, 40)]),
        lambda: encode_bedtime(1, 2.0),
    ],
)
def test_encoders_refuse_wrong_types(call):
    with pytest.raises(TypeError):
        call()
