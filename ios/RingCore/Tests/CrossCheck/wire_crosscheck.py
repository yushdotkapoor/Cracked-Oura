"""
Cross-check: ORB1 bodies encoded by RingCore (Swift) against the server's parser,
backend/src/ring/wire.py.

Run by CodecWireCrossCheckTests as

    <python> -I -B wire_crosscheck.py <directory of wire.py> <directory of batches>

The batch directory holds <name>.orb files and manifest.json, which says for each name
what the parser must find. For every accepted body it checks that:

- wire.parse_batch (or wire.parse_container for "container_only") accepts it;
- the records are exactly the ones Swift wrote (ring_ms, tag, ctl, flags, body);
- the header bytes are the canonical form: json.dumps(sort_keys=True,
  separators=(",", ":"), ensure_ascii=False) of the parsed value gives the same bytes
  (amendment 1 A2-2);
- wire.encode_batch of the parsed header bytes and records gives back the body byte
  for byte;
- the parsed header equals the expected values and the SHA-256 values match, where
  the manifest gives them.

A body marked "reject" must raise WireError with that code, so the check cannot pass
vacuously. It reads only and writes nothing (run it with -B so that no bytecode is
written next to wire.py).
"""

import hashlib
import json
import sys
from pathlib import Path


def fail(name: str, message: str) -> None:
    print(f"FAIL {name}: {message}")
    sys.exit(1)


def canonical(header_json: bytes) -> bytes:
    value = json.loads(header_json.decode("utf-8"))
    text = json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False)
    return text.encode("utf-8")


def check_rejected(wire, name: str, data: bytes, code: str) -> None:
    try:
        wire.parse_batch(data)
    except wire.WireError as error:
        if error.code != code:
            fail(name, f"rejected with {error.code}, expected {code}")
    else:
        fail(name, "accepted, expected a rejection")


def check_accepted(wire, name: str, data: bytes, expect: dict) -> None:
    container_only = expect.get("container_only", False)
    header = None
    try:
        if container_only:
            header_json, records = wire.parse_container(data)
        else:
            batch = wire.parse_batch(data)
            header_json, records, header = (
                batch.header_json,
                batch.records,
                batch.header,
            )
    except wire.WireError as error:
        fail(name, f"refused by the server parser: {error.code} ({error.reason})")

    got = [
        {
            "ring_ms": r.ring_ms,
            "tag": r.tag,
            "ctl": r.ctl,
            "flags": r.flags,
            "body": r.body.hex(),
        }
        for r in records
    ]
    if got != expect["records"]:
        fail(name, "records differ")
    if not container_only and canonical(header_json) != header_json:
        fail(name, "header is not in the canonical form")
    if wire.encode_batch(header_json, records) != data:
        fail(name, "wire.encode_batch does not give back the same bytes")
    if "header" in expect:
        values = header.model_dump(mode="json")
        if values != expect["header"]:
            fail(name, f"header values differ: {values}")
    if "sha256" in expect and hashlib.sha256(data).hexdigest() != expect["sha256"]:
        fail(name, "body SHA-256 differs")
    if "header_sha256" in expect:
        if hashlib.sha256(header_json).hexdigest() != expect["header_sha256"]:
            fail(name, "header SHA-256 differs")


def main() -> None:
    wire_dir, batch_dir = Path(sys.argv[1]), Path(sys.argv[2])
    sys.path.insert(0, str(wire_dir))
    import wire  # the server's module, from its own directory

    manifest = json.loads((batch_dir / "manifest.json").read_text(encoding="utf-8"))
    for name in sorted(manifest):
        expect = manifest[name]
        data = (batch_dir / f"{name}.orb").read_bytes()
        if "reject" in expect:
            check_rejected(wire, name, data, expect["reject"])
        else:
            check_accepted(wire, name, data, expect)
    print(f"OK {len(manifest)} bodies")


if __name__ == "__main__":
    main()
