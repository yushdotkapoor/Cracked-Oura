"""
ORB1, the ring upload format (backend/src/ring/wire.py; design v3, sections A1, A2 and A4).

Synthetic data only. The two record bodies of the golden vector (cf0bb80bdd0c and 3ab8054f1002) come
from a real Ring 5 bundle in the tests of open_oura (crates/oura-protocol/src/events.rs, test
parses_real_ring5_ext_bundle_like_legacy), used here as test data under its licence:

    MIT License

    Copyright (c) 2026 Thomas Marchand

    Permission is hereby granted, free of charge, to any person obtaining a copy
    of this software and associated documentation files (the "Software"), to deal
    in the Software without restriction, including without limitation the rights
    to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
    copies of the Software, and to permit persons to whom the Software is
    furnished to do so, subject to the following conditions:

    The above copyright notice and this permission notice shall be included in all
    copies or substantial portions of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
    IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
    FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
    AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
    LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
    OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
    SOFTWARE.

Invalid bodies are built with `raw()`, which packs the layout independently of the module under test,
so the parser is never checked only against its own encoder.
"""
import ast
import hashlib
import json
import os
import pickle
import random
import struct
import subprocess
import sys
import traceback
import tracemalloc
import zoneinfo
from pathlib import Path

import pytest
from pydantic import ValidationError

from backend.src.ring import wire
from backend.src.ring.wire import Batch, BatchHeader, WireError, WireRecord

REPO_ROOT = Path(__file__).resolve().parents[2]
U32 = struct.Struct("<I")
RECORD = struct.Struct("<QBBBB")
MESSAGES = {
    "bad_container": "the upload is not a well-formed ORB1 container",
    "bad_header": "the batch header is not valid",
    "bad_record": "a record in the batch is not valid",
}

# --- Golden vector (A4) ----------------------------------------------------------------------------

GOLDEN = bytes.fromhex(
    "4f524231390000007b2276223a312c2262617463685f6964223a2230303030303030302d303030302d343030302d3830"
    "30302d303030303030303030303031227d020000005714ce480000000046110306cf0bb80bdd0c386cce480000000047"
    "d703063ab8054f1002"
)
GOLDEN_SHA256 = "1bb804ddc47e76c569116cfb9fe397bd5c9836509ca29b3b637d4b9a80f885fb"
GOLDEN_HEADER = b'{"v":1,"batch_id":"00000000-0000-4000-8000-000000000001"}'
GOLDEN_RECORDS = [
    WireRecord(ring_ms=1221465175, tag=0x46, ctl=0x11, flags=0x03, body=bytes.fromhex("cf0bb80bdd0c")),
    WireRecord(ring_ms=1221487672, tag=0x47, ctl=0xD7, flags=0x03, body=bytes.fromhex("3ab8054f1002")),
]


def test_golden_vector_is_the_one_in_the_design():
    assert len(GOLDEN) == 105
    assert hashlib.sha256(GOLDEN).hexdigest() == GOLDEN_SHA256
    assert len(GOLDEN_HEADER) == 57


def test_golden_vector_parses_to_exactly_the_two_records():
    header_json, records = wire.parse_container(GOLDEN)
    assert header_json == GOLDEN_HEADER
    assert type(header_json) is bytes
    assert records == GOLDEN_RECORDS
    assert all(type(r.body) is bytes for r in records)


def test_golden_vector_is_reproduced_byte_for_byte_by_the_encoder():
    assert wire.encode_batch(GOLDEN_HEADER, GOLDEN_RECORDS) == GOLDEN


def test_golden_header_is_deliberately_incomplete():
    expect("bad_header", "schema", wire.parse_header, GOLDEN_HEADER)
    expect("bad_header", "schema", wire.parse_batch, GOLDEN)


# --- Helpers ---------------------------------------------------------------------------------------

def raw(header=b"{}", records=(), *, magic=b"ORB1", header_len=None, count=None, trailing=b""):
    """An ORB1 body packed by hand. `records` are (ring_ms, tag, ctl, flags, body) tuples."""
    out = bytearray(magic)
    out += U32.pack(len(header) if header_len is None else header_len)
    out += header
    out += U32.pack(len(records) if count is None else count)
    for ring_ms, tag, ctl, flags, body in records:
        out += RECORD.pack(ring_ms, tag, ctl, flags, len(body)) + body
    return bytes(out + trailing)


def expect(code, reason, fn, *args):
    with pytest.raises(WireError) as info:
        fn(*args)
    assert (info.value.code, info.value.reason) == (code, reason)
    assert str(info.value) == MESSAGES[code]
    return info.value


OK_RECORD = (1000, 0x46, 0x11, 0x03, b"\x01\x02")


# --- Container framing (A1) ------------------------------------------------------------------------

def test_minimal_container_with_no_records_is_valid():
    assert wire.parse_container(raw()) == (b"{}", [])


@pytest.mark.parametrize("data", [b"", b"O", b"ORB", b"ORB2", b"orb1", b"XXXX" + raw()[4:], b"\x00" * 64])
def test_wrong_magic_is_rejected(data):
    expect("bad_container", "magic", wire.parse_container, data)


@pytest.mark.parametrize("data", [b"ORB1", b"ORB1\x02", b"ORB1\x02\x00\x00"])
def test_missing_header_len_is_rejected(data):
    expect("bad_container", "header_len", wire.parse_container, data)


@pytest.mark.parametrize("header_len", [0, 1, 16385, 0xFFFFFFFF])
def test_header_len_outside_its_bounds_is_rejected(header_len):
    header = b" " * min(header_len, 16385)
    expect("bad_container", "header_len", wire.parse_container, raw(header, header_len=header_len))


@pytest.mark.parametrize("header_len", [2, 16384])
def test_header_len_at_its_bounds_is_accepted(header_len):
    header = b"{" + b" " * (header_len - 2) + b"}"
    assert wire.parse_container(raw(header)) == (header, [])


def test_header_shorter_than_header_len_is_rejected():
    data = raw(b"{}")[:9]
    expect("bad_container", "header_truncated", wire.parse_container, data)
    expect("bad_container", "header_truncated", wire.parse_container, raw(b"{}", header_len=16384))


@pytest.mark.parametrize("cut", [0, 1, 3])
def test_missing_record_count_is_rejected(cut):
    data = raw(b"{}")[:10 + cut]
    expect("bad_container", "count_missing", wire.parse_container, data)


def test_record_count_8192_is_accepted_and_8193_is_rejected():
    records = [(i, 0x46, 0, 0x01, b"") for i in range(8193)]
    _, parsed = wire.parse_container(raw(b"{}", records[:8192]))
    assert len(parsed) == 8192 and parsed[-1].ring_ms == 8191
    expect("bad_container", "record_count", wire.parse_container, raw(b"{}", records))


