# Backup of the data directory

`deploy/backup-data.sh` takes an encrypted backup of the Cracked Oura data directory. A systemd user
timer runs it once a day. It encrypts every archive to **your GPG public key**. The private key stays
on your Mac, so this server can write backups but cannot read them back. (Ring design v3, work package
WP-B and decision K 10.)

## What goes into an archive

| File | What it is |
|---|---|
| `oura_database.db` | the database, copied with SQLite's `VACUUM INTO` (a consistent snapshot taken in one read while the server runs, never a raw copy of the live file) |
| `ring_keys.json` | the ring key(s), when present |
| `ring_devices.json` | the phone device tokens, when present |
| `auth.json` | the dashboard password hash and sessions |
| `instance_role` | the `live`/`scratch` marker, when present |
| `oura_config.json` | your settings (sync schedule and the rest) |
| `oura_dashboard.json` | your custom dashboards |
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
number from 1 to 999999; the key is not in this account's keyring, is revoked or expired, or cannot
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
prints the fingerprint: 40 hex characters in groups of four. Below, `FPR` stands for those
40 characters.

### 2. Keep a copy of the private key off the Mac (Mac)

If the Mac is lost together with the key, no backup can ever be opened again. Export the private key
once, store the file in your password manager or on an offline USB stick, then delete it from disk:

```sh
( umask 077; gpg --armor --export-secret-keys FPR > cracked-oura-backup-SECRET.asc )
```

Store the file somewhere safe, then delete it:

```sh
rm cracked-oura-backup-SECRET.asc
```

The file is protected by the passphrase; `umask 077` also gives it mode 0600, so other accounts on the
Mac cannot read it while it is on disk.

The code blocks for the Mac on this page hold no `# …` comments on purpose: zsh, the Mac's shell, does
not take `#` as a comment where you type or paste commands, so a comment there breaks the line.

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
cd ~/Oura                            # the checkout the service runs from (~/Oura on this machine)
deploy/backup-data.sh --check
```

Replace `$HOME/backups/cracked-oura` with a directory on another disk if this machine has one (see
"Same disk" above).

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
  [ring-live-setup.md](ring-live-setup.md) step 11 runs this test with the key lines after the
  switch-over.

**Last, the design's own check, `cli ring show-key`.** It prints the ring's key **in clear**: never
paste, send or photograph its output; only compare it with your written copy. It needs the backend's
venv on the Mac (the optional setup in [mac-first-build.md](mac-first-build.md) section 1); without it,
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
set -o pipefail
gpg --decrypt cracked-oura-<time>.tar.gpg | ssh <server> "tar -x -f - -C '$SERVER_DATA'" && echo "both succeeded"
```

`set -o pipefail` (zsh, the Mac's shell, and bash both have it) makes the line fail when `gpg` fails as
well as when `tar` does. **Pass:** it ends with `both succeeded`. If it doesn't, don't start the
service: stop and send what `gpg` or `tar` printed.

Then, on the server, from the checkout (`cd ~/Oura`). The first line sets `DATA` again, for a new
ssh session:

```sh
DATA=${CRACKED_OURA_DATA_DIR:-$HOME/.local/share/CrackedOura}
chmod -R u=rwX,go= "$DATA"          # directories 0700, files 0600, as the script and oura-access.sh make them
ls -A "$DATA" "$DATA/pki"           # pki/ is there when the archive has it (see below)
test -s "$DATA/oura_database.db" && sqlite3 "$DATA/oura_database.db" "pragma integrity_check"     # must print: ok
```

If `integrity_check` prints anything but `ok`, or nothing, don't start the service: try the next older
archive, never on top of this one. Move the failed restore aside first, so that the next archive goes
into an empty directory:

```sh
mv "$DATA" "$DATA.failed-$(date +%Y%m%d-%H%M%S)" && mkdir -m 700 "$DATA" && ls -A "$DATA" && echo "empty again"
```

**Pass:** `empty again`, with no file listed before it. Then run the Mac line above again with the older
archive, and this step again. Once a restore has passed, delete the failed ones, which hold plaintext
health data: `rm -rf "$DATA".failed-*`.

**Revoke again what you revoked after the archive was made.** The archive brings back `pki/devices.map`,
`ring_devices.json` and `auth.json` as they were on its date. A phone or browser certificate you
revoked after that date is on the list again, its ring token is active again, and `install` (below)
would put that old list into nginx. Do this before you start the service and before any `install`:

```sh
deploy/remote-access/oura-access.sh list                       # the certificates nginx will accept
backend/venv/bin/python -m backend.src.cli ring list-devices   # the ring device tokens: active or revoked
```

For each name on these lists that you revoked after the archive's date (your own notes; if the old data
directory survived, `ls "$DATA.old-<date>/pki/devices/revoked"` shows every revoked certificate, with
the time it was revoked at the end of its name):

