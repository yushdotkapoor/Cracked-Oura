#!/usr/bin/env bash
# Encrypted backup of the Cracked Oura data directory (ring design v3, I1 WP-B and decision K 10).
#
#   deploy/backup-data.sh            take one backup now
#   deploy/backup-data.sh --check    check the configuration and the key, write nothing
#
# What it does, in order. Any failing step exits non-zero and leaves backup_status.json untouched:
#   1. reads <data_dir>/backup.conf (written by the owner, see docs/backup.md):
#        RECIPIENT=<full fingerprint of the owner's backup public key>   (required)
#        DEST=<directory for the archives>                  (optional, default ~/backups/cracked-oura)
#        KEEP=<how many archives to keep, 1 or more>                    (optional, default 30)
#        S3=s3://<bucket>/<optional prefix/>          (optional; an off-machine copy, see step 7)
#   2. refuses, before writing anything at all, unless that public key is in this account's GnuPG
#      keyring and can encrypt. Only the public half belongs on this server, so the server cannot
#      decrypt its own backups;
#   3. snapshots oura_database.db with `VACUUM INTO` (one read transaction, never a raw copy of the
#      live file) into a private 0700 directory inside the data directory, and copies
#      ring_keys.json, ring_devices.json, auth.json, instance_role, oura_config.json,
#      oura_dashboard.json and the pki/ directory of deploy/remote-access/oura-access.sh next to it
#      (those present);
#   4. streams `tar` of exactly those files into `gpg --encrypt` for the one recipient, so the only
#      file written outside the data directory is ciphertext, and moves the finished archive to
#      DEST/cracked-oura-<UTC time>.tar.gpg (DEST is created 0700 and must lie outside the data
#      directory and outside this repository; a DEST on the data directory's filesystem is warned
#      about, as decision K 10 asks for another disk or machine);
#   5. on success writes <data_dir>/backup_status.json = {"last_ok_at_ms": <ms>, "archive": "<name>",
#      "dest_same_filesystem": true|false} atomically;
#   6. then keeps KEEP archives in DEST: the new one and the newest KEEP - 1 named before it, deleting
#      older ones (amendment 16 B). Only regular files named exactly
#      cracked-oura-<8 digits>T<6 digits>Z.tar.gpg are counted or deleted. Archives named later than
#      the new one are neither deleted nor counted (amendment 19 B). A pruning error is reported and
#      changes neither the exit code nor backup_status.json. A failed run prunes nothing;
#   7. only when S3 is set: uploads that one new archive (ciphertext only) with
#      `aws s3 cp` to <S3><archive name>, within 900 seconds. aws is the first of: the one on PATH,
#      ~/.local/bin/aws, /usr/local/bin/aws (the last two can be replaced, for tests only, by
#      $CRACKED_OURA_BACKUP_AWS_FALLBACKS) that is not a snap: a snap cannot start under the timer's
#      NoNewPrivileges. If the copy fails the local archive is kept and the run exits 3.
#      Expiry belongs to a lifecycle rule on the bucket, not to this script.
# Exit codes: 0 backup written (and copied to S3 when set); 1 error (no archive written, unless it
# failed after the rename, at the sync or the status write: then the archive is there); 2 refused
# before anything was written (or bad usage); 3 the archive was written and kept locally, but the S3
# copy failed; 129, 130, 143 stopped by SIGHUP, SIGINT, SIGTERM.
# Nothing else from the data directory is archived; in particular not the import retry directory
# (amendment 14 D-1, item 9).
#
# The data directory is $CRACKED_OURA_DATA_DIR, else ~/.local/share/CrackedOura (as backend/src/paths.py
# on Linux). The keyring is $GNUPGHOME, else ~/.gnupg; its gpg.conf is not read. Run daily by
# deploy/systemd/cracked-oura-backup.timer.
set -euo pipefail
umask 077
export LC_ALL=C
unset TAR_OPTIONS

PROG=backup-data
DB_NAME=oura_database.db
# The files copied next to the database snapshot (v3:1411; the last two from amendment 16 B).
# Nothing else is archived.
LISTED_FILES=(ring_keys.json ring_devices.json auth.json instance_role oura_config.json oura_dashboard.json)
# oura-access.sh's CA (with its private key), devices.map, access.env and device certificates (audit m-D7).
PKI_NAME=pki
PKI_LOCK_NAME=state.lock
# How long the pki/ copy waits for a running oura-access.sh to give its lock back.
PKI_LOCK_WAIT_S=60
ARCHIVE_RE='^cracked-oura-[0-9]{8}T[0-9]{6}Z\.tar\.gpg$'
DEFAULT_KEEP=30
CONF_NAME=backup.conf
STATUS_NAME=backup_status.json
TMP_PREFIX=.backup-tmp.
# Exact names of what a run killed by SIGKILL can leave behind (mktemp's XXXXXX is 6 letters or digits).
STALE_TMP_RE='^\.backup-tmp\.[A-Za-z0-9]{6}$'
STALE_STATUS_RE='^\.backup_status\.json\.[A-Za-z0-9]{6}$'
STALE_PARTIAL_RE='^\.cracked-oura-[0-9]{8}T[0-9]{6}Z\.tar\.gpg\.partial\.[A-Za-z0-9]{6}$'
# How long a run waits for another run (of another data directory) to finish writing to the same DEST.
DEST_LOCK_WAIT_S=1200
# How long the snapshot waits for the server's write transactions to finish (SQLite busy timeout).
SQLITE_TIMEOUT_MS=300000

