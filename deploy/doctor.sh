#!/usr/bin/env bash
# A read-only checklist of the Cracked Oura server: what is set up and what is not.
#
#   deploy/doctor.sh        run it as the user the cracked-oura service runs as
#
# One line per item:
#   [done] <item>: <reason>
#   [not done] <item>: <reason> → next: <the command or step that comes next>
# Exit code 0 when every item is done, 1 otherwise (2: refused to run).
#
# The items: the service is active; the owner password is set; access.env is there; the installed nginx
# site is what `oura-access.sh render` makes and is enabled; the device list has a device; the instance role is
# live; backup.conf is there; the backup timer is enabled; lingering is on; the last backup is under 48 hours
# old; DEST is on another filesystem than the data (docs/backup.md, "Same disk"), or ~/.ssh/authorized_keys has
# the Mac's read-only pull line for DEST (deploy/mac/pull-backups.sh --install); the DNS name in access.env
# resolves and its port answers from here; and, per ring in `cli ring status`, its state and key copies (not
# done while a reset record stands: the ring is in a re-pair; a pending key without one is a left-over, noted)
# and the age of its last upload (36 hours at most).
#
# Read-only: it changes no file's content or mode, starts, stops or reloads nothing, and never runs sudo.
# (Loading the backend's database module chmods the database to the 0600 it already has, which updates its
# ctime.) What it cannot check without root it says so, with the command to run. It prints no secret: no
# password, token, key or certificate content (the ring serial is printed, as `cli ring status` prints it).
# The backend CLI runs only when it would change nothing: when the database and the role marker exist (it
# creates the database when they do not) and have the modes it sets (0700 for the data directory, 0600 for the
# database), and without writing bytecode. The DNS check connects from this machine: a router that cannot loop a
# connection back to its own public address fails it even when phones get through.
#
# Overrides. The defaults are the real server's; the tests point them at scratch copies:
#   CRACKED_OURA_UNIT       the systemd unit (default cracked-oura; the system unit when the system manager has it,
#                           else the user unit; its timer is the user unit <unit>-backup.timer)
#   CRACKED_OURA_DATA_DIR   the data directory (default ~/.local/share/CrackedOura)
#   CRACKED_OURA_PKI_DIR    oura-access.sh's directory (default <data dir>/pki)
#   CRACKED_OURA_NGINX_ETC  where nginx's sites-available/ and sites-enabled/ are (default /etc/nginx)
#   CRACKED_OURA_NGINX_DIR  the certificate directory named in the site (default /etc/nginx/cracked-oura)
#   Every command (systemctl, loginctl, getent, timeout) is taken from PATH.
set -uo pipefail
export LC_ALL=C

REPO=$(dirname -- "$(dirname -- "$(realpath -e -- "${BASH_SOURCE[0]}")")")
UNIT=${CRACKED_OURA_UNIT:-cracked-oura}
TIMER=$UNIT-backup.timer
DATA_DIR=${CRACKED_OURA_DATA_DIR:-$HOME/.local/share/CrackedOura}
PKI_DIR=${CRACKED_OURA_PKI_DIR:-$DATA_DIR/pki}
NGINX_ETC=${CRACKED_OURA_NGINX_ETC:-/etc/nginx}
NGINX_CONF_DIR=${CRACKED_OURA_NGINX_DIR:-/etc/nginx/cracked-oura}
NGINX_SITE=$NGINX_ETC/sites-available/cracked-oura
NGINX_LINK=$NGINX_ETC/sites-enabled/cracked-oura
ACCESS=$REPO/deploy/remote-access/oura-access.sh
PY=$REPO/backend/venv/bin/python
BACKUP_MAX_AGE_S=$((48 * 3600))
UPLOAD_MAX_AGE_S=$((36 * 3600))
export CRACKED_OURA_PKI_DIR=$PKI_DIR

