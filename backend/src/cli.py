"""
Administer browser/phone access to Cracked Oura.

Run from the repository root (stop or keep the server running, either works):
    python -m backend.src.cli set-password      Set or reset the password; signs out every session
    python -m backend.src.cli revoke-sessions   Sign out every browser/phone session
    python -m backend.src.cli status            Show whether a password is set and how many sessions are active

Ring upload (design B1, C and A5):
    python -m backend.src.cli ring init-role live|scratch      Write the data directory's role, once
    python -m backend.src.cli ring add-device <name> [--cert-sha1 HEX]
                              [--bundle-out FILE --p12 FILE --ca FILE --url URL]
                                                         Make a device token (and a pairing bundle)
    python -m backend.src.cli ring list-devices                List the device tokens
    python -m backend.src.cli ring revoke-device <name>        Revoke a device token (exit 3: no such device)
    python -m backend.src.cli ring show-key <serial>           Print the ring's keys, after a typed confirmation
    python -m backend.src.cli ring set-key <serial> [--replace] Store a ring key typed at a no-echo prompt
    python -m backend.src.cli ring confirm-key <serial>        Re-enter the key from the offline copy

Set CRACKED_OURA_DATA_DIR to manage a data directory other than the default one.
"""
import argparse
import base64
import binascii
import contextlib
import getpass
import hmac
import ipaddress
import json
import os
import re
import sys
from pathlib import Path
from typing import Optional

from backend.src.api import auth
from backend.src.ring import devices as ring_devices
from backend.src.ring import keys as ring_keys
from backend.src.ring import role as ring_role


def _read_new_password(from_stdin: bool) -> str:
    if from_stdin:
        return sys.stdin.readline().rstrip("\r\n")
    password = getpass.getpass("New password: ")
    confirm = getpass.getpass("Confirm new password: ")
    if password != confirm:
        raise ValueError("Passwords do not match.")
    return password


def _cmd_set_password(args: argparse.Namespace) -> int:
    try:
        password = _read_new_password(args.stdin)
        auth.set_password(password)
    except ValueError as e:
        print(f"Error: {e}", file=sys.stderr)
        return 1
    print("Password set. All existing browser/phone sessions have been signed out.")
    return 0


def _cmd_revoke_sessions(_args: argparse.Namespace) -> int:
    count = auth.revoke_all_sessions()
    print(f"Signed out {count} session{'s' if count != 1 else ''}.")
    return 0


def _cmd_status(_args: argparse.Namespace) -> int:
    info = auth.auth_summary()
    print(f"Data directory:   {info['data_dir']}")
    if not info["password_set"]:
        print("Password:         not set (browser/phone access is disabled)")
        if info["setup_code_file"]:
            print(f"Setup code file:  {info['setup_code_file']}")
        print("Run `python -m backend.src.cli set-password` to enable it.")
    elif not info["password_readable"]:
        print(f"Password:         UNREADABLE ({info['auth_file']} is damaged); run set-password to reset it")
    else:
        updated = info["password_updated_at"] or "unknown"
        params = info["scrypt_params"] or {}
        print(f"Password:         set (last changed {updated}; "
              f"scrypt n={params.get('n')} r={params.get('r')} p={params.get('p')})")
    print(f"Active sessions:  {info['active_sessions']}")
    return 0


# --- Ring upload: role, device tokens, ring keys (design B1, B2, C, A5; WP2k) -------------------
#
# Exit codes: 0 done; 1 refused or failed (the message says why, on stderr); 3 `revoke-device` found no
# device of that name; 130 cancelled at a prompt. A ring key is printed by `show-key` only, after the
# owner typed the serial; it is read at no-echo prompts only, and no message ever contains it. No
# file lock is held while a prompt waits for the owner: the commands ask first and write afterwards.

EXIT_NO_SUCH_DEVICE = 3

_NOT_A_KEY = ("That is not a ring key: a key is 32 hex characters (groups separated by spaces or '-' are "
              "accepted).")
