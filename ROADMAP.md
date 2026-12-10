# Cracked Oura Roadmap

**Goal:** see all of your Oura data on your desktop, in a browser and on your phone, without a subscription, and without your health data leaving hardware you control.

_Last updated: 2026-11-30 (Phase 1 code complete) · Fork: `yushdotkapoor/Cracked-Oura` · Upstream: `EIrno/Cracked-Oura`_

Legend: ✅ done · 🚧 in progress · ⬜ planned

---

## Principles

1. **Local-first and private by default.** Data lives in a local SQLite database. Remote access goes over a private network you control. Nothing is sent to a third party unless you opt in explicitly.
2. **Secure by default.** Every API call is authenticated, the server listens only on loopback unless told otherwise, and every component gets the least privilege it needs.
3. **One codebase, every screen.** The same React app runs in Electron, a desktop browser and a phone.
4. **Sync that tells you when it needs you.** The automation recovers on its own where it can and asks clearly when it can't (for example, "Oura needs your code").
5. **Stay close to upstream.** Keep changes mergeable, and contribute fixes back where it makes sense.

---

## Where things stood (audit, 2026-11-30)

| Area | Finding | Verified how |
|---|---|---|
| Sync | Oura login crashes: "Use passkey" and "Email me a code" share one selector, which triggers a Playwright strict-mode error (upstream issues #20/#12; unmerged fixes in PRs #18/#10) | Code + upstream reports |
| Sync | Sync never resumes after you enter the code: `submit-otp` is defined twice and the copy without resume logic wins | Ran the app; route-order test |
| Sync | The scheduler re-runs login every 5 minutes while waiting for a code, which sends a new code and invalidates the pending one | Code reading |
| Sync | The Settings panel polls for `completed`/`error`, but the backend writes `Idle`/`Error`/free text, so the spinner never stops | Code reading |
| Security | CORS `*` with credentials: any website open in your browser can read your data from `localhost:8000` | Request with a fake `Origin` was reflected |
| Security | No authentication on any endpoint; dev mode binds `0.0.0.0` | Code reading |
| Security | Oura session cookies stored as plain JSON in the working directory; OTP codes and emails written to logs | Code reading |
| Security | Electron runs with `nodeIntegration: true` and `contextIsolation: false` | Code reading |
| Security | The AI advisor's SQL agent can write to the database | Code reading |
| Advisor | Pointed at `backend/oura_database.db` instead of the real DB, so it always sees an empty database | Ran it and printed both paths |
| UX | First run shows an empty dashboard; the default template (`oura_dashboard.json`) is never used | Code reading |
| UX | Desktop-only layout (fixed sidebar, 12-col grid, fixed-width panels); API base hardcoded to `http://localhost:8000` | Code reading |
| Perf | Every date change fetches 3 × 365 days of history that nothing displays; 769 KB single bundle with two chart libraries | Build output + grep |
| Hygiene | Unpinned Python deps (pulled LangChain 1.5 / pandas 3.1); unused `faiss-cpu`/`langchain-experimental`; `langchain-community` is being sunset; no tests; 100 ESLint errors; `npm install` fails without `--legacy-peer-deps` | Fresh install |

---

## Target architecture

```
  Phone (installable web app,          Laptop browser            Desktop app (Electron)
  later optional Capacitor app)              │                    app:// scheme + launch token
            │  HTTPS over Tailscale          │                              │
            └───────────────┬────────────────┘                              │
                            ▼                                               ▼
        FastAPI backend (listens on 127.0.0.1; every /api call authenticated) ◄────┘
           │                     │                          │
     SQLite (0600 now,      Sync service             AI advisor
     encrypted later)       (one state machine)      (local LLM, read-only DB)
                                 │
                 Playwright → membership.ouraring.com (GDPR data export)
```

**Auth model**
- **Desktop:** Electron generates a random token on every launch, passes it to the backend in an environment variable, and adds it to API requests itself. The page's code never sees the token.
- **Browser/phone:** a password (hashed with scrypt) creates an HttpOnly, `SameSite=Strict` session cookie. First-time setup needs a one-time code printed on the server, so a reverse proxy on 127.0.0.1 can't bypass it. Failed logins are rate-limited, and sessions can be revoked from the CLI.

---

## Phase 0: Repository setup ✅

- [x] Fork cloned and verified (full history, level with upstream); `upstream` remote added
- [x] Backend venv (`backend/venv`, Python 3.12 via `uv`) and frontend deps (`npm ci --legacy-peer-deps`) installed
- [x] Backend test harness (`backend/tests`, run in parallel from repo root with `CRACKED_OURA_DATA_DIR=$D/data HOME=$D/home GNUPGHOME=$D/gpg backend/venv/bin/python -m pytest backend/tests -n auto`, `D` a throwaway directory under `/tmp`; see the README)
- [x] `CRACKED_OURA_DATA_DIR` override for tests, Docker and portable installs

## Phase 1: Make it work and make it safe ✅ code complete (commit 8233939 on `main`)

**Exit criteria:** a fresh install can sign in to Oura, sync on schedule and resume after a code. No endpoint is reachable without auth. The desktop app works without any login prompt. All tests pass.

**Verified 2026-11-30:**
- 130 backend tests pass.
- `tsc`, `vite build` and the Electron compile are clean.
- 24/24 end-to-end browser checks pass against the real backend serving the built UI: first-run setup, cookie flags, zip import through a browser session, the dashboard showing the imported data at 390px and 1440px, a cross-site POST refused, logout and login, and no password in the logs.
- The Electron `app://` proxy was smoke-tested under a virtual display, including a 5 MB upload.

**Not yet verified:**
- The login selectors and export wait against the live Oura site, with a real account.
- Packaged PyInstaller and electron-builder installers.
- macOS and Windows.

### 1.1 Reliable sync
- [x] Port the passkey/email-code login fix (upstream PR #18, parts of #10), with strict-mode-safe locators and a language-independent choice of verification method
- [x] Don't re-send the email (which burns the pending code) when the code screen is already showing; request a fresh code only when the old one has expired or been rejected, or the email changed
- [x] One sync service (`backend/src/sync.py`) replacing the two duplicate implementations; one handler per route (enforced by a test)
- [x] Explicit state machine: `idle → preparing → logging_in → otp_required → requesting_export → waiting_for_export → downloading → ingesting → completed | error`
- [x] Submitting the code resumes whatever was pending (sync or download)
- [x] Scheduler: never auto-runs while a code is pending; runs once per day at or after the scheduled time (catches up missed days)
- [x] Ingestion runs off the event loop; bad or non-Oura zips return 400; upload size limit (413); only `.csv` files are extracted

### 1.2 Security baseline
- [x] Authentication on all `/api` routes (desktop launch token + web password session), first-run setup code, rate limiting, CSRF origin check
- [x] Remove wildcard CORS; listen on `127.0.0.1` by default; refuse to listen on other interfaces unless a password is set
- [x] Security headers (CSP, `nosniff`, `frame-ancestors 'none'`, `no-referrer`) and `Cache-Control: no-store` on API responses
- [x] API docs (`/docs`, `/openapi.json`) off unless `CRACKED_OURA_DEBUG=1`, and behind auth even then
- [x] Oura session file moved to the app data dir with `0600` permissions; config, auth, log and DB files `0600`
- [x] No OTP codes, tokens or passwords in logs; emails masked
- [x] AI advisor opens the database read-only, with a SQLite authorizer that also blocks the `ATTACH`/`VACUUM INTO` workarounds; stops echoing health data to stdout
- [x] Electron hardening: `contextIsolation`, `sandbox`, no Node in the page; `app://` scheme instead of `file://`; deny popups, navigation and permissions; single-instance lock

### 1.3 Correctness and UX fixes
- [x] Advisor uses the real database path (and now returns its reasoning steps to the UI)
- [x] New users get the default dashboard template
- [x] Relative API URLs everywhere (prerequisite for phone access)
- [x] Settings panel rebuilt on the new state model: status card, code input, sync/download, logout/change password
- [x] Login and setup screens (mobile-friendly)
- [x] Drop the unused 365-day history fetch; stop retry loops from hammering on 401
- [x] Chat history (health data in `localStorage`) cleared on logout

### 1.4 Hygiene
- [x] Pin Python runtime deps; split `requirements-dev.txt`; remove unused packages (`faiss-cpu`, `langchain-experimental`, `langchain`, `requests`)
- [x] Tests for auth, API routes, sync state machine, automation helpers and the read-only advisor (130 tests)
- [x] `npm run build:web` script (frontend only, no PyInstaller/Electron) for self-hosting
- [x] README: dev setup, self-hosting, security model, `CRACKED_OURA_*` environment variables

### 1.5 Follow-ups found during Phase 1
- [ ] Test the login and export flow against the real Oura site with a real account, and keep the selectors up to date
- [ ] Decide on scheduler catch-up: today, saving your email after the daily sync time starts a sync within ~30 s
- [ ] The desktop app always uses port 8000. If something else holds it, the app shows the login screen; pick a free port and pass it to the backend instead
- [ ] The login rate limit is also global, so anyone who can reach the login page can lock out browser logins for 15 minutes (not a problem on a private tailnet, but worth revisiting before any wider exposure)
- [ ] Desktop upgrade note: moving from `file://` to `app://` resets localStorage once (theme, chat history)
- [ ] ~~Build and smoke-test the packaged installers~~ Dropped (2026-11-30): this fork runs as a self-hosted web app; desktop installers aren't needed

## Phase 2: Web and mobile access 🚧 (started alongside Phase 1)

**Exit criteria:** you can open your dashboard on your phone over Tailscale, install it to the home screen, and get notified when the sync needs a code.

- [x] **Responsive shell:** drawer navigation, compact header and date control, single-column widget stack, full-screen panels, safe-area insets, swipe between days (verified with screenshots at 375/390px; still needs a check on a real phone for notch and keyboard behaviour)
- [x] **Installable web app:** manifest, icons (incl. maskable), Apple meta tags, theme colour that follows the app theme. Deliberately **no service worker caching** of health data. (Home-screen install not yet tried on a real device.)
- [x] **Headless server (systemd):** `deploy/systemd/cracked-oura.service` user unit (loopback only, `UMask=0077`, basic hardening), no dev auto-reload outside `--reload`, the Oura browser always hidden when there's no display. Verified with a hardened transient unit: server starts, headless Chromium launches, and 13/13 login checks pass with Tailscale-style proxy headers and through an SSH tunnel.
- [x] **Remote-access guide:** README "Headless server" (Tailscale serve or SSH tunnel; never port-forward, never `tailscale funnel`). Still to confirm on a real tailnet: `tailscale serve` should send `X-Forwarded-Proto: https`, which gives the cookie its `Secure` flag (login works either way).
- [x] **Access without a VPN:** `deploy/remote-access/oura-access.sh` sets up nginx with client certificates (a private CA limited to one hostname, one key per device, an allowlist for revocation, TLS 1.3 only). Without a device key there's no TLS handshake for the wrong name and a closed connection for the right one. Verified with a test nginx: 14/14 checks. Still to try on a real iPhone: whether the key is offered from a Home Screen web app.
- [ ] ⬜ **Docker image + compose** (review upstream PR #24): headless Playwright in the container, volume for the data dir
- [ ] ⬜ **Phone-first day view:** score rings, sleep stages (hypnogram), HR/HRV for the night, swipe between days, pull to refresh
- [ ] ⬜ **Notifications** (upstream #6): "Oura needs your code", "sync finished/failed". Start with self-hostable [ntfy](https://ntfy.sh) or Telegram, then Web Push (a push-only service worker with no data caching).
- [ ] ⬜ **Enter the code from your phone:** the code arrives by email on the phone, so a notification that deep-links to the code screen closes the loop
- [ ] ⬜ **Optional Capacitor app:** biometric app lock, secure token storage, native push. Only if home-screen install turns out not to be enough.

## Phase 3: Insights, advisor v2 and the Night glow UI 🚧 (started 2026-11-30)

The user's priorities: insights, the AI advisor rebuild, more data, and a "cooler, more interactive" UI.
Chosen look: **Night glow** (deep navy, glowing gradient score rings, frosted glass, smooth motion), with
four interactive features: score drill-down, scrub & zoom charts, an interactive sleep timeline, and compare periods.

Foundation (done): a shared metric catalogue and loader (`backend/src/metric_catalog.py`, 55 daily metrics),
a realistic synthetic export with planted effects for development and tests (`backend/src/devtools/synthetic_export.py`),
and Night glow design tokens (`frontend/src/styles/tokens.css`).

**Phase 3A ✅ (five parallel workers, code complete):**
- [x] **Data API:** metric catalogue + series (day/week/month), day detail, night detail (hypnogram, HR, HRV), tags; schema migrations (add missing columns automatically); an import report listing export files we don't import yet
- [x] **Insights engine:** personal baselines (28-day median and band), anomalies and multi-day events (possible illness, poor/great recovery), correlations with lag and CIs, tag impact with bootstrap CIs and confidence, period comparison, deterministic weekly summary
- [x] **Advisor v2:** Ollama native tool calling over curated read-only tools (plus a guarded read-only SQL escape hatch), streaming (SSE), digest fallback for models without tools, model picker, eval to choose the best installed model; LangChain removed. Local models only.
- [x] **Night glow design system + shell:** tokens, bundled Inter, dark-only theme, glass primitives (ScoreRing, StatTile, Sheet, SyncBanner…), hash routing, phone bottom tab bar
- [x] **Interactive chart kit:** TimeSeriesChart (scrub, brush/pinch/wheel zoom, baseline bands, tag markers, synced crosshairs), SleepTimeline, ScatterPlot, ComparisonBars, Sparkline; dashboard widgets migrated

Phase 3A results worth keeping in mind:
- Insights recover every planted effect in the synthetic data. Tag effects are weekday-matched and leave out possible-illness days, so "sauna → fewer steps" (really a Sunday effect) drops to low confidence. Correlation p-values use an autocorrelation-adjusted sample size, and unusual days are labelled with what likely explains them.
- Advisor eval on this machine (RTX 5080, 8 questions each): **gemma4:26b** is the default. It got 8/8 correct and grounded answers with a ~10 s median, 2–6× faster than qwen3.8:27b at the same accuracy. dolphin-llama3:8b has no tool support and was unreliable in digest mode.
- The shared metric loader takes ~50 ms for 55 metrics × 3 years; every insights endpoint is under 300 ms.

**Phase 3B (in progress):**
- [ ] **Today page:** score rings with drill-down sheets (contributors + 30/90-day history with baseline band), key metrics vs. baseline, last night at a glance, tags and workouts, sync status banner ("last synced", code needed, failures)
- [ ] **Sleep page:** full interactive sleep timeline per night, swipe between nights
- [ ] **Insights page:** events and anomalies, correlation explorer, tag impact, weekly summary
- [ ] **Compare page:** this week vs last, custom ranges, before/after a tag
- [ ] **Advisor page:** streaming chat with tool steps, mini charts from tool results, Markdown, model picker
- [ ] Remove chart.js once every widget uses the new kit
- [ ] **More data:** import the files the user's real export contains that we don't support yet (the import report lists them), e.g. cycle tracking (upstream #19)
- [ ] Run the live service as a sandboxed system unit, so that development cannot change what it runs (a separate live checkout was tried and dropped)

**Later:**
- [ ] **Backup and export:** encrypted backup/restore of the data dir; CSV/JSON export of any metric
- [ ] **Optional Oura API v2 source** for people who pay for a membership
- [ ] **Performance:** request caching (e.g. TanStack Query), code-splitting

## Phase 4: Hardening and distribution ⬜

- [ ] Encryption at rest: SQLCipher (or documented full-disk-encryption requirement); Oura session in the OS keychain
- [ ] Passkey (WebAuthn) login for the web UI
- [ ] CI (GitHub Actions): pytest, `tsc`, ESLint, web build; Dependabot; triage the 45 `npm audit` advisories (all in dev/build tooling: confirm none reach the shipped Electron runtime)
- [ ] Pay down the ESLint debt (100 problems at audit time → 60 after Phase 1, all in widgets/ui/context files)
- [ ] ~~Signed/notarized macOS builds; Windows build fixes; Linux AppImage/deb~~ Dropped: not needed for the self-hosted setup
- [ ] Upgrade `react-day-picker` to v9 (upstream PR #17) so `npm install` works without flags
- [ ] Contribute Phase 1 fixes back upstream

---

## Security model

| Threat | Mitigation | Phase |
|---|---|---|
| A website open in your browser reads your data from the local API | No CORS by default; every `/api` call needs a token or session; `SameSite=Strict` cookie + Origin check | 1 |
| Someone on the same Wi-Fi/LAN reaches the server | Listens on `127.0.0.1` only; other interfaces need a password; remote access via Tailscale, never an open port | 1–2 |
| Reverse proxy makes every request look local | First-run setup needs a code printed on the server, not "is it localhost?" | 1 |
| Password guessing | scrypt hashing; 5 failed attempts / 15 min; sessions revocable via CLI | 1 |
| Script injection in the desktop app becomes code execution | Electron `contextIsolation` + `sandbox`, no Node in the page, CSP, navigation/popup lock | 1 |
| AI advisor deletes or changes data (bug or prompt injection) | Read-only DB connection; local model by default | 1 |
| Secrets leak through logs | No OTP/token/password logging; masked emails | 1 |
| Theft of the Oura session cookie gives account access | `0600` file in the app data dir (1) → OS keychain (4) | 1, 4 |
| Lost laptop or disk | Full-disk encryption guidance (2) → SQLCipher (4) | 2, 4 |
| Lost phone | Session expiry + revoke; biometric lock if we ship Capacitor | 1, 2 |
| Tunnel provider can read traffic | Prefer Tailscale (end-to-end WireGuard) over TLS-terminating tunnels like Cloudflare Tunnel | 2 |
| Browser caches health data on a shared device | `Cache-Control: no-store` on API; no service-worker data cache; chat history cleared on logout | 1 |

---

## Decisions

| # | Decision | Why |
|---|---|---|
| D1 | Keep the GDPR-export automation as the primary data source | Works without an Oura membership, which is the point of the project; the official API needs one for Gen3/Ring 4 |
| D2 | Self-host + Tailscale for remote access | Health data never touches a third-party server; no open ports |
| D3 | Installable web app first, Capacitor later only if needed | One codebase, no app-store review, works on GrapheneOS (upstream #7) |
| D4 | Desktop launch token + web password session; setup code instead of loopback trust | Desktop has zero friction; safe behind `tailscale serve` and other proxies |
| D5 | Standard library only for auth (scrypt, hmac, secrets) | No new dependencies in the PyInstaller bundle |
| D6 | No service-worker data caching | Avoids health data persisting in browser storage |

## Open questions

1. Which always-on machine will host the backend for phone access (desktop, NAS, Raspberry Pi, home server)?
2. Do you have an Oura membership? If so, the official API is worth adding as a second sync source.
3. Is home-screen install enough, or do you want a store-installable app (Capacitor) with biometric lock?
4. Should cloud LLMs ever be allowed for the advisor, or keep it local-only?

## Upstream tracking

- Ported or superseded in this fork: PR #18 (login fix), parts of PR #10 (Electron `mainWindow` crash, login).
- Worth reviewing: PR #24 (Docker), PR #17 (react-day-picker v9), PR #21.
- Sync upstream regularly: `git fetch upstream && git merge upstream/main`.
