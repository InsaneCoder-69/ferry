# Releasing Ferry (P6.8) and the watch list (P6.9)

This is the checklist for every release, and the list of platform changes to check at each new macOS or Android release. Each step says where in the repo it happens.

## Release checklist

**Short version:** `scripts/release.sh <version>` is a dry run of steps 1–3 and 7 (no key needed, nothing published):
it checks the versions, runs the tests, builds and checks both apps, writes `build/release/` (`Ferry.zip`,
`Ferry.apk`, `Ferry-no-google.apk`, `SHA256SUMS`, `NOTES.md` from `git log` since the last tag) and prints the exact
`git tag` and `gh release create` commands. Every problem a real release would stop on is listed as "WOULD REFUSE"
(exit 3). `--bump` writes the version into the manifest (versionName, versionCode + 1). `--for-real` (with the
release key, step 3) makes every check refuse. The owner then runs the printed commands.

### 1. Bump the version on both sides

- **Phone:** in `android/AndroidManifest.xml`, raise `android:versionCode` by 1 and set `android:versionName`, for example `0.5.0`.
  - The Mac compares the phone's version code with the one it carries (`phone-version.txt`, written by `scripts/bundle.sh` from this manifest). It updates the phone only when its own number is higher, so **a release that forgets the versionCode never reaches phones**.
- **Mac:** `scripts/bundle.sh` takes the version from the environment and writes it to the app's Info.plist as `CFBundleShortVersionString`. Example: `VERSION=0.5.0 scripts/bundle.sh`. Without `VERSION` it falls back to `1.0.0`.
  - `CFBundleVersion` is fixed at `1` in `scripts/bundle.sh`. That is harmless today, because nothing reads it. If Sparkle or another updater is ever added, make it the build number.
- Use the same version on both sides.
- Update any version or size numbers in `README.md` that changed.

### 2. Run the full local CI