_TYPED_KEY_RE = re.compile(r"[0-9a-f]{32}")
_PEM_CERT_RE = re.compile(r"-----BEGIN CERTIFICATE-----([A-Za-z0-9+/=\s]+)-----END CERTIFICATE-----")
_BUNDLE_INPUT_LIMIT = 1024 * 1024
_CA_FORM = "--ca is the CA certificate in PEM form (ca.crt): exactly one CERTIFICATE block and nothing else."
_HOST_LABEL_RE = re.compile(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?")
_PORT_RE = re.compile(r"[1-9][0-9]{0,4}")
_URL_FORM = "--url is the address the app connects to, https://host:port, with no path, query or user name."


def _data_dir() -> Path:
    """
    The data directory of the database. Imported late: loading `database` creates oura_database.db, which
    must not happen for `-h`, an argument error, the older commands, or before the root check.
    """
    from backend.src import database

    return Path(database.BASE_DIR)


def _error(message: str) -> int:
    print(f"Error: {message}", file=sys.stderr)
    return 1


def _refuse_root(command: str) -> bool:
    """True, after saying so, when running as root: files in the data directory must never become root-owned."""
    geteuid = getattr(os, "geteuid", None)
    if geteuid is not None and geteuid() == 0:
        _error(f"`ring {command}` does not run as root, so that no file in the data directory becomes "
               "root-owned. Run it as the user the service runs as.")
        return True
    return False


def _ask(prompt: str) -> str:
    """A line the owner types, echoed (a confirmation; never a key). The prompt goes to stderr."""
    sys.stderr.write(prompt)
    sys.stderr.flush()
    line = sys.stdin.readline()
    if not line:
        raise EOFError
    return line.rstrip("\r\n")


def _on_a_terminal() -> bool:
    """True when stdin and stdout are both terminals."""
    for stream in (sys.stdin, sys.stdout):
        try:
            if stream is None or not stream.isatty():
                return False
        except (AttributeError, ValueError, OSError):  # no isatty, or a closed stream
            return False
    return True


def _ask_key(prompt: str) -> str:
    """A key the owner types at a no-echo prompt."""
    return getpass.getpass(prompt)


def _parse_typed_key(text: str) -> Optional[bytes]:
    """
    The 16 bytes of a key typed as 32 hex characters in either case, whole or in groups separated by
    spaces or '-' (the wizard shows eight groups of four). None for anything else.
    """
    compact = "".join(text.split()).replace("-", "")
    if not compact.isascii():
        return None
    compact = compact.lower()
    if not _TYPED_KEY_RE.fullmatch(compact):
        return None
    return bytes.fromhex(compact)


def _grouped(key_hex: str) -> str:
    return " ".join(key_hex[i:i + 4] for i in range(0, len(key_hex), 4))


def _cmd_ring_init_role(args: argparse.Namespace) -> int:
    if _refuse_root("init-role"):
        return 1
    try:
        ring_role.write_role(args.role)
    except ring_role.RoleError as e:
        return _error(str(e))
    except OSError as e:
        return _error(f"The role marker could not be written ({e.__class__.__name__}).")
    print(f"The data directory {_data_dir()} has the role {args.role}.")
    return 0


class _BundleError(Exception):
    """A bundle input is unusable; the message names the option and holds no file content."""


def _read_bundle_input(path: str, option: str) -> bytes:
    try:
        with open(path, "rb") as f:
            data = f.read(_BUNDLE_INPUT_LIMIT + 1)
    except OSError as e:
        raise _BundleError(f"{option} {path} cannot be read ({e.__class__.__name__}).") from None
    if not data or len(data) > _BUNDLE_INPUT_LIMIT:
        raise _BundleError(f"{option} {path} is empty or larger than {_BUNDLE_INPUT_LIMIT} bytes.")
    return data


def _ca_der(pem: bytes) -> bytes:
    """The DER bytes of a PEM file that holds one certificate and nothing else (never a key)."""
    try:
        text = pem.decode("ascii")
    except UnicodeDecodeError:
        raise _BundleError(_CA_FORM) from None
    match = _PEM_CERT_RE.fullmatch(text.strip())
    if match is None:
        raise _BundleError(_CA_FORM)
    try:
        der = base64.b64decode("".join(match.group(1).split()), validate=True)
    except (binascii.Error, ValueError):
        raise _BundleError(_CA_FORM) from None
    if not der.startswith(b"\x30"):
        raise _BundleError(_CA_FORM)
    return der


def _host_ok(host: str) -> bool:
    """A DNS name (labels of letters, digits and inner '-'), a dotted IPv4 address, nothing else."""
    if host and all(c.isdigit() or c == "." for c in host):
        try:
            ipaddress.IPv4Address(host)  # refuses leading zeros and values over 255
        except ValueError:
            return False
        return True
    return 0 < len(host) <= 253 and all(_HOST_LABEL_RE.fullmatch(label) for label in host.split("."))


def _ipv6_ok(host: str) -> bool:
    """An IPv6 address without a zone id (which means nothing to the phone)."""
    if "%" in host:
        return False
    try:
        ipaddress.IPv6Address(host)
    except ValueError:
        return False
    return True


def _base_url(url: str) -> str:
    """
    `https://host[:port]` from --url, a trailing '/' dropped; _BundleError for anything else. The host is
    a DNS name, an IPv4 address, or an IPv6 address in brackets; after a ':' comes a port from 1 to
    65535 without leading zeros. No user name, path, query or fragment.
    """
    if not url.isascii() or not url.isprintable():
        raise _BundleError(_URL_FORM)
    scheme, sep, rest = url.partition("://")
    if sep != "://" or scheme.lower() != "https":
        raise _BundleError(_URL_FORM)
    if rest.endswith("/"):
        rest = rest[:-1]
    if not rest or any(c in rest for c in "/?#@\\ "):
        raise _BundleError(_URL_FORM)
    if rest.startswith("["):
        host, bracket, port_part = rest[1:].partition("]")
        ok = bool(bracket) and _ipv6_ok(host)
    else:
        host, colon, port = rest.partition(":")
        port_part = colon + port
        ok = _host_ok(host)
    if not ok:
        raise _BundleError(_URL_FORM)
    if port_part and not (port_part[0] == ":" and _PORT_RE.fullmatch(port_part[1:]) and int(port_part[1:]) <= 65535):
        raise _BundleError(_URL_FORM)
    return "https://" + rest


def _bundle_inputs(args: argparse.Namespace) -> tuple:
    """(base_url, p12 bytes, CA DER bytes, output path), all checked before any device is made."""
    base_url = _base_url(args.url)
    p12 = _read_bundle_input(args.p12, "--p12")
    if not p12.startswith(b"\x30"):
        raise _BundleError("--p12 is not a PKCS#12 file in DER form (the .p12 that `openssl pkcs12 -export` writes).")
    ca_der = _ca_der(_read_bundle_input(args.ca, "--ca"))
    out = Path(args.bundle_out)
    if os.path.lexists(out):
        raise _BundleError(f"{out} already exists; a bundle is never written over a file.")
    if not out.parent.is_dir():
        raise _BundleError(f"The directory of {out} does not exist.")
    return base_url, p12, ca_der, out


def _write_new_private_file(path: Path, text: str) -> None:
    """Creates `path` with mode 0600 (never over an existing file or a symlink), writes `text`, fsyncs."""
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0), 0o600)
    try:
        if hasattr(os, "fchmod"):
            os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            fd = -1  # the file object owns it now
            f.write(text)
            f.flush()
            os.fsync(f.fileno())
    except BaseException:
        if fd != -1:
            os.close(fd)
        with contextlib.suppress(OSError):
            os.unlink(path)
        raise


