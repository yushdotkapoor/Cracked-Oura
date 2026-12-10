# Backup of the data directory

`deploy/backup-data.sh` takes an encrypted backup of the Cracked Oura data directory. A systemd user
timer runs it once a day. It encrypts every archive to **your GPG public key**. The private key stays
on your Mac, so this server can write backups but cannot read them back. (Ring design v3, work package
WP-B and decision K 10.)

## What goes into an archive

| File | What it is |
|---|---|
| `oura_database.db` | the database, copied with SQLite's online backup API (a consistent snapshot taken while the server runs, never a raw copy of the live file) |
| `ring_keys.json` | the ring key(s), when present |
| `ring_devices.json` | the phone device tokens, when present |
| `auth.json` | the dashboard password hash and sessions |
| `instance_role` | the `live`/`scratch` marker, when present |
| `oura_config.json` | your settings (sync schedule and the rest) |
| `oura_dashboard.json` | your custom dashboards |

Nothing else from the data directory is archived. In particular these are **not** in it:

- `import_retry/`, the copies of failed Oura exports, which you can request from Oura again;
- `oura_session.json` and `browsers/` (the Oura sign-in);
- logs, lock files, `backup.conf` and `backup_status.json`.

Each archive is `DEST/cracked-oura-<UTC time>.tar.gpg`: a `tar` of the files above, compressed and
encrypted by `gpg`. The default `DEST` is `~/backups/cracked-oura`, created with mode 0700; each archive
has mode 0600. After each successful run the script keeps the newest `KEEP` archives (30 unless
`backup.conf` says otherwise) and deletes older ones; see "Old archives" below.

**Plaintext.** The database snapshot and the file copies exist only in a private directory
(mode 0700) inside the data directory. That directory is removed when the script exits. A run killed
with SIGKILL can't clean up after itself, so the next run removes what it left: its private directory,
its status temp file and its partial archive, each matched by its exact name. `tar` streams straight
into `gpg`, so the only file written outside the data directory is ciphertext.

**One writer at a time.** A run locks its data directory (a second run of the same data directory
fails at once) and then `DEST`. Data directories that share a `DEST` wait for each other for up to 20
minutes. An existing archive is never replaced: on a name clash the run waits for the next second,
and if the name is still taken it fails.

**Refusals.** The script refuses and writes nothing at all (exit code 2) in these cases:
`backup.conf` is missing; `RECIPIENT` is unset or is not a full fingerprint; `KEEP` is not a whole
number from 1; the key is not in this account's keyring, is revoked or expired, or cannot encrypt;
`DEST` lies inside the data directory or inside the repository, or cannot be read, written or created;
the data directory's path contains a newline.

**Failures.** If any later step fails (exit code 1), the script removes its plaintext copies and the
partial archive, and leaves `backup_status.json` untouched.

**Status.** After each successful run the script writes `<data dir>/backup_status.json` atomically:

```json
{"last_ok_at_ms": 1796766092211, "archive": "cracked-oura-20261208T214132Z.tar.gpg"}
```

The server's status (WP1) and `cli ring status` (WP2b) read this file and warn when the last success is
older than 48 hours or missing.

## One-time setup

Run these once. "Mac" is the machine that keeps the private key. "Server" is this machine, as the user
the `cracked-oura` service runs as.

### 1. Create the key (Mac)

```sh
brew install gnupg                     # if gpg is not installed yet
gpg --quick-generate-key "Cracked Oura backup" default default never
gpg --fingerprint "Cracked Oura backup"
```

gpg asks for a passphrase. Pick a strong one and keep it in your password manager. The last command
prints the fingerprint: 40 hex characters in groups of four. Below, `FPR` stands for those
40 characters.

### 2. Keep a copy of the private key off the Mac (Mac)

If the Mac is lost together with the key, no backup can ever be opened again. Export the private key
once, store the file in your password manager or on an offline USB stick, then delete it from disk:

```sh
( umask 077; gpg --armor --export-secret-keys FPR > cracked-oura-backup-SECRET.asc )   # file mode 0600
# store it somewhere safe, then:
rm cracked-oura-backup-SECRET.asc
```

