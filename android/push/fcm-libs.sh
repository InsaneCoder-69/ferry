#!/bin/bash
# Puts the Firebase Cloud Messaging libraries for the github flavor (P3.9) into android/libs/fcm/, one folder per
# artifact (classes.jar, res/, AndroidManifest.xml, proguard.txt), checked against the SHA-256 sums in fcm-libs.txt.
#   android/push/fcm-libs.sh --from <dir>   use already-downloaded files named <group>__<artifact>-<version>.<ext>
#   android/push/fcm-libs.sh --fetch        download them from Google's Maven repository and Maven Central
# Nothing else is downloaded, and a file whose sum differs is refused. android/libs/ is not committed.
set -euo pipefail
cd "$(dirname "$0")/.."
LIST=push/fcm-libs.txt
OUT=libs/fcm
mode="${1:-}"; src="${2:-}"
[ "$mode" = --from ] && [ -d "$src" ] || [ "$mode" = --fetch ] || { echo "usage: $0 --from <dir> | --fetch" >&2; exit 2; }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
rm -rf "$OUT"; mkdir -p "$OUT"
n=0
while read -r repo g a v ext sum; do
  case "$repo" in ''|'#'*) continue;; esac
  name="${g}__${a}-${v}"; f="$tmp/$name.$ext"
  if [ "$mode" = --from ]; then
    cp "$src/$name.$ext" "$f"
  else
    case "$repo" in google) base=https://dl.google.com/dl/android/maven2;; central) base=https://repo1.maven.org/maven2;; *) echo "bad repo $repo" >&2; exit 1;; esac
    curl -fsSL "$base/${g//.//}/$a/$v/$a-$v.$ext" -o "$f"
  fi
  got="$(shasum -a 256 "$f" | cut -d' ' -f1)"
  [ "$got" = "$sum" ] || { echo "fcm-libs: $name.$ext has the wrong SHA-256 ($got), refused" >&2; exit 1; }
  mkdir -p "$OUT/$name"
  if [ "$ext" = aar ]; then (cd "$OUT/$name" && unzip -qq -o "$f"); else cp "$f" "$OUT/$name/classes.jar"; fi
  n=$((n + 1))
done < "$LIST"
echo "fcm-libs: $n artifacts in android/$OUT"