if [ "$(id -u)" = 0 ]; then
    echo "doctor: run it as the user the $UNIT service runs as, without sudo." >&2
    exit 2
fi

FAILED=0
done_() { printf '[done] %s: %s\n' "$1" "$2"; }
todo() {
    printf '[not done] %s: %s → next: %s\n' "$1" "$2" "$3"
    FAILED=1
}
q() { printf '%q' "$1"; }
# A command to run from the checkout, written so it can be pasted anywhere.
in_repo() { printf '(cd %s && %s)' "$(q "$REPO")" "$1"; }
CLI="backend/venv/bin/python -m backend.src.cli"
now=$(date +%s)
ago() {
    local n unit
    if (($1 < 3600)); then n=$(($1 / 60)) unit=minute; elif (($1 < 172800)); then n=$(($1 / 3600)) unit=hour; else n=$(($1 / 86400)) unit=day; fi
    if ((n == 1)); then echo "1 $unit ago"; else echo "$n ${unit}s ago"; fi
}

# The backend CLI, from the checkout, read-only as far as it goes: no bytecode, times in UTC.
cli() { (cd -- "$REPO" && PYTHONDONTWRITEBYTECODE=1 TZ=UTC "$PY" -m backend.src.cli "$@" 2>/dev/null); }

# --- The service --------------------------------------------------------------------------------------------

# The system unit (deploy/systemd/system-unit.sh) when the system manager has it, else the user unit.
# A probe that fails decides nothing (no guess at --user).
SCOPE=--user
if ! sysload=$(systemctl --system show -p LoadState --value "$UNIT" 2>/dev/null) || [ -z "$sysload" ]; then
    SCOPE=""
elif [ "$sysload" = loaded ]; then
    SCOPE=--system
fi
START="systemctl $SCOPE start $UNIT"
[ -n "$SCOPE" ] || START="the service line above"
load=""
[ -z "$SCOPE" ] || load=$(systemctl "$SCOPE" show -p LoadState --value "$UNIT" 2>/dev/null) || load=""
if [ -z "$SCOPE" ]; then
    todo service "can't tell which unit runs it: systemctl --system show failed" \
        "systemctl --system show -p LoadState --value $UNIT   # then send what it prints"
elif [ "$load" != loaded ]; then
    todo service "$UNIT is not installed" "$(in_repo "sudo deploy/systemd/system-unit.sh install")"
elif systemctl "$SCOPE" is-active --quiet "$UNIT" 2>/dev/null; then
    done_ service "$UNIT is active ($([ "$SCOPE" = --system ] && echo "sandboxed system unit" || echo "user unit"))"
else
    todo service "$UNIT is $(systemctl "$SCOPE" is-active "$UNIT" 2>/dev/null || true)" "$START"
fi

# --- The owner password -------------------------------------------------------------------------------------

# Why the backend CLI cannot run without changing something ("" when it can), and what to do about it.
cli_blocked="" cli_next=""
if [ ! -d "$DATA_DIR" ]; then
    cli_blocked="no data directory $DATA_DIR (the service makes it when it first starts)" cli_next="$START"
elif [ ! -x "$PY" ]; then
    cli_blocked="no backend/venv in $REPO, so the CLI cannot run" cli_next="see docs/setup.md, step 1.2"
elif [ "$(stat -L -c %a -- "$DATA_DIR")" != 700 ]; then
    cli_blocked="can't check: the data directory is not private, and the CLI would change that" cli_next="chmod 700 $(q "$DATA_DIR")"
fi
if [ -n "$cli_blocked" ]; then
    todo password "$cli_blocked" "$cli_next"
else
    status=$(cli status) || status=""
    case $status in
        *$'\n'"Password:         set ("*) done_ password "the owner password is set" ;;
        *"Password:         UNREADABLE"*) todo password "auth.json cannot be read, so nobody can sign in" "$(in_repo "$CLI set-password")" ;;
        *"Password:         not set"*) todo password "no password, so the CLI cannot sign in" "$(in_repo "$CLI set-password")" ;;
        *) todo password "\`cli status\` failed" "$(in_repo "$CLI status")" ;;
    esac