def _cmd_ring_add_device(args: argparse.Namespace) -> int:
    if _refuse_root("add-device"):
        return 1
    bundle_options = (args.bundle_out, args.p12, args.ca, args.url)
    if any(o is not None for o in bundle_options) and not all(o is not None for o in bundle_options):
        return _error("--bundle-out, --p12, --ca and --url go together: give all four or none.")
    inputs = None
    if args.bundle_out is not None:
        try:
            inputs = _bundle_inputs(args)
        except _BundleError as e:
            return _error(str(e))
    try:
        device_id, token = ring_devices.create_device(args.name, cert_sha1=args.cert_sha1)
    except ring_devices.DeviceError as e:
        return _error(f"{e} No device was added.")
    except OSError as e:
        return _error(f"{ring_devices.FILE_NAME} could not be written ({e.__class__.__name__}); no device was added.")

    if inputs is None:
        print(f"Device {args.name} added (id {device_id}). Its token, shown this once and stored nowhere in clear:")
        print(token)
        return 0

    base_url, p12, ca_der, out = inputs
    bundle = {
        "v": 1,
        "name": args.name,
        "base_url": base_url,
        "ca_der_b64": base64.b64encode(ca_der).decode("ascii"),
        "p12_b64": base64.b64encode(p12).decode("ascii"),
        "token": token,
    }
    try:
        _write_new_private_file(out, json.dumps(bundle) + "\n")
    except OSError as e:
        # The token exists nowhere else in clear: revoke it rather than leave a live credential nobody holds.
        try:
            ring_devices.revoke_device(args.name)
            after = f"The new device {args.name} was revoked; run add-device again with another name."
        except (ring_devices.DeviceError, OSError):
            after = f"Revoke the new device with `ring revoke-device {args.name}`."
        return _error(f"The bundle could not be written to {out} ({e.__class__.__name__}). {after}")
    print(f"Device {args.name} added (id {device_id}).")
    print(f"Bundle written to {out} (mode 0600). It holds the device token, which is not shown here; "
          "delete the bundle once the phone has imported it.")
    return 0


