#!/bin/bash
# Pulls the server's encrypted backup archives to this Mac once a day (docs/backup.md, step 6).
#
#   deploy/mac/pull-backups.sh --install <server> [<backup dir on the server>]
#   deploy/mac/pull-backups.sh --uninstall
#   deploy/mac/pull-backups.sh --run <rsync> <server>      what the daily job runs
#
# <server> is what you type after ssh to reach the server: user@host, or a Host of your ~/.ssh/config.
# <backup dir on the server> is backup.conf's DEST there: ~/backups/cracked-oura unless you changed it.
#
# --install
#   1. makes a dedicated key, ~/.ssh/cracked-oura-backups (ed25519, no passphrase: the job runs unattended),
#      unless it exists;
#   2. prints ONE line for ~/.ssh/authorized_keys on the server. It lets this key run nothing but
#      `rrsync -ro <backup dir>`: rsync, read-only, of that directory alone; no shell, no forwarding;
#   3. waits until you have added it, checks that the server lets this key run nothing else, and pulls once
#      (ssh may ask you to confirm the server's host key);
#   4. installs a launchd agent, ~/Library/LaunchAgents/org.crackedoura.pull-backups.plist, that pulls daily
#      at 09:00, or when the Mac wakes if it slept through that time. It runs a copy of this script kept in
#      ~/Library/Application Support/CrackedOura, with the rsync first on your PATH now (brew install rsync
#      for a current one, then --install again).
# Each pull copies new archives (cracked-oura-<time>.tar.gpg, nothing else) into ~/CrackedOuraBackups and
# never changes or deletes one already there (rsync --ignore-existing); names starting with "." (a backup still
# being written) are skipped. Before each daily pull the job checks again that the server runs nothing but
# rrsync for this key, and stops if it does. A daily pull that fails three times, a minute apart, or that
# check, shows a macOS notification. Its log is ~/Library/Logs/cracked-oura-pull-backups.log.
# --uninstall removes the agent and the copy of this script. The key and the server's authorized_keys line
# stay: delete that line on the server to revoke the key.
# Exit code: 0 done, 1 failed, 2 wrong usage (or this bash cannot parse the script).
# Written for macOS's /bin/bash 3.2: no associative arrays, no mapfile, no ${x,,}.

# The whole file is parsed before anything runs (bash reads a script one command at a time).
"$BASH" -n "$0" || { echo "pull-backups: this bash ($BASH_VERSION) cannot parse $0; nothing was changed." >&2; exit 2; }

set -u
umask 077
export LC_ALL=C

LABEL=org.crackedoura.pull-backups
KEY=$HOME/.ssh/cracked-oura-backups
LOCAL_DIR=$HOME/CrackedOuraBackups
SUPPORT="$HOME/Library/Application Support/CrackedOura"
JOB_SCRIPT=$SUPPORT/pull-backups.sh
PLIST=$HOME/Library/LaunchAgents/$LABEL.plist
LOG=$HOME/Library/Logs/cracked-oura-pull-backups.log
# backup-data.sh's default DEST, as the server's shell expands it.
# shellcheck disable=SC2088
DEFAULT_DIR='~/backups/cracked-oura'

die() {
    echo "pull-backups: $*" >&2
    exit 1
}
usage() {
    sed -n '4,6p' "$0" | sed 's/^# \{0,1\}//' >&2
    exit 2
}

# The server name goes on ssh's command line and into the plist: no option, no quote, no markup.
check_server() {
    case $1 in
    "" | -* | *[!A-Za-z0-9._@-]*) die "the server must look like user@host or a Host name (letters, digits, . _ - @): '$1'" ;;
    esac
}

