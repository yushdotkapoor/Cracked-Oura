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
#   oura-access.sh add-app <name>           issue a key and a pairing bundle for the ring app
#   oura-access.sh revoke-device <name>     remove a device (then run install again)
#   oura-access.sh list                     show devices and expiry dates
#   oura-access.sh icon-profile             profile that puts the app (with its icon) on an iPhone home screen
#   sudo oura-access.sh install             copy certificates + site config into nginx, open the port, reload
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
NGINX_SITE=/etc/nginx/sites-available/cracked-oura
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
SETTINGS="$PKI_DIR/access.env"
DEVICES_MAP="$PKI_DIR/devices.map"

load_settings() {
    [ -f "$SETTINGS" ] || die "run 'oura-access.sh init <hostname>' first"
    # shellcheck disable=SC1090
    . "$SETTINGS"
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
    local host=${1:-} port=${2:-}
    [ -n "$host" ] || die "usage: oura-access.sh init <hostname> [port]"
    [[ $host =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || die "invalid hostname: $host"
    host=$(echo "$host" | tr 'A-Z' 'a-z')

    mkdir -p "$PKI_DIR/devices"
    chmod 700 "$PKI_DIR" "$PKI_DIR/devices"

    if [ -f "$SETTINGS" ]; then
        # shellcheck disable=SC1090
        . "$SETTINGS"
        [ "$HOST" = "$host" ] || die "this CA is limited to $HOST; use a new CRACKED_OURA_PKI_DIR for $host"
        port=${port:-$PORT}
    fi
    port=${port:-27443}
    [[ $port =~ ^[0-9]+$ ]] && [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || die "invalid port: $port"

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

    [ -f "$DEVICES_MAP" ] || : > "$DEVICES_MAP"
    printf 'HOST=%s\nPORT=%s\nBACKEND_PORT=%s\n' "$host" "$port" "${BACKEND_PORT:-27419}" > "$SETTINGS"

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
    local name=${1:-}
    [[ $name =~ ^[a-z0-9][a-z0-9-]{0,31}$ ]] || die "usage: oura-access.sh add-device <name>  (lowercase letters, digits, dashes)"
    load_settings
    local dir="$PKI_DIR/devices"
    [ ! -f "$dir/$name.crt" ] || die "device '$name' already exists (revoke it first to reissue)"

    issue_device_files "$name"
    write_mobileconfig "$name" "$dir/$name.mobileconfig"

    local fp
    fp=$(device_fingerprint "$name")
    echo "$fp 1; # $name" >> "$DEVICES_MAP"

    echo "Device '$name' added. Its files:"
    echo "  $dir/$name.mobileconfig   install this on the device (iPhone or Mac)"
    echo "  $dir/$name.password       the password the device asks for during install"
    echo "Then run: sudo $SCRIPT_DIR/oura-access.sh install"
}

# ---- BEGIN ring CLI boundary -------------------------------------------------------------------
# The one place this script calls the backend's `ring` commands (`ring add-device` and
# `ring revoke-device`, design B1/B2). It runs them from the repository root with the backend's
# own interpreter and as the owner, never as root: the files they write in the data directory
# must stay owned by the owner. The device token never passes through this script: the CLI writes
# it into the bundle file itself, so it is in no argument list and in no output of ours.
RING_PYTHON="$REPO_ROOT/backend/venv/bin/python"

ring_cli() {
    [ "$(id -u)" != 0 ] || die "refusing to run the ring commands as root; run this without sudo"
    [ -x "$RING_PYTHON" ] || die "backend interpreter not found: $RING_PYTHON"
    ( cd "$REPO_ROOT" && exec "$RING_PYTHON" -m backend.src.cli ring "$@" )
}
# ---- END ring CLI boundary ---------------------------------------------------------------------

# Revokes the ring token called <name>, if there is one. Returns 0 when it was revoked, 3 when no
# token has that name (the usual case: only app devices have one), anything else on failure, after
# showing what the command said. Quiet on 0 and 3 so revoke-device prints what it always printed.
revoke_ring_token() {
    local name=$1 out rc=0
    # Token names follow the device-name pattern, so no token can have any other name.
    [[ $name =~ ^[a-z0-9][a-z0-9-]{0,31}$ ]] || return 3
    out=$(ring_cli revoke-device "$name" 2>&1 >/dev/null) || rc=$?
    case $rc in
        0|3) ;;
        *) [ -z "$out" ] || printf '%s\n' "$out" >&2 ;;
    esac
    return "$rc"
}

# State of an add-app in progress, for add_app_rollback.
ADD_APP_NAME=""
ADD_APP_MAP_LINE=""
ADD_APP_BUNDLE_DIR=""

# Runs when add-app stops before it finished (error, Ctrl-C, kill): nothing half-made stays behind,
# in particular no certificate on the device list without its token and no bundle in /tmp.
add_app_rollback() {
    local rc=$?
    trap - EXIT INT TERM HUP
    set +e
    if [ -n "$ADD_APP_BUNDLE_DIR" ]; then
        rm -rf -- "$ADD_APP_BUNDLE_DIR"
    fi
    if [ -n "$ADD_APP_MAP_LINE" ] && [ -f "$DEVICES_MAP" ]; then
        grep -vxF -- "$ADD_APP_MAP_LINE" "$DEVICES_MAP" > "$DEVICES_MAP.tmp"
        mv -f -- "$DEVICES_MAP.tmp" "$DEVICES_MAP"
    fi
    if [ -n "$ADD_APP_NAME" ]; then
        local ext
        for ext in key csr ext crt password p12; do
            rm -f -- "$PKI_DIR/devices/$ADD_APP_NAME.$ext"
        done
        echo "add-app did not finish: the certificate of '$ADD_APP_NAME' was removed again." >&2
    fi
    exit "$rc"
}

cmd_add_app() {
    local name=${1:-}
    [[ $name =~ ^[a-z0-9][a-z0-9-]{0,31}$ ]] || die "usage: oura-access.sh add-app <name>  (lowercase letters, digits, dashes)"
    [ "$(id -u)" != 0 ] || die "add-app must not run as root (it writes the ring token as your own user); run it without sudo"
    load_settings
    [ -x "$RING_PYTHON" ] || die "backend interpreter not found: $RING_PYTHON"
    local dir="$PKI_DIR/devices"
    [ ! -f "$dir/$name.crt" ] || die "device '$name' already exists (revoke it first to reissue)"

    ADD_APP_NAME=$name
    trap add_app_rollback EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP

    issue_device_files "$name"

    local fp
    fp=$(device_fingerprint "$name")
    [[ $fp =~ ^[0-9a-f]{40}$ ]] || die "could not read the certificate fingerprint"
    ADD_APP_MAP_LINE="$fp 1; # $name"
    echo "$ADD_APP_MAP_LINE" >> "$DEVICES_MAP"

    # mktemp -d makes the directory with mode 0700; the chmod says so again in case of an odd mktemp.
    ADD_APP_BUNDLE_DIR=$(mktemp -d "${TMPDIR:-/tmp}/oura-app-bundle.XXXXXXXXXX")
    chmod 700 "$ADD_APP_BUNDLE_DIR"
    local bundle="$ADD_APP_BUNDLE_DIR/$name.ouraring"

    # Absolute paths: the command runs from the repository root, not from the PKI directory.
    # Its standard output is dropped in case it shows the token; errors still reach the terminal.
    if ! ring_cli add-device "$name" --p12 "$dir/$name.p12" --ca "$PKI_DIR/ca.crt" \
            --url "https://$HOST:$PORT" --cert-sha1 "$fp" --bundle-out "$bundle" >/dev/null; then
        echo "error: 'ring add-device $name' failed, so no bundle was made." >&2
        echo "If 'ring list-devices' shows a device named '$name', that name is taken (also by a revoked one): pick another." >&2
        exit 1
    fi
    [ -s "$bundle" ] || die "'ring add-device' reported success but wrote no bundle"
    chmod 600 "$bundle"

    trap - EXIT INT TERM HUP
    echo "App device '$name' added. Its files:"
    echo "  $bundle   the pairing bundle: AirDrop it to the iPhone and open it with the app"
    echo "  $dir/$name.password       the password the app asks for when it imports the bundle"
    echo "Then run: sudo $SCRIPT_DIR/oura-access.sh install"
    echo "Delete the bundle after the transfer: rm -r $ADD_APP_BUNDLE_DIR"
    echo "Do not save the bundle in a folder that syncs to iCloud or another cloud."
}

cmd_revoke_device() {
    local name=${1:-}
    [ -n "$name" ] || die "usage: oura-access.sh revoke-device <name>"
    load_settings
    local token_rc=0
    if ! grep -q "# $name\$" "$DEVICES_MAP"; then
        # No certificate by that name. A ring token may still be left from a revoke that was cut
        # short, so it gets its chance (not as root, which never runs the ring commands).
        [ "$(id -u)" != 0 ] || die "no device named '$name'"
        revoke_ring_token "$name" || token_rc=$?
        case $token_rc in
            0) echo "Device '$name' had no certificate on the list; its ring token is revoked."; return 0 ;;
            3) die "no device named '$name'" ;;
            *) die "no device named '$name' on the certificate list, and checking for a ring token failed" ;;
        esac
    fi
    grep -v "# $name\$" "$DEVICES_MAP" > "$DEVICES_MAP.tmp" || true
    mv "$DEVICES_MAP.tmp" "$DEVICES_MAP"
    mkdir -p "$PKI_DIR/devices/revoked"
    for f in "$PKI_DIR/devices/$name".*; do
        [ -e "$f" ] && mv "$f" "$PKI_DIR/devices/revoked/$(basename "$f").$(date +%Y%m%d%H%M%S)"
    done

    # The certificate is off the list before the token is looked at, so a failure below can never
    # leave the certificate in place.
    if [ "$(id -u)" = 0 ]; then
        echo "warning: run as root, so a ring token of '$name' (if it has one) was NOT revoked." >&2
        echo "warning: run this as your own user: (cd $REPO_ROOT && backend/venv/bin/python -m backend.src.cli ring revoke-device $name)" >&2
    else
        revoke_ring_token "$name" || token_rc=$?
        case $token_rc in
            0|3) ;;   # 3: the device never had a ring token, which is the usual case
            *)
                echo "error: the certificate of '$name' is revoked, but revoking its ring token failed." >&2
                echo "error: run 'sudo $SCRIPT_DIR/oura-access.sh install' now, then run 'revoke-device $name' again." >&2
                exit 1
                ;;
        esac
    fi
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
    load_settings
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

