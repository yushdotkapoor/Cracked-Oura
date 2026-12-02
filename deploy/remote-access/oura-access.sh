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
#   oura-access.sh revoke-device <name>     remove a device (then run install again)
#   oura-access.sh list                     show devices and expiry dates
#   oura-access.sh icon-profile             profile that puts the app (with its icon) on an iPhone home screen
#   sudo oura-access.sh install             copy certificates + site config into nginx, open the port, reload
#
# Files live in ~/.local/share/CrackedOura/pki (override with CRACKED_OURA_PKI_DIR).
set -euo pipefail
umask 077

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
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

cmd_add_device() {
    local name=${1:-}
    [[ $name =~ ^[a-z0-9][a-z0-9-]{0,31}$ ]] || die "usage: oura-access.sh add-device <name>  (lowercase letters, digits, dashes)"
    load_settings
    local dir="$PKI_DIR/devices"
    [ ! -f "$dir/$name.crt" ] || die "device '$name' already exists (revoke it first to reissue)"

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
    write_mobileconfig "$name" "$dir/$name.mobileconfig"

    local fp
    fp=$("$OPENSSL" x509 -in "$dir/$name.crt" -noout -fingerprint -sha1 | cut -d= -f2 | tr -d ':' | tr 'A-F' 'a-f')
    echo "$fp 1; # $name" >> "$DEVICES_MAP"

    echo "Device '$name' added. Its files:"
    echo "  $dir/$name.mobileconfig   install this on the device (iPhone or Mac)"
    echo "  $dir/$name.password       the password the device asks for during install"
    echo "Then run: sudo $SCRIPT_DIR/oura-access.sh install"
}

cmd_revoke_device() {
    local name=${1:-}
    [ -n "$name" ] || die "usage: oura-access.sh revoke-device <name>"
    load_settings
    grep -q "# $name\$" "$DEVICES_MAP" || die "no device named '$name'"
    grep -v "# $name\$" "$DEVICES_MAP" > "$DEVICES_MAP.tmp" || true
    mv "$DEVICES_MAP.tmp" "$DEVICES_MAP"
    mkdir -p "$PKI_DIR/devices/revoked"
    for f in "$PKI_DIR/devices/$name".*; do
        [ -e "$f" ] && mv "$f" "$PKI_DIR/devices/revoked/$(basename "$f").$(date +%Y%m%d%H%M%S)"
    done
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
    revoke-device) shift; cmd_revoke_device "$@" ;;
    list) cmd_list ;;
    icon-profile) cmd_icon_profile ;;
    install) cmd_install ;;
    render) shift; cmd_render "$@" ;;
    *) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
