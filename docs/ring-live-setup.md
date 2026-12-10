# Live setup for the ring (on the server)

The steps that make the live server ready for the ring app, in order: update the checkout, take a
backup, restart the service (which applies the migrations), set the instance role, authorise the ring,
issue the app's certificate and pairing bundle, install it into nginx, check nginx for ring uploads, and
get the bundle onto the iPhone. The reset-day wizard on the phone comes after this and is not covered
here.

> **STOP: do not tap Start on the app's Ring tab yet.** This page only gets the server ready. Start
> resets the ring, and the wizard can tell a reset ring from a keyed one only with J3's result. Tap
> Start only when all three hold:
>
> 1. The J tests before the reset in [ring-device-tests.md](ring-device-tests.md) have passed: J1 to
>    J4, and J6 (J5 comes after the switch-over).
> 2. `KEYED_PROBE_REPLY` has been set from J3's result in its own commit (see "J3 and
>    `KEYED_PROBE_REPLY`" there; only `.refused` lets the reset day go ahead).
> 3. The app on the phone was built from a commit that has that change.

Run every step on the server, in a terminal, as the user the `cracked-oura` service runs as. Two
commands use `sudo`: the install in step 7, and `sudo loginctl enable-linger` in backup.md's one-time
setup if step 2 sends you there. Each step says what you should see. If you see something else, stop
there and ask: don't improvise a fix on the live data.

Set these once in that terminal:

```sh
cd ~/Oura                                 # the checkout the service runs from (~/Oura on this machine)
PY=backend/venv/bin/python
DATA=$HOME/.local/share/CrackedOura       # the service's data directory
echo "${CRACKED_OURA_DATA_DIR-unset}"     # must print: unset
```

The service has no `CRACKED_OURA_DATA_DIR`, so it uses the default data directory, and so must every
command below. If the last line printed a path, open a new terminal without it.

## 0. Pre-flight: the live database's schema (read-only)

```sh
sqlite3 -readonly "$DATA/oura_database.db" "SELECT name, \"notnull\", dflt_value FROM pragma_table_info('ring_decode_state') WHERE name IN ('collided_by_chunk','undated_windows','far_windows','redecode_requests') ORDER BY name;"
```

This only reads. What it prints:

- **Four lines, each with `|1|` in the middle:** the table is right. Go on. On a database made by
  `main` they read:

  ```text
  collided_by_chunk|1|'{}'
  far_windows|1|'0'
  redecode_requests|1|'0'
  undated_windows|1|'0'
  ```
- **Any line with `|0|`:** an early branch build made those columns nullable (audit finding
  critic-live-db-intermediate-schema-1), which would make the server re-decode the whole ring history
  every 30 seconds. The restart in step 3 repairs the table: since WP-S1 the server rebuilds it at
  startup and logs `Rebuilt ring_decode_state`. Check for that line in step 3.
- **Nothing:** the table does not exist yet, because the service has never started a build with the
  ring in it. Step 3 creates it.

## 1. Update the checkout

```sh
systemctl --user show cracked-oura -p WorkingDirectory    # WorkingDirectory=/home/<you>/Oura
git status --short                                        # prints nothing
git rev-parse HEAD                                        # the commit running now: write it down
```

That commit is the way back if step 3 goes wrong. Then bring `~/Oura` to the `main` commit you mean to
run (one that has this file): if `main` is newer on GitHub than here, run `git pull --ff-only`. Then:

```sh
git log --oneline -1                                      # the commit you mean to run
$PY -m pip install -r backend/requirements.txt
(cd frontend && npm ci --legacy-peer-deps && npm run build:web)
```

`npm run build:web` builds the web UI into `frontend/dist`. Don't use `npm run build`: that one is the
desktop app's build, which deletes `frontend/dist` and then fails on PyInstaller.

The service keeps running the old code until step 3, so go straight on to steps 2 and 3.

## 2. Take a backup first

The restart in step 3 changes the database. Before it, take a backup. If backups are not set up on this
machine yet, do "One-time setup" in [backup.md](backup.md) first (steps 1 to 5: the key, `backup.conf`
and the daily timer).

```sh
deploy/backup-data.sh --check
deploy/backup-data.sh
cat "$DATA/backup_status.json"
```

**Pass:** `backup-data: wrote …/cracked-oura-<time>.tar.gpg (… bytes: oura_database.db …)`, and the
status file names that archive. If `pki/` exists already (you use `oura-access.sh` for the browser), it
is in the list of files too.

A warning `DEST (…) is on the same filesystem as the data directory` means this archive dies with this
disk. Copy it off the machine now ([backup.md](backup.md), step 6), and test that it opens on the Mac
("Test a restore" there).

## 3. Restart the service