def _cmd_ring_list_devices(_args: argparse.Namespace) -> int:
    try:
        listed = ring_devices.list_devices()
    except ring_devices.DeviceFileError as e:
        return _error(str(e))
    if not listed:
        print("No device tokens.")
        return 0
    rows = [("NAME", "ID", "STATE", "CREATED", "FIRST USED", "CERT SHA-1")]
    for d in listed:
        rows.append((
            d["name"], d["id"], f"revoked {d['revoked_at']}" if d["revoked"] else "active",
            d["created_at"], d["first_used_at"] or "never", d["cert_sha1"] or "-",
        ))
    widths = [max(len(row[i]) for row in rows) for i in range(len(rows[0]))]
    for row in rows:
        print("  ".join(cell.ljust(width) for cell, width in zip(row, widths)).rstrip())
    return 0


def _cmd_ring_revoke_device(args: argparse.Namespace) -> int:
    if _refuse_root("revoke-device"):
        return 1
    try:
        revoked = ring_devices.revoke_device(args.name)
    except ring_devices.DeviceError as e:
        return _error(str(e))
    except OSError as e:
        return _error(f"{ring_devices.FILE_NAME} could not be written ({e.__class__.__name__}).")
    if not revoked:
        print(f"No device is named {args.name!r}.", file=sys.stderr)
        return EXIT_NO_SUCH_DEVICE
    print(f"Device {args.name} is revoked: its token is no longer accepted.")
    return 0


def _key_summary_or_error(serial: str):
    """(summary, None), or (None, exit code) after printing why."""
    try:
        return ring_keys.summary(serial), None
    except ring_keys.KeyStoreError as e:
        return None, _error(str(e))


