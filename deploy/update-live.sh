#!/usr/bin/env bash
# Deploys a commit to a separate "live" checkout and restarts the Cracked Oura service from it,
# so editing the development tree never changes what your phone sees until you deploy.
#
#   deploy/update-live.sh            # deploy the current HEAD of this repository
#   deploy/update-live.sh <commit>   # deploy a specific commit (or roll back to one)
#
# Layout (override with CRACKED_OURA_LIVE_DIR):
#   ~/Oura-live                  git worktree of this repository, detached at the deployed commit
#   ~/Oura-live/backend/venv     its own Python environment
#   ~/Oura-live/frontend/dist    its own built web UI (served by the backend)
# Data stays where it is (~/.local/share/CrackedOura); the systemd user unit is rewritten to
# point at the live checkout. Uncommitted changes are never deployed.
set -euo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
LIVE=${CRACKED_OURA_LIVE_DIR:-$HOME/Oura-live}
COMMIT=$(git -C "$REPO" rev-parse --verify "${1:-HEAD}^{commit}")
UNIT_DIR=$HOME/.config/systemd/user
UNIT=$UNIT_DIR/cracked-oura.service
PYTHON=${PYTHON:-python3.12}
command -v "$PYTHON" >/dev/null || PYTHON=python3

echo "Deploying $(git -C "$REPO" log --oneline -1 "$COMMIT") to $LIVE"

# 1. Code
if [ -d "$LIVE/.git" ] || [ -f "$LIVE/.git" ]; then
    git -C "$LIVE" checkout --quiet --detach "$COMMIT"
else
    git -C "$REPO" worktree add --quiet --detach "$LIVE" "$COMMIT"
fi

# 2. Python environment (its own, so installing things in the dev venv can't break the service)
if [ ! -x "$LIVE/backend/venv/bin/python" ]; then
    "$PYTHON" -m venv "$LIVE/backend/venv"
fi
"$LIVE/backend/venv/bin/python" -m pip install --quiet --upgrade pip
"$LIVE/backend/venv/bin/python" -m pip install --quiet -r "$LIVE/backend/requirements.txt"

# 3. Web UI (reuses the dev tree's node_modules; versions are pinned by package-lock.json)
if [ ! -e "$LIVE/frontend/node_modules" ]; then
    ln -s "$REPO/frontend/node_modules" "$LIVE/frontend/node_modules"
fi
(cd "$LIVE/frontend" && npx tsc -b && npx vite build --logLevel warn)

# 4. Service unit pointing at the live checkout (keeps the port and settings from the template)
mkdir -p "$UNIT_DIR"
sed "s|@REPO@|$LIVE|g" "$LIVE/deploy/systemd/cracked-oura.service" > "$UNIT.new"
mv "$UNIT.new" "$UNIT"
systemctl --user daemon-reload
systemctl --user enable --quiet cracked-oura
systemctl --user restart cracked-oura

# 5. Health check
PORT=$(sed -n 's/^Environment=CRACKED_OURA_PORT=//p' "$UNIT" | head -1)
for _ in $(seq 1 40); do
    if curl -fsS "http://127.0.0.1:${PORT:-27419}/api/health" >/dev/null 2>&1; then
        echo "Live at commit $(git -C "$LIVE" rev-parse --short HEAD); service healthy on 127.0.0.1:${PORT:-27419}."
        exit 0
    fi
    sleep 0.5
done
echo "error: the service didn't come back; see: journalctl --user -u cracked-oura -n 50" >&2
exit 1
