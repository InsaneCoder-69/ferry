#!/bin/bash
# Builds the files for a GitHub release (MASTER-PLAN P6.3/P6.8, SECURITY fix 6). It never publishes, tags or pushes:
# it writes build/release/ and prints the exact `gh release create` command for the owner to run.
#
# Usage:
#   scripts/release.sh <version>              dry run (default): everything is built and checked, but a debug-signed
#                                             APK, an ad-hoc Mac app or a version not yet bumped is reported as
#                                             "WOULD REFUSE" instead of stopping. Needs no key.
#   scripts/release.sh <version> --bump       also writes the version into android/AndroidManifest.xml
#                                             (versionName = <version>, versionCode + 1) before building
#   scripts/release.sh <version> --for-real   the real build: every check refuses. Needs the release key:
#       FERRY_RELEASE_KS=/path/key.p12 FERRY_RELEASE_KS_PASS=... [FERRY_RELEASE_ALIAS=ferry]
#   FERRY_SKIP_TESTS=1                        skip the test run (only for rehearsing this script; never --for-real)
#
# Files (the names matter: install.sh downloads releases/latest/download/Ferry.zip, which holds Ferry.app at its root):
#   build/release/Ferry.zip, Ferry.apk, Ferry-no-google.apk, SHA256SUMS, NOTES.md
set -euo pipefail
cd "$(dirname "$0")/.."
V="${1:?usage: scripts/release.sh <version, e.g. 0.5.0> [--bump] [--for-real]}"; shift
REAL=0; BUMP=0
for a in "$@"; do case "$a" in --for-real) REAL=1 ;; --bump) BUMP=1 ;; *) echo "unknown option $a"; exit 2 ;; esac; done
[[ "$V" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "version must look like 1.2.3"; exit 2; }
[ -d /opt/homebrew/opt/openjdk@21 ] && export PATH="/opt/homebrew/opt/openjdk@21/bin:$PATH"
SDK="${ANDROID_HOME:-/opt/homebrew/share/android-commandlinetools}"
problems=()
refuse() { if [ $REAL = 1 ]; then echo "REFUSED: $*"; exit 1; else echo "WOULD REFUSE: $*"; problems+=("$*"); fi; }
OUT=build/release; rm -rf "$OUT"; mkdir -p "$OUT"
M=android/AndroidManifest.xml

echo "== versions"
if [ $REAL = 1 ]; then
  { [ -n "${FERRY_RELEASE_KS:-}" ] && [ -f "$FERRY_RELEASE_KS" ]; } || refuse "FERRY_RELEASE_KS must name the release key (a release is never debug-signed)"
  [ -n "${FERRY_RELEASE_KS_PASS:-}" ] || refuse "FERRY_RELEASE_KS_PASS is empty"
  [ -z "${FERRY_SKIP_TESTS:-}" ] || refuse "FERRY_SKIP_TESTS is set"
fi
last=$(git describe --tags --abbrev=0 2>/dev/null || true)
code=$(sed -n 's/.*android:versionCode="\([0-9]*\)".*/\1/p' "$M" | head -1)
name=$(sed -n 's/.*android:versionName="\([^"]*\)".*/\1/p' "$M" | head -1)
if [ $BUMP = 1 ] && [ "$name" != "$V" ]; then
  code=$((code + 1))
  sed -i '' "s/android:versionCode=\"[0-9]*\"/android:versionCode=\"$code\"/; s/android:versionName=\"[^\"]*\"/android:versionName=\"$V\"/" "$M"
  name="$V"; echo "bumped $M: versionCode $code, versionName $V"
fi
lastcode=""
[ -n "$last" ] && lastcode=$(git show "$last:$M" 2>/dev/null | sed -n 's/.*android:versionCode="\([0-9]*\)".*/\1/p' | head -1)
echo "phone: versionName $name, versionCode $code (last tag ${last:-none}: versionCode ${lastcode:-?})"
echo "Mac:   CFBundleShortVersionString $V (scripts/bundle.sh, VERSION=$V)"
[ "$name" = "$V" ] || refuse "phone versionName is $name, not $V (run with --bump, or edit $M)"
[ -z "$lastcode" ] || [ "$code" -gt "$lastcode" ] || refuse "phone versionCode $code is not above $last's $lastcode: phones would never update"
top=$(git tag -l 'v[0-9]*.[0-9]*.[0-9]*' | sed 's/^v//' | sort -t. -k1,1n -k2,2n -k3,3n | tail -1)
if [ -n "$top" ] && [ "$(printf '%s\n%s\n' "$top" "$V" | sort -t. -k1,1n -k2,2n -k3,3n | tail -1)" != "$V" -o "$top" = "$V" ]; then
  refuse "version $V is not above the newest release tag v$top (the latest release and the README badge would go backwards)"
fi
if git rev-parse -q --verify "refs/tags/v$V" > /dev/null; then refuse "tag v$V already exists"; fi
[ -z "$(git status --porcelain --untracked-files=no)" ] || refuse "the working tree has uncommitted changes (release a committed state)"

echo "== tests (what CI and kit/localci.sh run)"
if [ -n "${FERRY_SKIP_TESTS:-}" ]; then echo "skipped (FERRY_SKIP_TESTS)"; else
  swift build -c release > "$OUT/swift-build.log" 2>&1 || { tail -20 "$OUT/swift-build.log"; refuse "swift build failed"; }
  if swift run -c release mtpkit-selftest > "$OUT/mtpkit.log" 2>&1; then tail -1 "$OUT/mtpkit.log"; else tail -5 "$OUT/mtpkit.log"; refuse "mtpkit-selftest failed"; fi
  swift run -c release ferry-harness > "$OUT/harness.log" 2>&1 || true
  grep -E '^[0-9]+ checks passed, 0 failed$' "$OUT/harness.log" || { tail -5 "$OUT/harness.log"; refuse "ferry-harness failed"; }
  if [ -d relay/test ] && command -v node > /dev/null; then
    if (node relay/test/load.mjs && node relay/test/held.mjs && node relay/test/wake.mjs) > "$OUT/relay.log" 2>&1; then echo "relay tests ok"; else refuse "relay tests failed"; fi
  fi
fi

echo "== phone app"
rm -f android/build/Ferry.apk
if FERRY_FLAVOR=fdroid FERRY_FORCE=1 android/build.sh > "$OUT/phone-fdroid.log" 2>&1; then :; else tail -5 "$OUT/phone-fdroid.log"; refuse "F-Droid build failed"; fi
android/push/check-fdroid.sh > /dev/null || refuse "the F-Droid build has Google classes"
cp android/build/Ferry-fdroid.apk "$OUT/Ferry-no-google.apk" 2>/dev/null || cp android/build/Ferry.apk "$OUT/Ferry-no-google.apk"
if FERRY_FORCE=1 android/build.sh > "$OUT/phone.log" 2>&1; then :; else tail -5 "$OUT/phone.log"; refuse "phone build or its host tests failed"; fi
if grep -iE '(^|[^0-9])[1-9][0-9]* failed' "$OUT/phone.log"; then refuse "a phone host test failed"; fi
cp android/build/Ferry.apk "$OUT/Ferry.apk"
scripts/check-apk-signer.sh "$OUT/Ferry.apk" "$OUT/Ferry-no-google.apk" || refuse "a release APK is not release-signed (above)"
cert=$("$SDK/build-tools/36.0.0/apksigner" verify --print-certs "$OUT/Ferry.apk" | grep -m1 'SHA-256 digest' | awk '{print $NF}' || true)
[ -f docs/release-cert.sha256 ] || echo "NOTE: no docs/release-cert.sha256 yet; once the release certificate is checked, pin it: echo <sha256> > docs/release-cert.sha256"

echo "== Mac app"
if VERSION="$V" scripts/bundle.sh > "$OUT/bundle.log" 2>&1; then :; else tail -5 "$OUT/bundle.log"; refuse "bundle failed"; fi
cmp -s "$OUT/Ferry.apk" build/Ferry.app/Contents/Resources/Ferry.apk || refuse "Ferry.app carries a different Ferry.apk than the one checked"
[ "$(cat build/Ferry.app/Contents/Resources/phone-version.txt)" = "$code" ] || refuse "phone-version.txt is not $code"
got=$(defaults read "$PWD/build/Ferry.app/Contents/Info.plist" CFBundleShortVersionString)
[ "$got" = "$V" ] || refuse "Ferry.app says version $got"
req=$(codesign -d -r- build/Ferry.app 2>&1 | grep -m1 'designated =>' || true)
case "$req" in *"certificate leaf"*) echo "Mac signature: Ferry signing identity" ;;
  *) refuse "Ferry.app is ad-hoc signed (needs the Ferry signing identity: scripts/make-signing-identity.sh)" ;; esac