fi

# --- Remote access (deploy/remote-access/oura-access.sh) ----------------------------------------------------

access_init="$(q "$ACCESS") init <hostname> 27443"
install_cmd="sudo $(q "$ACCESS") install"
HOST="" PORT=""
if [ -f "$PKI_DIR/access.env" ]; then
    HOST=$(sed -n 's/^HOST=\([A-Za-z0-9.-]*\)$/\1/p' "$PKI_DIR/access.env" | head -n 1)
    PORT=$(sed -n 's/^PORT=0*\([1-9][0-9]\{0,4\}\)$/\1/p' "$PKI_DIR/access.env" | head -n 1)
    if [ -n "$HOST" ] && [ -n "$PORT" ]; then
        done_ access.env "remote access is set up for $HOST:$PORT"
    else
        todo access.env "$PKI_DIR/access.env has no valid HOST or PORT" "$(q "$ACCESS") list   # says what is wrong"
        HOST="" PORT=""
    fi
else
    todo access.env "no $PKI_DIR/access.env: remote access is not set up" "$access_init"
fi

if [ -z "$HOST" ]; then
    todo "nginx site" "needs access.env first" "$access_init"
elif ! rendered=$("$ACCESS" render "$PORT" "$NGINX_CONF_DIR" 2>/dev/null); then
    todo "nginx site" "oura-access.sh render failed" "$(q "$ACCESS") render $PORT $(q "$NGINX_CONF_DIR")"
elif [ ! -e "$NGINX_SITE" ]; then
    todo "nginx site" "$NGINX_SITE is not installed" "$install_cmd"
elif [ ! -r "$NGINX_SITE" ]; then
    todo "nginx site" "can't check without sudo ($NGINX_SITE is not readable)" \
        "$(q "$ACCESS") render $PORT $(q "$NGINX_CONF_DIR") | sudo diff - $(q "$NGINX_SITE")"
elif [ "$(cat -- "$NGINX_SITE")" != "$rendered" ]; then
    todo "nginx site" "$NGINX_SITE differs from what oura-access.sh render makes now" "$install_cmd"
elif [ ! -e "$NGINX_LINK" ]; then
    todo "nginx site" "the site is installed but not enabled ($NGINX_LINK is missing)" "$install_cmd"
else
    done_ "nginx site" "$NGINX_SITE matches oura-access.sh render and is enabled"
fi

if [ -z "$HOST" ]; then
    todo devices "needs access.env first" "$access_init"
else
    # `list` prints "Devices:" and then one "  <name> (expires ...)" line per device, or "  (none)".
    devices=$("$ACCESS" list 2>/dev/null | sed -n '/^Devices:$/,$p' | sed -n 's/^  \([a-z0-9][a-z0-9-]*\) (expires.*/\1/p' |
        tr '\n' ' ')
    if [ -n "$devices" ]; then
        done_ devices "on the device list: ${devices% }"
    else
        todo devices "no device on the list, so nobody can connect" "$(q "$ACCESS") add-device <name>"
    fi
fi

# --- The instance role --------------------------------------------------------------------------------------

