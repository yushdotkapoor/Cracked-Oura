# Backup of the data directory

`deploy/backup-data.sh` takes an encrypted backup of the Cracked Oura data directory. A systemd user
timer runs it once a day. It encrypts every archive to **your GPG public key**. The private key stays
on your Mac, so this server can write backups but cannot read them back. (Ring design v3, work package
WP-B and decision K 10.)

Owners set this up with step 3 of [setup.md](setup.md), whose scripts (new) do the steps below. This
page is the reference: what an archive holds, the same steps by hand, and what to do when it fails.

## What goes into an archive

| File | What it is |
|---|---|
| `oura_database.db` | the database, copied with SQLite's `VACUUM INTO` (a consistent snapshot taken in one read while the server runs, never a raw copy of the live file). It holds the steps and workouts from Apple Health too (setup.md 7.9) |
| `ring_keys.json` | the ring key(s), when present |
| `ring_devices.json` | the phone device tokens, when present |
| `auth.json` | the owner password hash and sessions |
| `instance_role` | the `live`/`scratch` marker, when present |
| `oura_config.json` | your settings (sync schedule and the rest) |
| `oura_dashboard.json` | the old web dashboard's layouts; no longer written, and skipped when it is not there |
| `pki/` | the remote-access files of `deploy/remote-access/oura-access.sh`, when present: its private CA **with the CA's private key**, `devices.map`, `access.env`, the server certificate and every device's key, certificate and password. The archive is encrypted to your key, so the CA key is as safe as the ring key next to it |

The backup reads `pki/` from `<data dir>/pki` only. `oura-access.sh` keeps it in
`~/.local/share/CrackedOura/pki` unless `CRACKED_OURA_PKI_DIR` is set, and it does so even when
`CRACKED_OURA_DATA_DIR` is set: it never reads that variable. With the default data directory the two
are the same, so `pki/` is in the archive. With another data directory, or a `CRACKED_OURA_PKI_DIR`
somewhere else, the remote-access files are not in the archive. The backup refuses (and writes nothing)
if `pki/` or anything in it is a symbolic link, anything but a regular file or directory, or not owned
by or not readable for you. It checks and copies `pki/` under `oura-access.sh`'s lock
(`pki/state.lock`), so it waits while that script is changing `pki/`, for up to 60 seconds, and then
fails. `oura-access.sh` refuses to change `pki/` as root; only its `install` runs with `sudo`.

Nothing else from the data directory is archived. In particular these are **not** in it:

- `import_retry/`, the copies of failed Oura exports, which you can request from Oura again;
- `oura_session.json` and `browsers/` (the Oura sign-in);
- `sync_logs/`, the last sync log each phone sent; the phone can send it again;
- `gesture_recordings/`, the motion recorded to tune the gestures; it is deleted after that (setup.md 7.8);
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
number from 1 to 999999; `S3` is set but malformed; the key is not in this account's keyring, is revoked or expired, or cannot
encrypt; `DEST` lies inside the data directory or inside the repository, or cannot be read, written or
created; the path of the data directory or of `DEST`, or `HOME`, contains a newline.

**Same disk.** The design (decision K 10) asks for a destination on another disk or machine: a disk
that fails takes the data directory and every archive on it along. When `DEST` is on the same
filesystem as the data directory (the default `~/backups/cracked-oura` usually is), both `--check` and
every run print a warning, and the status file says `"dest_same_filesystem": true`. The backup itself
still runs. Either set `DEST` to another disk, or copy the archives off this machine (step 6). A btrfs
subvolume of the data directory's filesystem counts as the same filesystem. Not detected: another
partition or LVM volume on the same physical disk. That gets no warning, but it fails with the disk too.

**Failures.** If any later step fails (exit code 1), the script removes its plaintext copies and the
partial archive, and leaves `backup_status.json` untouched.

**Status.** After each successful run the script writes `<data dir>/backup_status.json` atomically:

