#!/bin/bash
# Makes the backup key on this Mac: the first half of the backup setup (docs/backup.md, "One-time setup").
#
#   deploy/mac/backup-key.sh
#
# 1. Creates the GPG key "Cracked Oura backup" (gpg asks for a passphrase: pick a strong one and keep it in
#    your password manager). If this Mac's keyring already holds exactly one usable secret key of that name,
#    it uses that one instead. A revoked or expired one does not count: after revoking the key, this makes
#    a new one.
# 2. Exports the secret key (gpg asks for the passphrase again) and its revocation certificate into ONE new
#    folder, ~/cracked-oura-backup-key-<date>.<6 characters>, mode 0700.
# 3. Prints the public key and its fingerprint. Paste the public key into deploy/backup-setup.sh on the
#    server, and check that the server prints the same fingerprint (docs/setup.md step 3).
# Then move that folder into your password manager or onto a USB stick that stays offline, and delete it
# from the Mac: without the secret key and its passphrase, no backup can ever be opened again.
# The secret key is never printed. Needs gpg (brew install gnupg).
# Exit code: 0 done, 1 failed, 2 wrong usage (or this bash cannot parse the script).
# Written for macOS's /bin/bash 3.2: no associative arrays, no mapfile, no ${x,,}.

# The whole file is parsed before anything runs (bash reads a script one command at a time).
"$BASH" -n "$0" || { echo "backup-key: this bash ($BASH_VERSION) cannot parse $0; nothing was changed." >&2; exit 2; }

set -u -o pipefail
umask 077
export LC_ALL=C

uid="Cracked Oura backup"
die() {
    echo "backup-key: $*" >&2
    exit 1
}

if [ $# -gt 0 ]; then
    sed -n '4p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
fi
command -v gpg >/dev/null 2>&1 || die "gpg is not installed: brew install gnupg"
# A terminal pinentry asks for the passphrase on this terminal.
if [ -t 0 ]; then
    GPG_TTY=$(tty)
    export GPG_TTY
fi

# The fingerprints of the secret keys whose user id is exactly $uid, leaving out revoked (r) and expired (e) ones.
secret_fprs() {
    gpg --batch --with-colons --list-secret-keys -- "=$uid" 2>/dev/null |
        awk -F: '$1 == "sec" { want = ($2 != "r" && $2 != "e"); next } want && $1 == "fpr" { print $10; want = 0 }'
}

fpr=$(secret_fprs)
case $(printf '%s' "$fpr" | grep -c .) in
0)
    echo "Creating the GPG key \"$uid\". gpg asks for a passphrase: pick a strong one and keep it in your password manager."
    # --yes: create it even though a revoked or expired key has this name.
    gpg --yes --quick-generate-key "$uid" default default never || die "gpg could not create the key; nothing was exported."
    fpr=$(secret_fprs)
    [ "$(printf '%s' "$fpr" | grep -c .)" = 1 ] || die "cannot find the key gpg just created; nothing was exported."
    ;;
1) echo "Using the existing key \"$uid\"." ;;
*) die "this keyring holds more than one secret key named \"$uid\"; this script handles exactly one. Nothing was exported." ;;
esac
printf '%s' "$fpr" | grep -Eq '^[0-9A-F]{40}$|^[0-9A-F]{64}$' || die "unexpected fingerprint from gpg; nothing was exported."

dir=$(mktemp -d "$HOME/cracked-oura-backup-key-$(date +%Y%m%d).XXXXXX") || die "cannot create a folder in your home folder."
kept=0
# A run that stops half-way leaves no secret key behind.
trap '[ "$kept" = 1 ] || rm -rf "$dir"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
chmod 700 "$dir" || die "cannot set the folder's mode."

# gpg writes a revocation certificate for every key it creates.
rev=${GNUPGHOME:-$HOME/.gnupg}/openpgp-revocs.d/$fpr.rev
rev_note="revocation-certificate.rev, to revoke the key if the secret key is ever exposed"
if [ -f "$rev" ]; then
    cp "$rev" "$dir/revocation-certificate.rev" || die "cannot copy the revocation certificate."
else
    rev_note="NO revocation certificate: gpg has none for this key. Make one into the folder with
    gpg --output \"$dir/revocation-certificate.rev\" --gen-revoke $fpr"
fi
echo "Exporting the secret key. gpg asks for the key's passphrase."
gpg --armor --output "$dir/secret-key.asc" --export-secret-keys -- "$fpr" ||
    die "gpg could not export the secret key; nothing was kept."
grep -q 'BEGIN PGP PRIVATE KEY BLOCK' "$dir/secret-key.asc" 2>/dev/null ||
    die "gpg wrote no secret key; nothing was kept."
public=$(gpg --armor --export-options export-minimal --export -- "$fpr") && [ -n "$public" ] ||
    die "gpg could not export the public key; nothing was kept."
kept=1

echo
echo "The backup key \"$uid\", fingerprint:"
echo "  $fpr"
echo
echo "The PUBLIC key. Copy every line from -----BEGIN to -----END and paste it into deploy/backup-setup.sh on"
echo "the server, which must print the same fingerprint (see docs/setup.md step 3):"
echo
printf '%s\n' "$public"
echo
echo "The secret key and the revocation certificate are in this new folder (mode 0700):"
echo "  $dir"
echo "    secret-key.asc, protected by the passphrase"
echo "    $rev_note"
echo "Move the folder into your password manager or onto a USB stick that stays offline (see docs/setup.md"
echo "step 3). Then delete it here:"
printf '  rm -rf %q\n' "$dir"
echo "Without the secret key and its passphrase, no backup can ever be opened again."
