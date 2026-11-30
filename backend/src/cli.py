"""
Administer browser/phone access to Cracked Oura.

Run from the repository root (stop or keep the server running, either works):
    python -m backend.src.cli set-password      Set or reset the password; signs out every session
    python -m backend.src.cli revoke-sessions   Sign out every browser/phone session
    python -m backend.src.cli status            Show whether a password is set and how many sessions are active

Set CRACKED_OURA_DATA_DIR to manage a data directory other than the default one.
"""
import argparse
import getpass
import sys

from backend.src.api import auth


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
        print(f"Password:         set (last changed {updated}; scrypt n={params.get('n')} r={params.get('r')} p={params.get('p')})")
    print(f"Active sessions:  {info['active_sessions']}")
    return 0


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

    args = parser.parse_args(argv)
    try:
        return args.func(args)
    except (KeyboardInterrupt, EOFError):
        print("\nCancelled.", file=sys.stderr)
        return 130


if __name__ == "__main__":
    sys.exit(main())
