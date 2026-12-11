# Setup: the one guide

This is the only page you follow to set up and run Cracked Oura with the **Ring Sync** iPhone app
and an Oura Ring 5 read over Bluetooth with your own key. Do the steps in order. Each step starts
with where it runs:

- **Server:** the always-on Linux machine, in a terminal, as the user the `cracked-oura` service runs
  as (you, not root). Only the lines that start with `sudo` use `sudo`.
- **Mac:** Terminal on your Mac.
- **iPhone:** the phone that will hold the ring.

Each step says what success looks like. If you see something else, stop there and ask. Don't
improvise a fix on the live data.

**The repository is public.** Never paste your ring's serial, the server's address, a key, a
password, your team id or your bundle id into an issue, a commit or a chat that others can read.

Two kinds of pages are not part of this path:

- [disaster-restore.md](disaster-restore.md) is only for after the server's disk is lost. Never run
  it as a test.
- [dev/](dev/) is project research, done once. Owners skip it.

[backup.md](backup.md) is the reference behind step 3: what an archive holds, the same steps by hand,
and a table of error messages.

**Where am I?** On the server, `deploy/doctor.sh` (new) prints each step as done or not done, and the
next command to run. It only reads, so run it whenever you like.

## What you need

- A Linux server that is always on, with git, Python 3.11 or later, Node.js 22.12 or later, sqlite3,
  gpg and nginx, and `sudo` for you.
- A DNS name that points at your home, such as your router's dynamic DNS name, and access to your
  router to forward one port.
- A Mac with Homebrew, and room for Xcode.
- A paid Apple Developer Program team (step 4). A free Personal Team will not do.
- The iPhone, the Oura Ring 5 and its charger, and the Oura app still set up with the ring.
- A password manager.

## 1. Install the server

### 1.1 Server: get the code

Clone the repository into `~/Oura`. Its address is on its GitHub page, under the green **Code**
button (HTTPS).

```sh
git clone <the address> ~/Oura
cd ~/Oura
echo "${CRACKED_OURA_DATA_DIR-unset}"
```

**Success:** the last line prints `unset`. The service uses the default data directory,
`~/.local/share/CrackedOura`, and so must every command in this guide. If it printed a path, open a
new terminal without that variable.

Every Server command below runs from `~/Oura`. In a new terminal, run `cd ~/Oura` first.

### 1.2 Server: install the backend and the web UI

```sh
python3 --version
python3 -m venv backend/venv
backend/venv/bin/python -m pip install -r backend/requirements.txt
backend/venv/bin/python -m playwright install chromium
cd frontend
npm ci --legacy-peer-deps
npm run build:web
cd ..
ls frontend/dist/index.html
```

**Success:** the first line prints 3.11 or later, and the last line lists the file. Chromium is the
hidden browser for the Oura sign-in.

**If it fails:**

- `No module named pip`: the venv was made by uv, which leaves pip out. Install with uv instead:

  ```sh
  uv pip install --python backend/venv/bin/python -r backend/requirements.txt
  ```

- Use `npm run build:web`, never `npm run build`. That one is the desktop app's build: it deletes
  `frontend/dist` and then fails on PyInstaller.

### 1.3 Server: set the dashboard password

```sh
backend/venv/bin/python -m backend.src.cli set-password
```

Pick a strong password and keep it in your password manager.

**Success:** `Password set. All existing browser/phone sessions have been signed out.`

### 1.4 Server: run it as a service

```sh
mkdir -p ~/.config/systemd/user
sed "s|@REPO@|$PWD|g" deploy/systemd/cracked-oura.service > ~/.config/systemd/user/cracked-oura.service
systemctl --user daemon-reload
systemctl --user enable --now cracked-oura
sudo loginctl enable-linger "$USER"
```

Lingering keeps your user's services and timers running after you log out. Then check:

```sh
for _ in $(seq 60); do curl -fs http://127.0.0.1:27419/api/health && break; sleep 0.5; done; echo
systemctl --user is-active cracked-oura
loginctl show-user "$USER" -p Linger
```

**Success:** `{"ok":true}`, then `active`, then `Linger=yes`. The first line waits up to 30 seconds.

**If it fails:** send the last lines of the log:

```sh
journalctl --user -u cracked-oura --since "-5 min" --no-pager
```

The service listens on `127.0.0.1:27419` only. Never open port 27419 to the internet or forward it on
your router. Step 2 is the only way in from outside.

## 2. Remote access

nginx answers only devices that hold a key you issued. Everyone else gets a closed connection, with
no login page. The iPhone app needs this setup: Tailscale or an SSH tunnel (README) are not enough
for it.

### 2.1 Server: make the private CA for your DNS name

```sh
deploy/remote-access/oura-access.sh list
```

- It prints `Address: https://<host>:<port> …`: remote access is set up already. Don't run `init`
  again. Go to 2.2.
- It prints `error: run 'oura-access.sh init <hostname>' first`: run the two lines below. Type your DNS
  name at the prompt.

  ```sh
  read -r -p 'DNS name: ' HOST
  deploy/remote-access/oura-access.sh init "$HOST" 27443
  ```

  The name must be a DNS name that points at your home router, never an IP address such as
  `203.0.113.7`. nginx cannot serve the app at an address: the app sends no server name for one, and
  the certificates name DNS names only. 27443 is the port; an uncommon one is best.