@pytest.mark.parametrize("count", [8193, 0x10000, 0xFFFFFFFF])
def test_record_count_above_the_limit_is_rejected_before_reading_records(count):
    expect("bad_container", "record_count", wire.parse_container, raw(count=count))


@pytest.mark.parametrize("data", [
    raw(count=1),                                       # no record at all
    raw(b"{}", [OK_RECORD])[:-1],                       # body cut short
    raw(b"{}", [OK_RECORD])[:-2],                       # body missing
    raw(b"{}", [OK_RECORD])[:-3],                       # record header cut short
    raw(b"{}", [OK_RECORD, OK_RECORD])[:-1],            # second body cut short
    raw(b"{}", [OK_RECORD], count=2),                   # one record fewer than counted
    raw(b"{}", [OK_RECORD] * 2, count=3),
])
def test_truncated_records_are_rejected(data):
    expect("bad_container", "record_truncated", wire.parse_container, data)


def test_body_larger_than_two_mebibytes_is_rejected_before_anything_else():
    expect("bad_container", "size", wire.parse_container, b"X" * (wire.MAX_BODY_BYTES + 1))


def _filling(total_size, count):
    """`count` valid records whose ORB1 body with header {} is exactly `total_size` bytes long."""
    budget = total_size - (4 + 4 + 2 + 4) - 12 * count
    base, extra = divmod(budget, count)
    assert 0 <= base and base + 1 <= 255
    return [WireRecord(i, 0x41 + i % 0xBF, 0, 0x01, bytes([i % 256]) * (base + (i < extra))) for i in range(count)]


def test_body_of_exactly_two_mebibytes_with_8192_records_is_accepted():
    records = _filling(2_097_152, 8192)
    data = wire.encode_batch(b"{}", records)
    assert len(data) == 2_097_152
    assert wire.parse_container(data) == (b"{}", records)
    expect("bad_container", "size", wire.parse_container, data + b"\x00")


def test_encoder_refuses_a_body_one_byte_over_two_mebibytes():
    records = _filling(2_097_152, 8192)
    last = records[-1]
    records[-1] = WireRecord(last.ring_ms, last.tag, last.ctl, last.flags, last.body + b"\x00")
    expect("bad_container", "size", wire.encode_batch, b"{}", records)


# --- Record rules (A1) -----------------------------------------------------------------------------

@pytest.mark.parametrize("fields", [
    (0, 0x41, 0, 0x01, b""),
    (2 ** 53 - 1, 0xFF, 0, 0x01, b"\xff" * 255),
    (1, 0x46, 0xFF, 0x03, b"x"),
    (1, 0x46, 0x00, 0x03, b"x"),
    (1, 0x7E, 0x00, 0x01, b"x"),
])
def test_records_on_the_edge_of_every_rule_are_accepted(fields):
    assert wire.parse_container(raw(b"{}", [fields])) == (b"{}", [WireRecord(*fields)])
    assert wire.encode_batch(b"{}", [WireRecord(*fields)]) == raw(b"{}", [fields])


RECORD_FAULTS = [
    ((2 ** 53, 0x46, 0, 0x01, b""), "ring_ms"),
    ((2 ** 64 - 1, 0x46, 0, 0x01, b""), "ring_ms"),
    ((1, 0x40, 0, 0x01, b""), "tag"),
    ((1, 0x00, 0, 0x01, b""), "tag"),
    ((1, 0x46, 0, 0x00, b""), "flags"),
    ((1, 0x46, 0, 0x02, b""), "flags"),
    ((1, 0x46, 0, 0x04, b""), "flags"),
    ((1, 0x46, 0, 0x05, b""), "flags"),
    ((1, 0x46, 0, 0x07, b""), "flags"),
    ((1, 0x46, 0, 0xFF, b""), "flags"),
    ((1, 0x46, 0x01, 0x01, b""), "ctl"),
    ((1, 0x46, 0xFF, 0x01, b""), "ctl"),
]


@pytest.mark.parametrize("fields, reason", RECORD_FAULTS)
def test_record_rules_are_enforced_by_parser_and_encoder_alike(fields, reason):
    expect("bad_record", reason, wire.parse_container, raw(b"{}", [OK_RECORD, fields, OK_RECORD]))
    expect("bad_record", reason, wire.encode_batch, b"{}", [WireRecord(*OK_RECORD), WireRecord(*fields)])


@pytest.mark.parametrize("trailing", [b"\x00", b"ORB1", b"\x00" * 13])
def test_bytes_after_the_last_record_are_rejected(trailing):
    expect("bad_record", "trailing", wire.parse_container, raw(b"{}", [OK_RECORD], trailing=trailing))
    expect("bad_record", "trailing", wire.parse_container, raw(b"{}", [], trailing=trailing))


@pytest.mark.parametrize("field, value, reason", [
    ("ring_ms", -1, "ring_ms"), ("ring_ms", 2 ** 64, "ring_ms"), ("ring_ms", True, "ring_ms"),
    ("ring_ms", 1.0, "ring_ms"),
    ("tag", 0x100, "tag"), ("tag", 0x46 + 0.0, "tag"),
    ("ctl", -1, "ctl"), ("ctl", 0x100, "ctl"), ("ctl", None, "ctl"),
    ("flags", 1.0, "flags"), ("flags", True, "flags"), ("flags", 0x103, "flags"),
    ("body", b"x" * 256, "body"), ("body", "text", "body"), ("body", None, "body"),
])
def test_encoder_refuses_values_the_layout_cannot_hold(field, value, reason):
    values = dict(zip(("ring_ms", "tag", "ctl", "flags", "body"), OK_RECORD))
    values[field] = value
    expect("bad_record", reason, wire.encode_batch, b"{}", [WireRecord(**values)])


@pytest.mark.parametrize("header", [b"", b"{", b" " * 16385])
def test_encoder_refuses_a_header_length_outside_its_bounds(header):
    expect("bad_container", "header_len", wire.encode_batch, header, [])


def test_encoder_refuses_more_than_8192_records():
    expect("bad_container", "record_count", wire.encode_batch, b"{}", [WireRecord(*OK_RECORD)] * 8193)


def test_encoder_sends_header_bytes_as_given_and_takes_bytearrays():
    header = bytearray(b"\x00\xff not json")
    data = wire.encode_batch(header, [WireRecord(5, 0x41, 0, 1, bytearray(b"ab"))])
    assert wire.parse_container(data) == (bytes(header), [WireRecord(5, 0x41, 0, 1, b"ab")])
    assert wire.parse_container(bytearray(data)) == wire.parse_container(data)