# A refusal happens before anything has been written; an error may happen later (see cleanup).
refuse() { printf '%s: refused: %s\n' "$PROG" "$*" >&2; exit 2; }
die() { printf '%s: error: %s\n' "$PROG" "$*" >&2; exit 1; }
warn() { printf '%s: warning: %s\n' "$PROG" "$*" >&2; }

usage() {
    cat <<'EOF'
Usage: deploy/backup-data.sh [--check]

Takes one encrypted backup of the Cracked Oura data directory. With --check it only validates
backup.conf, the destination and the GnuPG key, and writes nothing. See docs/backup.md.
EOF
}

CHECK_ONLY=0
if [ $# -gt 1 ]; then
    usage >&2
    exit 2
fi
case "${1-}" in
    "") ;;
    --check) CHECK_ONLY=1 ;;
    -h | --help)
        usage
        exit 0
        ;;
    *)
        usage >&2
        exit 2
        ;;
esac

for tool in sqlite3 gpg tar realpath stat flock mktemp; do
    command -v "$tool" >/dev/null 2>&1 || refuse "$tool is not installed; the backup needs it."
done
[ -n "${HOME-}" ] || refuse "HOME is not set."
# ~ expands to HOME through command substitution, which would drop a newline at its end.
case $HOME in *$'\n'*) refuse "HOME contains a newline; refusing it." ;; esac

# ~ and ~/... become $HOME, like Python's expanduser for the current user.
expand_home() {
    case $1 in
        "~") printf '%s\n' "$HOME" ;;
        "~/"*) printf '%s\n' "$HOME/${1:2}" ;;
        *) printf '%s\n' "$1" ;;
    esac
}

