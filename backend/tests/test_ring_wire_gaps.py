"""
Gaps in the tests of the ORB1 header (backend/src/ring/wire.py, amendment 1 A2 and amendment 2 B-E2):
a zone file named posixrules in a sub-directory of the zone path is a host alias, not a zone; and a lone
surrogate in a zone field rejects the header, wherever it is.
"""
import json
import typing
from pathlib import Path

import pytest
from pydantic import AfterValidator

from backend.src.ring import wire
from backend.src.ring.wire import WireRecord

from test_ring_wire import OK_RECORD, ZONE_PROBE, encode_json, expect, run_python, valid_header


def _tzif() -> bytes:
    """A real TZif file: from the tzdata package, else the system's zone database."""
    try:
        import tzdata

        return (Path(tzdata.__file__).parent / "zoneinfo" / "Europe" / "Lisbon").read_bytes()
    except ImportError:
        system = Path("/usr/share/zoneinfo/Europe/Lisbon")
        if not system.is_file():
            pytest.skip("neither tzdata nor a system zone database holds Europe/Lisbon")
        return system.read_bytes()


NESTED_ALIASES = ["build/etc/posixrules", "Europe/posixrules", "build/etc/localtime"]


def test_a_nested_posixrules_is_listed_by_zoneinfo_but_is_not_a_known_zone(tmp_path):
    """
    CPython's available_timezones() drops a top-level "posixrules" itself, so only a nested one (Anaconda's
    zone path holds build/etc/...) shows that wire.py filters it: its last path component is posixrules.
    """
    tzif = _tzif()
    for name in NESTED_ALIASES + ["posixrules", "Europe/Lisbon"]:
        (tmp_path / name).parent.mkdir(parents=True, exist_ok=True)
        (tmp_path / name).write_bytes(tzif)
    names = NESTED_ALIASES + ["posixrules", "Europe/Lisbon"]
    result = run_python(ZONE_PROBE, json.dumps(valid_header()), *names, PYTHONTZPATH=str(tmp_path))
    assert result.returncode == 0, result.stderr
    report = json.loads(result.stdout)
    # zoneinfo lists every nested alias (so the filter is what keeps them out) but not the top-level one.
    assert report["listed"] == sorted(NESTED_ALIASES + ["Europe/Lisbon"])
    # A header naming any of them parses (amendment 2 B-I1); known_zone is false for every alias.
    assert report["results"] == {**{name: ["accepted", True, False] for name in NESTED_ALIASES + ["posixrules"]},
                                 "Europe/Lisbon": ["accepted", True, True]}


def _with_zone_text(where: str, escaped: bytes) -> bytes:
    """A valid header whose zone field `where` holds `escaped` (raw JSON string content), tz_log of three."""
    header = valid_header()
    entry = header["tz_log"][0]
    header["tz_log"] = [dict(entry), dict(entry, at_ms=entry["at_ms"] + 1), dict(entry, at_ms=entry["at_ms"] + 2)]
    if where == "phone":
        header["phone"]["tz"] = "MARK"
    else:
        header["tz_log"][int(where)]["tz"] = "MARK"
    data = encode_json(header)
    assert data.count(b"MARK") == 1
    return data.replace(b"MARK", escaped)


LONE = [b"\\ud800", b"\\udfff", b"\\udc00", b"Europe/\\udc00Lisbon", b"Europe/Lisbon\\ud83d", b"\\ude00\\ud83d",
        b"\\ud83d\\ud83d\\ude00"]


@pytest.mark.parametrize("where", ["phone", "0", "1", "2"])
@pytest.mark.parametrize("escaped", LONE)
def test_a_lone_surrogate_in_any_zone_field_rejects_the_header(where, escaped):
    """Amendment 1 A2: a string that holds a lone surrogate is rejected (400 bad_header)."""
    data = _with_zone_text(where, escaped)
    expect("bad_header", "schema", wire.parse_header, data)
    expect("bad_header", "schema", wire.parse_batch, wire.encode_batch(data, [WireRecord(*OK_RECORD)]))


def test_the_header_text_type_keeps_its_own_utf8_check():
    """
    Structural, on purpose: pydantic-core rejects a lone surrogate today only as a side effect of max_length
    (see test_text_check_itself_rejects_lone_surrogates), before any AfterValidator runs, so no header can
    show whether wire.py's own check is in place. It must be, for every string field and so for zone names.
    """
    checks = [m.func for m in typing.get_args(wire.Text)[1:] if isinstance(m, AfterValidator)]
    assert checks == [wire._utf8_text]
    assert wire.ZoneName is wire.Text


@pytest.mark.parametrize("where", ["phone", "0", "1", "2"])
def test_a_surrogate_pair_in_a_zone_field_is_one_character_and_is_accepted(where):
    """The control: the escaped pair is a valid character, so the same header with it parses."""
    data = _with_zone_text(where, b"Mars/\\ud83d\\ude00")
    header = wire.parse_header(data)
    zones = [header.phone.tz] + [e.tz for e in header.tz_log]
    assert zones.count("Mars/\U0001f600") == 1
    batch = wire.parse_batch(wire.encode_batch(data, [WireRecord(*OK_RECORD)]))
    assert batch.header == header and batch.header_json == data
