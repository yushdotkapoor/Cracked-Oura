#!/usr/bin/env bash
# Runs the Cracked Oura backend as a sandboxed systemd SYSTEM unit, as the owner (docs/setup.md, step 1.4).
#
#   sudo deploy/systemd/system-unit.sh install   render cracked-oura.system.service with this checkout, the owner
#                                                (the user who ran sudo) and the owner's data directory into
#                                                /etc/systemd/system/cracked-oura.service; install the polkit rule
#                                                that lets the owner (only) start, stop and restart it without a
#                                                password; enable and start it; wait for /api/health
#   sudo deploy/systemd/system-unit.sh check     the proof: its mounts (checkout and Python read-only, data
#                                                directory read-write, PKI and /run/user inaccessible), a write
#                                                test inside its namespace as the owner, and its exposure score
#   sudo deploy/systemd/system-unit.sh remove    stop, disable and delete the unit and the rule; then the owner
#                                                re-enables the user unit (it prints the line)
#   deploy/systemd/system-unit.sh render         print the unit install would write (no root needed)
#
# install refuses (exit 2, nothing changed) when: not run through sudo by a user other than root; the user unit
# is still enabled; something other than this system unit listens on port 27419 (the user unit still runs?);
# there is no /etc/polkit-1/rules.d; a path has a character other than A-Z a-z 0-9 . _ / + @ - (systemd would
# read it); the venv is missing; the data directory belongs to someone else. The data directory comes from
# CRACKED_OURA_DATA_DIR (pass it as sudo VAR=value), else <owner's home>/.local/share/CrackedOura; the PKI
# directory from CRACKED_OURA_PKI_DIR, else <data dir>/pki. Run again, install re-renders the unit and restarts
# it. Exit 1: started but /api/health never answered, or a check failed. It prints no secret.
set -euo pipefail
umask 022
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C

PROG=system-unit
UNIT=cracked-oura
PORT=27419
REPO=$(dirname -- "$(dirname -- "$(dirname -- "$(realpath -e -- "${BASH_SOURCE[0]}")")")")
TEMPLATE=$REPO/deploy/systemd/cracked-oura.system.service
RULE_TEMPLATE=$REPO/deploy/systemd/cracked-oura.polkit.rules
UNIT_FILE=/etc/systemd/system/$UNIT.service
RULES_DIR=/etc/polkit-1/rules.d
RULE_FILE=$RULES_DIR/50-$UNIT.rules
HEALTH_WAIT_S=60

say() { printf '%s: %s\n' "$PROG" "$*"; }
refuse() {
    printf '%s: refused: %s\n' "$PROG" "$*" >&2
    exit 2
}
need_root() { [ "$(id -u)" = 0 ] || refuse "run it with sudo: sudo deploy/systemd/system-unit.sh $1"; }
# Characters systemd reads as nothing but a path (no spaces, quotes, % specifiers or backslashes).
plain() { [[ $1 =~ ^/[A-Za-z0-9._/+@-]*$ ]] || refuse "$2 has a character systemd would read: $1"; }

