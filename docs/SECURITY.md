# Ferry security: threat model (P6.1)

Review of the `feature/continuity-link` code on 2026-12-11, read from the source rather than tested on devices.

- Every "protects" line cites the file that does it.
- Anything not confirmed in code is marked **unverified**.
- Gaps are rated **high**, **med** or **low**.
- The fixes that need code are collected at the end.

Wire details are in [LINK-PROTOCOL.md](LINK-PROTOCOL.md).

## Assets

| Asset | Where it lives |
|---|---|
| Pairing secret `LT` (32 bytes, one per Mac–phone pair) | **Mac:** `~/Library/Application Support/FerryLink/pairs.json`, base64, mode 0600 (`Sources/FerryLink/LinkController.swift`, `PairStore` at the top). **Phone:** private prefs `link` → `lt` (`android/.../LinkService.java`, `prefs()` and the pairing paths) |
| Keyring identity (X25519 private key) and member list | **Mac:** `keyring.json` in the same folder, 0600 (`Sources/LinkCore/Keyring.swift`, `write()`). **Phone:** prefs `kr_priv` / `kr_pub` |
| Session keys | Memory only. They are new for each session: ephemeral X25519, then HKDF (`Sources/LinkCore/Crypto.swift`, `Link.swift`; `android/.../LinkCrypto.java`, `Link.java`) |
| Phone data passing through the link | Notifications (with reply), SMS and one-time codes, contacts, call state, clipboard, files and Phone Files, recent photos, the screen (H.264), the page open in the phone's browser, the PIN typed on the Mac to unlock the phone, and Wi-Fi passwords the Mac shares or the phone's private-network password |
| Phone control | The Accessibility service "Ferry: use from Mac" (`FerryInput.java`) and the USB HID devices over the cable (LINK-PROTOCOL "USB control") |
| Update channel | The phone APK carried inside Ferry.app; the Mac sends it over the link and `Updater.java` installs it |
| Privileged helper | `ferry-netd`, a root LaunchDaemon used for Wired Internet (`Sources/ferry-netd/main.swift`) |

## What protects the link (all attackers)

- **Pairing:**
  - The 6-digit code lasts 2 minutes and is used once: any attempt burns it (`Link.swift`, `newPairingCode` / `takeCode`).
  - The X25519 keys are masked with the code (an EKE-style exchange), so an attacker gets one online guess per code.
  - Remaining weakness: an honest key is never on the curve's twist, so an observed exchange leaks about one bit per transcript. This is documented in LINK-PROTOCOL "Masked keys" and rated **low**.
- **Sessions:**
  - The resume handshake uses `LT ‖ fresh DH`, with HMAC authentication checked in constant time (`LinkCrypto.equal`).
  - Frames are AES-256-GCM with a strict counter, so a replayed, reordered or altered frame closes the session.
  - Session keys are forward-secret with respect to `LT`.
  - A frame larger than 2 MiB closes the connection, and an unfinished handshake is dropped after 10 s.
- **Cable:** the USB cable runs the same handshake in resume mode only (`LinkServer.accept`, `Link.swift`), so plugging in a cable never pairs a device.
- **Phone storage:**
  - Private app prefs, with `android:allowBackup="false"` (`AndroidManifest.xml`).
  - Every exported component except two activities is guarded by a system permission: `BROADCAST_SMS`, `BIND_ACCESSIBILITY_SERVICE`, `BIND_NOTIFICATION_LISTENER_SERVICE`, `BIND_COMPANION_DEVICE_SERVICE`, `BIND_QUICK_SETTINGS_TILE`.
  - The two unguarded activities are `MainActivity` (the launcher) and `ClipActivity` (the share target). `ClipProvider` is not exported.
- **Phone files:** paths are resolved by canonical path and must stay inside shared storage (`FsServer.java`, `resolve`).
  - Incoming file names have `/` replaced on the phone and are reduced to their last path component on the Mac (`LinkController.swift`, `case "file"`).
- **Logs:**
  - The Mac logs never contain notification text, clipboard text or SMS bodies, only sizes, app names and file names (`LinkController.swift`, `linkLog` call sites).
  - The phone PIN goes through an `NSSecureTextField`, is cleared after sending, and is not stored (`Mirror.swift`, `submitUnlock`).
  - The log a person exports removes personal fields (`LogRedact.swift` / `LogRedact.java`, P6.7).

## Attackers

### 1. Someone on the same Wi-Fi