# pull <rsync> <server> <more ssh options, or "">: new archives into ~/CrackedOuraBackups, as docs/backup.md's
# rsync. rrsync on the server serves the backup directory as the root, hence "./". Only archive names come
# over: should ssh ever log in with another key, "./" would be the whole home folder.
pull() {
    rsync_bin=$1 server=$2
    mkdir -p "$LOCAL_DIR" || return 1
    chmod 700 "$LOCAL_DIR" || return 1
    "$rsync_bin" -a --ignore-existing --exclude '.*' --include 'cracked-oura-*.tar.gpg' --exclude '*' \
        -e "ssh -i '$KEY' -o IdentitiesOnly=yes -o PreferredAuthentications=publickey -o ControlPath=none $3" \
        "$server:./" "$LOCAL_DIR/"
}

# unrestricted <server> <more ssh options, or "">: 0 when the server runs a command of ours, so the
# authorized_keys line is not in force: ssh got in with another key (an IdentityFile of ~/.ssh/config, say).
# 1 when the line is in force (rrsync refused the command), 2 when ssh could not get in at all.
# The marker is only in what a shell prints, not in the command, which an older rrsync repeats when it refuses.
# ControlPath=none: never ride a connection ~/.ssh/config shares, which another key opened.
unrestricted() {
    # shellcheck disable=SC2086 # $2 splits into ssh's options, or into none
    out=$(ssh -n -i "$KEY" -o IdentitiesOnly=yes -o PreferredAuthentications=publickey -o ControlPath=none $2 "$1" \
        printf cracked-oura-%s unrestricted 2>&1)
    rc=$?
    case $out in *cracked-oura-unrestricted*) return 0 ;; esac
    # ssh exits 255 when it cannot connect or log in; an older (perl) rrsync may too, but names itself.
    case $rc:$out in 255:*rrsync*) return 1 ;; 255:*) return 2 ;; esac
    return 1
}

notify() {
    osascript -e 'display notification "The daily pull of the server backups failed. Log: ~/Library/Logs/cracked-oura-pull-backups.log" with title "Cracked Oura backups"' \
        >/dev/null 2>&1 || true
}