```json
{"last_ok_at_ms": 1796766092211, "archive": "cracked-oura-20261208T214132Z.tar.gpg", "dest_same_filesystem": true}
```

The server's status (WP1) and `cli ring status` (WP2b) read `last_ok_at_ms` from this file and warn
when the last success is older than 48 hours or missing. `dest_same_filesystem` is described under
"Same disk" above; neither of them shows it yet.

## One-time setup

Run these once. "Mac" is the machine that keeps the private key. "Server" is this machine, as the user
the `cracked-oura` service runs as.

### 1. Create the key (Mac)

Skip the first line if `gpg` is installed already:

```sh
brew install gnupg
gpg --quick-generate-key "Cracked Oura backup" default default never
gpg --fingerprint "Cracked Oura backup"
```

gpg asks for a passphrase. Pick a strong one and keep it in your password manager. The last command
prints the fingerprint: 40 hex characters in groups of four. Put them in the shell variable `FPR`:

```sh
FPR=$(gpg --with-colons --fingerprint "Cracked Oura backup" | awk -F: '$1 == "fpr" {print $10; exit}')
gpg --with-colons --list-keys "Cracked Oura backup" | grep -c '^pub:'
echo "$FPR" | grep -Ex '[0-9A-F]{40}'
```

The second line must print `1`: one key has that name. If it prints more, stop and ask. The third line
must print the same 40 characters as `gpg --fingerprint`, without the spaces; if it prints nothing,
`FPR` is not set. `FPR` holds only in this Terminal window: in a new one, run the first line again.
Every later command writes it as `"${FPR:?}"`: while `FPR` is empty, that stops the line with
`FPR: parameter null or not set` before anything is written.

### 2. Keep a copy of the private key off the Mac (Mac)

If the Mac is lost together with the key, no backup can ever be opened again. Export the private key
once, store the file in your password manager or on an offline USB stick, then delete it from disk:

```sh
( umask 077; gpg --armor --export-secret-keys "${FPR:?}" > cracked-oura-backup-SECRET.asc )
head -1 cracked-oura-backup-SECRET.asc
```

The second line must print `-----BEGIN PGP PRIVATE KEY BLOCK-----`. If it prints nothing, nothing was
exported: check `FPR` (step 1).

Store the file somewhere safe, then delete it:

```sh
rm cracked-oura-backup-SECRET.asc
```

The file is protected by the passphrase; `umask 077` also gives it mode 0600, so other accounts on the
Mac cannot read it while it is on disk.

The code blocks for the Mac on this page hold no `# …` comments on purpose: zsh, the Mac's shell, does
not take `#` as a comment where you type or paste commands, so a comment there breaks the line.

Store the revocation certificate the same way. This prints its path:

```sh
ls ~/.gnupg/openpgp-revocs.d/"${FPR:?}".rev
```

### 3. Copy the public key to the server and import it

On the Mac:

```sh
gpg --armor --export "${FPR:?}" > cracked-oura-backup.pub.asc
scp cracked-oura-backup.pub.asc <server>:
```

On the server:

```sh
gpg --import ~/cracked-oura-backup.pub.asc
FPR=$(gpg --with-colons --fingerprint "Cracked Oura backup" | awk -F: '$1 == "fpr" {print $10; exit}')
gpg --with-colons --list-keys "Cracked Oura backup" | grep -c '^pub:'     # must print: 1
gpg --fingerprint "${FPR:?}"          # must show the same 40 characters as on the Mac
gpg --list-secret-keys "${FPR:?}"     # must print an error: there is no private key here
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
( umask 077; printf 'RECIPIENT=%s\nDEST=%s\n' "${FPR:?}" "$HOME/backups/cracked-oura" > "$DATA/backup.conf" )
cd ~/Oura                            # the checkout the service runs from (~/Oura on this machine)
deploy/backup-data.sh --check
```

`FPR` is the one set in step 3, in this terminal. Replace `$HOME/backups/cracked-oura` with a directory
on another disk if this machine has one (see "Same disk" above).