The file is protected by the passphrase; `umask 077` also keeps other accounts on the Mac from reading
it while it is on disk.

Store `~/.gnupg/openpgp-revocs.d/FPR.rev` (the revocation certificate) the same way.

### 3. Copy the public key to the server and import it

On the Mac:

```sh
gpg --armor --export FPR > cracked-oura-backup.pub.asc
scp cracked-oura-backup.pub.asc <server>:
```

On the server:

```sh
gpg --import ~/cracked-oura-backup.pub.asc
gpg --fingerprint FPR          # must show the same 40 characters as on the Mac
gpg --list-secret-keys FPR     # must print an error: there is no private key here
rm ~/cracked-oura-backup.pub.asc
```

You don't need to set trust on the key: the script names it by its full fingerprint, and that is the
trust decision (`gpg --trust-model always`). The script runs gpg with `--no-options`, so this account's
`gpg.conf` is not read at all: nothing in it can add a recipient (`recipient`, `hidden-recipient`,
`recipient-file`, `encrypt-to`, …) or swap one (a `group` named like the fingerprint). Every archive is
encrypted to that one key and no other. The key must be in this account's keyring (`$GNUPGHOME`, else
`~/.gnupg`), which is where the `gpg --import` above puts it.

### 4. Set the fingerprint and the destination (server)

```sh
DATA=${CRACKED_OURA_DATA_DIR:-$HOME/.local/share/CrackedOura}
( umask 077; printf 'RECIPIENT=%s\nDEST=%s\n' FPR "$HOME/backups/cracked-oura" > "$DATA/backup.conf" )
cd ~/Oura-live                       # the checkout the service runs from (deploy/update-live.sh)
deploy/backup-data.sh --check
```

`backup.conf` holds up to three settings, one per line:

- `RECIPIENT` is required. It must be the full fingerprint; spaces as gpg prints them are fine.
- `DEST` is optional and defaults to `~/backups/cracked-oura`. It must be an absolute path or start
  with `~/`, and must lie outside the data directory and outside the repository.
- `KEEP` is optional and defaults to 30: how many archives to keep (a whole number from 1 to 999999).
  An empty `KEEP=` also means 30. See "Old archives".

The file is never run as shell code, so `$HOME` in it is not expanded. It must be owned by you and not
writable by others.

`--check` validates all of this and prints the recipient, the destination and `KEEP` without writing
anything. It checks that `DEST` can be read and written (or, if it does not exist yet, created), and
says when an existing `DEST` that others can read will be tightened to mode 0700 by the first run. It
also warns if the private key is in this keyring.

### 5. First backup, then the timer (server)

```sh
deploy/backup-data.sh               # one backup now
cat "$DATA/backup_status.json"

mkdir -p ~/.config/systemd/user
for u in cracked-oura-backup.service cracked-oura-backup.timer; do
    sed "s|@REPO@|$PWD|g" deploy/systemd/$u > ~/.config/systemd/user/$u
done
systemctl --user daemon-reload
systemctl --user enable --now cracked-oura-backup.timer
systemctl --user list-timers cracked-oura-backup.timer
sudo loginctl enable-linger "$USER"     # once: user timers then run while you are logged out
```

Without lingering, systemd stops your user timers when your last session ends, and no backup runs
until you log in again. `loginctl show-user "$USER" -p Linger` prints `Linger=yes` once it is on (the
`cracked-oura` service needs it too, so it may be on already).

The timer runs at 04:30 local time, plus up to 10 minutes of random delay. If the machine was off at
that time, it runs as soon as possible afterwards. The service runs the script from the checkout the
units were installed from, so `deploy/update-live.sh` keeps it current. Logs:
`journalctl --user -u cracked-oura-backup`.

### 6. Get the archives off this machine

The design asks for a destination on a different disk or machine. Sync `~/backups/cracked-oura`
somewhere else, for example from the Mac:

```sh
rsync -a --ignore-existing --exclude '.*' <server>:backups/cracked-oura/ ~/CrackedOuraBackups/
```

`--exclude '.*'` skips the partial file of a backup that is still running. Because the archives land
next to the private key, this is also where you test a restore.

## Test a restore (Mac)

