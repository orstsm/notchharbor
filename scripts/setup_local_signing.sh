#!/bin/zsh
# Creates a code-signing certificate that exists only on this Mac, so macOS
# recognizes each local build as the same app and keeps its privacy approvals.
# It is self-signed: not trusted by Apple or by other Macs, and it changes no
# system trust settings. Remove it in Keychain Access at any time.
set -euo pipefail
umask 077

NAME="NotchHarbor Local Signing"
KEYCHAIN="${1:-$HOME/Library/Keychains/login.keychain-db}"

if security find-certificate -c "$NAME" "$KEYCHAIN" >/dev/null 2>&1; then
    echo "“$NAME” already exists. Nothing to do."
    exit 0
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
cat > "$WORK/certificate.cnf" <<CONFIG
[req]
distinguished_name=name
x509_extensions=usage
prompt=no
[name]
CN=$NAME
[usage]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
CONFIG

# The key is on disk only until the import below, in a private folder.
/usr/bin/openssl req -x509 -newkey rsa:2048 -sha256 -nodes -days 3650 -config "$WORK/certificate.cnf" \
    -keyout "$WORK/key.pem" -out "$WORK/certificate.pem" 2>/dev/null
TRANSFER="$(/usr/bin/openssl rand -hex 16)" # Protects the file for the next two commands only.
TRANSFER="$TRANSFER" /usr/bin/openssl pkcs12 -export -inkey "$WORK/key.pem" -in "$WORK/certificate.pem" \
    -name "$NAME" -passout env:TRANSFER -out "$WORK/identity.p12"
# -x: the key can sign but cannot be exported. Only codesign may ask to use it.
security import "$WORK/identity.p12" -k "$KEYCHAIN" -P "$TRANSFER" -x -T /usr/bin/codesign >/dev/null

echo "Created “$NAME”. build.sh now uses it automatically."
echo "On the next build macOS asks for your Mac password once; choose Always Allow."