def test_wrong_argument_types_are_programming_errors():
    with pytest.raises(TypeError):
        wire.parse_container("ORB1")
    with pytest.raises(TypeError):
        wire.parse_header('{"v":1}')
    with pytest.raises(TypeError):
        wire.encode_batch("{}", [])
    with pytest.raises(TypeError):
        wire.encode_batch(b"{}", [OK_RECORD])


def test_record_is_frozen():
    record = WireRecord(*OK_RECORD)
    with pytest.raises(AttributeError):
        record.tag = 0x47


# --- Header (A2) -----------------------------------------------------------------------------------

BATCH_ID = "3f2a6c1e-9b7d-4e21-a8c4-5d6e7f809a1b"
SESSION_ID = "c0ffee00-1234-4abc-9def-0123456789ab"


def valid_header():
    return {
        "v": 1,
        "batch_id": BATCH_ID,
        "ring": {"serial": "SYNTHETIC0001", "hardware_id": "hw-synthetic", "firmware": "9.9.9",
                 "bootloader": "1.0.0", "api": "1.2.3"},
        "session": {"id": SESSION_ID, "seq": 3, "final": True, "cursor_start_ms": 1221433268,
                    "cursor_end_ms": 1221517694, "captured_at_ms": 1764547200000},
        "phone": {"time_ms": 1764547200123, "tz": "Europe/Lisbon", "utc_offset_s": 0,
                  "app": "Synthetic 1.0", "os": "iOS 26.1", "model": "iPhone0,0"},
        "battery": {"percent": 80, "charging_progress": 0, "charging_recommended": 1, "at_ms": 1764547100000},
        "clock_set": {"unix_s": 1764547200, "tz_byte": 0, "at_ms": 1764547200000},
        "anchor": {"ring_ms": 1221517694, "unix_ms": 1764547199000},
        "tz_log": [{"at_ms": 1764500000000, "tz": "Europe/Lisbon", "utc_offset_s": 0}],
    }


def encode_json(value):
    return json.dumps(value, separators=(",", ":"), ensure_ascii=False).encode("utf-8")


DELETE = object()


def with_change(path, value):
    header = valid_header()
    target = header
    for key in path[:-1]:
        target = target[key]
    if value is DELETE:
        del target[path[-1]]
    else:
        target[path[-1]] = value
    return header


def with_change_get(value, path):
    for key in path:
        value = value[key]
    return value


def header_rejected(header, reason="schema"):
    expect("bad_header", reason, wire.parse_header, encode_json(header))
    expect("bad_header", reason, wire.parse_batch, wire.encode_batch(encode_json(header), [WireRecord(*OK_RECORD)]))


def header_accepted(header):
    parsed = wire.parse_header(encode_json(header))
    assert parsed.model_dump() == header
    return parsed


# The header vector of amendment 1 A2-2: the canonical form RingCore writes, shared with the Swift tests.
HEADER_VECTOR = (
    b'{"anchor":{"ring_ms":1221517694,"unix_ms":1798761600100},"batch_id":"00000000-0000-4000-8000-0000000'
    b'00002","battery":{"at_ms":1798761590000,"charging_progress":0,"charging_recommended":0,"percent":95}'
    b',"clock_set":null,"phone":{"app":"1.0 (1)","model":"iPhone15,2","os":"iOS 17.5","time_ms":1798761600'
    b'456,"tz":"America/St_Johns","utc_offset_s":-12600},"ring":{"api":"1.2.3","bootloader":null,"firmware'
    b'":"2.10.4","hardware_id":"HW5TEST","serial":"SYNTHETIC0001"},"session":{"captured_at_ms":17987616001'
    b'23,"cursor_end_ms":1221517694,"cursor_start_ms":1221433268,"final":true,"id":"00000000-0000-4000-800'
    b'0-0000000000a1","seq":3},"tz_log":[{"at_ms":1798700000000,"tz":"Europe/Lisbon","utc_offset_s":0},{"a'
    b't_ms":1798750000000,"tz":"America/St_Johns","utc_offset_s":-12600}],"v":1}'
)
HEADER_VECTOR_SHA256 = "f7c9454e087b1672e81ae3aeca8af29bf52209e95828912e0f8d648d6c3913f4"
HEADER_VECTOR_VALUES = {
    "v": 1,
    "batch_id": "00000000-0000-4000-8000-000000000002",
    "ring": {"serial": "SYNTHETIC0001", "hardware_id": "HW5TEST", "firmware": "2.10.4", "bootloader": None,
             "api": "1.2.3"},
    "session": {"id": "00000000-0000-4000-8000-0000000000a1", "seq": 3, "final": True,
                "cursor_start_ms": 1221433268, "cursor_end_ms": 1221517694, "captured_at_ms": 1798761600123},
    "phone": {"time_ms": 1798761600456, "tz": "America/St_Johns", "utc_offset_s": -12600, "app": "1.0 (1)",
              "os": "iOS 17.5", "model": "iPhone15,2"},
    "battery": {"percent": 95, "charging_progress": 0, "charging_recommended": 0, "at_ms": 1798761590000},
    "clock_set": None,
    "anchor": {"ring_ms": 1221517694, "unix_ms": 1798761600100},
    "tz_log": [{"at_ms": 1798700000000, "tz": "Europe/Lisbon", "utc_offset_s": 0},
               {"at_ms": 1798750000000, "tz": "America/St_Johns", "utc_offset_s": -12600}],
}


def test_header_vector_is_the_one_in_the_design_and_parses_to_its_values():
    assert len(HEADER_VECTOR) == 774
    assert hashlib.sha256(HEADER_VECTOR).hexdigest() == HEADER_VECTOR_SHA256
    parsed = wire.parse_header(HEADER_VECTOR)
    assert parsed.model_dump() == HEADER_VECTOR_VALUES
    assert parsed.clock_set is None and parsed.ring.bootloader is None and parsed.session.final is True
    # It is the canonical form: Python's sorted, compact, non-ASCII-preserving dump gives the same bytes.
    assert json.dumps(HEADER_VECTOR_VALUES, sort_keys=True, separators=(",", ":"),
                      ensure_ascii=False).encode("utf-8") == HEADER_VECTOR
    batch = wire.parse_batch(wire.encode_batch(HEADER_VECTOR, GOLDEN_RECORDS))
    assert batch.header == parsed and batch.records == GOLDEN_RECORDS


