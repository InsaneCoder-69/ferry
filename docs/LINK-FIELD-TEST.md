# Ferry link: field test log

Phase 1 of the Continuity work: the Mac side lives inside Ferry (`LinkCore`, `FerryLink`), and the phone side is Ferry for Android (`android/`). Wire protocol: [LINK-PROTOCOL.md](LINK-PROTOCOL.md).

## 2026-12-06: realme GT 6T (RMX3853, Android 16), M2 MacBook Air (macOS 27.2.1), home Wi-Fi

Sizes [measured]:
- Ferry.app with the link: 1,124 KB installed (was 948 KB).
- Ferry for Android: 33 KB APK (37 KB after the second pass). No libraries, built with the bare SDK tools by `android/build.sh`.

| Feature | Result | Measured |
|---|---|---|
| Pairing (6-digit code, X25519 + HKDF + HMAC, AES-256-GCM) | PASS | handshake 117 ms |
| Reconnect after Ferry restarts on the Mac | PASS | under 1 s while the phone's socket was already closed; up to the read timeout otherwise (now 40 s) |
| Reconnect after the Android app updates | PASS | 2 s, no user action (MY_PACKAGE_REPLACED) |
| Clipboard Mac → phone (automatic) | PASS | arrived within the 2 s check |
| Clipboard phone → Mac (share sheet) | PASS | |
| Notification mirror phone → Mac | PASS (received and logged) | Mac banners need notification permission, which was denied on this Mac |
| Ring phone | PASS | |
| Battery to the Mac menu | PASS | sent on connect and on change |
| File Mac → phone, 100 MB | PASS, SHA-256 match | 2.9–3.2 MB/s |
| File phone → Mac, 100 MB | PASS (received) | 3.4 MB/s |
| Ferry's existing tests (`ferry-harness`) | PASS | 87/87 |

Notes:
- Wi-Fi speed is bounded by this phone's link: 68 Mbps PHY at −63 dBm. Speed was the same with the screen on and off. Large files should still go over USB, where Ferry's MTP path does about 40 MB/s.
- Android 16's Conscrypt rejects `KeyPairGenerator.initialize(NamedParameterSpec.X25519)` with "No AlgorithmParameterSpec classes are supported". The default `XDH` generator produces X25519 keys.
- `pm grant POST_NOTIFICATIONS` is refused from adb on this realme build; the app asks for it at runtime.
- Bugs found and fixed during the run:
  - The Mac session was freed during the handshake.
  - Ferry crashed after a file send: `DispatchSemaphore` deallocated below its initial value.
  - Battery was not sent on reconnect.
  - A pairing intent was lost when the activity was already open.

## 2026-12-06, second pass: end to end, including failure cases