def _cmd_ring_show_key(args: argparse.Namespace) -> int:
    if _refuse_root("show-key"):
        return 1
    if not _on_a_terminal():
        return _error("`ring show-key` runs only in a terminal: its confirmation must be typed there and the "
                      "keys are printed only there. Run it with neither its input nor its output redirected "
                      "or piped.")
    serial = args.serial
    summary, failed = _key_summary_or_error(serial)
    if summary is None:
        return failed
    if not summary.escrowed:
        return _error(f"No key is stored for ring {serial}.")
    print(f"This prints every key held for ring {serial} in clear. A ring key together with a phone bonded "
          "to the ring controls it, factory reset included. Show it only where nobody else can see the "
          "screen, and never paste it where it is synced or logged.", file=sys.stderr)
    if _ask(f"Type the serial {serial} to show its keys: ").strip() != serial:
        return _error("Not confirmed; nothing was shown.")
    try:
        listed = ring_keys.all_keys(serial)
    except ring_keys.KeyStoreError as e:
        return _error(str(e))
    if not listed:
        return _error(f"No key is stored for ring {serial}.")
    print(f"Ring {serial}: {len(listed)} key{'s' if len(listed) != 1 else ''}, the current one first.")
    for entry in listed:
        print()
        print(f"{'current key' if entry['current'] else 'previous key':14}{_grouped(entry['key_hex'])}")
        print(f"  fingerprint {entry['fingerprint']}")
        if entry["current"]:
            source = ("from the command line" if entry["device_id"] == ring_keys.CLI_DEVICE_ID
                      else f"by device {entry['device_id']}")
            print(f"  set         {entry['set_at']} {source}")
            print(f"  verified    {entry['verified_at'] or 'no (the ring has not accepted it yet)'}")
            confirmed = entry["offline_copy_confirmed_at"]
            print(f"  offline     {'copy confirmed ' + confirmed if confirmed else 'copy not confirmed'}")
        else:
            print(f"  set         {entry['set_at']}")
            print(f"  replaced    {entry['replaced_at']}")
    return 0


def _cmd_ring_set_key(args: argparse.Namespace) -> int:
    if _refuse_root("set-key"):
        return 1
    serial = args.serial
    current, failed = _key_summary_or_error(serial)
    if current is None:
        return failed
    if current.escrowed and not args.replace:
        return _error(f"A key is already stored for ring {serial} (fingerprint {current.fingerprint}). Only "
                      "--replace replaces it, and the old key is then kept as a previous key.")
    key = _parse_typed_key(_ask_key(f"Key for ring {serial} (32 hex characters; not shown as you type): "))
    if key is None:
        return _error(f"{_NOT_A_KEY} Nothing was stored.")
    again = _parse_typed_key(_ask_key("The same key again: "))
    if again is None or not hmac.compare_digest(again, key):
        return _error("The two entries differ; nothing was stored.")
    replaced = None
    try:
        if args.replace:
            replaced = ring_keys.replace(serial, key)
        else:
            ring_keys.escrow(serial, key, ring_keys.CLI_DEVICE_ID)
    except ring_keys.KeyExists:
        return _error(f"A different key was stored for ring {serial} in the meantime; nothing was changed. "
                      "Only --replace replaces it.")
    except ring_keys.KeyStoreError as e:
        return _error(str(e))
    except OSError as e:
        return _error(f"{ring_keys.FILE_NAME} could not be written ({e.__class__.__name__}); nothing was stored.")
    print(f"The key with fingerprint {ring_keys.fingerprint(key)} is stored for ring {serial} "
          f"in {_data_dir() / ring_keys.FILE_NAME}.")
    if replaced is not None:
        print(f"The key it replaced (fingerprint {replaced}) is kept as a previous key; "
              f"`ring show-key {serial}` lists it.")
    return 0


def _cmd_ring_confirm_key(args: argparse.Namespace) -> int:
    if _refuse_root("confirm-key"):
        return 1
    serial = args.serial
    current, failed = _key_summary_or_error(serial)
    if current is None:
        return failed
    if not current.escrowed:
        return _error(f"No key is stored for ring {serial}.")
    key = _parse_typed_key(_ask_key(
        f"Type the whole key for ring {serial} from your offline copy (32 hex characters; not shown): "))
    if key is None:
        return _error(f"{_NOT_A_KEY} The offline copy is not confirmed.")
    try:
        ring_keys.mark_offline_confirmed(serial, ring_keys.key_sha256(key))
    except ring_keys.NoKey:
        return _error(f"No key is stored for ring {serial}.")
    except ring_keys.KeyMismatch:
        return _error(f"That is not the key stored for ring {serial}; the offline copy is not confirmed. "
                      "Check the copy character by character.")
    except ring_keys.KeyStoreError as e:
        return _error(str(e))
    except OSError as e:
        return _error(f"{ring_keys.FILE_NAME} could not be written ({e.__class__.__name__}); nothing changed.")
    print(f"The offline copy of the key with fingerprint {ring_keys.fingerprint(key)} for ring {serial} "
          "is confirmed.")
    return 0


