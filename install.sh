#!/bin/bash
# Installs the latest Ferry release into /Applications (or ~/Applications) and opens it.
#   curl -fsSL https://raw.githubusercontent.com/InsaneCoder-69/ferry/main/install.sh | bash
set -euo pipefail

REPO="InsaneCoder-69/ferry"
URL="https://github.com/$REPO/releases/latest/download/Ferry.zip"

say() { printf '%s\n' "$*"; }
die() { printf 'Ferry install: %s\n' "$*" >&2; exit 1; }

[ "$(uname -s)" = Darwin ] || die "Ferry is a Mac app."
[ "$(uname -m)" = arm64 ] || die "Ferry needs a Mac with Apple silicon (M1 or later). On an Intel Mac, Google's Android File Transfer still works."
major="$(sw_vers -productVersion | cut -d. -f1)"
[ "$major" -ge 13 ] || die "Ferry needs macOS 13 Ventura or later (this Mac has $(sw_vers -productVersion))."
if pgrep -xq Ferry; then die "Ferry is open. Quit it (⌘Q) and run this again."; fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

say "Downloading Ferry…"
curl -fL --progress-bar "$URL" -o "$tmp/Ferry.zip" || die "download failed ($URL)"
ditto -x -k "$tmp/Ferry.zip" "$tmp/x"
[ -d "$tmp/x/Ferry.app" ] || die "the download doesn't contain Ferry.app"
codesign --verify --strict "$tmp/x/Ferry.app" || die "Ferry.app failed its signature check"

dest="/Applications"
[ -w "$dest" ] || { dest="$HOME/Applications"; mkdir -p "$dest"; }
rm -rf "$dest/Ferry.app"
ditto "$tmp/x/Ferry.app" "$dest/Ferry.app"
# Downloaded with curl, so macOS hasn't marked it as quarantined; clear the mark anyway in case it was.
xattr -dr com.apple.quarantine "$dest/Ferry.app" 2>/dev/null || true

say "Installed $dest/Ferry.app ($(du -sh "$dest/Ferry.app" | cut -f1 | tr -d ' '))."
say "Plug in your phone, unlock it, and choose \"File transfer\" in its USB notification."
open "$dest/Ferry.app"
