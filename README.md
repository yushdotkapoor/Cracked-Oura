<div align="center">
  <h1>Cracked Oura</h1>
  <p><b>A self-hosted server and an iPhone app for your own Oura ring's data.</b></p>
</div>

---

This fork of [EIrno/Cracked-Oura](https://github.com/EIrno/Cracked-Oura) is three parts:

- **A server you run yourself** (an always-on Linux machine): FastAPI and SQLite, as a systemd service on
  `127.0.0.1` (sandboxed when run as the system unit, docs/setup.md step 1.4), reached from outside only through
  nginx with client certificates you issue.
- **The Cracked Oura iPhone app**, which reads your Oura Ring 5 over Bluetooth with your own key, uploads its records
  to your server, and shows Today, Sleep, Trends and every metric, built on the server.
- **Oura export import:** your history from Oura comes in as the data export you request at
  https://membership.ouraring.com/data-export, imported on the server with
  `backend/venv/bin/python -m backend.src.cli import <path-to-zip>`.

Your health data stays on hardware you control. There is no web dashboard: the iPhone app is the only client.

> [!NOTE]
> This project is not affiliated with, associated with, or endorsed by Oura Health Oy. Use at your own risk.
> Nothing here is medical advice.

## Set it up

**Follow [docs/setup.md](docs/setup.md).** It is the one guide, in order: the server, remote access, backups,
the iPhone app, connecting the phone, the ring, daily life and recurring chores. On the server,
`deploy/doctor.sh` prints what is done and the next command to run.

**Deploying updates.** Run `deploy/update.sh` from the checkout the service runs from. It updates the server and
checks it. If the check fails it tries to go back to the commit that last deployed cleanly, never after a
migration, and its exit code says what happened: 0 updated (or nothing new), 1 failed before the restart with
nothing restarted, or failed and rolled back, 2 refused with nothing changed, 3 stopped without a rollback and the
service may be down (send the output and ask; every later run refuses until you are asked to remove its stop
marker). See [docs/setup.md](docs/setup.md), step 7.1.

Backups: [docs/backup.md](docs/backup.md). After a lost disk: [docs/disaster-restore.md](docs/disaster-restore.md).

## For developers

### Tech stack
- **Server:** Python 3.11+, FastAPI, SQLite
- **iPhone app:** Swift, SwiftUI; `ios/RingCore` and `ios/App` are SwiftPM packages that also build and test on
  Linux (see [ios/README.md](ios/README.md))

### Build from source
```bash
git clone https://github.com/EIrno/Cracked-Oura.git
cd Cracked-Oura
python3 -m venv backend/venv
backend/venv/bin/python -m pip install -r backend/requirements-dev.txt   # runtime deps + pytest, linters
```

For development you don't need real data: generate a realistic synthetic export (8 months, with known patterns
planted) into its own data folder, and run the server on it:
```bash
backend/venv/bin/python -m backend.src.devtools.synthetic_export --days 240 --seed-data-dir /tmp/oura-dev
CRACKED_OURA_DATA_DIR=/tmp/oura-dev backend/venv/bin/python -m backend.src.api.main --reload
```

### Tests
Run the backend tests from the repository root, in parallel (pytest-xdist, one worker per CPU). Point the data
directory, `HOME` and `GNUPGHOME` at a throwaway directory under `/tmp`: each test process makes its own new ones
inside them, and the tests refuse to run in your real home.
```bash
D=$(mktemp -d /tmp/oura-tests.XXXXXX)
CRACKED_OURA_DATA_DIR=$D/data HOME=$D/home GNUPGHOME=$D/gpg backend/venv/bin/python -m pytest backend/tests -n auto
```
That takes about 4 minutes. The floor is one test, `test_ring_rehearsal.py::test_rehearsal_reimport_and_kills_match_an_uninterrupted_run`, which alone takes 2 to 3 minutes, mostly waiting on the server's decode loop; it is run first. Each test process removes the directories it made when it ends, so only the three empty ones are left in `$D`; remove it afterwards (`rm -rf "$D"`).

To debug, run them one at a time in a single process with `-n 0` (the whole suite then takes about 25 to 28 minutes):
```bash
CRACKED_OURA_DATA_DIR=$D/data HOME=$D/home GNUPGHOME=$D/gpg backend/venv/bin/python -m pytest backend/tests -n 0
```
One migrations test and the remote-access script tests read files at earlier commits (`backend/src/models.py` at 3bfbbf8, `deploy/remote-access/` at 2736ebc), so they need git and the repository's history; without them (a source archive, a shallow clone) they fail. To skip them on purpose, set `CRACKED_OURA_ALLOW_NO_GIT=1`:
```bash
CRACKED_OURA_ALLOW_NO_GIT=1 CRACKED_OURA_DATA_DIR=$D/data HOME=$D/home GNUPGHOME=$D/gpg backend/venv/bin/python -m pytest backend/tests -n auto
```

The iOS packages' tests are described in [ios/README.md](ios/README.md).

### Security model
- Every `/api` call needs a login: the owner password (scrypt-hashed, with an HttpOnly session for the CLI), or a
  device token that only the ring app's own routes accept.
- The server listens on `127.0.0.1` by default and refuses to listen on other interfaces until a password is set.
  From outside, nginx answers only devices holding a client certificate you issued; everyone else gets a closed
  connection.
- No cross-site (CORS) access by default; strict security headers; API responses are never cached.
- Config, key and database files are readable only by your user (`0600`). Codes and passwords are never logged.

### Configuration
| Variable | Default | Purpose |
|---|---|---|
| `CRACKED_OURA_DATA_DIR` | OS app-data folder | Where the database, config and keys live |
| `CRACKED_OURA_HOST` / `CRACKED_OURA_PORT` | `127.0.0.1` / `8000` | Address the backend listens on (the service sets port 27419) |
| `CRACKED_OURA_ALLOWED_ORIGINS` | unset (no CORS) | Comma-separated origins allowed to call the API cross-site |
| `CRACKED_OURA_MAX_UPLOAD_MB` | `2048` | Maximum size of an uploaded export zip |
| `CRACKED_OURA_DEBUG` | unset | Set to `1` to enable `/docs` (still requires login) |

See [ROADMAP.md](ROADMAP.md) for what's planned next.

The ring protocol knowledge comes from open_oura (MIT licence); see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