render_site() {
    local listen=$1 conf_dir=$2
    sed -e "s|@LISTEN@|$listen|g" -e "s|@HOST@|$HOST|g" -e "s|@CONF_DIR@|$conf_dir|g" \
        -e "s|@BACKEND_PORT@|$BACKEND_PORT|g" "$TEMPLATE"
}

cmd_install() {
    [ "$(id -u)" = 0 ] || die "run with sudo: sudo $0 install"
    load_settings
    [ -s "$DEVICES_MAP" ] || echo "warning: no devices yet; nobody will be able to connect" >&2

    echo "Installing certificates into $NGINX_CONF_DIR..."
    install -d -m 0700 -o root -g root "$NGINX_CONF_DIR"
    install -m 0644 -o root -g root "$PKI_DIR/ca.crt" "$PKI_DIR/server.crt" "$DEVICES_MAP" "$NGINX_CONF_DIR/"
    install -m 0600 -o root -g root "$PKI_DIR/server.key" "$NGINX_CONF_DIR/"

    echo "Writing $NGINX_SITE (port $PORT)..."
    local tmp
    tmp=$(mktemp)
    # Removed on every way out, also when a later step fails under set -e.
    # shellcheck disable=SC2064
    trap "rm -f -- '$tmp'" EXIT
    render_site "$PORT" "$NGINX_CONF_DIR" > "$tmp"
    install -m 0644 -o root -g root "$tmp" "$NGINX_SITE"
    rm -f "$tmp"
    ln -sf "$NGINX_SITE" /etc/nginx/sites-enabled/cracked-oura

    nginx -t
    systemctl reload nginx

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
    *) sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
