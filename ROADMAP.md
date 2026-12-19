# Cracked Oura Roadmap

**Goal:** all of your own Oura ring's data on your iPhone, without a subscription, and without your health data
leaving hardware you control.

_Last updated: 2026-12-18 · Fork: `yushdotkapoor/Cracked-Oura` · Upstream: `EIrno/Cracked-Oura`_

Legend: ✅ done · 🚧 in progress · ⬜ planned

## Principles

1. **Local-first and private by default.** Data lives in a SQLite database on your own server. Nothing is sent to
   a third party.
2. **Secure by default.** Every API call is authenticated, the server listens only on loopback, and the only way in
   from outside is nginx with a client certificate you issued.
3. **One client: the iPhone app.** It reads the ring over Bluetooth with your own key, uploads to your server, and
   shows the server's views.

## Where things stand

- ✅ **Self-hosted server:** a systemd user service, `deploy/update.sh` with automatic rollback, encrypted backups
  pulled to a Mac, `deploy/doctor.sh`. See [docs/setup.md](docs/setup.md).
- ✅ **Remote access:** nginx with client certificates (`deploy/remote-access/oura-access.sh`).
- ✅ **Ring over Bluetooth:** the Cracked Oura app holds the ring's key, uploads raw records, and the server decodes
  them.
- ✅ **iPhone app views:** Today, Sleep, Trends and metric detail, built on the server.
- ✅ **Oura export import:** `cli import <zip>` brings in an export you requested from Oura yourself.
- 🚧 **Own scores** for ring nights, which have no Oura scores.

## Removed (2026-12-18)

- ✅ The web dashboard (React, Electron, the "Night glow" web UI): the server no longer builds or serves it, and its
  source is deleted (it is in the git history).
- ✅ The AI advisor (Ollama chat).
- ✅ The Oura export automation (Playwright sign-in to the Oura site): request the export yourself and import it.

## Later

- ⬜ Encryption at rest (SQLCipher, or a documented full-disk-encryption requirement).
- ⬜ CI for the backend tests and the iOS App suite.

The plan as it stood before the web dashboard was removed is in the git history of this file.