# As ring/role.py reads the marker: a regular file (a symbolic link is refused, a FIFO would block the read) of
# at most 64 bytes, no NUL, holding live or scratch with only ASCII whitespace around it.
role="" marker=$DATA_DIR/instance_role ws=$' \t\n\r\v\f'
if [ -e "$marker" ] || [ -L "$marker" ]; then
    if [ -L "$marker" ] || [ ! -f "$marker" ] || [ ! -r "$marker" ] || ! size=$(LC_ALL=C wc -c <"$marker" 2>/dev/null); then
        holds="cannot be read"
    elif ((size > 64)) || [ "$(LC_ALL=C tr -cd '\000' <"$marker" | wc -c)" != 0 ]; then
        holds="is malformed (more than 64 bytes, or a NUL byte)"
    else
        raw=$(cat -- "$marker")
        word=${raw#"${raw%%[!"$ws"]*}"}
        word=${word%"${word##*[!"$ws"]}"}
        if [[ $raw =~ ^[$ws]*(live|scratch)[$ws]*$ ]]; then role=${BASH_REMATCH[1]}; fi
        holds="holds '$(printf '%s' "${word:0:40}" | tr -c '[:alnum:] ._()-' '?')'"
    fi
    if [ "$role" = live ]; then
        done_ role "the instance role is live"
    elif [ -n "${CRACKED_OURA_DATA_DIR-}" ]; then
        todo role "the role marker of $DATA_DIR $holds, not live; that is CRACKED_OURA_DATA_DIR's directory" \
            "unset CRACKED_OURA_DATA_DIR and run deploy/doctor.sh again; if this is the live data directory, see docs/setup.md section 5.1"
    else
        todo role "the role marker of $DATA_DIR $holds, not live (it is permanent)" "see docs/setup.md section 5.1; do not run init-role"
    fi
else
    todo role "no instance role (permanent once set: docs/setup.md section 5.1)" "$(in_repo "$CLI ring init-role live")"
fi

# --- Backups (deploy/backup-data.sh, docs/backup.md) --------------------------------------------------------

if [ -f "$DATA_DIR/backup.conf" ]; then
    done_ backup.conf "$DATA_DIR/backup.conf is there"
else
    todo backup.conf "no $DATA_DIR/backup.conf" "docs/setup.md step 3"
fi

timer_install="mkdir -p ~/.config/systemd/user && for u in cracked-oura-backup.service cracked-oura-backup.timer; do sed \"s|@REPO@|\$PWD|g\" deploy/systemd/\$u > ~/.config/systemd/user/\$u; done && systemctl --user daemon-reload && systemctl --user enable --now $TIMER"
enabled=$(systemctl --user is-enabled "$TIMER" 2>/dev/null) || true
case $enabled in
    enabled) done_ "backup timer" "$TIMER is enabled" ;;
    "" | not-found) todo "backup timer" "$TIMER is not installed" "$(in_repo "$timer_install")" ;;
    *) todo "backup timer" "$TIMER is $enabled" "systemctl --user enable --now $TIMER" ;;
esac

linger=$(loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null) || linger=""
if [ "$linger" = yes ]; then
    done_ linger "lingering is on: the service and the timer run while you are logged out"
else
    todo linger "lingering is off: systemd stops the service and the timer when your last session ends" \
        "sudo loginctl enable-linger $(id -un)"
fi

# A path as backup-data.sh reads DEST: ~ and ~/... are $HOME; then made absolute and normalised (nothing need exist).
# shellcheck disable=SC2088 # the ~ here is the literal text of the setting, expanded by hand
norm_path() {
    local p=$1
    case $p in "~") p=$HOME ;; "~/"*) p=$HOME/${p:2} ;; esac
    realpath -m -- "$p" 2>/dev/null
}

