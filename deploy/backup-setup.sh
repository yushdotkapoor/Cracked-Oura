#!/usr/bin/env bash
# The backup setup on this server, after deploy/mac/backup-key.sh on the Mac (docs/backup.md, "One-time setup").
#
#   deploy/backup-setup.sh             then paste the public key and press Ctrl-D on an empty line
#   deploy/backup-setup.sh < key.asc   the same, from a file
#
# Run it as the user the cracked-oura service runs as, from the checkout the service runs from. In order,
# stopping at the first step that fails:
#   1. reads the pasted key. It must be exactly ONE OpenPGP PUBLIC key, the block backup-key.sh printed.
#      Anything holding secret key material, anything holding more than one key, and a key that is expired,
#      revoked or cannot encrypt are refused before anything is imported or written (a working backup.conf
#      stays as it is). The secret key never belongs on this server;
#   2. imports it into this account's GnuPG keyring ($GNUPGHOME, else ~/.gnupg) and prints its fingerprint,
#      which must equal the one backup-key.sh printed;
#   3. writes RECIPIENT=<that fingerprint> into <data dir>/backup.conf (mode 0600). An existing backup.conf
#      keeps its other lines (DEST, KEEP); only RECIPIENT is replaced. Without DEST the archives go to
#      ~/backups/cracked-oura;
#   4. runs deploy/backup-data.sh --check, then deploy/backup-data.sh for a first backup;
#   5. installs the systemd user units cracked-oura-backup.service and .timer into ~/.config/systemd/user and
#      enables the timer (a backup daily at 04:30), and says so if lingering is off.
# The data directory is $CRACKED_OURA_DATA_DIR, else ~/.local/share/CrackedOura.
# Exit code: 0 when all is done, 2 for wrong usage or a refused key (nothing changed), 1 for any other failure.

set -euo pipefail
umask 077
export LC_ALL=C

PROG=backup-setup
die() {
    printf '%s: error: %s\n' "$PROG" "$*" >&2
    exit 1
}
refuse() {
    printf '%s: refused: %s Nothing was imported or written.\n' "$PROG" "$*" >&2
    exit 2
}

if [ $# -gt 0 ]; then
    sed -n '4,5p' "$0" | sed 's/^# \{0,1\}//' >&2
    exit 2
fi
for tool in gpg systemctl realpath; do
    command -v "$tool" >/dev/null 2>&1 || die "$tool is not installed."
done
REPO=$(realpath -e -- "$(dirname -- "$(realpath -e -- "${BASH_SOURCE[0]}")")/..")
DATA=${CRACKED_OURA_DATA_DIR:-$HOME/.local/share/CrackedOura}
[ -d "$DATA" ] || die "no data directory at $DATA (set CRACKED_OURA_DATA_DIR)."
CONF=$DATA/backup.conf
if [ -e "$CONF" ] && [ ! -f "$CONF" ]; then die "$CONF is not a regular file."; fi

# --- 1. The key -----------------------------------------------------------------------------------

if [ -t 0 ]; then
    echo "Paste the public key that deploy/mac/backup-key.sh printed, every line from -----BEGIN to -----END,"
    echo "then press Enter and Ctrl-D:"
fi
# A public key is a few KiB; more than 64 KiB is not one.
KEY=$(head -c 65537) || die "cannot read the key."
[ "${#KEY}" -le 65536 ] || refuse "more than 64 KiB of input; a public key is a few KiB."
case $KEY in
*"PRIVATE KEY"* | *"SECRET KEY"*)
    refuse "this is a SECRET key. Only the PUBLIC key belongs on this server: paste the block that starts with -----BEGIN PGP PUBLIC KEY BLOCK-----."
    ;;
*"-----BEGIN PGP PUBLIC KEY BLOCK-----"*) ;;
*) refuse "no -----BEGIN PGP PUBLIC KEY BLOCK----- line: paste the whole public key block that backup-key.sh printed." ;;
esac
# The packets themselves, whatever the armor line says: no secret key packet, one primary public key. Only
# parses: --list-packets reads no keyring.
packets=$(printf '%s\n' "$KEY" | gpg --batch --no-tty --list-packets 2>/dev/null) ||
    refuse "gpg cannot read this as an OpenPGP key."
if printf '%s\n' "$packets" | grep -q '^:secret'; then
    refuse "this holds SECRET key material. Only the PUBLIC key belongs on this server."
fi
primaries=$(printf '%s\n' "$packets" | grep -c '^:public key packet:' || true)
[ "$primaries" = 1 ] || refuse "this holds $primaries keys; paste exactly one, the backup key."
# show-only lists the key without importing it.
listing=$(printf '%s\n' "$KEY" | gpg --batch --no-tty --with-colons --import-options show-only --import 2>/dev/null) ||
    refuse "gpg cannot read this as an OpenPGP key."
if printf '%s\n' "$listing" | grep -q '^\(sec\|ssb\):'; then
    refuse "this holds SECRET key material. Only the PUBLIC key belongs on this server."