def test_header_vector_with_unknown_zone_names_still_parses():
    # Amendment 2 B-I1: "a header with an unknown zone name, and one with localtime, parse; known_zone is
    # false for both and true for Europe/Lisbon".
    for name in ("Mars/Olympus_Mons", "localtime"):
        data = HEADER_VECTOR.replace(b"America/St_Johns", name.encode())
        assert data != HEADER_VECTOR and data.count(name.encode()) == 2
        parsed = wire.parse_header(data)
        assert parsed.phone.tz == name and [e.tz for e in parsed.tz_log] == ["Europe/Lisbon", name]
        assert parsed.phone.utc_offset_s == -12600 and parsed.tz_log[1].utc_offset_s == -12600
        assert wire.known_zone(name) is False
    assert wire.known_zone("Europe/Lisbon") is True


def leaf_paths(value, prefix=()):
    if isinstance(value, dict):
        for key, item in value.items():
            yield from leaf_paths(item, prefix + (key,))
    elif isinstance(value, list):
        for index, item in enumerate(value):
            yield from leaf_paths(item, prefix + (index,))
    else:
        yield prefix


def key_paths(value, prefix=()):
    if isinstance(value, dict):
        for key, item in value.items():
            yield prefix + (key,)
            yield from key_paths(item, prefix + (key,))
    elif isinstance(value, list):
        for index, item in enumerate(value):
            yield from key_paths(item, prefix + (index,))


OBJECT_PATHS = [(), ("ring",), ("session",), ("phone",), ("battery",), ("clock_set",), ("anchor",), ("tz_log", 0)]
NULLABLE = {("ring", "hardware_id"), ("ring", "firmware"), ("ring", "bootloader"), ("ring", "api"),
            ("battery",), ("clock_set",), ("anchor",)}
INT53 = [("session", "seq"), ("session", "cursor_start_ms"), ("session", "cursor_end_ms"),
         ("session", "captured_at_ms"), ("phone", "time_ms"), ("battery", "at_ms"), ("clock_set", "unix_s"),
         ("clock_set", "at_ms"), ("anchor", "ring_ms"), ("anchor", "unix_ms"), ("tz_log", 0, "at_ms")]
INT_RANGES = [(path, 0, 2 ** 53 - 1) for path in INT53] + [
    (("v",), 1, 1),
    (("phone", "utc_offset_s"), -50400, 50400),
    (("tz_log", 0, "utc_offset_s"), -50400, 50400),
    (("battery", "percent"), 0, 100),
    (("battery", "charging_progress"), 0, 255),
    (("battery", "charging_recommended"), 0, 255),
    (("clock_set", "tz_byte"), 0, 255),
]
TEXT = [("ring", "hardware_id"), ("ring", "firmware"), ("ring", "bootloader"), ("ring", "api"),
        ("phone", "app"), ("phone", "os"), ("phone", "model")]
ZONES = [("phone", "tz"), ("tz_log", 0, "tz")]
UUIDS = [("batch_id",), ("session", "id")]


def test_valid_header_round_trips_through_a_whole_batch():
    header = valid_header()
    data = wire.encode_batch(encode_json(header), GOLDEN_RECORDS)
    batch = wire.parse_batch(data)
    assert isinstance(batch, Batch) and isinstance(batch.header, BatchHeader)
    assert batch.header_json == encode_json(header)
    assert batch.records == GOLDEN_RECORDS
    assert batch.header.model_dump() == header
    assert batch.header.session.final is True and batch.header.anchor.ring_ms == 1221517694


def test_int_range_table_covers_every_integer_in_the_header():
    ints = {path for path in leaf_paths(valid_header())
            if type(with_change_get(valid_header(), path)) is int}
    assert ints == {path for path, _, _ in INT_RANGES}


@pytest.mark.parametrize("path", OBJECT_PATHS)
def test_unknown_key_is_rejected_at_every_level(path):
    header = valid_header()
    with_change_get(header, path)["extra"] = None
    header_rejected(header)


@pytest.mark.parametrize("path", list(key_paths(valid_header())))
def test_every_key_is_required(path):
    header_rejected(with_change(path, DELETE))


@pytest.mark.parametrize("path", list(key_paths(valid_header())))
def test_null_is_accepted_exactly_where_a2_allows_it(path):
    header = with_change(path, None)
    if path in NULLABLE:
        header_accepted(header)
    else:
        header_rejected(header)


def test_anchor_requires_a_final_batch():
    header_rejected(with_change(("session", "final"), False))
    header = with_change(("session", "final"), False)
    header["anchor"] = None
    header_accepted(header)
    header_accepted(with_change(("anchor",), None))


@pytest.mark.parametrize("path, low, high", INT_RANGES)
def test_integers_outside_their_range_are_rejected(path, low, high):
    header_accepted(with_change(path, low))
    header_accepted(with_change(path, high))
    header_rejected(with_change(path, low - 1))
    header_rejected(with_change(path, high + 1))


@pytest.mark.parametrize("path, low, high", INT_RANGES)
@pytest.mark.parametrize("kind", ["true", "float", "string", "big float"])
def test_integers_must_be_json_integers(path, low, high, kind):
    value = {"true": True, "float": float(high), "string": str(high), "big float": 1e300}[kind]
    header_rejected(with_change(path, value))


def test_integer_with_too_many_digits_is_rejected():
    data = encode_json(valid_header()).replace(b'"seq":3', b'"seq":' + b"9" * 5000)
    expect("bad_header", "json", wire.parse_header, data)


@pytest.mark.parametrize("value", ["NaN", "Infinity", "-Infinity"])
def test_nan_and_infinity_are_rejected(value):
    data = encode_json(valid_header()).replace(b'"seq":3', b'"seq":' + value.encode())
    expect("bad_header", "json", wire.parse_header, data)


@pytest.mark.parametrize("path", UUIDS)
@pytest.mark.parametrize("value", [
    "3F2A6C1E-9B7D-4E21-A8C4-5D6E7F809A1B",   # uppercase
    "3F2a6c1e-9b7d-4e21-a8c4-5d6e7f809a1b",   # one uppercase letter in each group in turn
    "3f2a6c1e-9B7d-4e21-a8c4-5d6e7f809a1b",
    "3f2a6c1e-9b7d-4E21-a8c4-5d6e7f809a1b",
    "3f2a6c1e-9b7d-4e21-A8c4-5d6e7f809a1b",
    "3f2a6c1e-9b7d-4e21-a8c4-5d6e7f809a1B",
    "3f2a6c1e-9b7d-1e21-a8c4-5d6e7f809a1b",   # version 1
    "3f2a6c1e-9b7d-4e21-c8c4-5d6e7f809a1b",   # variant 110
    "3f2a6c1e-9b7d-4e21-78c4-5d6e7f809a1b",   # variant 0
    "{3f2a6c1e-9b7d-4e21-a8c4-5d6e7f809a1b}",
    "3f2a6c1e9b7d4e21a8c45d6e7f809a1b",
    "3f2a6c1e-9b7d-4e21-a8c4-5d6e7f809a1b\n",
    " 3f2a6c1e-9b7d-4e21-a8c4-5d6e7f809a1b",
    "3f2a6c1e-9b7d-4e21-a8c4-5d6e7f809a1",
    "",
])
def test_ids_must_be_lowercase_uuid4_text(path, value):
    header_rejected(with_change(path, value))