codesign --verify --strict build/Ferry.app || refuse "Ferry.app fails codesign --verify --strict (install.sh would refuse it)"
kb=$(du -sk build/Ferry.app | cut -f1); echo "Ferry.app: ${kb} KB"; [ "$kb" -lt 10240 ] || refuse "Ferry.app is ${kb} KB (limit 10 MB)"
ditto -c -k --keepParent build/Ferry.app "$OUT/Ferry.zip"
zl=$(unzip -l "$OUT/Ferry.zip"); [[ "$zl" == *" Ferry.app/Contents/Info.plist"* ]] || refuse "Ferry.zip does not hold Ferry.app at its root (install.sh expects that)"

echo "== checksums and notes"
(cd "$OUT" && shasum -a 256 Ferry.zip Ferry.apk Ferry-no-google.apk > SHA256SUMS && cat SHA256SUMS)
{
  echo "## Ferry $V"
  echo
  echo "Mac: macOS 13 or newer, Apple silicon. Phone: Android 13 or newer."
  echo
  echo "Install on the Mac: \`curl -fsSL https://raw.githubusercontent.com/InsaneCoder-69/ferry/main/install.sh | bash\`"
  echo "(or download Ferry.zip). The Mac installs and updates the phone app itself; Ferry.apk is attached for a manual install."
  echo "Ferry-no-google.apk is the build without Firebase (wakes through UnifiedPush only)."
  echo
  echo "If your phone runs a Ferry build signed with another key (an earlier test build), the Mac asks for one reinstall of the phone app."
  echo
  echo "### Changes since ${last:-the start}"
  echo
  git log --no-merges --max-count=200 --pretty='- %s' ${last:+"$last"..HEAD}
  echo
  echo "### SHA-256"
  echo
  echo '```'
  cat "$OUT/SHA256SUMS"
  echo '```'
  echo
  echo "Phone app signing certificate SHA-256: ${cert:-?}"
} > "$OUT/NOTES.md"
echo "notes: $OUT/NOTES.md ($(wc -l < "$OUT/NOTES.md" | tr -d ' ') lines, $(git log --no-merges --oneline ${last:+"$last"..HEAD} | wc -l | tr -d ' ') commits since ${last:-the start})"

echo
echo "Nothing was published, tagged or pushed. When the owner says go, from this commit:"
echo "  git tag -a v$V -m \"Ferry $V\" && git push origin v$V"
echo "  gh release create v$V --repo InsaneCoder-69/ferry --title \"Ferry $V\" --notes-file $OUT/NOTES.md --latest \\"
echo "    $OUT/Ferry.zip $OUT/Ferry.apk $OUT/Ferry-no-google.apk $OUT/SHA256SUMS"
echo "Then CI's release-apk-signer job re-checks the attached APKs."
if [ ${#problems[@]} -gt 0 ]; then
  echo
  echo "DRY RUN: ${#problems[@]} thing(s) would stop a real release:"
  for p in "${problems[@]}"; do echo "  - $p"; done
  exit 3
fi
[ $REAL = 1 ] || echo "DRY RUN: nothing would stop a real release."