```sh
systemctl --user restart cracked-oura
for _ in $(seq 60); do curl -fs http://127.0.0.1:27419/api/health && break; sleep 0.5; done; echo
systemctl --user is-active cracked-oura                 # active
journalctl --user -u cracked-oura --since "-5 min" --no-pager | grep -E 'Schema v|Rebuilt|Migration step|Could not|Cannot add|ERROR'
```

The second line waits up to 30 seconds for the service to answer. **Pass:** it prints `{"ok":true}`.

Starting runs the migrations: missing tables, columns and indexes are added, and the data is left as it
is. The journal line `Schema v1 (was 1): …` says what was added (its table count can say 0 even when the
ring tables were made). `Rebuilt ring_decode_state` shows the repair from step 0. Stop here and send
the lines if you see any of these: an `ERROR` line, `Could not add column …`, `Could not create index …`
or `Cannot add primary key column …` (the last three are only warnings, and the service runs on without
that column or index).

Then run the query of step 0 again. Now it must print four lines, each with `|1|`.

**If it goes wrong** (the second line printed only an empty line, the service is not `active`, or the
journal shows one of the lines above): go back to the commit you wrote down in step 1 and restart.

```sh
git checkout <commit from step 1>
$PY -m pip install -r backend/requirements.txt
(cd frontend && npm ci --legacy-peer-deps && npm run build:web)
systemctl --user restart cracked-oura
```

The old code runs on the migrated database: the migrations only add tables, columns and indexes (the
repair of step 0 rebuilds one ring table with the same columns). The backup from step 2 is there if the
data itself is in doubt ([backup.md](backup.md), "Restore onto the server"). Then send what you saw.
`git checkout main` brings the checkout back to `main` later.

## 4. Set the instance role

**This is permanent.** The role is written once into the data directory (`$DATA/instance_role`), and
no command changes or removes it. A server with the role `live` decodes ring data and takes ring
uploads. Run it only on the live server's data directory (the `DATA` above), and only once steps 1 to 3
have passed.

```sh
$PY -m backend.src.cli ring init-role live
```

**Pass:** `The data directory /home/<you>/.local/share/CrackedOura has the role live. A running server
uses it at once and starts decoding within a minute; no restart is needed.`

There is no need to restart the service after this. Since WP-S1 the decode loop reads the role on every
tick (every 30 s), so it starts within two ticks. A restart does no harm either.

If it says `This data directory already has the role scratch`, stop: this directory is marked as a
rehearsal one. The marker is written once and never changed by the command.

Check: `$PY -m backend.src.cli ring status` starts with `Instance role:   live`.

## 5. Authorise the ring's serial

```sh
$PY -m backend.src.cli ring authorise <SERIAL>
```

`<SERIAL>` is the ring's serial number, as the J test page showed it
([ring-device-tests.md](ring-device-tests.md), J1 to J4): letters and digits only. Don't paste it anywhere public:
this repository is public.

**Pass:** `Ring <SERIAL> is authorised on this server (id <n>). Its app can now register it; …`. Running it
again prints `… was already authorised …; nothing changed.`

## 6. Issue the app's certificate and pairing bundle

First check that remote access is set up:

```sh
deploy/remote-access/oura-access.sh list
```

- It prints `Address: https://<host>:<port> …`: it is set up. Don't run `init` again.
- It prints `error: run 'oura-access.sh init <hostname>' first`: set it up as the README says under "A
  normal web address, no VPN" (`deploy/remote-access/oura-access.sh init <hostname> [port]`, and the
  router's port forward).

Then, **not** with `sudo`:

```sh
deploy/remote-access/oura-access.sh add-app <name>
```

`<name>` is a new name, for example `iphone-ring-1`: lowercase letters, digits and `-`. A name can be
used only once, also after it was revoked, so take a new one each time. It prints the bundle's path
(`/tmp/oura-app-bundle.<random>/<name>.ouraring`, or under your `$TMPDIR`), the path of its password
file, and the command that deletes the bundle. Keep that output on screen for step 9.

## 7. Install it into nginx

```sh
sudo deploy/remote-access/oura-access.sh install
```

**Pass:** it ends with `Installed. Forward TCP <port> on your router to this machine, …`. It copies the
CA, the server certificate and `devices.map` (now with the app's certificate) into nginx, writes the
site from `deploy/remote-access/nginx-site.conf.template`, checks it with `nginx -t` and reloads nginx.
If `nginx -t` refuses it, the step puts the nginx files back as they were, does not reload, and says so:
fix what `nginx -t` names and run the step again. If it fails or is interrupted after `nginx -t` passed
(at the reload), it still puts the files back, but says:

> The nginx files are back as they were before this install, but nginx may already have loaded the new
> ones: run 'sudo nginx -t && sudo systemctl reload nginx' to load these.

Know its limit: this step runs the checkout's own `oura-access.sh` and template as root, and the service
runs as your user from that same checkout, so whoever takes over the service can change what this step
runs; its checks on `pki/` do not prevent that.

## 8. Check the live nginx site for ring uploads (read-only)

Nothing has sent a real ring upload through nginx yet. The phone's debug upload button (step d of the
design) was dropped ([ring-device-tests.md](ring-device-tests.md), "Step d"), so the first real `POST`
is the first sync after the switch-over. The uploads go through the site's `location /`, and the
template's lines 61 to 66 set what they need there: `client_max_body_size 2100m`,
`proxy_request_buffering off`, `proxy_read_timeout 300s` and `proxy_send_timeout 300s`. Check that the
live site is exactly the template:

```sh
PORT=$(sed -n 's/^PORT=//p' "$DATA/pki/access.env")
diff <(deploy/remote-access/oura-access.sh render "$PORT" /etc/nginx/cracked-oura) /etc/nginx/sites-available/cracked-oura \
    && echo "the live site matches the template"
grep -nE 'client_max_body_size|proxy_request_buffering|proxy_(read|send)_timeout' /etc/nginx/sites-available/cracked-oura
readlink -f /etc/nginx/sites-enabled/cracked-oura
```

`render` writes the site to the terminal exactly as `install` would, and changes nothing. None of
these lines needs `sudo`.

**Pass:**

- `diff` prints nothing, and then `the live site matches the template`;
- `grep` prints exactly these four lines:

  ```text
  62:        client_max_body_size 2100m;
  63:        proxy_request_buffering off;
  65:        proxy_read_timeout 300s;
  66:        proxy_send_timeout 300s;
  ```

- `readlink` prints `/etc/nginx/sites-available/cracked-oura`.

If `diff` shows differences, run step 7 again and repeat this step. If they are still there, stop and send
the diff with the hostname replaced by `<host>`.

## 9. Get the bundle onto the iPhone

The server is Linux, so it can't AirDrop. Copy the bundle to the Mac over ssh, AirDrop it from the Mac,
then delete every copy. The bundle holds the app's device token in clear, and its certificate is
protected only by the password.

On the Mac, in Terminal:

```sh
mkdir -m 700 ~/oura-bundle       # not in Desktop or Documents: those may sync to iCloud
scp '<server>:/tmp/oura-app-bundle.<random>/<name>.ouraring' ~/oura-bundle/
open ~/oura-bundle
```

Use the exact path `add-app` printed. In the Finder window that opens, Control-click the file, choose
**Share** → **AirDrop** and pick your iPhone. On the iPhone, open it with **Ring Sync**. On its
**Server** tab, type the password, tap **Import** and confirm the host when asked.

Read the password on the server and type it on the phone:

```sh
cat "$DATA/pki/devices/<name>.password"
```

Don't copy the password file to the Mac: together with the bundle it is the app's whole credential.

**Pass:** the app shows `This phone now uses your server at …`. The app deletes its own copy of the
bundle file.

Then delete the other two copies:

- on the Mac: `rm -r ~/oura-bundle`
- on the server: the `rm -r /tmp/oura-app-bundle.<random>` line that `add-app` printed.

J6 in [ring-device-tests.md](ring-device-tests.md) is steps 6, 7 and 9 done over mobile data. If you
run J6, run it as those steps here, after step 4: the import asks for the server's ring status, which
answers 503 `role_not_set` until the role is set.

## 10. Back up again

```sh
deploy/backup-data.sh
systemctl --user list-timers cracked-oura-backup.timer
```

The new archive has the app's device token and the new `devices.map`. The wizard's first step (P1)
needs a successful backup less than 48 hours old, which the daily timer keeps fresh.

## 11. After the switch-over

Once the reset-day wizard has finished and the first sync has arrived:

```sh
$PY -m backend.src.cli ring status       # Ring <SERIAL>: registered, then its start line
deploy/backup-data.sh
```

Write down the `start` line, for example `start           2027-01-15T07:00:00`, with the UTC offset the
phone's time zone had that day added: `2027-01-15T07:00:00-05:00`. The line is the ring's local time
and carries no offset itself. After a restore from an archive older than this backup, the server gives
the ring a new, later start, and `cli ring set-cutover` needs this note to put the old one back
([backup.md](backup.md), "Restore onto the server").

Copy this archive off the machine now ([backup.md](backup.md), step 6). From here on the archives have
the ring's key and its registration.

Then test a restore of this archive on the Mac, with the key lines: "Test a restore" in
[backup.md](backup.md). Write down the fingerprint on the `key` line that `ring status` printed above
(`key             fingerprint <16 hex characters>; …`). **Pass:** `both succeeded`, `ok`, and the Python
line prints `<SERIAL> <that fingerprint>` (and `show-key`, if you run it, the same fingerprint). If
`ring_keys.json` is missing, the serial is not printed, or the fingerprint differs, the archives do not
hold the ring's key: stop and ask.