def _add_ring_commands(commands) -> None:
    ring = commands.add_parser("ring", help="ring upload: instance role, device tokens and ring keys")
    ring_commands = ring.add_subparsers(dest="ring_command", required=True, metavar="ring-command")

    init_role = ring_commands.add_parser("init-role", help="write this data directory's role, once")
    init_role.add_argument("role", choices=ring_role.ROLES)
    init_role.set_defaults(func=_cmd_ring_init_role)

    add_device = ring_commands.add_parser(
        "add-device", help="make a device token and, with the four bundle options, a pairing bundle")
    add_device.add_argument("name", help="1 to 32 characters: a-z, 0-9 and '-', unique among devices")
    add_device.add_argument("--cert-sha1", metavar="HEX",
                            help="SHA-1 fingerprint of the device's client certificate (required on a live instance)")
    add_device.add_argument("--bundle-out", metavar="FILE",
                            help="write the pairing bundle here (a new file, mode 0600)")
    add_device.add_argument("--p12", metavar="FILE", help="the device's PKCS#12 file (its passphrase is not bundled)")
    add_device.add_argument("--ca", metavar="FILE", help="the CA certificate, PEM (ca.crt)")
    add_device.add_argument("--url", metavar="URL", help="the server address for the app, https://host:port")
    add_device.set_defaults(func=_cmd_ring_add_device)

    list_devices = ring_commands.add_parser("list-devices", help="list the device tokens (never a token)")
    list_devices.set_defaults(func=_cmd_ring_list_devices)

    revoke_device = ring_commands.add_parser(
        "revoke-device", help="revoke a device token (exit code 3 when no device has that name)")
    revoke_device.add_argument("name")
    revoke_device.set_defaults(func=_cmd_ring_revoke_device)

    show_key = ring_commands.add_parser(
        "show-key", help="print every key held for a ring, current and previous, after a typed confirmation")
    show_key.add_argument("serial")
    show_key.set_defaults(func=_cmd_ring_show_key)

    set_key = ring_commands.add_parser("set-key", help="store a ring key typed at a no-echo prompt")
    set_key.add_argument("serial")
    set_key.add_argument("--replace", action="store_true",
                         help="replace the stored key (the old one is kept as a previous key)")
    set_key.set_defaults(func=_cmd_ring_set_key)

    confirm_key = ring_commands.add_parser(
        "confirm-key", help="type the key from the offline copy; a match marks that copy confirmed")
    confirm_key.add_argument("serial")
    confirm_key.set_defaults(func=_cmd_ring_confirm_key)


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(
        prog="python -m backend.src.cli",
        description="Administer browser/phone access to Cracked Oura.",
    )
    commands = parser.add_subparsers(dest="command", required=True, metavar="command")

    set_pw = commands.add_parser("set-password", help="set or reset the password (signs out every session)")
    set_pw.add_argument(
        "--stdin", action="store_true",
        help="read the password from the first line of stdin instead of prompting (for scripts)",
    )
    set_pw.set_defaults(func=_cmd_set_password)

    revoke = commands.add_parser("revoke-sessions", help="sign out every browser/phone session")
    revoke.set_defaults(func=_cmd_revoke_sessions)

    status = commands.add_parser("status", help="show whether a password is set and how many sessions are active")
    status.set_defaults(func=_cmd_status)

    _add_ring_commands(commands)

    args = parser.parse_args(argv)
    try:
        return args.func(args)
    except (KeyboardInterrupt, EOFError):
        print("\nCancelled.", file=sys.stderr)
        return 130


if __name__ == "__main__":
    sys.exit(main())