**What protects:**
- They can't read or forge link traffic, and can't pair without the code shown at that moment (see above).
- A fake "Mac" found over Bonjour can't complete a resume handshake without `LT`.
- Phone Files runs inside the link, so there is no file server on the network (`FsServer.java`).
- Quick Share receive asks the person, with a PIN, before taking anything (`QuickShare.swift`, `onAsk`).

**Gaps:**
- **Med: names and ids in plaintext.**
  - The handshake hello is plaintext JSON and carries both device names and stable ids.
  - The Mac's Bonjour service name is the computer's name (`Link.swift`, `NWListener.Service(name: macName…)`, where `macName = Host.current().localizedName`).
  - A passive observer therefore learns device names (often the owner's name) and can follow a stable id across networks. (Whether macOS already broadcasts the computer name through its own services on the same network is unverified.)
- **Low: unauthenticated UDP wake.** The phone's wake listener on UDP 47131 accepts any `ferry-wake` datagram (`LinkService.java`, `startWakeListener`).
  - A spoofed datagram from the Mac's address ends the phone's current Wi-Fi session after 3 s, so repeated spoofing makes the link flap and wastes battery.
  - `ferry-wake privnet` acts only while the private hotspot is on, and the Mac's address there is unlikely to be spoofable.
- **Low: pairing can be blocked.** Anyone can burn the code that is showing by connecting in pair mode. Pairing then fails, but nothing is exposed.

### 2. Someone nearby with Bluetooth LE

**What protects:**
- The Mac beacon is `HMAC(LT, "ferry-mac-adv" ‖ 15-min slot)` (`Sources/LinkCore/Crypto.swift`, advertised by `MacBeacon.swift`; `MacToken.java`; vector in LINK-PROTOCOL). It is unlinkable across slots for anyone without `LT`, and the local name is just `Mac`.
- The "want" advert is keyed the same way.
- The GATT side channel uses `K = HKDF(LT, "ferry-ble-v1")` with fresh salts from both sides, sealed with AES-GCM and a strict counter (`Sources/LinkCore/Ble.swift`, `BleWire.java`).
- Notifications sent over Bluetooth carry the app and title only, never the text or codes.

**Gaps:**
- **Low: connection spam.** Anyone can connect to the Mac's GATT service and send a hello. Without `LT` every sealed frame fails and the channel ends, so the cost is radio time only.
- **Low: walk-away lock can be held off.** The lock uses Bluetooth distance (`BlePresence.swift`). A relay that repeats the phone's signal near the Mac could keep it from locking. This feature only adds locking; it never unlocks.

### 3. A stolen or borrowed unlocked Mac

**What protects:** macOS login and FileVault while the Mac is locked or off (not Ferry's doing).

**Gaps:**
- **Med: secrets in plain files.** `pairs.json` and `keyring.json` are plain files, protected only by mode 0600. Any process running as the user, or anyone at the unlocked Mac, can copy `LT` and the keyring key.
  - With `LT` they can act as the Mac from any network the phone can reach: Phone Screen and control, sending SMS, files, notifications and the side channel.
  - `PairStore` already says "can move to the Keychain" (`Link.swift`).
- **Med: no revocation from the phone.**
  - The phone forgets a Mac only when a keyring list says it was removed, or when the Mac refuses it (`LinkService.java`, the `remove("lt")` paths).
  - LINK-PROTOCOL "Limits of this build" says a phone cannot yet remove a device. A phone-side "Forget this Mac" button was not found (unverified).
  - So after a theft the person has to clear Ferry's data on the phone or reinstall it.
- **Low: test hooks.** They are off by default and turned on with `defaults write … linkTestHook` (`LinkController.swift`, where `dev.ferrylink.cmd` is gated). Turning them on lets any local process drive the link. That is no worse than the plain-file gap above.

### 4. A malicious app on the phone

**What protects:**
- Android's sandbox and Ferry's private prefs.
- Exported components require system permissions (see above).
- The pairing deep link only fills in the fields: the person still taps Pair (`MainActivity.java`, `handlePairIntent`).
- The updater installs only APKs whose package is Ferry's, and Android refuses any signed with another key (`Updater.java`).

**Gaps:**
- **High: auto-Allow can be triggered by another app's name.**
  - `FerryInput.permAllow` presses "Allow" on any permission-controller or package-installer window whose text *contains* "Ferry". The check is `mentions()`, which is `findAccessibilityNodeInfosByText`, a case-insensitive substring match.
  - It is always armed: `autoAllow` defaults to true, with no time window (`FerryInput.java`, `permAllow`, around lines 764–790).
  - An app named "Ferry Wallpapers", or "ferry" anywhere in its label, would have its camera, SMS, location or contacts requests granted by Ferry's Accessibility service.
  - The logic is clear from the code; it has not been reproduced on a device (unverified).
- **Med: the install window has the same flaw.**
  - For 10 minutes after Ferry starts its own update (`expectInstallUntil`), `pressInstall` presses Update, Install or Continue on any installer window that mentions "Ferry" (`FerryInput.java`, `pressInstall`).
  - An app that can request installs and starts an install of "Ferry Something" in that window gets it confirmed.
- **Low: unconfirmed sends to the Mac.** `ClipActivity` is exported (share target). A foreground app can send text or files to the Mac with no confirmation beyond a toast (`ClipActivity.java`, `onCreate`).
  - The data only reaches the person's own Mac, but it can fill the Mac's clipboard or Downloads.
- **Info: Ferry holds broad permissions.** These are Accessibility, All files access, SMS, call log and contacts, and the notification listener. A bug in Ferry itself is therefore high-impact. This is why the auto-answer code above must be tight.

### 5. Relay operator (Phase 3, not deployed)

**What protects:**
- Frames are sealed by the link before they reach the relay.
- The room id and token are derived from `LT` with separate labels (`RelayToken.swift` / `RelayToken.java`).
- The room pins SHA-256 of the first token and compares in constant time (`relay/src/index.ts`).
- Frames are at most 64 KB and are held at most 60 s; logs contain sizes only.

**What the operator sees:** IP addresses, timing, sizes, the room id, and the token in transit. See [relay/README.md](../relay/README.md).

**Gaps:**
- **Low: frames can be dropped, delayed or replayed.** The relay can do this; a replay fails the link's counter check.
- **Low: first-use risk.** Anyone who learned the room id before the pair's first connection could pin their own token. This is unlikely, because the id is derived from the secret.
- **Low: idle rooms are never removed.**
- **Unverified:** the Worker is untested and undeployed (D1).
- **Planned:** FCM wakes (P3.3) carry only an opaque token. Firebase would see the push token, timing and the Firebase project (P3.1 spike).

### 6. A network observer when the devices are far apart

**Today:** nothing Ferry sends crosses the internet. The relay and push wakes are not built into the app yet (P3.4).

**Later:** an observer sees TLS to the relay, or UDP between the devices (P3.5), with timing and sizes. Content stays sealed by the link.

### 7. A modified or compromised member device (the device list)

Any member's device list is merged by the others, so a member that has been tampered with can try to change the list.
What stops it today (14 Dec 2026):

- A known key keeps the device id and kind it was first listed with. A list that gives it another id or kind gets the
  key removed everywhere, so a phone's key can't be passed off as a Mac or as another device.
- Mac-to-Mac list sync only opens for a peer the list holds as a live Mac; a phone that says `"kind":"mac"` is refused.
- A device that arrives in another device's list, rather than being confirmed on this Mac with the 6-digit number,
  shows a notification on the Mac naming it and the device that brought it. The person removes it in Your Ferry Devices.

- Signed adds (branch ferry-improvements, 14 Dec 2026): every device has an Ed25519 key derived from its identity
  key, and each add is signed by the device whose person confirmed it (both ends of a join sign each other). A device
  trusts itself, then every device signed by a device it trusts. An unsigned or badly signed add is ignored, so a
  tampered member can no longer add a device the others will use. Removing a device also stops trust in what only it
  signed; a code pairing with such a device stays (it is its own trust).

What is still open: a tampered member can still remove devices (a removal is not signed; removals only take access
away). During the update window, a member whose list still has no signing key for a device can attach a wrong one;
the key clash rule then removes that device everywhere, so the person sees it and re-joins it. Devices that have not
updated can't read the new list format: they keep their links but stop following list changes until they update.

## Update and supply chain

**What protects:**
- Android accepts an update only when it is signed with the installed app's key.
- The updater never asks for a downgrade.
- A mismatch is reported to the Mac as `update_result.key` (`Updater.java`).
- The Mac's update check (12-15, `Updater.swift`, `LinkCore/UpdateCheck.swift`) only reads GitHub's latest-release answer: a plain version above the running one is offered, pre-releases and odd tags never are, and only a release page on this repo is ever opened. Update runs `install.sh`, which installs only a `Ferry.app` matching the pinned designated requirement, so a swapped download is refused. The check sends a `User-Agent: Ferry/<version>` and nothing else; it can be turned off.
- The root helper serves only the Ferry app, checked by code signature: identifier plus certificate hash. For an ad-hoc build it also requires the path `/Applications/Ferry.app` (`ferry-netd/main.swift`, `peerAllowed`).

**Gaps:**
- **Med: debug-signed phone app.** The phone app is debug-signed today (MASTER-PLAN 1.1). Whoever holds that machine's debug keystore (password `android`) can sign an update the phone will accept silently.
  - The release key exists (D8), and `build.sh` uses it when `FERRY_RELEASE_KS` is set.
- **Low:** `install.sh` is fetched from GitHub's `main` branch, by new installs and by the Mac's Update button. Anyone who can push to the repo can change what they run. This is normal for curl-pipe installers.
- **Low: ad-hoc builds.** For an ad-hoc build of the Mac app (built from source without the self-signed identity), the helper's check rests on the `/Applications/Ferry.app` path. That folder is usually writable by the user, so any process running as the user could put its own ad-hoc-signed app there and ask the helper to change routes and DNS. Release builds use the self-signed certificate check instead. Whether every release build is signed that way is unverified.

## Fix before release

1. **High: permission auto-Allow (`FerryInput.permAllow`).** — ✅ fixed 12-11 night; device-tested 12-13 night on an Android 14 emulator (0.4.216): Ferry's own box answered, ntfy's box 2 s later (window still armed) left alone, permission stayed off: armed for 20 s by `FerryInput.expectPermission()`, which every Ferry permission request calls first (`MainActivity.askPermissions`, `NotifAskActivity`); 3 s more after each answer for chained boxes. Originally: Arm it only for a few seconds after Ferry itself calls `requestPermissions`. Also require the dialog text to name Ferry as a whole word ("Allow Ferry to"), not a substring.
2. **Med: install auto-press (`FerryInput.pressInstall`).** — 🟡 fixed 12-11 night (untested): still inside `Updater`'s window, and now only when a node's whole text is exactly "Ferry"; a screen that merely mentions Ferry is logged and left alone. Originally: Press only inside the confirm activity that `Updater` itself launched, matched by its PackageInstaller session id. Also require the app label to be exactly "Ferry".
3. **Med: secrets in plain files.** — 🟡 built 12-12 night (Mac only, harness-tested with a fake Keychain, not yet run on the owner's Mac).
   - The code-pairing secrets from `pairs.json` and the keyring identity key from `keyring.json` move to the login keychain as generic passwords (service "Ferry link secrets"; accounts `pair:<id>` and `keyring-identity`; default ACL, so the Ferry build that made them may read them). Ferry is signed with the stable "Ferry Self-Signed" certificate (`scripts/bundle.sh`), so updates keep access.
   - The Keychain is read once at launch on a background queue (`SecretVault`, `KeychainStore`). After that, every secret comes from memory, so nothing on the link path, a timer or the main thread calls `SecItem*`.
   - A secret leaves its file only after it is written and read back byte for byte. The file keeps the non-secret fields and `"inKeychain": "1"`.
   - If the Keychain is denied or locked, or gives no answer within 60 s, the files stay as they are, one line is logged, and the move is tried again at the next launch. A moved item that has gone missing is logged, and that device pairs again.
   - New pairings and new keys go to the file first, then to the Keychain on a background queue.
   - Test hook: `keychain`. Harness: SecretVaultTests.
   - Not done: an ACL limited to Ferry's signature beyond the default, and the data-protection keychain (it needs a paid team id).
   - Originally: Move `pairs.json` secrets and the keyring private key into the Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, ACL limited to Ferry's signature).
   **12-13: undone after a live night.** macOS ties a legacy Keychain item to the exact build of an app with no paid
   Apple team id (its partition is the code hash), so the first Ferry update after the move waited behind a password
   prompt on the locked Mac and no phone could link for the rest of the night. Ferry now reads anything it moved back
   once (one prompt), returns it to the 0600 files, deletes the items and restarts; nothing goes into the Keychain.
   Open: protect the files another way (a wall for a free, self-signed app; revisit with a team id).
4. **Med: names in plaintext.** — 🟡 fixed 12-12 (0.4.146); 12-13 night the emulator's pairing screen listed the Mac as "Ferry-9bda", not its computer name.
   - Between a new phone and a new Mac, names go only sealed with the handshake's keys. See LINK-PROTOCOL "Names"; checked by the harness's NamesTests and the phone's NamesTest.
   - The Mac advertises Bonjour as `Ferry-xxxx`. The phone finds its Mac by TXT `id`.
   - For one release, an old phone still gets the Mac's name in the clear.
   - Still in the clear: keyring join and Mac ↔ Mac sync.

   Originally: Send device names only after the handshake, inside the encrypted session. Use a generic Bonjour name (for example "Ferry" plus a short random suffix) instead of the computer name.
5. **Med: no revocation from the phone.** — 🟡 fixed 12-11 night (untested): "Forget every Mac (lost or stolen Mac)" on the phone, after one confirmation, removes `lt`, every `lt:<mac>`, the keyring identity and list, `macId`/`macName`/`host` and the companion association, and closes the link. Originally: Add a "Forget this Mac" button on the phone that deletes `lt`, `macId` and the companion association.
6. **Med: release signing.** Sign every published APK with the release key (P0.2), and make CI refuse to attach a debug-signed APK to a release.
   — 🟡 12-13: `scripts/release.sh <version>` builds the release files (never publishes) and refuses a debug-signed APK,
   a certificate other than `docs/release-cert.sha256` (once pinned), an ad-hoc signed Mac app, or failing tests.
   — 🟢 12-14: pinned. `docs/release-cert.sha256` holds the release certificate; the phone checks an update's signer against
   its own before installing (`SignerPin`); `install.sh` checks the Mac app against the project's signing identity.
   Checked: no key → refused; the debug key → "REFUSED: the APK is signed with the debug key". The release-key run
   and the pin wait for the first release (the key's password is the owner's).
7. **Low: UDP wake.** — 🟡 fixed 12-12 night, v2 after review 3; realme 0.4.155: signed wake verified, corrupted one refused (hook `wakesend`); privnet wake not yet seen (0.4.147, vectors in WakeTagTest/wakeTagTests): every wake carries an 8-byte nonce and tag = HMAC(LT, "ferry-wake2" ‖ kind ‖ 30 s slot ‖ nonce); the phone takes ±10 slots (clocks 5 min apart), refuses a nonce seen in the last 11 min and a plain tag sent as privnet; it takes bare wakes only until its first v2 one. Originally: Authenticate it: `ferry-wake ‖ HMAC(LT, "ferry-wake" ‖ slot)[0..8]`. Ignore datagrams that don't verify.
8. **Low: ad-hoc builds and the helper.** — ✅ fixed and verified 12-12 (owner typed the admin password once; helper version 2 running; a non-Ferry client (`nc` on the socket) got no answer; Wired Internet through the realme: 200 in 0.19 s). Rollout: existing installs keep the old helper until `NetHelper.wantVersion` changes (one admin prompt): owner decision.
   - Signed with Ferry's certificate: `ferry-netd` serves only the app with the same leaf certificate, as before.
   - Ad-hoc signed: it now serves nobody unless an admin runs `sudo defaults write /Library/Preferences/dev.ferrylink.netd AllowAdHocPeers -bool true` (developer builds). Even then it serves only `/Applications/Ferry.app`.
   - Every refusal is logged with its reason (`/var/log/ferry-netd.log`).

   Originally: Have `ferry-netd` refuse ad-hoc peers unless an explicit developer setting is on, or require the self-signed certificate for every build.

## Ferry 2.2.0 hardening & privacy notes

- **Lookalike prompt rejection (`MirrorConsent.isFerryPromptText`):** `FerryInput` rejects permission and screen-share prompts mentioning lookalike names (e.g., `"Ferry Wallpapers"`, `"Ferry Pro"`, `"MyFerry"`, `"FerryApp"`) before any auto-press.
- **Optional `RECORD_AUDIO` permission:** Declared only for the opt-in Wireless Phone Mic (`AudioBridge`). Never requested at setup or unless the user explicitly enables Wireless Mic.
- **Folder Sync path safety & atomicity (`FolderSync`):** Rejects `..`, absolute paths, backslashes, and NUL bytes; streams files in 64 KB chunks to temp files and replaces atomically; simultaneous edits create `.conflict-<ts>` copies.
- **Strict RAM bounds across new modules:** Every cache/queue has an explicit byte and count cap (`AppStream.IconCache` 32 × 48×48 / 192 KB, `BoundedFrameQueue` 2–3 frames, `AudioBridgeProto.JitterBuffer` 20–60 ms, single `SketchActivity` bitmap recycled on destroy).
- **Wired Internet upstream probe:** Performs a non-blocking TCP reachability probe bound to the `utun` interface after DHCP configuration so logs immediately surface a tether with no mobile data. RNDIS forwarding remains IPv4-only today.