# True when path $1 is $2 or lies below it (both canonical).
is_within() {
    [ "$1" = "$2" ] || [ "$2" = / ] || case $1 in "$2"/*) true ;; *) false ;; esac
}

owner_and_mode() { stat -c '%u %a' -- "$1"; }

# --- 1. Data directory and configuration -------------------------------------------------------

# A newline is refused in the path as given and as resolved. Command substitution drops newlines at the
# end, which would name another directory, so the given path is checked before any, and realpath's output
# is followed by a sentinel x that keeps them.
data_dir_env=${CRACKED_OURA_DATA_DIR:-$HOME/.local/share/CrackedOura}
case $data_dir_env in *$'\n'*) refuse "the data directory path contains a newline; refusing it." ;; esac
data_dir_raw=$(expand_home "$data_dir_env")
[ -d "$data_dir_raw" ] || refuse "the data directory $data_dir_raw does not exist (set CRACKED_OURA_DATA_DIR)."
DATA_DIR=$(realpath -e -- "$data_dir_raw" && printf x) || refuse "cannot resolve the data directory $data_dir_raw."
DATA_DIR=${DATA_DIR%x}
DATA_DIR=${DATA_DIR%$'\n'}
case $DATA_DIR in *$'\n'*) refuse "the data directory's real path contains a newline; refusing it." ;; esac
DB=$DATA_DIR/$DB_NAME
if [ -L "$DB" ] || [ ! -f "$DB" ]; then
    refuse "no database file at $DB."
fi

CONF=$DATA_DIR/$CONF_NAME
setup_hint="See docs/backup.md, \"One-time setup\". Nothing was written."
[ -e "$CONF" ] || refuse "no $CONF. Write RECIPIENT=<full fingerprint of the backup public key> into it. $setup_hint"
if [ -L "$CONF" ] || [ ! -f "$CONF" ]; then
    refuse "$CONF is not a regular file."
fi
conf_stat=$(owner_and_mode "$CONF") || refuse "cannot stat $CONF."
[ "${conf_stat%% *}" = "$(id -u)" ] || refuse "$CONF is not owned by $(id -un)."
(((8#${conf_stat##* } & 8#022) == 0)) || refuse "$CONF is writable by other users; run: chmod 600 '$CONF'"
[ -r "$CONF" ] || refuse "cannot read $CONF."

re_blank='^[[:space:]]*(#.*)?$'
re_entry='^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*(.*[^[:space:]])?[[:space:]]*$'
RECIPIENT=""
DEST=""
KEEP=""
S3=""
seen=" "
line_no=0
while IFS= read -r line || [ -n "$line" ]; do
    line_no=$((line_no + 1))
    line=${line%$'\r'}
    [[ $line =~ $re_blank ]] && continue
    [[ $line =~ $re_entry ]] || refuse "$CONF line $line_no: expected NAME=value."
    name=${BASH_REMATCH[1]}
    value=${BASH_REMATCH[2]}
    # One pair of surrounding quotes is allowed; nothing is expanded (the file is never sourced).
    if [[ $value =~ ^\"(.*)\"$ ]] || [[ $value =~ ^\'(.*)\'$ ]]; then
        value=${BASH_REMATCH[1]}
    fi
    case $seen in *" $name "*) refuse "$CONF line $line_no: $name is set twice." ;; esac
    seen="$seen$name "
    case $name in
        RECIPIENT) RECIPIENT=$value ;;
        DEST) DEST=$value ;;
        KEEP) KEEP=$value ;;
        S3) S3=$value ;;
        *) refuse "$CONF line $line_no: unknown setting $name (only RECIPIENT, DEST, KEEP and S3 are read)." ;;
    esac
done <"$CONF"

# The recipient is pinned by its full fingerprint. Spaces (as gpg --fingerprint prints it), a 0x
# prefix and lower case are accepted; short key ids, names and e-mail addresses are not.
FPR=${RECIPIENT//[[:space:]]/}
FPR=${FPR#0[xX]}
FPR=${FPR^^}
[ -n "$FPR" ] || refuse "RECIPIENT is not set in $CONF. $setup_hint"
[[ $FPR =~ ^([0-9A-F]{40}|[0-9A-F]{64})$ ]] ||
    refuse "RECIPIENT in $CONF must be the full fingerprint of the backup public key (40 hex characters, as gpg --fingerprint prints it), not a key id, name or e-mail address. $setup_hint"

# Leading zeros do not count toward the six digits (KEEP=0999999 is 999999).
[[ ${KEEP:-$DEFAULT_KEEP} =~ ^0*([0-9]{1,6})$ ]] && ((10#${BASH_REMATCH[1]} >= 1)) ||
    refuse "KEEP in $CONF must be a whole number from 1 to 999999 (it is '$KEEP')."
KEEP=$((10#${BASH_REMATCH[1]}))

# S3: a bucket name as AWS allows it, then key prefix segments of safe characters, each ending in /. No
# segment starts with a dot, so neither . nor .. can appear as one, and no space, quote or newline at all.
if [ -n "$S3" ]; then
    [[ $S3 =~ ^s3://[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]/([A-Za-z0-9_-][A-Za-z0-9._-]*/)*$ ]] && [[ $S3 != *..* ]] ||
        refuse "S3 in $CONF must look like s3://<bucket>/ or s3://<bucket>/<prefix>/ (lower-case bucket name; prefix of letters, digits, . _ - and /; ending in /; no ..). Nothing was written."
    command -v timeout >/dev/null 2>&1 || refuse "timeout is not installed; the S3 copy needs it."
fi