- Run `kit/localci.sh` (the maintainers' private kit, beside the repo). It covers:
  - the phone build with every host test (the Mac's shared vectors);
  - the Swift release build;
  - `mtpkit-selftest` and `ferry-harness`;
  - the bundle and the size gate (Ferry.app under 10 MB; Android APK under 5 MB; F-Droid APK under 2 MB).
- Without the kit, run what CI runs (`.github/workflows/ci.yml`): `swift build -c release`, `swift run -c release mtpkit-selftest`, `swift run -c release ferry-harness`, `scripts/bundle.sh`, and `android/build.sh`.
- Also run `node relay/test/load.mjs` when `relay/` changed.
- The latest GitHub CI run on the release commit must be green.

### 3. Sign the phone app with the release key, never the debug key

- `android/build.sh` signs with the release key only when these are set:
  - `FERRY_RELEASE_KS` (the keystore file);
  - `FERRY_RELEASE_KS_PASS` (its password, from the environment, never typed into a file);
  - `FERRY_RELEASE_ALIAS` (default `ferry`).
- Otherwise it signs with `~/.android/debug.keystore`. That is fine for CI and development, but **never for a release**. Anyone holding that key can sign an update a phone accepts silently (docs/SECURITY.md, finding 6).
- The maintainers' `kit/release-build.sh` sets these from the Keychain. The key file stays outside the repo, with an offline backup.
- `scripts/bundle.sh` rebuilds the APK only when phone sources are newer than `android/build/Ferry.apk`. So build the signed APK first, with the variables set, and then bundle:

```bash
rm -f android/build/Ferry.apk
FERRY_RELEASE_KS=… FERRY_RELEASE_KS_PASS=… android/build.sh
VERSION=0.5.0 scripts/bundle.sh            # copies that APK into Ferry.app
```

- Check the signer: `scripts/check-apk-signer.sh android/build/Ferry.apk build/Ferry.app/Contents/Resources/Ferry.apk`. It prints each signer's SHA-256 and DN and fails on `CN=Android Debug`, on this machine's `~/.android/debug.keystore` certificate, and (once `docs/release-cert.sha256` pins the release certificate) on any other certificate. `scripts/release.sh` runs it on both release APKs.
- The release certificate is pinned in three places, and all three must change together if the key ever changes: `docs/release-cert.sha256` (CI and `scripts/check-apk-signer.sh`), `SignerPin.RELEASE` in the phone app (an update over the link installs only when signed exactly like the installed app; `SignerPinTest` checks it equals the docs file), and the release notes. Pinned 12-14 from the v2.0.0 release APK: `58b1ff8c…8fd3` (CN=Ferry, O=Ferry open source).
- **Mac identity pin:** `install.sh` installs only a Ferry.app (and its `ferry-netd` helper) whose designated requirement is `identifier "io.github.ferry-mtp.Ferry" and certificate leaf = H"1bcbad6e…d25f"` (the "Ferry Self-Signed" certificate in `~/.ferry-signing/`). A new signing identity means updating `REQ` in `install.sh` in the same release.
- **Mac signature:** `scripts/bundle.sh` signs with "Ferry Self-Signed" when `~/.ferry-signing/` exists (`scripts/make-signing-identity.sh`), and ad hoc otherwise.
  - A release must use the self-signed identity, so macOS privacy grants survive updates and the root helper checks the certificate rather than the path (SECURITY.md, finding 8).
  - Check with `codesign -dv build/Ferry.app 2>&1 | grep Authority`. It must show "Ferry Self-Signed".
- **First release with the release key:** phones that run a debug-signed build can't update in place. The phone reports `update_result` with `key: true`, and the Mac asks for one reinstall. Say so in the release notes.
- **CI guard (in `.github/workflows/ci.yml`, job `release-apk-signer`):** when a release is published or edited, CI downloads every `.apk` asset and runs `scripts/check-apk-signer.sh` on them. A debug-signed APK (or, once pinned, one with another certificate) fails the run: delete that asset at once and attach the right one. CI holds no release key, so release APKs are always built on the owner's Mac (`scripts/release.sh --for-real`) and attached by hand.

### 4. Test a fresh install

Use a Mac account that never ran Ferry (a new macOS user is enough) and a phone or emulator without Ferry (wipe the emulator's data). Check that:

- The one-line installer installs the new build. Run it after the release is published (step 7). `xattr -l /Applications/Ferry.app` shows no `com.apple.quarantine`, and the app opens without "Open Anyway". This is suspected until it has been seen (MASTER-PLAN P6.3).
- The browser path works: download `Ferry.zip`, see the "Open Anyway" steps work as the README describes.
- The phone install works: open `Ferry.apk`, allow installs from that app, then, on Android 13+, use "Allow restricted settings" in App info before turning on "Ferry: use from Mac".
- Pairing with the code works, and each main feature works once: clipboard both ways, a notification with reply, a file both ways, Phone Screen.
- If the phone is in a country where Google's developer verification is enforced, follow P6.3a (the "advanced flow") and log the result.

### 5. Test an upgrade from the previous release

1. Install the previous release on both sides and pair them.
2. Install the new Mac app over it, with the one-line installer.
3. Check that the pairing is kept, with no new code.
4. Check that the Mac updates the phone by itself: the phone log shows `update: installed`, and the Mac shows no "reinstall once" notice. The exception is the first release with the release key (see step 3).
5. Check that the macOS permissions are kept (Local Network, Bluetooth, Accessibility), which needs the same self-signed certificate as before.
6. Check that the phone's Accessibility switch and notification access are still on after its self-update.

### 6. Tag

`git tag -a v0.5.0 -m "Ferry 0.5.0"` on the tested commit, pushed after the tests above pass (MASTER-PLAN push rules).

### 7. Publish the GitHub release with both apps

- **The Mac app as `Ferry.zip`:** `ditto -c -k --keepParent build/Ferry.app Ferry.zip` (`scripts/release.sh` makes it and checks that `Ferry.app` sits at the zip's root, as `install.sh` expects).
  - The name matters: `install.sh` downloads `releases/latest/download/Ferry.zip`. The `link-preview-1` release used `Ferry-mac.zip`, which the installer can't find.
- **The phone app as `Ferry.apk`**, the release-signed copy.
- **Release notes:** what changed, the minimum versions (macOS 13, Android 13), the reinstall note if the signing key changed, and the SHA-256 of both files (`shasum -a 256`).
- **Mark it "latest"**, so the one-line installer and the README badge pick it up.

### 8. Check `install.sh` against the published release

Before publishing, test the installer on the built zip without touching /Applications or a running Ferry:

```bash
FERRY_ZIP="$PWD/build/release/Ferry.zip" FERRY_DEST="$(mktemp -d)" FERRY_NO_OPEN=1 bash install.sh
```

`FERRY_ZIP` takes a path, a `file://` or an https URL; `FERRY_DEST` installs into that folder; `FERRY_NO_OPEN` skips opening it. Check `xattr -l <dest>/Ferry.app` shows no `com.apple.quarantine`. After publishing:

1. Run `curl -fsSL https://raw.githubusercontent.com/InsaneCoder-69/ferry/main/install.sh | bash` on a Mac.
2. Check that the installed version is the new one: `defaults read /Applications/Ferry.app/Contents/Info.plist CFBundleShortVersionString`.
3. Check that its `codesign --verify --strict` passed, since the script prints an error otherwise.
4. Check that the README's install links point at the new release.

### 9. Relay (once D1 exists)

If `relay/` changed, deploy the project's Worker (`npx wrangler deploy` from `relay/`), and check that the logs show sizes only.

## Watch list at every macOS and Android release (P6.9)

Check each item at every new macOS (including betas, from WWDC in June) and every new Android version (developer previews and the yearly release). Record the result in MASTER-PLAN with the date and the version.

| Watch | Why it matters | How to check |
|---|---|---|
| **Mac Wi-Fi Aware** | Direct Mac–phone Wi-Fi while both stay on their own network: the closest thing to AWDL (MASTER-PLAN 1.4). The interface `nan0` exists, but the API is `@available(macOS, unavailable)` on macOS 27.2 | Read Apple's release notes and the macOS SDK's `WiFiAware` headers. On the test Mac: `ifconfig nan0`, and try to compile a one-line use of the API. If it becomes available, plan an item to replace the private-network round trip |
| **Android local-network permission** | When Ferry targets the SDK that brings Android's local-network permission (expected with SDK 37), LAN connections may need a new runtime permission. That could cover the link, the private network and the USB link | Read the Android behaviour-changes page for the new SDK. Build with `targetSdkVersion` raised on an emulator of that version, and test pairing, reconnect, the private network and the cable link. Add the prompt to setup if needed, with one line of why |
| **Private CoreWLAN "join without remembering"** | The private network depends on joining the phone's hotspot without macOS saving it (LINK-PROTOCOL "Private network") | On the new macOS, run a private-network round (hook `privnet:test`). Check that the network is not in System Settings → Wi-Fi → Known networks afterwards, and that the Mac returns home |
| **Quick Share–AirDrop interoperability** | If Google's Quick Share–AirDrop interop reaches more phones, Ferry's own Quick Share code may matter less, or need to coexist with it | Read the Pixel and Android release notes. On an emulator or phone that has it, check that Ferry's Quick Share receive and send still work beside it |
| Call audio on the Mac | macOS gives call audio only to iPhones today (1.4) | Read the macOS Bluetooth hands-free notes, then repeat the 1.13 test: the voice channel still returns `kIOReturnUnsupported`? |
| Mirroring a locked phone | Android stops screen capture on lock | On the new Android: lock during Phone Screen, and check the PIN-on-Mac path (1.3) still unlocks and relocks |
| Background clipboard on the phone | Only the focused app or the default keyboard may read it (Android 10+) | Check the new Android's clipboard rules. The tile, share sheet and notification action must still send |
| Auto Unlock for the Mac | There is no public API to unlock the Mac session | Read the macOS release notes for a public unlock or companion API. Walk-away lock must still work |
| One-time codes in notifications (Android 15+) | They are hidden from listeners without a system-only permission | Check whether the new Android changes `Ranking` sensitivity. The SMS path must still show codes |
| Phone camera in Mac apps | It needs a Camera Extension signed by a paid team, which Ferry removed (1.8–1.10) | Check only whether Apple allows Camera Extensions without a paid team |
| Wireless Phone Mic system-wide input | Routing audio into Zoom/Meet/Teams as a native macOS microphone requires a signed `CoreAudio` `AudioServerPlugIn` (admin install) | Ferry detects free loopback drivers (e.g., BlackHole) automatically if installed (`AudioBridgeMac.detectLoopbackDevice`) |
| Desktop `WidgetKit` extension | Interactive desktop widgets require a `.appex` sharing an App Group entitlement signed with a paid Apple Team ID | Ferry uses its rich native `NotchIsland` and menu-bar status card instead |
| Tablet Sidecar (`CGVirtualDisplay`) | Private macOS API (may change across macOS updates) | Opt-in and off by default; dynamic `NSClassFromString` lookup reports unavailability honestly |
| Custom Homebrew tap | Homebrew 5.0's official `homebrew/cask` disables un-notarized apps | Use `install.sh` (recommended) or the template in `packaging/homebrew/ferry.rb` |
| Android developer verification (P6.3a) | Today only installs from 7 stores in 4 countries; from 2027 gradually all sideloading needs the "advanced flow" or a cable (adb) install | Read Google's verification FAQ for new countries and dates. Check that the Mac's silent updater still installs on a phone with the advanced flow on |
| Accessibility and "restricted settings" | Ferry's control switch depends on them | On the new Android, install from a file and check that the "Allow restricted settings" steps and wording still match |
| Bluetooth LE background scanning and companion presence | The side channel and the Mac beacon depend on them | Check the Bluetooth and companion-device behaviour changes. Run the BLE copy trial (`kit/bletrial.sh`) |
