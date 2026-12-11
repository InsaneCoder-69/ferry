# Ferry ↔ Continuity: the full plan

> Next actions live in [docs/MASTER-PLAN.md](MASTER-PLAN.md); this file keeps the evidence.

Goal: an Android phone and a Mac behave together the way an iPhone and a Mac do. Pair once, then never
touch the phone to make the Mac use it. Applies to every user, phone brand and Android 10–16.

Status key: ✅ works and tested on device · 🟡 built, not fully tested · 🔴 not built · ⛔ blocked by the
platform (what we do instead is written next to it).

## 0. Foundation (everything else rides on it)

| # | Item | Status |
|---|------|--------|
| 0.1 | **Cable first.** Phone on the Mac's USB → every feature runs over the cable (Android Open Accessory link, no USB debugging); unplugged → Wi-Fi link, automatically, mid-session, no user action | ✅ 0.4.10 on realme: switch in ~2 s, 16.6 MB/s, 0.26 ms raw round trip, mirror/camera/files keep running across a drop; real unplug by hand still to test |
| 0.2 | Wi-Fi link: pairing, encryption, resume, Bonjour fallback | ✅ |
| 0.3 | Link comes back after a force-stop, crash, update or reboot | ✅ (0.4.2) |
| 0.4 | Phone app updates itself from the Mac, silently | ✅ (realme's install scan can still block one; see 3.x) |
| 0.5 | Mac app ↔ phone app version check, clear "update the phone" path | ✅ over Wi-Fi: phone reports its version; the Mac carries the APK and, once the link has been steady 10 s, updates an older phone silently (0.4.12→0.4.13: sent after 11 s, installed in 7 s, back in 1 s). 🟡 over the cable: see Open |
| 0.6 | Bluetooth presence (near / far) | 🟡 |
| 0.7 | Works across brands: Samsung, Pixel, Xiaomi/HyperOS, OnePlus/realme/OPPO (ColorOS), vivo, Motorola | 🔴 (only realme tested) |
| 0.8 | Survives OEM battery killers: detect, guide once (lock in Recents, autostart, no battery limit) | 🟡 (0.4.26) setup step on realme/OPPO/OnePlus/Xiaomi/vivo/Huawei/Honor/Samsung… opens the maker's auto-launch screen, else the app page. Self-updates press through realme's "security scan" screen by themselves (0.4.27, verified over the cable: 6 s) |
| 0.9 | Recover the control service when Android turns it off (force-stop) | 🟡 (0.4.6) built: the phone notices, says why and opens Ferry's own switch; the Mac shows "control off". No app can turn an Accessibility service back on by itself (needs WRITE_SECURE_SETTINGS, adb only), so one tap by the person is the floor. 0.4.61: on Android 13+ an app installed from a file gets a grey "Restricted setting" switch; the prompts and setup steps now say "App info → ⋮ → Allow restricted settings" and open App info first. Live test needs the owner's OK (turns the service off) | 12-09 evening (9d7102d+, phone 0.4.101): found off since 14:53 with its switch still on in Settings (no process end at 14:53: cause unknown); an update brought it back. The phone now reports its switch state and why its app last ended (Android exit record + crash stack), logs when Android unbinds the service; the Mac reinstalls the same phone app once when the switch is on but the service is not running (20 s second look). 🟡 that heal not yet seen on its own: one same-version reinstall hit Android's confirm screen (pressed by the service, which was on); needs a stuck test (owner's OK). Updates now also wait for a phone call to end.
| 0.10 | Closing a window ends its work: mirror lets go after 5 idle min (reopen 0.31 s, no prompt), camera released at once, quitting the Mac app stops everything and hands USB back | ✅ 0.4.7–0.4.10 |

## 0b. The owner's goals and bug reports, from every session (Dec 5–8), with status

Collected 2026-12-08 from all nine Ferry chats. ✅ done and verified · 🟡 done, not fully verified · 🔴 open · ⛔ platform.