@pytest.mark.parametrize("path", UUIDS)
@pytest.mark.parametrize("value", ["00000000-0000-4000-8000-000000000001", "ffffffff-ffff-4fff-bfff-ffffffffffff"])
def test_lowercase_uuid4_ids_are_accepted(path, value):
    header_accepted(with_change(path, value))


@pytest.mark.parametrize("value", ["", "A" * 33, "SYN-1", "SYN 1", "SYNTHETIC\n", "SYN\u0661", "SYNTH\u00c9TIC", 1])
def test_serial_must_match_its_pattern(value):
    header_rejected(with_change(("ring", "serial"), value))


@pytest.mark.parametrize("value", ["A", "a" * 32, "SYNTHETIC0001", "0"])
def test_serials_matching_the_pattern_are_accepted(value):
    header_accepted(with_change(("ring", "serial"), value))


# Names the server's zone database does not hold, host aliases, and strings that are not zone names at all.
UNKNOWN_ZONES = ["Mars/Olympus_Mons", "europe/lisbon", "Europe/Lisbon ", "", "../etc/passwd", "/etc/localtime",
                 "localtime", "posixrules", "build/etc/localtime", "Europe/localtime", "UTC+1", "+01:00", "?",
                 "Europe/Lisbon\x00", "a\nb\x7f", "[{" * 32, "\u00e9" * 64]


@pytest.mark.parametrize("path", ZONES)
@pytest.mark.parametrize("value", UNKNOWN_ZONES)
def test_unknown_zone_names_reject_nothing(path, value):
    # Amendment 2 B-A2 and B-E2: a zone name is a string of at most 64 scalars and nothing more. A batch is
    # re-sent byte for byte until a 200, so refusing one name would refuse the batch for ever.
    assert not wire.known_zone(value)
    parsed = header_accepted(with_change(path, value))
    assert with_change_get(parsed.model_dump(), path) == value
    header_json = encode_json(with_change(path, value))
    batch = wire.parse_batch(wire.encode_batch(header_json, [WireRecord(*OK_RECORD)]))
    assert with_change_get(batch.header.model_dump(), path) == value


@pytest.mark.parametrize("path", ZONES)
@pytest.mark.parametrize("value", [0, None, ["UTC"], {"tz": "UTC"}, True, "a" * 65, "Europe/Lisbon" * 5])
def test_zone_names_are_still_strings_of_at_most_64(path, value):
    header_rejected(with_change(path, value))


@pytest.mark.parametrize("name", UNKNOWN_ZONES + [0, None, 1.5, b"UTC", ("UTC",), ["UTC"], {"UTC"}])
def test_known_zone_is_false_for_everything_else(name):
    assert wire.known_zone(name) is False


@pytest.mark.parametrize("name", ["Europe/Lisbon", "UTC", "Etc/GMT+12", "America/St_Johns", "Pacific/Chatham",
                                  "Asia/Kolkata"])
def test_known_zone_is_true_for_names_in_the_zone_database(name):
    assert wire.known_zone(name) is True
    assert name in zoneinfo.available_timezones()


def test_known_zone_is_part_of_the_module_interface():
    assert "known_zone" in dir(wire) and callable(wire.known_zone)
    assert not hasattr(wire, "_zone")  # the validator that consulted the zone database is gone
    assert wire.ZoneName is wire.Text  # so a zone name is checked exactly as any other string is


def test_parsing_a_header_never_consults_the_zone_database(monkeypatch):
    def consulted(*args, **kwargs):
        raise AssertionError("the zone database was consulted")

    monkeypatch.setattr(wire, "_known_zones", consulted)
    monkeypatch.setattr(wire, "known_zone", consulted)
    monkeypatch.setattr(wire.zoneinfo, "available_timezones", consulted)
    monkeypatch.setattr(wire.zoneinfo, "ZoneInfo", consulted)
    for value in ["Mars/Olympus_Mons", "localtime", "Europe/Lisbon"]:
        for path in ZONES:
            header_accepted(with_change(path, value))


def run_python(code, *args, **env):
    """Run `code` in a fresh interpreter from the repository root; it inherits the test data directory."""
    return subprocess.run([sys.executable, "-c", code, *args], cwd=REPO_ROOT, env={**os.environ, **env},
                          capture_output=True, text=True, timeout=120)


ZONE_PROBE = """
import json, sys, zoneinfo
from backend.src.ring import wire
header, names = json.loads(sys.argv[1]), sys.argv[2:]
results = {}
for name in names:
    header["phone"]["tz"] = name
    header["tz_log"][0]["tz"] = name
    try:
        parsed = wire.parse_header(json.dumps(header).encode())
        results[name] = ["accepted", parsed.phone.tz == name == parsed.tz_log[0].tz, wire.known_zone(name)]
    except wire.WireError as error:
        results[name] = [error.reason]
print(json.dumps({"listed": sorted(set(names) & zoneinfo.available_timezones()), "results": results}))
"""
HOST_ALIASES = ["localtime", "posixrules", "build/etc/localtime"]


@pytest.mark.parametrize("zone_path", ["planted", "/usr/share/zoneinfo"])
def test_host_zone_aliases_parse_but_are_not_known_whatever_the_zone_path(zone_path, tmp_path):
    # With the system's zone path zoneinfo lists "localtime" (the server's own zone, not an IANA name);
    # Anaconda's lists "build/etc/localtime". The planted path holds every alias, so the filter is always
    # exercised, wherever the tests run. A header that names one parses (amendment 2 B-I1); known_zone is
    # false for it, so the decoder never resolves it through zoneinfo (B-E2).
    if zone_path == "planted":
        tzdata = pytest.importorskip("tzdata")
        tzif = (Path(tzdata.__file__).parent / "zoneinfo" / "Europe" / "Lisbon").read_bytes()
        for name in HOST_ALIASES + ["Europe/Lisbon"]:
            (tmp_path / name).parent.mkdir(parents=True, exist_ok=True)
            (tmp_path / name).write_bytes(tzif)
        zone_path = str(tmp_path)
    elif not Path(zone_path).is_dir():
        pytest.skip("no system zone database")
    result = run_python(ZONE_PROBE, json.dumps(valid_header()), *HOST_ALIASES, "Mars/Olympus_Mons", "Europe/Lisbon",
                        "UTC", PYTHONTZPATH=zone_path)
    assert result.returncode == 0, result.stderr
    report = json.loads(result.stdout)
    if zone_path == str(tmp_path):
        assert {"localtime", "build/etc/localtime"} <= set(report["listed"])
    assert report["results"] == {**{name: ["accepted", True, False] for name in HOST_ALIASES},
                                 "Mars/Olympus_Mons": ["accepted", True, False],
                                 "Europe/Lisbon": ["accepted", True, True], "UTC": ["accepted", True, True]}