install_agent() {
    server=$1 dir=$2
    check_server "$server"
    # shellcheck disable=SC2088 # a literal ~/, for the server's shell to expand
    case $dir in
    *[!A-Za-z0-9._/~-]* | *..*) die "the backup dir must be a plain path (letters, digits, . _ - / ~): '$dir'" ;;
    /* | "~/"*) ;;
    *) die "the backup dir must start with / or ~/: '$dir'" ;;
    esac
    for tool in ssh ssh-keygen rsync launchctl; do
        command -v "$tool" >/dev/null 2>&1 || die "$tool is not installed."
    done
    rsync_bin=$(command -v rsync)
    case $HOME$rsync_bin in *[\&\<\>\"]*) die "your home folder or rsync's path holds & < > or \"; this script cannot write them into a plist." ;; esac

    if [ ! -f "$KEY" ]; then
        mkdir -p "$HOME/.ssh" || die "cannot create ~/.ssh."
        chmod 700 "$HOME/.ssh" || die "cannot set the mode of ~/.ssh."
        # -C: the key's comment names its purpose, not this Mac's user or host.
        ssh-keygen -q -t ed25519 -N '' -C cracked-oura-backups -f "$KEY" || die "ssh-keygen failed."
        echo "Made the key ~/.ssh/cracked-oura-backups."
    else
        echo "Using the key ~/.ssh/cracked-oura-backups."
    fi
    pub=$(cat "$KEY.pub") || die "cannot read $KEY.pub."
    case $pub in "ssh-ed25519 "*) ;; *) die "$KEY.pub is not an ed25519 key." ;; esac

    echo
    echo "On the server, as the user the backups run as, add this ONE line to ~/.ssh/authorized_keys"
    echo "(see docs/setup.md step 3):"
    echo
    # restrict: no shell, pty or forwarding. rrsync -ro: rsync can only read, and only that directory.
    echo "restrict,command=\"rrsync -ro $dir\" $pub"
    echo
    printf 'Then press Enter here. '
    read -r _ || die "no Enter; nothing was installed."

    echo "Checking that the server lets this key run nothing but rrsync."
    if unrestricted "$server" ""; then
        die "the server ran a command for this key: the line above is not in its ~/.ssh/authorized_keys exactly as printed. Nothing was installed."
    fi
    echo "Pulling once."
    pull "$rsync_bin" "$server" "" || die "the pull failed (above). Check the line on the server and run --install again. Nothing was installed."
    echo "The pull worked: $(find "$LOCAL_DIR" -maxdepth 1 -name 'cracked-oura-*.tar.gpg' | wc -l | tr -d ' ') archives in ~/CrackedOuraBackups."

    mkdir -p "$SUPPORT" "$HOME/Library/LaunchAgents" "$HOME/Library/Logs" || die "cannot create the folders under ~/Library."
    # A copy, so the job does not depend on where this clone lives (macOS keeps launchd jobs out of
    # Documents, Desktop and Downloads).
    if ! { cp "${BASH_SOURCE[0]}" "$JOB_SCRIPT.tmp" && chmod 700 "$JOB_SCRIPT.tmp" && mv -f "$JOB_SCRIPT.tmp" "$JOB_SCRIPT"; }; then
        die "cannot copy this script to $JOB_SCRIPT."
    fi
    cat >"$PLIST.tmp" <<EOF || die "cannot write $PLIST."
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>$JOB_SCRIPT</string>
        <string>--run</string>
        <string>$rsync_bin</string>
        <string>$server</string>
    </array>
    <key>StartCalendarInterval</key>
    <dict>
        <key>Hour</key>
        <integer>9</integer>
        <key>Minute</key>
        <integer>0</integer>
    </dict>
    <key>ProcessType</key>
    <string>Background</string>
    <key>StandardOutPath</key>
    <string>$LOG</string>
    <key>StandardErrorPath</key>
    <string>$LOG</string>
</dict>
</plist>
EOF
    mv -f "$PLIST.tmp" "$PLIST" || die "cannot write $PLIST."
    launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
    launchctl bootstrap "gui/$(id -u)" "$PLIST" || die "launchctl could not load $PLIST."
    echo "Installed: a pull daily at 09:00 into ~/CrackedOuraBackups. A failure shows a notification."
}

uninstall_agent() {
    launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
    rm -f "$PLIST" "$JOB_SCRIPT" || die "cannot remove $PLIST or $JOB_SCRIPT."
    echo "Removed the daily pull. ~/CrackedOuraBackups and the key ~/.ssh/cracked-oura-backups stay;"
    echo "delete the key's line from ~/.ssh/authorized_keys on the server to revoke it."
}

run_job() {
    rsync_bin=$1 server=$2
    check_server "$server"
    echo "$(date '+%Y-%m-%d %H:%M:%S') pulling"
    # The network may need a moment after the Mac wakes: 3 tries, each checking the key's line before it pulls.
    # BatchMode: never wait for a prompt; the host key must be known (--install's pull confirmed it).
    tries=1
    while :; do
        probe=0
        unrestricted "$server" "-o BatchMode=yes" || probe=$?
        case $probe in
        0)
            echo "$(date '+%Y-%m-%d %H:%M:%S') STOPPED: the server ran a command for this key, so its authorized_keys line is not in force; nothing was pulled"
            notify
            exit 1
            ;;
        1) pull "$rsync_bin" "$server" "-o BatchMode=yes" && break ;;
        *) echo "$(date '+%Y-%m-%d %H:%M:%S') could not reach the server: $out" ;;
        esac
        if [ "$tries" -ge 3 ]; then
            echo "$(date '+%Y-%m-%d %H:%M:%S') FAILED after $tries tries"
            notify
            exit 1
        fi
        tries=$((tries + 1))
        sleep 60
    done
    echo "$(date '+%Y-%m-%d %H:%M:%S') ok"
}

case ${1:-} in
--install)
    [ $# -ge 2 ] && [ $# -le 3 ] || usage
    install_agent "$2" "${3:-$DEFAULT_DIR}"
    ;;
--uninstall)
    [ $# -eq 1 ] || usage
    uninstall_agent
    ;;
--run)
    [ $# -eq 3 ] || usage
    run_job "$2" "$3"
    ;;
*) usage ;;
esac