`backup.conf` holds up to four settings, one per line:

- `RECIPIENT` is required. It must be the full fingerprint; spaces as gpg prints them are fine.
- `DEST` is optional and defaults to `~/backups/cracked-oura`. It must be an absolute path or start
  with `~/`, and must lie outside the data directory and outside the repository.
- `KEEP` is optional and defaults to 30: how many archives to keep (a whole number from 1 to 999999).
  An empty `KEEP=` also means 30. See "Old archives".
- `S3` is optional: an S3 location each new archive is also uploaded to. See "Off-machine copy to S3".

The file is never run as shell code, so `$HOME` in it is not expanded. It must be owned by you and not
writable by others.

`--check` validates all of this and prints the recipient, the destination and `KEEP` without writing
anything. It checks that `DEST` can be read and written (or, if it does not exist yet, created), and
says when an existing `DEST` that others can read will be tightened to mode 0700 by the first run. It
also warns if the private key is in this keyring, and if `DEST` is on the data directory's filesystem.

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
units were installed from (`~/Oura`), so updating that checkout keeps it current. Logs:
`journalctl --user -u cracked-oura-backup`.

### 6. Get the archives off this machine

The design asks for a destination on a different disk or machine. Sync `~/backups/cracked-oura`
somewhere else, for example from the Mac:

```sh
rsync -a --ignore-existing --exclude '.*' <server>:backups/cracked-oura/ ~/CrackedOuraBackups/
```

`--exclude '.*'` skips the partial file of a backup that is still running. Because the archives land
next to the private key, this is also where you test a restore.

#### Off-machine copy to S3 (optional)

With `S3` set in `backup.conf`, every run also uploads the one archive it just wrote to that location,
with `aws s3 cp`. Only that new `.tar.gpg` is sent, and it is encrypted to your key, whose private half
is not on the server, so the bucket only ever holds ciphertext. Add one line (your bucket and prefix in
place of these):

```sh
printf 'S3=%s\n' 's3://<bucket>/<prefix>/' >> "$DATA/backup.conf"
deploy/backup-data.sh --check          # prints "ok: copies each new archive to s3://…"
```

- The value must be `s3://<bucket>/` or `s3://<bucket>/<prefix>/`: a lower-case bucket name, a prefix of
  letters, digits, `.`, `_`, `-` and `/`, ending in `/`, without spaces, quotes or `..`. Anything else
  is refused before the run writes anything.
- **Not the snap.** The backup timer's unit sets `NoNewPrivileges`, and a snap cannot start under it,
  so the script refuses an `aws` that is a snap (`/snap/bin/aws`) and says so. Install AWS's own CLI v2
  for your user instead, from AWS's "Installing or updating the latest version of the AWS CLI" page
  (Linux, x86_64 or aarch64): after unzipping its installer, run
  `./aws/install -i ~/.local/aws-cli -b ~/.local/bin`. The script uses the first `aws` that is not a
  snap: the one on `PATH`, else `~/.local/bin/aws`, else `/usr/local/bin/aws`.
- It uses your default AWS profile (`aws configure`, as the user the timer runs as); the script never
  reads the credentials itself. For the upload the profile needs only `s3:PutObject` on that prefix.
- **Check it the way the timer runs it**, not from your shell (whose `PATH` and privileges differ):

  ```sh
  systemctl --user start cracked-oura-backup.service
  journalctl --user -u cracked-oura-backup -n 20     # ends with "copied cracked-oura-….tar.gpg to s3://…"
  ```
- If the upload fails, times out (15 minutes) or no usable `aws` is found, the local archive stays,
  nothing is deleted, the run prints `the archive is kept at <path>; the S3 copy failed with exit <n>.`
  and exits with code 3. `backup_status.json` still records the local archive, and `deploy/update.sh`
  treats exit 3 as a warning, not as a failed backup. The next run uploads only its own archive, so copy
  a missed one by hand if you need it.
