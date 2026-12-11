#!/bin/bash
# Test a restore of one backup archive, on the Mac that holds the backup key (docs/backup.md, "Test a restore").
#
#   deploy/mac/restore-test.sh             the newest archive in ~/CrackedOuraBackups
#   deploy/mac/restore-test.sh newest      the same
#   deploy/mac/restore-test.sh <archive>   that archive (a cracked-oura-<time>.tar.gpg file)
#
# gpg decrypts the archive (it may ask for the backup key's passphrase) into a private temporary folder
# (mktemp -d, mode 0700), and tar unpacks it there. That folder, plaintext health data, is deleted on every
# exit. Then it prints ONE block:
#   PASS  gpg and tar both succeeded, oura_database.db is there and not empty, and SQLite's integrity_check
#         says ok;
#   FAIL  anything else (gpg cannot decrypt, the archive decrypts to an empty file, tar cannot unpack it, no
#         database, a damaged one), with the reason and what gpg or tar printed. That archive does not count
#         as restored.
# The block lists each ring serial in ring_keys.json with its key's fingerprint (the first 16 hex characters
# of SHA-256 over the key; never the key itself). Each must equal the fingerprint on the "key" line of
# `backend/venv/bin/python -m backend.src.cli ring status` on the server. An archive without ring_keys.json
# is expected only before the reset-day wizard has stored the ring's key on the server.
# Exit code: 0 for PASS, 1 for FAIL, 2 for wrong usage (or this bash cannot parse the script).
# Written for macOS's /bin/bash 3.2: no associative arrays, no mapfile, no ${x,,}.

# The whole file is parsed before anything runs (bash reads a script one command at a time).
"$BASH" -n "$0" || { echo "restore-test: this bash ($BASH_VERSION) cannot parse $0; nothing was changed." >&2; exit 2; }

set -u -o pipefail
umask 077
export LC_ALL=C

usage() {
    sed -n '4,6p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
}

[ $# -le 1 ] || usage
backups=$HOME/CrackedOuraBackups
case ${1:-newest} in
-*) usage ;;
newest)
    archive=
    # Archives are named by their UTC time, so the last in byte order is the newest.
    for f in "$backups"/cracked-oura-*.tar.gpg; do
        case ${f##*/} in cracked-oura-[0-9]*T[0-9]*Z.tar.gpg) [ ! -f "$f" ] || archive=$f ;; esac
    done
    if [ -z "$archive" ]; then
        echo "restore-test: no cracked-oura-<time>.tar.gpg in ~/CrackedOuraBackups" >&2
        exit 2
    fi
    ;;
*) archive=$1 ;;
esac

for tool in gpg tar sqlite3 python3; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "restore-test: $tool is not installed (for gpg: brew install gnupg)" >&2
        exit 2
    fi
done

R=$(mktemp -d "${TMPDIR:-/tmp}/cracked-oura-restore.XXXXXX") || exit 1
trap 'rm -rf "$R"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir "$R/files" || exit 1
# A terminal pinentry asks for the passphrase on this terminal.
if [ -t 0 ]; then
    GPG_TTY=$(tty)
    export GPG_TTY
fi

reason=
integrity=
rings=
files=
db=$R/files/oura_database.db
tar=$R/archive.tar
# Decrypted to a file first, so that an empty result is caught whichever tar this is (GNU tar refuses empty
# input, bsdtar may take it for an empty archive).
if ! gpg --quiet --output "$tar" --decrypt -- "$archive" 2>"$R/gpg.err"; then
    reason="gpg could not decrypt the archive"
elif [ ! -s "$tar" ]; then
    reason="the archive decrypted to an empty file"
elif ! tar -x -f "$tar" -C "$R/files" 2>"$R/tar.err"; then
    reason="tar could not unpack the decrypted archive"
else
    rm -f "$tar"
    files=$(cd "$R/files" && ls -A)
    if [ -L "$db" ] || [ ! -f "$db" ]; then
        reason="no oura_database.db in the archive"
    elif [ ! -s "$db" ]; then
        reason="oura_database.db is empty"
    else
        # -init /dev/null: ~/.sqliterc is not read.
        integrity=$(sqlite3 -init /dev/null -batch -readonly "$db" "pragma integrity_check" 2>&1)
        [ "$integrity" = ok ] || reason="integrity_check did not say ok"
    fi
    # The fingerprint as backend/src/ring/keys.py's fingerprint(): SHA-256 over the 16 key bytes, 16 hex characters.
    rings=$(python3 -I -c 'import hashlib, json, os, sys
path = sys.argv[1]
if not os.path.lexists(path):
    print("none: the archive has no ring_keys.json")
    sys.exit(0)
if os.path.islink(path) or not os.path.isfile(path):
    sys.exit("ring_keys.json is not a regular file")
rings = json.load(open(path))["rings"]
for serial, ring in sorted(rings.items()):
    key = bytes.fromhex(ring["key_hex"])
    if len(key) != 16:
        sys.exit("the key of " + serial + " is not 16 bytes")
    print(serial, "fingerprint", hashlib.sha256(key).hexdigest()[:16])
if not rings:
    print("none: ring_keys.json lists no ring")' "$R/files/ring_keys.json" 2>&1) || {
        [ -n "$reason" ] || reason="ring_keys.json cannot be read"
    }
fi

# indent <label> <text>: the text's lines under one label, at most 8 of them.
indent() {
    [ -n "$2" ] || return 0
    printf '%s\n' "$2" | head -n 8 | sed "1s/^/  $(printf '%-13s' "$1")/; 2,\$s/^/               /"
}

if [ -z "$reason" ]; then result=PASS; else result=FAIL; fi
echo "==== restore test: $result ===="
indent archive "${archive##*/}"
if [ "$result" = PASS ]; then
    indent "gpg and tar" "both succeeded"
    indent database "oura_database.db, $(wc -c <"$db" | tr -d ' ') bytes"
    indent integrity "$integrity"
    indent "ring keys" "$rings"
    indent files "$(printf '%s\n' "$files" | tr '\n' ' ')"
    echo "  Each fingerprint must equal the one on the \"key\" line of \`cli ring status\` on the server"
    echo "  (see docs/setup.md step 3)."
else
    indent reason "$reason"
    indent "gpg said" "$(cat "$R/gpg.err")"
    indent "tar said" "$(cat "$R/tar.err" 2>/dev/null)"
    indent integrity "$integrity"
    indent "ring keys" "$rings"
    echo "  This archive does not count as restored."
fi
echo "  The restored files are deleted now."
echo "===="
[ "$result" = PASS ]
