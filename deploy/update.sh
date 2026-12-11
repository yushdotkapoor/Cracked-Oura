#!/usr/bin/env bash
# Updates the running Cracked Oura server in one command, and goes back by itself if the new code breaks.
#
#   deploy/update.sh        run it as the user the cracked-oura service runs as; it updates the checkout it
#                           lives in (the one the service runs from)
#
# This is the update procedure of docs/setup.md section 7.1 (update, check, go back), in order:
#   1. refuses a checkout with changes (`git status --short` must print nothing) or one that is not on a
#      branch, and refuses unless `deploy/backup-data.sh --check` passes. Notes HEAD: the way back;
#   2. `git pull --ff-only`. When nothing is new it says so and stops: no rebuild, no restart;
#   3. updates the Python packages with `uv pip` or `pip`, whichever made backend/venv (its pyvenv.cfg has a
#      `uv = ...` line when uv made it), then `npm ci --legacy-peer-deps` and `npm run build:web` in frontend/;
#   4. takes a backup with deploy/backup-data.sh;
#   5. restarts the service, waits for /api/health, checks that the unit is active, scans the unit's journal
#      since the restart for ERROR, Traceback, "Could not" and "Cannot add", and runs the ring_decode_state
#      schema query (four lines, each with |1|: its four columns are NOT NULL);
#   6. on a failure after the pull: checks out the noted commit (detached), rebuilds, restarts and checks
#      again, and says so. If the schema version changed (a migration step ran), it does NOT go back blind: it
#      stops and names the backup it took and docs/disaster-restore.md.
#
# The output of each step goes to a log file in $TMPDIR (default /tmp). Its path is printed when a step fails;
# the file is removed after a successful update.
#
# Exit codes:
#   0  updated (the summary names both commits and the backup), or already up to date
#   1  failed and nothing changed, or failed and rolled back to the noted commit (the message says which)
#   2  refused before anything changed
#   3  stopped WITHOUT a rollback: a migration ran, or the rollback failed too. Read the message.
#
# Overrides. The defaults are the real server's; the tests point them at a scratch checkout:
#   CRACKED_OURA_UNIT       the systemd user unit (default cracked-oura)
#   CRACKED_OURA_PORT       the port /api/health is asked on (default 27419)
#   CRACKED_OURA_DATA_DIR   the data directory (default ~/.local/share/CrackedOura); backup-data.sh reads it too
#   UPDATE_HEALTH_WAIT_S    how many seconds to wait for /api/health after a restart (default 60)
#   Every command (git, uv, npm, curl, sqlite3, systemctl, journalctl) is taken from PATH.

# Everything runs from main, which bash reads whole before it starts: `git pull` may replace this file.
main() {
    set -euo pipefail
    umask 077

    PROG=update
    # The script's real path: run through a symbolic link, the link's directory is not the checkout.
    REPO=$(dirname -- "$(dirname -- "$(realpath -e -- "${BASH_SOURCE[0]}")")")
    UNIT=${CRACKED_OURA_UNIT:-cracked-oura}
    PORT=${CRACKED_OURA_PORT:-27419}
    DATA_DIR=${CRACKED_OURA_DATA_DIR:-$HOME/.local/share/CrackedOura}
    HEALTH_WAIT_S=${UPDATE_HEALTH_WAIT_S:-60}
    PY=$REPO/backend/venv/bin/python
    DB=$DATA_DIR/oura_database.db
    HEALTH_URL=http://127.0.0.1:$PORT/api/health
    BACKUP_FILE=""
    WHY=""

    [ "$(id -u)" != 0 ] || refuse "run it as the user the $UNIT service runs as, without sudo."
    [[ $PORT =~ ^[1-9][0-9]{0,4}$ ]] || refuse "CRACKED_OURA_PORT is not a port number: $PORT"
    [[ $HEALTH_WAIT_S =~ ^[0-9]+$ ]] || refuse "UPDATE_HEALTH_WAIT_S is not a number of seconds."
    [ -f "$REPO/backend/venv/pyvenv.cfg" ] && [ -x "$PY" ] || refuse "no backend/venv in $REPO (see README)."

    # --- 1. Preconditions: every one is checked before anything changes ---------------------------------
    local tool dirty old new
    for tool in git npm curl sqlite3 systemctl journalctl; do
        command -v "$tool" >/dev/null 2>&1 || refuse "$tool is not installed (or not on PATH)."
    done
    dirty=$(git -C "$REPO" status --porcelain) || refuse "$REPO is not a git checkout."
    [ -z "$dirty" ] ||
        refuse "the checkout $REPO has changes (git status --short lists them). Commit or remove them first."
    BRANCH=$(git -C "$REPO" symbolic-ref -q --short HEAD) ||
        refuse "the checkout is not on a branch (an update that rolled back leaves it on the old commit). Once" \
            "the fix is pushed, run: git -C $(printf %q "$REPO") checkout main"
    if venv_by_uv; then
        command -v uv >/dev/null 2>&1 || refuse "uv made backend/venv (its pyvenv.cfg says so), but uv is not on PATH."
    else
        "$PY" -m pip --version >/dev/null 2>&1 || refuse "backend/venv has no pip, and its pyvenv.cfg names no uv."
    fi
    old=$(git -C "$REPO" rev-parse HEAD)
    LOG=$(mktemp "${TMPDIR:-/tmp}/cracked-oura-update.XXXXXX")
    say "data directory $DATA_DIR; service $UNIT; running commit $(short "$old") on $BRANCH"
    run "checking the backup setup (backup-data.sh --check)" "$REPO/deploy/backup-data.sh" --check ||
        refuse "deploy/backup-data.sh --check failed, so there would be no backup to go back to. Nothing changed." \
            "See docs/backup.md, \"One-time setup\". Log: $LOG"

    # --- 2. Pull ----------------------------------------------------------------------------------------
    run "git pull --ff-only" git -C "$REPO" pull --ff-only ||
        fail_unchanged "git pull --ff-only failed (see the log). Nothing changed: the service still runs $(short "$old")."
    new=$(git -C "$REPO" rev-parse HEAD)
    if [ "$new" = "$old" ]; then
        say "already up to date at $(short "$old"); nothing to do."
        rm -f -- "$LOG"
        exit 0
    fi
    say "new commit $(git -C "$REPO" log --oneline -1)"

    # --- 3 to 5. Rebuild, backup, restart and check ------------------------------------------------------
    local version_before
    if ! rebuild; then
        go_back "$old" "the rebuild of $(short "$new") failed"
    fi
    if ! backup; then
        go_back "$old" "the backup failed"
    fi
    version_before=$(schema_version) || version_before=unreadable
    if ! check_service; then
        local failure=$WHY version_after
        version_after=$(schema_version) || version_after=unreadable
        if [ "$version_after" != "$version_before" ] || [ "$version_after" = unreadable ]; then
            stop_after_migration "$old" "$new" "$failure" "$version_before" "$version_after"
        fi
        go_back "$old" "$failure"
    fi

    say "done: $(short "$old") → $(short "$new") ($(git -C "$REPO" log --format=%s -1))"
    say "backup: $BACKUP_FILE"
    say "health: OK ($HEALTH_URL answers; $UNIT is active; no ERROR, Traceback, Could not or Cannot add in its" \
        "journal; the ring_decode_state schema query printed four lines with |1|)"
    rm -f -- "$LOG"
}