# The owner (who ran sudo, or who runs render) and the paths the unit names.
owner() {
    if [ "$(id -u)" = 0 ]; then
        OWNER=${SUDO_USER:-}
        [ -n "$OWNER" ] && [ "$OWNER" != root ] ||
            refuse "run it with sudo as the owner (the user the service runs as), not as root."
    else
        OWNER=$(id -un)
    fi
    GROUP=$(id -gn -- "$OWNER")
    OWNER_HOME=$(getent passwd -- "$OWNER" | cut -d: -f6)
    DATA_DIR=${CRACKED_OURA_DATA_DIR:-$OWNER_HOME/.local/share/CrackedOura}
    DATA_DIR=$(realpath -m -- "$DATA_DIR")
    PKI_DIR=$(realpath -m -- "${CRACKED_OURA_PKI_DIR:-$DATA_DIR/pki}")
    local cfg=$REPO/backend/venv/pyvenv.cfg home
    [ -f "$cfg" ] && [ -x "$REPO/backend/venv/bin/python" ] ||
        refuse "no backend/venv in $REPO (see docs/setup.md, step 1.2)."
    # The venv's python links to a base interpreter; its prefix (home = <prefix>/bin) has the standard library.
    home=$(sed -n 's/^[[:space:]]*home[[:space:]]*=[[:space:]]*//p' "$cfg" | tail -n 1)
    [ -n "$home" ] || refuse "$cfg has no home line."
    PYTHON_HOME=$(realpath -m -- "$home")
    [ "$(basename -- "$PYTHON_HOME")" != bin ] || PYTHON_HOME=$(dirname -- "$PYTHON_HOME")
    # Only a prefix under a home must be bound: the rest of the system stays readable (ProtectSystem=strict).
    case $PYTHON_HOME in /home/* | /root/*) ;; *) PYTHON_HOME="" ;; esac
    plain "$REPO" "the checkout path"
    plain "$DATA_DIR" "the data directory"
    plain "$PKI_DIR" "the PKI directory"
    [ -z "$PYTHON_HOME" ] || plain "$PYTHON_HOME" "the Python prefix"
    [[ $OWNER =~ ^[a-z_][a-z0-9_-]*$ ]] || refuse "the user name $OWNER has a character systemd or polkit would read."
    [[ $GROUP =~ ^[a-z_][a-z0-9_-]*$ ]] || refuse "the group name $GROUP has a character systemd would read."
}

render() {
    sed -e "s|@REPO@|$REPO|g" -e "s|@USER@|$OWNER|g" -e "s|@GROUP@|$GROUP|g" -e "s|@DATA_DIR@|$DATA_DIR|g" \
        -e "s|@PKI_DIR@|$PKI_DIR|g" -e "s|@PYTHON_HOME@|$PYTHON_HOME|g" -- "$TEMPLATE"
}

listening() { [ -n "$(ss -Hltn "sport = :$PORT")" ]; }
# Every process listening on the port is in this unit's control group: install runs again over itself.
held_by_this_unit() {
    local cg pids pid
    cg=$(systemctl show -p ControlGroup --value "$UNIT")
    pids=$(ss -Hltnp "sport = :$PORT" | grep -o 'pid=[0-9]*' | cut -d= -f2 | sort -u)
    [ -n "$cg" ] && [ -n "$pids" ] || return 1
    for pid in $pids; do
        grep -qxF "0::$cg" "/proc/$pid/cgroup" || return 1
    done
}

install_unit() {
    need_root install
    owner
    [ ! -e "$OWNER_HOME/.config/systemd/user/default.target.wants/$UNIT.service" ] ||
        refuse "the user unit is still enabled. First, as $OWNER without sudo: systemctl --user disable --now $UNIT"
    if listening && ! held_by_this_unit; then
        refuse "something other than the system unit $UNIT listens on port $PORT. If it is the user unit, as" \
            "$OWNER without sudo: systemctl --user disable --now $UNIT. Otherwise see what it is with:" \
            "sudo ss -ltnp 'sport = :$PORT'"
    fi
    [ -d "$RULES_DIR" ] || refuse "there is no $RULES_DIR (polkit with JavaScript rules is not installed); nothing" \
        "was changed."
    if [ -e "$DATA_DIR" ]; then
        [ "$(stat -c %U -- "$DATA_DIR")" = "$OWNER" ] || refuse "$DATA_DIR does not belong to $OWNER."
    else
        runuser -u "$OWNER" -- mkdir -p -m 700 -- "$DATA_DIR"
    fi
    local tmp
    tmp=$(mktemp)
    render >"$tmp"
    install -m 644 -o root -g root -- "$tmp" "$UNIT_FILE"
    sed "s|@USER@|$OWNER|g" -- "$RULE_TEMPLATE" >"$tmp"
    install -m 644 -o root -g root -- "$tmp" "$RULE_FILE"
    rm -f -- "$tmp"
    say "wrote $UNIT_FILE and $RULE_FILE"
    systemctl daemon-reload
    systemctl enable "$UNIT"
    # restart: starts it, or runs a unit installed earlier with what was just written.
    systemctl restart "$UNIT"
    say "waiting up to ${HEALTH_WAIT_S}s for http://127.0.0.1:$PORT/api/health ..."
    local deadline=$((SECONDS + HEALTH_WAIT_S))
    until curl -fsS --max-time 2 -o /dev/null "http://127.0.0.1:$PORT/api/health"; do
        if ((SECONDS >= deadline)); then
            say "FAILED: /api/health did not answer within ${HEALTH_WAIT_S}s. Next, run these two and send what" \
                "they print (the log can hold the setup code: do not post it publicly):"
            say "    systemctl status $UNIT --no-pager"
            say "    journalctl -u $UNIT -n 50 --no-pager"
            say "to go back to the user unit: sudo deploy/systemd/system-unit.sh remove, then (without sudo)" \
                "systemctl --user enable --now $UNIT"
            exit 1
        fi
        sleep 1
    done
    say "done: $UNIT runs as $OWNER in the system manager; /api/health answers."
    say "the proof: sudo deploy/systemd/system-unit.sh check"
}

check_unit() {
    need_root check
    [ -f "$UNIT_FILE" ] || refuse "$UNIT_FILE is not installed."
    local pid uid gid repo data pki ok=0 probe=.system-unit-check line mp
    pid=$(systemctl show -p MainPID --value "$UNIT")
    [ "${pid:-0}" != 0 ] || refuse "$UNIT is not running (systemctl status $UNIT)."
    repo=$(systemctl show -p WorkingDirectory --value "$UNIT")
    data=$(sed -n 's/^BindPaths=//p' "$UNIT_FILE")
    pki=$(sed -n 's/^InaccessiblePaths=-\([^ ]*\) .*/\1/p' "$UNIT_FILE")
    uid=$(stat -c %u -- "/proc/$pid") gid=$(stat -c %g -- "/proc/$pid")
    say "$UNIT: MainPID $pid, uid $uid ($(id -nu -- "$uid")), $(systemctl is-active "$UNIT")"
    say "mounts in its namespace (mount point, options):"
    while read -r line; do
        mp=$(cut -d' ' -f5 <<<"$line")
        case $mp in "$repo" | "$data" | "$pki" | /run/user | /home | /root | /tmp) printf '    %s %s\n' "$mp" "$(cut -d' ' -f6 <<<"$line")" ;; esac
    done <"/proc/$pid/mountinfo"
    # As the owner, inside the service's mount namespace: what the service itself could do.
    inside() { nsenter -t "$pid" -m -S "$uid" -G "$gid" -- "$@" 2>/dev/null; }
    if inside touch -- "$repo/$probe"; then
        say "FAILED: the checkout is writable from the service"
        inside rm -f -- "$repo/$probe"
        ok=1
    else
        say "ok: touch $repo/$probe fails (read-only)"
    fi
    if inside touch -- "$data/$probe" && inside rm -f -- "$data/$probe"; then
        say "ok: touch $data/$probe works (read-write)"
    else
        say "FAILED: the data directory is not writable from the service"
        ok=1
    fi
    if inside ls -- "$pki" >/dev/null; then
        say "FAILED: the PKI directory $pki is readable from the service"
        ok=1
    else
        say "ok: ls $pki fails (inaccessible)"
    fi
    if inside ls -- /run/user >/dev/null; then
        say "FAILED: /run/user is readable from the service"
        ok=1
    else
        say "ok: ls /run/user fails (inaccessible)"
    fi
    say "exposure: $(systemd-analyze security --no-pager "$UNIT" | tail -n 1)"
    exit "$ok"
}

remove_unit() {
    need_root remove
    systemctl disable --now "$UNIT" 2>/dev/null || true
    rm -f -- "$UNIT_FILE" "$RULE_FILE"
    systemctl daemon-reload
    say "removed $UNIT_FILE and $RULE_FILE; the system unit is stopped."
    say "now, as ${SUDO_USER:-the owner} without sudo: systemctl --user enable --now $UNIT"
}

# Sourced (the tests do, to stand in for root's commands): define the functions only.
[[ ${BASH_SOURCE[0]} == "$0" ]] || return 0
case ${1:-} in
    install) install_unit ;;
    check) check_unit ;;
    remove) remove_unit ;;
    render) owner && render ;;
    *) refuse "usage: sudo deploy/systemd/system-unit.sh install | check | remove (or render, without sudo)" ;;
esac
