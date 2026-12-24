#!/bin/bash
# Installs the latest Ferry release into /Applications (or ~/Applications) and opens it.
#   curl -fsSL https://raw.githubusercontent.com/InsaneCoder-69/ferry/main/install.sh | bash
# Testing (P6.8), never needed by users:
#   FERRY_ZIP=<path, file:// or https URL>  install that Ferry.zip instead of the latest release
#   FERRY_DEST=<folder>                     install there instead of /Applications (the running Ferry is left alone)
#   FERRY_NO_OPEN=1                         don't open the app afterwards
set -euo pipefail

REPO="InsaneCoder-69/ferry"
URL="${FERRY_ZIP:-https://github.com/$REPO/releases/latest/download/Ferry.zip}"

say() { printf '%s\n' "$*"; }
die() { printf 'Ferry install: %s\n' "$*" >&2; exit 1; }

[ "$(uname -s)" = Darwin ] || die "Ferry is a Mac app."
[ "$(uname -m)" = arm64 ] || die "Ferry needs a Mac with Apple silicon (M1 or later). On an Intel Mac, Google's Android File Transfer still works."
major="$(sw_vers -productVersion | cut -d. -f1)"
[ "$major" -ge 13 ] || die "Ferry needs macOS 13 Ventura or later (this Mac has $(sw_vers -productVersion))."
if [ -z "${FERRY_DEST:-}" ] && pgrep -xq Ferry; then die "Ferry is open. Quit it (⌘Q) and run this again."; fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

say "Downloading Ferry…"
case "$URL" in
  /*)       cp "$URL" "$tmp/Ferry.zip" || die "can't read $URL" ;;
  file://*) cp "${URL#file://}" "$tmp/Ferry.zip" || die "can't read $URL" ;;
  *)        curl -fL --proto '=https' --tlsv1.2 --progress-bar "$URL" -o "$tmp/Ferry.zip" || die "download failed ($URL)" ;;
esac
# Verify SHA-256 against SHA256SUMS when downloading the official GitHub release (or when FERRY_SHA256 is given).
EXPECT_SUM="${FERRY_SHA256:-}"
if [ -z "$EXPECT_SUM" ] && [[ "$URL" == "https://github.com/$REPO/releases/"*"/Ferry.zip" ]]; then
  SUM_URL="${URL%/*}/SHA256SUMS"
  curl -fsSL --proto '=https' --tlsv1.2 "$SUM_URL" -o "$tmp/SHA256SUMS" || die "could not download SHA256SUMS ($SUM_URL)"
  EXPECT_SUM="$(awk '$2 == "Ferry.zip" || $2 == "*Ferry.zip" {print $1; exit}' "$tmp/SHA256SUMS")"
  [ -n "$EXPECT_SUM" ] || die "SHA256SUMS has no entry for Ferry.zip"
fi
if [ -n "$EXPECT_SUM" ]; then
  GOT_SUM="$(shasum -a 256 "$tmp/Ferry.zip" | awk '{print $1}')"
  [ "$GOT_SUM" = "$EXPECT_SUM" ] || die "SHA-256 mismatch for Ferry.zip (expected $EXPECT_SUM, got $GOT_SUM). Not installed."
fi
ditto -x -k "$tmp/Ferry.zip" "$tmp/x"
[ -d "$tmp/x/Ferry.app" ] || die "the download doesn't contain Ferry.app"
codesign --verify --strict "$tmp/x/Ferry.app" || die "Ferry.app failed its signature check"
# Plan step 6: any valid signature passed the check above, so a Ferry.app re-signed by someone else would too. Pin the
# project's own signing identity (scripts/make-signing-identity.sh): the app's identifier and the SHA-1 of its signing
# certificate, the same designated requirement the release carries. Ferry.app's helper is held to it as well.
# FERRY_REQUIREMENT overrides it only for a local test zip (FERRY_ZIP as a path or file://), never for a download.
REQ='identifier "io.github.ferry-mtp.Ferry" and certificate leaf = H"1bcbad6e83265a60d1d7dab1376c23b1dbacd25f"'
case "$URL" in /*|file://*) REQ="${FERRY_REQUIREMENT:-$REQ}" ;; esac
codesign --verify --strict -R="$REQ" "$tmp/x/Ferry.app" \
  || die "Ferry.app is signed, but not with the Ferry project's identity. Not installed."
NETD="$tmp/x/Ferry.app/Contents/Helpers/ferry-netd"
if [ -e "$NETD" ]; then
  codesign --verify --strict -R='certificate leaf = H"1bcbad6e83265a60d1d7dab1376c23b1dbacd25f"' "$NETD" 2>/dev/null \
    || { case "$URL" in /*|file://*) [ -n "${FERRY_REQUIREMENT:-}" ] ;; *) false ;; esac; } \
    || die "Ferry's network helper is not signed with the Ferry project's identity. Not installed."
fi

if [ -n "${FERRY_DEST:-}" ]; then dest="$FERRY_DEST"; mkdir -p "$dest"
else dest="/Applications"; [ -w "$dest" ] || { dest="$HOME/Applications"; mkdir -p "$dest"; }; fi
staged="$dest/.Ferry.app.new.$$"
backup="$dest/.Ferry.app.old.$$"
rm -rf "$staged" "$backup"
ditto "$tmp/x/Ferry.app" "$staged" || { rm -rf "$staged"; die "failed to copy Ferry.app into $dest"; }
if [ -e "$dest/Ferry.app" ]; then mv "$dest/Ferry.app" "$backup"; fi
if mv "$staged" "$dest/Ferry.app"; then
  rm -rf "$backup"
else
  [ -e "$backup" ] && mv "$backup" "$dest/Ferry.app"
  rm -rf "$staged"
  die "failed to activate new Ferry.app in $dest"
fi
# Downloaded with curl, so macOS hasn't marked it as quarantined; clear the mark anyway in case it was.
xattr -dr com.apple.quarantine "$dest/Ferry.app" 2>/dev/null || true

say "Installed $dest/Ferry.app ($(du -sh "$dest/Ferry.app" | cut -f1 | tr -d ' '))."
say "Plug in your phone, unlock it, and choose \"File transfer\" in its USB notification."
[ -n "${FERRY_NO_OPEN:-}" ] || open "$dest/Ferry.app"
