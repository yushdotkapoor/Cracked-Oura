# Disaster restore: the server's disk is lost

> [!CAUTION]
> **STOP: only after the server's disk is lost, or when you are asked to after `deploy/update.sh`
> stopped with exit 3; never as a test.** The first block below stops the service and moves the live
> data directory aside. Run nothing on this page as part of setup or to try
> a restore: the restore test is step 3.5 of [setup.md](setup.md), on the Mac, and touches nothing on
> the server.

This page restores the server's data directory from an encrypted archive made by
`deploy/backup-data.sh` ([backup.md](backup.md)). The archive is decrypted on the Mac, which holds the
private key.

## Restore onto the server (after losing its disk)

```sh
systemctl stop cracked-oura        # the user unit (setup.md 1.4): systemctl --user stop cracked-oura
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

In the second list, a name that ends in `-dash` is the dashboard access of the phone named before it. The
command above ends it together with the phone. If you revoked only the dashboard access after the archive's
date, it is active again too. Revoke it again, also without `sudo`:

```sh
backend/venv/bin/python -m backend.src.cli ring revoke-device <name>-dash
```

Keep the `-dash`: without it, the command revokes the phone itself and stops its uploads.

If you gave a phone dashboard access after the archive's date, for the first time or again, the phone's access
no longer works. If the second list shows its `-dash` name as active, that is the earlier access: revoke it now
with the `-dash` command above. Once the service runs, give access again with a new code (setup.md step 7.6).

A code stops working 10 minutes after it was printed, so one that was open when the archive was made has
normally expired. If you printed one less than 10 minutes ago, it can work again, even if it was used: the
`-dash` command above ends it too.

Run both list commands again: each such name is gone from the first list and `revoked …` in the second.
Dashboard access (`-dash`) appears only in the second.

Then sign out every session the archive brought back. If you changed the owner password after the
archive's date, the old one is back: set it again with `backend/venv/bin/python -m backend.src.cli
set-password`, which signs out every session as well. Otherwise:

```sh
backend/venv/bin/python -m backend.src.cli revoke-sessions
systemctl start cracked-oura       # the user unit: systemctl --user start cracked-oura
```

Write `backup.conf` again ([backup.md](backup.md) step 4, or `deploy/backup-setup.sh` (new), setup.md
step 3.3) and run a backup (`deploy/backup-data.sh`): `backup_status.json` is not in the archive,
so until then the server reports no successful backup, and the ring app's pairing wizard stops at its
first step. Settings come back from the archive with everything else.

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
new pairing bundle for the ring app (`add-app` under a new name), imported on the app's Server screen (Ring > ⋯ > Server).

**Ring data newer than the archive.** The phone deletes each batch as soon as the server has answered
200 for it. So the batches the server stored after the archive was made are in neither the archive nor
the phone. Only the ring may still hold those records. A take-over reads the ring again from the start
of its memory, and the server drops the records it already has. That brings back the records the ring
still holds when they fit in one fetch (4096 events). It does not bring back records the ring has
overwritten since the archive was made. And when the ring holds more than one fetch and restarted
without clearing its memory, the second fetch starts at an older record's time, so records from after
the restart can stay hidden. Restore the newest archive you have, then (`cli` is
`backend/venv/bin/python -m backend.src.cli`, run from the checkout):

1. **Let the phone sync once.** If the archive is from before the ring's registration, its upload gets
   403 `ring_not_registered`; the app then registers the ring again, with the start it noted from the
   server. Until then `cli ring status` shows the ring as `authorised`, and Take over says to wait.
   Otherwise its uploads simply go on. If no phone of yours that synced this ring is left to sync it,
   stop and ask: do not tap **Start**, which leads to the pages that reset the ring.
2. **Compare the key fingerprints.** `cli ring status` shows the server's on its key line:
   `key             fingerprint <16 hex characters>; <N> of 2 copies confirmed (offline copy …); …`.
   Take over's key page shows both fingerprints when this phone's key differs from the server's. If they
   differ, the archive is older than the last re-pair: run `cli ring set-key <SERIAL> --replace` with
   the newest written key, and `cli ring mark-reset <SERIAL> --clear` if `cli ring status` shows a
   reset.
3. **Take over** on the phone ([setup.md](setup.md) 8.4). It accepts the server's key while it is not
   yet proven, proves it on the ring, and then marks it verified on the server.
4. **Take a backup** and copy it off ([backup.md](backup.md)).

If the phone changed time zone during the lost stretch, later readings may show in the old zone's local
time until the phone's next zone change.

With an archive from before the app registered the ring (such as the ones from
[setup.md](setup.md) steps 6.2 and 6.5), that is every ring reading the server had, not only
those after the archive: the server stores nothing for a ring before its registration. That is why step
6.9 there takes a backup right after the first sync. The time zones go the other way here: the restored
server knows no zone of the ring until the app registers it again, and then takes the phone's zone at
that moment for the readings from before it too. So a reading the phone took in another zone before
that registration shows in the later zone's local time.

An archive older than part of the ring setup needs more. `cli` below is `backend/venv/bin/python -m
backend.src.cli`, run from the checkout. The step numbers are those of
[setup.md](setup.md).

- **Made before `ring init-role` (step 5.1):** every ring request gets 503 `role_not_set`, and `cli ring
  authorise` refuses: it says the data directory has no instance role and to run `ring init-role live`
  first. Run `cli ring init-role live` (never `scratch`) before anything below.
- **Made before `cli ring authorise` (step 6.1):** uploads get 403 `ring_not_authorised` and the app pauses
  them. Run `cli ring authorise <SERIAL>` again at once, then tap **Try again** on the app's line
  "Uploads to your server are paused". Authorising sets the ring's authorisation time to now, and no
  command can put the ring's start before it: what the phone held from before it is stored but can
  never be shown. The registration bullet below then applies too.
- **Made before `add-app` (step 5.2):** the server does not know the app's device token (uploads get 401
  and the app stops uploading), and once `install` has run with the restored `pki/`, nginx does not know
  its certificate either. Give the app a new bundle, as in steps 5.2 to 5.7:
  `deploy/remote-access/oura-access.sh add-app <new name>` (a name never used before), `sudo
  deploy/remote-access/oura-access.sh install`, then import the bundle on the app's **Server** screen. The
  import puts the new credentials in force and lifts the app's upload pause. **Never delete or
  reinstall the app to fix this:** it holds the ring's key and its place in the ring's history, and
  Take over has not yet passed on a phone ([setup.md](setup.md#keep-the-app-its-team-and-its-bundle-id)).
- **Made before the wizard stored the ring's key on the server:** the server has no copy of the key.
  Decoding does not need it, but the server is one of the key's three copies. Run `cli ring set-key
  <SERIAL>`: if it says `A key is already stored`, the archive has the key and nothing changed;
  otherwise type the key from your written copy.
- **Made before the app registered the ring** (such as the archives of steps 6.2 and 6.5): uploads get 403
  `ring_not_registered`. The app shows "Registration pending", keeps reading the ring and keeps the data
  on the phone. After its next session with the ring, or at its next launch, it registers the ring
  again, which lifts the pause. With it the app sends the start it noted from the server, and the server
  takes that start back while the ring's key is not yet proven on it. Otherwise (an app from before it
  noted the start, or a key the archive already has as proven) the server gives the ring a new start:
  the time its key was proven, when the archive has it as proven, else the moment of this registration.
  Everything the phone uploads from before that start is then stored but not shown: `cli ring status`
  says `… records are dated outside this ring's interval and are not decoded`.
  1. Wait until `cli ring status` shows `Ring <SERIAL>: registered`. If its `start` line is the start
     you wrote down in step 6.9, stop here. Otherwise, to show those readings, steps 2 to 4.
  2. Import again any Oura export you had imported after the archive's date, with
     `backend/venv/bin/python -m backend.src.cli import <path-to-zip>` (setup.md step 6.10). Do it first: the next
     command checks the new start against the Oura readings that are there when it runs.
  3. Run `cli ring set-cutover <SERIAL> '<start>' --force` and type the serial when asked. `<start>` is
     the `start` line you wrote down in step 6.9 with its UTC offset, for example
     `'2027-01-15T07:00:00-05:00'`. Without that note, use the time you started the reset-day wizard,
     with its offset. The command deletes nothing. It moves the start and asks for a re-decode, after
     which the readings show. The date where the baselines switch from Oura's readings to the ring's
     moves with the start.
  4. If it refuses with `The start would be before the newest reading imported from Oura.`, the message
     goes on with that reading's time and a start after it, with the ring's UTC offset, for example
     `A start after it, in the ring's time zone, is 2027-01-15T07:40:13-05:00`. Run step 3 again with
     that time: `'2027-01-15T07:40:13-05:00'`. Don't add `--allow-overlap`.

  `cli ring status` may say `The key is not yet proven on the ring.` for a while: the app proves the
  key again after it registers the ring, at its next session with the ring. That line changes nothing
  else. It may also keep saying `Fewer than two confirmed copies of this ring's key exist.`, because the
  archive is older than the app's report that your written copy was confirmed. Run `cli ring
  confirm-key <SERIAL>` and type the key from your written copy: once it matches, that warning goes.
- **Made before `ring set-clean-before … --write` (step 7.1):** the time before the ring's last reset is gone
  again. Store it again as in 7.1, but only if the archive already holds the ring's first upload after its
  reset. If you don't know, ask.
- **Made before you ended an earlier ring's ownership:** the registration gets 409
  `another_ring_active` and uploads stay paused. Run `cli ring end-ownership <old serial> --at <time>`
  again, with the end it had.

Take a backup right after any change to the ring setup ([setup.md](setup.md) does).