@pytest.mark.parametrize("path", ZONES)
@pytest.mark.parametrize("value", ["UTC", "Etc/GMT+12", "America/St_Johns", "Pacific/Chatham", "Asia/Kolkata"])
def test_known_zones_are_accepted(path, value):
    header_accepted(with_change(path, value))


@pytest.mark.parametrize("path", TEXT + ZONES)
def test_strings_are_at_most_64_characters(path):
    header_accepted(with_change(path, "\u00e9" * 64))
    header_accepted(with_change(path, ""))
    header_rejected(with_change(path, "a" * 65))
    header_rejected(with_change(path, 7))
    header_rejected(with_change(path, ["a"]))


@pytest.mark.parametrize("path", TEXT + ZONES + UUIDS + [("ring", "serial")])
def test_lone_surrogates_are_rejected(path):
    data = encode_json(with_change(path, "MARK")).replace(b"MARK", b"\\ud800")
    expect("bad_header", "schema", wire.parse_header, data)


def test_text_check_itself_rejects_lone_surrogates():
    # pydantic-core also refuses them today, but only as a side effect of the length limit.
    with pytest.raises(ValueError):
        wire._utf8_text("a\ud800")
    assert wire._utf8_text("\u00e9\U0001f600") == "\u00e9\U0001f600"


@pytest.mark.parametrize("value", [1, 0, "true", None])
def test_final_must_be_a_boolean(value):
    header_rejected(with_change(("session", "final"), value))


def test_tz_log_holds_at_most_64_entries():
    entry = valid_header()["tz_log"][0]
    header_accepted(with_change(("tz_log",), []))
    header_accepted(with_change(("tz_log",), [entry] * 64))
    header_rejected(with_change(("tz_log",), [entry] * 65))
    header_rejected(with_change(("tz_log",), entry))


@pytest.mark.parametrize("value", [[], "header", 10, None, True])
def test_header_must_be_an_object(value):
    header_rejected(value)


@pytest.mark.parametrize("path", OBJECT_PATHS[1:])
@pytest.mark.parametrize("value", [[], "x", 1, True])
def test_nested_objects_must_be_objects(path, value):
    header_rejected(with_change(path, value))


@pytest.mark.parametrize("data, reason", [
    (b"\xff\xfe{}", "utf8"),
    (b'{"v":"\xc3"}', "utf8"),
    (b'{"v":"\xed\xa0\x80"}', "utf8"),         # an encoded surrogate
    (b'{"v":"\xc0\xaf"}', "utf8"),             # an overlong encoding
    (b"\xef\xbb\xbf{}", "json"),               # a byte order mark
    (b"{ ", "json"),
    (b"{}x", "json"),
    (b"{}{}", "json"),
    (b"{'v': 1}", "json"),
    (b"[" * 16384, "depth"),
    (b'{"a":' * 500 + b"1" + b"}" * 500, "schema"),
    (b"  ", "json"),
])
def test_header_bytes_that_are_not_one_json_value_are_rejected(data, reason):
    expect("bad_header", reason, wire.parse_header, data)
    expect("bad_header", reason, wire.parse_batch, raw(data))


DEEP_ARRAY = b"[" * 8191 + b"]" * 8191
DEEP_OBJECT = b'{"a":' * 2730 + b"1" + b"}" * 2730


@pytest.mark.parametrize("data", [DEEP_ARRAY, DEEP_OBJECT])
def test_deeply_nested_headers_are_rejected_before_json_parsing(data):
    assert len(data) <= 16384
    expect("bad_header", "depth", wire.parse_header, data)
    expect("bad_header", "depth", wire.parse_batch, raw(data))


def test_bracket_bound_counts_every_bracket_byte_even_inside_strings():
    expect("bad_header", "depth", wire.parse_header, b"[" * 1025 + b"]" * 1025)
    expect("bad_header", "depth", wire.parse_header, b'{"v":"' + b"{" * 1024 + b'"}')
    for data in (b"[" * 1024 + b"]" * 1024, b'{"v":"' + b"{[" * 511 + b"{" + b'"}'):
        with pytest.raises(WireError) as info:
            wire.parse_header(data)
        assert info.value.code == "bad_header" and info.value.reason in ("json", "schema")


def test_largest_valid_header_is_within_the_bracket_bound():
    header = valid_header()
    for index, path in enumerate(TEXT):
        with_change_get(header, path[:-1])[path[-1]] = "[{"[index % 2] * 64
    header["tz_log"] = valid_header()["tz_log"] * 64
    data = encode_json(header)
    assert data.count(b"[") + data.count(b"{") == 520 and len(data) <= 16384
    assert wire.parse_header(data).model_dump() == header


STACK_PROBE = """
import sys, threading
threading.stack_size(256 * 1024)
from backend.src.ring import wire
results = []
def run():
    for data in (b"[" * 8191 + b"]" * 8191, b'{"a":' * 2730 + b"1" + b"}" * 2730, b"[" * 1024 + b"]" * 1024):
        try:
            wire.parse_header(data)
            results.append("returned")
        except wire.WireError as error:
            results.append(error.code + ":" + error.reason)
thread = threading.Thread(target=run)
thread.start()
thread.join()
print(",".join(results))
"""


def test_deep_headers_cannot_crash_a_thread_with_a_small_stack():
    # Without the bracket bound, json.loads on the first header kills CPython 3.12 with a segfault here.
    result = run_python(STACK_PROBE)
    assert result.returncode == 0, (result.returncode, result.stderr[-2000:])
    deep_array, deep_object, at_bound = result.stdout.strip().split(",")
    assert deep_array == deep_object == "bad_header:depth"
    assert at_bound in ("bad_header:json", "bad_header:schema")


