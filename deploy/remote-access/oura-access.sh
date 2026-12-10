#!/usr/bin/env bash
# Private remote access for Cracked Oura: nginx + client certificates (mutual TLS).
#
# A private certificate authority (CA), limited to your one hostname, issues:
#   - the server certificate nginx presents, and
#   - one key per device (iPhone, Mac, ...), installed once on that device.
# nginx answers only devices holding a key that is still on the device list.
#
# Usage:
#   oura-access.sh init <hostname> [port]   create the CA and server certificate (re-run to renew)
#   oura-access.sh add-device <name>        issue a key for a device (iphone, mac, ...)
#   oura-access.sh add-app <name>           issue a key and a pairing bundle for the ring app (new name each time)
#   oura-access.sh revoke-device <name>     remove a device (then run install again)
#   oura-access.sh list                     show devices and expiry dates
#   oura-access.sh icon-profile             profile that puts the app (with its icon) on an iPhone home screen
#   sudo oura-access.sh install             copy certificates + site config into nginx, open the port, reload
#
# add-app: the name also becomes the name of the app's ring token, and a token name can be used
# only once. After revoke-device the name cannot be given to an app again: pick a new name.
#
# revoke-device <name> takes the certificate off the device list and also revokes the ring token
# of that name (only app devices have one). It ends in one of these ways:
#   - a name on the device list: "Device '<name>' revoked. ..." and exit code 0;
#   - a name not on the list whose ring token `ring list-devices` shows as active: this run
#     revokes it, "... this run revoked its ring token." and 0;
#   - a name not on the list whose ring token is shown as revoked: nothing is changed, "... its ring
#     token was revoked already, so nothing was changed." and 0;
#   - any other name: "error: no device named '<name>'" and exit code 1;
#   - when devices.map cannot be rewritten or locked: an error saying so, exit code 1, nothing revoked.
# Exactly two lines starting with "warning:" come first on standard error, saying that a ring token
# was not revoked (or could not be looked up) and which command revokes it, when a ring command fails
# or cannot be started (no backend interpreter, a backend without the `ring` commands), for a name on
# the device list or not. In every other case there is no warning line: for a name that cannot be a
# device name (lowercase letters, digits, '-'; nothing is looked up), and when the ring commands revoke
# the token, find it revoked already or find none of that name.
#
# Only install runs with sudo: every command that writes in the PKI directory refuses to run as root,
# so none of its files become root's.
#
# Files live in ~/.local/share/CrackedOura/pki (override with CRACKED_OURA_PKI_DIR).
set -euo pipefail
umask 077

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)
TEMPLATE="$SCRIPT_DIR/nginx-site.conf.template"
OPENSSL=${OPENSSL:-/usr/bin/openssl}
[ -x "$OPENSSL" ] || OPENSSL=$(command -v openssl)