dest_raw=$(expand_home "${DEST:-~/backups/cracked-oura}")
case $dest_raw in
    /*) ;;
    *) refuse "DEST in $CONF must be an absolute path or start with ~/ (it is '$DEST')." ;;
esac
# The sentinel x keeps a newline at the end of the resolved path (a link to such a name), as for DATA_DIR.
DEST_DIR=$(realpath -m -- "$dest_raw" && printf x) || refuse "cannot resolve DEST $dest_raw."
DEST_DIR=${DEST_DIR%x}
DEST_DIR=${DEST_DIR%$'\n'}
case $DEST_DIR in *$'\n'*) refuse "DEST's real path contains a newline; refusing it." ;; esac
[ "$DEST_DIR" != / ] || refuse "DEST cannot be /."
if is_within "$DEST_DIR" "$DATA_DIR"; then
    refuse "DEST ($DEST_DIR) is inside the data directory; choose a directory outside it."
fi
# The script's real path: run through a symbolic link (say ~/bin/backup-data.sh), the link's directory
# is not the repository.
SCRIPT_PATH=$(realpath -e -- "${BASH_SOURCE[0]}") || refuse "cannot resolve the script's own path."
REPO_DIR=$(realpath -e -- "$(dirname -- "$SCRIPT_PATH")/..") || refuse "cannot resolve the repository."
# DEST lies outside this repository, and outside every working tree of it (the checkout the service runs
# from, other worktrees).
repo_trees=("$REPO_DIR")
if command -v git >/dev/null 2>&1; then
    while IFS= read -r tree_line; do
        case $tree_line in "worktree "*) repo_trees+=("$(realpath -m -- "${tree_line#worktree }")") ;; esac
    done < <(git -C "$REPO_DIR" worktree list --porcelain 2>/dev/null || true)
fi
for tree in "${repo_trees[@]}"; do
    if is_within "$DEST_DIR" "$tree"; then
        refuse "DEST ($DEST_DIR) is inside the repository working tree $tree; choose a directory outside it."
    fi
done
# An existing DEST must be ours, not writable by others, and readable, writable and searchable by us (the
# run opens it for its lock and lists it for a killed run's partial file and for pruning); one that others
# can read or enter is tightened to 0700 by the run. A missing DEST must be creatable.
DEST_TIGHTEN=0
if [ -e "$DEST_DIR" ] || [ -L "$DEST_DIR" ]; then
    [ -d "$DEST_DIR" ] || refuse "DEST ($DEST_DIR) exists and is not a directory."
    dest_stat=$(owner_and_mode "$DEST_DIR") || refuse "cannot stat $DEST_DIR."
    [ "${dest_stat%% *}" = "$(id -u)" ] || refuse "DEST ($DEST_DIR) is not owned by $(id -un)."
    (((8#${dest_stat##* } & 8#022) == 0)) || refuse "DEST ($DEST_DIR) is writable by other users; run: chmod 700 '$DEST_DIR'"
    if [ ! -w "$DEST_DIR" ] || [ ! -x "$DEST_DIR" ]; then
        refuse "DEST ($DEST_DIR) is not writable by $(id -un)."
    fi
    [ -r "$DEST_DIR" ] ||
        refuse "DEST ($DEST_DIR) is not readable by $(id -un) (mode ${dest_stat##* }); run: chmod 700 '$DEST_DIR'"
    if (((8#${dest_stat##* } & 8#077) != 0)); then DEST_TIGHTEN=1; fi
else
    dest_parent=$DEST_DIR
    while [ ! -e "$dest_parent" ]; do dest_parent=$(dirname -- "$dest_parent"); done
    if [ ! -d "$dest_parent" ] || [ ! -w "$dest_parent" ] || [ ! -x "$dest_parent" ]; then
        refuse "cannot create DEST ($DEST_DIR): $dest_parent is not a writable directory."
    fi
fi

# K 10 wants the archives on another disk or machine. One device number means one filesystem. Btrfs gives every
# subvolume a device number of its own, so the /dev device each path is mounted from is compared as well: findmnt
# names it also for a subvolume that is not mounted on its own (df prints "-" there), with its "[/subvolume]"
# suffix cut off. Not detected: another partition or LVM volume on the same physical disk. A DEST that does not
# exist yet is judged by its nearest existing parent.
fs_source() {
    local source
    source=$(findmnt -n -o SOURCE -T "$1" 2>/dev/null) ||
        source=$(df --output=source -- "$1" 2>/dev/null | tail -n 1) || return 1
    printf '%s\n' "${source%%[[]*}"
}
dest_probe=$DEST_DIR
while [ ! -d "$dest_probe" ]; do dest_probe=$(dirname -- "$dest_probe"); done
SAME_FS=false
if [ "$(stat -c %d -- "$dest_probe")" = "$(stat -c %d -- "$DATA_DIR")" ]; then
    SAME_FS=true
else
    dest_source=$(fs_source "$dest_probe") || dest_source=""
    if [[ $dest_source == /dev/* ]] && [ "$dest_source" = "$(fs_source "$DATA_DIR")" ]; then SAME_FS=true; fi
fi

# oura-access.sh changes pki/ under an exclusive flock on pki/state.lock (its state_lock), and never as root.
# A shared lock here (fd 6) keeps the check and the copy below from catching a change halfway. A lock file
# this user cannot read is left to the check, which names it. The lock file is never created here: without it,
# nothing locks.
lock_pki() {
    [ -f "$PKI_DIR/$PKI_LOCK_NAME" ] && [ -r "$PKI_DIR/$PKI_LOCK_NAME" ] || return 0
    exec 6<"$PKI_DIR/$PKI_LOCK_NAME" || die "cannot open $PKI_DIR/$PKI_LOCK_NAME."
    flock -s -w "$PKI_LOCK_WAIT_S" 6 ||
        die "oura-access.sh has held $PKI_DIR/$PKI_LOCK_NAME for $PKI_LOCK_WAIT_S seconds; no archive was written."
}

# pki/ is checked before anything is written, so that --check shows what would stop the run: a real directory of
# regular files and directories, every one owned by and readable for this user. A file that an older
# `sudo oura-access.sh` left as root's would otherwise stop every backup at the copy.
PKI_DIR=$DATA_DIR/$PKI_NAME
if [ -L "$PKI_DIR" ]; then
    refuse "$PKI_DIR is a symbolic link; refusing to follow it."
elif [ -d "$PKI_DIR" ]; then
    lock_pki
    odd=$(find "$PKI_DIR" -mindepth 1 ! -type f ! -type d -print -quit 2>/dev/null) || odd=""
    # Names printed with %q, as the fix line is: one with a newline would otherwise put a line of its own (say,
    # `sudo id #...`) into a message the owner may paste whole.
    [ -z "$odd" ] || refuse "$(printf %q "$odd") is not a regular file or directory; refusing to archive it."
    bad=$(find "$PKI_DIR" \( ! -user "$(id -u)" -o ! -readable -o \( -type d ! -executable \) \) -print -quit \
        2>/dev/null) || bad=${bad:-$PKI_DIR}
    if [ -n "$bad" ]; then
        # Not chown -R: as root in a directory this user can write, a hard link there would hand this user any
        # root-owned file. find starts in pki/ itself, entered by its real path and checked with pwd -P (a parent
        # swapped for a link stops it), and -execdir has chown change one name in its own directory, so no link on
        # the way leads it out of pki/. Paths are quoted as oura-access.sh quotes its hints (printf %q).
        pki_real=$(realpath -e -- "$PKI_DIR" 2>/dev/null) || pki_real=$PKI_DIR
        # $(pwd -P) is text of the printed line, for the owner's shell to run, not this one.
        # shellcheck disable=SC2016
        printf -v fix 'cd -- %q && [ "$(pwd -P)" = %q ] && sudo find . -xdev -user 0 \\( -type d -o -links 1 \\) -execdir chown -h -- %q: {} +' \
            "$pki_real" "$pki_real" "$(id -un)"
        # The command on a line of its own, so the owner can copy exactly that line.
        refuse "$(printf %q "$bad") is not owned by or not readable for $(id -un), so pki/ cannot be backed up." \
            "If root owns it (an older oura-access.sh run with sudo), run this line:"$'\n'"$fix"$'\n'"If anything" \
            "root owns with more than one link is left after that, stop and look at it; do not chown it."
    fi
    exec 6<&-
elif [ -e "$PKI_DIR" ]; then
    refuse "$PKI_DIR is not a directory."
fi

# --- 2. The public key ---------------------------------------------------------------------------

keyring="${GNUPGHOME:-$HOME/.gnupg}"
# Every gpg here runs with --no-options: no gpg.conf is read (common.conf, which says where the keys are
# kept, still is), so no setting there can add a recipient (recipient, hidden-recipient, recipient-file,
# encrypt-to, ...) or swap one (group), and the key listed is the key encrypted to. --no-groups and
# --no-encrypt-to say the same again for those two settings.
key_listing=$(gpg --no-options --batch --no-tty --no-groups --with-colons --fixed-list-mode --list-keys -- "$FPR" \
    2>/dev/null) ||
    refuse "the public key $FPR is not in the GnuPG keyring of $(id -un) ($keyring). Import the owner's backup public key first. $setup_hint"
pub_lines=$(printf '%s\n' "$key_listing" | grep -c '^pub:' || true)
[ "$pub_lines" = 1 ] || refuse "gpg lists $pub_lines keys for $FPR; expected exactly one."
printf '%s\n' "$key_listing" | awk -F: -v want="$FPR" '$1 == "fpr" && toupper($10) == want { found = 1 } END { exit !found }' ||
    refuse "gpg listed a key whose fingerprint is not $FPR."
pub_line=$(printf '%s\n' "$key_listing" | grep '^pub:')
key_validity=$(printf '%s\n' "$pub_line" | cut -d: -f2)
key_caps=$(printf '%s\n' "$pub_line" | cut -d: -f12)
case $key_validity in
    r) refuse "the key $FPR is revoked." ;;
    e) refuse "the key $FPR has expired." ;;
    i | d) refuse "the key $FPR is invalid or disabled (validity '$key_validity')." ;;
esac
case $key_caps in
    *E*) ;;
    *) refuse "the key $FPR has no usable encryption key (capabilities '$key_caps'); it cannot receive backups." ;;
esac
key_uid=$(printf '%s\n' "$key_listing" | awk -F: '$1 == "uid" { print $10; exit }')

if [ "$SAME_FS" = true ]; then
    warn "DEST ($DEST_DIR) is on the same filesystem as the data directory, so one failing disk loses both. Copy the archives to another disk or machine (docs/backup.md, step 6), or set DEST to one."
fi

if [ "$CHECK_ONLY" = 1 ]; then
    if gpg --no-options --batch --no-tty --no-groups --with-colons --list-secret-keys -- "$FPR" >/dev/null 2>&1; then
        warn "the private key of $FPR is in this keyring, so this server can decrypt its own backups. Keep only the public key here (docs/backup.md)."
    fi
    dest_note="exists and can be read and written"
    [ -e "$DEST_DIR" ] || dest_note="will be created with mode 0700"
    if [ "$DEST_TIGHTEN" = 1 ]; then
        dest_note="exists and can be read and written; mode ${dest_stat##* } will be tightened to 0700"
    fi
    printf '%s: ok: data directory %s\n' "$PROG" "$DATA_DIR"
    printf '%s: ok: recipient %s (%s)\n' "$PROG" "$FPR" "$key_uid"
    printf '%s: ok: destination %s (%s)\n' "$PROG" "$DEST_DIR" "$dest_note"
    printf '%s: ok: keeps the newest %s archives\n' "$PROG" "$KEEP"
    if [ -n "$S3" ]; then printf '%s: ok: copies each new archive to %s\n' "$PROG" "$S3"; fi
    exit 0
fi

# --- 3. Snapshot ---------------------------------------------------------------------------------
# From here on files are written; everything plaintext stays in WORK (0700, inside the data
# directory) and is removed on every exit path.

WORK=""
PARTIAL=""
STATUS_TMP=""
cleanup() {
    local rc=$?
    trap - EXIT
    if [ -n "$WORK" ]; then rm -rf -- "$WORK"; fi
    if [ -n "$PARTIAL" ]; then rm -f -- "$PARTIAL"; fi
    if [ -n "$STATUS_TMP" ]; then rm -f -- "$STATUS_TMP"; fi
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# One backup of a data directory at a time. The lock is on the directory itself, so no file is added.
exec 9<"$DATA_DIR"
flock -n 9 || die "another backup of $DATA_DIR is running."

# A run killed by SIGKILL cannot clean up. What it left is removed here, under the locks, matched by
# exact name: its private directory and status temp file now, its partial archive once DEST is locked.
for stale in "$DATA_DIR/$TMP_PREFIX"* "$DATA_DIR/.$STATUS_NAME".*; do
    name=${stale##*/}
    if [[ $name =~ $STALE_TMP_RE ]] && [ -d "$stale" ] && [ ! -L "$stale" ]; then
        rm -rf -- "$stale"
    elif [[ $name =~ $STALE_STATUS_RE ]] && [ -f "$stale" ] && [ ! -L "$stale" ]; then
        rm -f -- "$stale"
    fi
