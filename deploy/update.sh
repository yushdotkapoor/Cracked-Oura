#!/usr/bin/env bash
# Updates the running Cracked Oura server in one command, and goes back by itself if the new code breaks.
#
#   deploy/update.sh        run it as the user the cracked-oura service runs as; it updates the checkout it
#                           lives in (the one the service runs from)
#
# This is the update procedure of docs/setup.md section 7.1 (update, check, go back), in order:
#   1. refuses (exit 2, nothing changed) when: it is given an argument; it runs as root; another update.sh
#      run or a landing holds its lock, <git dir>/cracked-oura-update.lock (a landing takes it with
#      `flock -n -o <git dir>/cracked-oura-update.lock git merge --ff-only ...`; without -o, the lock would pass
#      to git and stay held by the `git gc --auto` it leaves running); a stop
#      marker is present (<git dir>/cracked-oura-update.stopped, left by an earlier run that stopped without a
#      rollback or was interrupted); the unit's WorkingDirectory is not this checkout; the checkout has changes
#      (`git status --short` prints something); HEAD is detached anywhere but at the deployed commit; or
#      `deploy/backup-data.sh --check` fails;
#   2. the way back is the DEPLOYED commit, recorded in refs/cracked-oura/deployed by every successful update
#      and rollback (then, with the schema version it ran on, as "<commit> <version>" in
#      <git dir>/cracked-oura-deployed-schema), not HEAD: a checkout fast-forwarded by hand may hold code that
#      never ran. With no record yet (the first run) it is the commit HEAD's reflog names at the moment the
#      unit last started (its ActiveEnterTimestamp); when the reflog does not reach back that far, no way back
#      is known, and the run says so;
#   3. `git pull --ff-only`. HEAD detached at the deployed commit is what a rollback leaves: then it fetches
#      first, still detached, and only after that checks out the branch recorded in refs/cracked-oura/branch
#      and fast-forwards it (`git merge --ff-only`); a failure or an interruption there goes back to the
#      deployed commit, detached. Only when HEAD is the deployed commit after that is there nothing to do (and
#      never on the first run);
#   4. updates the Python packages with `uv pip` or `pip`, whichever made backend/venv (its pyvenv.cfg has a
#      `uv = ...` line when uv made it). There is no web UI to build;
#   5. takes a backup with deploy/backup-data.sh (its exit 3, archive kept but the S3 copy failed, is a warning);
#   6. checks that HEAD is still the commit it rebuilt, writes the stop marker (removed only after a clean
#      update or rollback, so a run killed from here on leaves it), restarts the service, waits for
#      /api/health, checks that the unit is active, scans the unit's journal from the moment the restart
#      returned for ERROR, Traceback, "Could not" and "Cannot add", and runs the ring_decode_state schema query
#      (four lines, each with |1|: its four columns are NOT NULL). When /api/health never answers, the same
#      journal lines are printed with the failure, and the command that shows the whole log;
#   7. on a failure after the pull: stops the service if it was restarted, then reads the schema version. If it
#      differs from the version before the restart or from the one the deployed commit ran on, or cannot be
#      read (a migration ran or may have run), or no way back is known, it does NOT go back: it stops (exit 3),
#      says what to do when asked, and leaves the marker. Otherwise it checks out the deployed commit
#      (detached; the branch is left where the pull put it), rebuilds, restarts and checks again, and says so.
#      A rollback that fails also stops with exit 3 and the marker.
#
# The output of each step goes to a log file in $TMPDIR (default /tmp). Its path is printed when a step fails;
# the file is removed after a successful update.
#
# Exit codes:
#   0  updated (the summary names both commits and the backup), or the deployed commit is current
#   1  failed before the restart (the message says what state the checkout is in; nothing was restarted), or
#      failed and rolled back to the deployed commit
#   2  refused before anything changed
#   3  stopped WITHOUT a rollback: a migration ran, no way back is known, the rollback failed too, or the run
#      was interrupted (SIGHUP, SIGINT or SIGTERM) after the marker was written. Send the output and ask; the
#      next run refuses until the marker is removed, which is done only when asked.
#
# Overrides. The defaults are the real server's; the tests point them at a scratch checkout:
#   CRACKED_OURA_UNIT       the systemd unit (default cracked-oura): the system unit when the system manager has it
#                           loaded (deploy/systemd/system-unit.sh installs it), else the user unit
#   CRACKED_OURA_PORT       the port /api/health is asked on (default 27419)
#   CRACKED_OURA_DATA_DIR   the data directory (default ~/.local/share/CrackedOura); backup-data.sh reads it too
#   UPDATE_HEALTH_WAIT_S    how many seconds to wait for /api/health after a restart (default 60)
#   Every command (git, uv, curl, sqlite3, systemctl, journalctl, flock, timeout) is taken from PATH.