# True when ~/.ssh/authorized_keys has the line deploy/mac/pull-backups.sh --install prints for this server: a key
# with the option `restrict` and the forced command `rrsync -ro <DEST of backup.conf>`. Only reads; prints nothing,
# so no key reaches the output. Sets PULL_ARG, what --install needs after <server>: nothing for the default DEST,
# else " <DEST>"; and PULL_PLAIN="" when DEST fails pull-backups.sh's own check (letters, digits, . _ / ~ -, no ..,
# starting with / or ~/).
# shellcheck disable=SC2088 # backup-data.sh's default DEST, as text
mac_pull_line() {
    local keys=$HOME/.ssh/authorized_keys dest="~/backups/cracked-oura" line value="" options want
    if [ -r "$DATA_DIR/backup.conf" ]; then
        value=$(sed -n 's/^[[:space:]]*DEST[[:space:]]*=[[:space:]]*\(.*[^[:space:]]\)[[:space:]]*$/\1/p' "$DATA_DIR/backup.conf" |
            head -n 1)
        if [[ $value =~ ^\"(.*)\"$ ]] || [[ $value =~ ^\'(.*)\'$ ]]; then value=${BASH_REMATCH[1]}; fi
    fi
    PULL_ARG="" PULL_PLAIN=1
    [ -z "$value" ] || [ "$value" = "$dest" ] || PULL_ARG=" $(q "$value")"
    case $value in *[!A-Za-z0-9._/~-]* | *..*) PULL_PLAIN="" ;; esac
    case $value in "" | /* | "~/"*) ;; *) PULL_PLAIN="" ;; esac
    [ -z "$value" ] || dest=$value
    [ -f "$keys" ] && [ -r "$keys" ] || return 1
    want=$(norm_path "$dest") || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        # <options> <key type> <key> [comment]: the options are what comes before the key type.
        [[ $line =~ ^(.*[^[:space:]])[[:space:]]+(ssh-[a-z0-9-]+|ecdsa-[a-z0-9-]+|sk-[a-z0-9@.-]+)[[:space:]]+[A-Za-z0-9+/]+=* ]] ||
            continue
        options=${BASH_REMATCH[1]}
        [[ $options =~ (^|,)restrict(,|$) ]] || continue
        [[ $options =~ (^|,)command=\"([^\"]*)\"(,|$) ]] || continue
        [[ ${BASH_REMATCH[2]} =~ ^([^[:space:]]*/)?rrsync[[:space:]]+-ro[[:space:]]+([^[:space:]]+)$ ]] || continue
        [ "$(norm_path "${BASH_REMATCH[2]}")" = "$want" ] && return 0
    done <"$keys"
    return 1
}

backup_now="$(q "$REPO/deploy/backup-data.sh")"
status_file=$DATA_DIR/backup_status.json
last_ok=""
[ -f "$status_file" ] && last_ok=$(sed -n 's/.*"last_ok_at_ms": *\([0-9]\{1,15\}\).*/\1/p' "$status_file" | head -n 1)
if [ -z "$last_ok" ]; then
    todo "last backup" "no successful backup is recorded" "$backup_now"
    todo "backup disk" "no successful backup is recorded" "$backup_now"
else
    age=$((now - last_ok / 1000))
    if ((age <= BACKUP_MAX_AGE_S)); then
        done_ "last backup" "$(ago "$age")"
    else
        todo "last backup" "$(ago "$age"), more than 48 hours" "$backup_now   # then: journalctl --user -u ${TIMER%.timer}"
    fi
    if grep -q '"dest_same_filesystem": *false' "$status_file"; then
        done_ "backup disk" "the archives are on another filesystem than the data"
    elif mac_pull_line; then
        done_ "backup disk" "same filesystem as the data, but the archives are copied off this machine by the Mac's daily pull (its line in ~/.ssh/authorized_keys: found); check its last run on the Mac"
    elif [ -z "$PULL_PLAIN" ]; then
        todo "backup disk" "the archives are on the same filesystem as the data, so one disk failure loses both (the Mac's pull line in ~/.ssh/authorized_keys: not found)" \
            "the Mac's pull (deploy/mac/pull-backups.sh) needs DEST in backup.conf made of plain path characters (letters, digits, . _ / ~ -, no ..), starting with / or ~/; change DEST, then run deploy/doctor.sh again"
    else
        todo "backup disk" "the archives are on the same filesystem as the data, so one disk failure loses both (the Mac's pull line in ~/.ssh/authorized_keys: not found)" \
            "on the Mac, run deploy/mac/pull-backups.sh --install <server>$PULL_ARG, then add the line it prints to ~/.ssh/authorized_keys on this server"
    fi
fi

# --- The address the phones use -----------------------------------------------------------------------------

