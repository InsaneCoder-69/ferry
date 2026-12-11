#!/bin/bash
# P3.9 check: build/Ferry-fdroid.apk has no Google, AndroidX or Kotlin classes and no Firebase/Play services/c2dm
# manifest entries (F-Droid forbids the non-free FCM library). Same SDK discovery as build.sh. Exit 1 on any hit.
set -euo pipefail
cd "$(dirname "$0")/.."
SDK="${ANDROID_HOME:-/opt/homebrew/share/android-commandlinetools}"
BT="$SDK/build-tools/36.0.0"
APK="${1:-build/Ferry-fdroid.apk}"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
(cd "$tmp" && unzip -qq "$OLDPWD/$APK" 'classes*.dex')
classes=$("$BT/dexdump" "$tmp"/classes*.dex 2>/dev/null | grep 'Class descriptor' | grep -cE "'L(com/google|androidx|kotlin)/" || true)
manifest=$("$BT/aapt2" dump xmltree --file AndroidManifest.xml "$APK" | grep -ciE 'gms|firebase|c2dm' || true)
echo "fdroid check: $classes Google/AndroidX/Kotlin classes, $manifest Google manifest entries"
[ "$classes" = 0 ] && [ "$manifest" = 0 ]
