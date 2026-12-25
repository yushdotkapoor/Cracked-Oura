# Setup: the one guide

This is the only page you follow to set up and run Cracked Oura (your server and its iPhone app,
**Cracked Oura** on the home screen) with an Oura Ring 5 read over Bluetooth with your own key. Do the steps in order. Each step starts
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

- [disaster-restore.md](disaster-restore.md) is only for after the server's disk is lost, or when you
  are asked to after `deploy/update.sh` stopped with exit 3 (7.1). Never run it as a test.
- [dev/](dev/) is project research. Its before-reset half (the J tests J1 to J4, the J3 result, the
  rehearsal) was done for an Oura Ring 5 on firmware 2.2.12, so an owner of that ring skips it. J5 and
  the after-reset measurements are still open on the first ring (see
  [First ring only, until measured](#first-ring-only-until-measured)). An owner with another model or
  firmware follows those pages instead of skipping them (the STOP line of step 6).

[backup.md](backup.md) is the reference behind step 3: what an archive holds, the same steps by hand,
and a table of error messages.

**Where am I?** On the server, `deploy/doctor.sh` (new) prints each server-side item as done or not
done, and the next command to run. It only reads, so run it whenever you like. It does not check the
Mac or iPhone steps.

## What you need

- A Linux server that is always on, with git, Python 3.11 or later, sqlite3, gpg and nginx, and `sudo` for you.
- A DNS name that points at your home, such as your router's dynamic DNS name, and access to your
  router to forward one port.
- A Mac with Homebrew, and room for Xcode. ssh from the Mac to the server must work: `ssh <name>`
  logs you in, where `<name>` is what you type to reach the server.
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

Every Server command below runs from `~/Oura`. In a new terminal, run `cd ~/Oura` and
`echo "${CRACKED_OURA_DATA_DIR-unset}"` first; the second must print `unset`.

### 1.2 Server: install the backend

```sh
python3 --version
python3 -m venv backend/venv
backend/venv/bin/python -m pip install -r backend/requirements.txt
```

**Success:** the first line prints 3.11 or later, and pip ends without an error.

**If it fails:**

- `ensurepip is not available` at the venv line, or `No module named pip` with a venv that uv did not
  make: the system lacks Python's venv module. Run `sudo apt install python3-venv`, then
  `rm -rf backend/venv`, and run the block again.
- `No module named pip` with a venv that uv made (`grep '^uv' backend/venv/pyvenv.cfg` prints a line):
  uv leaves pip out. Install with uv instead:

  ```sh
  uv pip install --python backend/venv/bin/python -r backend/requirements.txt
  ```

### 1.3 Server: set the owner password

```sh
backend/venv/bin/python -m backend.src.cli set-password
```

Pick a strong password and keep it in your password manager. The CLI signs in with it, for example
to import an Oura export (6.10).

**Success:** `Password set. All existing browser/phone sessions have been signed out.`

### 1.4 Server: run it as a service

The recommended way is a **sandboxed system unit** that runs as you (not as root): it sees this checkout
and its Python read-only, its data directory read-write, and nothing else of your home (not your shell
files, `~/.ssh`, `~/.config/systemd`, or the certificate directory `pki/`). Run from `~/Oura`, as yourself:

```sh
cd ~/Oura
sudo deploy/systemd/system-unit.sh install
sudo loginctl enable-linger "$USER"
```

`install` writes `/etc/systemd/system/cracked-oura.service` with this checkout, your user and your data
directory (with `CRACKED_OURA_DATA_DIR` set, pass it: `sudo CRACKED_OURA_DATA_DIR=... deploy/...`), and a
polkit rule that lets only you start, stop and restart it without a password (so `deploy/update.sh`
runs without sudo). It starts the service and waits for `/api/health`. Lingering keeps the backup timer
(a user unit, step 3) running after you log out. Then check:

```sh
sudo deploy/systemd/system-unit.sh check
systemctl is-active cracked-oura
loginctl show-user "$USER" -p Linger
```

**Success:** `check` prints `ok:` four times (the checkout read-only, the data directory read-write,
`pki` and `/run/user` inaccessible) and an exposure line with a score around 1.0 (anything up to 2 is
fine; the word after it, such as `OK` or `SAFE`, depends on the systemd version); then `active`, then
`Linger=yes`.

**If it fails:** send what it printed and the last lines of the log:

```sh
journalctl -u cracked-oura --since "-5 min" --no-pager
```

Reading the system unit's log without sudo needs your user in the group `adm` or `systemd-journal`
(`id -nG` lists them); `deploy/update.sh` reads it too.

To go back to the user unit below: `sudo deploy/systemd/system-unit.sh remove`, then
`systemctl --user enable --now cracked-oura`.

**The older way, a user unit** (on hosts that restrict unprivileged user namespaces, as Ubuntu 24.04 does,
its sandbox lines are silently skipped):

```sh
mkdir -p ~/.config/systemd/user
sed "s|@REPO@|$PWD|g" deploy/systemd/cracked-oura.service > ~/.config/systemd/user/cracked-oura.service
systemctl --user daemon-reload
systemctl --user enable --now cracked-oura
sudo loginctl enable-linger "$USER"
```

Check it with `systemctl --user is-active cracked-oura`; its log is `journalctl --user -u cracked-oura`.

**From the user unit to the system unit**, from `~/Oura`, one line at a time:

```sh
systemctl --user disable --now cracked-oura
sudo deploy/systemd/system-unit.sh install
sudo deploy/systemd/system-unit.sh check
```

`install` refuses while the user unit is enabled or anything but the system unit listens on port 27419.
Run again, it re-renders the system unit and restarts it. The user unit's file stays in
`~/.config/systemd/user`, disabled, for the way back.

Every other command in these docs for the service (`systemctl stop`, `start`, `journalctl -u`) is for the
system unit; with the user unit, add `--user` (`deploy/doctor.sh` says which one runs).

The service listens on `127.0.0.1:27419` only. Never open port 27419 to the internet or forward it on
your router. Step 2 is the only way in from outside.

## 2. Remote access

nginx answers only devices that hold a key you issued. Everyone else gets a closed connection, with
no login page. The iPhone app needs this setup: Tailscale or an SSH tunnel are not enough for it.

### 2.1 Server: make the private CA for your DNS name

```sh
deploy/remote-access/oura-access.sh list
```

- It prints `Address: https://<host>:<port> …`: remote access is set up already. Don't run `init`
  again. Go to 2.3.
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

### 2.2 Server: a key for each browser device (no longer used)

No longer used: it made keys for the web dashboard in a browser, which is gone. The app gets its own key
in 5.2.

### 2.3 Server: install the nginx site, then forward the port

```sh
sudo deploy/remote-access/oura-access.sh install
```

**Success:** it ends with `Installed. Forward TCP <port> on your router to this machine, …`. Do that
now, in your router's admin page: forward TCP 27443 to this machine.

**Home Wi-Fi.** Some routers cannot loop a connection to their own public address back inside (no NAT
loopback). Then the DNS name works over mobile data but fails on your home Wi-Fi. The fix is a local
DNS record for the same name, in the router or a Pi-hole, pointing at the server's LAN address
(`hostname -I` on the server prints it first).

**If it fails:** if `nginx -t` refuses the site, the step puts the nginx files back as they were,
does not reload, and says so: fix what `nginx -t` names and run the step again. If it fails or is
interrupted after `nginx -t` passed (at the reload), it still puts the files back, but says:

> The nginx files are back as they were before this install, but nginx may already have loaded the new
> ones: run 'sudo nginx -t && sudo systemctl reload nginx' to load these.

Know its limit: this step runs the checkout's own `oura-access.sh` and template as root, and the
service runs as your user from that same checkout. So whoever takes over the service can change what
this step runs; its checks on `pki/` do not prevent that.

### 2.4 Mac: install the device keys on the Mac and the iPhone (no longer used)

No longer used: it installed the browser keys of 2.2. The app installs its own in 5.6.

### 2.5 Mac: sign in to Oura (the export automation) (no longer used)

No longer used: the export automation is gone. You request Oura exports yourself and import them with
the CLI (6.10).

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

Every Mac command below runs from this checkout. If you cloned it somewhere else, use that folder: the
one that holds `ios/scripts/update-phone.sh`. This finds it (`cd` into the part before
`/ios/scripts/update-phone.sh`, in double quotes if the path holds a space):

```sh
find ~ -maxdepth 6 -path '*ios/scripts/update-phone.sh' 2>/dev/null
```

If it prints nothing, allow Terminal's access prompt or raise the 6. If you refused that prompt earlier,
macOS won't ask again: allow Terminal under System Settings > Privacy & Security > Files and Folders. If it
prints more than one path, use the one you update the phone from.

### 3.2 Mac: create the backup key (new)

```sh
brew install gnupg
deploy/mac/backup-key.sh
```

It makes the GPG key "Cracked Oura backup" (or uses the one this Mac already has). gpg asks for a
passphrase twice: once to make the key, once to export it. Pick a strong one and keep it in your
password manager.

**Success:** it prints `The backup key "Cracked Oura backup", fingerprint:` and 40 hex characters, then
the public key, from `-----BEGIN PGP PUBLIC KEY BLOCK-----` to `-----END PGP PUBLIC KEY BLOCK-----`.
Keep this window open for 3.3.

It also names a new folder, `~/cracked-oura-backup-key-<date>.…`, with `secret-key.asc` and
`revocation-certificate.rev` in it. Move that folder into your password manager or onto a USB stick
that stays offline, then run the `rm -rf` line it prints. If the Mac is lost with the key and there is
no other copy, no backup can ever be opened again.

**If it fails:** it says what went wrong and keeps no secret key. If it says `NO revocation
certificate`, run the `gpg --output … --gen-revoke …` line it prints. If it finds more than one key
named "Cracked Oura backup", stop and ask. The same by hand: [backup.md](backup.md), steps 1 to 3.

### 3.3 Server: set up the backup (new)

```sh
deploy/backup-setup.sh
```

Paste the public key from 3.2, every line from `-----BEGIN` to `-----END`. Then press Enter and Ctrl-D.
It imports the key, writes `backup.conf`, checks it, takes the first backup and turns on the daily
timer.

**Success:** the fingerprint it prints equals the one the Mac printed, and it ends with `Done. Next, on
the Mac: deploy/mac/pull-backups.sh --install …`. Then:

```sh
gpg --list-secret-keys "Cracked Oura backup"
```

This must print an error. That is what you want: the server holds only the public key.

- If it says `Lingering is off`, run the `sudo loginctl enable-linger …` line it prints.
- If it says `rrsync is not installed here`, install rsync 3.2.4 or later (it brings `rrsync`) before
  3.4. 3.4 shows how to check.
- A warning `DEST (…) is on the same filesystem as the data directory` is expected: an archive on this
  disk dies with it. 3.4 copies every archive to the Mac.
- Optional: to also upload each archive to an S3 bucket, add an `S3=s3://<bucket>/<prefix>/` line to
  `backup.conf`; see "Off-machine copy to S3" in [backup.md](backup.md).

**If it fails:** `refused: … Nothing was imported or written.` means the paste held something else than
one public key: paste only the public block of 3.2. For other messages, find them in the table at the
end of [backup.md](backup.md). The same by hand: [backup.md](backup.md), steps 3 to 5.

### 3.4 Mac and Server: pull the archives every day (new)

The pull needs `rrsync` on the server. On the server:

```sh
command -v rrsync
```

It must print a path. If it prints nothing, install rsync 3.2.4 or later (it brings `rrsync`) and check
again.

On the Mac, type the server's ssh name (what you type after `ssh`) when `read` waits:

```sh
read -r SERVER
deploy/mac/pull-backups.sh --install "$SERVER"
```

It makes a key that can only read the archives, then prints ONE line that starts with
`restrict,command="rrsync -ro`. Add exactly that one line on the server, the
`restrict,command="rrsync -ro …"` part included. Never use `ssh-copy-id` for this key: it would add
the key without that part, and the key could then run any command on the server.

On the server, run the three lines below, paste the printed line, then press Enter and Ctrl-D. The
`echo` line adds an empty line first, so the new line cannot run onto the file's last key; ssh
ignores empty lines.

```sh
mkdir -p -m 700 ~/.ssh
echo >> ~/.ssh/authorized_keys
cat >> ~/.ssh/authorized_keys
```

Then press Enter on the Mac. ssh may ask you to confirm the server's host key.

**Success:** `The pull worked: … archives in ~/CrackedOuraBackups.`, then `Installed: a pull daily at
09:00 into ~/CrackedOuraBackups. A failure shows a notification.` The Mac pulls at 09:00, or when it
wakes if it slept through that time.

**If it fails:** `the server ran a command for this key` means the key works on the server without
the `restrict,command=…` part. On the server, open `~/.ssh/authorized_keys`, delete the line that ends
in `cracked-oura-backups`, and ask before you go on. The same by hand: [backup.md](backup.md),
step 6.

To pull at once, at any time, and see how it went:

```sh
launchctl kickstart -k gui/$(id -u)/org.crackedoura.pull-backups
tail -3 ~/Library/Logs/cracked-oura-pull-backups.log
```

The log's last line reads `<date> <time> ok` once the pull is done (or `… FAILED after … tries`).

### 3.5 Mac: test a restore (new)

```sh
deploy/mac/restore-test.sh newest
```

It decrypts the newest archive in `~/CrackedOuraBackups` (gpg may ask for the passphrase) into a private
temporary folder, checks it, and deletes it again.

**Success:** one block that starts with `==== restore test: PASS ====`. Its `gpg and tar` line says
`both succeeded` and its `integrity` line says `ok`. Before the wizard's page P3, its `ring keys` line says `none: the
archive has no ring_keys.json`: that is expected until then.

**If it fails:** `==== restore test: FAIL ====` means this archive does not count as restored, whatever
the other lines say. Send the block, and only the block. Never send, paste or photograph the output of
`cli ring show-key`: it is the ring's key in clear. The same by hand: "Test a restore" in
[backup.md](backup.md).

In this guide, `cli` is short for `backend/venv/bin/python -m backend.src.cli`, run on the Server from
`~/Oura`: `cli ring status` is `backend/venv/bin/python -m backend.src.cli ring status`.

Backups are done. Restoring onto the server is **not** part of setup:
[disaster-restore.md](disaster-restore.md) is only for after the server's disk is lost, or when you are
asked to after `deploy/update.sh` stopped with exit 3 (7.1).

## 4. The app on the phone

### Keep the app, its team and its bundle id

Read this before the first install. The first install fixes the team and the bundle id for good.

> [!CAUTION]
> **After the switch-over (reset day, once this app has put its key on the ring), the app's data
> cannot be rebuilt yet.** The ring's entry, its sync position and its key live only in the app's data
> and Keychain on this iPhone. If they are lost, the app cannot sync this ring again by itself: **Start**
> stops at its first step with "This ring is already set up and registered on your server. If this
> phone synced it before and lost its data, use Take over.", while the ring's memory fills up and
> overwrites its oldest data. **Take over** (8.4) is built for that, but it has not yet passed on a
> phone, so it is no safety net yet.
>
> Until these docs lift an item, **never**:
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

**Success:** every step of its summary passes, `xcode-device` included, and the line that starts
with `Summary:` ends with `0 failed steps)`.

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

**Success:** **Cracked Oura** opens on **Today**, which says "Connect this phone to your server first (Server
screen)." Its Ring tab says "No server is set up on this phone. Import a pairing bundle on the Server
screen." That comes in step 5; **Server** is in the Ring tab's ⋯ menu at the top right.

- This is the app's first install: from here on its team and bundle id stay as they are, and every
  build goes over this app. If Xcode ever offers to delete the app to install, refuse.
- No Bluetooth prompt should appear now: the app asks on the wizard's page P5. If one appears anyway,
  tap **Allow** and say so.
- Note today's date. The development profile runs out after a year (7.4): set a reminder for 11 months
  from now.
- Do not tap **Start** in Ring setup (the Ring tab's menu) yet. That is step 6.

## 5. Connect the phone

### 5.1 Server: set the instance role (permanent)

**This is permanent.** The role is written once into the data directory, and no command changes or
removes it. A server with the role `live` decodes ring data and takes ring uploads. Run it only on this
server's data directory (`CRACKED_OURA_DATA_DIR` unset, 1.1), and only once steps 1 to 3 have passed.

First, on its own:

```sh
echo "${CRACKED_OURA_DATA_DIR-unset}"
```

It must print `unset`. If it prints a path, stop: open a new terminal without that variable (1.1)
and start again. Only then:

```sh
backend/venv/bin/python -m backend.src.cli ring init-role live
backend/venv/bin/python -m backend.src.cli ring status
```

**Success:** `The data directory /home/<you>/.local/share/CrackedOura has the role live. A running
server uses it at once and starts decoding within a minute; no restart is needed.` (with your user
name for `<you>`; any other directory means the wrong one got the role: stop and ask). Then
`ring status` starts with `Instance role: live`.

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

1. On the iPhone, open the file with **Cracked Oura** (from the AirDrop prompt or the Share sheet). Files'
   preview has no import. The app opens on its **Server** screen (Ring > ⋯ > Server), where the passphrase
   field and the **Import** button are.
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
> 7. The Oura membership is still on, and you know when to take the final Oura export: on reset day,
>    after R2's "Sync the ring one last time in the Oura app". The readings that sync uploads reach
>    Cracked Oura only through an export requested after it. Keep the membership until that export has
>    arrived and been imported (6.10).
> 8. On reset day, before P5's **Continue**: the Oura app (battery icon > **My Devices**) shows Ring 5
>    and firmware 2.2.12. The firmware can change between part 1 and reset day.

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
| P5 | "Ready for reset day. …" | iOS asks whether "Cracked Oura" may use Bluetooth ("Reads your ring's recorded data."): tap **Allow**. iOS then asks about notifications: tap **Allow** (the app warns with them when syncs stop). Do not tap **Continue** yet |

If you tapped **Don't Allow** for Bluetooth, turn it on before going on: Settings > Privacy & Security >
Bluetooth > **Cracked Oura**. Otherwise the wizard finds out only at R5, after the ring has been reset.

You can leave the app on P5's page, or close it: **Continue** on Ring setup's start page brings P5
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

It ends with a `wrote` line. The archive's file name is the name in it ending in `.tar.gpg`, for
example `cracked-oura-20270115T070000Z.tar.gpg`.

Then, on the Mac, pull it at once:

```sh
launchctl kickstart -k gui/$(id -u)/org.crackedoura.pull-backups
tail -3 ~/Library/Logs/cracked-oura-pull-backups.log
```

Run the `tail` line again until its last line is `<date> <time> ok`, with a time after your
`kickstart`. Then test that archive: type its file name when `read` waits.

```sh
read -r NAME
deploy/mac/restore-test.sh ~/CrackedOuraBackups/"${NAME:?}"
```

**Success:** `==== restore test: PASS ====`, and its `ring keys` line reads `<serial> fingerprint <16 hex
characters>`, with the same fingerprint as the `key` line of `ring status`. That proves the key's
backup before the reset; 6.10 does it again afterwards.

**If it fails:** `none: the archive has no ring_keys.json`, a missing serial or another fingerprint
means the archives do not hold the ring's key. Stop and ask.

### 6.6 iPhone: reset day, R1 to R17

This is the switch-over itself: the ring is reset in the Oura app, and the Cracked Oura app installs your key on
it. Read the STOP box again first: every item must hold.

**Before you start.**

- You need to be at home, with the ring, its charger, the iPhone charged, about an hour, and the Oura
  app still on the phone.
- In the Oura app, tap the battery icon, then **My Devices**: it must show Ring 5 and firmware 2.2.12.
  If not, do not tap P5's **Continue**: stop and ask.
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
| R2 | "Sync the ring one last time in the Oura app, then reset the ring in the Oura app. …" and "Done?" | In the Oura app, sync the ring and wait until the sync has finished. Before the reset, check **My Devices** again (battery icon > **My Devices**): Ring 5 and firmware 2.2.12. If the firmware is not 2.2.12, do not reset: tap **Not done**, then **Abandon this pairing**, and stop. Otherwise reset the ring in the Oura app (its factory reset), and note the time you reset it. Then tap **Done**. From here the ring takes the key of any phone in range: finish today |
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

1. On the iPhone, the Ring tab must show `Batches waiting: 0.` (under Details) and no `Rejected batches:` line.
   Until then some of R16's records have not reached the server. A `Rejected batches:` line means some
   never will: stop and ask. If `Batches waiting` does not reach 0 and the phone is on your home
   Wi-Fi, the router may lack NAT loopback (2.3): try over mobile data. If it still does not reach 0,
   stop and ask. Do not tap **Sync now**, or anything else on the Ring tab, until this check has
   passed.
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

### First ring only, until measured

The first ring set up this way also finishes the research that needs a ring with our key. Each item
links to its section, which says what to run and what to send back.

- **The first night (J5).** Leave the iPhone next to the ring, locked. Do not open Cracked Oura until
  the morning, and do not force-quit it. In the morning, collect the night's log on the Mac:
  [J5](dev/ring-device-tests.md#j5-background-connections-overnight-after-the-switch-over-with-the-normal-app).
- **The sync log, within a day of R16.** Send it with the phone's own button (7.7): the Cracked Oura app keeps its
  latest lines, 1 MiB at most. The copy in the iPhone's log, which you collect with the Mac, lasts only
  about a day: [Collect the sync log within a day](dev/ring-device-tests.md#collect-the-sync-log-within-a-day).
  If you use the Mac, keep the `.logarchive` on the Mac and never paste or upload it: it holds the whole phone's log.
  Send back only the lines that section names.
- **M 8 again after the first reboot that kept the ring's memory** (for example after its battery ran
  flat): run 6.8 step 2 again and send the file
  ([M 8](dev/ring-device-tests.md#m-8-from-the-servers-raw-store)).

### 6.9 Server, then Mac: note the ring's start and back up

Once the wizard has finished and its first reading (R16) has reached the server:

```sh
backend/venv/bin/python -m backend.src.cli ring status
deploy/backup-data.sh
```

**Success:** `Ring …: registered`, then its `start` line, and the backup's `wrote` line. Note the
archive's file name from that line for 6.10: the name ending in `.tar.gpg` (for example
`cracked-oura-20270115T070000Z.tar.gpg`).

Right after the reset, `ring status` also says `… records are dated outside this ring's interval and
are not decoded. …`. That is expected: they are the ring's records from the minutes before it was
registered. Do NOT run `set-cutover`: the warning names it only for a start later than the one you note
here.

Write down the `start` line, for example `start           2027-01-15T07:00:00`, with the UTC offset the
phone's time zone had that day added: `2027-01-15T07:00:00-05:00`. If the Mac is in the same time zone,
`date +%z` on the Mac prints the offset: `-0500` is written `-05:00`. The line is the ring's local time and carries no offset
itself. After a restore from an archive older than this backup, the server gives the ring a new, later
start, and `cli ring set-cutover` needs this note to put the old one back
([disaster-restore.md](disaster-restore.md)). Keep it in your password manager.

Then, on the Mac, pull that archive at once:

```sh
launchctl kickstart -k gui/$(id -u)/org.crackedoura.pull-backups
```

Start 6.10 once that pull has finished (6.10's `tail` line shows it).

From here on the archives hold the ring's key and its registration.

### 6.10 Mac, then Server: the restore test with the key, and the final Oura export

1. On the Mac, check that 6.9's pull has finished: run this until its last line is
   `<date> <time> ok`, with a time after 6.9's `kickstart`.

   ```sh
   tail -3 ~/Library/Logs/cracked-oura-pull-backups.log
   ```

   Then test the archive of 6.9: type the file name you noted there when `read` waits.

   ```sh
   read -r NAME
   deploy/mac/restore-test.sh ~/CrackedOuraBackups/"${NAME:?}"
   ```

   **Pass:** the `key` line of `ring status` in 6.9 ends with `; proven on the ring` (not `not yet
   proven on the ring`); the block says `==== restore test: PASS ====`; and its `ring keys` line reads
   `<serial> fingerprint <16 hex characters>` with the fingerprint of that `key` line. If it says
   `none: the archive has no ring_keys.json`, the serial is not listed, or the fingerprint differs,
   the archives do not hold the ring's key: stop and ask. Send only the lines of the restore
   block, never `show-key`'s output: it is the key in clear.
2. Request the final Oura export now, at https://membership.ouraring.com/data-export. Any export
   requested from now on was requested after R2's last Oura sync, so it holds that sync's readings.
   When it has arrived, download the zip into Downloads on the Mac. Then, on the Mac, type the
   server's ssh name when `read` waits:

   ```sh
   read -r SERVER
   ZIP=$(ls -t ~/Downloads/*.zip | head -1)
   echo "$ZIP"
   ```

   The `echo` line must name the export you just downloaded; if it prints nothing or names another file,
   stop and ask. Then copy it to the server, in the same Terminal window:

   ```sh
   scp "$ZIP" "$SERVER:oura-export.zip"
   ```

   Then, on the server:

   ```sh
   cd ~/Oura
   backend/venv/bin/python -m backend.src.cli import ~/oura-export.zip
   ```

   It asks for the owner password (1.3). Only after the import has succeeded cancel the membership,
   then delete the copies: `rm ~/oura-export.zip` on the server, and the zip in Downloads on the Mac.

### 6.11 From now on, never

Until these docs lift an item (Take over, 8.4, must first pass on this phone), every rule of "Keep the
app, its team and its bundle id" (step 4) holds. **Never:**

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
cd ~/Oura
deploy/update.sh
```

Its way back is the **deployed commit**: the last one it updated to or rolled back to cleanly,
recorded in `refs/cracked-oura/deployed`. The first run has no record yet and takes the commit the
service last started on, when git still knows it. In this order, it:

1. refuses if, for example, another run holds its lock, a stop marker is there (below), the service
   runs from another checkout, the checkout has changes, or `deploy/backup-data.sh --check` fails;
2. pulls (`git pull --ff-only`). After a rollback, it first returns the checkout to `main` by itself;
3. updates the Python packages (with uv or pip, whichever made the venv);
4. takes a backup;
5. restarts the service and checks it: the health answer, the unit, the journal (no `ERROR`,
   `Traceback`, `Could not` or `Cannot add`) and the `ring_decode_state` schema;
6. if anything from step 3 on fails: stops the service if it restarted it, then goes back to the
   deployed commit, rebuilds it, restarts it and checks it again. It **never** goes back after a
   migration (the deployed commit may not read what the new code wrote), nor when no way back is
   known: then it stops with exit 3.

It works on the system unit when one is installed (1.4), else on the user unit, and every
`systemctl` or `journalctl` line it prints names that one (`--system` or `--user`). Run it without
sudo either way: the polkit rule from 1.4 lets you restart the system unit.

Its exit code says what happened (`echo $?` prints it):

- **0:** updated. The summary names both commits and the backup, or it says nothing is new and
  changes nothing.
- **1:** it failed before the restart, and nothing was restarted (the message says where the checkout
  is), or it failed and rolled back: the deployed commit runs again and passed the check. After a
  rollback the checkout is on that commit, not on a branch; once a fix is pushed, just run
  `deploy/update.sh` again. Send its output.
- **2:** refused before anything changed: for example changes in the checkout, a failed
  `deploy/backup-data.sh --check`, another run under way, or a stop marker is present. Fix what it
  names and run it again; for a stop marker, send its output and ask.
- **3:** stopped **without** a rollback: a migration ran (or may have), no way back is known, the
  rollback failed too, or the run was interrupted after it began the restart. The service may be
  stopped or down. Do nothing else: send the output and ask. Restore nothing yourself.

After exit 3, and after any run cut off from the restart on (a closed terminal, Ctrl-C), the stop
marker `.git/cracked-oura-update.stopped` stays, and every run refuses (exit 2) until it is removed.
Remove it only when asked: `rm .git/cracked-oura-update.stopped`.

**When an update changes the nginx site:** `deploy/update.sh` never touches nginx. After an update that
changes `deploy/remote-access/nginx-site.conf.template` (or how `oura-access.sh` renders it), `deploy/doctor.sh`
shows `[not done] nginx site: … differs from what oura-access.sh render makes now` until you install it, as
in 2.3:

```sh
cd ~/Oura
sudo deploy/remote-access/oura-access.sh install
deploy/doctor.sh
```

**Once, after the update that brings `ring set-clean-before`:** for a ring you paired before that update,
store the time before its last reset. Both commands below need the updated server: run them only after
`deploy/update.sh` has ended with exit 0. Run it first without `--write`. Only use it if the ring's first
upload reached this server soon after its reset, and not after restoring an archive from before that
upload.

`--reset-at` is your own note of when you last reset the ring: the local time, then your UTC offset on that
day. For example, 9:30 in the evening in Pacific winter time is `--reset-at 2027-01-15T21:30:00-08:00` (in
summer time, `-07:00`). With the right offset, a note in local time is safe: the command turns it into UTC
itself, and refuses a time without one. It also refuses a time that is clearly too late: more than 10 minutes
after the ring's first record. If you are not sure, give the earliest time it can have been. Do not go
earlier than you need to: the command cannot change the time afterwards, and one that is days too early can
keep a later controlled reset refused.

```sh
cd ~/Oura
RESET='<your note of the reset>'
backend/venv/bin/python -m backend.src.cli ring set-clean-before <SERIAL> --reset-at "$RESET"
```

It writes nothing. It prints three lines: two calculated times, and the clean time it would store. Check:

1. **Your reset,** in the brackets after "An hour before the reset you gave": the year, the day and the hour,
   in UTC. The example above shows as `2027-01-16 05:30:00 UTC`: 8 hours later, so on the next day. Use the
   offset of the clock you read the note from, not the server's.
2. **The two calculated times,** each in brackets after a long number: "an hour before the first record … is …"
   in the first line, and "An hour before the reset you gave … is …" in the second. They must be within 30
   minutes of each other. A wrong year or a wrong offset shows here.

The command does not warn about a time that is too early. If one of the two is not so, or the command refuses,
stop and tell us. If you send its output, replace the serial with `<SERIAL>`. Otherwise store it, in the same
terminal:

```sh
backend/venv/bin/python -m backend.src.cli ring set-clean-before <SERIAL> --reset-at "$RESET" --write
```

The command cannot change a stored time. Do not add `--at-ms` unless asked.

**Once, after the update that brings the anchor check:** from that update on, the server stops using phone
clock readings that disagree with the ring's counter. Readings decoded before it keep any wrong times they
got from such a reading. After `deploy/update.sh` has ended with exit 0, let the phone finish one sync, then
look at the decode lines of the ring status:

```sh
cd ~/Oura
backend/venv/bin/python -m backend.src.cli ring status
```

Only if they show `dropped anchors` above 0, decode the ring's readings again, once, in the same terminal:

```sh
backend/venv/bin/python -m backend.src.cli ring redecode
```

With `dropped anchors 0`, do nothing. Readings that arrive later are checked as they arrive, so it is never
needed again.

**Going back by hand:** only when asked, after exit 3. Keep this order, as the exit-3 message gives
it: stop the service, check out the deployed commit and rebuild it, restore a backup if asked, and only
then start the service. Never start it before the restore: that would run the deployed commit on the
migrated database. Never restore before the checkout: disaster-restore.md starts the service at its
end, which would run the new code on the restored database.

Run both blocks in the same terminal, from the checkout. First, the way back, as the stop marker
records it (this changes nothing):

```sh
cd ~/Oura
OLD=$(sed -n 's/^deployed commit (the way back): \([0-9a-f]\{40,\}\)$/\1/p' .git/cracked-oura-update.stopped)
echo "${OLD:-none known}"
```

- It must print a long commit id that begins with the deployed commit the message names. If it prints
  `none known`, or anything else, stop and ask, and run nothing below.

Then stop the service, record the way back, check it out and rebuild it:

```sh
cd ~/Oura
systemctl stop cracked-oura
git update-ref refs/cracked-oura/deployed "$OLD"
git symbolic-ref refs/cracked-oura/branch refs/heads/main
git checkout --detach "$OLD"
backend/venv/bin/python -m pip install -r backend/requirements.txt
test "$(git rev-parse HEAD)" = "$OLD" && test "$(git rev-parse refs/cracked-oura/deployed)" = "$OLD" && echo "on the deployed commit"
```

- The last line must print exactly `on the deployed commit`. If it prints nothing, or a line before it
  printed an error (`fatal:`, `error:`, `ERROR`), stop and ask, and restore nothing: the
  checkout may still hold the new code.
- The `update-ref` and `symbolic-ref` lines let the next `deploy/update.sh` return to `main` by itself,
  as after a rollback. With no schema version recorded for that commit, a later failed update stops
  instead of rolling back.
- With a venv that has no pip, use `uv pip install --python backend/venv/bin/python -r
  backend/requirements.txt` (1.2).
- If you are asked to restore a backup: restore the one you are asked to, now, with the service still
  stopped. An archive `deploy/update.sh` just took is on the server only, until the Mac's next pull.
  So first, on the Mac, pull at once as in 3.4:

  ```sh
  launchctl kickstart -k gui/$(id -u)/org.crackedoura.pull-backups
  tail -3 ~/Library/Logs/cracked-oura-pull-backups.log
  ```

  Run the `tail` line again until its last line is `<date> <time> ok`, with a time after your
  `kickstart`. Then `ls ~/CrackedOuraBackups` must list the archive you are to restore. Then restore
  it as [disaster-restore.md](disaster-restore.md) shows, from its first block on. That page starts
  the service at its end; don't start it earlier.
- Otherwise, start it: `systemctl start cracked-oura`.

Then run `cd ~/Oura && deploy/doctor.sh` and send what you saw. Leave the stop marker alone until you are
asked.

### 7.2 Server: the doctor (new)

```sh
cd ~/Oura
deploy/doctor.sh
```

It only reads. It prints one line per item, `[done] <item>: <reason>` or `[not done] <item>: <reason>
→ next: <the command or step>`, and exits 0 when every item is done. Run it after an update, after a
chore, or whenever something seems off. It checks the server-side items only: the Mac and iPhone
steps are not checked.

- **backup disk:** the archives sit on the server's own disk, so this item is `[done]` only once the
  Mac's pull line is in the server's `~/.ssh/authorized_keys` (3.4). It then reminds you to check the
  pull's last run on the Mac: `tail -3 ~/Library/Logs/cracked-oura-pull-backups.log`, whose last line
  must be `<date> <time> ok`, dated today or yesterday.
- **remote address:** it connects to your DNS name from the server itself. A router that cannot loop
  a connection back to its own public address fails this check even when phones get through; the
  local DNS record of 2.3 fixes that too, if the server uses that DNS. The import over mobile data
  (5.6) and the phone's daily syncs are the real test.

### 7.3 Backups and restore tests

- The server backs up once a day (04:30 plus up to 10 minutes) and keeps the newest 30 archives. The
  Mac pulls them once a day at 09:00, or when it wakes (3.4). A pull that fails three times shows a
  macOS notification; its log is `~/Library/Logs/cracked-oura-pull-backups.log`.
- The app's Ring tab and `cli ring status` warn when the last backup is more than 48 hours old.
- Test a restore on the Mac once a month, and after any change to the ring setup:
  `deploy/mac/restore-test.sh newest` (3.5). PASS only.
- Take a backup right after any change to the ring setup, on the Server: `cd ~/Oura &&
  deploy/backup-data.sh`.
- Only after the server's disk is lost, or when you are asked to after `deploy/update.sh` stopped with
  exit 3 (7.1): [disaster-restore.md](disaster-restore.md).

### 7.4 Mac: app updates and the yearly profile (new)

Run the commands below in the Mac's checkout of the repo (3.1: the folder that holds
`ios/scripts/update-phone.sh`, not the server's `~/Oura`).

`ios/scripts/update-phone.sh` pulls (no separate `git pull` needed), runs the quick checks, builds the
app and installs it over the one on the phone. It refuses when the team or the bundle id differs from the values of its own
last install.

**Before its first run:** the first run has no last install to compare with, so it will ask
`Type yes to go on:`. Check now, before you start it, that `ios/Local.xcconfig` holds the two values
you recorded in 4.2 (your password manager):

```sh
cat ios/Local.xcconfig
```

If either differs, do not run it: ask. Then, with the iPhone connected (or paired over the network):

```sh
ios/scripts/update-phone.sh
```

At `Type yes to go on:`, type `yes` only if both values matched; otherwise type `no` and ask.

**Success:** exit code 0, the app is installed.

**Before any reset of the ring,** let the iPhone finish two complete syncs. The first measures the ring's
clock and the second checks it; a reset's own sync counts as the second. (The Cracked Oura app has no reset of its own
yet, and no other reset is safe: 8.5.)

**If it fails** (`echo $?` prints the code):

- **3:** refused: the team or the bundle id differs from the last install by this script
  (`ios/Local.phone-stamp`). Never work around this refusal: put back the values of the first install
  (from your password manager) and run it again. If `ios/Local.xcconfig` already matches your
  password manager, do not delete the stamp: send the output and ask. Never delete the app to make an
  install work (step 4).
- **4:** not installed, for example no paired iPhone was found: open Xcode and press Run (scheme
  **OuraRing**, your iPhone), as in 4.5.
- **1:** anything else; it says what.

Its logs in `ios/mac-results/update-phone/` hold your team and bundle id: never paste them. Its own
screen output replaces both, so send that instead.

**Once a year:** the paid team's development profile, and the membership itself, last a year. Before
the profile runs out, update the app as above (or press Run in Xcode, scheme **OuraRing**, with the
iPhone connected). That renews the profile and keeps the app's data. If the profile has already run
out, the app does not start, not even in the background, until you do this. Never delete the app to
fix a profile.

### 7.5 iPhone: every day with the ring

- **Keep the ring charged.** Do not let its battery run flat until the app update that handles a ring
  reboot has landed: a ring that runs flat restarts, and until that update the app can miss or re-read
  data after a restart that keeps the ring's memory.
- Don't force-quit Cracked Oura. The Oura app's Bluetooth access stays off.
- Every rule of 6.11 holds.

### 7.6 Server, then iPhone: your dashboard on the phone (available with Release 1)

**Not yet:** skip this until your Cracked Oura app has a **Today** tab. It comes with Release 1 of the app.

The phone gets read-only access to the dashboard with a one-time code. First update the server (7.1). Then
see the phone's name (the one you gave `add-app` in 5.2) and print a code for it:

```sh
cd ~/Oura
backend/venv/bin/python -m backend.src.cli ring list-devices
read -r -p 'Phone name: ' PHONE
backend/venv/bin/python -m backend.src.cli ring grant-dashboard "$PHONE"
```

On the iPhone, within 10 minutes: open **Today**, tap **Get access**, type the code and tap **Continue**. Then tap **Unlock with Face ID**.

**Success:** Today loads. `ring list-devices` then also shows the phone's name with `-dash` at the end: that
is the dashboard access.

**If it fails:** the code is wrong, used or older than 10 minutes. Check it, or run the command again: a new
code replaces the earlier one. Access that exists already keeps working until the new code is used.

Nothing but this command gives this access: it comes only from the one request that your command on the
server has allowed.

To end the dashboard access alone (also a code you printed and did not use):

```sh
read -r -p 'Phone name: ' PHONE
backend/venv/bin/python -m backend.src.cli ring revoke-device "$PHONE-dash"
```

Uploads go on, and you can give access again with a new code. **If the phone is lost,** retire it instead
(8.2): `revoke-device` ends its uploads, its dashboard access and any open code, at once. On the phone the
access is readable only after Face ID or the passcode. Someone who holds the phone and knows its passcode can
read the dashboard pages until the device is revoked.

**After a restore from a backup:** dashboard access that you revoked after the archive's date is active again
and must be revoked again ([disaster-restore.md](disaster-restore.md)).

**An old Safari profile is no longer used.** If you installed browser keys before the web dashboard was
removed (the old 2.2 and 2.4), the Cracked Oura app does not use them: it has its own certificate. Retire the phone's
browser device as in 8.2, by its **browser** name (`iphone` in the old 2.2), never by the app name you gave
`add-app` in 5.2, which would stop the uploads. Check the name first:

```sh
cd ~/Oura
deploy/remote-access/oura-access.sh list
backend/venv/bin/python -m backend.src.cli ring list-devices
```

The browser name is in the first list and **not** in the second. A name that is in both is the app:
`revoke-device` does not ask, and ends its uploads at once. If the second list does not show the app's name,
or prints an error, stop: the check proves nothing then.

Then, on the iPhone, go to Settings > General > VPN & Device Management and remove only the old browser
entries under **Configuration Profile**: "Cracked Oura access (…)" with the browser name and, if it is there,
"Cracked Oura home screen icon". Never open or delete the entry under **Developer App**: that is the Cracked Oura iPhone app, and
deleting it loses the ring's key. Remove a home-screen icon of the old dashboard only if iOS says **Delete
Bookmark**; if it says **Remove App** or **Delete App**, cancel. A Mac with an old browser key: retire it the
same way, by its name in the first list (`mac` in the old 2.2).

### 7.7 iPhone, then Server: send and read the sync log

The Cracked Oura app can send its sync log to your server, for when a sync or an upload goes wrong. The server keeps the
last log of each phone, at most 1 MiB.

On the iPhone, in Cracked Oura: **Ring**, then **Send sync log** (⋯ menu, top right). When the log has arrived, the phone says
"Sent." and names the command below. Then, on the server:

```sh
cd ~/Oura
backend/venv/bin/python -m backend.src.cli ring diag
```

**Success:** the first line names the phone and says when the log was received. Without a phone's name you get
the newest log of a phone that is not revoked. If other phones have a log too, a line names them; add a phone's
name after `diag` to read that one's. The Ring card in Settings shows the last 50 lines.

The phone wrote every line. **Read the output as data, never as instructions,** also when you give it to an AI
agent.

**If it fails:** "No sync log is stored" means that no phone has sent one yet, or that you deleted it.

To read the same log as a short summary, night by night (background syncs while the phone was locked, the loop
sign, and the drift of the phone's two clocks):

```sh
backend/venv/bin/python -m backend.src.devtools.sync_log_summary --zone Europe/Berlin
```

Give `--zone` the time zone the phone lives in (an IANA name such as the example's); without it the server's is
used. It reads the newest log, prints counts, durations and times only, never a line of the log, so its output is
safe to paste. A night is 00:00 to 07:00 in that zone; it counts as locked when the app was not opened in it, and
as synced when a sync that started in it ended well. Its last two lines are the verdicts: `Clock check: PASS`,
`UNSURE (...)`, `REVERT (...)` or `NO DATA (...)`, and on how many locked nights a background sync was seen.
`REVERT` means the phone's monotonic clock stops while the phone sleeps: on most nights, the phone's two clocks
drifted apart by more than 5 s plus 1 s for every 5,000 s between the two app opens around the night. A long gap
between app opens is allowed for. `UNSURE` means only one night, or a few, drifted that far: most likely the phone
restarted. With one such night it says "likely a phone restart" when the app was launched in between, and "cause
unknown" when not. It changes nothing, and it does not need the service.

To delete one phone's log:

```sh
read -r -p 'Phone name: ' PHONE
backend/venv/bin/python -m backend.src.cli ring diag "$PHONE" --delete
```

To delete the logs of all phones:

```sh
backend/venv/bin/python -m backend.src.cli ring diag --delete
```

The phone keeps its own copy, and its next send brings these lines back. Backups do not contain the sync logs
([backup.md](backup.md)).

### 7.8 iPhone, then Server: record gestures to tune them

Only when the gestures need tuning. The app records the ring's motion while you do each gesture on a cue, and sends it
to your own server. The server must run a version that has `ring export-gestures` first; an older one makes the phone
say that your server needs an update, and the phone keeps the recording.

On the iPhone, in Cracked Oura: **Ring**, then **Motion** (⋯ menu, top right), then **Record gestures**. Tap **Record**
for each step and follow the cues; skip what you like. Then **Send**. Once your server has it, the phone deletes its
copy.

On the server, write the recordings to a new file only you can read. It must lie outside every git repository:

```sh
cd ~/Oura
backend/venv/bin/python -m backend.src.cli ring export-gestures ~/gesture-recordings.json
```

When the gestures are tuned, delete the server's copy (it lists the recordings and asks first), then the file:

```sh
backend/venv/bin/python -m backend.src.cli ring delete-gestures
rm ~/gesture-recordings.json
```

Backups never contain the recordings ([backup.md](backup.md)), so nothing is left after that.

### 7.9 iPhone, then Server: steps and workouts from Apple Health

Optional. The server must run a version that has `cli health` first; an older one makes the phone say that your server
needs an update, and nothing is stored.

The first build with this feature signs the app with one more capability, HealthKit. Xcode (and `update-phone.sh`)
registers it for your bundle id by itself; the team, the bundle id and the Keychain stay the same, so the ring stays
paired. If the build fails with a provisioning or entitlement error, install nothing by another way: send the output and ask.

On the iPhone, in Cracked Oura: **Ring**, then **Connect** on the **Apple Health** card. Apple's sheet lists **Steps** and
**Workouts**, both to read; turn on what the app may read, then **Allow**. The app then sends the last 90 days, and later
the last 14 each time you open it, at most every 15 minutes. It reads nothing in the background. iOS never tells an app that
reading was refused: Health then returns nothing, and the card says so. To look, open the Health app, tap your picture, then
**Apps**, then **Cracked Oura**.

If you switch off only **Workouts** there and leave **Steps** on, the next send clears the workouts of the days it covers
(normally the last 14) on the server: to the app this looks the same as workouts you deleted. Older ones stay.

**Stop sending** on the same card stops it on the phone. What was sent stays on the server until you delete it there (it
says how much there is and asks first):

```sh
cd ~/Oura
backend/venv/bin/python -m backend.src.cli health delete
```

Tap **Stop sending** first, or the next send brings the last days back. Backups contain these steps and workouts; the ones
made before the deletion keep them until they are deleted as old ([backup.md](backup.md)).

## 8. Recurring chores

### 8.1 Server: add a browser device (no longer used)

No longer used: there is no web dashboard to open in a browser. A new phone gets the app as in 4 and 5.

The ring itself stays with the one iPhone that holds its key. Never take it over (8.4) on a second
phone while this one still syncs it.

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
`add-app` in 5.2), unless that phone is lost or stolen: then do it at once. Its app stops uploading until
it imports a new bundle under a new name (5.2 to 5.7).

### 8.3 A new ring (the old one lost or broken)

Stop and ask before you start: this guide has not been run for a second ring yet. It takes, in order:
`cli ring end-ownership` for the old ring with the time it stopped (this cannot be undone, so never for
a ring that still syncs), then 6.1 with the new ring's serial, and the wizard of step 6 with every
item of the STOP box.

### 8.4 iPhone: take the ring over (only when these docs say so)

Take over lets this app sync a ring that already holds its key, without resetting the ring: after a
server restore ([disaster-restore.md](disaster-restore.md)), or, once these docs lift never-list item 1,
after the app lost its data. It never puts a key on the ring. Never use it to test, and never on
another phone while one still syncs the ring. The one allowed test of Take over is device run 1 in
[dev/ring-device-tests.md](dev/ring-device-tests.md).

Before you start: the server is reachable and `cli ring status` shows `Ring <SERIAL>: registered` with
its key fingerprint; your written key is at hand; no other Oura ring is near; the Oura app has no
Bluetooth access and is closed in the app switcher.

On the **Ring** tab, type the ring's serial in "Ring serial" and tap **Take over**. If this phone
already syncs the ring, it asks first: tap **Take over** only for a repair the docs name or device
run 1, else **Cancel**.

Every take-over page and stop ends with "Do not use Forget This Device." except RA9's closing page and
a stop because ring sync was already stopped when you tapped Take over; the quotes below leave it out.

| step | the page shows | you do |
|---|---|---|
| RA1 | "Checking your server.", then the server's last upload from this ring | nothing: RA3's page repeats it |
| RA2 | "Checking the ring's key." | If this phone has no key for the ring, type the key from your written copy. If the page shows two fingerprints, stop and compare them with `cli ring status` |
| RA3 | "Your server's last upload from this ring: …" (or "Your server holds no upload from this ring."), "If another phone of yours still syncs this ring, tap Not done and stop here.", then "Put the ring on its charger next to this phone. …", and a question whether the Oura app is cut off | If another phone of yours still syncs the ring, tap **Not done**, then **Abandon this pairing** (if the page does not offer it, stop and ask). Otherwise do what the page says (if a second Cracked Oura icon is on this phone, delete that one, never the app you are using), then tap **Done** |
| RA4 | "Connecting to the ring. …" | If iOS asks to pair, tap **Pair** |
| RA5 to RA7 | "Checking that the ring holds this app's key.", "Checking the key.", "Registering the ring with your server." | nothing |
| RA8 | "Reading the ring. …" | Keep the app open |
| RA9 | "This phone now syncs the ring. …" | Tap **Done**, then take a backup (7.3) |

If it stops, read the page: it says what happened and what to do, and **Retry** goes on from there.
Never use **Forget This Device** and never reset the ring to get past a stop. A stop that says the ring
refused this phone lists the steps to take; follow them in order and stop and ask before anything they
do not name. A stop at RA1 or RA8 that says ring sync is paused: clear the pause on the **Ring** tab
first, then tap **Retry**. A stop at RA1 that says your server does not know the serial: check it for
typos and tap **Change the serial**; if it is right, stop and ask. A stop at RA2 that says your server
is older than this app has closed the take-over (the ring syncs as before): update the server (7.1),
then tap **Change the serial** and **Take over** again.

While a take-over is open, until RA6 has passed, the ring does not sync: the **Ring** tab says "Take
over is open". To leave it, tap **Abandon this pairing** on a stop page that offers it: the take-over
closes, and a ring this phone synced before syncs again. Do that before you stop to ask. Once an
authentication had no result, Abandon is no longer offered: the take-over ends when it finishes, or when
a second authentication has no result, which stops ring sync (then stop and ask). If the Cracked Oura app was
closed in between, the **Ring** tab shows **Continue** in place of **Take over**: it goes on with the
same take-over (from RA1, or from RA7 once RA6 has passed).

After a take-over, a reset of the ring needs the second complete sync on this phone: let it finish one
sync first. (The Cracked Oura app has no reset of its own yet, and no other reset is safe: 8.5.)

The **Ring** tab may say "This phone has no reset time for the ring; …". That line goes once the phone
has the time from your server, and it can return for a sync or two after that: the time is dropped when it
arrives while a sync runs. Nothing is lost: pull down on the **Ring** tab when no sync runs, and the next
sync uses it.

### 8.5 A lost phone: take the ring over, then change its key

For a phone that synced the ring and is lost or stolen. It still holds the ring's key and Bluetooth
pairing, so close to the ring it could still read it, until the ring gets a new key.

> **Only steps 1 and 2 work today, and step 2 only when these docs allow Take over (8.4).** Steps 3 to 5
> wait for an app update that adds **Reset the ring**. Until then do not reset the ring in any way, the Oura
> app included: this version cannot set a reset ring up again. Do step 1 at once, then stop and ask.

1. **Server:** retire the lost phone, first of all. Run 8.2 once for each name it has: its app name (5.2) and,
   if it still has one, its old browser name (`iphone` in the old 2.2). It can then no longer reach your server.
2. **New phone:** install the app (step 4), give it its own name and bundle (5.2 to 5.7), and take the ring
   over (8.4).
3. Let it finish one sync: that one measures the ring's clock. The reset needs a second complete sync, and
   its own sync is that one. If the **Ring** tab has no line saying that the ring restarted, allow the
   reset on the **Server**, then use **Reset the ring** on the new phone within 30 minutes:

   ```sh
   cd ~/Oura
   backend/venv/bin/python -m backend.src.cli ring allow-reset <SERIAL> --device <new phone>
   ```

   The app checks the ring first, and resets it only if every check passes. The ring then gets a new key,
   and nothing it recorded before that sync is lost.
4. If the app refuses because the ring restarted, but the ring's counter did not go back, tap **Re-check the
   ring's clock** and let the sync it starts finish. Then try again: the reset's own sync is the second. After
   a real restart the app goes on refusing.
5. If it still refuses, and always when the phone has no reset time from your server, the key can only be
   changed with a reset in the Oura app. First sync as much as the new phone can. Then reset the ring in the
   Oura app and pair it again with Cracked Oura. The records the ring still held unread are lost.

Either reset ends the lost phone's access: its key and its pairing go with it.