fi
[ "$(printf '%s\n' "$listing" | grep -c '^pub:' || true)" = 1 ] || refuse "this does not hold exactly one key."
FPR=$(printf '%s\n' "$listing" | awk -F: '$1 == "pub" { want = 1; next } want && $1 == "fpr" { print $10; exit }')
[[ $FPR =~ ^([0-9A-F]{40}|[0-9A-F]{64})$ ]] || refuse "gpg printed no fingerprint for this key."
# The pub record: field 2 is the validity (e expired, r revoked), field 12 the key's usable capabilities,
# where a capital E means it can encrypt.
pub_record=$(printf '%s\n' "$listing" | grep '^pub:')
case $(cut -d: -f2 <<<"$pub_record") in
e | r) refuse "this key is expired or revoked: make a new key with deploy/mac/backup-key.sh (see docs/setup.md step 3) and paste that." ;;
esac
case $(cut -d: -f12 <<<"$pub_record") in
*E*) ;;
*) refuse "this key cannot encrypt, so it cannot receive backups: paste the key deploy/mac/backup-key.sh printed (see docs/setup.md step 3)." ;;
esac
UID_NAME=$(printf '%s\n' "$listing" | awk -F: '$1 == "uid" { print $10; exit }')

# --- 2. Import ------------------------------------------------------------------------------------

printf '%s\n' "$KEY" | gpg --batch --no-tty --quiet --import 2>&1 || die "gpg could not import the key."
echo
echo "Imported the public key \"$UID_NAME\" into ${GNUPGHOME:-$HOME/.gnupg}. Its fingerprint:"
echo "  $FPR"
echo "It must equal the fingerprint backup-key.sh printed on the Mac. If it does not, stop here."
echo

# --- 3. backup.conf -------------------------------------------------------------------------------

TMP=$(mktemp -- "$DATA/.backup.conf.XXXXXX") || die "cannot write in $DATA."
trap 'rm -f -- "$TMP"' EXIT
if [ -f "$CONF" ]; then
    grep -v '^[[:space:]]*RECIPIENT[[:space:]]*=' -- "$CONF" >"$TMP" || [ $? = 1 ] || die "cannot read $CONF."
fi
printf 'RECIPIENT=%s\n' "$FPR" >>"$TMP"
chmod 600 -- "$TMP"
mv -fT -- "$TMP" "$CONF" || die "cannot write $CONF."
echo "Wrote RECIPIENT into $CONF."

# --- 4. Check, then a first backup ----------------------------------------------------------------

"$REPO/deploy/backup-data.sh" --check || die "backup-data.sh --check failed (above). Fix that, then run this script again."
rc=0
"$REPO/deploy/backup-data.sh" || rc=$?
# 3: the archive was written and kept here; only its optional S3 copy failed. That never stops the setup.
if [ "$rc" = 3 ]; then
    printf '%s: warning: the S3 copy of the backup failed (above); the local backup is fine.\n' "$PROG" >&2
elif [ "$rc" != 0 ]; then
    die "the first backup failed (above). Fix that, then run this script again."
fi

# --- 5. The daily timer (docs/backup.md, step 5) ---------------------------------------------------

case $REPO in *[\|\&\\]* | *$'\n'*) die "the checkout's path holds | & \\ or a newline; install the units by hand (docs/backup.md, step 5)." ;; esac
UNITS=$HOME/.config/systemd/user
mkdir -p -- "$UNITS"
for unit in cracked-oura-backup.service cracked-oura-backup.timer; do
    sed "s|@REPO@|$REPO|g" -- "$REPO/deploy/systemd/$unit" >"$UNITS/$unit" || die "cannot write $UNITS/$unit."
done
systemctl --user daemon-reload || die "systemctl --user daemon-reload failed."
systemctl --user enable --now cracked-oura-backup.timer || die "cannot enable cracked-oura-backup.timer."
systemctl --user list-timers --no-pager cracked-oura-backup.timer || true
echo "The timer runs deploy/backup-data.sh daily at 04:30 from $REPO."
if [ -n "${CRACKED_OURA_DATA_DIR:-}" ]; then
    echo "Note: CRACKED_OURA_DATA_DIR is set here, but the timer's service backs up the default data directory"
    echo "unless its unit sets it too (deploy/systemd/cracked-oura-backup.service)."
fi
if [ "$(loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null || true)" != yes ]; then
    echo "Lingering is off, so the timer stops while you are logged out. Turn it on once:"
    echo "  sudo loginctl enable-linger $(id -un)"
fi
command -v rrsync >/dev/null 2>&1 ||
    echo "Note: rrsync is not installed here; deploy/mac/pull-backups.sh needs it (it comes with rsync 3.2.4 or later)."
echo
echo "Done. Next, on the Mac: deploy/mac/pull-backups.sh --install <what you type after ssh to reach this server>"
echo "(see docs/setup.md step 3)."