# Everything runs from main, which bash reads whole before it starts: `git pull` may replace this file.
main() {
    set -euo pipefail
    umask 077

    PROG=update
    [ $# -eq 0 ] || refuse "update.sh takes no arguments; see its header."
    # The script's real path: run through a symbolic link, the link's directory is not the checkout.
    REPO=$(dirname -- "$(dirname -- "$(realpath -e -- "${BASH_SOURCE[0]}")")")
    UNIT=${CRACKED_OURA_UNIT:-cracked-oura}
    PORT=${CRACKED_OURA_PORT:-27419}
    DATA_DIR=${CRACKED_OURA_DATA_DIR:-$HOME/.local/share/CrackedOura}
    HEALTH_WAIT_S=${UPDATE_HEALTH_WAIT_S:-60}
    PY=$REPO/backend/venv/bin/python
    DB=$DATA_DIR/oura_database.db
    HEALTH_URL=http://127.0.0.1:$PORT/api/health
    DEPLOYED_REF=refs/cracked-oura/deployed
    BRANCH_REF=refs/cracked-oura/branch
    BACKUP_FILE="" WHY="" STEP="" OLD="" NEW="" LOG="" VERSION_BEFORE="" ARMED="" MAYBE_RUNNING=""
    SERVICE="was not restarted and still runs what it ran before this update"

    [ "$(id -u)" != 0 ] || refuse "run it as the user the $UNIT service runs as, without sudo."
    [[ $PORT =~ ^[1-9][0-9]{0,4}$ ]] || refuse "CRACKED_OURA_PORT is not a port number: $PORT"
    [[ $HEALTH_WAIT_S =~ ^[0-9]+$ ]] || refuse "UPDATE_HEALTH_WAIT_S is not a number of seconds."
    [ -f "$REPO/backend/venv/pyvenv.cfg" ] && [ -x "$PY" ] || refuse "no backend/venv in $REPO (see docs/setup.md, step 1.2)."

    # --- 1. Preconditions: every one is checked before anything changes ---------------------------------
    local tool git_dir workdir dirty head return_to_branch="" first=""
    for tool in git curl sqlite3 systemctl journalctl flock timeout; do
        command -v "$tool" >/dev/null 2>&1 || refuse "$tool is not installed (or not on PATH)."
    done
    git_dir=$(git -C "$REPO" rev-parse --absolute-git-dir 2>/dev/null) || refuse "$REPO is not a git checkout."
    # A landing takes the same lock: flock -n -o <git dir>/cracked-oura-update.lock git merge --ff-only ...
    # (-o: else git's detached `git gc --auto` inherits the lock and holds it after the landing returned).
    exec 9>"$git_dir/cracked-oura-update.lock"
    flock -n 9 || refuse "another update.sh run or a landing holds the lock ($git_dir/cracked-oura-update.lock)."
    # The trap's stderr: a step run as a shell function would have the log on fd 2 while the trap fires.
    exec 8>&2
    MARKER=$git_dir/cracked-oura-update.stopped
    SCHEMA_RECORD=$git_dir/cracked-oura-deployed-schema
    if [ -e "$MARKER" ]; then
        {
            printf '%s: refused: an earlier run stopped without a rollback. Its marker %s says:\n' "$PROG" "$MARKER"
            cat -- "$MARKER"
            printf '%s: Send this output and ask. Remove it only when asked: rm %q\n' "$PROG" "$MARKER"
        } >&2
        exit 2
    fi
    # The system unit (deploy/systemd/system-unit.sh) when it is installed, else the user unit: every systemctl and
    # journalctl call below names this scope.
    # A probe that fails decides nothing: guessing --user could restart a unit that is not the one serving.
    local load
    load=$(systemctl --system show -p LoadState --value "$UNIT" 2>/dev/null) && [ -n "$load" ] ||
        refuse "systemctl --system show -p LoadState $UNIT failed, so it is not known whether $UNIT is the system" \
            "unit or the user unit; nothing was changed or restarted. Send this output and ask."
    SCOPE=--user
    [ "$load" != loaded ] || SCOPE=--system
    workdir=$(systemctl "$SCOPE" show -p WorkingDirectory --value "$UNIT" 2>/dev/null) || workdir=""
    [ -n "$workdir" ] && [ "$(realpath -m -- "$workdir")" = "$REPO" ] ||
        refuse "$UNIT does not run from this checkout ($REPO): its WorkingDirectory is '$workdir'. Run the" \
            "update.sh of the checkout the service runs from."
    dirty=$(git -C "$REPO" status --porcelain) || refuse "$REPO is not a git checkout."
    [ -z "$dirty" ] ||
        refuse "the checkout $REPO has changes (git status --short lists them). Commit or remove them first."
    head=$(git -C "$REPO" rev-parse HEAD)
    OLD=$(git -C "$REPO" rev-parse -q --verify "$DEPLOYED_REF^{commit}") || OLD=""
    if ! BRANCH=$(git -C "$REPO" symbolic-ref -q --short HEAD); then
        [ -n "$OLD" ] && [ "$head" = "$OLD" ] ||
            refuse "the checkout is detached at $(short "$head"), which is not the deployed commit. Send this" \
                "output and ask."
        BRANCH=$(git -C "$REPO" symbolic-ref -q --short "$BRANCH_REF") ||
            refuse "the checkout is detached at the deployed commit $(short "$head") (a rollback leaves it so)," \
                "but no branch is recorded to go back to. Send this output and ask."
        return_to_branch=1
    fi
    if venv_by_uv; then
        command -v uv >/dev/null 2>&1 || refuse "uv made backend/venv (its pyvenv.cfg says so), but uv is not on PATH."
    else
        "$PY" -m pip --version >/dev/null 2>&1 || refuse "backend/venv has no pip, and its pyvenv.cfg names no uv."
    fi
    LOG=$(mktemp "${TMPDIR:-/tmp}/cracked-oura-update.XXXXXX")
    if [ -z "$OLD" ]; then
        first=1
        if OLD=$(started_on); then
            say "no deployed commit is recorded yet (the first run of update.sh here): $(short "$OLD"), which" \
                "HEAD's reflog names when $UNIT last started, is taken as the way back. What the pull leaves is" \
                "rebuilt and restarted even if nothing is new."
        else
            OLD=""
            say "no deployed commit is recorded yet (the first run of update.sh here), and HEAD's reflog does not" \
                "say which commit $UNIT last started on: if this update fails, there is no way back to go to." \
                "What the pull leaves is rebuilt and restarted even if nothing is new."
        fi
    fi
    [ -z "$OLD" ] || SERVICE="was not restarted and still runs $(short "$OLD")"
    say "data directory $DATA_DIR; service $UNIT; deployed commit $(short "$OLD"); branch $BRANCH"
    run "checking the backup setup (backup-data.sh --check)" "$REPO/deploy/backup-data.sh" --check ||
        refuse "deploy/backup-data.sh --check failed, so there would be no backup to go back to. Nothing changed." \
            "See docs/setup.md step 3. Log: $LOG"

    # --- 2. Pull ----------------------------------------------------------------------------------------
    local before_pull remote
    if [ -n "$return_to_branch" ]; then
        # The branch's tip is the commit that was rolled back. A fetch changes no file, so one that fails, hangs
        # or is cut off leaves the checkout detached on the deployed commit; the checkout of the branch and its
        # fast-forward come after, are local, and go back there on a failure or a signal.
        remote=$(git -C "$REPO" config --get "branch.$BRANCH.remote") ||
            fail "$BRANCH has no upstream (git config branch.$BRANCH.remote). The checkout is still on the" \
                "deployed commit $(short "$OLD"), detached. Nothing was rebuilt or restarted."
        run "git fetch $remote" git -C "$REPO" fetch "$remote" ||
            fail "git fetch $remote failed (see the log). The checkout is still on the deployed commit" \
                "$(short "$OLD"), detached. Nothing was rebuilt or restarted."
        trap 'back_to_deployed "interrupted"' HUP INT TERM
        run "back to $BRANCH (a rollback left the checkout on $(short "$head"))" git -C "$REPO" checkout -q "$BRANCH" ||
            back_to_deployed "git checkout $BRANCH failed (see the log)"
        run "git merge --ff-only $BRANCH@{upstream}" git -C "$REPO" merge -q --ff-only "$BRANCH@{upstream}" ||
            back_to_deployed "git merge --ff-only $BRANCH@{upstream} failed (see the log)"
        trap - HUP INT TERM
    else
        before_pull=$(git -C "$REPO" rev-parse HEAD)
        if ! run "git pull --ff-only" git -C "$REPO" pull --ff-only; then
            if [ -n "$(git -C "$REPO" status --porcelain 2>/dev/null)" ]; then
                fail "git pull --ff-only failed and left the checkout half-updated (git status lists changes; it" \
                    "was clean before). Nothing was rebuilt or restarted. Put the checkout back with:" \
                    "git -C $(printf %q "$REPO") reset --hard $before_pull"
            fi
            fail "git pull --ff-only failed (see the log). Nothing was rebuilt or restarted: the service still" \
                "runs what it ran before."
        fi
    fi
    NEW=$(git -C "$REPO" rev-parse HEAD)
    if [ -z "$first" ] && [ "$NEW" = "$OLD" ]; then
        say "$(short "$OLD") is deployed and nothing is new; nothing to do."
        rm -f -- "$LOG"
        exit 0
    fi
    say "to deploy: $(git -C "$REPO" log --oneline -1)"

    # --- 3 to 5. Rebuild, backup, restart and check ------------------------------------------------------
    if ! rebuild; then
        go_back "the rebuild of $(short "$NEW") failed ($STEP)"
    fi
    if ! backup; then
        go_back "the backup failed"
    fi
    VERSION_BEFORE=$(schema_version) || VERSION_BEFORE=unreadable
    # A landing during the run (under the lock, it cannot start now) moves HEAD past what was rebuilt.
    [ "$(git -C "$REPO" rev-parse HEAD)" = "$NEW" ] ||
        fail "the checkout moved during the update; nothing was restarted; run deploy/update.sh again."
    if ! check_service; then
        # The failing service may still be migrating: stopped first, its schema version is final.
        if run "stopping $UNIT before the schema version is read" systemctl "$SCOPE" stop "$UNIT"; then
            SERVICE="is stopped (systemctl $SCOPE stop $UNIT)"
        else
            SERVICE="could not be stopped (systemctl $SCOPE stop $UNIT failed)"
        fi
        go_back "$WHY"
    fi
    record_deployed "$NEW" || true  # on a branch here: it returns 1 only for a detached HEAD
    disarm

    say "done: $(short "$OLD") → $(short "$NEW") ($(git -C "$REPO" log --format=%s -1))"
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
fail() {
    printf '%s: FAILED: %s Log: %s\n' "$PROG" "$*" "$LOG" >&2
    exit 1
}
# Back on the deployed commit, detached, as the rollback left it, after a failure or a signal between the
# checkout of the branch and its fast-forward. The checkout was clean, so -f drops only what this run changed.
back_to_deployed() {
    trap - HUP INT TERM
    if run "back to $(short "$OLD"), detached" git -C "$REPO" checkout -q -f --detach "$OLD"; then
        fail "$1. The checkout is back on the deployed commit $(short "$OLD"), detached. Nothing was rebuilt or" \
            "restarted."
    fi
    fail "$1, and going back to the deployed commit failed too. Put the checkout back with:" \
        "git -C $(printf %q "$REPO") checkout -f --detach $OLD"
}
short() {
    if [ -n "$1" ]; then git -C "$REPO" rev-parse --short "$1"; else echo unknown; fi
}

# Runs a step with its output in the log, without the lock's descriptor. Prints what it is doing; returns the
# step's status.
run() {
    local what=$1
    shift
    say "$what ..."
    printf '\n=== %s: %s\n' "$what" "$*" >>"$LOG"
    "$@" >>"$LOG" 2>&1 </dev/null 9>&-
}

# uv writes a `uv = <version>` line into the pyvenv.cfg of a venv it makes; such a venv has no pip.
venv_by_uv() { grep -qE '^[[:space:]]*uv[[:space:]]*=' "$REPO/backend/venv/pyvenv.cfg"; }

# The commit HEAD was on when the unit last started: HEAD's reflog at its ActiveEnterTimestamp. Fails when that
# is not known: no timestamp, or a reflog that starts later (git then warns and names its oldest entry, a commit
# checked out after the start).
started_on() {
    local started out
    # @<seconds since 1970>: no time zone for git to read (systemd >= 248).
    started=$(systemctl "$SCOPE" show --timestamp=unix -p ActiveEnterTimestamp --value "$UNIT" 2>/dev/null) || return 1
    [[ $started =~ ^@[0-9]+$ ]] || return 1
    out=$(LC_ALL=C git -C "$REPO" rev-parse --verify "HEAD@{$started}" 2>&1) || return 1
    printf '\n=== HEAD@{%s}: %s\n' "$started" "$out" >>"$LOG"
    [[ $out =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]] || return 1
    echo "$out"
}

# The Python packages of the commit checked out now (docs/setup.md section 7.1). On a failure
# STEP names the step.
rebuild() {
    if venv_by_uv; then
        STEP="uv pip install"
        run "installing the Python packages (uv pip)" \
            uv pip install --python "$PY" -r "$REPO/backend/requirements.txt" || return 1
    else
        STEP="pip install"
        run "installing the Python packages (pip)" "$PY" -m pip install -r "$REPO/backend/requirements.txt" ||
            return 1
    fi
}

# deploy/backup-data.sh of the new commit; BACKUP_FILE is the archive it wrote.
backup() {
    local rc=0
    run "taking a backup (backup-data.sh)" "$REPO/deploy/backup-data.sh" || rc=$?
    # 3: the archive was written and kept here; only its optional S3 copy failed. That never stops an update.
    if [ "$rc" = 3 ]; then
        say "warning: the S3 copy of the backup failed (see the log); the local backup is fine."
    elif [ "$rc" != 0 ]; then
        return 1
    fi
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

# From the first restart on, a run that does not finish must leave the stop marker: it is written before the
# restart, and removed (disarm) only after a clean update or rollback. SIGKILL leaves it too.
arm() {
    [ -z "$ARMED" ] || return 0
    MAYBE_RUNNING=${MAYBE_RUNNING:-$(short HEAD)}
    write_marker "interrupted: the run that restarted $(short HEAD) did not finish"
    trap interrupted HUP INT TERM
    ARMED=1
}
interrupted() {
    trap - HUP INT TERM
    set +e  # the terminal may be gone: a failed write must not change the exit code
    printf '%s: INTERRUPTED: the service may be stopped or running %s. Do nothing else: send this output and ask.\n' \
        "$PROG" "$MAYBE_RUNNING" >&8
    printf '%s: update.sh refuses to run until %s is removed (only when asked).\n' "$PROG" "$MARKER" >&8
    printf '%s: log: %s\n' "$PROG" "$LOG" >&8
    exit 3
}
disarm() {
    trap - HUP INT TERM
    rm -f -- "$MARKER"
    ARMED=""
}

# The unit's journal lines since $1 (epoch seconds) that say something went wrong, at most 5. Returns 1 when the
# journal cannot be read. The other arguments go before journalctl, as a command that runs it.
journal_errors() {
    local lines since=$1
    shift
    lines=$("$@" journalctl "$SCOPE" -u "$UNIT" --since "@$since" --no-pager -o cat 2>>"$LOG") || return 1
    printf '%s\n' "$lines" | grep -E 'ERROR|Traceback|Could not|Cannot add' | head -n 5 || true
}

# Restarts the unit and runs the checks of docs/setup.md section 7.1. Sets WHY on failure.
check_service() {
    local since deadline found lines
    arm
    run "restarting $UNIT" systemctl "$SCOPE" restart "$UNIT" || {
        WHY="systemctl $SCOPE restart $UNIT failed"
        return 1
    }
    # Taken when the restart has returned, so the old process's last lines (its shutdown) are not scanned.
    since=$(date +%s.%N)
    say "waiting up to ${HEALTH_WAIT_S}s for $HEALTH_URL ..."
    deadline=$((SECONDS + HEALTH_WAIT_S))
    until curl -fsS --max-time 2 "$HEALTH_URL" >>"$LOG" 2>&1; do
        if ((SECONDS >= deadline)); then
            WHY="$HEALTH_URL did not answer within ${HEALTH_WAIT_S}s"
            # The rollback is decided: a hanging journalctl must not hold it up. The scan below has no limit: a slow
            # one must not roll back a healthy update.
            found=$(journal_errors "$since" timeout 10) || found=""
            [ -z "$found" ] || WHY+="; its journal since the restart has these lines:"$'\n'"$found"
            # Not printed itself: lines outside the filter can hold the setup code.
            WHY+=$'\n'"This shows the service's whole log since then (it can hold the setup code: do not post it):"
            WHY+=$'\n'"    journalctl $SCOPE -u $UNIT --since \"@$since\" --no-pager"
            return 1
        fi
        sleep 0.5
    done
    systemctl "$SCOPE" is-active --quiet "$UNIT" || {
        WHY="$UNIT is not active after the restart"
        return 1
    }
    found=$(journal_errors "$since") || {
        WHY="its journal could not be read (journalctl $SCOPE -u $UNIT)"
        return 1
    }
    if [ -n "$found" ]; then
        WHY="its journal since the restart has these lines:"$'\n'"$found"
        return 1
    fi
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

# The deployed commit, then "<commit> <schema version it runs on>" (read after its checks passed; "unreadable"
# when it cannot be read, which stops a later rollback). The record changes only with the ref. Returns 1 only
# when no deployed commit is recorded and HEAD is detached: the next run then refuses.
record_deployed() {
    local version current
    if ! git -C "$REPO" update-ref -m "deploy/update.sh" "$DEPLOYED_REF" "$1" 2>>"$LOG"; then
        if current=$(git -C "$REPO" rev-parse -q --verify "$DEPLOYED_REF^{commit}"); then
            say "warning: could not record $(short "$1") in $DEPLOYED_REF, which still names $(short "$current"):" \
                "the next run takes that as the way back."
        elif git -C "$REPO" symbolic-ref -q HEAD >/dev/null; then
            say "warning: could not record $(short "$1") in $DEPLOYED_REF: the next run takes HEAD's reflog as the" \
                "way back."
        else
            say "warning: could not record $(short "$1") in $DEPLOYED_REF: the next run refuses (the checkout is" \
                "detached and no deployed commit is recorded): send this output and ask."
            return 1
        fi
        return 0
    fi
    version=$(schema_version) || version=unreadable
    { printf '%s %s\n' "$1" "$version" >"$SCHEMA_RECORD.tmp" && mv -f -- "$SCHEMA_RECORD.tmp" "$SCHEMA_RECORD"; } ||
        say "warning: could not write $SCHEMA_RECORD: a rollback to $(short "$1") will stop instead."
}

# The marker that makes every later run refuse until the owner, when asked, removes it. Its second line is what
# docs/setup.md section 7.1 reads back as the way back: a full commit id, or "none known".
write_marker() {
    local back=$OLD
    [ -n "$back" ] && [ "$back" != "$NEW" ] || back="none known"
    {
        printf 'stopped at %s: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1"
        printf 'deployed commit (the way back): %s\n' "$back"
        printf 'new commit: %s\n' "$NEW"
        printf 'checked out now: %s\n' "$(git -C "$REPO" rev-parse HEAD)"
        printf 'backup taken before the restart: %s\n' "${BACKUP_FILE:-none}"
        printf 'log: %s\n' "$LOG"
    } >"$MARKER" || say "warning: could not write $MARKER"
}

# A failure after the pull: back to the deployed commit, rebuilt and restarted, unless no way back is known or
# the schema moved. Never returns.
go_back() {
    local why=$1 restarted="" now recorded
    [ -n "$OLD" ] && [ "$OLD" != "$NEW" ] || no_way_back "$why"
    # The deployed commit may not read a database newer code migrated. Read with the service stopped, and
    # compared with the version before the restart and, once a deployed commit is recorded, with the version
    # it ran on: "unknown" unless the record is "<OLD> <version>". A first run has only the first compare.
    now=$(schema_version) || now=unreadable
    recorded=""
    if git -C "$REPO" rev-parse -q --verify "$DEPLOYED_REF" >/dev/null; then
        recorded=unknown
        if [[ $(cat -- "$SCHEMA_RECORD" 2>/dev/null) =~ ^([0-9a-f]{40}|[0-9a-f]{64})\ ([0-9]+|none)$ ]] &&
            [ "${BASH_REMATCH[1]}" = "$OLD" ]; then
            recorded=${BASH_REMATCH[2]}
        fi
    fi
    if [ "$now" = unreadable ] || { [ -n "$VERSION_BEFORE" ] && [ "$now" != "$VERSION_BEFORE" ]; } ||
        { [ -n "$recorded" ] && [ "$now" != "$recorded" ]; }; then
        stop_after_migration "$why" "$now" "$recorded"
    fi
    printf '%s: FAILED: %s\n' "$PROG" "$why" >&2
    say "going back to $(short "$OLD") ..."
    MAYBE_RUNNING="$(short "$NEW") or $(short "$OLD")"
    # A rollback leaves HEAD detached; the next run returns to this branch.
    git -C "$REPO" symbolic-ref "$BRANCH_REF" "refs/heads/$BRANCH" 2>>"$LOG" || true
    if ! run "git checkout $(short "$OLD")" git -C "$REPO" checkout -q --detach "$OLD"; then
        WHY="git checkout $(short "$OLD") failed"
    elif ! rebuild; then
        WHY="the rebuild of $(short "$OLD") failed ($STEP)"
    else
        restarted=1
        if check_service; then
            local next="Once a fix is pushed, run deploy/update.sh again."
            record_deployed "$OLD" ||
                next="The next run refuses (no deployed commit is recorded): send this output and ask."
            disarm
            printf '%s: ROLLED BACK: the service runs %s (%s) again (health OK, journal clean, schema query OK).\n' \
                "$PROG" "$(short "$OLD")" "$(git -C "$REPO" log --format=%s -1)" >&2
            printf '%s: the checkout is on that commit, detached; %s was left where the pull put it. %s\n' \
                "$PROG" "$BRANCH" "$next" >&2
            [ -z "$BACKUP_FILE" ] || printf '%s: the backup taken before the restart: %s\n' "$PROG" "$BACKUP_FILE" >&2
            printf '%s: log: %s\n' "$PROG" "$LOG" >&2
            exit 1
        fi
    fi
    printf '%s: THE ROLLBACK FAILED TOO: %s\n' "$PROG" "$WHY" >&2
    if [ -n "$restarted" ]; then
        printf '%s: the service may be down: it was restarted on %s and failed the checks.\n' "$PROG" "$(short "$OLD")" >&2
    else
        printf '%s: the service %s.\n' "$PROG" "$SERVICE" >&2
    fi
    printf '%s: Do nothing else: send this output and ask.\n' "$PROG" >&2
    printf '%s: going back by hand is docs/setup.md section 7.1 (deployed commit %s), only when asked.\n' "$PROG" "$OLD" >&2
    [ -z "$BACKUP_FILE" ] || printf '%s: the backup taken before the restart: %s\n' "$PROG" "$BACKUP_FILE" >&2
    write_marker "the rollback failed: $WHY"
    printf '%s: update.sh refuses to run until %s is removed (only when asked).\n' "$PROG" "$MARKER" >&2
    printf '%s: log: %s\n' "$PROG" "$LOG" >&2
    exit 3
}

# A failure with no commit to go back to: none is recorded or known, or it is the commit being deployed.
# Never returns.
no_way_back() {
    printf '%s: FAILED: %s\n' "$PROG" "$1" >&2
    if [ -z "$OLD" ]; then
        printf '%s: STOPPED WITHOUT A ROLLBACK: no earlier commit is known to go back to (none is recorded, and HEAD'\''s reflog does not say which commit %s last started on).\n' \
            "$PROG" "$UNIT" >&2
    else
        printf '%s: STOPPED WITHOUT A ROLLBACK: no earlier commit is known to go back to: %s last started on %s, the commit being deployed.\n' \
            "$PROG" "$UNIT" "$(short "$OLD")" >&2
    fi
    printf '%s: the service %s; the checkout stays on %s.\n' "$PROG" "$SERVICE" "$(short "$NEW")" >&2
    [ -z "$BACKUP_FILE" ] || printf '%s: the backup taken before the restart: %s\n' "$PROG" "$BACKUP_FILE" >&2
    printf '%s: Do nothing else: send this output and ask.\n' "$PROG" >&2
    write_marker "no way back: $1"
    printf '%s: update.sh refuses to run until %s is removed (only when asked).\n' "$PROG" "$MARKER" >&2
    printf '%s: log: %s\n' "$PROG" "$LOG" >&2
    exit 3
}

# The schema version moved (or cannot be read): the deployed commit may not read what newer code wrote, so
# nothing is rolled back. Never returns.
stop_after_migration() {
    local why=$1 now=$2 recorded=$3 restore="restore that backup (docs/disaster-restore.md)"
    printf '%s: FAILED: %s\n' "$PROG" "$why" >&2
    if [ "$now" = unreadable ]; then
        printf '%s: STOPPED WITHOUT A ROLLBACK: the schema version cannot be read now, so a migration may have run.\n' \
            "$PROG" >&2
    elif [ -n "$VERSION_BEFORE" ] && [ "$now" != "$VERSION_BEFORE" ]; then
        printf '%s: STOPPED WITHOUT A ROLLBACK: the schema version went from %s to %s, so a migration ran.\n' \
            "$PROG" "$VERSION_BEFORE" "$now" >&2
    elif [ "$recorded" = unknown ]; then
        printf '%s: STOPPED WITHOUT A ROLLBACK: the schema version the deployed commit %s ran on is not known (%s is missing, malformed or names another commit), so it may not read this database (schema version %s).\n' \
            "$PROG" "$(short "$OLD")" "$SCHEMA_RECORD" "$now" >&2
        restore="restore a backup the deployed commit ran on, which this run's may not be (docs/disaster-restore.md)"
    else
        printf '%s: STOPPED WITHOUT A ROLLBACK: the schema version is %s, but the deployed commit %s ran on %s (%s), so a migration ran since it was deployed, before this run.\n' \
            "$PROG" "$now" "$(short "$OLD")" "$recorded" "$SCHEMA_RECORD" >&2
        restore="restore a backup from before the schema left version $recorded, NOT the one this run took after that migration (docs/disaster-restore.md)"
    fi
    printf '%s: the deployed commit %s may not read what the new code wrote. The service %s; the checkout stays on %s.\n' \
        "$PROG" "$(short "$OLD")" "$SERVICE" "$(short "$NEW")" >&2
    printf '%s: the backup this run took before its restart: %s\n' "$PROG" "${BACKUP_FILE:-none}" >&2
    printf '%s: Do nothing else: send this output and ask.\n' "$PROG" >&2
    printf '%s: going back, only when asked, in this order: stop the service (systemctl %s stop %s); check out %s and rebuild it (docs/setup.md section 7.1, by hand); %s; start the service (systemctl %s start %s). Restoring first would start the NEW code on the restored database.\n' \
        "$PROG" "$SCOPE" "$UNIT" "$(short "$OLD")" "$restore" "$SCOPE" "$UNIT" >&2
    write_marker "a migration may have run: schema version ${VERSION_BEFORE:-not read} before, now $now (the deployed commit ran on ${recorded:-an unrecorded version}); $why"
    printf '%s: update.sh refuses to run until %s is removed (only when asked).\n' "$PROG" "$MARKER" >&2
    printf '%s: log: %s\n' "$PROG" "$LOG" >&2
    exit 3
}

main "$@"
