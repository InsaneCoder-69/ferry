#!/bin/bash
# Creates a free, self-signed code-signing identity for Ferry in its own keychain (no Apple Developer account).
# Why: an ad hoc signature changes on every build, so macOS forgets Ferry's privacy grants (notifications, local
# network, Bluetooth) after each update. A stable certificate keeps the app's identity, and with it those grants.
# Gatekeeper still shows its "downloaded from the internet" prompt once, as for any app that isn't notarized.
# Usage: scripts/make-signing-identity.sh   (then scripts/bundle.sh picks it up automatically)
set -euo pipefail
DIR="$HOME/.ferry-signing"; KC="$DIR/ferry-signing.keychain-db"; NAME="Ferry Self-Signed"
mkdir -p "$DIR"; chmod 700 "$DIR"
if [ -f "$KC" ]; then echo "already exists: $KC"; exit 0; fi
PW="$(openssl rand -hex 16)"; echo "$PW" > "$DIR/keychain-password"; chmod 600 "$DIR/keychain-password"
cat > "$DIR/cert.cnf" <<EOF
[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN=$NAME
[ext]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
EOF
openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -keyout "$DIR/key.pem" -out "$DIR/cert.pem" -config "$DIR/cert.cnf" 2>/dev/null
openssl pkcs12 -export -legacy -inkey "$DIR/key.pem" -in "$DIR/cert.pem" -out "$DIR/id.p12" -passout pass:"$PW" 2>/dev/null \
  || openssl pkcs12 -export -inkey "$DIR/key.pem" -in "$DIR/cert.pem" -out "$DIR/id.p12" -passout pass:"$PW"
security create-keychain -p "$PW" "$KC"
security set-keychain-settings "$KC"                 # no auto-lock timeout
security unlock-keychain -p "$PW" "$KC"
security import "$DIR/id.p12" -k "$KC" -P "$PW" -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$PW" "$KC" >/dev/null
rm -f "$DIR/key.pem" "$DIR/id.p12" "$DIR/cert.cnf"
echo "created: $NAME in $KC"