```sh
deploy/remote-access/oura-access.sh revoke-device <name>       # not with sudo: it refuses to run as root
```

Run both list commands again: each such name is gone from the first list and `revoked …` in the second.
Then sign out every session the archive brought back. If you changed the dashboard password after the
archive's date, the old one is back: set it again with `backend/venv/bin/python -m backend.src.cli
set-password`, which signs out every session as well. Otherwise:

```sh
backend/venv/bin/python -m backend.src.cli revoke-sessions
systemctl --user start cracked-oura
```

Write `backup.conf` again (step 4) and run a backup (step 5): `backup_status.json` is not in the archive,
so until then the server reports no successful backup, and the ring app's pairing wizard stops at its
first step. Sign in to Oura again in the dashboard. Settings and dashboards come back from the archive
with everything else.

**Remote access (`pki/`).** The archive brings back the CA that `oura-access.sh` made, with its private
key, the device list and every device's certificate. **Do not run `oura-access.sh init` before `pki/` is
back:** with no CA there, `init` makes a new one, and nginx then accepts none of your devices, nor the
ring app, which pins the CA from its pairing bundle. With `pki/` restored, and the revocations above
done:

- if nginx on this machine survived (only the data disk was lost), there is nothing more to do: nginx
  keeps its own copy of the newer list. The next `install` (after an `add-device`, for example) puts
  the list from `pki/` in, which is why the revocations above come first;
- if the machine was set up again, install nginx and run `sudo deploy/remote-access/oura-access.sh
  install`: it copies the CA, the server certificate and `devices.map` from `pki/` into nginx.

Archives made before `pki/` was added to the backup don't have it. Then, if `$DATA.old-<date>/pki`
survived, copy it back before anything else: `cp -a "$DATA.old-<date>/pki" "$DATA/"`. If it is gone too,
there is no way around a new CA: `oura-access.sh init`, a new key for every device (`add-device`), and a
new pairing bundle for the ring app (`add-app` under a new name), imported on the app's Server tab.

**Ring data newer than the archive is lost.** The phone deletes each batch as soon as the server has
answered 200 for it. So the batches the server stored after the archive was made are in neither the
archive nor the phone, and the restored server never sees them. Only the ring may still hold those
records, and the app cannot fetch them again: it keeps its own place in the ring's history and only
moves forward. A way for the app to resume from what the server has (re-adopting the ring, planned as
WP-R) does not exist yet. Count the records between the archive's time and the loss as gone, and
restore the newest archive you have. If the phone changed time zone during the lost stretch, later
readings may show in the old zone's local time until the phone's next zone change.

With an archive from before the app registered the ring (such as the one from
[ring-live-setup.md](ring-live-setup.md) step 10), that is every ring reading the server had, not only
those after the archive: the server stores nothing for a ring before its registration. That is why step
11 there takes a backup right after the first sync. The time zones go the other way here: the restored
server knows no zone of the ring until the app registers it again, and then takes the phone's zone at
that moment for the readings from before it too. So a reading the phone took in another zone before
that registration shows in the later zone's local time.

An archive older than part of the ring setup needs more. `cli` below is `backend/venv/bin/python -m
backend.src.cli`, run from the checkout. The step numbers are those of
[ring-live-setup.md](ring-live-setup.md).

- **Made before `ring init-role` (step 4):** every ring request gets 503 `role_not_set`, and `cli ring
  authorise` refuses: it says the data directory has no instance role and to run `ring init-role live`
  first. Run `cli ring init-role live` (never `scratch`) before anything below.
- **Made before `cli ring authorise` (step 5):** uploads get 403 `ring_not_authorised` and the app pauses
  them. Run `cli ring authorise <SERIAL>` again at once, then tap **Try again** on the app's line
  "Uploads to your server are paused". Authorising sets the ring's authorisation time to now, and no
  command can put the ring's start before it: what the phone held from before it is stored but can
  never be shown. The registration bullet below then applies too.
- **Made before `add-app` (step 6):** the server does not know the app's device token (uploads get 401
  and the app stops uploading), and once `install` has run with the restored `pki/`, nginx does not know
  its certificate either. Give the app a new bundle, as in steps 6, 7 and 9:
  `deploy/remote-access/oura-access.sh add-app <new name>` (a name never used before), `sudo
  deploy/remote-access/oura-access.sh install`, then import the bundle on the app's **Server** tab. The
  import puts the new credentials in force and lifts the app's upload pause. **Never delete or
  reinstall the app to fix this:** it holds the ring's key and its place in the ring's history, and
  nothing can take the ring over again yet ([mac-first-build.md](mac-first-build.md)).
- **Made before the wizard stored the ring's key on the server:** the server has no copy of the key.
  Decoding does not need it, but the server is one of the key's three copies. Run `cli ring set-key
  <SERIAL>`: if it says `A key is already stored`, the archive has the key and nothing changed;
  otherwise type the key from your written copy.
- **Made before the app registered the ring** (such as the step 10 archive): uploads get 403
  `ring_not_registered`. The app shows "Registration pending", keeps reading the ring and keeps the data
  on the phone. After its next session with the ring, or at its next launch, it registers the ring
  again, which lifts the pause. The server then gives the ring a new start, the moment of this
  registration, because the archive does not say when the ring took its key. Everything the phone
  uploads from before that moment is stored but not shown: `cli ring status` says `… records are dated
  outside this ring's interval and are not decoded`, and the ring card on the dashboard says they are
  not shown. To show them:
  1. Wait until `cli ring status` shows `Ring <SERIAL>: registered`.
  2. Import again any Oura export you had imported after the archive's date. Do it first: the next
     command checks the new start against the Oura readings that are there when it runs.
  3. Run `cli ring set-cutover <SERIAL> '<start>' --force` and type the serial when asked. `<start>` is
     the `start` line you wrote down in step 11 with its UTC offset, for example
     `'2027-01-15T07:00:00-05:00'`. Without that note, use the time you started the reset-day wizard,
     with its offset. The command deletes nothing. It moves the start and asks for a re-decode, after
     which the readings show. The date where the baselines switch from Oura's readings to the ring's
     moves with the start.
  4. If it refuses with `The start would be before the newest reading imported from Oura.`, the message
     goes on with that reading's time and a start after it, with the ring's UTC offset, for example
     `A start after it, in the ring's time zone, is 2027-01-15T07:40:13-05:00`. Run step 3 again with
     that time: `'2027-01-15T07:40:13-05:00'`. Don't add `--allow-overlap`.

  `cli ring status` then keeps saying `The key is not yet proven on the ring.`: the app reports that
  proof only once, during the wizard. That line changes nothing else. It may also keep saying `Fewer
  than two confirmed copies of this ring's key exist.`, because the archive is older than the app's
  report that your written copy was confirmed. Run `cli ring confirm-key <SERIAL>` and type the key
  from your written copy: once it matches, that warning goes. If `start` already shows the
  start you wrote down (an archive taken during the wizard can give that), there is nothing to do.
- **Made before you ended an earlier ring's ownership:** the registration gets 409
  `another_ring_active` and uploads stay paused. Run `cli ring end-ownership <old serial> --at <time>`
  again, with the end it had.

Take a backup right after any change to the ring setup ([ring-live-setup.md](ring-live-setup.md)
does).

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
   status` ([ring-live-setup.md](ring-live-setup.md) step 11).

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
| warning: `on the same filesystem as the data directory` | set `DEST` to another disk, or copy the archives off this machine (step 6) |
