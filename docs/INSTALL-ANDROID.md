# Installing Ferry on an Android phone

Ferry's phone app isn't in the Play Store (that costs a fee, and Ferry stays free with no developer account).
There are three free ways to put it on a phone. After the first install, the Mac keeps the phone app up to date by itself.

Facts below about Google's rules are from Google's own pages as read on 14 Dec 2026. They change; check the
dates before relying on them.

## 1. Over the cable from your Mac (most reliable)

This skips the browser and file-manager install path, so Play Protect's block on sideloaded apps that ask for SMS,
notification or Accessibility access doesn't come into it, and Google's developer verification leaves installs over
USB debugging (adb) unchanged. (Whether that block would fire on a browser install of Ferry is untested; this path
avoids the question.)

1. On the Mac, get Google's free platform tools once: with Homebrew, `brew install --cask android-platform-tools`;
   or download "SDK Platform-Tools for Mac" from developer.android.com and put the `platform-tools` folder in
   `~/Library/Android/sdk/`.
2. On the phone, turn on USB debugging: Settings → About phone → tap **Build number** seven times, then
   Settings → System → Developer options → **USB debugging**. (Menu names differ a little between makers.)
3. Plug the phone into the Mac with a data cable. Unlock the phone and tap **Allow** on "Allow USB debugging?".
4. On the Mac: Ferry's menu → More → **Install Phone App over Cable…** → **Install**.
5. Open Ferry on the phone and pair. Then you can turn USB debugging off again.

If it doesn't work, Ferry says why in plain words. Some phones (Xiaomi, for one) also need **Install via USB**
turned on in Developer options.

## 2. Download Ferry.apk on the phone

Download **Ferry.apk** from the [latest release](https://github.com/InsaneCoder-69/ferry/releases/latest) and open it.
Android asks once to let your browser or Files app install apps. Play Protect may ask to scan Ferry or warn about it.
Ferry never presses past those warnings for you. In some countries (India and Singapore among them) Play Protect
blocks this kind of install for apps that ask for SMS, notification or Accessibility access; if that happens, use the
cable (1) instead. You never need to turn Play Protect off.

Check you have the real Ferry: the phone app's signing certificate SHA-256 is in
[release-cert.sha256](release-cert.sha256). The phone app also refuses updates signed with any other certificate.

## 3. Obtainium (installs and updates from GitHub on the phone)

[Obtainium](https://github.com/ImranR98/Obtainium) is a free, open-source app that installs apps straight from their
GitHub releases and keeps them updated. Add `https://github.com/InsaneCoder-69/ferry` in Obtainium and pick
`Ferry.apk` (or `Ferry-no-google.apk` on phones without Google services).

## From 2027: Google's developer verification

Google has announced that from January 2027 Android will start asking for apps from verified developers, first
through some app stores, then gradually for all install sources. Ferry isn't registered (by choice: it costs money).
Google says unregistered apps will still install:

- **over USB debugging (adb)**, as in way 1 above, unchanged; and
- through an **advanced flow** on the phone: a one-time switch in Developer options, a 24-hour wait, then your PIN or
  fingerprint, allowed for 7 days or for good.

This page will be updated with exact steps once the advanced flow ships on phones.