# True when a TCP connection to address $1, port $2 opens within 5 seconds. Nothing is sent.
# shellcheck disable=SC2016 # $1 and $2 are the inner bash's own arguments
answers() { timeout 5 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$1" "$2" 2>/dev/null; }

if [ -z "$HOST" ]; then
    todo "remote address" "needs access.env first" "$access_init"
else
    # IPv4 only: the nginx site listens on IPv4.
    addr=$(getent ahostsv4 "$HOST" 2>/dev/null | awk '{ print $1; exit }') || addr=""
    if [ -z "$addr" ]; then
        todo "remote address" "$HOST does not resolve" "point $HOST at this network's public IPv4 address (the router's dynamic DNS), then: getent ahostsv4 $HOST"
    elif answers "$addr" "$PORT"; then
        done_ "remote address" "$HOST resolves and port $PORT answers"
    else
        todo "remote address" "$HOST resolves, but port $PORT does not answer from here" \
            "forward TCP $PORT on the router to this machine and check nginx: systemctl status nginx"
    fi
fi

# --- The ring (cli ring status) -----------------------------------------------------------------------------

ring_missing=""
for f in oura_database.db instance_role; do
    [ -f "$DATA_DIR/$f" ] || ring_missing="$ring_missing $f"
done
if [ -n "$cli_blocked" ]; then
    todo ring "$cli_blocked" "$cli_next"
    todo "last upload" "no ring status" "$cli_next"
elif [ "$role" != live ]; then
    todo ring "no ring status without the role live" "the role line above"
    todo "last upload" "no ring status without the role live" "the role line above"
elif [ -n "$ring_missing" ]; then
    todo ring "the data directory has no${ring_missing} yet (the service writes them)" "$START"
    todo "last upload" "no ring status" "$START"
elif [ "$(stat -L -c %a -- "$DATA_DIR/oura_database.db")" != 600 ]; then
    todo ring "can't check: the database is not private, and the CLI would change that" "chmod 600 $(q "$DATA_DIR/oura_database.db")"
    todo "last upload" "no ring status" "chmod 600 $(q "$DATA_DIR/oura_database.db")"
elif ! ring_status=$(cli ring status); then
    todo ring "\`cli ring status\` failed" "$(in_repo "$CLI ring status")"
    todo "last upload" "no ring status" "$(in_repo "$CLI ring status")"
else
    serial="" state="" key="" upload="" reset="" repair="" pending="" escrowed_by="" pending_fp="" rings=0
    # A reset record and a pending key (amendment 29 section 7.1) are found by their line's label alone, so a
    # change in the sentence never hides a re-pair; the phone and fingerprint named in it are used only when they
    # parse.
    repair_re='to be set up again on ([a-z0-9][a-z0-9-]*); not yet confirmed'
    escrowed_re='^  pending key +A new key escrowed by ([a-z0-9][a-z0-9-]*) at '
    pending_fp_re='\(fingerprint ([0-9a-f]{16})\)'
    # One ring block: "Ring <serial>: <state>", then indented lines, among them "  key ...", "  last upload ...",
    # and, in a re-pair, "  reset ..." and "  pending key ...".
    ring_lines() {
        [ -n "$serial" ] || return 0
        rings=$((rings + 1))
        local label="ring $serial" why="" note=""
        # A pending key without a reset record is a left-over (audit 1 F3): the key is judged as usual, with a note.
        [ -n "$pending" ] && note="; a left-over pending key${pending_fp:+ (fingerprint $pending_fp)} stays until the next re-pair replaces it"
        case $state in
            ended*) done_ "$label" "ended (its uploads stay stored)"; return 0 ;;
            authorised* | registered*)
                if [ -n "$reset" ]; then
                    # A reset record: the ring is in a re-pair, so its key is never reported as fine.
                    local phone=${repair:-$escrowed_by}
                    why="a reset is recorded${repair:+, to be set up again on $repair}"
                    [ -n "$pending" ] && why="$why; a new key${escrowed_by:+ escrowed by $escrowed_by} is not proven on the ring yet"
                    todo "$label" "${state%%[ ,]*}; in a re-pair: $why" \
                        "finish setting it up on ${phone:-the phone that \`cli ring status\` names} (Ring tab)${reset:+; only if the record is wrong: $(in_repo "$CLI ring mark-reset $serial --clear")}"
                elif [[ $state == authorised* ]]; then
                    todo "$label" "authorised, not registered yet$note" "run the wizard on the app's Ring tab (docs/setup.md step 6)"
                else
                    case $key in
                        *"2 of 2 copies confirmed"*"; proven on the ring")
                            done_ "$label" "registered; key: 2 of 2 copies confirmed, proven on the ring$note" ;;
                        *"of 2 copies confirmed (offline copy not confirmed)"*)
                            todo "$label" "registered; the key's offline copy is not confirmed$note" "$(in_repo "$CLI ring confirm-key $serial")" ;;
                        *"of 2 copies confirmed"*)
                            todo "$label" "registered; the key is not yet proven on the ring$note" "sync the ring in the app; its next connection proves the key" ;;
                        *unknown*)
                            todo "$label" "registered; ring_keys.json cannot be read$note" "docs/disaster-restore.md" ;;
                        *)
                            todo "$label" "registered; no key is stored on this server$note" "finish the wizard on the app's Ring tab (docs/setup.md step 6)" ;;
                    esac
                fi ;;
            *) todo "$label" "state unknown: ${state:0:40}" "$(in_repo "$CLI ring status")" ;;
        esac
        case $state in registered*) ;; *) return 0 ;; esac
        local when at
        when=${upload%% by *}
        if [ "$upload" = none ] || ! at=$(date -d "$when" +%s 2>/dev/null); then
            todo "last upload $serial" "none yet" "sync the ring in the app"
        elif ((now - at <= UPLOAD_MAX_AGE_S)); then
            done_ "last upload $serial" "$(ago "$((now - at))")"
        else
            todo "last upload $serial" "$(ago "$((now - at))"), more than 36 hours" "open the app and sync the ring"
        fi
    }
    while IFS= read -r line; do
        if [[ $line =~ ^Ring\ ([A-Za-z0-9]{1,32}):\ (.*)$ ]]; then
            ring_lines
            serial=${BASH_REMATCH[1]} state=${BASH_REMATCH[2]} key="" upload="" reset="" repair="" pending="" escrowed_by="" pending_fp=""
        elif [[ $line =~ ^\ \ reset\ allowed\  ]]; then
            :  # a reset permission: the ring is not reset yet
        elif [[ $line =~ ^\ \ reset\  ]]; then
            reset=1 repair=""
            [[ $line =~ $repair_re ]] && repair=${BASH_REMATCH[1]}
        elif [[ $line =~ ^\ \ pending\ key\  ]]; then
            pending=1 escrowed_by="" pending_fp=""
            [[ $line =~ $escrowed_re ]] && escrowed_by=${BASH_REMATCH[1]}
            [[ $line =~ $pending_fp_re ]] && pending_fp=${BASH_REMATCH[1]}
        elif [[ $line =~ ^\ \ key\ +(.*)$ ]]; then
            key=${BASH_REMATCH[1]}
        elif [[ $line =~ ^\ \ last\ upload\ +(.*)$ ]]; then
            upload=${BASH_REMATCH[1]}
        elif [[ $line =~ ^[^\ ] ]]; then
            ring_lines
            serial=""
        fi
    done <<<"$ring_status"
    ring_lines
    if [ "$rings" = 0 ]; then
        todo ring "no ring is authorised" "$(in_repo "$CLI ring authorise <serial>")   # docs/setup.md section 6.1"
        todo "last upload" "no ring" "the ring line above"
    fi
fi

exit "$FAILED"