say() { printf '%s: %s\n' "$PROG" "$*"; }
refuse() {
    printf '%s: refused: %s\n' "$PROG" "$*" >&2
    exit 2
}
fail_unchanged() {
    printf '%s: FAILED: %s Log: %s\n' "$PROG" "$*" "$LOG" >&2
    exit 1
}
short() { git -C "$REPO" rev-parse --short "$1"; }

# Runs a step with its output in the log. Prints what it is doing; returns the step's status.
run() {
    local what=$1
    shift
    say "$what ..."
    printf '\n=== %s: %s\n' "$what" "$*" >>"$LOG"
    "$@" >>"$LOG" 2>&1 </dev/null
}

# uv writes a `uv = <version>` line into the pyvenv.cfg of a venv it makes; such a venv has no pip.
venv_by_uv() { grep -qE '^[[:space:]]*uv[[:space:]]*=' "$REPO/backend/venv/pyvenv.cfg"; }

in_frontend() { (cd -- "$REPO/frontend" && "$@"); }

# The Python packages and the web UI of the commit checked out now (docs/setup.md section 7.1).
rebuild() {
    if venv_by_uv; then
        run "installing the Python packages (uv pip)" \
            uv pip install --python "$PY" -r "$REPO/backend/requirements.txt" || return 1
    else
        run "installing the Python packages (pip)" "$PY" -m pip install -r "$REPO/backend/requirements.txt" ||
            return 1
    fi
    run "npm ci" in_frontend npm ci --legacy-peer-deps || return 1
    run "npm run build:web" in_frontend npm run build:web
}

# deploy/backup-data.sh of the new commit; BACKUP_FILE is the archive it wrote.
backup() {
    run "taking a backup (backup-data.sh)" "$REPO/deploy/backup-data.sh" || return 1
    BACKUP_FILE=$(sed -n 's/^backup-data: wrote \(.*\) ([0-9]* bytes: .*)$/\1/p' "$LOG" | tail -n 1)
    [ -n "$BACKUP_FILE" ] || {
        say "backup-data.sh succeeded but did not say which archive it wrote."
        return 1
    }
}

# The version in schema_meta, "none" when the table or the row is missing. Fails when the database cannot
# be read.
schema_version() {
    local tables value
    tables=$(sqlite3 -init /dev/null -batch -readonly -cmd '.timeout 30000' "$DB" \
        "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = 'schema_meta';" 2>>"$LOG") || return 1
    if [ "$tables" = 0 ]; then
        echo none
        return 0
    fi
    value=$(sqlite3 -init /dev/null -batch -readonly -cmd '.timeout 30000' "$DB" \
        "SELECT value FROM schema_meta WHERE key = 'version';" 2>>"$LOG") || return 1
    echo "${value:-none}"
}