- It prints `error: … HOST <address> is an IP address, which the app can never reach …`: an earlier
  `init` was given an address, and every command of the script now refuses to use it. Stop here and
  ask. The way out the message names, `init` with a DNS name and a new `CRACKED_OURA_PKI_DIR`, starts
  remote access over: a new CA, so every device's certificate is issued again (`add-device`) and
  imported again; that variable set on every later run of the script; 2.3's `install` again; and the
  router's port forward checked against the port `list` then prints. `install` then needs the
  variable on the `sudo` line itself (`sudo CRACKED_OURA_PKI_DIR=… deploy/remote-access/oura-access.sh
  install`), as `sudo` drops an exported one. Only `<data dir>/pki` is in the backup
  ([backup.md](backup.md)), so a `pki/` anywhere else is not.

**Success:** `deploy/remote-access/oura-access.sh list` prints `Address: https://…:27443 …`.

### 2.2 Server: a key for each browser device

Not with `sudo`:

```sh
deploy/remote-access/oura-access.sh add-device mac
deploy/remote-access/oura-access.sh add-device iphone
```

**Success:** each prints the files it made, under `~/.local/share/CrackedOura/pki/devices/`.

### 2.3 Server: install the nginx site, then forward the port

```sh
sudo deploy/remote-access/oura-access.sh install
```

**Success:** it ends with `Installed. Forward TCP <port> on your router to this machine, …`. Do that
now, in your router's admin page: forward TCP 27443 to this machine.

**If it fails:** if `nginx -t` refuses the site, the step puts the nginx files back as they were,
does not reload, and says so: fix what `nginx -t` names and run the step again. If it fails or is
interrupted after `nginx -t` passed (at the reload), it still puts the files back, but says:

> The nginx files are back as they were before this install, but nginx may already have loaded the new
> ones: run 'sudo nginx -t && sudo systemctl reload nginx' to load these.

Know its limit: this step runs the checkout's own `oura-access.sh` and template as root, and the
service runs as your user from that same checkout. So whoever takes over the service can change what
this step runs; its checks on `pki/` do not prevent that.

### 2.4 Mac: install the device keys on the Mac and the iPhone

Type the name you use to reach the server with ssh (as in `ssh <name>`) when `read` waits, then
Return. The folder is not in Desktop or Documents, which may sync to iCloud.

```sh
read -r SERVER
mkdir -m 700 ~/oura-bundle
scp "$SERVER:.local/share/CrackedOura/pki/devices/mac.mobileconfig" ~/oura-bundle/
scp "$SERVER:.local/share/CrackedOura/pki/devices/iphone.mobileconfig" ~/oura-bundle/
open ~/oura-bundle
```

- **Mac:** double-click `mac.mobileconfig`, then install it in System Settings (search for
  "Profiles").
- **iPhone:** in the Finder window, Control-click `iphone.mobileconfig`, choose **Share** >
  **AirDrop** and pick the iPhone. On the iPhone, install it in Settings (**Profile Downloaded**).
  Then turn on the CA: Settings > General > About > Certificate Trust Settings.

Each asks for its password. Read it on the server and type it; never copy a password file to the Mac:

```sh
cat ~/.local/share/CrackedOura/pki/devices/mac.password
cat ~/.local/share/CrackedOura/pki/devices/iphone.password
```

Then delete the copies on the Mac:

```sh
rm -r ~/oura-bundle
```

**Success:** on each device, Safari opens the address `list` printed and shows the login page. Log in
with the password of 1.3. On the iPhone, **Add to Home Screen** shows a letter as the icon; for the
real icon, run `deploy/remote-access/oura-access.sh icon-profile` on the server and install the
profile it names the same way.

**If it fails:** a closed connection means the device has no key, or the port is not forwarded.

### 2.5 Mac: sign in to Oura (the export automation)

In the dashboard, open **Settings > Sync**, enter your Oura email and choose **Sign in to Oura**. Oura
emails you a code; enter it in the same screen. The daily export then runs on its own until Oura asks
for a new code.

Keep the Oura membership and this export automation on until the final export after reset day
(6.10).

## 3. Backups

Every archive is encrypted to a key whose private half stays with you on the Mac. The server can write
backups but cannot read them back. The ring needs this first: the wizard will not start without a
backup less than 48 hours old, and a restore test must have passed (the STOP box in step 6).

### 3.1 Mac: get the repository

The same address as in 1.1 (on the server, `git -C ~/Oura remote get-url origin` prints it):

```sh
git clone <the address> ~/Oura
cd ~/Oura
```

Every Mac command below runs from `~/Oura`.

### 3.2 Mac: create the backup key (new)

```sh
deploy/mac/backup-key.sh
```

It makes the GPG key "Cracked Oura backup" and puts what you must keep in one folder.

- It asks for a passphrase. Pick a strong one and keep it in your password manager.
- Store the private-key copy and the revocation certificate it made off the Mac: in your password
  manager or on an offline USB stick. If the Mac is lost with the key and there is no other copy, no
  backup can ever be opened again. Then delete them from the Mac's disk, as the script says.

**Success:** it prints the key's fingerprint (40 hex characters) and the public key that 3.3 asks for.
The same by hand: [backup.md](backup.md), steps 1 to 3.

### 3.3 Server: set up the backup (new)

```sh
deploy/backup-setup.sh
```

Paste the public key from 3.2 when it asks. It then takes the first backup and turns on the daily
timer. Check:

```sh
cat ~/.local/share/CrackedOura/backup_status.json
systemctl --user list-timers cracked-oura-backup.timer
gpg --fingerprint "Cracked Oura backup"
gpg --list-secret-keys "Cracked Oura backup"
```

**Success:** the status file names an archive; the timer shows its next run; the fingerprint is the
one the Mac printed; and the last line prints an error. That error is what you want: the server must
hold only the public key.

A warning `DEST (…) is on the same filesystem as the data directory` is expected: an archive on this
disk dies with it. 3.4 copies every archive to the Mac.