Goals
| Goal (owner's words, shortened) | Status |
|---|---|
| A "100% replica" of iPhone↔Mac Continuity; after pairing, never touch the phone | 🟡 tracked in sections 0–1 |
| Zero bugs in both apps, every feature end to end, both ways, Wi-Fi and cable, tested as a real user | 🟡 ledger in 2b–2d |
| Phases: 1 build, 2 test, 3 fix all at once, 4 rigorous real-world tests (the priority), 5 UI/UX | 🟡 phase 4 partly run |
| Real users: Wi-Fi only, no USB debugging; but cable first when plugged in | ✅ (0.1, 0.2) |
| Tiny apps: Mac ≤ 5 MB, Android ≤ 7–8 MB, light on RAM | ✅ 2.4 MB / 113 KB (12-09) |
| Works with any Android brand | 🔴 only realme tested (0.7) |
| Mirroring: Mac controls the phone, no cast prompt ever, ≥ 60 fps, low latency, touch like real touch | ✅ picture 72–90 fps, no prompt; 🟡 control feel |
| Use a locked phone from the Mac: PIN typed on the Mac, phone screen stays dark (phone in another room) | 🟡 / ⛔ (1.3): Android stops capture on lock; PIN on Mac built, untested with a real PIN |
| Hotspot turns on by itself and the Mac joins | 🟡 (1.15) not run end to end (moves the Mac off home Wi-Fi) |
| Continuity Camera with every control, any lens, wired or not | ✂️ removed 2026-12-09 (owner) |
| Transfer progress on the phone, in the Ferry window and in the notch | ✅ (1.7) |
| Universal Control | ✅ (1.17); real keyboard by hand still to try |
| No repeated notifications | ✅ (1.4) |
| Notch island: native-feeling, not jumpy, text not cut, instant hover response | ✅ (Dec 5 fixes) |
| Wired Internet: phone's internet over the cable, any Android, one tap, lossless RNDIS translator | ✅ verified 10:27 (2d) |
| Wired Internet password box says why the password is needed | 🔴 the new text not yet seen on screen |
| One main screen where every feature is one click away, on the Mac and on the phone | 🟡 Mac hub (12-08 22:40): every feature a tile or switch (Photos, Wired Internet, Share Wi-Fi, Universal Control, Phone DND added), rows See and control / Send / Phone / Internet, scrolls on small screens; checked by an off-screen render. Phone (0.4.62): unfinished setup steps sit under the connection card. Not yet looked at by the owner |
| Any manual step made obvious in the UI (owner's rule) | 🟡 Mac hub "Needs you" box: tap File transfer (size, 2× faster, 35 s fallback), re-plug the cable, turn on the phone's control service, allow All files access, each with why and a "Show on Phone" button where Ferry can start it; phone: "Needs you" setup steps at the top, plus Android 13+ "Allow restricted settings" spelled out (0.4.61). Rendered with demo text; owner to look |
| Fast lane: big files to the phone over its file mode while the rest moves to Wi-Fi; the phone switches itself (or shows its own USB pop-up with a hint) | ✅ realme, fully automatic: 1 GB in 30 s (37 MB/s) vs 63 s, three times, hashes identical (0.4.55-0.4.58); ✅ the person's own File transfer / Charging only taps kept and undone correctly (0.4.58); 🟡 hint path (control service off) and other brands not run; ✅ a send cut off by a link change is sent again by itself (200 MB cut at 4 s on the cable: half-file removed on the phone, re-sent, hash identical, 12-08 22:56); 🟡 the half-file sweep after a phone app crash (needs crashing the phone app, which can switch its control service off) |
| Open source on GitHub, easy install, README with every feature | ✅ pushed with the owner's OK 12-09 14:50: main and feature/continuity-link at d229999, CI green, README covers every link feature; no new release cut yet |
| Fresh-install test: delete both apps, reinstall, pair from scratch, test every feature | 🔴 not run (it unpairs the owner's phone; needs OK) |

Bugs the owner reported
| Report | Status |
|---|---|
| Mac didn't control the phone in mirroring; cast prompt kept coming back | ✅ (control service; force-stop turns it off: 0.9) |
| Black screen after unlocking; stuck when unlocking from the phone | ✅ 35610e9 (share restarts after unlock) |
| Unlocking from the Mac lights the real phone | 🟡 6193dbf: wakes dimmed then dark; untested with a real PIN |
| Same notifications again and again | ✅ |
| Hotspot doesn't work, no auto | 🟡 see above |
| Camera lacks controls and camera choice | ✂️ camera removed 2026-12-09 |
| Google Play Protect blocks the install | ✅ silent self-update presses through realme's scan (3.1) |
| Phone app quits when Wired Internet is tapped; tethering not turned on by itself | ✅ 0.4.40 (right switch, Back only in Settings) |
| Wired Internet: with the hotspot off the Mac lost internet after a while | 🟡 traced to the cable drops (3.6, hardware suspect); Ferry now falls back to Wi-Fi cleanly; long run on the C-to-C cable still to do |
| USB drops / "the USB bug" | 🟡 3.5 fixed; 3.6 waits for the C-to-C cable |
| Storage bar draggable; island too jumpy, slow on hover, text cut | ✅ (Dec 5) |
| "Can't open realme … 0x13" in file transfer; access not automatic after reconnect | ✅ (Dec 5) |

## 1. Feature parity with Continuity

Wall reasons (1.9–1.13, 1.20) are from Apple's and Android's documented behaviour as known to us, not re-proved on this Mac.

| # | Apple feature | Ferry | Status |
|---|---------------|-------|--------|
| 1.1 | iPhone Mirroring: picture, mouse, keyboard, scroll, gestures | Phone Screen | ✅ picture, 🟡 control |
| 1.2 | Mirroring with no prompt, ever | auto-press "Cast" via the control service | ✅ when control is on |
| 1.3 | Mirroring while the phone stays locked/dark | ⛔ Android stops capture on lock. Instead: PIN typed on the Mac, phone screen kept dark, relock when done | 🟡 unlock not tested with a real PIN |
| 1.4 | Phone notifications on the Mac with actions and reply | Notifications | ✅ (dedupe fixed) |
| 1.5 | Universal Clipboard (text, images, files) both ways, automatic | Clipboard | ✅ text both ways (phone→Mac: a real 559-char copy, 12-07); ✅ pictures both ways (Mac→phone 12/12 intact; phone→Mac Chrome "Copy image", PNG intact); ✅ a Finder file Mac→phone (≤ 20 MB). 🟡 not yet seen: pasting the Mac's picture inside a phone app, and a file copied on the phone reaching the Mac (needs a hand on the phone) |
| 1.6 | AirDrop | Files both ways + Quick Share both ways | ✅ both ways (300 MB each way over the cable, 15 MB/s, hash identical; Wi-Fi 1.8 MB/s, the 2.4 GHz network's limit); 🟡 Quick Share |
| 1.7 | Transfer progress on both devices + notch | Progress | ✅ |
| 1.8 | Continuity Camera: live view, lens choice, zoom, focus, exposure, torch, quality | Camera | ✂️ removed 2026-12-09 (owner: strip the camera; no paid Apple account for a camera extension, OBS too big) |
| 1.9 | Continuity Camera in Zoom / Meet / FaceTime | ⛔ other apps only see cameras from a CoreMediaIO camera extension, a system extension that macOS activates only when signed with an Apple Developer team (or with SIP turned off). The old DAL plug-ins no longer load since macOS 14. Ferry's own camera window works (1.8) | ✂️ removed 2026-12-09 (owner: strip the camera; no paid Apple account for a camera extension, OBS too big) |
| 1.10 | Desk View, Center Stage, Portrait | Camera extras | ✂️ removed 2026-12-09 (owner: strip the camera; no paid Apple account for a camera extension, OBS too big) |
| 1.11 | Phone mic as the Mac's mic | Not a hard wall (checked 12-08): an Audio Server plug-in (the BlackHole kind) loads from /Library/Audio/Plug-Ins/HAL when installed once with the Mac password; self-built copies run without Apple's notarization. Route: phone mic (AudioRecord, mic foreground service) → link → shared memory → a "Ferry Phone Mic" input every app can pick | 🔴 not built (large: plug-in in C + phone mic stream) |
| 1.12 | Calls on the Mac: see, answer, decline, dial | Call | 🟡 |
| 1.13 | Call audio on the Mac | ⛔ Tested 2026-12-09 with a real call: the Mac pairs with the phone as a Bluetooth hands-free unit (IOBluetoothHandsFreeDevice is still in the SDK) and dial, call state and hang-up all work, but opening the voice channel (SCO) returns kIOReturnUnsupported (0xE00002C7) with and without a live call; no audio device appears. Android gives no app the call audio either. Probe kept behind the `hfp:` test hook | ⛔ |
| 1.14 | Messages: SMS read, reply, send, threads, OTP auto-fill | Messages | 🟡 built (0.4.33): Messages window on the Mac (hub tile, menu): the phone's 40 newest conversations, the last 80 texts of one, reply, New Message, refresh when a text arrives. Reads only while the window is open, with READ_SMS that the phone asks for the first time; nothing stored. Not run on the owner's phone (private): first open is the owner's. 🟡 send and codes (need a number the owner agrees to) |
| 1.15 | Instant Hotspot: one click, phone turns it on, Mac joins | Hotspot | 🟡 not tested end to end |
| 1.16 | Handoff: open on the Mac what's open on the phone (links, pages) | Handoff | ✅ phone→Mac (0.4.24): the page open in Chrome/Firefox/Edge/Brave/Samsung/HeyTap shows as "Open Phone's Page: site" in the Mac menu for 30 min; follows page changes in ~2 s; never private tabs or while typing; only the site is logged |
| 1.17 | Universal Control: Mac cursor and keyboard on the phone | Universal Control | ✅ (Mac + phone 0.4.30) push the pointer past the right edge (40 pt deliberate push, outer edge only) → a pointer appears on the phone; click taps, drag drags, trackpad/wheel scrolls, right-click = Back, typing goes into the focused field (⌘V/C/X/A, ⌘H home, Esc back). Back: past the phone's left edge, ⌃⌥F, or the link dropping; the Mac pointer returns at the same height. Event tap (Ferry's Accessibility permission). Verified with real mouse and scroll events: entry, pointer, tap opened a Settings page, scroll both ways, exit. Typing verified through the same key path ("wifi", backspace); a real keyboard through the tap still to try by hand. Toggle: menu "Use Phone Past the Right Edge" |
| 1.18 | Find My / Ring | Ring | ✅ |
| 1.19 | Phone battery and status on the Mac | Battery | ✅ |
| 1.20 | Auto Unlock: Mac unlocks with the phone near | Walk-away lock / unlock | 🟡 lock when the phone leaves (built, not re-run tonight); ⛔ unlock: macOS unlocks the login session only through the password, Touch ID or a paired Apple Watch; there is no public API, and a typed-password hack would mean storing the Mac password, which Ferry won't do |
| 1.21 | Wi-Fi password sharing | Wi-Fi share | 🟡 built (Mac + phone 0.4.60): menu "Share This Mac's Wi-Fi with Phone": the Mac reads its network's name (macOS asks for Location once: it hides Wi-Fi names otherwise) and password (macOS's own keychain prompt), or asks for them; the phone opens Android's own "Save network?" screen (Android 11+, every brand) and the control service presses Save only when the screen names that network; the result comes back to the Mac. Password never logged. Phone → Mac: ⛔ Android gives no app saved Wi-Fi passwords; the hotspot (1.15) covers that way. Live test needs the owner's OK (adds a network to the phone) |
| 1.22 | Photos from the phone on the Mac (recent shots) | Recent photos | 🟡 built (0.4.32): "Recent Photos from Phone…" in the menu: a window of the 24 newest photos (previews sent on request, nothing stored); click one and the full photo lands in Downloads and opens. Uses the access Ferry already has (All files) or asks for photos on the phone. Not opened on the owner's phone (private): first run is the owner's |
| 1.23 | Phone files on the Mac (Finder-like) | Phone Files | ✅ over the link (cable: list 18 ms, up 13 MB/s, down 22 MB/s); ✅ Wi-Fi with no cable session (12-08 22:25, 0.4.59): 20 MB up 2.8 MB/s, down 3.1 MB/s, identical, rename and delete OK; ✅ a cable ↔ Wi-Fi hand-over in the middle of an upload or a 200 MB download now finishes identical (was: failed after 66 s) |
| 1.24 | Live Activities / ongoing phone status in the menu bar (timer, ride, delivery) | Live status | ✅ (0.4.29) ongoing notifications with a running clock, progress, Android 16 Live Updates or a live category (timer, navigation, ride, workout) show in the Mac menu; the newest ticks next to the menu-bar icon (" 1:32", " 60%"); updates at most every 2 s; ends with the phone's; restored after a reconnect. Media, calls, system and Ferry's own are skipped. Note: realme's own Clock shows no timer notification at all, so nothing to show from it |
| 1.25 | Do Not Disturb / Focus synced | Focus sync | ✅ (0.4.31) phone Do Not Disturb → Mac within 1 s (mirrored notifications then go quietly to Notification Centre, no banner); Mac → phone from the menu ("Phone Do Not Disturb") or ferry://focus/on|off, which a macOS Focus automation in Shortcuts can open. Verified both ways. macOS 27 doesn't let apps read the Mac's Focus (not even the menu-bar item through Accessibility), hence the Shortcuts link |

## 2. Phases

1. **Build**: everything 🔴/🟡 above that is not ⛔, cable-first (0.1) first.
2. **Test**: every feature as a real user, both directions, Wi-Fi and cable.
3. **Fix**: all bugs from phase 2 in one pass.
4. **Rigorous testing** (the priority): bad Wi-Fi, switching networks, plug/unplug mid-transfer, phone
   locked/asleep/rebooted, Mac asleep/woken, app force-stopped, low battery saver, a different phone brand,
   two Macs, huge files, many notifications, calls during mirroring, camera taken by another app,
   update during use.
5. **UI/UX** polish.

## 2b. Phase 2 log (2026-12-07)

Fixed:
- Phone's first message after connecting (info: files allowed, control on, version) was dropped: the Mac read before
  it attached its handlers. Phone Files then showed "Connect your Android phone" while the phone was connected.
- Launch opened the old file browser ("plug it in, choose File transfer") next to the hub, with the link running.
- Phone Files requests sent during a Wi-Fi ↔ cable switch waited out their timeout (30 s; the browser gave up and
  retried); reads are now resent on the new session (not yet reproduced on device).
- File browser opened at a remembered 814×332 frame (8 rows) with a 210 pt Kind column squeezing names: now at least
  900×560, Kind 120 pt.
- Hub switches had no accessibility names.
- Hub Recent list was lost when Ferry quit (now kept, with dates).
- A copy on the Mac while the phone was away was never sent; now sent when it reconnects (not yet tried on device).
- Hub: Clipboard card text cut off; Phone Files said "over USB"; Wi-Fi Control didn't say it needs USB debugging;
  cards were invisible to VoiceOver.
- "Copied from phone" banner on every phone copy (Universal Clipboard has none); now a line in Recent.

Fixed later the same day (0.4.14 to 0.4.21, all re-tested on the realme over Wi-Fi):
- File transfers whose random ID fell in 0x70000000+ (Phone Files' range) arrived empty: 1 in 16 Mac→phone, 1 in 8
  phone→Mac. IDs now stay below it on both sides.
- A modal dialog run from a main-queue block (Quick Share picker from the Services menu, the file "Replace?" question,
  anything from the ⌃⌥F menu) froze every main-queue task: link messages, mirror frames, quitting. Dialogs now run
  from the run loop; SIGTERM is caught off the main queue.
- Quitting while frozen left two Ferry processes fighting for the port; a second launch now shows the running one.
- Phone "Waiting for Mac (failed to connect to /192.168…)" notification redrew every retry for hours: now one calm
  line, redrawn only when it changes, no clipboard button while away, retries every 60 s after 2 min (wake packet,
  Wi-Fi change and Bonjour still reconnect at once).
- Every self-update left Ferry (n).apk in Downloads; now deleted after install. Any other .apk sent from the Mac
  was swallowed without a "Received" notification.
- Mirror dimmed the phone, then at once restored it: Ferry's own Cast press counted as a hand on the phone.
- Same notification re-bannered after a reconnect when the phone briefly sent the package id as the app name.
- Copying a picture on the phone put "content://…" text on the Mac clipboard.
- Reopening Ferry quickly relinked after 20 s (the first wake arrived while the phone still held the old session).

New: clipboard pictures and files both ways (Mac: screenshots, Preview, Copy Image, a Finder file up to 20 MB;
phone: copied images and files, served to the pasting app by a private content provider).

Verified on device this round: mirror over Wi-Fi 72–90 fps with no drops; camera 60 fps; 8 MB files round trip
identical; Mac→phone text, picture (12/12 intact) and file clipboard; self-update 8 s with no tap and no leftover
APK; link survives Mac sleep; transfer killed mid-way leaves no partial file; Quick Share picker no longer blocks.

After a hand re-plug (same evening): cable link up again by itself; over the cable Phone Files 20 MB 11.7 MB/s up,
24.1 MB/s down, identical; round trip 1.7–5.4 ms; camera 60 fps; mirror with HID control. Phone→Mac clipboard text
(a real copy, 559 chars) and picture (Chrome "Copy image", PNG intact on the Mac clipboard) both verified. One cable
drop right after plugging in was the owner switching Android's USB mode at that moment; it recovered by itself in 3 s.

Not yet verified on device: pasting the Mac's picture into a phone app (standard clipboard URI grant); a phone file
copied to the Mac clipboard; calm notification while the Mac is away for hours; calls and SMS (need a number the owner agrees to).

Test-environment limit: ferry-uitest's drop checks fail here because a pasteboard written by that process reads
back empty (also at 887d893); the harness (87) and MTP self-test (124) pass.

- Cable after a self-update over the cable: reproduced twice. The restarted app can't reopen the old accessory; the
  Mac's software re-plug fixed it only after ~40 s of failed tries. Now the Mac re-plugs at once when the cable
  session ends within 3 min of sending an update: cable back 5 s after the restart (Wi-Fi covers the gap).

Open:
- (none from this round; see "Not yet verified" above)

## 2f. Evening run (2026-12-08 22:05–22:45, phone 0.4.59–0.4.62)

Verified: Phone Files over Wi-Fi with no cable (1.23); Phone Files across cable ↔ Wi-Fi hand-overs (3.8); phone app self-updates
over Wi-Fi four times (0.4.59–0.4.62, 19–20 s each, no tap).
Built, waiting on the owner: Wi-Fi sharing (1.21), restricted-settings guidance (0.9), hub "Needs you" (phase 5).
Mistakes caught and fixed: a stuck Universal Control pointer on the phone after a test killed the Mac app (3.10); every test
restart put Ferry's window on the owner's screen (now FERRY_QUIET and never at login); one folder listing reached a log (deleted).

Waiting on the owner (asked 22:05): (a) hotspot test, (b) fresh install, (c) control service off for the hint path,
(d) a phone number for calls/SMS (1.12, 1.14), (e) typing the PIN for 1.3, (f) another brand (0.7), (g) re-plug on the C-to-C
cable (3.6, 3.9, fast-lane resend / half-file sweep, the new cable resync, Wired Internet long run), (h) pushing to GitHub.
Also theirs: Wi-Fi share live test (adds a network to the phone), mirroring control feel (1.1), Quick Share accept on the
phone (1.6), camera taken by another app (1.8: opening the camera app is off-limits for me), walk-away lock and Bluetooth
presence (1.20, 0.6: walking away; may show a Bluetooth permission prompt), Universal Control with the real keyboard, the
Wired Internet password box (shows only on a fresh helper install), Recent Photos and Messages first open (private).

## 2g. Late run (2026-12-08 22:50–23:15, phone 0.4.63–0.4.65)

Verified: the "re-plug the cable" note now comes back after a Ferry restart while the port is still dead (log line and the
hub's "Needs you" box, offscreen snapshot). It did not before: the "last seen on the cable" time was saved only once a
minute *compared with the previous 2 s tick*, so it stopped being saved after the first minute (fixed). Phone self-updated
over Wi-Fi twice more (0.4.64, 0.4.65, ~20 s, no tap).
Built, not seen (counted as not done):
- 3.11 cable cut mid-send: a cable session with no hello in 1.5 s clears the phone's stuck session at once (logs
  "usb: no hello yet…" and "usb: clearing sent in full" / "stopped after N KB"). Needs the cable back. Test order: 3–5 quiet
  restarts first (a slow normal connect also gets the zeros; check it is not slower), then 200 MB send + cut; pass = relink
  in ~4–5 s (was 22 s). If "clearing" logs and the hello still takes ~10 s, the stuck-read theory is wrong (look at the phone).
- Wi-Fi share (1.21): the phone taps Save only in the app that handles "add Wi-Fi network" (com.android.settings or what the
  phone resolves); logs the package once when it skips one. Not run live (adds a network to the owner's phone).
- No window at login (needs a real login), phone "Needs you" reorder (seen only in code and the build).
Every open row and its blocker:
- Cable down since 22:57 (port lost data, cable still in; 3.6): 3.11, 3.9, fast-lane resend / half-file sweep, hint path
  for "tap File transfer", Wired Internet long run. Owner: re-plug (ideally on the C-to-C cable, ask g).
- Owner asks (a)–(h) in 2f; plus 1.1 control feel, 1.6 Quick Share accept, 1.8 camera taken by another app, 1.20 / 0.6
  walk-away, Universal Control with the real keyboard, Wired Internet password box, Messages and Recent Photos first open.
- 1.11 phone mic: owner ask: installing an audio plug-in needs the Mac password; proof = the plug-in loads and shows as an
  input in Sound settings.
- 0.7 other brands, 0.8 battery killers on other brands: need another phone (ask f).
- 0.9 control service recovery: the hint path needs the service off for a minute (ask c).
- 1.12 calls, 1.14 SMS send: need a number the owner agrees to (ask d). 1.15 hotspot: ask a. 1.3 unlock: ask e.
- Fresh install: ask b. GitHub: ask h.
- Snapshot note: in the offscreen hub snapshot the status pills and the "Needs you" title render blank (likely the snapshot
  method with vibrancy, not the live window); check on screen when the owner next opens the hub.

## 2i. Overnight Wi-Fi run (owner asleep, 2026-12-08 23:50 → morning). Owner's OK: full use of Mac + phone, Wi-Fi only,
no GitHub push, nothing private (WhatsApp, Instagram, chats, photos). Ferry's cable link is OFF for the night
(`defaults write io.github.ferry-mtp.Ferry usbLink -bool false`; restore before the report). adb stays on the cable as a
test helper only (adb over the network was refused: Wi-Fi Control stays an owner item). Mac won't lock (screen lock off).

Settings changed tonight (restore list): usbLink=false; phoneOnUsbAt was set by hand at 23:10 (harmless).

| # | Feature, direction | How tested | Evidence | Result |
|---|---|---|---|---|
| W1 | Files Mac→phone | sendfile: | 21 MB in 16.8 s (1.2 MB/s), sha256 identical on the phone | ✅ |
| W2 | Files phone→Mac | share to Ferry's "Send to Mac" | 20 MB to ~/Downloads, sha256 identical | ✅ |
| W3 | Phone Files: list, upload, download, rename, delete | files: | list 48 ms, up 1.7 MB/s, down 3.0 MB/s identical, rename, delete | ✅ |
| W4 | Clipboard text Mac→phone, phone→Mac | pbcopy; phone tile; share text | Mac→phone (round trip identical), phone→Mac identical | ✅ |
| W5 | Clipboard image both ways | pbcopy PNG | Mac→phone 33206 B intact over Wi-Fi; phone→Mac image: earlier ✅ (needs a hand to copy an image on the phone) | ✅/earlier |
| W6 | Notifications phone→Mac, reply, dismiss | shell test notification | shown on the Mac; dismiss from the Mac removed it on the phone; reply: earlier ✅ (needs an app with reply) | ✅ |
| W7 | Ring | ring | not run at night (loud; owner asleep); earlier ✅ | earlier ✅ |
| W8 | Phone Screen: picture + control over Wi-Fi | mirror + real Mac mouse (CGEvent) | 872×1920 picture; scroll and click reach the phone (Clipboard tile sent 20 B); Cast prompt auto-pressed | ✅ |
| W9 | Camera over Wi-Fi | camera, camerastats | 1080p60 stream ran (559 frames in 10 s) BUT the phone's camera privacy switch is on: frames are black and Android asked "Unblock camera?" (cancelled; owner's setting kept). Fixed in 0.4.68: the Mac's camera window now says it is blocked by the phone's privacy switch and where to unblock it (verified on screen) | ✅ (switch kept on) |
| W10 | Quick Share both ways | qssend: | Mac→phone needs the phone's Quick Share receive screen (via the notification shade: off-limits at night); its waiting dialog blocked Ferry's main thread until closed. Earlier ✅ both ways | earlier ✅ |
| W11 | Universal Control (CGEvent keyboard + mouse) | real CGEvents past the right edge | entered; pointer moves; click tapped a tile; typed 314159 into a field, backspace cleared it; Esc = Back | ✅ |
| W12 | Handoff phone→Mac | handoffstate | not run at night: it opens a page in the owner's browser; earlier ✅ | earlier ✅ |
| W13 | Focus/DND both ways | focusstate, ferry://focus/on|off | Mac→phone DND on and off, the phone reported each change back | ✅ |
| W14 | Battery/status, live status | state, livestate | 100% charging shown, live status updates | ✅ |
| W15 | Reconnect: Mac app restart, phone app restart, Wi-Fi blip | kill -9 + relaunch, update | Mac restart relinks in 0–1 s (10+ times tonight); phone app restart (self-update) relinks in under 20 s; a real phone Wi-Fi blip (Android re-checking Wi-Fi after a network was saved, twice) relinked in 13–15 s | ✅ |
| W16 | Phone app self-update over Wi-Fi | deploy | 0.4.68 and 0.4.69 each sent over Wi-Fi, installed and relinked in ~20 s | ✅ |
| W17 | Hotspot (1.15) | hotspotjoin (same button leaves) | ✅ end to end 08:12–08:19 (0.4.77): one click on the Mac → phone turned its hotspot on and sent its own name and password → Mac joined (router = the phone), internet worked (ping 60–80 ms), Ferry relinked over the hotspot → click again → phone hotspot off, Mac back on home Wi-Fi and Ferry relinked in 19 s. Nothing typed. Fixes on the way: name with a trailing space the phone's screen hides (Mac now matches ignoring spacing/punctuation/case), Location needed for Wi-Fi names (asked once, in front), failed join returns the Mac home. Needs Location for Ferry once. Seen: the cable's USB data dropped during the test (3.6, hardware suspect); Ferry fell back to Wi-Fi | ✅ |
| W18 | Wi-Fi share (1.21) | wifiadd: (made-up network FerryTest-W18), then forgot it in Settings | Phone side verified: Android's own Save screen, Ferry pressed Save in 2 s, network listed in Saved networks, forgotten afterwards (twice). Found: saving makes Android drop the Wi-Fi link ~15 s, which lost the "saved" reply; fixed in 0.4.72 (reply kept and resent): Mac then showed "phone says saved". Reading this Mac's own Wi-Fi password needs the owner (macOS password prompt) Mac side: reading this Mac's Wi-Fi password needs an administrator name and password (System keychain); owner declined it 08:21 and Ferry reported "cancelled" cleanly. Owner's question: too many permissions. Proposal: move Wi-Fi share off the main screen (rarely useful: Ferry already links over the same Wi-Fi) | ✅ phone side / 🟡 Mac side needs admin |
| W19 | Control service off → hint → back on (0.9) | | adb is back on the cable, but my safety checks refuse to switch an accessibility service through adb. Owner toggles Ferry off and on in phone Settings → Accessibility | 🟡 owner |
| W20 | Lock when the phone leaves (1.20 / 0.6) | lockon (dry run), blefar:, blestats | Bluetooth stays "unknown": macOS's Bluetooth question for Ferry is waiting for the owner. New: 10 s after turning the option on, Ferry says plainly that it needs Bluetooth and where to allow it (its log line seen; the notification itself not seen, the Mac was locked). (A crash seen here came from my launcher, not Ferry: launched from a shell, macOS checks the shell's Bluetooth permission. Test launches now use `open`.) | 🟡 owner (allow Bluetooth) |
| W21 | Phone main screen: every feature one tap away (phase 5; 0.4.73: clearer maker-battery step and Hotspot tile text) | phoneapp, atap:, aswipe:, mirrorsnap: (control service only; the Mac was locked) | Screen: status, then Clipboard, Files, This screen, Quick Share, Wired internet, Hotspot, Pair a Mac, all one tap. Finished the last setup step on the phone (battery: Allow background activity); "Needs you" went 8/9 → gone. Note: that step is marked done when tapped (Android can't read maker settings); I set battery only, this realme shows no Auto launch. Still to check: a text field stays above the keyboard | ✅ / 🟡 keyboard |
| W22 | Fresh install + pair from scratch | | not run: uninstalling would cut the only link (cable dead, no adb) and pairing needs taps on both sides. Owner item | 🟡 owner |
| W24 | Cable after the re-plug (07:57) | sendfile, fsget, usbdrop | linked over the cable by itself; 50 MB up 14.9 MB/s, down 27 MB/s, identical; simulated drop → Wi-Fi → back on the cable in 22 s | ✅ |
| W23 | Overnight soak: link up, 5 MB round trip every 30 min | soak.sh (5 min heartbeat), soakrt.sh (Mac→phone→Mac, SHA-256, then delete) | 00:43–07:15: 14 of 14 round trips identical (5 MB up in 0.6–3.7 s), Ferry up all night, one Wi-Fi session from 00:55 to the end with no drop. Logs: reports/overnight-heartbeat.log, overnight-roundtrip.log | ✅ |

## 2h. Cable re-test after the owner's re-plug (2026-12-08 23:13–23:35, phone 0.4.65–0.4.67)

- 3.11 fixed and seen (above). Phone 0.4.66 keeps lines it logs while no link is up (or as one dies) and sends them at
  the next session ("earlier (…)"), which showed the phone's own reason for each cable end.
- New: the Mac's port dropped the phone's USB data twice (3.6), both times ~12 s after a test cut, mid-send. The phone then
  held the dead cable session for 48 s (its 35 s silence timer). Fix (Mac + phone 0.4.67): when the Mac loses a cable
  session it sends its Wi-Fi wake to the phone (0, 1.5, 3.5, 6, 10 s); a phone whose cable session has heard nothing for 3 s
  ends it and moves to Wi-Fi. Seen once: the phone moved 15 s after the drop (only two wakes were sent then; now five).
  The interrupted 200 MB send finished over Wi-Fi on its own both times (95–105 s).
- 23:40 simulated drops (new test hook usbdrop: the Mac closes the cable and doesn't reopen for 20 s, so the phone's read
  hangs as in a real drop): 5 wakes in 10 s gave Wi-Fi in 18, 2, 7 s; a wake every 1.5 s for 20 s gave 4, 7, 10, 14 s
  (was 35–48 s). Each time the phone logged the nudge. The spread looks like the phone's Wi-Fi power save delaying UDP;
  still 🟡. Idle cuts with a reopen: 2–3 s (the reopen frame ends the phone's session first).
- Open: 3.6 cable drops (cable data dead again since 23:28, re-plugged 23:34; needs a re-plug; the C-to-C cable test is still ask g).

## 2c. Morning summary (2026-12-08, final 05:06)

Built and verified on the realme tonight (Mac 2.8 MB, phone app 107 KB, 0.4.37):
- Handoff (phone page → Mac menu in ~2 s), Live status in the menu bar (timer, ride progress), Focus / Do Not Disturb
  both ways (also ferry://focus/on|off for a Shortcuts Focus automation), Universal Control (mouse past the right
  edge drives the phone: pointer, click, scroll, typing; back out by pushing left).
- Phone updates with no tap on realme (8 in a row, Wi-Fi and cable).
- Files: 300 MB each way over the cable at 15 MB/s, identical; 20 MB round trip over Wi-Fi identical (3.6 MB/s).
- Reconnect: 8 Mac-app restarts, each relinked within a second. Regression suites 87/87 and 124/124.
- Cable drops: cause found (macOS locks out accessories while the Mac is locked) and Ferry stops provoking it.
- Overnight soak over Wi-Fi, 02:05–05:05 (Mac locked, phone idle): link never dropped (0 session closes in 3 h), 18
  checks, round trip median 41 ms (7.7 ms–1.3 s), every hourly 5 MB round trip identical.
- Cable: off since 00:53, when the locked Mac turned off its USB port; it returns when you unlock the Mac or re-plug.
- After 05:06: the Mac went to sleep at 06:16 despite the keep-awake setting (link down until 08:34). On wake and
  unlock the cable came back by itself, but flapped for ~5 min (08:34–08:39: "Unable to send IO", one "bad hello")
  while the phone's USB changed modes as it was unlocked, and the Mac and phone both restarted the cable handshake at
  once. Steady after that, round trip 1–14 ms. Open bug 3.5.

Built, not run on your phone (they read private things, so you're the first to open them):
- Messages (Mac window: conversations, reply, new message): first open asks on the phone for SMS access.
- Recent Photos (menu → Recent Photos from Phone…): newest 24 photos, click to bring one over.
  Both windows were checked on the Mac with made-up data: layout, picking, errors, the "allow on phone" path.

Needs your hands: Universal Control with your real keyboard; calls and SMS sending (need a number you agree to);
Instant Hotspot (it moves the Mac off home Wi-Fi); unlocking the phone with a real PIN; a second phone brand.

Not possible (⛔): Mac camera/mic for other apps (needs a paid signed driver), call audio, mirroring a locked phone,
unlocking the Mac with the phone (macOS gives no app that), reading the phone's saved Wi-Fi passwords.

## 2d. Wired Internet and the cable drops (2026-12-08, morning)

New feature, Wired Internet: the phone shares its internet with the Mac over the USB cable, any Android, one tap.
- Every Android tethers over USB as RNDIS, which macOS can't use. Ferry speaks RNDIS itself (IOUSBHost, user space),
  leases an address from the phone (DHCP) and passes every frame both ways to a utun interface. A small root helper
  (ferry-netd, installed once with the Mac password) creates the utun and makes it the Mac's route and DNS; it removes
  them the moment Ferry's connection to it closes. Before the password box, Ferry says why it needs it.
- Phone 0.4.40: one tap (phone tile, or the Mac menu) checks the real tethering state, taps realme's USB tethering
  switch (which doesn't even call itself a switch: older builds hit Bluetooth tethering instead), and only presses Back
  while Settings is in front. The Mac leaves the cable alone while tethering starts and runs.
- Verified on the realme, 10:27: one tap → tethering on → RNDIS up → 10.122.116.36 via the phone, route and DNS on the
  cable. 25 MB down at 1.97 / 1.36 MB/s and 8 MB up at 193 KB/s; the phone's Wi-Fi hotspot on the same mobile data did
  1.03 MB/s down and 79 KB/s up, so the cable path isn't the limit. Stop/restart: back in 1 s, same address. Cable cut
  (10:30): Wired Internet closed itself and the Mac went straight back to Wi-Fi, no stuck route or DNS.
- Not yet seen: the password dialog's new text (the helper was already installed), Mac locked, phone asleep, a long run.

Cable drops (the "USB bug"): after a re-plug the Mac's port shuts off the phone's USB data within minutes and keeps it
off until the next re-plug (kernel: "AppleUSBHostPort::terminateDevice ... hardware port disabled", with
kPortStatEOF2ViolationCount rising each time). Proved not to be Ferry or software on the Mac: it happens idle with
Ferry, adb and every script stopped, on both of the Mac's USB-C ports (a fresh port went 0 → 1 errors within a
minute). The macOS accessory setting was a wrong lead: it happens on "Always allow" too. The owner's cable is
USB-A to C through an adapter/dock; a USB-C to C cable is on order to settle it. Ferry now: waits until the phone's USB
has sat still for 6 s before switching modes (realme's System UI puts it in file mode ~4 s after every plug-in), and
when the port loses the data with the cable in, says once (at most every 15 min) to re-plug and carries on over Wi-Fi.

## 2e. Phase 4 runs (2026-12-08 evening, cable, phone 0.4.41–0.4.44)

- Mac app killed and relaunched 8×: back on the cable in 1–2 s each time.
- Mac app killed mid 1 GB send: no partial file on the phone, relinked in 1 s (was 35 s before 0.4.42).
- Phone screen off + forced deep sleep (Doze IDLE) 2 min: link stayed up (round trip 3–20 ms), 20 MB file identical,
  no session closed.
- Phone app updated in the middle of a 500 MB send: send stopped cleanly, no partial file, link back on the cable in
  2 s, the re-send (524 MB) identical. Now an automatic update waits for transfers, mirroring and the camera to end
  (verified: held at 13:42:41, sent 2 s after a 500 MB send finished), and a refused install (realme's verifier,
  INSTALL_FAILED_VERIFICATION_FAILURE, seen once) is retried after a minute, up to 3 times.
- Speeds: see 3.7.

## 2j. Final pass of every tile (2026-12-09 11:00–11:40, Wi-Fi only, phone 0.4.86 → 0.4.92)

The owner asked for an end-to-end pass of every tile on both main screens. The cable carried no data, so this is Wi-Fi only.
Mac tiles were clicked with the real mouse once the hub was on a normal desktop (Ring, Pair a Phone, Quick Share, Do Not Disturb, Files picker);
earlier presses went through the tile's accessibility press (the `press:<title>` hook), the same action a click sends.
Phone tiles were tapped through Phone Screen's control (`atap`) with Ferry in front (`phonemain` hook). USB debugging was still on on the phone; Ferry no longer uses it.

| Tile | Side | Result |
|---|---|---|
| Ring | Mac | ✅ after fix: the phone now reports ringing/stopped, the hub says "Ringing … Click Ring again to stop", a second click stops it; a phone with no playable alarm says so (built, not triggered). Before: no sign on the Mac at all. Real mouse clicks verified. |
| Clipboard | Mac | ✅ after fix: the phone confirms the text is on its clipboard ("Clipboard sent to …"); an empty Mac clipboard says "Nothing copied on the Mac". Before: silent either way. |
| Phone Screen | Mac | ✅ no prompt (Cast auto-pressed), 306 frames in 5 s, no adb |
| Files | Mac | ✅ real picker → 200 KB test file sent in 0.04 s, sha256 identical on the phone, deleted on both sides |
| Phone's Page | Mac | ✅ "Nothing open on the phone" when nothing is open (an open page was not tried: it would open the owner's page) |
| Pair a Phone | Mac | ✅ code dialog with instructions and 2-minute expiry; Cancel closes it |
| Quick Share | Mac | 🟡 window opens and searches with clear instructions; the realme was not visible to Quick Share, and making it visible needs the phone's notification shade (off-limits to the tester) |
| Phone Files, Photos, Messages, Contacts | Mac + phone | ⏸ not opened: the session's safety check blocks loading the owner's private data. Passed in earlier runs (W3, 1.14, 1.22); owner to click once |
| Hotspot | Mac + phone | ⏸ skipped: moves the Mac off its Wi-Fi; phone tile opens the hotspot settings page (not to be captured) |
| Wired Internet | Mac + phone | ⏸ waits for a cable that carries data |
| Do Not Disturb switch | Mac | ✅ on → phone DND on in the same second; off → off |
| Lock this Mac when the phone leaves | Mac | ⏸ needs the owner's Allow on the Bluetooth prompt, and the test locks the Mac |
| Hub scrolling | Mac | ✅ after fix: tiles slid under a see-through title bar and overlapped the title; now the system title bar covers them |
| Clipboard | phone | ✅ phone → Mac, 13 bytes arrived (content not viewed) |
| This screen | phone | ✅ after fix, fresh and kept capture (12:40: Phone Screen closed, capture kept, tile tapped → picture back in under 1 s with no consent ask, over the cable): it now asks the Mac to open Phone Screen (picture in under 1 s). Before: a no-op when a paused capture was kept (read from the code: the activity finished at once); a fresh capture had no Mac window to show it in (read from the code) |
| Quick Share | phone | ✅ opens Google's Quick Share. Phone Screen shows it black: Android hides apps' secure screens from screen capture (only the system's own gesture bar and edge handle stayed visible). The black band shrinks away with Quick Share's closing animation; gone within seconds after Back (12:41). Not a Ferry fault; nothing an app can capture. Fixed: no fallback before (a phone without Google services would crash); now it explains what to use instead (0.4.92) |
| Pair a Mac | phone | ✅ shows this Mac by name, IP field, code field |
| Files | phone | ⏸ not opened (the picker lists the owner's files); passed earlier (W2) |
| Incoming call | phone → Mac | ✅ a real incoming call during the pass was logged as "call: ringing" on the Mac (timing not measured, banner not looked at); not touched |

Totals: 24 tiles on both main screens: 10 ✅, 1 🟡, 13 not run (12:41). A Mac file picker left open does not stall the link (phone notifications kept arriving); only the test hooks wait.
Tester rule learned: look at the phone screen right before every tap, and never tap while the owner is using the phone or is on a call.
Sizes after the pass: Mac app 2.4 MB, phone app 113 KB; Mac memory ~112 MB right after Phone Screen use.


## 2k. Owner's own check (2026-12-09 evening, Mac restarted ~19:13)

Owner's words, shortened; recorded as given.
| Item | Owner's result |
|---|---|
| Photos (Mac) | ✅ works |
| Messages (Mac) | ✅ works; "very bad UI": UI left for a separate UI session (owner's plan), functionality first |
| Phone Files / Files | ✅ "Files work" |
| "Phone works like a remote" | recorded verbatim (which tile was meant not asked yet) |
| Contacts | not mentioned: not owner-verified |
| Lock this Mac when the phone leaves | ⏸ owner: not important, later |
| Developer options (phone) | ✅ turned off by the owner |
| Bluetooth "Phone calls" switch | the phone shows no such switch for the MacBook Air, only "Contact sharing" (was off; the owner turned it on). Ferry needs neither: presence is its own BLE beacon (no pairing), Contacts goes over the link; the classic pairing only served the `hfp:` probe (call audio is ⛔ 1.13). Advice: contact sharing off; Forget the Mac is fine |
Owner's direction (12-09 evening): no UI work now; every feature must work as it should.

## 2l. Functionality run after the owner's call (2026-12-09 20:43–21:00, Mac build with "updates wait for calls", phone 0.4.101)

Hooks only, no phone screen, no taps. Every test file deleted afterwards by exact name and checked gone (ENOENT), including
"name (1).bin" copies a leftover half-file would have caused: none.
| Test | Result |
|---|---|
| Cable, Mac→phone (`sendfile`) and back (`fsget`, the Files read path) | ✅ 100 MB up 15.5 MB/s, down 26.2 MB/s, sha256 identical |
| Wi-Fi, same (cable held off with `usbdrop`) | ✅ 15 MB up 1.8 MB/s, down 2.9 MB/s, identical; the cable came back in the middle of the read and it still finished identical |
| Cut mid-send, 8 runs (`usbclose` / `usbdrop` at 1–6 s into 100 MB) | ✅ 8/8 identical; relink after a close 1–4 s; Wi-Fi takeover after a drop 3–9 s (see 3.12) |
| Cut mid-read, 8 runs (100 MB `fsget`, close or drop at 1–4 s) | ✅ 8/8 identical; relink about 1 s, except once 21 s (see 3.13) |
| Re-send budget (fix, Mac only) | ✅ fixed and re-run 4/4: see 3.11b |
| Decrypt errors | ✅ none on an established session; the one logged was the phone's dead old session choking on the clearing zeros (intended) |
| selftest / harness | ✅ 124/124, 87/87 |
Not run today: the phone's own "Send to Mac" share and Phone Files uploads (Mac→phone through the Files window); both ✅ earlier (W2, 3.8).
Raw output: ~/Ferry-backups/reports/cutloop-2026-12-09.out and cutloop-fix-2026-12-09.out.

## 2m. Fixes for 3.12, 3.13 and the untested paths (2026-12-09 21:05–21:50, phone 0.4.103 → 0.4.106)

Hooks only, no phone screen, no taps. Every test file deleted afterwards by exact name on both sides and checked gone.
| Test | Result |
|---|---|
| 3.12 Wi-Fi takeover after a dead cable session (cable still in) | ✅ fixed: 6 drops logged "the Mac went quiet on the cable for 3 s", Wi-Fi up 3 s later each (was 3–9 s); no false ends during 100 MB cable transfers |
| 3.13 relink after a cut mid-read | 🟡 fix in: the cause was leftover bytes swallowing the phone's hello; seen working twice on a relink after a drop ("found the phone's hello after 45 leftover bytes", session open at once). The cable mid-read cut loop itself waits for the re-plug |
| Cut mid-send on the cable, 1 run (the port then dropped, so the next 3 "cuts" did nothing: plain Wi-Fi sends) | ✅ the cut run re-sent and finished identical in 7 s; the 3 plain Wi-Fi sends identical |
| Cut mid-read on Wi-Fi, 3 runs (40 MB `fsget`, `linkclose` at 2, 5, 9 s) | ✅ 3/3 identical, link back in about 1 s |
| Phone's own "Send to Mac" share (100 MB, `share:` hook starts the service path the share sheet uses) | ✅ identical, 47 s over Wi-Fi |
| Same, link cut mid-way (`linkclose`) | 0.4.104: 3/3; 0.4.105: 0/2, the send stopped silently (a race, see 3.22); 0.4.106: ✅ 4/4 (cuts at 3, 8, 3, 12 s): half file removed, link back in 1 s, re-sent from the kept handle, identical |
| Files window upload, list, download, rename, delete (`files:` hook, 2 MB) | ✅ identical (over Wi-Fi: the Files window works without the cable) |
| Same, 40 MB with the link cut 6 s into the upload | ✅ the upload carried on after the relink and finished identical |
| Phone updates 0.4.103 → 0.4.106 over Wi-Fi (3 updates) | ✅ about 2–4 s each, control service still on |
| selftest / harness | ✅ 124/124, 87/87 |
The port dropped the phone's USB data again at 21:24 (3.6; also seen 14:29 before today's changes), so the cable part of the
read-cut loop could not finish; Ferry carried on over Wi-Fi and asked for a re-plug, as designed.
Script: ~/Ferry-backups/reports/cutloop3-2026-12-09.sh.

Later the same night (owner asleep from ~22:10; Mac kept awake, phone screen held on by Ferry, phone 0.4.107):
| Test | Result |
|---|---|
| Mac→phone send, 40 MB, link cut at 3, 8, 12 s (`linkclose`, Wi-Fi) | ✅ 3/3 identical, no duplicate copies |
| Files window download, 40 MB, cut 6 s into the download | ✅ identical, rename and delete OK |
| A real Wi-Fi drop (not a test) at 22:17:07 in the middle of a phone→Mac share ("Software caused connection abort" on the phone) | ✅ the phone sent it again, identical (3.22's fix doing its job). Such drops: 3 in the last 40 logs |
| Lock this Mac when the phone leaves | ⏸ Ferry has never been given Bluetooth on this Mac (state "unknown" in every log); turning the feature on brings up macOS's Bluetooth question, which only the owner can answer |
| Android 10–12 (goal) vs minSdk 33 | ⏸ unchanged, owner decision. Measuring the gap needs the Android 10 SDK (a download) or Android lint on a Gradle project; the bare lint run read only the manifest |
| Phone→Mac share with Ferry on the Mac quit for 25 s mid-way (the phone's 2-minute wait) | ✅ the phone waited, then sent it again, identical. Found 3.23 doing so |
| Same after the 3.23 fix: a normal quit, and a force-kill (`kill -9`) | ✅ both: no half file left; after the kill the next launch removed the hidden part; the re-send arrived under its own name, identical |
| Overnight soak: every 10 min a fresh 10 MB file Mac→phone, read back, shared back phone→Mac, sha256 each, deleted | 13 rounds OK: 5 with the phone unlocked on charge (22:17–23:03; 6 more held while other tests ran) and 8 with the phone locked on battery and the Mac lid closed (23:12–00:22). Then 7 rounds (00:39–01:39) found no link: 3.25. Results: ~/Ferry-backups/reports/soak-2026-12-09.txt |

What happened after that (from Ferry's log, the phone's own log lines and macOS's power log):
- 23:11:21 the Mac's lid was closed ("Clamshell Sleep"; on charge, the keep-awake held it in dark wake, so tests carried on). Ferry told the phone "Mac going to sleep"; the link came back 2 s later. The phone was locked 9 s later, presumably by the owner (Ferry has nothing that locks it).
- 00:27:42 the phone's connection broke ("Software caused connection abort", the same kind as the 22:17 drop). The link stayed down for 92 min, until 02:00:05, the same second the phone's 2 a.m. alarm went off: 3.25.
- 02:03 onward the Mac itself was asleep (lid closed, on battery: no app can keep it awake then). The 02:12 and 02:20 ends are the Mac sleeping, not a fault.
- 02:47, 14:18 and 14:27 Android force-stopped Ferry on the phone ("by user request": cleared from Recents, Force stop, or the phone's cleaner). Android turns the control service off on a force-stop (0.9), so it is off now: the owner turns it back on.
- 15:51 the Mac woke and the link was back over Wi-Fi in 2 s. At 15:52 the cable went in and Ferry moved to it in 9 s, with no taps.
New test hooks: `linkclose` (close whichever link is up), `share:<name>`, `rmdl:<name>`, `keepscreen:<min>` (phone holds its screen on, dimmed), `state` now shows the phone's lock and screen.

## 2n. Afternoon run (2026-12-10 15:52–16:50, phone 0.4.107 → 0.4.108, Mac + phone)

| What | Result |
|---|---|
| Overnight timeline re-checked against the Mac's power log (`pmset -g log`) | The "13 h down" was the Mac asleep (lid closed on battery 02:03 → 15:51). Phone-side gap stays 00:27–02:00 (3.25). |
| Owner picked File transfer on the phone during the cable link (15:57), Developer options off | Phone Files over USB never opened: "phone not answering" every 10 s for 7 min. The phone reported `mtp` without `unlocked` (every earlier working MTP session showed `mtp unlocked`, all with adb on); its MTP service answered not even USB status requests; PTP Device Reset refused. 3.26. |
| My USB reset of the stuck phone (16:04) | Wrong call: the phone left the Mac's USB data (battery kept charging, the phone still says `connected configured mtp`) and needs a re-plug. Ferry's "data lost with cable in" check said no: a gap in that check. |
| Phone 0.4.108 delivered over Wi-Fi by the Mac | 2 s from send to the new version's session |
| Files window round trip, 40 MB, Wi-Fi (new hidden-part path) | upload 3.9 MB/s, listed at full size under its real name, download identical, rename and delete OK |
| Mac app killed (-9) 12 s into a 200 MB Files upload (3.24) | phone: real name absent (ENOENT), only `.ferry-part-…` (34.9 MB); relaunch relinked in under 1 s. Test files removed both sides. |
| New phone report line | `battery: unrestricted, standby bucket 5, battery saver on` |

## 2o. Evening run (2026-12-10 16:50–17:35, phone 0.4.109 → 0.4.112, Mac + phone, owner's phone in use)

| What | Result |
|---|---|
| Messages rebuilt on Android's conversation list (`mms-sms/conversations`) with MMS, groups, drafts left out | 40 conversations, newest first, matches the phone's order (`smscheck`) |
| Messages window, seen on screen | list and a business conversation readable; the reply box now says "This sender doesn't accept replies" for senders like `JM-IDFCFB-S` (letters in the address) |
| Contacts / Photos / Phone Files windows, seen on screen | 465 contacts with Call/Text; 24 newest photos; Finder-like file list with free space |
| Incoming call (`ringsim`, Android sends each ring twice) | was two Recent lines and two sounds; now one |
| Phone Screen over the cable, first frame-age numbers | 43 fps; frame age on arrival 52 ms median, 220 ms p95; the Mac's own wait 0 ms median, 86 ms worst. Phone-side split (encode vs. send) added in 0.4.113. |
| Lost goodbye after a Wi-Fi change (40 s and 22 s relinks seen) | a wake packet from the same Mac on a session older than 3 s now closes the dead session at once (0.4.111) |
| Capability probe on the phone (`probe`) | facts in ECOSYSTEM-PLAN.md: the "computer" companion profile is privileged; watch profile and presence observing are open; Bluetooth off on the owner's phone |
| Leftover `/ferry-hand-test-1796491365` folder on the phone (empty, from an earlier session) | deleted, ENOENT after |

## 2p. Virtual-phone walk (2026-12-10 18:15–18:58, Android 16 emulator paired solo, phone 0.4.113 → 0.4.114, Mac granted)

Everything below was seen on the Mac screen and the emulator screen, not only in logs.

| Feature | Found | Now |
|---|---|---|
| Phone Screen, new phone with only the one switch | Share prompt waited for a notification tap; Mac showed a black window with no hint | The switch (accessibility) opens the prompt itself; stream in under 2 s. If only the notification can ask, the Mac says "tap Ferry's notification" |
| Phone Screen lag | Phone log: encode 492 ms median / 974 ms p95, send 0 ms. Frames queue **inside the encoder** | Encoder fed at most 60 fps, lowered when frames queue (KEY_MAX_FPS_TO_ENCODER): 36 / 116 ms under the same continuous scroll |
| One-time codes | Android 15+ hides code texts from listeners (Ranking sensitive), so no code banner without SMS permission; Ferry asked for SMS only when sending | Every SMS request asks the whole group in one dialog (opening Messages enables codes); banner "Code 660913 · From …, click to copy" verified, click copies; the hidden duplicate is dropped; code is the number after "code", not the sender's number |
| Texts in a conversation that once held a code | Android hides all later texts too: Mac got the same placeholder and dropped them | With READ_SMS the text and sender are filled from the message store by the notification's own time |
| Reply from the Mac | Sent, but Messages re-posted every conversation: 11 banners | Re-posts with an unchanged message time are not forwarded; the reply's own echo doesn't banner |
| Incoming calls | No ring at all without the phone permission (never asked) | Ring, caller, Answer, Decline, hang-up from Android's own call notification (CallStyle), no permission; verified answer → offhook → hang up → idle, and decline while ringing |
| Messages / Contacts / Photos windows | "Reopen this window" after allowing; Contacts stuck on "Loading…" with 0 contacts; Contacts re-asked the phone every 4 s | Windows fill in by themselves on Allow (perms_changed); "No contacts on the phone: type a number above"; one ask per window |
| Clipboard | Mac → phone ✓; phone → Mac ✓ with a real "Copy" tap (Ctrl+C on a keyboard isn't seen: no Copy tap or "Copied" pop-up) | — |
| Ring | ✓ start from the Mac, Stop on the phone, Mac hears "stopped"; auto-stop at 20 s | — |
| Link drop on opening Ferry (12:46) | Not caused by opening Ferry: the emulator's first link ran over mobile data, which Android closed when mobile went idle; back on Wi-Fi in 1 s. Can't happen with a real phone's LAN link | — |

Review fixes (helper agent review of 67318a5^..a363bd3, all verified by reading): SMS sends no longer wait behind file transfers; FILES_ASK no longer shares id 106 with INPUT_ASK; long uploads never delete their own part (6 h idle); pairing box first on a new phone; a reconnect can't drop a queued pairing; SMS observer unregistered; FileStore lock; no false "re-plug the cable" note after a USB detach; ping/pong matched by sequence; a text unanswered for 30 s says "Not sent" and can't double up.

Also verified: Phone Files without all-files access (the phone opens the page itself, the Mac explains, files appear by themselves after the switch); missed call → idle; a brand-new phone shows pairing first, then the two setup steps; real phone took 0.4.114 over Wi-Fi in 3 s with the switch still on. The file window prefers a phone on the cable (right with one phone, wrong only with two). Lag on the real phone (realme GT 6T, cable, 2026-12-10 19:20): the first rule wrongly cut it to 15 fps on a start-up spike (57 ms median, 204 ms p95 on a still screen) and kept that cap after reopening. Scrolling at 15 fps gave 35 ms median to the Mac; at 60 fps it gave 59 fps with 32 ms median and 47 ms p95. 0.4.115 judges only moving windows after a 10 s warm-up, trips only above 80 ms median, and starts each viewing at 60 fps. Verified on the real phone; the emulator's 492 ms case is far above the new limits but was not re-run. Over Wi-Fi (same scroll, home router): 58-60 fps, 38-40 ms median and 58-74 ms p95 to the Mac, send 1 ms median; reopening shows the picture in 1.1 s. The first open right after unplugging was black because the owner's notification panel was open: Android leaves its own panels out of screen sharing. 0.4.116: the control switch spots a System UI window at least half the screen tall (phone unlocked) and the Mac shows "Your phone's notification panel is open…" with Close It (dismiss-shade action). Verified on the realme over Wi-Fi: the owner opened the panel, the note showed within about 1 s (System UI window 2376 px tall); the Close It message shut the panel and the picture returned; no note on the home screen. The button itself was not clicked (the Mac's screen was in use); it sends that same message. Not covered: cable, SIM, OEM behaviour, Android 13–14, real-phone Phone Screen lag tail.

## 2q. Night run (2026-12-10 22:00 → 12-11 02:00 IST, phone 0.4.119 → 0.4.129, owner asleep, Wi-Fi + cable)

- Android 14 emulator walk (install from file, restricted settings via App info ⋮ → works as Ferry's hint says, notification access, pairing, Phone Screen 55 frames / 0 dropped, codes, files 5 MB identical, clipboard, calls): one bug, calls were invisible (Google Dialer there posts no call template), fixed in 0.4.121 and verified: ring, Answer, Decline.
- Android 13 emulator (earlier in the evening): App info had **no** ⋮ "Allow restricted settings" although Android marked the setting restricted. Emulator quirk or real is unknown; check on a real Android 13 phone.
- Ecosystem steps 2–3 merged and run live; results and fixes in ECOSYSTEM-PLAN.md "Night run results". Step 4 waits for the owner's "Nearby devices" tap.
- Cable: a single "phone auth failed" on the cable at 22:35 while the Mac was locked, healed in 20 s (the known stale-bytes case).
- Cleanup: emulators unpaired and removed from the keyring, emulators and adb stopped, Mac clipboard restored after each Bluetooth test, `solo` and `door` off.

## 2r. Day run (2026-12-11 08:00–10:00 IST, Mac d4fa72a → c15c3ca, phone 0.4.129 → 0.4.130)

- Step 4 no longer leaves the phone's one-time network in the Mac's Known Networks or System keychain (3 live rounds, 100 MB in 9.4 s, hash identical). Details in ECOSYSTEM-PLAN.md "Day run results".
- Phone 0.4.130: a copy on the phone now reaches the Mac over Bluetooth when there is no cable or Wi-Fi link (the copy watcher had kept the old gate). Updated itself over Wi-Fi in 3 s. Live test waits for the owner's copy.
- Two phones at once re-checked on the new build: passes.
- Step 5 lab on Android 13 (new today), 14 and 16 emulators: findings in ~/Ferry-backups/kit/step5/FINDINGS.md, decision with the owner.
- Cable data line lost at 03:01 during the step 4 tests (3.6 again, see the day-run table); needs one re-plug.
- Two old System keychain items (`AndroidShare_9062`, `AndroidShare_9439`, made by this morning's build) need the owner's admin password to delete.

## 2s. Frozen run (2026-12-11 10:20–13:35 IST, phone 0.4.132 → 0.4.133, realme + Mac, owner at the desk for one break)

- Freeze 0.4.132 (94dfa95): step 5 box waits 2.5 s, gives up only after two misses in a row. Re-frozen as 0.4.133 (e960784) after the break found that step 4's answers (privnet_ready and friends) were dropped by the Bluetooth allowlists on both sides, so a round asked over Bluetooth always ended "noanswer".
- Results with times and log lines: docs/ECOSYSTEM-PLAN.md, "Frozen run 0.4.132". Met: versions/keyring, Mac → phone copy over Bluetooth 20/20 + 3/3 on 0.4.133, 6/6 cut runs identical, ring ×2, notifications over Bluetooth. Behind: phone → Mac copy over Bluetooth 2/3 (no receipt), step 4 with the phone's Wi-Fi switched off (backlog). Borderline: battery hour 96 → 95 %. Not run: step 5 box on the realme, the step 4 speed round, Phone Screen 60 fps, click timing, emulators, lid, overnight, real call.
- Suspected, not yet proven: turning the phone's Wi-Fi off also ended the cable session for 2 s (07:46:17Z "network: lost (the link was up)" → "session ended (usb)").
- 3.26 🟡 (12-10 15:57) File transfer picked on the phone while the cable link ran, Developer options off: the phone's MTP
  service never answered (not even USB status requests; Device Reset refused) and the Mac's Phone Files retried USB every
  10 s forever. Root cause on the phone unknown (it reported `mtp` without `unlocked`). Mac fix built (67318a5): a USB
  phone that doesn't answer is set aside and Phone Files uses the Ferry link until a re-plug or 5 min. Not yet seen live
  (the cable needs a re-plug). ~~Open: the "data lost with cable in" check missed a port with USB2 active but no device.~~
  Fixed 3969d7b (12-10): a second sign (the phone says over Wi-Fi it is on a USB host, the Mac sees no USB device but
  its own) catches that port; checked in code 12-11 (`checkAccessoryGate`). The MTP stall itself waits for the Sunday cable.

- 3.12 ✅ (12:44) Right-edge handoff (pointer to phone) fired by accident and made the trackpad feel laggy (12-09 11:51). Fixed on
  the Mac: deliberate push only (0.3 s, 160 pt), not during a call, pointer taken only after the phone answers. Built and
  installed. Retested 12:44 with the owner's OK: start hook → on only after the phone answered, pointer moved, off; a
  48 pt flick in 60 ms at the edge (the old trigger) → nothing; a 270 pt push over 450 ms → handed over, then back. Switched
  back on. Gap: a Mac
  restarted mid-call didn't know about the call (a resumed session kept the old call monitor); phone 0.4.93 resends an
  ongoing call to each new session (built; the 'idle' report on session start was seen, the mid-call case needs a call). The guard sees phone-network calls only, not app calls (WhatsApp etc.).
- 3.14 ✅ (12:57) Wired Internet ignored the phone: the Mac's on/off setting was stuck off. A new offer from the phone turns
  it on; a click while connecting no longer cancels. Route via utun4, HTTPS 200 in 0.39 s.
- 3.15 ✅ (13:03) Right-edge handoff showed no pointer on the phone after the first quick stop (a stuck "pending" flag).
  Fixed, plus a deeper entry, a firmer way back and a hint on the phone (0.4.94). Two handoffs in a row: pointer shown both.
- 3.16 🟡 Clicks from the Mac slow (owner, 12:50): gesture segments replayed held time (a click late by its own length,
  slow clicks became long-presses). Fixed in 0.4.95, not yet measured (phone locked). Owner also wants Android's real
  pointer: built 13:15 as a USB mouse over the cable (AOA HID) for the handoff; accepted by the phone, feel to be
  judged by the owner.
- 3.17 🟡 Owner tried the USB-mouse handoff (13:15–13:28): "way better", but (a) the phone didn't scroll, (b) the
  crossing should be more seamless, (c) wanted it over Wi-Fi too. Found: 508 scroll events reached Ferry (whether
  they became wheel notches wasn't logged then); a 6-notch test on Ferry's own screen (13:36) moved nothing, with
  Android's pointer at an unknown height. Cause still unknown. Built (Mac + phone 0.4.96):
  the phone reports when something scrolled; two scrolls of 60+ points that move nothing switch Ferry to drag-scrolling
  (started well inside the screen, never from an edge). Ferry
  asks the phone at 40 pt of push, plugs in the mouse at 90 pt and only with a phone on the cable, off the main thread
  (the 0.3 s wait no longer freezes the crossing; if it's slow the drawn pointer goes ahead), push 130 pt / 0.25 s. A 2-pixel edge sensor on the phone feels Android's pointer at the left edge:
  Ferry places it at the Mac's height and brings it back at the phone's height after a short push (45 pt). If the sensor never answers, Ferry stops waiting for it. Over Wi-Fi the drawn pointer enters at the edge
  (Android's own arrow picture is built in but off until its tip is checked). Android draws its real pointer only for
  a USB or Bluetooth mouse: Wi-Fi can't, Bluetooth may (some Mac apps act as a Bluetooth mouse; needs a one-time
  pairing): owner's choice. Phone 0.4.97. Tested 13:57 over Wi-Fi (owner's OK, Ferry's own screen): crossed in 1.2 s from the hook, a
  300-point trackpad scroll moved the list by about a third of the screen, a short push left came back. Cable part
  (edge sensor, height, wheel) not tested: the cable dropped data at 13:56 ("needs a re-plug").
  Cable, 14:02–14:13 (re-plugged, Ferry's own screen): edge sensor ✅ (reports within ~250 ms); wheel ✅ (phone
  reported a scroll, the list visibly moved back to the top: the 13:36 failure was the pointer resting somewhere
  unscrollable); short push back ✅; pointer steps 6 px off the strip after crossing (a scroll or click there landed on
  the strip). Height matching ✅ when Android's speed was learned (0.80/0.35/0.65 exact) but unreliable: Android's pointer
  acceleration multiplies fast moves 2–12×, so steps overshot to the top or bottom. Now: into the top-left corner (exact
  whatever the acceleration), then down at an even pace (16 units every 8 ms) so the speed-up is constant and learned.
  Phone 0.4.98 (edge reports always send the last position). 14:21–14:29: corner-then-even-pace still overshot (Android
  speeds even paced moves ~8×, and a move straight after the fast push to the edge far more). Final: push to the left
  edge, wait for the sensor's first report, then one even-paced move (16 units / 8 ms) using the learned speed-up
  (only from moves of 40+ units; a move that hit the top/bottom raises it); once learned, the pointer is handed back
  when the move ends and the next report checks the landing. Landings 0.581/0.211/0.903 for 0.60/0.20/0.90 (1–2%),
  one step, 0.37–0.58 s. Owner's own crossing (14:25:59) landed at 0.12 for 0.12. Last change (no corner, move from
  where the pointer is) measured 14:31: 0.29/0.71/0.46/0.60/0.21/0.91 for 0.30/0.75/0.45/0.60/0.20/0.90, one step
  each, pointer handed back in 0.37–0.55 s; the push back worked every time. 3.17 ✅ on the cable; Wi-Fi keeps the drawn
  pointer (✅ 13:57); a real pointer without the cable would need Bluetooth (owner's choice, not built).
- 3.13 🟡 Cable: carried data 06:26–06:33Z (Phone Screen ran "over the cable" at 06:31Z), then "accessory gone" and
  "usb seen: nothing". Still comes and goes; cable/port check is on the owner's list.
- 3.8 ~~Phone Files failed when the link moved between cable and Wi-Fi mid-copy~~ fixed 12-08 22:15 (Mac): writes re-sent on the new
  session, reads asked again (also when the phone answers "link gone"), requests between sessions wait up to 15 s. Cuts at 1,
  2, 4, 5, 7 and 9 s into a 100 MB upload: all identical; a cut mid 200 MB download: identical.
  Re-run 22:53 on the cable after the port came back (Mac + phone 0.4.63): cuts at 3, 7, 7 and 9 s into a 100 MB upload and two
  cuts mid 200 MB download, 6/6 identical, no decrypt errors. The Mac's cable handshake now looks past the misaligned tail of
  the phone's cut-off session (found the hello after 114 688 and 179 712 leftover bytes) instead of failing "bad length" and
  sitting ~20 s on Wi-Fi: the download cut finished in 9.9 s (was 27 s). Phone 0.4.63 also closes a write handle left by the old
  session when the write is re-sent.
- 3.9 🟡 not seen again: 12 cut-mid-send runs and 4 restarts gave no decrypt error on an established session (the only
  decrypt errors were the phone's stuck old session failing on the clearing zeros, which is the intent, and one
  "nonce out of order" when the phone app restarted for its update). Old notes: seen once: "decrypt: authenticationFailure" on an established cable session (12-08 22:11:40), right after a cut
  during an upload when the Wi-Fi and cable sessions opened in the same second; the link recovered by itself. Not reproduced in
  16 more cuts. Next: run the cut loop for an hour once the cable is steady.
  12-09 20:45–21:00: 20 more cuts (8 send, 8 read, 4 on the fix), no decrypt error on an established session.
- 3.11b 🟡 seen once, cause unknown: the first cut run after the fix (23:14) ended "file send gave up after 3 tries": the
  phone's fresh cable session ended ~12 s after the relink with no port drop logged (its reason was lost: the
  offline-log keeping came after). Not seen in the 12 runs since.
  Likely cause found 12-09 20:55: every move of the link counted as a try, so a drop to Wi-Fi plus the Mac's own move back to
  the cable (6 of 8 cut runs logged both) used two of the three; one more flake ended the send. ✅ Fixed (Mac): a move to a
  better link (the old session replaced by a live new one) is not counted (log: "the link moved to usb; this re-send is not
  counted as a try"), capped at 6 moves so a flapping link still ends. Re-run 4/4 identical, each logging the uncounted move.
- 3.12 ✅ fixed 12-09 evening (Mac + phone 0.4.103): the Mac pings every second on the cable (10 s on Wi-Fi); a phone that has heard
  fast pings ends a cable session that has gone 3 s silent by itself, so Wi-Fi takes over about 3 s later (6 drops logged). Was:
  after a cable session dies with the cable still in (the port dropping the phone's data, 3.6), Wi-Fi takes 3–9 s:
  the phone only ends the dead cable session when a Mac "no session" UDP wake reaches it and it has heard nothing for 3 s,
  and wakes get lost to Wi-Fi power save. A real cable pull is seen at once. Possible fix: a cable-only heartbeat from the Mac
  every second so the phone ends a silent cable session after ~3 s by itself. Needs a phone update: batch with the next one.
- 3.13 🟡 fix in 12-09 evening (Mac), cable mid-read cut re-test waits for the re-plug: bytes left over from the phone's old cable session, read as a frame length, swallowed the new
  hello until the 10 s handshake timeout. On the cable the Mac now looks for the hello's shape and skips anything before it
  (seen working twice: 45 leftover bytes skipped, session open at once). Was: seen once (20:54:51): a cut in the middle of a 100 MB read left no link for 21 s: four Wi-Fi sessions timed out
  (POSIX 60) and the first cable handshake timed out; the read still finished identical. Wi-Fi to the phone was slow at the
  time (ping 47–141 ms). Five repeats right after: relink about 1 s each.
- 3.25 🟡 built, not seen (phone 0.4.108): (a) and (b) below are in: network lost/back/blocked, Doze and battery saver changes and the battery state are logged as held lines; an alarm allowed in Doze retries (30 s, 5 min once the Mac has been away 2 min); screen on, charger, Doze ending and network unblocked retry at once; a 'back after N min, slept M min' line on return. Needs an unplugged, locked night with the Mac awake (lid open or on power). Was: 🔴 open (12-10 00:27–02:00): the link stayed down for 92 min overnight with the phone locked, on battery and idle, while the
  Mac was awake (lid closed, dark wake, on charge). The phone's own log shows the connection aborting at 00:27:42 and nothing more
  until the link came back at 02:00:05, the second the phone's alarm woke it. Ferry was not killed in between (the force-stops
  were later). The Mac sends a wake packet every 20 s while it has no link, and the phone reconnects at once when Wi-Fi comes
  back. Neither worked, so the phone's network was most likely off, or it got no packets, until the alarm. That fits
  night-time network cutting by the phone maker (realme's sleep standby) or deep Doze. Not proven: the phone logs nothing about
  its network. Also, the phone's retry timer (Handler.postDelayed) does not run while the CPU sleeps. Next phone update:
  (a) the phone logs network lost and back, and whether Ferry is exempt from battery optimisation, as 'earlier' lines;
  (b) retries while the link is down use an alarm that fires in Doze (setAndAllowWhileIdle) as well as the handler;
  (c) if (a) shows the network cut, Ferry's setup screen points to the phone maker's night power setting (universal wording, with a per-brand hint).
- 3.24 ✅ fixed 12-10 16:48 (phone 0.4.108 + Mac): uploads are written as `.ferry-part-<name>` and renamed at the end (EndEdit or a whole SendObject); verified by killing the Mac app mid-upload (2n). Was: a Files-window upload whose Mac app dies mid-way leaves the part
  already written on the phone under its real name (a failed upload with Ferry still running deletes it: MTPKit's
  "don't leave a partial file"). Fix: the phone's file server writes a new file under a hidden temporary name and renames it
  when the Mac's upload ends, and removes stale temporaries on start. Needs a phone update: not installed overnight because a
  phone app restart drops the screen hold the owner asked for.
- ~~A phone→Mac send started while no link is up waits 2 minutes and then ends without a log line (only re-sends log "gave up").~~
  Fixed in 67318a5 (0.4.108), checked in code 12-11: `LinkService.sendFileTries` logs "file to Mac: gave up on <name>, the
  Mac was not connected within 2 minutes" and posts a "Not sent: <name>" notice on the phone.
- 3.23 ✅ fixed 22:40 (Mac): a file from the phone was written straight into Downloads under its real name, so quitting or
  crashing Ferry mid-way left a half file that looked complete (the re-send then landed as "name 2.bin"). Now it arrives as a
  hidden ".ferry-<id>-<name>.part" in Downloads and takes its real name only when complete; a quit removes parts in progress,
  and each launch removes any left by a crash. (The phone side was already safe: Android's "pending" flag hides a file
  until it is complete.)
- 3.20 ✅ fixed 12-09 evening (Mac + phone 0.4.103): Ferry's own software re-plug (after an update) brings the phone up in its
  default File transfer mode, which the phone reported as the person's pick, so Ferry stayed on Wi-Fi "until unplugged",
  and the phone repeated the pick to every new session. Now the Mac marks its own re-plug and tells the phone it wasn't a
  pick; the phone reports whether it still holds one in each session's info.
- 3.21 ✅ fixed 12-09 evening (Mac): a test cable drop within 180 s of an update over the cable started a second, needless software
  re-plug ("the phone app restarted after its update"). The update marker is now cleared once the cable is back.
- 3.22 ✅ fixed (phone 0.4.104–0.4.106): a file sent from the phone (share to "Send to Mac") was lost if the link changed
  mid-way; the Mac removed the half file and nothing re-sent it. The phone now waits up to 2 minutes for the link and sends
  it again (up to 5 attempts). Two more fixes found by testing: (a) a write that fails before the link's reader notices the
  end was taken as "some other failure" and the send stopped silently (0/2 on 0.4.105); a failed write now counts as a cut
  and the retry waits for a new link. (b) A share from another app comes with a read grant that may end after the hand-over,
  so the phone now keeps the file handle open and rewinds it for a re-send instead of opening the file again. 4/4 cuts
  identical on 0.4.106, each re-sent "from the kept handle". Owner check still useful: share a photo from Gallery and cut
  the link (the test hook shares Ferry's own Download file, which needs no grant).
- 3.11 ✅ fixed 23:30 (Mac + phone 0.4.67): 4 quiet restarts relinked in 1–5 s (one needed the clearing; ready 2 s after it);
  cut mid-send of 200 MB: 10 of 12 relinked in 1–5 s (was 22 s) and the re-send finished identical in size at 12–14 s; the other 2 runs
  were the Mac port dropping the phone's USB (3.6) right after the cut. Old notes:
  open: when the cable session is cut in the middle of a send to the phone, the link is gone for ~22 s before Wi-Fi takes
  over (idle cuts: 1–2 s). The send still finishes (see the fast lane row). Suspect: the phone sits in a blocked read of a
  half-received frame until a timeout. Next: have the Mac's endStalePeer also run when it closes a cable session itself.
  23:00 fix built, not yet seen on the cable: a new cable session that hears nothing from the phone within 1.5 s now
  sends the zeros that end the phone's stuck session (it was waiting for the 10 s handshake timeout plus a retry).
  The cable's data line dropped at 22:57 (3.6), so the re-test waits for a re-plug. Harness 87/87, selftest 124/124.
- 3.10 ~~Universal Control's pointer stayed on the phone~~ fixed (phone 0.4.59, the owner confirmed it went): when the Mac app was
  killed while the pointer showed, the phone never heard "hide". Now the pointer goes with the link, and after 1 min idle.

- 3.6 Cable data drops within minutes on the owner's A-to-C cable + adapter (see 2d). Retest on a USB-C to C cable
  plugged straight in: 10 min idle, then 10 mode changes, then Wired Internet for an hour.
  Tried 10:53: a 1 s USB keepalive (GET_STATUS every second, ~/Ferry-backups/usb-keepalive) did not help: the port
  dropped after 187 checks (~3 min), eof2 kept rising. So it isn't idle power-down either; the cable stays the suspect.

- 3.5 ~~Cable handshake race after wake/unlock~~ fixed (0.4.41, 2026-12-08 18:45): when the Mac reopened the cable
  mid-handshake the phone kept waiting for an answer to a hello the new reader never saw, and a frame left over from the
  old session made the Mac reject ("bad hello"). Now the phone re-sends the same hello on a reopen, and the Mac skips a
  repeated hello and leftover frames before it. Verified: 8 Mac-app kill/relaunch cycles on the cable, each back on USB in
  1–2 s, one leftover frame skipped, 0 rejects. Not yet re-run: the wake/unlock case itself.
  Also fixed (0.4.42): the Mac app killed in the middle of a 1 GB send left the phone's session stuck halfway through a
  chunk (it took the "reopened" signal as chunk data); the cable came back only after a 35 s software re-plug. Now the
  Mac flushes such a session out: relinked in 1 s, back on the cable 1 s later, no partial file on the phone.
  Also verified: 60 MB and 200 MB to the phone over the cable, 15–15.8 MB/s, checksums identical.

- 3.1 ~~realme's install scan blocks Ferry's silent update~~ fixed (0.4.27–0.4.37): Ferry presses "Continue installation" on the scan itself and the new copy closes the "Installed" screen; 8 updates in a row over Wi-Fi and the cable with no tap (7 s each). 0.4.37: only the new copy may press Back (the old one could hit the scan screen before its button showed).
- 3.7 Cable link speed (2026-12-08 19:05, 0.4.43). Phone → Mac 21 → 26–32 MB/s: the Mac now reads a whole frame per USB
  read (was 64 KB pieces). Mac → phone stays ~15 MB/s: Android's accessory driver (f_accessory, this kernel 6.1)
  gives the phone at most 16 KB per read, one read at a time; a bigger read buffer and 1 MB chunks were tried and
  change nothing. The phone's file mode (MTP) does 40–44 MB/s because its kernel driver moves big blocks itself.
  Next step to 40 MB/s to the phone: send big files over file mode (MTP) when on the cable. Not built yet: each switch
  re-enumerates the phone, which drops the cable on the current A-to-C cable (3.6); build it with the C-to-C cable.
  All runs 200 MB each way, SHA-256 identical.
- 3.2 Wi-Fi transfer speed is the network (2.4 GHz home Wi-Fi ≈ 1.5–2.3 MB/s); cable mode (0.1) fixes it.
- 3.3 ~~Reconnect after the Mac app restarts can take up to ~25 s~~ fixed: UDP wake, ~1 s.
- 3.4 Cable drops overnight. (2026-12-08: the "accessory lockout" explanation below turned out wrong or at most
  partial; see 3.6.) Old note: while the Mac is locked, macOS turns off the USB port of any accessory
  that reconnects ("Allow accessories to connect" security). Ferry no longer re-plugs or switches USB modes while the
  Mac is locked (c6609be), so a steady cable stays up; Wi-Fi carries the link if the port is turned off. To keep the
  cable through the night: System Settings → Privacy & Security → Allow accessories to connect → Always (owner's choice).
