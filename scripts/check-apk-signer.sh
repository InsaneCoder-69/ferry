#!/bin/bash
# Prints an APK's signing certificate and fails if it is an Android debug certificate (SECURITY.md fix 6, P6.8).
# Debug means either: the certificate's owner is "CN=Android Debug" (what every SDK's debug.keystore uses), or its
# SHA-256 equals this machine's ~/.android/debug.keystore certificate. With docs/release-cert.sha256 present the
# certificate must also equal that pinned release certificate (a changed key would force every phone to reinstall).
# Usage: scripts/check-apk-signer.sh <apk> [more apks]. Exit 0 = every APK is release-signed.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2
[ $# -ge 1 ] || { echo "usage: scripts/check-apk-signer.sh <apk>..." >&2; exit 2; }
SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-/opt/homebrew/share/android-commandlinetools}}"
AS="$SDK/build-tools/36.0.0/apksigner"
[ -x "$AS" ] || AS="$(command -v apksigner || true)"
[ -n "$AS" ] || { echo "check-apk-signer: apksigner not found (set ANDROID_HOME)" >&2; exit 2; }
[ -d /opt/homebrew/opt/openjdk@21 ] && export PATH="/opt/homebrew/opt/openjdk@21/bin:$PATH"
dbg=""
if [ -f "$HOME/.android/debug.keystore" ] && command -v keytool > /dev/null; then
  dbg=$(keytool -list -v -keystore "$HOME/.android/debug.keystore" -storepass android 2>/dev/null | grep -m1 'SHA256:' \
        | sed 's/.*SHA256: //; s/://g' | tr 'A-F' 'a-f')
fi
pin=""; [ -f docs/release-cert.sha256 ] && pin=$(tr -d ' \n' < docs/release-cert.sha256 | tr 'A-F' 'a-f')
bad=0
for apk in "$@"; do
  out=$("$AS" verify --print-certs "$apk" 2>&1) || { echo "FAIL $apk: signature does not verify"; echo "$out" | head -3; bad=1; continue; }
  sha=$(echo "$out" | grep -m1 'certificate SHA-256 digest' | awk '{print $NF}')
  dn=$(echo "$out" | grep -m1 'certificate DN' | sed 's/.*certificate DN: //')
  echo "$apk"
  echo "  signer SHA-256: ${sha:-?}"
  echo "  signer DN:      ${dn:-?}"
  if [ -z "$sha" ]; then echo "  FAIL: no certificate found"; bad=1
  elif [[ "$dn" == *"CN=Android Debug"* ]]; then echo "  FAIL: debug certificate (CN=Android Debug); a release must use the release key"; bad=1
  elif [ -n "$dbg" ] && [ "$sha" = "$dbg" ]; then echo "  FAIL: this machine's debug.keystore certificate"; bad=1
  elif [ -n "$pin" ] && [ "$sha" != "$pin" ]; then echo "  FAIL: not the pinned release certificate (docs/release-cert.sha256 = $pin)"; bad=1
  else echo "  OK: release-signed${pin:+ (matches docs/release-cert.sha256)}"; fi
done
exit $bad