# Restarts the unit and runs the checks of docs/setup.md section 7.1. Sets WHY on failure.
check_service() {
    local since deadline found lines
    since=$(date +%s)
    run "restarting $UNIT" systemctl --user restart "$UNIT" || {
        WHY="systemctl --user restart $UNIT failed"
        return 1
    }
    say "waiting up to ${HEALTH_WAIT_S}s for $HEALTH_URL ..."
    deadline=$((SECONDS + HEALTH_WAIT_S))
    until curl -fsS --max-time 2 "$HEALTH_URL" >>"$LOG" 2>&1; do
        if ((SECONDS >= deadline)); then
            WHY="$HEALTH_URL did not answer within ${HEALTH_WAIT_S}s"
            return 1
        fi
        sleep 0.5
    done
    systemctl --user is-active --quiet "$UNIT" || {
        WHY="$UNIT is not active after the restart"
        return 1
    }
    lines=$(journalctl --user -u "$UNIT" --since "@$since" --no-pager -o cat 2>>"$LOG") || {
        WHY="its journal could not be read (journalctl --user -u $UNIT)"
        return 1
    }
    found=$(printf '%s\n' "$lines" | grep -E 'ERROR|Traceback|Could not|Cannot add' | head -n 5) || true
    if [ -n "$found" ]; then
        WHY="its journal since the restart has these lines:"$'\n'"$found"
        return 1
    fi
    # Step 0's query: four lines, each with |1| (the columns are NOT NULL).
    lines=$(sqlite3 -init /dev/null -batch -readonly -cmd '.timeout 30000' "$DB" \
        "SELECT name, \"notnull\", dflt_value FROM pragma_table_info('ring_decode_state') WHERE name IN ('collided_by_chunk','undated_windows','far_windows','redecode_requests') ORDER BY name;" \
        2>>"$LOG") || {
        WHY="the ring_decode_state schema query could not read $DB"
        return 1
    }
    if [ "$(printf '%s\n' "$lines" | grep -cE '^[a-z_]+\|1\|')" != 4 ] || [ "$(printf '%s\n' "$lines" | wc -l)" != 4 ]; then
        WHY="the ring_decode_state schema query did not print four lines with |1|:"$'\n'"${lines:-(nothing)}"
        return 1
    fi
}

# A failure after the pull: back to the commit noted at the start, rebuilt and restarted. Never returns.
go_back() {
    local old=$1 why=$2
    printf '%s: FAILED: %s\n' "$PROG" "$why" >&2
    say "going back to $(short "$old") ..."
    if run "git checkout $(short "$old")" git -C "$REPO" checkout -q --detach "$old" && rebuild && check_service; then
        printf '%s: ROLLED BACK: the service runs %s (%s) again (health OK, journal clean, schema query OK).\n' \
            "$PROG" "$(short "$old")" "$(git -C "$REPO" log --format=%s -1)" >&2
        printf '%s: the checkout is on that commit, detached from %s. Once a fix is pushed: git -C %q checkout %q, then run update.sh again.\n' \
            "$PROG" "$BRANCH" "$REPO" "$BRANCH" >&2
        [ -z "$BACKUP_FILE" ] || printf '%s: the backup taken before the restart: %s\n' "$PROG" "$BACKUP_FILE" >&2
        printf '%s: log: %s\n' "$PROG" "$LOG" >&2
        exit 1
    fi
    printf '%s: THE ROLLBACK FAILED TOO: %s\n' "$PROG" "$WHY" >&2
    printf '%s: the service may be down. Go back by hand as docs/setup.md section 7.1 says (commit %s).\n' \
        "$PROG" "$old" >&2
    [ -z "$BACKUP_FILE" ] || printf '%s: the backup taken before the restart: %s\n' "$PROG" "$BACKUP_FILE" >&2
    printf '%s: log: %s\n' "$PROG" "$LOG" >&2
    exit 3
}

# The new code changed the schema version and then failed: the old code may not read what the migration
# wrote, so nothing is rolled back. Never returns.
stop_after_migration() {
    local old=$1 new=$2 why=$3 before=$4 after=$5
    printf '%s: FAILED: %s\n' "$PROG" "$why" >&2
    if [ "$after" = unreadable ]; then
        printf '%s: STOPPED WITHOUT A ROLLBACK: the schema version cannot be read now, so a migration may have run. The old commit\n' \
            "$PROG" >&2
    else
        printf '%s: STOPPED WITHOUT A ROLLBACK: the schema version went from %s to %s, so a migration ran. The old commit\n' \
            "$PROG" "$before" "$after" >&2
    fi
    printf '%s: may not read what it wrote. The checkout stays on %s; the service was not restarted again.\n' \
        "$PROG" "$(short "$new")" >&2
    printf '%s: the backup taken before the restart (before the migration): %s\n' "$PROG" "$BACKUP_FILE" >&2
    printf '%s: to go back, restore it as docs/disaster-restore.md says, then check out %s.\n' \
        "$PROG" "$(short "$old")" >&2
    printf '%s: log: %s\n' "$PROG" "$LOG" >&2
    exit 3
}

main "$@"