NGINX_CONF_DIR=${CRACKED_OURA_NGINX_DIR:-/etc/nginx/cracked-oura}
NGINX_ETC=${CRACKED_OURA_NGINX_ETC:-/etc/nginx}   # for tests, as CRACKED_OURA_NGINX_DIR
# Absolute, as PKI_DIR below: install reads pki/ from inside it.
[[ $NGINX_CONF_DIR == /* ]] || NGINX_CONF_DIR=$PWD/$NGINX_CONF_DIR
[[ $NGINX_ETC == /* ]] || NGINX_ETC=$PWD/$NGINX_ETC
NGINX_SITE=$NGINX_ETC/sites-available/cracked-oura
NGINX_LINK=$NGINX_ETC/sites-enabled/cracked-oura
CA_NAME="Private Home CA"
SERVER_DAYS=800   # Apple accepts at most 825 days for server certificates
DEVICE_DAYS=730
CA_DAYS=3650

die() { echo "error: $*" >&2; exit 1; }

owner_home() {
    if [ "$(id -u)" = 0 ] && [ -n "${SUDO_USER:-}" ]; then
        getent passwd "$SUDO_USER" | cut -d: -f6
    else
        echo "$HOME"
    fi
}

PKI_DIR=${CRACKED_OURA_PKI_DIR:-$(owner_home)/.local/share/CrackedOura/pki}
TMPDIR=${TMPDIR:-/tmp}
# Made absolute once: the ring commands run from the repository root, where a relative path given
# to them (the PKCS#12, the CA, the bundle) would name another file.
[[ $PKI_DIR == /* ]] || PKI_DIR=$PWD/$PKI_DIR
[[ $TMPDIR == /* ]] || TMPDIR=$PWD/$TMPDIR
SETTINGS="$PKI_DIR/access.env"
DEVICES_MAP="$PKI_DIR/devices.map"
STATE_LOCK="$PKI_DIR/state.lock"
LOCK_WAIT=30   # seconds
READ_MAX=1048576   # bytes: the most read from access.env or a file install takes; each is a few KiB at most

# Writes the file $1 to stdout: opened once, never through a symbolic link, without waiting for a
# FIFO's writer, and at most 17 blocks of 64 KiB, so a link to /dev/zero or a FIFO put into pki/
# can neither fill a disk nor hang a command (install runs as root). The caller refuses more than
# READ_MAX bytes.
read_capped() { dd if="$1" iflag=nofollow,nonblock bs=64k count=17 status=none; }

# A device name: also the only names a line of devices.map or a ring token can have.
valid_device_name() { [[ $1 =~ ^[a-z0-9][a-z0-9-]{0,31}$ ]]; }

# The address goes into every pairing bundle as https://HOST:PORT, and the backend's
# `ring add-device --url` refuses anything but the forms below (backend/src/cli.py, _base_url,
# _host_ok). These two checks accept no more than it does, so init never writes an address that
# add-app cannot use.
#
# A host: a DNS name of at most 253 characters whose dot-separated labels are 1 to 63 letters,
# digits and '-', not starting or ending with '-' (so no empty label, no trailing dot, no '_'), and
# not an IP address (ip_host). The backend and the app also take a dotted IPv4 address and an IPv6
# address in brackets; this site cannot serve either.
valid_host() {
    local host=$1 LC_ALL=C
    ! ip_host "$host" && [ "${#host}" -le 253 ] \
        && [[ $host =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$ ]]
}

# An IP address, not a name: only digits and dots (IPv4, or what a resolver reads as one), or two
# ':' or more (IPv6, in brackets or not). nginx picks this site by the name the client sends (SNI),
# no client sends one for an address, and the CA and the server certificate name only DNS:<host>.
ip_host() { local LC_ALL=C; [[ $1 =~ ^[0-9][0-9.]*$ || $1 == *:*:* ]]; }
IP_HOST_WHY="which the app can never reach: nginx serves this site only by its name, and the certificates name only DNS names"

# A port: 1 to 65535, written without leading zeros.
valid_port() {
    local LC_ALL=C
    [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && [ "$1" -le 65535 ]
}

# Number of lines in a file (a last line without a newline counts). Fails when it cannot be read.
count_lines() {
    local n rc=0
    n=$(grep -c '' -- "$1") || rc=$?
    # grep exits 1 for "no lines", which is an answer; anything above is an error.
    [ "$rc" -le 1 ] && [[ $n =~ ^[0-9]+$ ]] || return 1
    echo "$n"
}

# State files (devices.map, access.env) are never written in place: the new content goes to a new
# file next to it, is checked to be complete, gets the owner, group and mode of the file it
# replaces, is flushed to disk and only then takes the file's place. On any doubt (a full disk, a
# failing command, a count that does not add up, an owner that cannot be kept) the original stays
# exactly as it was and the function returns 1.
#
# Every command that changes the CA or the device list (init, add-device, add-app, revoke-device)
# holds one lock, on $STATE_LOCK, from before it reads what it is going to change until after it has
# changed it: the state files, and also ca.srl, which openssl reads and rewrites for every
# certificate. So two commands at the same time cannot lose each other's change or issue the same
# serial number twice.

# Takes the lock on $STATE_LOCK (file descriptor 9) unless this run holds it already. Returns 1,
# after saying why, when it cannot be had within $LOCK_WAIT seconds.
STATE_LOCKED=""
state_lock() {
    [ -z "$STATE_LOCKED" ] || return 0
    if [ ! -e "$STATE_LOCK" ]; then
        : >> "$STATE_LOCK" || return 1
    fi
    exec 9< "$STATE_LOCK" || return 1
    if ! flock -w "$LOCK_WAIT" 9; then
        exec 9<&-
        echo "error: could not lock $STATE_LOCK (waited $LOCK_WAIT seconds; is another oura-access.sh running?)" >&2
        return 1
    fi
    STATE_LOCKED=1
}

# Gives the lock back (closing the descriptor releases it). The end of the process does the same.
# STATE_LOCKED is cleared first. A rollback that a signal starts between the two steps then takes
# the lock again before it changes anything; the other order would let it rewrite devices.map
# believing it still held a lock that was already given back.
state_unlock() {
    if [ -n "$STATE_LOCKED" ]; then
        STATE_LOCKED=""
        exec 9<&-
    fi
}

# Runs a function under the lock: the one this run holds already, or one taken for the call.
# `return $?`, not a bare `return`: inside a trap (add_app_rollback) that would give back the
# status the trap was entered with instead of the function's.
with_state_lock() {
    local rc=0
    [ -z "$STATE_LOCKED" ] || { "$@"; return $?; }
    state_lock || return 1
    "$@" || rc=$?
    state_unlock
    return "$rc"
}

# Prints the name of a new, empty file next to <file>, for its new content. Only called under the
# lock, so a file of that kind which is already there was left by a run that was killed: it goes.
state_tmp() {
    local file=$1
    state_tmp_clear "$file" || return 1
    mktemp -- "$file.tmp.XXXXXXXXXX"
}

# Removes the new files of <file> that never took its place. Only under the lock, so none of them
# is one that another run is still writing.
state_tmp_clear() {
    rm -f -- "$1".tmp.??????????
}

# Design v3: nothing in the data directory may become root's, so no command that writes in PKI_DIR runs as
# root; only install, which writes only to nginx, does. Giving root's files back afterwards would mean a chown
# as root in a directory the owner can write, and a hard link there would hand the owner any root-owned file.
refuse_root() {
    [ "$(id -u)" != 0 ] || die "$1 must not run as root (its files in $PKI_DIR must stay yours); run it without sudo"
}

put_in_place() {
    local tmp=$1 file=$2
    # mktemp made the new file with mode 0600 and the caller as owner, which is also what a state
    # file gets that did not exist before. One that replaces a file takes over its owner, group and
    # mode: a group or mode the owner gave the device list stays as it was.
    if { [ ! -e "$file" ] || { chown --reference="$file" -- "$tmp" && chmod --reference="$file" -- "$tmp"; }; } 2>/dev/null \
            && sync -- "$tmp" 2>/dev/null && mv -f -- "$tmp" "$file"; then
        return 0
    fi
    rm -f -- "$tmp"
    return 1
}

# Removes from devices.map every line equal to one of the given lines (newline-separated).
map_remove_lines() { with_state_lock map_remove_lines_locked "$@"; }
map_remove_lines_locked() {
    local lines=$1 tmp before removed after rc=0
    [ -n "$lines" ] && [ -f "$DEVICES_MAP" ] || return 1
    before=$(count_lines "$DEVICES_MAP") || return 1
    removed=$(grep -cxF -e "$lines" -- "$DEVICES_MAP") || rc=$?
    [ "$rc" -le 1 ] && [[ $removed =~ ^[0-9]+$ ]] || return 1
    tmp=$(state_tmp "$DEVICES_MAP") || return 1
    rc=0
    grep -vxF -e "$lines" -- "$DEVICES_MAP" > "$tmp" 2>/dev/null || rc=$?
    # 0: lines were kept; 1: none were kept, right only when every line was to go; else an error.
    if [ "$rc" -gt 1 ] || ! after=$(count_lines "$tmp") || [ "$after" -ne $((before - removed)) ]; then
        rm -f -- "$tmp"
        return 1
    fi
    put_in_place "$tmp" "$DEVICES_MAP"
}

# Adds one line at the end of devices.map, made first as init makes it when it is missing.
map_append_line() { with_state_lock map_append_line_locked "$@"; }
map_append_line_locked() {
    local line=$1 tmp before after
    map_create_locked || return 1
    before=$(count_lines "$DEVICES_MAP") || return 1
    tmp=$(state_tmp "$DEVICES_MAP") || return 1
    if ! { cat -- "$DEVICES_MAP" && printf '%s\n' "$line"; } > "$tmp" 2>/dev/null \
            || ! after=$(count_lines "$tmp") || [ "$after" -ne $((before + 1)) ] \
            || [ "$(tail -n 1 -- "$tmp")" != "$line" ]; then
        rm -f -- "$tmp"
        return 1
    fi
    put_in_place "$tmp" "$DEVICES_MAP"
}

# Makes an empty devices.map unless there is one.
map_create() { with_state_lock map_create_locked; }
map_create_locked() {
    [ -f "$DEVICES_MAP" ] || : >> "$DEVICES_MAP"
}

# Writes access.env. All three values are checked before they get here: read_settings, also run by
# root during install, refuses anything but a hostname and two numbers.
write_settings() { with_state_lock write_settings_locked "$@"; }
write_settings_locked() {
    local host=$1 port=$2 backend_port=$3 tmp want
    want=$(printf 'HOST=%s\nPORT=%s\nBACKEND_PORT=%s\n' "$host" "$port" "$backend_port")
    tmp=$(state_tmp "$SETTINGS") || return 1
    if ! printf '%s\n' "$want" > "$tmp" 2>/dev/null || [ "$(cat -- "$tmp")" != "$want" ]; then
        rm -f -- "$tmp"
        return 1
    fi
    put_in_place "$tmp" "$SETTINGS"
}

# $1: the name to read access.env by (install's is relative to pki/); messages name $SETTINGS.
load_settings() {
    local file=${1:-$SETTINGS}
    # Not -f, which follows a link: read_settings refuses a link, and reads a FIFO as empty.
    [ -e "$file" ] || [ -L "$file" ] || die "run 'oura-access.sh init <hostname>' first"
    read_settings "$file"
}

# access.env is read, never sourced: install reads it as root, and pki/ can be written by the owner's uid, which
# also runs the backend. Only the three keys write_settings writes count, each once, with a value of a form the
# script as it was could write (its init took hostnames of letters, digits, '.' and '-', and ports with leading
# zeros). So no value can hold shell code, or a space, ';', '{' or quote for nginx. add-app checks the address
# more strictly (valid_host, valid_port).
read_settings() {
    local file=${1:-$SETTINGS} text line key value n=0 seen=" " LC_ALL=C
    # Read once (read_capped). The "." keeps the newlines at the end, which $(...) would cut; bash drops a NUL (with
    # a warning, sent to /dev/null here), as `read` did, and the checks below see what is left.
    { text=$(read_capped "$file" && echo .); } 2>/dev/null \
        || die "$SETTINGS could not be read, or is a symbolic link; refusing to use it"
    text=${text%.}
    [ "${#text}" -le "$READ_MAX" ] || die "$SETTINGS is over 1 MiB; refusing to use it"
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n + 1))
        [[ $line =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || die "$SETTINGS line $n is not KEY=VALUE; refusing to use it"
        key=${BASH_REMATCH[1]} value=${BASH_REMATCH[2]}
        # Not NGINX_CONF_DIR, NGINX_SITE, TEMPLATE, OPENSSL, PKI_DIR or any other variable of this script.
        case $key in
            HOST | PORT | BACKEND_PORT) ;;
            *) die "$SETTINGS line $n sets $key, which is not HOST, PORT or BACKEND_PORT; refusing to use it" ;;
        esac
        [[ $seen != *" $key "* ]] || die "$SETTINGS has $key twice; refusing to use it"
        seen+="$key "
        if [ "$key" = HOST ]; then
            [[ $value =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] \
                || die "$SETTINGS line $n: HOST is not a hostname (letters, digits, '.' and '-'); refusing to use it"
            [ "${#value}" -le 253 ] || die "$SETTINGS line $n: HOST is longer than 253 characters; refusing to use it"
            ! ip_host "$value" || die "$SETTINGS line $n: HOST $value is an IP address, $IP_HOST_WHY; run init with a" \
                "DNS name and a new CRACKED_OURA_PKI_DIR (see docs/ring-live-setup.md step 6); refusing to use it"
        else
            [[ $value =~ ^0*[1-9][0-9]{0,4}$ ]] && [ "$value" -le 65535 ] \
                || die "$SETTINGS line $n: $key is not a port number from 1 to 65535; refusing to use it"
        fi
        # Ports as decimal from here on: ufw hands "012470" to iptables, which reads it as octal (5432).
        case $key in
            HOST) HOST=$value ;;
            PORT) PORT=$((10#$value)) ;;
            BACKEND_PORT) BACKEND_PORT=$((10#$value)) ;;
        esac
    done < <(printf '%s' "$text")
    for key in HOST PORT BACKEND_PORT; do
        [[ $seen == *" $key "* ]] || die "$SETTINGS has no $key line; refusing to use it"
    done
}

new_uuid() { tr 'a-f' 'A-F' < /proc/sys/kernel/random/uuid; }

random_password() {
    # 16 characters from an alphabet without look-alikes, grouped for typing on a phone.
    local raw
    # Read a fixed amount so no command in the pipeline is cut off early (pipefail-safe).
    raw=$(head -c 4096 /dev/urandom | LC_ALL=C tr -dc 'ABCDEFGHJKMNPQRSTUVWXYZ23456789')
    [ "${#raw}" -ge 16 ] || die "could not generate a password"
    echo "${raw:0:4}-${raw:4:4}-${raw:8:4}-${raw:12:4}"
}

cmd_init() {
    refuse_root init
    local host=${1:-} port=${2:-}
    [ -n "$host" ] || die "usage: oura-access.sh init <hostname> [port]"
    ! ip_host "$host" || die "$host is an IP address, $IP_HOST_WHY; use a DNS name (see docs/ring-live-setup.md step 6)"
    valid_host "$host" || die "invalid hostname: $host"
    host=$(echo "$host" | tr 'A-Z' 'a-z')

    mkdir -p "$PKI_DIR/devices"
    chmod 700 "$PKI_DIR" "$PKI_DIR/devices"
    # Held to the end: the CA, its serial file and both state files are read and written below.
    state_lock || die "nothing was changed"

    if [ -f "$SETTINGS" ]; then
        read_settings
        [ "$HOST" = "$host" ] || die "this CA is limited to $HOST; use a new CRACKED_OURA_PKI_DIR for $host"
        port=${port:-$PORT}
    fi
    port=${port:-27443}
    valid_port "$port" || die "invalid port: $port"
    # From the environment or from access.env, and written into access.env below.
    local backend_port=${BACKEND_PORT:-27419}
    [[ $backend_port =~ ^[0-9]+$ ]] && [ "$backend_port" -ge 1 ] && [ "$backend_port" -le 65535 ] \
        || die "invalid BACKEND_PORT: $backend_port"
    backend_port=$((10#$backend_port))   # decimal, as read_settings reads it

    if [ ! -f "$PKI_DIR/ca.key" ]; then
        echo "Creating the private CA (limited to $host)..."
        "$OPENSSL" genrsa -out "$PKI_DIR/ca.key" 3072 2>/dev/null
        "$OPENSSL" req -x509 -new -key "$PKI_DIR/ca.key" -sha256 -days "$CA_DAYS" \
            -subj "/CN=$CA_NAME" \
            -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
            -addext "keyUsage=critical,keyCertSign,cRLSign" \
            -addext "nameConstraints=critical,permitted;DNS:$host" \
            -addext "subjectKeyIdentifier=hash" \
            -out "$PKI_DIR/ca.crt"
    fi

    echo "Issuing the server certificate for $host..."
    "$OPENSSL" genrsa -out "$PKI_DIR/server.key" 2048 2>/dev/null
    "$OPENSSL" req -new -key "$PKI_DIR/server.key" -subj "/CN=$host" -out "$PKI_DIR/server.csr"
    cat > "$PKI_DIR/server.ext" <<EOF
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:$host
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid
EOF
    "$OPENSSL" x509 -req -in "$PKI_DIR/server.csr" -CA "$PKI_DIR/ca.crt" -CAkey "$PKI_DIR/ca.key" \
        -CAserial "$PKI_DIR/ca.srl" -CAcreateserial -days "$SERVER_DAYS" -sha256 \
        -extfile "$PKI_DIR/server.ext" -out "$PKI_DIR/server.crt" 2>/dev/null
    rm -f "$PKI_DIR/server.csr" "$PKI_DIR/server.ext"

    map_create || die "could not create $DEVICES_MAP"
    write_settings "$host" "$port" "$backend_port" || die "could not write $SETTINGS (it was left as it was)"

    echo "Done. Server certificate valid until $("$OPENSSL" x509 -in "$PKI_DIR/server.crt" -noout -enddate | cut -d= -f2)."
    echo "Next: oura-access.sh add-device <name>, then sudo oura-access.sh install"
}

write_mobileconfig() {
    local name=$1 out=$2
    local ca_b64 p12_b64
    ca_b64=$("$OPENSSL" x509 -in "$PKI_DIR/ca.crt" -outform DER | base64 -w 64)
    p12_b64=$(base64 -w 64 < "$PKI_DIR/devices/$name.p12")
    cat > "$out" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>PayloadContent</key>
    <array>
        <dict>
            <key>PayloadType</key>
            <string>com.apple.security.root</string>
            <key>PayloadVersion</key>
            <integer>1</integer>
            <key>PayloadIdentifier</key>
            <string>local.crackedoura.access.$name.ca</string>
            <key>PayloadUUID</key>
            <string>$(new_uuid)</string>
            <key>PayloadDisplayName</key>
            <string>$CA_NAME</string>
            <key>PayloadCertificateFileName</key>
            <string>ca.cer</string>
            <key>PayloadContent</key>
            <data>
$ca_b64
            </data>
        </dict>
        <dict>
            <key>PayloadType</key>
            <string>com.apple.security.pkcs12</string>
            <key>PayloadVersion</key>
            <integer>1</integer>
            <key>PayloadIdentifier</key>
            <string>local.crackedoura.access.$name.key</string>
            <key>PayloadUUID</key>
            <string>$(new_uuid)</string>
            <key>PayloadDisplayName</key>
            <string>Cracked Oura key ($name)</string>
            <key>PayloadCertificateFileName</key>
            <string>$name.p12</string>
            <key>PayloadContent</key>
            <data>
$p12_b64
            </data>
        </dict>
    </array>
    <key>PayloadDisplayName</key>
    <string>Cracked Oura access ($name)</string>
    <key>PayloadDescription</key>
    <string>Lets this device open $HOST. Remove this profile to take its access away.</string>
    <key>PayloadIdentifier</key>
    <string>local.crackedoura.access.$name</string>
    <key>PayloadType</key>
    <string>Configuration</string>
    <key>PayloadUUID</key>
    <string>$(new_uuid)</string>
    <key>PayloadVersion</key>
    <integer>1</integer>
    <key>PayloadRemovalDisallowed</key>
    <false/>
</dict>
</plist>
EOF
}

# The key, certificate, password and PKCS#12 of one device, in $PKI_DIR/devices. Shared by
# add-device and add-app so both issue exactly the same kind of certificate.
issue_device_files() {
    local name=$1
    local dir="$PKI_DIR/devices"

    "$OPENSSL" genrsa -out "$dir/$name.key" 2048 2>/dev/null
    "$OPENSSL" req -new -key "$dir/$name.key" -subj "/CN=device-$name" -out "$dir/$name.csr"
    cat > "$dir/$name.ext" <<EOF
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=clientAuth
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid
EOF
    "$OPENSSL" x509 -req -in "$dir/$name.csr" -CA "$PKI_DIR/ca.crt" -CAkey "$PKI_DIR/ca.key" \
        -CAserial "$PKI_DIR/ca.srl" -days "$DEVICE_DAYS" -sha256 \
        -extfile "$dir/$name.ext" -out "$dir/$name.crt" 2>/dev/null
    rm -f "$dir/$name.csr" "$dir/$name.ext"

    random_password > "$dir/$name.password"
    # 3DES/SHA1 PKCS#12: the encoding every iOS and macOS version can import.
    "$OPENSSL" pkcs12 -export -inkey "$dir/$name.key" -in "$dir/$name.crt" \
        -name "Cracked Oura ($name)" -out "$dir/$name.p12" \
        -passout "file:$dir/$name.password" \
        -certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES -macalg sha1
}

# SHA-1 of the certificate as nginx gives it in $ssl_client_fingerprint: 40 lowercase hex, no colons.
device_fingerprint() {
    "$OPENSSL" x509 -in "$PKI_DIR/devices/$1.crt" -noout -fingerprint -sha1 | cut -d= -f2 | tr -d ':' | tr 'A-F' 'a-f'
}

cmd_add_device() {
    refuse_root add-device
    local name=${1:-}
    valid_device_name "$name" || die "usage: oura-access.sh add-device <name>  (lowercase letters, digits, dashes)"
    load_settings
    local dir="$PKI_DIR/devices"
    # Held to the end: the name check, the serial number in ca.srl and the line in devices.map.
    state_lock || die "nothing was changed"
    [ ! -f "$dir/$name.crt" ] || die "device '$name' already exists (revoke it first to reissue)"

    issue_device_files "$name"
    write_mobileconfig "$name" "$dir/$name.mobileconfig"

    local fp
    fp=$(device_fingerprint "$name")
    map_append_line "$fp 1; # $name" \
        || die "could not add '$name' to $DEVICES_MAP (it was left as it was); delete $dir/$name.* and try again"

    echo "Device '$name' added. Its files:"
    echo "  $dir/$name.mobileconfig   install this on the device (iPhone or Mac)"
    echo "  $dir/$name.password       the password the device asks for during install"
    echo "Then run: sudo $SCRIPT_DIR/oura-access.sh install"
}

# ---- BEGIN ring CLI boundary -------------------------------------------------------------------
# The one place this script calls the backend's `ring` commands (`ring add-device`,
# `ring list-devices` and `ring revoke-device`, design B1/B2). It runs them from the repository
# root with the backend's own interpreter and as the owner, never as root: the files they write in
# the data directory must stay owned by the owner. The device token never passes through this
# script: the CLI writes it into the bundle file itself, so it is in no argument list and in no
# output of ours.
RING_PYTHON="$REPO_ROOT/backend/venv/bin/python"

ring_cli() {
    [ "$(id -u)" != 0 ] || die "refusing to run the ring commands as root; run this without sudo"
    [ -x "$RING_PYTHON" ] || die "backend interpreter not found: $RING_PYTHON"
    # Without the lock's descriptor: a ring command that outlives this script must not hold the lock.
    ( cd "$REPO_ROOT" && exec "$RING_PYTHON" -m backend.src.cli ring "$@" 9<&- )
}
# ---- END ring CLI boundary ---------------------------------------------------------------------

# The command that revokes a ring token by hand, quoted so it can be pasted into a shell.
ring_revoke_hint() {
    printf '(cd %q && backend/venv/bin/python -m backend.src.cli ring revoke-device %q)' "$REPO_ROOT" "$1"
}

# Sets RING_FAILURE to one line saying why a ring command failed, from what it wrote (<output>), or
# to <fallback> when it wrote nothing. The last line says the most (the end of a traceback, the
# usage error).
RING_FAILURE=""
ring_failure_from() {
    RING_FAILURE=$(printf '%s\n' "$1" | LC_ALL=C tr -d '\000-\010\013-\037\177' | grep -v '^[[:space:]]*$' | tail -n 1) || true
    RING_FAILURE="${RING_FAILURE#[Ee]rror: }"
    [ -n "$RING_FAILURE" ] || RING_FAILURE=$2
}

# Revokes the ring token called <name>, if there is one. Returns 0 when it is revoked (also when it
# was already), 3 when no token has that name (the usual case: only app devices have one), anything
# else on failure. Prints nothing itself; on failure RING_FAILURE holds one line saying why.
revoke_ring_token() {
    local name=$1 out rc=0
    RING_FAILURE=""
    # Token names follow the device-name pattern, so no token can have any other name.
    valid_device_name "$name" || return 3
    out=$(ring_cli revoke-device "$name" 2>&1 >/dev/null) || rc=$?
    case $rc in
        0|3) ;;
        *) ring_failure_from "$out" "the ring command ended with exit code $rc" ;;
    esac
    return "$rc"
}

# Looks up the ring token called <name> in `ring list-devices`. Sets TOKEN_STATE to "none",
# "active" or "revoked", and TOKEN_CERT to the certificate fingerprint the token is bound to ("-"
# for none). Returns 1 when the list cannot be had or read; what the command itself says about
# that goes to standard error as it is. The list never shows a token.
TOKEN_STATE=""
TOKEN_CERT=""
ring_token_state() {
    local name=$1 out row
    TOKEN_STATE=""
    TOKEN_CERT=""
    out=$(ring_cli list-devices) || return 1
    case $out in
        "No device tokens.") TOKEN_STATE=none; return 0 ;;
        "NAME "*) ;;
        *) return 1 ;;
    esac
    # One row per token: NAME  ID  STATE ("active", or "revoked <time>")  ...  CERT SHA-1. The name
    # is compared as text, as in map_lines_of.
    row=$(printf '%s\n' "$out" | DEVICE_NAME=$name awk 'NR > 1 && ($1 "") == (ENVIRON["DEVICE_NAME"] "") { print $3, $NF }') \
        || return 1
    case $row in
        "") TOKEN_STATE=none ;;
        *$'\n'*) return 1 ;;
        "active "*|"revoked "*) TOKEN_STATE=${row%% *}; TOKEN_CERT=${row#* } ;;
        *) return 1 ;;
    esac
}

# State of an add-app in progress, for add_app_rollback.
ADD_APP_NAME=""
ADD_APP_MAP_LINE=""
ADD_APP_BUNDLE_DIR=""
ADD_APP_FP=""         # fingerprint of the certificate this run issued
ADD_APP_RING=""       # "started" from the moment `ring add-device` of this run is called

# Runs when add-app stops before it finished (error, Ctrl-C, kill): nothing half-made stays behind,
# in particular no certificate on the device list without its token, no token without its
# certificate and no bundle in /tmp.
add_app_rollback() {
    local rc=$?
    trap - EXIT
    # A second Ctrl-C must not stop the clean-up halfway.
    trap '' INT TERM HUP
    set +e
    # The standard output and error the command was started with (see cmd_add_app). A signal may
    # have stopped a step whose output went elsewhere, `{ ...; } > new-file 2>/dev/null`, and the
    # trap and this rollback started with those redirections in force.
    exec 1>&7 2>&8 7>&- 8>&-
    # A step that rewrites devices.map was stopped before its new file took the old one's place.
    # This run holds the lock during such a step, so every such file is one it made.
    if [ -n "$STATE_LOCKED" ]; then
        state_tmp_clear "$DEVICES_MAP"
    fi
    if [ -n "$ADD_APP_BUNDLE_DIR" ]; then
        rm -rf -- "$ADD_APP_BUNDLE_DIR"
    fi
    if [ -n "$ADD_APP_NAME" ]; then
        # The key goes first: without it the certificate is useless even while its line is listed.
        local ext
        for ext in key csr ext crt password p12; do
            rm -f -- "$PKI_DIR/devices/$ADD_APP_NAME.$ext"
        done
        echo "add-app did not finish: the certificate of '$ADD_APP_NAME' was removed again." >&2
    fi
    local listed=0
    if [ -n "$ADD_APP_MAP_LINE" ] && [ -f "$DEVICES_MAP" ]; then
        # 1 means the line is not there (it was never written); an error counts as "may be there".
        grep -qxF -e "$ADD_APP_MAP_LINE" -- "$DEVICES_MAP" || listed=$?
        if [ "$listed" != 1 ] && ! map_remove_lines "$ADD_APP_MAP_LINE"; then
            echo "warning: could not rewrite $DEVICES_MAP, so it was left as it was, with the line of '$ADD_APP_NAME' still in it." >&2
            echo "warning: its key is deleted, so the line lets nobody in; remove it later with 'revoke-device $ADD_APP_NAME'." >&2
        fi
    fi
    [ -n "$ADD_APP_RING" ] || exit "$rc"
    # Did `ring add-device` of this run make a token? Its exit code cannot tell: killed by the
    # same Ctrl-C as this script, it may have died just after it stored the token. The list can:
    # no token had this name when add-app started, and a token of this run is bound to the
    # certificate of this run.
    if ! ring_token_state "$ADD_APP_NAME"; then
        echo "warning: could not find out whether 'ring add-device $ADD_APP_NAME' made a ring token ('ring list-devices' failed)." >&2
        echo "warning: if 'ring list-devices' shows a device '$ADD_APP_NAME', revoke it: $(ring_revoke_hint "$ADD_APP_NAME")" >&2
    elif [ "$TOKEN_CERT" = "$ADD_APP_FP" ] && [ "$TOKEN_STATE" = active ]; then
        local token_rc=0
        revoke_ring_token "$ADD_APP_NAME" || token_rc=$?
        if [ "$token_rc" = 0 ]; then
            echo "The ring token made for '$ADD_APP_NAME' was revoked again. That name stays taken: use another one." >&2
        else
            echo "warning: the ring token made for '$ADD_APP_NAME' could NOT be revoked: ${RING_FAILURE:-no token has that name}" >&2
            echo "warning: revoke it yourself: $(ring_revoke_hint "$ADD_APP_NAME")" >&2
        fi
    elif [ "$TOKEN_CERT" = "$ADD_APP_FP" ] && [ "$TOKEN_STATE" = revoked ]; then
        echo "The ring token made for '$ADD_APP_NAME' is revoked. That name stays taken: use another one." >&2
    fi
    exit "$rc"
}

cmd_add_app() {
    local name=${1:-}
    valid_device_name "$name" || die "usage: oura-access.sh add-app <name>  (lowercase letters, digits, dashes)"
    [ "$(id -u)" != 0 ] || die "add-app must not run as root (it writes the ring token as your own user); run it without sudo"
    load_settings
    # access.env written by an older version of this script may hold an address that init now
    # refuses; the ring command would refuse it too, after the certificate was made.
    valid_host "$HOST" && valid_port "$PORT" \
        || die "the address in $SETTINGS (https://$HOST:$PORT) is not one the app can use; run 'oura-access.sh init <hostname> [port]' again with a valid one"
    [ -x "$RING_PYTHON" ] || die "backend interpreter not found: $RING_PYTHON"
    local dir="$PKI_DIR/devices"

    # Asked before anything is made: the name of an app is the name of its ring token, and the
    # backend never gives a token name out twice, revoked or not. The answer is also what the
    # rollback builds on: when this run started, no token had this name.
    ring_token_state "$name" \
        || die "could not get the list of ring tokens ('ring list-devices' failed), so nothing was made"
    case $TOKEN_STATE in
        active) die "'$name' is the name of a ring token already. Names cannot be reused: a new name is needed" ;;
        revoked)
            echo "error: This name was used before, by a device that is now revoked. Pick a new name." >&2
            echo "Names cannot be reused: '$name' stays taken for good, also after revoke-device." >&2
            exit 1
            ;;
    esac
    # Held until the line is in devices.map: the name check, the serial number in ca.srl, the line.
    state_lock || die "nothing was made"
    [ ! -f "$dir/$name.crt" ] || die "device '$name' already exists (revoke it first, or use a new name)"

    ADD_APP_NAME=$name
    # Kept for the rollback, which writes there whatever redirection a signal finds in force.
    exec 7>&1 8>&2
    # Output read by a pipe whose reader is gone (`add-app NAME 2>&1 | tee log`, and the Ctrl-C that
    # ended tee as well) makes a write fail, and nothing more: by default the first write would end
    # the script there, in the middle of the rollback.
    trap '' PIPE
    trap add_app_rollback EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP

    issue_device_files "$name"

    local fp
    fp=$(device_fingerprint "$name")
    [[ $fp =~ ^[0-9a-f]{40}$ ]] || die "could not read the certificate fingerprint"
    ADD_APP_FP=$fp
    # Noted before the write, so the rollback also covers a write that was cut short.
    ADD_APP_MAP_LINE="$fp 1; # $name"
    map_append_line "$ADD_APP_MAP_LINE" || die "could not add '$name' to $DEVICES_MAP (it was left as it was)"
    # The ring command can take a while; other commands need not wait for it. (The rollback takes
    # the lock again when it has to remove the line.)
    state_unlock

    # mktemp -d makes the directory with mode 0700; the chmod says so again in case of an odd mktemp.
    ADD_APP_BUNDLE_DIR=$(mktemp -d "$TMPDIR/oura-app-bundle.XXXXXXXXXX")
    chmod 700 "$ADD_APP_BUNDLE_DIR"
    local bundle="$ADD_APP_BUNDLE_DIR/$name.ouraring"

    # From here on the rollback asks the backend whether a token of this run exists. A signal that
    # arrives while the ring command runs is acted on when that command has ended (bash runs a
    # trap after the command it waits for), and the rollback then finds out what it left.
    ADD_APP_RING=started
    # Absolute paths: the command runs from the repository root, not from the PKI directory.
    # Its standard output is dropped in case it shows the token; errors still reach the terminal.
    if ! ring_cli add-device "$name" --p12 "$dir/$name.p12" --ca "$PKI_DIR/ca.crt" \
            --url "https://$HOST:$PORT" --cert-sha1 "$fp" --bundle-out "$bundle" >/dev/null; then
        echo "error: 'ring add-device $name' failed (see its own message above), so no bundle was made." >&2
        exit 1
    fi
    [ -s "$bundle" ] || die "'ring add-device' reported success but wrote no bundle"
    chmod 600 "$bundle"

    trap - EXIT INT TERM HUP PIPE
    exec 7>&- 8>&-
    echo "App device '$name' added. Its files:"
    echo "  $bundle   the pairing bundle: copy it to a Mac (scp), AirDrop it from there to the iPhone and open it with the app (docs/ring-live-setup.md)"
    echo "  $dir/$name.password       the password the app asks for when it imports the bundle"
    echo "Then run: sudo $SCRIPT_DIR/oura-access.sh install"
    printf 'Delete the bundle after the transfer: rm -r %q\n' "$ADD_APP_BUNDLE_DIR"
    echo "Delete the Mac's copy as well: it holds the app's device token in clear."
    echo "Do not save the bundle in a folder that syncs to iCloud or another cloud."
}

# The lines of devices.map that belong to the device <name>: the name is compared as a whole
# field, as plain text, never as a pattern. The appended "" makes awk compare strings: left to
# itself it compares two fields that look like numbers as numbers, and "7", "007" and "7e0" are
# three device names.
map_lines_of() {
    DEVICE_NAME=$1 awk 'NF >= 2 && $(NF - 1) == "#" && ($NF "") == (ENVIRON["DEVICE_NAME"] "")' "$DEVICES_MAP"
}

cmd_revoke_device() {
    refuse_root revoke-device
    local name=${1:-}
    [ -n "$name" ] || die "usage: oura-access.sh revoke-device <name>"
    load_settings
    # No device can have a name outside the pattern, so nothing is looked up for one: the name
    # reaches neither devices.map, nor a file name, nor the ring command.
    valid_device_name "$name" || die "no device named '$name'"
    local token_rc=0 lines state
    # Held from the look-up of the lines until the device's files are moved away.
    state_lock || die "nothing was changed and '$name' is NOT revoked"
    lines=$(map_lines_of "$name") || die "could not read $DEVICES_MAP"
    if [ -z "$lines" ]; then
        state_unlock
        # No certificate by that name. A ring token may still be left from a revoke that was cut
        # short, so it gets its chance. The list comes first: `ring revoke-device` succeeds on a
        # token revoked before as well, so only the list tells whether this run revoked it. What the
        # list command says on failure is kept for the warning, which must come first on standard error.
        # The state goes on a line of its own, after anything the list command wrote to stderr.
        if ! state=$( { ring_token_state "$name" && printf '\n%s\n' "$TOKEN_STATE"; } 2>&1 ); then
            ring_failure_from "$state" "'ring list-devices' gave no list this script can read"
            echo "warning: could not check whether '$name' has a ring token: $RING_FAILURE" >&2
            echo "warning: if it has one, revoke it as your own user: $(ring_revoke_hint "$name")" >&2
            die "no device named '$name'"
        fi
        case ${state##*$'\n'} in
            revoked)
                echo "Device '$name' had no certificate on the list; its ring token was revoked already, so nothing was changed."
                return 0
                ;;
            active)
                revoke_ring_token "$name" || token_rc=$?
                case $token_rc in
                    0) echo "Device '$name' had no certificate on the list; this run revoked its ring token."; return 0 ;;
                    3) ;;
                    *)
                        echo "warning: the ring token of '$name' was NOT revoked: $RING_FAILURE" >&2
                        echo "warning: revoke it as your own user: $(ring_revoke_hint "$name")" >&2
                        ;;
                esac
                ;;
        esac
        die "no device named '$name'"
    fi
    map_remove_lines "$lines" || die "could not rewrite $DEVICES_MAP; it was left as it was and '$name' is NOT revoked"
    mkdir -p "$PKI_DIR/devices/revoked"
    for f in "$PKI_DIR/devices/$name".*; do
        [ -e "$f" ] && mv "$f" "$PKI_DIR/devices/revoked/$(basename "$f").$(date +%Y%m%d%H%M%S)"
    done
    state_unlock

    # The certificate is off the list before the token is looked at, and whatever happens to the
    # token below, this command ends as it always did: the same line on standard output, exit 0.
    # The token step can only add the two warning lines the help text describes.
    revoke_ring_token "$name" || token_rc=$?
    case $token_rc in
        0|3) ;;   # 3: the device never had a ring token, which is the usual case
        *)
            echo "warning: a ring token of '$name' (if it has one) was NOT revoked: $RING_FAILURE" >&2
            echo "warning: if it has one, revoke it as your own user: $(ring_revoke_hint "$name")" >&2
            ;;
    esac
    echo "Device '$name' revoked. Apply it with: sudo $SCRIPT_DIR/oura-access.sh install"
}

cmd_list() {
    load_settings
    echo "Address: https://$HOST:$PORT  (backend 127.0.0.1:$BACKEND_PORT)"
    echo "Server certificate expires: $("$OPENSSL" x509 -in "$PKI_DIR/server.crt" -noout -enddate | cut -d= -f2)"
    echo "Devices:"
    local found=0 name
    while read -r _ _ _ name; do
        [ -n "$name" ] || continue
        found=1
        echo "  $name (expires $("$OPENSSL" x509 -in "$PKI_DIR/devices/$name.crt" -noout -enddate | cut -d= -f2))"
    done < "$DEVICES_MAP"
    [ "$found" = 1 ] || echo "  (none)"
}

# iOS fetches home-screen icons from a system process that doesn't present the device key, so
# nginx refuses it and iOS falls back to a letter. A Web Clip profile carries the icon itself,
# which keeps "no response without a key" intact.
cmd_icon_profile() {
    refuse_root icon-profile
    load_settings
    # Held to the end, so that a backup never copies the profile half written.
    state_lock || die "nothing was changed"
    local icon="$SCRIPT_DIR/../../frontend/public/apple-touch-icon.png"
    local out="$PKI_DIR/home-screen-icon.mobileconfig"
    [ -f "$icon" ] || die "icon not found: $icon"
    local icon_b64
    icon_b64=$(base64 -w 64 < "$icon")
    cat > "$out" <<PROFILE
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>PayloadContent</key>
    <array>
        <dict>
            <key>PayloadType</key>
            <string>com.apple.webClip.managed</string>
            <key>PayloadVersion</key>
            <integer>1</integer>
            <key>PayloadIdentifier</key>
            <string>local.crackedoura.webclip.app</string>
            <key>PayloadUUID</key>
            <string>$(new_uuid)</string>
            <key>PayloadDisplayName</key>
            <string>Cracked Oura</string>
            <key>Label</key>
            <string>Cracked Oura</string>
            <key>URL</key>
            <string>https://$HOST:$PORT/</string>
            <key>Icon</key>
            <data>
$icon_b64
            </data>
            <key>FullScreen</key>
            <true/>
            <key>Precomposed</key>
            <true/>
            <key>IsRemovable</key>
            <true/>
        </dict>
    </array>
    <key>PayloadDisplayName</key>
    <string>Cracked Oura home screen icon</string>
    <key>PayloadDescription</key>
    <string>Adds Cracked Oura to the home screen. Opening it still needs the device key profile.</string>
    <key>PayloadIdentifier</key>
    <string>local.crackedoura.webclip</string>
    <key>PayloadType</key>
    <string>Configuration</string>
    <key>PayloadUUID</key>
    <string>$(new_uuid)</string>
    <key>PayloadVersion</key>
    <integer>1</integer>
    <key>PayloadRemovalDisallowed</key>
    <false/>
</dict>
</plist>
PROFILE
    echo "Wrote $out"
    echo "Install it on the iPhone (AirDrop works; no password), then delete the old home-screen icon."
}

# A value as the replacement text of a sed `s|...|...|` command, taken literally. Unescaped, a
# "|", "&" or "\" would change the command, and a line break would end it and let the rest of the
# value run as further sed commands (GNU sed has one that runs a shell command).
sed_literal() {
    local value=$1
    case $value in *$'\n'*) die "a line break cannot be part of the site configuration" ;; esac
    value=${value//\\/\\\\}
    value=${value//|/\\|}
    value=${value//&/\\&}
    printf '%s' "$value"
}

render_site() {
    local listen conf_dir host backend_port
    listen=$(sed_literal "$1")
    conf_dir=$(sed_literal "$2")
    host=$(sed_literal "$HOST")
    backend_port=$(sed_literal "$BACKEND_PORT")
    sed -e "s|@LISTEN@|$listen|g" -e "s|@HOST@|$host|g" -e "s|@CONF_DIR@|$conf_dir|g" \
        -e "s|@BACKEND_PORT@|$backend_port|g" "$TEMPLATE"
}

INSTALL_TMP=""
LIVE=()          # what install changes in nginx; $INSTALL_TMP/live/<index> holds each one as it was
LIVE_SAVED=""    # "saved" from the first change, "reload" while nginx reloads, "" once it has: any exit puts LIVE back
NEW_CONF_DIR=""  # set when NGINX_CONF_DIR did not exist before

# Puts each path of LIVE back as it was, or removes it if it was not there. Returns 1 if a step failed.
put_back_live() {
    local i rc=0
    for i in "${!LIVE[@]}"; do
        rm -f -- "${LIVE[i]}" || rc=1
        if [ -e "$INSTALL_TMP/live/$i" ] || [ -L "$INSTALL_TMP/live/$i" ]; then
            cp -a -- "$INSTALL_TMP/live/$i" "${LIVE[i]}" || rc=1
        fi
    done
    if [ -n "$NEW_CONF_DIR" ] && [ -d "$NGINX_CONF_DIR" ]; then rmdir -- "$NGINX_CONF_DIR" || rc=1; fi
    return "$rc"
}

# Not by exit status: after a signal (Ctrl-C, a dropped SSH session) the EXIT trap can see the 0 of the command
# before. LIVE_SAVED is set only from the first change until the reload succeeds, so any exit then is a failure.
install_exit() {
    trap '' INT TERM HUP   # a second signal does not stop the put-back
    if [ -n "$LIVE_SAVED" ]; then
        if ! put_back_live; then
            echo "error: the nginx files could not all be put back; fix them (sudo nginx -t) before nginx restarts" >&2
        elif [ "$LIVE_SAVED" = reload ]; then
            echo "The nginx files are back as they were before this install, but nginx may already have loaded the" \
                "new ones: run 'sudo nginx -t && sudo systemctl reload nginx' to load these." >&2
        else
            echo "The nginx files are back as they were before this install; nginx was not reloaded." >&2
        fi
    fi
    rm -rf -- "$INSTALL_TMP"
}

cmd_install() {
    [ "$(id -u)" = 0 ] || die "run with sudo: sudo $0 install"
    # Entered once by its real path, and every file below is read by its name in it: the working directory holds
    # its inode, so pki/ or a parent swapped for a link later changes nothing root reads. init runs only as the
    # owner, so a pki/ that root owns is not one it made.
    cd -P -- "$PKI_DIR" 2>/dev/null || die "run 'oura-access.sh init <hostname>' first"
    [ "$(stat -c %u .)" != 0 ] || die "$PKI_DIR is owned by root; refusing to install from it"
    load_settings access.env
    [ -s devices.map ] || echo "warning: no devices yet; nobody will be able to connect" >&2

    # Removed on every way out, also when a later step fails under set -e. The trap names a function, which reads
    # the variable when it runs: a path pasted into the trap text would be run as shell code, and this runs as root.
    INSTALL_TMP=$(mktemp -d)
    trap install_exit EXIT
    # Each file root takes from pki/ is read once (read_capped), into root's own directory, and only that copy is
    # checked and installed: a change to pki/ after this is not installed.
    local name
    for name in ca.crt server.crt server.key devices.map; do
        [ ! -L "$name" ] && [ -f "$name" ] \
            || die "$PKI_DIR/$name is a symbolic link or not a regular file; refusing to install it"
        read_capped "$name" > "$INSTALL_TMP/$name" 2>/dev/null \
            || die "$PKI_DIR/$name could not be read, or is a symbolic link; refusing to install it"
        [ "$(stat -c %s -- "$INSTALL_TMP/$name")" -le "$READ_MAX" ] \
            || die "$PKI_DIR/$name is over 1 MiB; refusing to install it"
    done
    # nginx includes devices.map in its configuration, read as root: a line other than the ones add-device and
    # add-app write (or a comment, or a blank line) could be any directive.
    local bad rc=0
    bad=$(LC_ALL=C grep -a -m 1 -nvxE '[0-9a-f]{40} 1; # [a-z0-9][a-z0-9-]{0,31}|[[:blank:]]*(#[^[:cntrl:]]*)?' \
        -- "$INSTALL_TMP/devices.map") || rc=$?
    case $rc in
        1) ;;
        0) die "$DEVICES_MAP line ${bad%%:*} is not '<fingerprint> 1; # <name>', a comment or blank; refusing to install it" ;;
        *) die "could not check $DEVICES_MAP" ;;
    esac

    # nginx can test only the live files, so they change before it can. What was there is kept, and install_exit
    # puts it back on a failure before the reload: a configuration nginx refuses stops every site at its next start.
    LIVE=("$NGINX_CONF_DIR/ca.crt" "$NGINX_CONF_DIR/server.crt" "$NGINX_CONF_DIR/devices.map"
          "$NGINX_CONF_DIR/server.key" "$NGINX_SITE" "$NGINX_LINK")
    mkdir -- "$INSTALL_TMP/live"
    [ -d "$NGINX_CONF_DIR" ] || NEW_CONF_DIR=1
    local i
    for i in "${!LIVE[@]}"; do
        if [ -e "${LIVE[i]}" ] || [ -L "${LIVE[i]}" ]; then cp -a -- "${LIVE[i]}" "$INSTALL_TMP/live/$i"; fi
    done
    LIVE_SAVED=saved

    echo "Installing certificates into $NGINX_CONF_DIR..."
    install -d -m 0700 -o root -g root "$NGINX_CONF_DIR"
    install -m 0644 -o root -g root "$INSTALL_TMP/ca.crt" "$INSTALL_TMP/server.crt" "$INSTALL_TMP/devices.map" \
        "$NGINX_CONF_DIR/"
    install -m 0600 -o root -g root "$INSTALL_TMP/server.key" "$NGINX_CONF_DIR/"

    echo "Writing $NGINX_SITE (port $PORT)..."
    render_site "$PORT" "$NGINX_CONF_DIR" > "$INSTALL_TMP/site"
    install -m 0644 -o root -g root "$INSTALL_TMP/site" "$NGINX_SITE"
    ln -sf "$NGINX_SITE" "$NGINX_LINK"

    nginx -t || die "nginx -t refused the new configuration"
    LIVE_SAVED=reload
    systemctl reload nginx
    LIVE_SAVED=""

    if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
        echo "Allowing TCP $PORT through ufw..."
        ufw allow "$PORT/tcp" comment "Cracked Oura (client certificate required)" >/dev/null
    fi

    echo "Installed. Forward TCP $PORT on your router to this machine, then open https://$HOST:$PORT on a device with a key."
}

# For tests: render the site config with custom paths without touching /etc.
cmd_render() {
    load_settings
    render_site "${1:?listen}" "${2:?conf dir}"
}

case "${1:-}" in
    init) shift; cmd_init "$@" ;;
    add-device) shift; cmd_add_device "$@" ;;
    add-app) shift; cmd_add_app "$@" ;;
    revoke-device) shift; cmd_revoke_device "$@" ;;
    list) cmd_list ;;
    icon-profile) cmd_icon_profile ;;
    install) cmd_install ;;
    render) shift; cmd_render "$@" ;;
    *) sed -n '2,/^[^#]/s/^# \{0,1\}//p' "$0"; exit 1 ;;   # the opening comment, without the code after it
esac