```sh
R=$(mktemp -d)                                   # private (0700) temporary directory
gpg --decrypt ~/CrackedOuraBackups/cracked-oura-<time>.tar.gpg | tar -x -f - -C "$R"
ls -l "$R"
sqlite3 "$R/oura_database.db" "pragma integrity_check"      # must print: ok
python3 -c 'import hashlib, json, sys
for serial, ring in json.load(open(sys.argv[1]))["rings"].items():
    print(serial, hashlib.sha256(bytes.fromhex(ring["key_hex"])).hexdigest()[:16])' "$R/ring_keys.json"
rm -rf "$R"                                      # the restored files are plaintext health data
```

The Python line prints each ring serial with the fingerprint of its key, not the key itself. It must
match the fingerprint the server shows. Skip it while there is no `ring_keys.json`.

The design's own check uses `cli ring show-key`, from a checkout of this repository with its venv,
before the `rm -rf`: `CRACKED_OURA_DATA_DIR="$R" backend/venv/bin/python -m backend.src.cli ring show-key
<serial>`. Type the serial when asked. It prints the key in clear with its fingerprint, which must be
the live one.

## Restore onto the server (after losing its disk)

```sh
systemctl --user stop cracked-oura
DATA=${CRACKED_OURA_DATA_DIR:-$HOME/.local/share/CrackedOura}
[ -e "$DATA" ] && mv "$DATA" "$DATA.old-$(date +%Y%m%d)"      # keep whatever is left
mkdir -m 700 "$DATA"
echo "$DATA"                                                    # the path to use on the Mac
```

Decrypt on the Mac and unpack over ssh, with `SERVER_DATA` set to the path the server printed:

```sh
SERVER_DATA=<the path printed by echo "$DATA" on the server>
gpg --decrypt cracked-oura-<time>.tar.gpg | ssh <server> "tar -x -f - -C '$SERVER_DATA'"
```

Then, on the server:

```sh
chmod 600 "$DATA"/*
systemctl --user start cracked-oura
```

Write `backup.conf` again (step 4). Sign in to Oura again in the dashboard. Settings and dashboards
come back from the archive with everything else.

## Old archives

After each **successful** run, the script deletes the oldest archives in `DEST` until `KEEP` remain
(default 30, so about a month of daily backups). Each archive is roughly the compressed size of the
database. The rules:

- Only regular files named exactly `cracked-oura-<8 digits>T<6 digits>Z.tar.gpg` are counted or
  deleted. Anything else in `DEST` (your own files, symbolic links, directories) is left alone, with
  one exception: the partial archive of a run that was killed. The next run deletes it before it
  writes, matched by its exact name, `.cracked-oura-<time>.tar.gpg.partial.<6 letters or digits>`, and
  only if it is a regular file.
- Order is by name, which is the UTC time of the backup. The archive just written is never deleted, and
  neither is an archive named later than it (one left by a clock that was once ahead). Later-named
  archives are neither deleted nor counted toward `KEEP`: of the archives named before the one just
  written, the newest `KEEP` − 1 stay. So `KEEP` correctly named archives remain, plus any later-named
  ones.
- A failed run deletes nothing, so failing backups never eat into the archives you have.
- If a deletion fails, the script prints a warning and stops pruning; it still prints how many archives
  it had deleted before that, if any. The backup still counts as successful.
- Two data directories that share one `DEST` share its `KEEP` too. Give each its own `DEST` to keep
  `KEEP` archives of each.

To keep more history, raise `KEEP` in `backup.conf`. Your off-machine copy (step 6) has its own
retention: `rsync --ignore-existing` there never deletes anything.

## Verify

**Testing safely.** Every command you run to try the script, gpg or a restore on test data must set
`GNUPGHOME` explicitly to a throwaway directory under `/tmp` (for example
`export GNUPGHOME=$(mktemp -d /tmp/gnupg-test.XXXXXX)`), and `CRACKED_OURA_DATA_DIR` to a scratch data
directory. Setting `HOME` alone is not enough: gpg then takes `$HOME/.gnupg` for its default home and
talks to your real gpg-agent. The automated tests below must set `GNUPGHOME` for every gpg they run, and
they refuse to run otherwise.

### Automated (throwaway keys, no real data)

