# Live setup for the ring (on the server)

The steps that make the live server ready for the ring app, in order: update the checkout, take a
backup, restart the service (which applies the migrations), set the instance role, authorise the ring,
issue the app's certificate and pairing bundle, install it into nginx, check nginx for ring uploads, and
get the bundle onto the iPhone. "Reset day" after step 10 covers the wizard on the phone, and step 11 what
follows it.

> **STOP: do not reset the ring yet.** This page only gets the server ready. The reset is part 2 of
> the wizard on the app's Ring tab: after P5's **Continue**, its page R2 asks you to reset the ring in
> the Oura app. Part 1 (**Start**, then P1 to P5) sends nothing to the ring, and finishing it is one of
> the conditions below. Go past P5 only when all of these hold (the design's switch-over conditions,
> K5):
>
> 1. The J tests before the reset in [ring-device-tests.md](ring-device-tests.md) have passed: J1 to
>    J4, and J6 (J5 comes after the switch-over).
> 2. `KEYED_PROBE_REPLY` has been set from J3's result in its own commit (see "J3 and
>    `KEYED_PROBE_REPLY`" there; only `.refused` lets the reset day go ahead).
> 3. The app on the phone was built from a commit that has that change.
> 4. The rehearsal in [ring-rehearsal.md](ring-rehearsal.md) has passed, its crash-safety step
>    included.
> 5. A restore test has really succeeded: "Test a restore" in [backup.md](backup.md) ended with `both
>    succeeded` and `ok`. A run that printed only `ok` does not count. Its key lines come later, in
>    step 11, once the ring holds the key.
> 6. Part 1 of the wizard is finished: it has reached its page P5, "Ready for reset day. …" ("Reset
>    day" below).
> 7. The Oura membership and the dashboard's Oura export automation are still on, and you know when
>    to take the final Oura export: on reset day, after R2's "Sync the ring one last time in the Oura
>    app". The readings that sync uploads reach Cracked Oura only through an export requested after
>    it. Keep the membership and the automation until that export has arrived and been imported
>    ("After the wizard" below).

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

The host must be a DNS name that points at your home router, such as `oura.example.net` (your router's
dynamic DNS works), never an IP address such as `203.0.113.7`: nginx cannot serve the app at an address,
as the app sends no server name for one and the certificates name DNS names only. See
[README.md](../README.md#headless-server), "A normal web address, no VPN".

- It prints `Address: https://<host>:<port> …`: it is set up. Don't run `init` again.
- It prints `error: run 'oura-access.sh init <hostname>' first`: set it up as that README section says
  (`deploy/remote-access/oura-access.sh init <hostname> [port]`, and the router's port forward), with a
  DNS name as `<hostname>`.
- It prints `error: … HOST <address> is an IP address, which the app can never reach …`: an earlier
  `init` was given an address, and every command of the script now refuses to use it. Stop here and
  ask. The way out the message names, `init` with a DNS name and a new `CRACKED_OURA_PKI_DIR`, starts
  remote access over: a new CA, so every device's certificate is issued again (`add-device`) and
  imported again; that variable set on every later run of the script; step 7's `install` again; and
  the router's port forward checked against the port `list` then prints. Step 7 then needs the
  variable on the `sudo` line itself, `sudo CRACKED_OURA_PKI_DIR=<that directory>
  deploy/remote-access/oura-access.sh install`, as `sudo` drops an exported one. Only
  `<data dir>/pki` is in the backup ([backup.md](backup.md)), so a `pki/` anywhere else is not.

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

On the Mac, in Terminal. The folder is not in Desktop or Documents, which may sync to iCloud:

```sh
mkdir -m 700 ~/oura-bundle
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

## Reset day: the wizard on the phone

This is the switch-over itself: the ring is reset in the Oura app, and the Ring Sync app installs our
key on it. It is done by hand on the iPhone, on the **Ring** tab, page by page. Everything below quotes
the app's pages; the step names (P1, R2, …) are the design's, and the app does not show them.

**Before you start.** Every item of the STOP box at the top of this page holds (part 1, item 6, is
done below). You need to be at home, with the ring, its charger, the iPhone charged, about an hour, and
the Oura app still on the phone. Keep every other Oura ring (someone else's, an old one) out of
Bluetooth range, in another room, for the whole reset day. If the Oura app's
Bluetooth access is still off from the J tests, turn it on again for R2's last sync: Settings > Privacy
& Security > Bluetooth > **Oura**: on.

### Part 1: P1 to P5 (any day; nothing reaches the ring)

On the **Ring** tab, type the ring's serial in "Ring serial" and tap **Start**. A page without buttons
shows a spinner and moves on by itself.

| step | the page shows | you do |
|---|---|---|
| P1 | "Checking your server." | nothing |
| P2 | "Choosing the ring's key." | nothing |
| P3 | "Saving the key on your server." | nothing |
| P4 | "Write the key down, or keep it in your password manager. …", "This is the ring's key." and eight groups of four characters | Write them down, or keep them in your password manager, then tap **I wrote it down** |
| P4 | "Type the key you wrote down." | Type the 32 characters from your copy (spaces are fine), then tap **Check** |
| P5 | "Ready for reset day. …" | iOS asks whether "Ring Sync" may use Bluetooth ("Reads your ring's recorded data."): tap **Allow**. iOS then asks about notifications: tap **Allow** (the app warns with them when syncs stop). Do not tap **Continue** yet |

If you tapped **Don't Allow** for Bluetooth, turn it on before going on: Settings > Privacy & Security >
Bluetooth > **Ring Sync**. Otherwise the wizard finds out only at R5, after the ring has been reset.

From P3 on, `cli ring status` on the server shows the ring's `key` line, and the next backup holds the
key. A restore test of that archive with its key lines ([backup.md](backup.md), "Test a restore") now
checks the key's backup before the reset; step 11 does it again afterwards.

You can leave the app on P5's page, or close it: **Continue** on the Ring tab's start page brings P5
back. Tap P5's **Continue** only on reset day, once every item of the STOP box holds.

### Part 2: R1 to R17 (the reset)

From P5's **Continue** until R17, keep the app in front and the phone unlocked, except where R2 to R4
send you to the Oura app or to Settings: the app turns auto-lock off on the pages where it talks to the
ring. Put the ring on its charger next to the phone. Every other Oura ring stays in another room:
at R5 the phone connects to the first Oura ring it finds.

| step | the page shows | you do |
|---|---|---|
| R1 | "Checking your server again before the ring is touched." | nothing |
| R2 | "Sync the ring one last time in the Oura app, then reset the ring in the Oura app. …" and "Done?" | In the Oura app, sync the ring and wait until the sync has finished. Then reset the ring in the Oura app (its factory reset), and note the time you reset it: the check after R16 uses it. Then tap **Done**. From here the ring takes the key of any phone in range: finish today |
| R3 | "In iOS Settings, turn off Bluetooth for the Oura app, or delete the Oura app, …" and "Done?" | Settings > Privacy & Security > Bluetooth > **Oura**: off (or delete the Oura app). **Done** |
| R4 | "In iOS Settings, Bluetooth: tap the ring and choose Forget This Device. …" and "Done?" | Settings > Bluetooth, tap ⓘ next to the ring, **Forget This Device**. **Done**. Forget the ring only where the wizard asks you to, before the key is installed; never after |
| R5 | "Connecting to the ring. If iOS asks to pair, tap Pair." then "Did iOS show a Bluetooth pairing request, and did you tap Pair?" | iOS shows a Bluetooth pairing request for the ring: tap **Pair**. Then answer **Yes**. If no pairing request appeared, answer **No**: the wizard stops before the install and says what to do. (After a **Start over** from R9 or later the phone is still paired, so iOS asks nothing: answer **No**, and the wizard goes on) |
| R6 | "Checking that the ring is reset." | nothing |
| R7 | "Checking that the phone and the ring stay paired." then "Did iOS show a pairing request again?" | **No** (if iOS did ask again, answer **Yes**: the wizard then stops before the key is installed) |
| R8 | "Last checks before the key is installed. …" | nothing |
| R9 | "Installing the key." (or "Checking whether the key arrived.") | nothing |
| R10 | "Checking the key." | nothing |
| R11 | "Telling your server that the ring accepted the key." | nothing |
| R12 | "Reconnecting to the ring. This takes about a minute. …" | nothing; keep the app in front |
| R13 | "Setting up the ring." Then, if the ring reports bundling off: "The ring reports bundling off. Send the command that turns it on (2f 02 03 01)?" | **Turn it on**. The page names the command by its bytes, in hex; that is expected |
| R14 | "Setting the ring's clock." | nothing |
| R15 | "Registering the ring with your server." | nothing |
| R16 | "Reading the ring for the first time. …" | nothing; it can take a while, as the app reads all the ring holds |
| R17 | "The ring is set up. Its key is saved on this phone, on your server and in your written copy. …" | **Done** |

"Finishing a sync with your ring…" with only a spinner can show at the start of a run: it waits for a
background sync to end. Leave it be; switching tabs cancels the run.

### When the wizard stops

A stop page shows the reason and buttons: **Retry**, and where they are safe, **Start over** and
**Abandon this pairing**. The app offers only what is safe at that point: Start over goes back to R5 or
to R2, and Abandon closes the wizard, which it allows only while none of our key can have reached the
ring. Read the page's text first: it says what happened and what to do. What a stop means depends on
where it happens. The pages never show the step names, but two things on a stop tell the cases apart: a
stop that says "do not use Forget This Device" is the case "From the first time the wizard reaches R9"
below; a stop that offers **Abandon this pairing** is one of the two cases before it, or the
refused-outright stop of that case.

- **Before R2's Done** (P1 to R2, including "The ring was not reset. Nothing has been changed."): the
  ring is untouched and still the Oura app's. Fix what the page names, then tap **Retry**. The usual
  ones: "Your server's last backup is more than 48 hours old. Run a backup first." (run
  `deploy/backup-data.sh` on the server); "No server is set up on this phone. …" (step 9). "This build
  does not pair: KEYED_PROBE_REPLY must be .refused …" means the app on the phone is not the build of
  STOP box item 3: stop there, and do not reset the ring.
- **After R2's Done, in a pairing that has never reached R9 (R3 to R8):** the ring is reset and holds
  no key of ours. Follow the page; a ring next to the phone and **Retry** fixes most. "The ring answered
  that it holds a key, so it is not reset." means the Oura app's reset did not happen; as the page
  says, tap **Start over** (it leads back to R2), turn the Oura app's Bluetooth access back on, reset
  the ring in the Oura app again, then repeat the steps. "This is not the ring this pairing is for (its
  serial differs)." means another Oura ring answered: take it to another room, then tap **Retry**. If you
  cannot finish today, tap **Abandon this pairing**; the start page then says "The pairing was
  abandoned. If the ring's reset took, …". Then turn the Oura app's Bluetooth access back on (Settings >
  Privacy & Security > Bluetooth > **Oura**) and set the ring up again with the Oura app.
- **From the first time the wizard reaches R9:** from then on, and also at R5 to R8 after a **Start
  over** from R9 or later, our key may be on the ring, and then only this phone, with our key, can reach
  it. Any page that says "This app has sent its key to the ring" is this case. **Do not reset the ring
  in the Oura app and do not use Forget This Device.** Put the ring on its charger next to the phone and
  tap **Retry**, or **Start over** where the page offers it. These stops offer no **Abandon this
  pairing**, except one: "The ring refused this app's key, so the key is not on the ring." There the
  ring refused every install outright, so none of our key is on it, and its text gives two choices:
  tap **Start over** to send the key again, or tap **Abandon this pairing** and set the ring up again
  with the Oura app. Abandon there means: turn the Oura app's Bluetooth access back on (Settings >
  Privacy & Security > Bluetooth > **Oura**) and set the ring up in the Oura app; the start page says
  "The pairing was abandoned. If the ring's reset took, …". A page that says "Ring sync is stopped: …"
  with **Clear the stop** means the app stopped talking to the ring on purpose (for example, the ring
  refused our key twice): stop and ask before you tap anything. If **Retry** keeps failing, stop and
  ask; don't improvise.
- **R16:** "The first reading of the ring did not finish. …": tap **Retry**; the phone also reads the
  ring by itself later. "The ring refused to send its history (2f 02 00 41); …": tap **Retry**, and
  answer **Turn it on** when the bundling question comes.
- "The pairing was interrupted. Tap Retry to go on.": tap **Retry**.

If a page or a stop is not described here, stop and send its text. No page shows the key except P4's.

### After the wizard

1. Run the M 8 check of [ring-device-tests.md](ring-device-tests.md#m-8-from-the-servers-raw-store)
   ("The reset-day check, after R16"), with the reset time you noted at R2, and follow what it says:
   if it asks you to, stop and ask before the app's next sync, which is due about three hours after
   R16.
2. Do step 11 below.
3. Request the final Oura export now: let the dashboard's Oura export automation request it, or
   request it yourself at https://membership.ouraring.com/data-export. Any export requested from now
   on was requested after R2's last Oura sync, so it holds that sync's readings. When it has arrived,
   import it (the automation does, or import the zip on the dashboard). Only then cancel the
   membership or turn the automation off.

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
(`key             fingerprint <16 hex characters>; …`). **Pass:** that `key` line ends with `; proven on
the ring` (not `not yet proven on the ring`); the restore prints `both succeeded` and `ok`; and the
Python line prints `<SERIAL> <that fingerprint>` (and `show-key`, if you run it, the same fingerprint
and the key of your written copy). If `ring_keys.json` is missing, the serial is not printed, or the
fingerprint differs, the archives do not hold the ring's key: stop and ask, and send only the lines of
the restore block, never `show-key`'s output: it is the key in clear.

**From now on, until the app can take the ring over again (WP-R), never** (the details are in
[mac-first-build.md](mac-first-build.md), "Keep the app, its team and its bundle id"):

- delete the app from the iPhone, or reinstall it;
- change the team or the bundle id in `ios/Local.xcconfig`;
- restore the iPhone from a backup, or move to a new iPhone, and expect the app to carry on;
- tap **Forget This Device** for the ring in iOS Settings > Bluetooth;
- give the Oura app Bluetooth access again (Settings > Privacy & Security > Bluetooth > **Oura** stays
  off; if you install the Oura app again, tap **Don't Allow** when it asks for Bluetooth): with it, the
  Oura app could replace the ring's key with its own;
- reset the iPhone's settings or erase it: Settings > General > Transfer or Reset iPhone > Reset >
  **Reset All Settings** or **Reset Network Settings**, and Transfer or Reset iPhone > **Erase All
  Content and Settings**. Each of them drops the phone's Bluetooth pairings, as Forget This Device does.
  Never try any of them on this phone to see whether the pairing survives;
- run `cli ring end-ownership` for the ring.

Also **do not force-quit the app** (swipe it away in the app switcher): iOS does not wake an app that was
swiped away, so it stops syncing until you open it again.

Two more things to keep up:

- **Keep the ring charged.** Do not let its battery run flat until the app update that handles a ring
  reboot has landed: a ring that runs flat restarts, and until that update the app can miss or re-read
  data after a restart that keeps the ring's memory.
- **The app's development profile runs out after a year.** The app then no longer starts, not even in
  the background. Before that date, build the app again over the installed one from Xcode; never
  delete the app to fix a profile ([mac-first-build.md](mac-first-build.md) section 1, "Once a year").