- The script never deletes anything in S3. Let the bucket expire old archives with a lifecycle rule on
  that prefix, for example "expire current versions after 14 days" (and, if versioning is on, also
  noncurrent versions). Let the same rule also "delete incomplete multipart uploads" after a day or so:
  an upload cut off by the timeout leaves parts that are billed but not listed. Keep the objects in **S3 Standard**: for a retention this short it is the
  cheapest class, as Standard-IA and Glacier Instant/Flexible Retrieval bill a minimum of 30 or 90 days
  per object.

**Restore from S3** (on the Mac, where the private key is), with the archive's name in place of
`cracked-oura-<time>.tar.gpg`. This needs the `aws` CLI there too, with credentials allowed
`s3:ListBucket` on the bucket (for the listing) and `s3:GetObject` on the prefix:

```sh
aws s3 ls s3://<bucket>/<prefix>/                      # pick the newest name
aws s3 cp s3://<bucket>/<prefix>/cracked-oura-<time>.tar.gpg ~/CrackedOuraBackups/
```

Then decrypt and check it exactly as in "Test a restore" below.

## Test a restore (Mac)

In Terminal, from the root of the repository's clone on the Mac, with the newest archive in place of
`cracked-oura-<time>.tar.gpg`:

```sh
set -o pipefail
R=$(mktemp -d)
gpg --decrypt ~/CrackedOuraBackups/cracked-oura-<time>.tar.gpg | tar -x -f - -C "$R" && echo "both succeeded"
ls -l "$R"
test -s "$R/oura_database.db" && sqlite3 "$R/oura_database.db" "pragma integrity_check"
python3 -c 'import hashlib, json, sys
for serial, ring in json.load(open(sys.argv[1]))["rings"].items():
    print(serial, hashlib.sha256(bytes.fromhex(ring["key_hex"])).hexdigest()[:16])' "$R/ring_keys.json"
```

`set -o pipefail` (zsh and bash both have it) makes the `gpg … | tar …` line fail when `gpg` fails, not
only when `tar` does. `mktemp -d` makes a private (0700) temporary directory.

**Pass:** `both succeeded`, then `ls -l` lists `oura_database.db`, then `ok`. If `both succeeded` or `ok`
is missing, the restore failed, whatever the other lines printed: this archive does not count as
restored. Send what `gpg`, `tar` or `sqlite3` printed: only the lines of the block above, never the
output of `show-key` below. (Without `pipefail` and the `test -s`, a `gpg` that cannot decrypt, for
example an archive made for another key, still ends in `ok`: `sqlite3` creates an empty database and
finds nothing wrong with it.)

**The key lines.** The Python line prints each ring serial with the fingerprint of its key, not the key
itself. The fingerprint must equal the one on the `key` line of `backend/venv/bin/python -m
backend.src.cli ring status` on the server (`key             fingerprint <16 hex characters>; …`).

- Until the reset-day wizard's step P3 has saved the ring's key on the server, `ring status` says `key
  none stored on this server` (or lists no ring), the archive has no `ring_keys.json`, and the Python
  line ends with `FileNotFoundError`. That is expected then, and only then; so is `show-key`'s `No key
  is stored for ring <serial>.` below.
- Once `ring status` shows a `key fingerprint …` line, test an archive made after it. A missing
  `ring_keys.json`, a serial missing from the Python line's output, or another fingerprint is then a
  failed test: the archives do not hold the ring's key. Stop and ask.
  [setup.md](setup.md) step 6.10 runs this test with the key lines after the switch-over.

**Last, the design's own check, `cli ring show-key`.** It prints the ring's key **in clear**: never
paste, send or photograph its output; only compare it with your written copy. It needs the backend's
venv on the Mac (the optional setup in [dev/mac-first-build.md](dev/mac-first-build.md) section 1); without it,
it only prints that `backend/venv/bin/python` does not exist, and the Python line above is the check.
Put the ring's serial in place of `<serial>`, and type it again when asked:

```sh
CRACKED_OURA_DATA_DIR="$R" backend/venv/bin/python -m backend.src.cli ring show-key <serial>
```

The fingerprint it prints must equal the `key` line's, and the key must equal your written copy. Run it
before `rm -rf`: once `$R` is gone, it creates an empty data directory there and answers `No key is
stored`.

Then, whatever the lines above printed, delete the restored files, which are plaintext health data:

```sh
rm -rf "$R"
```

**Setup ends here.** Nothing below is a setup step. Restoring onto the server is on its own page,
[disaster-restore.md](disaster-restore.md), and only for after the server's disk is lost, or when you
are asked to after `deploy/update.sh` stopped with exit 3 ([setup.md](setup.md) step 7.1): never as a
test.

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
rm -rf "$D"
```