```sh
D=$(mktemp -d /tmp/oura-tests.XXXXXX)
CRACKED_OURA_DATA_DIR=$D/data HOME=$D/home GNUPGHOME=$D/gpg backend/venv/bin/python -m pytest backend/tests/test_backup_data.py -n auto
```

(`-n 0` instead of `-n auto` runs them one at a time in one process, for debugging.)

The tests run the script on scratch data directories under `/tmp`. They use a made-up key pair in a
temporary `GNUPGHOME`: the "server" keyring holds only the public half, the "owner" keyring holds the
private half. They check that:

- each archive decrypts with the owner key only;
- it holds exactly the seven files listed above, with `import_retry/`, the Oura sign-in and logs left
  out;
- the database passes `integrity_check` and its rows equal the source;
- the snapshot includes transactions committed to a WAL that a raw file copy would lose, and leaves out
  uncommitted ones;
- the snapshot waits for a write lock instead of failing;
- file modes are 0700 for the destination and 0600 for archives and the status file;
- the status file has its exact format;
- each archive is encrypted to the pinned key only: not to another key with the same user id, and not to
  a key that `gpg.conf` adds or swaps in;
- the archive name is the UTC time, whatever the local time zone;
- `cli ring show-key` run on a restored directory prints the key with its fingerprint;
- every refusal writes nothing and keeps the old status;
- every later failure (a damaged snapshot, `tar` or `gpg` failing, a failure after the archive is
  stored) exits non-zero, keeps the old status and leaves no plaintext or partial file;
- `KEEP` pruning, the clean-up after a killed run, the DEST lock, and that an existing archive is never
  replaced;
- the tests' own guard: no gpg and no script run without `GNUPGHOME` set to a path under `/tmp`.

### By hand, with your key (the design's acceptance checks)

Run these on the server after setup, from the live checkout, with
`DATA=${CRACKED_OURA_DATA_DIR:-$HOME/.local/share/CrackedOura}`.

1. **A run started by the timer.** The day after enabling the timer:

   ```sh
   systemctl --user show cracked-oura-backup.timer -p LastTriggerUSec
   journalctl --user -u cracked-oura-backup --since "-1 day"
   cat "$DATA/backup_status.json"; ls -l ~/backups/cracked-oura
   ```

   The journal shows `backup-data: wrote …` at the timer's last trigger time. The status file names
   that archive, and its `last_ok_at_ms` is just after that time.

2. **A wrong recipient fails and keeps the old status time.**

   ```sh
   saved=$(cat "$DATA/backup.conf"); before=$(cat "$DATA/backup_status.json")
   printf 'RECIPIENT=%s\n' 0000000000000000000000000000000000000000 > "$DATA/backup.conf"
   deploy/backup-data.sh; echo "exit $?"          # refused, exit 2
   [ "$(cat "$DATA/backup_status.json")" = "$before" ] && echo "status kept its old time"
   printf '%s\n' "$saved" > "$DATA/backup.conf"
   deploy/backup-data.sh --check                  # ok again
   ```

3. **A restore on the Mac.** Follow "Test a restore" above: `integrity_check` prints `ok`, and the key
   fingerprint matches the live one.

## When it fails

| Message | Fix |
|---|---|
| `no …/backup.conf` or `RECIPIENT is not set` | step 4 |
| `KEEP … must be a whole number` | write `KEEP=` followed by a number from 1 to 999999, or remove the line for 30 |
| `must be the full fingerprint` | use the 40 characters from `gpg --fingerprint`, not a short key id or e-mail address |
| `not in the GnuPG keyring` | step 3, as the user the service runs as |
| `revoked` / `has expired` / `no usable encryption key` | make a new key (step 1) and update `RECIPIENT` |
| `inside the data directory` / `inside the repository` | choose another `DEST` |
| `writable by other users` | `chmod 600 backup.conf` or `chmod 700 DEST` |
| `is not writable` / `is not readable` / `cannot create DEST` | `chmod 700 DEST`, fix the permissions of its parent, or choose another `DEST` |
| `another backup … is running` | wait for it to finish |
| `SQLite online backup … failed` | the database was locked for over 5 minutes or is damaged; check the journal of `cracked-oura` |
