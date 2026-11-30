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

**Automation that requests your data from Oura and imports it to Cracked Oura.** This populates the local database with your data. Population can also be done manually by importing a zip file from Oura that you can find in https://membership.ouraring.com/data-export. 

<img width="1470" height="916" alt="Cracked Oura automation" src="https://github.com/user-attachments/assets/8aa42539-f014-4254-8885-9d6dfabf13b2" />
<img width="1470" height="916" alt="Cracked Oura logn term charts" src="https://github.com/user-attachments/assets/6cbd5345-d81e-4000-ade0-a0ea4e21508c" />


### Desktop Dashboard that can be customized
View your Sleep, Readiness, and Activity scores, etc in a desktop dashboards that is at least as good as the official Oura dashboard. The dashboards can be customized to show the data that you want to see. 

<img width="1470" height="916" alt="Cracked Oura widget editor" src="https://github.com/user-attachments/assets/39103072-e176-4b13-86df-95eaacdd3ac1" />
<img width="1470" height="916" alt="Cracked Oura layout editor" src="https://github.com/user-attachments/assets/43925f97-9d94-48aa-8b26-36a096499c0c" />

### AI Health Analyst
Oura's own AI advisor is quite limited. It does not have access to your historical data and cannot answer questions about your health trends, because it has only a few days of data available. 

Cracked Oura can leverage local LLMs to analyze your health data and provide insights. 

> [!NOTE]
> This feature is still experimental, not documented, and under development and will be improved in the future. 

<img width="1470" height="916" alt="Cracked Oura advisor" src="https://github.com/user-attachments/assets/e9ce6ac2-60da-486f-a01f-8cd03dce6337" />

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
Requires Python 3.11+ and Node.js 20+.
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

Run the backend tests from the repository root:
```bash
backend/venv/bin/python -m pytest backend/tests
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
  Forward TCP 27443 on your router to this machine. Copy `~/.local/share/CrackedOura/pki/devices/<device>.mobileconfig` to the device (AirDrop works) and install it; the password is in `<device>.password` next to it. On iPhone, also turn on the CA under Settings → General → About → Certificate Trust Settings. To remove a lost device: `revoke-device <name>`, then `install` again.

**4. Sync.** In **Settings → Sync**, enter your Oura email and choose **Sign in to Oura**. Oura emails you a code; enter it in the same screen (from your phone works). After that the daily sync runs on its own until Oura asks for a new code.

### Security Model
- Every `/api` call needs a login. The desktop app uses a random token generated at each launch, so there's no password prompt; browsers and phones use a password and an HttpOnly session cookie.
- The server listens on `127.0.0.1` by default and refuses to listen on other interfaces until a password is set.
- No cross-site (CORS) access by default; strict security headers; API responses are never cached.
- Your Oura session, config and database files are readable only by your user (`0600`). Codes and passwords are never logged.
- The AI advisor opens the database read-only and runs against a local model (Ollama).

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
