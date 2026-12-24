#!/bin/bash
# Builds build/Ferry.app (release, stripped, ad-hoc signed). Does not launch it.
set -euo pipefail
cd "$(dirname "$0")/.."

NAME="Ferry"
MANIFEST_VER="$(sed -n 's/.*android:versionName="\([^"]*\)".*/\1/p' android/AndroidManifest.xml 2>/dev/null | head -1 || true)"
VERSION="${VERSION:-${MANIFEST_VER:-1.0.0}}"
APP="build/$NAME.app"

# FERRY_QUICK=1 (the dev deploy only): SwiftPM's native build system in its own folder. 12-13: a no-change build there
# takes ~1 s against ~30 s per call with the default one (and this script makes three calls), one changed file 20 s
# against 44 s. Releases and CI keep the default.
SB=(swift build -c release)
[ "${FERRY_QUICK:-}" = 1 ] && SB+=(--build-system native --scratch-path .build-native)
"${SB[@]}" --product "$NAME" 2> >(grep -v "has been deprecated" >&2)
"${SB[@]}" --product ferry-netd 2> >(grep -v "has been deprecated" >&2)
BIN="$("${SB[@]}" --product "$NAME" --show-bin-path 2>/dev/null)/$NAME"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Helpers"
cp "$BIN" "$APP/Contents/MacOS/$NAME"
strip "$APP/Contents/MacOS/$NAME"
# Wired Internet's root helper (installed by the app with the user's password, only when a phone shares over USB).
cp "$(dirname "$BIN")/ferry-netd" "$APP/Contents/Helpers/ferry-netd"
strip -x "$APP/Contents/Helpers/ferry-netd"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>$NAME</string>
    <key>CFBundleDisplayName</key><string>$NAME</string>
    <key>CFBundleIdentifier</key><string>io.github.ferry-mtp.Ferry</string>
    <key>CFBundleExecutable</key><string>$NAME</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${VERSION:-1.0.0}</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleURLTypes</key><array><dict><key>CFBundleURLName</key><string>io.github.ferry-mtp.Ferry</string><key>CFBundleURLSchemes</key><array><string>ferry</string></array></dict></array>
    <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
    <key>NSLocalNetworkUsageDescription</key><string>Ferry connects to your paired Android phone on this network for clipboard, notifications and files.</string>
    <key>NSAppleEventsUsageDescription</key><string>Ferry reads only the address of the page in your browser's front window, and only when you choose Open on Phone.</string>
    <key>NSBonjourServices</key><array><string>_ferrylink._tcp</string><string>_FC9F5ED42C8A._tcp</string></array>
    <key>NSLocationUsageDescription</key><string>macOS shows apps the name of your Wi-Fi network only with Location access. Ferry uses the name to share this network with your phone; it never reads where you are.</string>
    <key>NSLocationWhenInUseUsageDescription</key><string>macOS shows apps the name of your Wi-Fi network only with Location access. Ferry uses the name to share this network with your phone; it never reads where you are.</string>
    <key>NSBluetoothAlwaysUsageDescription</key><string>Ferry uses Bluetooth to notice when your paired phone walks away, so it can lock this Mac, and so your phone can find this Mac nearby and reconnect by itself.</string>
    <key>NSServices</key>
    <array>
        <dict>
            <key>NSMenuItem</key><dict><key>default</key><string>Send to Phone with Ferry</string></dict>
            <key>NSMessage</key><string>sendToPhoneService</string>
            <key>NSSendFileTypes</key><array><string>public.item</string></array>
            <key>NSRequiredContext</key><dict/>
        </dict>
        <dict>
            <key>NSMenuItem</key><dict><key>default</key><string>Send with Quick Share</string></dict>
            <key>NSMessage</key><string>quickShareService</string>
            <key>NSSendFileTypes</key><array><string>public.item</string></array>
            <key>NSSendTypes</key><array><string>public.utf8-plain-text</string></array>
            <key>NSRequiredContext</key><dict/>
        </dict>
    </array>
    <key>NSHumanReadableCopyright</key><string>Copyright © 2026 The $NAME authors.</string>
</dict>
</plist>
EOF

# The phone app, so the Mac can bring an older phone up to date over the link (it installs itself silently).
# Rebuild it when its sources are newer, so the version label below always matches the APK it ships with.
# FERRY_NO_PHONE=1 (CI's Mac job only): no phone app here; the phone job builds it and CI's size gate adds it.
[ "${FERRY_NO_PHONE:-}" = 1 ] && NO_APK=1
if [ -z "${NO_APK:-}" ] && [ -x android/build.sh ] && { [ ! -f android/build/Ferry.apk ] || [ -n "$(find android/AndroidManifest.xml android/src android/res -newer android/build/Ferry.apk -type f 2>/dev/null | head -1)" ]; }; then
    (cd android && ./build.sh >/dev/null 2>&1) || { echo "warning: the phone app didn't build; the bundle ships without it" >&2; NO_APK=1; }
fi
if [ -z "${NO_APK:-}" ] && [ -f android/build/Ferry.apk ]; then
    cp android/build/Ferry.apk "$APP/Contents/Resources/Ferry.apk"
    sed -n 's/.*android:versionCode="\([0-9]*\)".*/\1/p' android/AndroidManifest.xml | head -1 > "$APP/Contents/Resources/phone-version.txt"
fi

# The icon is drawn by a Swift script (~10 s to run): build/AppIcon.icns is reused while the script is unchanged.
ICNS="build/AppIcon.icns"
if [ ! -f "$ICNS" ] || [ scripts/make-icon.swift -nt "$ICNS" ]; then
    ICONSET="build/AppIcon.iconset"
    rm -rf "$ICONSET"
    swift scripts/make-icon.swift "$ICONSET"
    iconutil -c icns "$ICONSET" -o "$ICNS"
    # Keep the icon small: drop the largest renditions while it is over 300 KB.
    for big in icon_512x512@2x.png icon_512x512.png; do
        [ "$(stat -f %z "$ICNS")" -le 300000 ] && break
        rm -f "$ICONSET/$big"
        iconutil -c icns "$ICONSET" -o "$ICNS"
    done
    rm -rf "$ICONSET"
fi
cp "$ICNS" "$APP/Contents/Resources/AppIcon.icns"

# A stable self-signed identity (scripts/make-signing-identity.sh) keeps macOS privacy grants across updates;
# without one, sign ad hoc as before.
KC="$HOME/.ferry-signing/ferry-signing.keychain-db"
if [ -f "$KC" ]; then
    security unlock-keychain -p "$(cat "$HOME/.ferry-signing/keychain-password")" "$KC"
    codesign --force --sign "Ferry Self-Signed" --keychain "$KC" --options runtime --identifier dev.ferrylink.netd "$APP/Contents/Helpers/ferry-netd"
    codesign --force --sign "Ferry Self-Signed" --keychain "$KC" --options runtime --entitlements scripts/Ferry.entitlements "$APP"
else
    codesign --force --sign - --options runtime --identifier dev.ferrylink.netd "$APP/Contents/Helpers/ferry-netd"
    codesign --force --sign - --options runtime --entitlements scripts/Ferry.entitlements "$APP"
fi
codesign --verify --deep --strict "$APP"

echo "binary: $(stat -f %z "$APP/Contents/MacOS/$NAME") bytes"
echo "icns:   $(stat -f %z "$APP/Contents/Resources/AppIcon.icns") bytes"
echo "app:    $(du -sk "$APP" | cut -f1) KB total ($APP)"