done

if [ ! -d "$DEST_DIR" ]; then
    # umask 077 gives every directory created here mode 0700; chmod states it for the last one.
    mkdir -p -- "$DEST_DIR" || die "cannot create DEST $DEST_DIR."
    chmod 0700 -- "$DEST_DIR"
elif [ "$DEST_TIGHTEN" = 1 ]; then
    chmod 0700 -- "$DEST_DIR" || die "cannot tighten DEST $DEST_DIR to mode 0700."
fi

# One writer in DEST at a time: other data directories may back up to the same DEST (the default DEST
# is the same for all of them). A second run waits here for the first to finish.
exec 8<"$DEST_DIR"
flock -w "$DEST_LOCK_WAIT_S" 8 ||
    die "another backup has been writing to $DEST_DIR for $((DEST_LOCK_WAIT_S / 60)) minutes; giving up."
for stale in "$DEST_DIR"/.cracked-oura-*; do
    name=${stale##*/}
    if [[ $name =~ $STALE_PARTIAL_RE ]] && [ -f "$stale" ] && [ ! -L "$stale" ]; then rm -f -- "$stale"; fi
done

WORK=$(mktemp -d -- "$DATA_DIR/${TMP_PREFIX}XXXXXX") || die "cannot create a private directory in $DATA_DIR."
chmod 0700 -- "$WORK"

# VACUUM INTO writes a consistent snapshot in one read transaction while the server keeps running: committed
# transactions only, including those still in a WAL file. `.backup` copied 100 pages a step and started over
# whenever another connection committed, so under steady ring writes it never ended (audit
# server-data-safety-1). Writers wait for the read (rollback journal; well under a second per 100 MB here) or
# not at all (WAL). -init /dev/null skips ~/.sqliterc.
(cd -- "$WORK" && sqlite3 -init /dev/null -batch -bail "$DB" ".timeout $SQLITE_TIMEOUT_MS" "VACUUM INTO '$DB_NAME'") ||
    die "the SQLite snapshot (VACUUM INTO) of $DB failed; no archive was written."
# The verdict is "ok" or a list of problems; sqlite3 exits non-zero for some kinds of damage, zero for
# others. Anything but "ok", from either path, stops the run.
check=$(sqlite3 -init /dev/null -batch -bail "$WORK/$DB_NAME" "PRAGMA quick_check;" 2>&1) || true
[ "$check" = ok ] || die "the database snapshot failed SQLite's quick_check (${check%%$'\n'*}); no archive was written."

members=("$DB_NAME")
for name in "${LISTED_FILES[@]}"; do
    src=$DATA_DIR/$name
    if [ -L "$src" ]; then
        die "$src is a symbolic link; refusing to follow it."
    elif [ -f "$src" ]; then
        cp -p -- "$src" "$WORK/$name" || die "cannot copy $src."
        members+=("$name")
    elif [ -e "$src" ]; then
        die "$src is not a regular file."
    fi
done
# Restored without pki/, `oura-access.sh init` would make a new CA, which locks out every device and the ring
# app's pinned bundle. Its CA private key is safe here: the archive is encrypted to the owner's key.
# Under oura-access.sh's lock (lock_pki, above).
if [ -d "$PKI_DIR" ]; then
    lock_pki
    cp -R -p -- "$PKI_DIR" "$WORK/$PKI_NAME" || die "cannot copy $PKI_DIR."
    exec 6<&-
    members+=("$PKI_NAME")
fi

# --- 4. Encrypt and store -------------------------------------------------------------------------

# Named by the UTC second. Under the DEST lock, a name is taken only by a run in the same second, so
# a clash waits for the next second; an existing archive is never replaced.
for _ in 1 2 3; do
    ARCHIVE_NAME="cracked-oura-$(date -u +%Y%m%dT%H%M%SZ).tar.gpg"
    ARCHIVE=$DEST_DIR/$ARCHIVE_NAME
    [ -e "$ARCHIVE" ] || break
    sleep 1
done
[ ! -e "$ARCHIVE" ] || die "$ARCHIVE already exists; nothing was overwritten."
PARTIAL=$(mktemp -- "$DEST_DIR/.$ARCHIVE_NAME.partial.XXXXXX") || die "cannot write to DEST $DEST_DIR."
# --no-options: gpg.conf is not read, so the one --recipient is the only recipient (see step 2).
# --trust-model always: the key is chosen by its full fingerprint in a file only the owner can write;
# that pin is the trust decision.
# 8<&- 9<&-: a gpg-agent or keyboxd that gpg starts must not inherit, and keep, the locks.
tar --create --file=- --directory="$WORK" "${members[@]}" |
    gpg --no-options --batch --no-tty --quiet --trust-model always --no-encrypt-to --no-groups --encrypt \
        --recipient "$FPR" --output - \
        >"$PARTIAL" 8<&- 9<&- ||
    die "tar or gpg failed; no archive was written."
[ -s "$PARTIAL" ] || die "gpg wrote an empty archive."
sync -- "$PARTIAL" || die "cannot flush $PARTIAL to disk."
# No-clobber rename (GNU mv -n renames with RENAME_NOREPLACE). Some coreutils versions exit 0 when they
# skip, so what counts is whether the partial file is still there.
mv -n -- "$PARTIAL" "$ARCHIVE" 2>/dev/null || true
if [ -e "$PARTIAL" ]; then
    [ ! -e "$ARCHIVE" ] || die "$ARCHIVE appeared while this backup was written; nothing was overwritten."
    die "cannot move the archive into place."
fi
PARTIAL=""
[ -f "$ARCHIVE" ] || die "the archive $ARCHIVE is missing after the rename."
sync -- "$DEST_DIR" || die "cannot flush $DEST_DIR to disk."
rm -rf -- "$WORK"
WORK=""

# --- 5. Status -------------------------------------------------------------------------------------

now_ms=$(date +%s%3N)
[[ $now_ms =~ ^[0-9]{13}$ ]] || die "cannot read the clock in milliseconds."
STATUS_TMP=$(mktemp -- "$DATA_DIR/.$STATUS_NAME.XXXXXX") || die "cannot write the status file."
printf '{"last_ok_at_ms": %s, "archive": "%s", "dest_same_filesystem": %s}\n' "$now_ms" "$ARCHIVE_NAME" "$SAME_FS" \
    >"$STATUS_TMP"
chmod 0600 -- "$STATUS_TMP"
sync -- "$STATUS_TMP" || die "cannot flush the status file to disk."
mv -f -- "$STATUS_TMP" "$DATA_DIR/$STATUS_NAME" || die "cannot move the status file into place."
STATUS_TMP=""
sync -- "$DATA_DIR" || warn "cannot flush $DATA_DIR to disk."

size=$(stat -c %s -- "$ARCHIVE")
printf '%s: wrote %s (%s bytes: %s)\n' "$PROG" "$ARCHIVE" "$size" "${members[*]}"

# --- 6. Retention ----------------------------------------------------------------------------------
# Runs only after a successful run. Errors are reported and change neither the exit code nor the status.

# The new archive is one of the KEEP; of the archives named before it, the newest KEEP - 1 stay and the
# older ones are deleted, oldest first. Archives named later than the new one (left by a clock that was
# once ahead) are neither deleted nor counted (amendment 19 B). Stops at the first deletion that fails,
# so it never deletes a newer archive in place of an older one. Prints how many it deleted, also when it
# stopped early.
prune_archives() {
    local path name pruned=0 failed=0 later=0 note=""
    local -a older=() sorted=()
    while IFS= read -r -d '' path; do
        name=${path##*/}
        [[ $name =~ $ARCHIVE_RE ]] || continue
        if [[ $name < $ARCHIVE_NAME ]]; then
            older+=("$name")
        elif [[ $name > $ARCHIVE_NAME ]]; then
            later=$((later + 1))
        fi
    done < <(find "$DEST_DIR" -mindepth 1 -maxdepth 1 -type f -name 'cracked-oura-*.tar.gpg' -print0)
    local count=${#older[@]}
    if ((count <= KEEP - 1)); then return 0; fi
    mapfile -t sorted < <(printf '%s\n' "${older[@]}" | sort)
    for name in "${sorted[@]}"; do
        if ((count <= KEEP - 1)); then break; fi
        path=$DEST_DIR/$name
        if [ -L "$path" ] || [ ! -f "$path" ] || ! rm -f -- "$path"; then
            warn "could not delete the old archive $path; pruning stopped."
            failed=1
            break
        fi
        count=$((count - 1))
        pruned=$((pruned + 1))
    done
    if ((later > 0)); then note=", plus $later named later than the new one (not counted)"; fi
    if ((pruned > 0)); then
        printf '%s: pruned %s old archive%s; %s kept%s\n' "$PROG" "$pruned" "$([ "$pruned" = 1 ] || echo s)" \
            "$((count + 1))" "$note"
    fi
    return "$failed"
}
prune_archives || warn "pruning old archives failed; the backup itself succeeded."

# --- 7. Off-machine copy ---------------------------------------------------------------------------
# Only the new archive, which is ciphertext. A failure keeps it here, deletes nothing and exits 3.
# The systemd unit's PATH may lack ~/.local/bin, hence the fallbacks.
if [ -n "$S3" ]; then
    # A snap (a link to /usr/bin/snap, or anything under /snap/) cannot start under no_new_privs, which the
    # backup unit sets. CRACKED_OURA_BACKUP_SNAP_ROOT replaces /snap for tests only.
    snap_root=${CRACKED_OURA_BACKUP_SNAP_ROOT:-/snap}
    is_snap() {
        local real
        real=$(readlink -f -- "$1") || return 1
        case $1/ in "$snap_root"/*) return 0 ;; esac
        case $real in "$snap_root"/* | */snap) return 0 ;; esac
        return 1
    }
    AWS=""
    snap_aws=""
    # The test-only CRACKED_OURA_BACKUP_AWS_FALLBACKS is split on spaces: paths with spaces are not supported.
    read -r -a aws_candidates <<<"${CRACKED_OURA_BACKUP_AWS_FALLBACKS-$HOME/.local/bin/aws /usr/local/bin/aws}"
    if on_path=$(command -v aws); then aws_candidates=("$on_path" "${aws_candidates[@]}"); fi
    for candidate in "${aws_candidates[@]}"; do
        [ -f "$candidate" ] && [ -x "$candidate" ] || continue
        if is_snap "$candidate"; then
            snap_aws=${snap_aws:-$candidate}
        else
            AWS=$candidate
            break
        fi
    done
    s3_rc=0
    if [ -n "$AWS" ]; then
        # Another backup of this data directory may start now; one sharing DEST still waits for the DEST
        # lock, which stays held: a concurrent run's KEEP pruning (KEEP=1) would otherwise delete this
        # archive while aws reads it. 900 + 30 seconds is less than DEST_LOCK_WAIT_S, so it waits, not fails.
        exec 9<&-
        # --foreground: Ctrl-C on a manual run reaches aws. 8<&-: aws and its children never hold the lock.
        timeout --foreground -k 30 900 "$AWS" s3 cp --only-show-errors -- "$ARCHIVE" "$S3$ARCHIVE_NAME" \
            </dev/null 8<&- || s3_rc=$?
    elif [ -n "$snap_aws" ]; then
        warn "the aws found ($snap_aws) is a snap, which cannot run under the backup timer; install the AWS CLI v2 into ~/.local/bin (docs/backup.md)."
        s3_rc=126
    else
        warn "the aws CLI is not installed (not on PATH, ~/.local/bin/aws or /usr/local/bin/aws)."
        s3_rc=127
    fi
    if ((s3_rc != 0)); then
        printf '%s: error: the archive is kept at %s; the S3 copy failed with exit %s.\n' "$PROG" "$ARCHIVE" "$s3_rc" >&2
        exit 3
    fi
    printf '%s: copied %s to %s\n' "$PROG" "$ARCHIVE_NAME" "$S3"
fi
