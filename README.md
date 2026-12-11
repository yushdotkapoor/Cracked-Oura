<div align="center">
  <img src="frontend/public/icon.png" alt="Cracked Oura Logo" width="128">
  <h1>Cracked Oura</h1>
  <p><b>Free application that gives you full access to your Oura ring data.</b></p>
  
  [![GitHub release](https://img.shields.io/github/v/release/EIrno/Cracked-Oura?label=Latest%20Release)](https://github.com/EIrno/Cracked-Oura/releases/latest)
  ![Status](https://img.shields.io/badge/Status-Alpha-red)
</div>

---

### Pay for the ring, not for the app that is not even that good
Oura ring paywalls the data behind a subscription, but luckily you can export your data from Oura and import it to Cracked Oura.

**Cracked Oura** is an open-source desktop application that provides full access to your health metrics, stored locally on your machine.

**Key Benefits**
- **No Subscription:** See all of your Oura ring data without subscription. 
- **Privacy First:** Your data is stored locally in an SQLite database. It never leaves your computer unless you export it.
- **Advanced Analytics:** Visualize trends, correlations, and deeper insights than the standard app provides. 

<img width="1470" height="916" alt="Cracked Oura front page" src="https://github.com/user-attachments/assets/cda629a9-5072-4a5f-9e5d-6ddb3873c0f0" />

---

## Features

### Oura ring data without subscription
See all of your Oura ring data without subscription. Thanks to EU's right to data portability, you can export your data from Oura and import it to Cracked Oura. 

**Automation that requests your data from Oura and imports it to Cracked Oura.** This populates the local database with your data. Population can also be done manually by importing a zip file from Oura that you can find in https://membership.ouraring.com/data-export. An import that fails keeps a private copy of its zip for a retry, but any import that completes removes every such copy, also when it imported an older export. The newer readings then come back with the next automatic sync, which needs a membership; without one, keep the newer zip and import it again.

<img width="1470" height="916" alt="Cracked Oura automation" src="https://github.com/user-attachments/assets/8aa42539-f014-4254-8885-9d6dfabf13b2" />
<img width="1470" height="916" alt="Cracked Oura logn term charts" src="https://github.com/user-attachments/assets/6cbd5345-d81e-4000-ade0-a0ea4e21508c" />


### Night glow: a dashboard built for your phone
A dark, glowing interface that works as well on an iPhone (add it to your Home Screen) as on a laptop.
- **Today:** your sleep, readiness and activity scores as glowing rings with how they compare with *your* usual (your 28-day personal baseline). Tap any score or metric to see what went into it and its history.
- **Sleep:** an interactive timeline of each night (sleep stages with heart rate and HRV underneath; tap any moment), stage totals, and a 30-night sleep schedule.
- **Insights:** a plain-English weekly summary, unusual days and multi-day patterns (such as a possible illness: temperature up, HRV down, resting heart rate up), how your tags affect you (e.g. alcohol and HRV) with honest confidence levels, and a correlation explorer.
- **Compare:** this week against last week, any two date ranges, or days with and without a tag.
- **Trends:** the customizable widget dashboard from the original app.
- Every chart can be scrubbed (drag to read values) and zoomed (pinch, drag or scroll), with your usual range shaded behind the line.

Insights are computed on your own machine with simple, transparent statistics: medians and ranges for baselines; rank correlations with confidence intervals adjusted for day-to-day dependence; tag effects compared on matching weekdays with illness days left out. Correlation isn't causation, and nothing here is medical advice.

<img width="1470" height="916" alt="Cracked Oura widget editor" src="https://github.com/user-attachments/assets/39103072-e176-4b13-86df-95eaacdd3ac1" />

### AI Health Analyst
Oura's own AI advisor only sees a few days of data. Cracked Oura's advisor answers questions about your whole history ("How does alcohol affect my sleep?", "Compare this week with last week") using a **local model through [Ollama](https://ollama.com)**, so your data never leaves your computer.

It doesn't write free-form database queries: the model calls a fixed set of read-only tools (metric history, day and night details, baselines, tag effects, correlations, comparisons) and must base its numbers on what they return. Answers stream in, and the steps it took are shown. Pick the model in the Advisor page. With the models we tested, `gemma4:26b` was the best balance of accuracy and speed (about 10 s per answer on a 16 GB GPU); models without tool support fall back to a precomputed summary.

---

## Getting Started

### Installation
1.  **Download** the latest release for your operating system:
    -   [Download for macOS (.dmg)](https://github.com/EIrno/Cracked-Oura/releases)
    -   [Download for Windows (.exe)](https://github.com/EIrno/Cracked-Oura/releases) *(Coming Soon)*

2.  **Install & Run** the application.
3.  **Login** to your Oura account when prompted to sync your historical data.


> [!NOTE]
> Most of the features are still experimental and under development and will be improved in the future. 

### Troubleshooting

> **"App is damaged and can't be opened"** (macOS)
> This is a known Gatekeeper issue because the app is not notarized by Apple.
> To fix, move the app to your `Applications` folder and run this in Terminal:
> ```bash
> sudo xattr -cr "/Applications/Cracked Oura.app"
> ```

> [!NOTE]
> This project is not affiliated with, associated with, or endorsed by Oura Health Oy. Use at your own risk.

---

## For Developers

We welcome contributions.

### Tech Stack
-   **Frontend:** Electron, React, TypeScript, Tailwind
-   **Backend:** Python, FastAPI, SQLite

### Build from Source
Requires Python 3.11+ and Node.js 22.12+ (Vite 7 needs 20.19+ or 22.12+, and `npm test` needs 22.6+ for `--experimental-strip-types`).
```bash
# 1. Clone Repository
git clone https://github.com/EIrno/Cracked-Oura.git
cd Cracked-Oura

# 2. Setup Backend
cd backend
python -m venv venv
source venv/bin/activate  # Windows: venv\Scripts\activate
pip install -r requirements-dev.txt   # runtime deps + pytest, PyInstaller, linters

# 3. Setup Frontend
cd ../frontend
npm ci --legacy-peer-deps   # react-day-picker v8 still declares React <= 18
npm run dev                 # starts Vite + Electron, which starts the backend
```

For development you don't need real data: generate a realistic synthetic export (8 months, with known patterns planted for the insights to find) into its own data folder:
```bash
backend/venv/bin/python -m backend.src.devtools.synthetic_export --days 240 --seed-data-dir /tmp/oura-dev
CRACKED_OURA_DATA_DIR=/tmp/oura-dev backend/venv/bin/python -m backend.src.api.main --reload
```

Run the backend tests from the repository root, in parallel (pytest-xdist, one worker per CPU). Point the data directory, `HOME` and `GNUPGHOME` at a throwaway directory under `/tmp`: each test process makes its own new ones inside them, and the tests refuse to run in your real home.
```bash
D=$(mktemp -d /tmp/oura-tests.XXXXXX)
CRACKED_OURA_DATA_DIR=$D/data HOME=$D/home GNUPGHOME=$D/gpg backend/venv/bin/python -m pytest backend/tests -n auto
```
That takes about 3 minutes. The floor is one test, `test_ring_rehearsal.py::test_rehearsal_reimport_and_kills_match_an_uninterrupted_run`, which alone takes 2 to 3 minutes, mostly waiting on the server's decode loop; it is run first. Each test process removes the directories it made when it ends, so only the three empty ones are left in `$D`; remove it afterwards (`rm -rf "$D"`).

To debug, run them one at a time in a single process with `-n 0` (the whole suite then takes about 25 to 28 minutes):
```bash
CRACKED_OURA_DATA_DIR=$D/data HOME=$D/home GNUPGHOME=$D/gpg backend/venv/bin/python -m pytest backend/tests -n 0
```
One migrations test and the remote-access script tests read files at earlier commits (`backend/src/models.py` at 3bfbbf8, `deploy/remote-access/` at 2736ebc), so they need git and the repository's history; without them (a source archive, a shallow clone) they fail. To skip them on purpose, set `CRACKED_OURA_ALLOW_NO_GIT=1`:
```bash
CRACKED_OURA_ALLOW_NO_GIT=1 CRACKED_OURA_DATA_DIR=$D/data HOME=$D/home GNUPGHOME=$D/gpg backend/venv/bin/python -m pytest backend/tests -n auto
```

### Build for Production
To create a standalone application installer:
```bash
cd frontend
npm run build
# Output will be in frontend/dist-electron/
```

### Run in a Browser / Self-host
The backend can serve the web UI itself, so you can use Cracked Oura from a browser or a phone.
```bash
cd frontend && npm run build:web && cd ..        # builds frontend/dist
backend/venv/bin/python -m backend.src.api.main  # serves UI + API on http://127.0.0.1:8000
```
On first start the server prints a one-time **setup code** (also saved to `setup_code.txt` in the data folder). Open the UI, enter the code and choose a password. You can also set the password from a terminal:
```bash
backend/venv/bin/python -m backend.src.cli set-password   # also: revoke-sessions, status
```

### Headless server
Run Cracked Oura on an always-on Linux machine (home server, mini PC, VPS) and use it from your laptop and phone. The server needs no screen: the Oura sign-in runs in a hidden browser, and you enter the emailed code in the web UI.

**To set it up, follow [docs/setup.md](docs/setup.md).** It is the one guide, in order: the server, remote access, backups, the iPhone app, connecting the phone, the ring, daily life and recurring chores. The steps below are a short overview of its first steps, plus other ways to reach the server from a browser.

**1. Install and set a password** (over SSH, from the repository root):
```bash
cd frontend && npm ci --legacy-peer-deps && npm run build:web && cd ..
backend/venv/bin/python -m playwright install chromium      # browser for the Oura sign-in
backend/venv/bin/python -m backend.src.cli set-password     # so you never need the setup code
```

**2. Run it as a service** that starts on boot and restarts if it crashes. It listens on `127.0.0.1:27419` only (an uncommon port, so it won't clash with other dev servers or the desktop app on 8000):
```bash
mkdir -p ~/.config/systemd/user
sed "s|@REPO@|$PWD|g" deploy/systemd/cracked-oura.service > ~/.config/systemd/user/cracked-oura.service
systemctl --user daemon-reload && systemctl --user enable --now cracked-oura
sudo loginctl enable-linger "$USER"      # keep running after you log out
journalctl --user -u cracked-oura -f     # logs
```

**3. Reach it privately.** Never open port 27419 to the internet or forward it on your router. Pick one:

- **Tailscale (phone and laptop, recommended).** Your devices join a private network, and the server gets an HTTPS address that only they can reach.
  ```bash
  curl -fsSL https://tailscale.com/install.sh | sh
  sudo tailscale up                      # sign in once
  sudo tailscale serve --bg 27419        # https://<machine>.<tailnet>.ts.net
  ```
  If `tailscale serve` says HTTPS is off, enable **MagicDNS** and **HTTPS certificates** on the DNS page of the Tailscale admin console. Then install the Tailscale app on your phone, open the address and use **Add to Home Screen**. Don't use `tailscale funnel`: that publishes the site to the whole internet.
- **SSH tunnel (laptop, nothing to install).**
  ```bash
  ssh -N -L 27419:127.0.0.1:27419 you@your-server   # then open http://localhost:27419
  ```
- **A normal web address, no VPN (client certificates).** nginx answers only devices that hold a key you issued; everyone else gets a closed connection, with no login page and no sign of what's running. You need a hostname that points at your home (your router's dynamic DNS works) and one forwarded port.
  ```bash
  deploy/remote-access/oura-access.sh init home.example.net 27443   # private CA limited to that name
  deploy/remote-access/oura-access.sh add-device iphone              # also: mac, ipad, ...
  sudo deploy/remote-access/oura-access.sh install                   # nginx site + firewall rule
  ```
  Forward TCP 27443 on your router to this machine. Copy `~/.local/share/CrackedOura/pki/devices/<device>.mobileconfig` to the device (AirDrop works) and install it; the password is in `<device>.password` next to it. On iPhone, also turn on the CA under Settings → General → About → Certificate Trust Settings. To remove a lost device: `revoke-device <name>`, then `install` again. For the app's icon on an iPhone home screen, run `oura-access.sh icon-profile` and install `~/.local/share/CrackedOura/pki/home-screen-icon.mobileconfig` the same way. Safari's "Add to Home Screen" shows a letter instead, because iOS fetches the icon without the device key.

**Deploying updates.** Run `deploy/update.sh` (new) from the checkout the service runs from. It updates the server and checks it. If the check fails it tries to go back to the commit that last deployed cleanly, never after a migration, and its exit code says what happened: 0 updated (or nothing new), 1 failed before the restart with nothing restarted, or failed and rolled back, 2 refused with nothing changed, 3 stopped without a rollback and the service may be down (send the output and ask; every later run refuses until you are asked to remove its stop marker). See [docs/setup.md](docs/setup.md), step 7.1.

**4. Sync.** In **Settings → Sync**, enter your Oura email and choose **Sign in to Oura**. Oura emails you a code; enter it in the same screen (from your phone works). After that the daily sync runs on its own until Oura asks for a new code.

### Security Model
- Every `/api` call needs a login. The desktop app uses a random token generated at each launch, so there's no password prompt; browsers and phones use a password and an HttpOnly session cookie.
- The server listens on `127.0.0.1` by default and refuses to listen on other interfaces until a password is set.
- No cross-site (CORS) access by default; strict security headers; API responses are never cached.
- Your Oura session, config and database files are readable only by your user (`0600`). Codes and passwords are never logged.
- The AI advisor runs on a local model (Ollama) and can only call read-only tools; its SQL escape hatch uses a read-only connection with an authorizer that blocks writes, `ATTACH` and `VACUUM INTO`.

### Configuration
| Variable | Default | Purpose |
|---|---|---|
| `CRACKED_OURA_DATA_DIR` | OS app-data folder | Where the database, config and session live |
| `CRACKED_OURA_HOST` / `CRACKED_OURA_PORT` | `127.0.0.1` / `8000` | Address the backend listens on |
| `CRACKED_OURA_STATIC_DIR` | `frontend/dist` | Built web UI to serve |
| `CRACKED_OURA_ALLOWED_ORIGINS` | unset (no CORS) | Comma-separated origins allowed to call the API cross-site |
| `CRACKED_OURA_MAX_UPLOAD_MB` | `2048` | Maximum size of an uploaded export zip |
| `CRACKED_OURA_DEBUG` | unset | Set to `1` to enable `/docs` (still requires login) |

See [ROADMAP.md](ROADMAP.md) for what's planned next.

The ring protocol knowledge comes from open_oura (MIT licence); see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