@pytest.mark.parametrize("path", OBJECT_PATHS)
def test_duplicate_keys_are_rejected_at_every_level(path):
    header = valid_header()
    with_change_get(header, path)["DUP"] = 1
    data = encode_json(header).replace(b'"DUP":1', b'"DUP":1,"DUP":2')
    expect("bad_header", "duplicate_key", wire.parse_header, data)
    first = next(iter(with_change_get(valid_header(), path)))
    header = valid_header()
    target = with_change_get(header, path)
    target["DUP"] = target[first]
    data = encode_json(header).replace(b'"DUP":', b'"' + first.encode() + b'":')
    expect("bad_header", "duplicate_key", wire.parse_header, data)


@pytest.mark.parametrize("size", [0, 1, 16385])
def test_parse_header_bounds_its_input(size):
    expect("bad_header", "header_size", wire.parse_header, b" " * size)


def test_header_of_exactly_16384_bytes_parses():
    data = encode_json(valid_header())
    padded = data[:-1] + b" " * (16384 - len(data)) + b"}"
    assert len(padded) == 16384
    batch = wire.parse_batch(raw(padded, [OK_RECORD]))
    assert batch.header.model_dump() == valid_header()
    assert batch.header_json == padded


def test_whitespace_and_key_order_do_not_matter():
    text = json.dumps(valid_header(), indent=2, sort_keys=True, ensure_ascii=True).encode()
    assert wire.parse_header(text).model_dump() == valid_header()


def test_container_errors_win_over_header_errors():
    expect("bad_record", "flags", wire.parse_batch, raw(b"[]", [(1, 0x46, 0, 0, b"")]))
    expect("bad_container", "record_truncated", wire.parse_batch, raw(b"[]", count=1))


def test_header_model_is_frozen():
    parsed = wire.parse_header(encode_json(valid_header()))
    with pytest.raises(ValidationError):
        parsed.v = 2
    with pytest.raises(ValidationError):
        parsed.session.final = False


# --- Errors never echo input -----------------------------------------------------------------------

MARK = "QQ7MARKQQ"
MARKB = MARK.encode()


def _echo_cases():
    big = MARK * 8
    yield raw(MARKB + b"{}")                                                     # not JSON
    yield raw(encode_json({**valid_header(), MARK: MARK}))                       # unknown key
    yield raw(encode_json(with_change(("phone", "app"), big)))                   # string too long
    yield raw(encode_json(with_change(("phone", "tz"), big)))                    # zone name too long
    yield raw(encode_json(with_change(("tz_log", 0, "tz"), [MARK])))             # zone name not a string
    yield raw(encode_json(with_change(("batch_id",), MARK)))                     # not a UUID
    yield raw(encode_json(with_change(("ring", "serial"), MARK + "-")))          # bad serial
    yield raw(encode_json(with_change(("session", "seq"), 77777777777777777)))   # out of range
    yield raw(b'{"' + MARKB + b'":1,"' + MARKB + b'":2}')                         # duplicate key
    yield raw(b'{"v":"' + MARKB + b'\xff"}')                                     # not UTF-8
    yield raw(b"{}", [(1, 0x46, 0, 0x00, MARKB)])                                # bad flags
    yield raw(b"{}", [(1, 0x46, 0x77, 0x01, MARKB)])                              # bad ctl
    yield raw(b"{}", [(1, 0x46, 0, 0x01, MARKB)], trailing=MARKB)                 # trailing bytes
    yield raw(b"{}", [(1, 0x46, 0, 0x01, MARKB * 4)])[:-3]                        # truncated
    yield MARKB + raw()[4:]                                                      # magic
    yield raw(MARKB, header_len=16384)                                           # header truncated


@pytest.mark.parametrize("data", list(_echo_cases()))
def test_no_error_contains_input(data):
    with pytest.raises(WireError) as info:
        wire.parse_batch(data)
    error = info.value
    assert error.__cause__ is None and error.__context__ is None
    assert error.args == (MESSAGES[error.code],)
    text = "".join(traceback.format_exception(error)) + repr(error) + error.reason + error.code
    assert MARK not in text
    assert "77777777777777777" not in text
    assert "QQ7M" not in text


def test_error_codes_and_reasons_are_a_closed_set():
    assert set(wire._REASONS.values()) == set(MESSAGES)
    with pytest.raises(ValueError):
        WireError("bad_record", "magic")
    with pytest.raises(ValueError):
        WireError("bad_thing", "magic")
    with pytest.raises(ValueError):
        WireError("bad_thing")
    with pytest.raises(ValueError):
        WireError("bad_header", "record")
    error = pickle.loads(pickle.dumps(WireError("bad_record", "tag")))
    assert (error.code, error.reason, str(error)) == ("bad_record", "tag", MESSAGES["bad_record"])


@pytest.mark.parametrize("code, reason", [("bad_container", "container"), ("bad_header", "header"),
                                          ("bad_record", "record")])
def test_wire_error_can_be_made_from_its_code_alone(code, reason):
    error = WireError(code)
    assert (error.code, error.reason, error.args) == (code, reason, (MESSAGES[code],))
    copied = pickle.loads(pickle.dumps(error))
    assert (copied.code, copied.reason) == (code, reason)


# --- Property tests --------------------------------------------------------------------------------

def random_record(rng):
    flags = rng.choice((0x01, 0x03))
    return WireRecord(
        ring_ms=rng.choice((0, 1, 2 ** 53 - 1, rng.randrange(2 ** 53), rng.randrange(2 ** 32))),
        tag=rng.randint(0x41, 0xFF),
        ctl=rng.randint(0, 0xFF) if flags == 0x03 else 0,
        flags=flags,
        body=rng.randbytes(rng.choice((0, 1, 6, 14, 255, rng.randint(0, 255)))),
    )


def random_records(rng):
    return [random_record(rng) for _ in range(rng.choice((0, 1, 2, rng.randint(0, 40), rng.randint(0, 400))))]


SAMPLE_CHARS = "aZ09 -_./\"\\\x00\x1f\x7f\u00e9\u00df\u00f8\u03a9\u0436\u05d0\u4e2d\u6587\U0001f600\u2028\ufeff"


def random_text(rng, high=64):
    return "".join(rng.choice(SAMPLE_CHARS) for _ in range(rng.choice((0, 1, high, rng.randint(0, high)))))


def random_uuid4(rng):
    value = "%032x" % rng.getrandbits(128)
    value = value[:12] + "4" + value[13:16] + rng.choice("89ab") + value[17:]
    return "-".join((value[:8], value[8:12], value[12:16], value[16:20], value[20:]))


def random_int(rng, low, high):
    return rng.choice((low, high, rng.randint(low, high)))