(`-n 0` instead of `-n auto` runs them one at a time in one process, for debugging.)

The tests run the script on scratch data directories under `/tmp`. They use a made-up key pair in a
temporary `GNUPGHOME`: the "server" keyring holds only the public half, the "owner" keyring holds the
private half. They check that:

- each archive decrypts with the owner key only;
- it holds exactly the seven files and the `pki/` directory listed above, with `import_retry/`, the
  Oura sign-in and logs left out, and `pki/` comes back with the same contents and file modes;
- the database passes `integrity_check` and its rows equal the source;
- the snapshot includes transactions committed to a WAL that a raw file copy would lose, and leaves out
  uncommitted ones;
- the snapshot waits for a write lock instead of failing, and finishes while another connection
  commits every 100 ms;
- `DEST` on the data directory's filesystem, or in a btrfs subvolume of it, is warned about (in
  `--check`, the run and the status), and `DEST` on another filesystem is not;
- `pki/` is checked and copied only while `oura-access.sh` does not hold its lock, and an unreadable
  entry in it is refused with the `find … -execdir chown -h` line that fixes it;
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

Run these on the server after setup, from the checkout the service runs from (`~/Oura`), with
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

3. **A restore, on the Mac.** Follow "Test a restore" above: `both succeeded`, then `ok`. Once the
   wizard has saved a key, also the key lines: the fingerprint matches the `key` line of `cli ring
   status` ([setup.md](setup.md) step 6.10).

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
| `SQLite snapshot (VACUUM INTO) … failed` | the database was locked for over 5 minutes or is damaged; check the journal of `cracked-oura` |
| `…/pki … symbolic link` / `not a regular file or directory` | move that entry out of `pki/` (or make `pki/` a real directory again) |
| `… is not owned by or not readable for <you>, so pki/ cannot be backed up` | root-owned files left by an older `oura-access.sh` run with `sudo`: run the line the message prints, `cd -- <pki> && [ "$(pwd -P)" = <pki> ] && sudo find . -xdev -user 0 \( -type d -o -links 1 \) -execdir chown -h -- <you>: {} +`, with `<pki>` the real path of `pki/`. Not `chown -R`: as root, a hard link in `pki/` would hand you any root-owned file. The `pwd -P` check and `-execdir` keep `find` and `chown` from following a link out of `pki/`. If anything root owns with more than one link is left after that, stop and look at it; do not chown it |
| `oura-access.sh has held …/pki/state.lock for 60 seconds` | an `oura-access.sh` command is still running or hangs; let it finish, then run the backup again |
| `S3 in … must look like s3://<bucket>/` | fix the `S3=` line: lower-case bucket, ending in `/`; see "Off-machine copy to S3" |
| `the aws on PATH is a snap (…)` | install AWS's CLI v2 into `~/.local/bin`; see "Off-machine copy to S3" |
| `the archive is kept at …; the S3 copy failed with exit <n>` (exit code 3) | the local backup is fine. 126: only a snap `aws` was found; 127: no `aws` found; 124 or 137: the upload took over 15 minutes; other codes: see the lines `aws` printed just before (credentials, network, bucket policy) |
| warning: `on the same filesystem as the data directory` | set `DEST` to another disk, or copy the archives off this machine (step 6) |