Same phone, Mac and Wi-Fi. The negative tests used a fake phone that speaks the protocol (Swift, built against `LinkCore`'s crypto).

### Pairing and security

| Test | Result |
|---|---|
| Pair without knowing the code (offline brute force of the Mac's tag) | **Failed on the old build: code found in 5.45 s and paired.** Fixed with masked keys (see LINK-PROTOCOL.md). On the new build the attack finds nothing. |
| Right code, 5 runs, including one with leading zeros | PASS 5/5 |
| Wrong code | Rejected; the phone keeps its existing pairing |
| Right code after a wrong attempt, code reused after success, no code active | Rejected: each code works once |
| Resume as an unknown phone | Rejected |
| Tampered encrypted frame / replayed frame | Connection closed (GCM auth failure / nonce out of order) |
| 2 GiB length header, garbage hello | Connection closed / rejected |
| Client that connects and says nothing | Dropped after 10.5 s (new handshake timeout) |
| Real phone pairing through the new handshake | PASS, 134 ms |

### Features

| Feature | Result | Measured / notes |
|---|---|---|
| Notification mirror | PASS | In the Mac's Notification Center with the Reply button |
| Reply from the Mac | PASS | A test app received "On my way 🚗 — see you at 8" intact |
| Dismiss on the Mac → removed on the phone → cleared on the Mac | PASS | |
| Removed on the phone → cleared on the Mac | PASS | Also seen with real Google Messages notifications |
| No duplicate banners after a reconnect | PASS (fixed) | The phone resends everything on connect; the Mac now skips unchanged ones |
| Clipboard round trip Mac → phone → Mac | PASS, byte-identical | Emoji (incl. ZWJ sequences), Devanagari, Chinese, newline, tab, quotes |
| No echo loop | PASS | |
| Password-manager copy (`ConcealedType`) not sent | PASS | |
| Over 256 KB not sent; 250 KB sent | PASS | |
| Quick Settings tile "Send to Mac" | PASS | |
| Files Mac → phone: unicode name, 0 bytes, same name twice, 3 MB random | PASS | SHA-256 match; the second copy becomes `same (1).txt` |
| Files phone → Mac: three shares in a row | PASS | Sizes verified (0 B, 9 B, 3,000,000 B) |
| Hostile names from the phone (`..`, `.`, empty, `../../evil.txt`, `/etc/passwd`) | PASS | Saved as `file`, `file 2`, `file 3`, `evil.txt`, `passwd`, all inside Downloads |
| Transfer cut off, phone → Mac | PASS (fixed) | Partial file deleted |
| Transfer cut off, Mac → phone (Wi-Fi off mid-100 MB) | PASS (fixed) | Phone deletes its partial file; the Mac logs the send as aborted |
| Battery | PASS | Level and charging changes arrive within 2 s |
| Ring + stop | PASS | Auto-stops after 20 s. Tapping the notification and its Stop button were both used on the phone; the event log shows `notification_clicked` and `notification_action_clicked`. The alarm volume is restored (fixed) |
| Lock Mac when phone leaves | Timer PASS; lock itself not run | The timer fires 63 s after the phone drops off Wi-Fi (was 102 s), and a phone that is back in time cancels it. The old action, `pmset displaysleepnow`, does **not** lock a Mac whose password delay is 15 minutes, as on this one. It was replaced with `SACLockScreenImmediate` (what ⌃⌘Q does); the symbol is present on macOS 27.2, but it was not called during testing |
| Wi-Fi off and on | PASS | Reconnects 0.1–0.25 s after the network is back |
| Ferry quit and relaunch | PASS | Phone back 1 s after the listener is up (Bonjour) |
| Ferry killed | PASS | 1–2 s usually; up to 30 s if the RST packet is lost |
| Doze (forced deep idle, battery exemption on) | PASS | Link stayed up 70 s; a clipboard copy arrived while idle |
| Menu bar icon "missing" over other apps | Explained, mitigated | The app in front (Claude) was full-screen, and macOS hides the whole menu bar, clock included, in full-screen apps. When the bar is shown over full-screen Claude, Ferry's icon is in it. ⌃⌥F now opens Ferry's menu from anywhere without switching Spaces. Also added: a remembered icon position, and reopening from Spotlight brings the window back |
| 100 MB Mac → phone on the final build (10 s ping) | PASS, SHA-256 match | 2.1 MB/s while the phone was in use |
| 100 MB phone → Mac on the final build | PASS (all 104,857,600 bytes) | 3.3 MB/s |
| Ferry's existing tests | PASS | 87/87 |

### Bugs found and fixed in this pass

- **Critical:** pairing could be completed by any device on the LAN while a code was showing (offline brute force). Fixed with masked keys and a 10 s handshake timeout.
- A pairing deep link was ignored when Ferry was already open on the phone. Fixed with `singleTop`.
- Half-received files were left behind after a disconnect, on both sides. Received files are now also checked against the announced size.
- After a ring, the alarm volume stayed at maximum; the ring notification was never cleared (wrong id) and was bundled with file notifications.
- Large phone → Mac sends held up all other messages, pings included.
- The Mac re-showed every phone notification on each reconnect.
- A pairing deep link paired immediately, so any app on the phone could have re-paired Ferry to its own "Mac". It now only fills in the fields.
- "Lock Mac When Phone Leaves" only slept the display, which does not lock with a password delay.
- The lock waited 102 s because the Mac needed 75 s of silence to decide the phone was gone. The Mac now pings every 10 s and the phone answers (`pong`).

Not tested yet:
- Typing the pairing code in the phone's own screen, and the deep link's new fill-in-only behaviour. The Mac's Pair alert was tested and shows the code. The phone was locked, then in use, so its screen was not driven.
- The lock itself (`SACLockScreenImmediate`): not called, because it would have locked the Mac mid-session.
- After one Ferry restart while the phone was locked, the phone took about 78 s to come back; every other restart took 1–3 s. The cause is not confirmed. realme's freezer (Hans) logged that it may not freeze Ferry because of the foreground service.
- Doze without the battery exemption.
- Mac sleep and wake.
- The Reply button inside the Mac banner, clicked by hand. The same message was sent through the test hook.
- Campus Wi-Fi with client isolation.

## Not built yet (Phases 2–4 of the plan)

Screen mirroring and control, the Mac keyboard and mouse driving the phone over USB (AOA; proven only in a Phase 0 spike), phone as webcam, Quick Share send and receive, hotspot assist, and SMS from the Mac. BLE presence is not built either; "phone left" is judged from the Wi-Fi link.

## 2026-12-06, Phase 2: screen mirror and USB control

Same phone and Mac, home Wi-Fi, USB-C cable.

| Feature | Result | Measured / notes |
|---|---|---|
| Mirror (MediaProjection → H.264 → AVSampleBufferDisplayLayer) | PASS | 872×1920 (long side capped at 1920), 6 Mbit/s cap; 10–35 fps, 0.1–0.2 Mbit/s on a still screen; 4,486 frames shown, 0 dropped in one run |
| Decoded frame checked against the phone's screen | PASS | VideoToolbox snapshot hook |
| Rotation | PASS | stream switches to 1920×872; window resizes |
| Consent prompt opened from the Mac | PASS with "Display over other apps"; otherwise a notification | Android 15+ background-start rules: the overlay exemption needs a visible overlay, so the app shows a 1-pixel one for a moment |
| USB touchscreen classified by Android | PASS | hid-multitouch → INPUT_PROP_DIRECT, TOUCH_SCREEN on display 0 |
| Tap mapping, rotation 0 / 90 / 270 | PASS | 90 and 270 checked by tapping known buttons in landscape |
| Keyboard | PASS | typing, Backspace, Esc closes the soft keyboard (Back) |
| Home, Back | PASS | consumer page 0x223 / 0x224 |
| App switch key (0x1A2) | FAIL on realme, replaced | KEY_APPSELECT reaches Android but the launcher ignores it; the window's button sends Alt+Tab (previous app) |
| Tap on a permission switch | PASS over USB HID | realme ignores `adb shell input tap` there; real HID touches work |
| USB wedge | Found and fixed | killing Ferry without unregistering, then re-registering the same HID ids, stopped all control requests and took adb offline for ~15 min until a port reset. Fixed: random ids per run, unregister on quit |
| SMS one-time code to the Mac, Send Text Message | Built, not yet tested | needs the SMS permission and a real code SMS |


## 2026-12-06, Phases 3 and 4

Same phone and Mac. Phase 4 was done without the paid Apple Developer account; see the table for what that changes.

| Feature | Result | Notes |
|---|---|---|
| Quick Share receive: Mac appears in the phone's Quick Share sheet | PASS | mDNS `_FC9F5ED42C8A._tcp`, listed as a laptop named after the Mac. The phone needs Bluetooth on to show the sheet's device list |
| UKEY2 handshake + PIN | PASS | same 4-digit PIN on phone and Mac (3 runs) |
| Text / link received | PASS | goes to the Mac clipboard; links get "click to open" |
| File received | PASS | 3 MB random file, SHA-256 identical, saved to ~/Downloads |
| Decline | PASS | phone shows "Declined", nothing written |
| Phone camera in a Mac window | PASS | back 1280×720, ~30 fps; switch to front camera works; closing the window stops the camera on the phone |
| Camera as a system webcam (CMIO extension) | Not possible for free | system extensions need a paid team's entitlement. Free route: OBS Window Capture of the Phone Camera window, then OBS Virtual Camera |
| Control over Wi-Fi (adb) | PASS: connect, screen size, persistent shell | tested with `adb tcpip` on the LAN (same transport as Wireless debugging). Taps were not sent because the phone was in use |
| Join phone hotspot | Built; Mac half partly tested | macOS hides the current SSID from `networksetup` (returns nothing), so success falls back to "networksetup silent + interface has an address". Not run end to end: it would drop the Mac's Wi-Fi |
| Stable code signature (free) | PASS | `scripts/make-signing-identity.sh` makes a self-signed "Ferry Self-Signed" identity in its own keychain; `bundle.sh` uses it. Designated requirement is now the certificate, so macOS privacy grants survive rebuilds. Gatekeeper still asks once ("Open Anyway") |
| BLE wake of the phone | Not feasible | macOS apps can't advertise service data (Quick Share's FE2C wake beacon); presence stays on the Wi-Fi link |
| Phone calls through the Mac (HFP) | Not feasible | macOS has no public API for a third-party app to act as a hands-free unit |

## 2026-12-06, fresh install end-to-end (both apps deleted, re-paired from scratch)

PASS: pairing with a new code; every permission granted from the app's own buttons; clipboard both ways; notification mirror; file Mac→phone and phone→Mac (SHA-256 match); battery; Mac sleep → phone reconnects in under 1 s; mirror 872×1920 with 0 dropped and USB Home; camera 1280×720 (first-run permission race found and fixed); hotspot prompt opens the phone's tethering settings; Wi-Fi control through bundled scrcpy 5.0.1 (connected, control ready, tap sent).

Not re-run on the fresh install: Quick Share receive (passed before the reinstall), Quick Share send Mac→phone, BLE presence, SMS code / Send Text, incoming call banner (needs a real call), Services menu, drop on the menu-bar icon, hotspot join (would drop the Mac's Wi-Fi).