def random_header(rng):
    zones = ["UTC", "Europe/Lisbon", "America/New_York", "Asia/Kolkata", "Pacific/Chatham", "Etc/GMT-14"]
    final = rng.random() < 0.5

    def maybe(value):
        return None if rng.random() < 0.3 else value

    def ms():
        return random_int(rng, 0, 2 ** 53 - 1)

    def offset():
        return random_int(rng, -50400, 50400)

    return {
        "v": 1,
        "batch_id": random_uuid4(rng),
        "ring": {"serial": "".join(rng.choice("ABCXYZabc0189") for _ in range(rng.randint(1, 32))),
                 "hardware_id": maybe(random_text(rng)), "firmware": maybe(random_text(rng)),
                 "bootloader": maybe(random_text(rng)), "api": maybe(random_text(rng))},
        "session": {"id": random_uuid4(rng), "seq": ms(), "final": final, "cursor_start_ms": ms(),
                    "cursor_end_ms": ms(), "captured_at_ms": ms()},
        "phone": {"time_ms": ms(), "tz": rng.choice(zones), "utc_offset_s": offset(),
                  "app": random_text(rng), "os": random_text(rng), "model": random_text(rng)},
        "battery": maybe({"percent": random_int(rng, 0, 100), "charging_progress": random_int(rng, 0, 255),
                          "charging_recommended": random_int(rng, 0, 255), "at_ms": ms()}),
        "clock_set": maybe({"unix_s": ms(), "tz_byte": random_int(rng, 0, 255), "at_ms": ms()}),
        "anchor": maybe({"ring_ms": ms(), "unix_ms": ms()}) if final else None,
        "tz_log": [{"at_ms": ms(), "tz": rng.choice(zones), "utc_offset_s": offset()}
                   for _ in range(rng.choice((0, 1, 64, rng.randint(0, 64))))],
    }


def dump_randomly(rng, header):
    return json.dumps(header, ensure_ascii=rng.random() < 0.5, sort_keys=rng.random() < 0.5,
                      indent=rng.choice((None, None, 0, 2)),
                      separators=rng.choice(((",", ":"), (", ", ": "), None))).encode("utf-8")


@pytest.mark.parametrize("seed", range(300))
def test_container_round_trip_with_opaque_headers(seed):
    rng = random.Random(seed)
    header = rng.randbytes(rng.choice((2, 3, rng.randint(2, 600), 16384)))
    records = random_records(rng)
    data = wire.encode_batch(header, records)
    assert wire.parse_container(data) == (header, records)
    assert data == raw(header, [(r.ring_ms, r.tag, r.ctl, r.flags, r.body) for r in records])


@pytest.mark.parametrize("seed", range(300))
def test_batch_round_trip_with_valid_headers(seed):
    rng = random.Random(10_000 + seed)
    header = random_header(rng)
    header_json = dump_randomly(rng, header)
    if len(header_json) > 16384:
        header["tz_log"] = header["tz_log"][:8]
        header_json = dump_randomly(rng, header)
    records = random_records(rng)
    batch = wire.parse_batch(wire.encode_batch(header_json, records))
    assert batch.header_json == header_json
    assert batch.records == records
    assert batch.header.model_dump() == header


def mutate(rng, data):
    data = bytearray(data)
    for _ in range(rng.choice((1, 1, 2, 5))):
        kind = rng.randrange(6)
        at = rng.randrange(len(data) + 1)
        if kind == 0 and data:
            data[min(at, len(data) - 1)] ^= 1 << rng.randrange(8)
        elif kind == 1:
            data[at:at] = bytes([rng.randrange(256)])
        elif kind == 2:
            del data[at:at + rng.randint(1, 16)]
        elif kind == 3:
            del data[at:]
        elif kind == 4:
            data[at:at] = data[rng.randrange(len(data) + 1):][:rng.randint(1, 32)]
        elif data:
            data[min(at, len(data) - 1)] = rng.choice((0x00, 0xFF, 0x40, 0x41, 0x7F, 0x80))
    return bytes(data)


@pytest.mark.parametrize("seed", range(20))
def test_damaged_bodies_raise_only_wire_errors_and_accepted_bodies_are_canonical(seed):
    rng = random.Random(20_000 + seed)
    base = [GOLDEN, wire.encode_batch(encode_json(valid_header()), random_records(rng))]
    for _ in range(300):
        data = mutate(rng, rng.choice(base)) if rng.random() < 0.9 else rng.randbytes(rng.randint(0, 64))
        try:
            header_json, records = wire.parse_container(data)
        except WireError:
            continue
        assert wire.encode_batch(header_json, records) == data
        try:
            batch = wire.parse_batch(data)
        except WireError as error:
            assert error.code == "bad_header"
        else:
            assert batch.records == records and batch.header_json == header_json


@pytest.mark.parametrize("seed", range(10))
def test_damaged_headers_raise_only_wire_errors(seed):
    rng = random.Random(30_000 + seed)
    base = encode_json(valid_header())
    for _ in range(300):
        data = mutate(rng, base)
        if not 2 <= len(data) <= 16384:
            continue
        try:
            parsed = wire.parse_header(data)
        except WireError as error:
            assert error.code == "bad_header"
        else:
            assert isinstance(parsed, BatchHeader)


# --- Bounded work on hostile input -----------------------------------------------------------------

@pytest.mark.parametrize("data, reason", [
    (b"ORB1" + U32.pack(0xFFFFFFFF), "header_len"),
    (b"ORB1" + U32.pack(16384) + b"{}", "header_truncated"),
    (raw(count=0xFFFFFFFF), "record_count"),
    (raw(count=8192), "record_truncated"),
    (raw(b"{}", [(1, 0x46, 0, 1, b"")], count=8192), "record_truncated"),
    (raw(b"{}", [(i, 0x46, 0, 1, b"") for i in range(8191)], count=8192), "record_truncated"),
])
def test_claimed_lengths_and_counts_are_not_allocated(data, reason):
    tracemalloc.start()
    try:
        tracemalloc.reset_peak()
        with pytest.raises(WireError) as info:
            wire.parse_container(data)
        _, peak = tracemalloc.get_traced_memory()
    finally:
        tracemalloc.stop()
    assert info.value.reason == reason
    assert peak < 64 * 1024


# --- Purity ----------------------------------------------------------------------------------------

def test_module_imports_only_the_standard_library_and_pydantic():
    tree = ast.parse(Path(wire.__file__).read_text())
    names = set()
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            names.update(alias.name.split(".")[0] for alias in node.names)
        elif isinstance(node, ast.ImportFrom):
            assert node.level == 0
            names.add(node.module.split(".")[0])
    assert names - set(sys.stdlib_module_names) == {"pydantic"}
