#!/bin/bash
# Builds the files for a GitHub release (MASTER-PLAN P6.3, SECURITY fix 6). It never publishes anything: it writes
# build/release/ and prints what to attach. Refuses to go on when:
#   - the phone app would be signed with a debug key (no FERRY_RELEASE_KS, or the certificate is the debug one);
#   - docs/release-cert.sha256 exists and the certificate differs from it (a changed key forces every phone to
#     reinstall, so it must never happen by accident);
#   - the Mac app is ad-hoc signed (each build would look like a new app to macOS);
#   - the tests fail.
# Usage: FERRY_RELEASE_KS=/path/key.p12 FERRY_RELEASE_KS_PASS=... [FERRY_RELEASE_ALIAS=ferry] scripts/release.sh 1.1.0
set -euo pipefail
cd "$(dirname "$0")/.."
V="${1:?usage: scripts/release.sh <version, e.g. 1.1.0>}"
[[ "$V" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "version must look like 1.2.3"; exit 1; }
[ -n "${FERRY_RELEASE_KS:-}" ] && [ -f "$FERRY_RELEASE_KS" ] || { echo "REFUSED: FERRY_RELEASE_KS must name the release key (a release is never debug-signed)"; exit 1; }
[ -n "${FERRY_RELEASE_KS_PASS:-}" ] || { echo "REFUSED: FERRY_RELEASE_KS_PASS is empty"; exit 1; }
BT="${ANDROID_HOME:-/opt/homebrew/share/android-commandlinetools}/build-tools/36.0.0"
OUT=build/release; rm -rf "$OUT"; mkdir -p "$OUT"

echo "== tests"
swift build -c release > /dev/null
swift run -c release ferry-harness | grep -E '^[0-9]+ checks passed, 0 failed$' || { echo "REFUSED: harness failed"; exit 1; }

echo "== phone app (release key)"
android/build.sh | tail -1
cert=$("$BT/apksigner" verify --print-certs android/build/Ferry.apk | grep -m1 'SHA-256 digest' | awk '{print $NF}')
dbg=""
if [ -f "$HOME/.android/debug.keystore" ]; then
  dbg=$(keytool -list -v -keystore "$HOME/.android/debug.keystore" -storepass android 2>/dev/null | grep -m1 'SHA256:' \
        | sed 's/.*SHA256: //; s/://g' | tr 'A-F' 'a-f')
fi
[ -n "$cert" ] || { echo "REFUSED: could not read the APK's certificate"; exit 1; }
[ "$cert" != "$dbg" ] || { echo "REFUSED: the APK is signed with the debug key"; exit 1; }
if [ -f docs/release-cert.sha256 ]; then
  want=$(tr -d ' \n' < docs/release-cert.sha256 | tr 'A-F' 'a-f')
  [ "$cert" = "$want" ] || { echo "REFUSED: the release key changed ($cert, docs/release-cert.sha256 says $want)"; exit 1; }
else
  echo "NOTE: no docs/release-cert.sha256 yet; after checking it, pin this certificate with:"
  echo "      echo $cert > docs/release-cert.sha256"
fi
cp android/build/Ferry.apk "$OUT/Ferry-$V.apk"
FERRY_FLAVOR=fdroid android/build.sh | tail -1
android/push/check-fdroid.sh
cp android/build/Ferry.apk "$OUT/Ferry-$V-no-google.apk"

echo "== Mac app"
scripts/bundle.sh > /dev/null
req=$(codesign -d -r- build/Ferry.app 2>&1 | grep -m1 'designated =>' || true)
case "$req" in *"certificate leaf"*) ;; *) echo "REFUSED: Ferry.app is ad-hoc signed (needs the Ferry signing identity: scripts/make-signing-identity.sh)"; exit 1;; esac
kb=$(du -sk build/Ferry.app | cut -f1); [ "$kb" -lt 5120 ] || { echo "REFUSED: Ferry.app is ${kb} KB (limit 5 MB)"; exit 1; }
ditto -c -k --keepParent build/Ferry.app "$OUT/Ferry-$V-mac.zip"

echo "== checksums"
(cd "$OUT" && shasum -a 256 Ferry-* > SHA256SUMS && cat SHA256SUMS)
echo "phone certificate SHA-256: $cert"
echo
echo "Ready in $OUT (nothing was published). Attach these files to the GitHub release for v$V."