**If it fails:** find its message in the table at the end of [backup.md](backup.md). The same by hand:
[backup.md](backup.md), steps 3 to 5.

### 3.4 Mac: pull the archives every day (new)

```sh
deploy/mac/pull-backups.sh --install
```

It installs a daily pull (launchd) with an rsync key that can only read the archives.

**Success:** it says the pull is installed, and the newest archive is on the Mac. The same by hand:
[backup.md](backup.md), step 6.

### 3.5 Mac: test a restore (new)

```sh
deploy/mac/restore-test.sh newest
```

**Success:** one block that says PASS. Before the wizard's page P3 the archive holds no ring key; the
block says so, and that is expected until then.

**If it fails:** anything but PASS is a fail, whatever the other lines say. A decrypt that failed can
still end in `ok`: it does not count. Send the block, and only the block. Never send, paste or
photograph the output of `cli ring show-key`: it is the ring's key in clear. The same by hand:
"Test a restore" in [backup.md](backup.md).

Backups are done. Restoring onto the server is **not** part of setup:
[disaster-restore.md](disaster-restore.md) is only for after the server's disk is lost.

## 4. The app on the phone

### Keep the app, its team and its bundle id

Read this before the first install. The first install fixes the team and the bundle id for good.

> [!CAUTION]
> **After the switch-over (reset day, once this app has put its key on the ring), the app's data
> cannot be rebuilt yet.** The ring's entry, its sync position and its key live only in the app's data
> and Keychain on this iPhone. If they are lost, the app cannot sync this ring again: **Start** stops
> at its first step with "This ring is registered on your server, not authorised for a new pairing.",
> while the ring's memory fills up and overwrites its oldest data. A way to take the ring over again is
> planned (WP-R), but it does not exist yet.
>
> Until it does, **never**:
>
> - **delete the app** from the iPhone (and so never reinstall it);
> - **change the team or the bundle id** in `ios/Local.xcconfig`. Both are fixed from the first
>   install on the phone: iOS ties the app's data and Keychain to them. With another bundle id, Xcode
>   installs a second, empty app beside it. With another team and the same bundle id, iOS refuses the
>   install ("the application-identifier entitlement does not match that of the installed
>   application") and Xcode offers to delete the app and install again: **do not accept**;
> - **restore the iPhone from a backup or move to a new iPhone** and expect the app to carry on: its
>   ring data is left out of backups;
> - **tap Forget This Device for the ring** in iOS Settings > Bluetooth: the phone loses its bond with
>   a ring that already holds the key, and this build cannot pair it again;
> - **reset the iPhone's settings or erase it:** Settings > General > Transfer or Reset iPhone > Reset >
>   **Reset All Settings** or **Reset Network Settings**, and Transfer or Reset iPhone > **Erase All
>   Content and Settings**. Each of them drops the phone's Bluetooth pairings, as Forget This Device
>   does, so the phone loses the ring in the same way. **Never try any of them on this phone** to see
>   whether the pairing survives: if it does not, there is no way back;
> - **run `cli ring end-ownership`** for the ring: an ended ring cannot be authorised again;
> - **give the Oura app Bluetooth access again** (Settings > Privacy & Security > Bluetooth > **Oura**
>   stays off; on a new install of the Oura app, tap **Don't Allow**): with it, the Oura app could
>   replace the ring's key with its own.
>
> Also don't force-quit the app (swipe it away in the app switcher): that does not lock you out, but
> iOS stops waking it for the ring, so it stops syncing until you open it again.
>
> **What to do instead:** install every new build *over* the app, with the same team and bundle id
> (7.4). An update keeps the app's data and Keychain; so does the yearly renewal. If something seems to
> call for one of the steps above, stop and ask.

### 4.1 Mac: Xcode and XcodeGen

- Install Xcode 16 or later from the App Store; the newest is best. Open it once to accept the
  licence.
- Add the iOS platform: Xcode > Settings > Components.
- Sign Xcode in with the Apple ID of your paid team: Xcode > Settings > Accounts.

```sh
xcode-select -p
brew install xcodegen
```

**Success:** the first line prints a path inside `Xcode.app`. If it does not, run
`sudo xcode-select -s /Applications/Xcode.app`.

### 4.2 Mac: your team and the app's bundle id

Use a paid Apple Developer Program team. A free Personal Team's profile lasts 7 days, after which iOS
no longer starts the app, not even in the background, so the syncs stop without a warning. Never use
a Personal Team for this app, not even once: a bundle id once registered to a Personal Team may then
be refused to every other team.

```sh
touch ios/Local.xcconfig
open -e ios/Local.xcconfig
```

Write these two lines in it, with your values in place of the examples, and save:

```text
DEVELOPMENT_TEAM = ABCDE12345
CRACKED_OURA_BUNDLE_ID = com.example.ring
```

- `DEVELOPMENT_TEAM` is your team's id: Xcode > Settings > Accounts > your team, or
  developer.apple.com > Account > Membership details.
- `CRACKED_OURA_BUNDLE_ID` is the app's bundle id: a reverse-DNS name of your own, such as one built
  from a domain you own. Not `org.crackedoura.ring`: that one is for the simulator only, and a build
  for an iPhone refuses it.
- Settle both before the first install on the phone, then never change them (the box above).
- Keep both values in your password manager. This file is their only other copy, and a new Mac or a
  fresh clone needs exactly these two.
- Don't choose a team in Xcode's Signing & Capabilities. Xcode reads this file through
  `ios/Signing.xcconfig`, and the next `xcodegen generate` drops a choice made there anyway.

```sh
git check-ignore ios/Local.xcconfig
```

**Success:** it prints `ios/Local.xcconfig`: git ignores the file, so it never reaches the public
repository.

### 4.3 iPhone: Developer Mode

Connect the iPhone to the Mac, tap **Trust**, and open Xcode once with the iPhone connected. Then, on
the iPhone, turn on Settings > Privacy & Security > Developer Mode (the switch appears only after
that) and restart when asked.

### 4.4 Mac: check the build

```sh
git pull
ios/scripts/mac-check.sh --device
```

It builds and tests the app, then a signed build for the iPhone. It takes a while.

**Success:** every step of its summary passes, `xcode-device` included.

**If it fails:** if a step reports "no devices" or "No profiles", the iPhone is not registered with
your team yet. Open the project (`open ios/OuraRing.xcodeproj`), pick your iPhone as the run
destination, press **Register Device** under target **OuraRing** > Signing & Capabilities, and run the
check again. For anything else, send its summary (`ios/mac-results/<commit>/summary.md`). Read it
first: the script removes your names, ids and paths, but the repository is public.

### 4.5 Mac: install the app

```sh
open ios/OuraRing.xcodeproj
```

In Xcode, pick the scheme **OuraRing** and your iPhone, then press Run. Target **OuraRing** > Signing &
Capabilities shows your team and bundle id; do not change them there.

If iOS says "Untrusted Developer", go to Settings > General > VPN & Device Management on the iPhone,
open your developer app entry and tap **Trust**. Then press Run again.

**Success:** **Ring Sync** opens. Its Status tab says "No server is set up on this phone. Import a
pairing bundle on the Server screen."

- This is the app's first install: from here on its team and bundle id stay as they are, and every
  build goes over this app. If Xcode ever offers to delete the app to install, refuse.
- No Bluetooth prompt should appear now: the app asks on the wizard's page P5. If one appears anyway,
  tap **Allow** and say so.
- Note today's date. The development profile runs out after a year (7.4): set a reminder for 11 months
  from now.
- Do not tap **Start** on the Ring tab yet. That is step 6.

## 5. Connect the phone

### 5.1 Server: set the instance role (permanent)

**This is permanent.** The role is written once into the data directory, and no command changes or
removes it. A server with the role `live` decodes ring data and takes ring uploads. Run it only on this
server's data directory (`CRACKED_OURA_DATA_DIR` unset, 1.1), and only once steps 1 to 3 have passed.

```sh
backend/venv/bin/python -m backend.src.cli ring init-role live
backend/venv/bin/python -m backend.src.cli ring status
```

**Success:** `The data directory … has the role live. A running server uses it at once and starts
decoding within a minute; no restart is needed.` Then `ring status` starts with `Instance role:
live`.

**If it fails:** `This data directory already has the role scratch` means this directory is marked as a
rehearsal one: stop.

### 5.2 Server: issue the app's bundle

Not with `sudo`. The first line makes a name that was never used before: a name can be used only once,
also after it was revoked.

```sh
NAME=ring-app-$(date +%Y%m%d-%H%M)
deploy/remote-access/oura-access.sh add-app "$NAME"
```

**Success:** `App device '…' added. Its files:`, then the bundle's path, the path of its password file,
and the `rm -r` line that deletes the bundle. Keep this terminal open, with that output on screen,
until 5.7.

### 5.3 Server: install it into nginx

```sh
sudo deploy/remote-access/oura-access.sh install
```

**Success** and **if it fails:** as in 2.3. It adds the app's certificate to nginx.

### 5.4 Server: check the nginx site for ring uploads (read-only)

The phone's uploads go through the site's `location /`. The template sets what they need there:
`client_max_body_size 2100m`, `proxy_request_buffering off`, `proxy_read_timeout 300s` and
`proxy_send_timeout 300s`. Check that the live site is exactly the template. None of these lines needs
`sudo`, and none changes anything:

```sh
PORT=$(sed -n 's/^PORT=//p' ~/.local/share/CrackedOura/pki/access.env)
diff <(deploy/remote-access/oura-access.sh render "$PORT" /etc/nginx/cracked-oura) /etc/nginx/sites-available/cracked-oura && echo "the live site matches the template"
grep -nE 'client_max_body_size|proxy_request_buffering|proxy_(read|send)_timeout' /etc/nginx/sites-available/cracked-oura
readlink -f /etc/nginx/sites-enabled/cracked-oura
```

**Success:**

- `diff` prints nothing, and then `the live site matches the template`;
- `grep` prints exactly these four lines:

  ```text
  62:        client_max_body_size 2100m;
  63:        proxy_request_buffering off;
  65:        proxy_read_timeout 300s;
  66:        proxy_send_timeout 300s;
  ```

- `readlink` prints `/etc/nginx/sites-available/cracked-oura`.

**If it fails:** if `diff` shows differences, run 5.3 again and repeat this step. If they are still
there, stop and send the diff with the hostname replaced by `<host>`.

### 5.5 Mac: copy the bundle and AirDrop it

The server is Linux, so it can't AirDrop. Copy the bundle to the Mac, AirDrop it from there, then
delete every copy (5.7). The bundle holds the app's device token in clear, and its certificate is
protected only by the password. As before, type the server's ssh name when `read` waits:

```sh
read -r SERVER
mkdir -m 700 ~/oura-bundle
BUNDLE=$(ssh "$SERVER" 'ls -t /tmp/oura-app-bundle.*/*.ouraring | head -1')
echo "$BUNDLE"
scp "$SERVER:$BUNDLE" ~/oura-bundle/
open ~/oura-bundle
```

`echo` must print the bundle path that `add-app` printed. If it prints another path or nothing, stop and
ask.

AirDrop needs Wi-Fi and Bluetooth on, on both devices. In the Finder window, Control-click the
`.ouraring` file, choose **Share** > **AirDrop** and pick your iPhone.

### 5.6 iPhone: import the bundle, over mobile data

1. On the iPhone, open the file with **Ring Sync** (from the AirDrop prompt or the Share sheet). Files'
   preview has no import. The app opens on its **Server** tab, where the passphrase field and the
   **Import** button are.
2. Turn **Wi-Fi off** (Settings > Wi-Fi), so that the import goes over mobile data. That proves the
   phone reaches your server from outside your home, as it must every day.
3. Read the password on the server, in the terminal of 5.2, and type it on the phone:

   ```sh
   cat ~/.local/share/CrackedOura/pki/devices/"$NAME".password
   ```

   Never copy the password file to the Mac: together with the bundle it is the app's whole
   credential.
4. Tap **Import** and confirm the host when asked. Then turn Wi-Fi on again.

**Success:** the app shows `This phone now uses your server at …`, and only that. The app deletes its
own copy of the bundle. (This is the project's test J6.)

**If it fails:** any other message, a `Not imported: …` one included, is a fail. Stop and send the
message with the host replaced by `<host>`.

### 5.7 Mac and Server: delete the other two copies

On the Mac:

```sh
rm -r ~/oura-bundle
```

On the server, run the `rm -r /tmp/oura-app-bundle.…` line that `add-app` printed in 5.2.

## 6. The ring

> **STOP if your ring differs.** These steps were measured on an Oura Ring 5 with firmware 2.2.12.
> If your ring is another model, or its firmware differs from 2.2.12, stop. The research checks in
> [dev/](dev/) (the J tests, `KEYED_PROBE_REPLY`, the rehearsal) must be repeated first. The Oura app
> shows the model and the firmware: tap the battery icon, then **My Devices**.

### 6.1 Server: authorise the ring's serial

The serial is on the label of the ring's box, and in the Oura app: tap the battery icon, then **My
Devices**. It is letters and digits only. On the server you type it once, here; the app asks for it once
more at **Start** (6.3). Don't paste it anywhere public.

Type the serial at the prompt:

```sh
read -r -p 'Ring serial: ' SERIAL
backend/venv/bin/python -m backend.src.cli ring authorise "$SERIAL"
```

**Success:** `Ring … is authorised on this server (id …). Its app can now register it; …`. Running it
again prints `… was already authorised …; nothing changed.`

In a new terminal, later steps take the serial from the server instead:

```sh
SERIAL=$(backend/venv/bin/python -m backend.src.cli ring status | awk '$1 == "Ring" && $3 ~ /^(authorised|registered)/ {sub(/:$/, "", $2); print $2}')
echo "$SERIAL"
```

It must print the serial, and only that.

### 6.2 Server: back up again

```sh
deploy/backup-data.sh
systemctl --user list-timers cracked-oura-backup.timer
```

**Success:** `backup-data: wrote …/cracked-oura-<time>.tar.gpg (…)`. The new archive has the app's
device token, the new `devices.map` and the ring's authorisation. The wizard's first page (P1) needs a
successful backup less than 48 hours old; the daily timer keeps it fresh.

### The STOP box

> **STOP: do not reset the ring yet.** Part 1 of the wizard (**Start**, then P1 to P5) sends nothing to
> the ring. The reset is part 2: after P5's **Continue**, page R2 asks you to reset the ring in the
> Oura app. Go past P5 only when all of these hold (the design's switch-over conditions, K5):
>
> 1. The J tests before the reset have passed: J1 to J4, and J6 (J5 comes after the switch-over). J1
>    to J4 are project research, done once for an Oura Ring 5 with firmware 2.2.12
>    ([dev/ring-device-tests.md](dev/ring-device-tests.md)); your J6 is the import over mobile data in
>    5.6.
> 2. `KEYED_PROBE_REPLY` was set from J3's result in its own commit, and only `.refused` lets the
>    reset day go ahead. It is `.refused` on `main` (project research, done once for that ring).
> 3. The app on the phone was built from a commit that has that change: a build of current `main`
>    (4.5 or 7.4). An older build stops before R2 with "This build does not pair: KEYED_PROBE_REPLY
>    must be .refused …": then stop, and do not reset the ring.
> 4. The rehearsal has passed, its crash-safety step included (project research, done once:
>    [dev/ring-rehearsal.md](dev/ring-rehearsal.md)). Another model or firmware: see the STOP line at
>    the top of step 6.
> 5. A restore test has really succeeded: PASS in 3.5. A run that printed only `ok` does not count.
>    Its key lines come in 6.5, and again in 6.10 once the ring holds the key.
> 6. Part 1 of the wizard is finished: it has reached its page P5, "Ready for reset day. …" (6.3).
> 7. The Oura membership and the dashboard's Oura export automation (2.5) are still on, and you know
>    when to take the final Oura export: on reset day, after R2's "Sync the ring one last time in the
>    Oura app". The readings that sync uploads reach Cracked Oura only through an export requested
>    after it. Keep the membership and the automation until that export has arrived and been imported
>    (6.10).

### 6.3 iPhone: part 1 of the wizard, P1 to P5 (any day; nothing reaches the ring)

On the **Ring** tab, type the ring's serial in "Ring serial" and tap **Start**. A page without buttons
shows a spinner and moves on by itself. The step names (P1, R2, …) are the design's; the app does not
show them.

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

You can leave the app on P5's page, or close it: **Continue** on the Ring tab's start page brings P5
back. Tap P5's **Continue** only on reset day, once every item of the STOP box holds.

### 6.4 Server: confirm your written copy of the key

From P3 on, the server holds the ring's key. Tell it that your written copy matches. Type the 32
characters from your copy when asked (they are not shown):

```sh
backend/venv/bin/python -m backend.src.cli ring confirm-key "${SERIAL:?}"
backend/venv/bin/python -m backend.src.cli ring status
```

(`SERIAL` is set in 6.1; in a new terminal, run 6.1's last two lines first.)

**Success:** `The offline copy of the key with fingerprint … for ring … is confirmed.`, and the `key`
line of `ring status` says `2 of 2 copies confirmed (offline copy confirmed)`. Without this,
`ring status` keeps the warning `Fewer than two confirmed copies of this ring's key exist.`

**If it fails:** `That is not the key stored for ring …` means your copy differs. Check it character by
character. Don't go on to reset day with a copy that does not match.

### 6.5 Server, then Mac: back up and test a restore with the key

```sh
deploy/backup-data.sh
```

Once the Mac has pulled this archive (3.4 pulls once a day), test it there:

```sh
deploy/mac/restore-test.sh newest
```

**Success:** PASS, and the block lists the ring's serial with the same fingerprint as the `key` line of
`ring status`. That proves the key's backup before the reset; 6.10 does it again afterwards.

**If it fails:** no `ring_keys.json`, a missing serial or another fingerprint means the archives do not
hold the ring's key. Stop and ask.

### 6.6 iPhone: reset day, R1 to R17

This is the switch-over itself: the ring is reset in the Oura app, and Ring Sync installs your key on
it. Read the STOP box again first: every item must hold.

**Before you start.**

- You need to be at home, with the ring, its charger, the iPhone charged, about an hour, and the Oura
  app still on the phone.
- Keep every other Oura ring (someone else's, an old one) out of Bluetooth range, in another room, for
  the whole reset day. At R5 the phone connects to the first Oura ring it finds.
- The Oura app needs its Bluetooth access for R2's last sync: Settings > Privacy & Security >
  Bluetooth > **Oura**: on.

From P5's **Continue** until R17, keep the app in front and the phone unlocked, except where R2 to R4
send you to the Oura app or to Settings. The app turns auto-lock off on the pages where it talks to the
ring. Put the ring on its charger next to the phone.

| step | the page shows | you do |
|---|---|---|
| R1 | "Checking your server again before the ring is touched." | nothing |
| R2 | "Sync the ring one last time in the Oura app, then reset the ring in the Oura app. …" and "Done?" | In the Oura app, sync the ring and wait until the sync has finished. Then reset the ring in the Oura app (its factory reset), and note the time you reset it. Then tap **Done**. From here the ring takes the key of any phone in range: finish today |
| R3 | "In iOS Settings, turn off Bluetooth for the Oura app, or delete the Oura app, …" and "Done?" | Settings > Privacy & Security > Bluetooth > **Oura**: off (or delete the Oura app). Then close the Oura app: swipe it away in the app switcher. A running Oura app can hold the ring's Bluetooth link, and then R5 cannot connect. **Done** |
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

### 6.7 When the wizard stops

A stop page shows the reason and buttons: **Retry**, and where they are safe, **Start over** and
**Abandon this pairing**. The app offers only what is safe at that point: Start over goes back to R5 or
to R2, and Abandon closes the wizard, which it allows only while none of your key can have reached the
ring. Read the page's text first: it says what happened and what to do. What a stop means depends on
where it happens. The pages never show the step names, but two things on a stop tell the cases apart: a
stop that says "do not use Forget This Device" is the case "From the first time the wizard reaches R9"
below; a stop that offers **Abandon this pairing** is one of the two cases before it, or the
refused-outright stop of that case.

- **Before R2's Done** (P1 to R2, including "The ring was not reset. Nothing has been changed."): the
  ring is untouched and still the Oura app's. Fix what the page names, then tap **Retry**. The usual
  ones: "Your server's last backup is more than 48 hours old. Run a backup first." (run
  `deploy/backup-data.sh` on the server); "No server is set up on this phone. …" (step 5). "This build
  does not pair: KEYED_PROBE_REPLY must be .refused …" means the app on the phone is not the build of
  STOP box item 3: stop there, and do not reset the ring.
- **After R2's Done, in a pairing that has never reached R9 (R3 to R8):** the ring is reset and holds
  no key of yours. Follow the page; a ring next to the phone and **Retry** fixes most. If R5 cannot
  connect, check that the Oura app is closed (swipe it away in the app switcher), then tap **Retry**.
  "The ring answered that it holds a key, so it is not reset." means the Oura app's reset did not
  happen; as the page says, tap **Start over** (it leads back to R2), turn the Oura app's Bluetooth
  access back on, reset the ring in the Oura app again, then repeat the steps. "This is not the ring
  this pairing is for (its serial differs)." means another Oura ring answered: take it to another
  room, then tap **Retry**. If you cannot finish today, tap **Abandon
  this pairing**; the start page then says "The pairing was abandoned. If the ring's reset took, …".
  Then turn the Oura app's Bluetooth access back on (Settings > Privacy & Security > Bluetooth >
  **Oura**) and set the ring up again with the Oura app.
- **From the first time the wizard reaches R9:** from then on, and also at R5 to R8 after a **Start
  over** from R9 or later, your key may be on the ring, and then only this phone, with your key, can
  reach it. Any page that says "This app has sent its key to the ring" is this case. **Do not reset
  the ring in the Oura app and do not use Forget This Device.** Put the ring on its charger next to the
  phone and tap **Retry**, or **Start over** where the page offers it. These stops offer no **Abandon
  this pairing**, except one: "The ring refused this app's key, so the key is not on the ring." There
  the ring refused every install outright, so none of your key is on it, and its text gives two
  choices: tap **Start over** to send the key again, or tap **Abandon this pairing** and set the ring
  up again with the Oura app. Abandon there means: turn the Oura app's Bluetooth access back on
  (Settings > Privacy & Security > Bluetooth > **Oura**) and set the ring up in the Oura app; the start
  page says "The pairing was abandoned. If the ring's reset took, …". A page that says "Ring sync is
  stopped: …" with **Clear the stop** means the app stopped talking to the ring on purpose (for
  example, the ring refused your key twice): stop and ask before you tap anything. If **Retry** keeps
  failing, stop and ask; don't improvise.
- **R16:** "The first reading of the ring did not finish. …": tap **Retry**; the phone also reads the
  ring by itself later. "The ring refused to send its history (2f 02 00 41); …": tap **Retry**, and
  answer **Turn it on** when the bundling question comes.
- "The pairing was interrupted. Tap Retry to go on.": tap **Retry**.

If a page or a stop is not described here, stop and send its text. No page shows the key except P4's.

### 6.8 iPhone, then Server: the reset-day check (until the automatic check lands)

This checks the first reading of the ring (R16): that the factory reset kept no records of the ring's
old memory. Run it after R16 and before the app's next background sync, about three hours after R16.
You need the time you reset the ring at R2.

1. On the iPhone, the Status tab must show `Batches waiting: 0.` and no `Rejected batches:` line.
   Until then some of R16's records have not reached the server. A `Rejected batches:` line means some
   never will: stop and ask. If `Batches waiting` does not reach 0, stop and ask.
2. On the server, run the read-only queries of
   [dev/ring-m-rows.sql](dev/ring-m-rows.sql) into a file, then show the part this check reads, Q8f:

   ```sh
   F=~/m-rows-$(date +%F-%H%M).txt
   sqlite3 -readonly -header -column ~/.local/share/CrackedOura/oura_database.db < docs/dev/ring-m-rows.sql > "$F"
   sed -n '/^== Q8f/,/^== Q10a/p' "$F"
   ```

**Pass:** Q8f has at least one row (each retry of R16 adds one), and every row has:

- `own_ms` filled (not empty);
- `above_own` 0;
- `descents` 0;

and the rows' `new` add up to at most 4,096, or about 1,700 times the hours from the reset to R16's
last attempt, when that is more. If you did not note the reset time, use the time you tapped **Done**
at R2.

**If it fails,** or Q8f has no row: the reset may have kept records of the old memory. Send the file
and ask before the next sync. If no answer has come shortly before that sync is due, hold syncing:
Settings > Bluetooth, off (the switch in Control Center is not enough). Leave it off until the answer.
While it is off, the app's connects fail before any command reaches the ring; that does no harm, and
the ring's key and its pairing with the phone stay as they are. Turning Bluetooth back on starts a
sync as soon as the ring is near, so turn it on only once the answer says so. Never tap Forget This
Device to hold syncing: that removes the phone's pairing with the ring.

The full rule behind this check is in
[dev/ring-device-tests.md](dev/ring-device-tests.md#m-8-from-the-servers-raw-store) (project research).

### 6.9 Server: note the ring's start and back up

Once the wizard has finished and its first reading (R16) has reached the server:

```sh
backend/venv/bin/python -m backend.src.cli ring status
deploy/backup-data.sh
```

**Success:** `Ring …: registered`, then its `start` line, and the backup's `wrote` line.

Write down the `start` line, for example `start           2027-01-15T07:00:00`, with the UTC offset the
phone's time zone had that day added: `2027-01-15T07:00:00-05:00`. If the Mac is in the same time zone,
`date +%z` on the Mac prints the offset: `-0500` is written `-05:00`. The line is the ring's local time and carries no offset
itself. After a restore from an archive older than this backup, the server gives the ring a new, later
start, and `cli ring set-cutover` needs this note to put the old one back
([disaster-restore.md](disaster-restore.md)). Keep it in your password manager.

From here on the archives hold the ring's key and its registration.

### 6.10 Mac, then the dashboard: the restore test with the key, and the final Oura export

1. Once the Mac has pulled the archive of 6.9 (3.4), test it:

   ```sh
   deploy/mac/restore-test.sh newest
   ```

   **Pass:** the `key` line of `ring status` in 6.9 ends with `; proven on the ring` (not `not yet
   proven on the ring`); the block says PASS; and it lists the ring's serial with the fingerprint of
   that `key` line. If `ring_keys.json` is missing, the serial is not listed, or the fingerprint
   differs, the archives do not hold the ring's key: stop and ask. Send only the lines of the restore
   block, never `show-key`'s output: it is the key in clear.
2. Request the final Oura export now: let the dashboard's Oura export automation request it, or request
   it yourself at https://membership.ouraring.com/data-export. Any export requested from now on was
   requested after R2's last Oura sync, so it holds that sync's readings. When it has arrived, import
   it (the automation does, or import the zip on the dashboard). Only then cancel the membership or
   turn the automation off.

### 6.11 From now on, never

Until the app can take the ring over again (WP-R), every rule of "Keep the app, its team and its
bundle id" (step 4) holds. **Never:**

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

Also **do not force-quit the app** (swipe it away in the app switcher): iOS does not wake an app that
was swiped away, so it stops syncing until you open it again.

Setup is done.

## 7. Daily life

### 7.1 Server: updates (new)

```sh
deploy/update.sh
```

It notes the commit that runs now, updates the checkout, takes a backup, restarts the service and
checks it. If the check fails, it goes back to the noted commit by itself.

**Success:** it ends by saying the new commit runs and the check passed.

**If it fails:** if it says it went back, the old commit runs again on the migrated database, which is
safe: the migrations only add tables, columns and indexes. Send its output. If the data itself is in
doubt, the backup it took is there ([disaster-restore.md](disaster-restore.md)); ask first.

What it does, should you ever need it by hand:

```sh
git status --short
OLD=$(git rev-parse HEAD)
echo "$OLD"
git pull --ff-only
backend/venv/bin/python -m pip install -r backend/requirements.txt
cd frontend
npm ci --legacy-peer-deps
npm run build:web
cd ..
deploy/backup-data.sh
systemctl --user restart cracked-oura
for _ in $(seq 60); do curl -fs http://127.0.0.1:27419/api/health && break; sleep 0.5; done; echo
systemctl --user is-active cracked-oura
journalctl --user -u cracked-oura --since "-5 min" --no-pager | grep -E 'Schema v|Rebuilt|Migration step|Could not|Cannot add|ERROR'
```

- `git status --short` must print nothing. Write down what `echo "$OLD"` prints: it is the way back.
- With a venv that has no pip, use `uv pip install --python backend/venv/bin/python -r
  backend/requirements.txt` (1.2). Never `npm run build` (1.2).
- **Pass:** `{"ok":true}` and `active`. Starting runs the migrations: missing tables, columns and
  indexes are added, and the data is left as it is.
- The journal line `Schema v… (was …): …` appears only when something was added; no such line is a
  pass too. `Rebuilt ring_decode_state` is a repair the server makes at startup of a table that an
  early branch build made wrong (nullable columns that would re-decode the whole ring history every 30
  seconds); it is fine.
- Stop and send the lines if you see an `ERROR` line, `Could not add column …`, `Could not create
  index …` or `Cannot add primary key column …` (the last three are only warnings, and the service runs
  on without that column or index).
- Then this read-only query must print four lines, each with `|1|` in the middle:

  ```sh
  sqlite3 -readonly ~/.local/share/CrackedOura/oura_database.db "SELECT name, \"notnull\", dflt_value FROM pragma_table_info('ring_decode_state') WHERE name IN ('collided_by_chunk','undated_windows','far_windows','redecode_requests') ORDER BY name;"
  ```

**Going back by hand** (the health line printed only an empty line, the service is not `active`, or
the journal shows one of the lines above):

```sh
git checkout "$OLD"
backend/venv/bin/python -m pip install -r backend/requirements.txt
cd frontend
npm ci --legacy-peer-deps
npm run build:web
cd ..
systemctl --user restart cracked-oura
```

Then send what you saw. `git checkout main` brings the checkout back to `main` later.

### 7.2 Server: the doctor (new)

```sh
deploy/doctor.sh
```

It only reads. It prints each item of this guide as done or not done, and the next command to run.
Run it after an update, after a chore, or whenever something seems off.

### 7.3 Backups and restore tests

- The server backs up once a day (04:30 plus up to 10 minutes) and keeps the newest 30 archives. The
  Mac pulls them once a day (3.4).
- The app's Status tab and `cli ring status` warn when the last backup is more than 48 hours old.
- Test a restore on the Mac once a month, and after any change to the ring setup:
  `deploy/mac/restore-test.sh newest` (3.5). PASS only.
- Take a backup right after any change to the ring setup: `deploy/backup-data.sh`.
- If the server's disk is lost, and only then: [disaster-restore.md](disaster-restore.md).

### 7.4 Mac: app updates and the yearly profile (new)

```sh
git pull
ios/scripts/update-phone.sh
```

It builds the app and installs it over the one on the phone. It refuses to run if the team or the
bundle id differs from the installed app's. Never work around that refusal, and never delete the app
to make an install work (step 4).

**Once a year:** the paid team's development profile, and the membership itself, last a year. Before
the profile runs out, update the app as above (or press Run in Xcode, scheme **OuraRing**, with the
iPhone connected). That renews the profile and keeps the app's data. If the profile has already run
out, the app does not start, not even in the background, until you do this. Never delete the app to
fix a profile.

### 7.5 iPhone: every day with the ring

- **Keep the ring charged.** Do not let its battery run flat until the app update that handles a ring
  reboot has landed: a ring that runs flat restarts, and until that update the app can miss or re-read
  data after a restart that keeps the ring's memory.
- Don't force-quit Ring Sync. The Oura app's Bluetooth access stays off.
- Every rule of 6.11 holds.

## 8. Recurring chores

### 8.1 Server: add a browser device (a new Mac, an iPad, another phone's browser)

Pick a new name (lowercase letters, digits and `-`), then:

```sh
read -r -p 'Device name: ' DEVICE
deploy/remote-access/oura-access.sh add-device "$DEVICE"
sudo deploy/remote-access/oura-access.sh install
```

Install its `.mobileconfig` on the device as in 2.4, with its password from `$DEVICE.password`.

The ring itself stays with the one iPhone that holds its key. A second phone cannot take it over yet
(WP-R).

### 8.2 Server: retire a device

```sh
deploy/remote-access/oura-access.sh list
read -r -p 'Device name: ' DEVICE
deploy/remote-access/oura-access.sh revoke-device "$DEVICE"
sudo deploy/remote-access/oura-access.sh install
deploy/backup-data.sh
```

`revoke-device` runs without `sudo`: it refuses to run as root. It also revokes the ring token of that
name, if it has one. Never revoke the app name of the phone that holds the ring (the name you gave
`add-app` in 5.2): its app would stop uploading until it imports a new bundle under a new name (5.2 to
5.7).

### 8.3 A new ring (the old one lost or broken)

Stop and ask before you start: this guide has not been run for a second ring yet. It takes, in order:
`cli ring end-ownership` for the old ring with the time it stopped (this cannot be undone, so never for
a ring that still syncs), then 6.1 with the new ring's serial, and the wizard of step 6 with every
item of the STOP box.
