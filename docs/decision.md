# Ferry: decision log

Every decision made on Ferry so far, in one place: what was decided, why, when, and by whom (Owner = the
project owner; Claude = proposed by Claude and kept). Compiled 2026-12-08 from all nine Ferry chats (Dec 5–8), the
commit history and docs/CONTINUITY-PLAN.md. Newest decisions go at the bottom of each section.

Status: **in force** · **planned** (agreed, not built) · **replaced** (kept for history).

## 1. Product and scope

| Date | Decision | Why | By | Status |
|---|---|---|---|---|
| 12-05 | Ferry starts as a tiny native Apple Silicon Android File Transfer app (MTP), open source | Free alternative to heavy paid apps (OpenMTP and the like); any Android | Owner | in force |
| 12-05 | Size budget: Mac app 3–5 MB (max ~6), cheap on RAM | "really really tiny", runs on the cheapest Macs | Owner | in force (Mac 3.1 MB) |
| 12-05 | Published on GitHub, easy to download, install and find | Every Mac user with an Android should get it free | Owner | in force (public at 7f664fc) |
| 12-06 | Extend Ferry into "Ferry link": a 100% replica of iPhone ↔ Mac Continuity; after pairing, never touch the phone | The owner's product goal | Owner | in force |
| 12-06 | Size budget raised: up to ~5 MB on each side (Mac and Android), Android ≤ 7–8 MB | Room for the continuity features | Owner | in force (phone 107 KB) |
| 12-06 | Work in phases: 1 build, 2 test as a real user, 3 fix all bugs in one pass, 4 rigorous real-world tests (top priority), 5 UI/UX | Ship something solid, not a demo | Owner | in force |
| 12-06 | Every feature built, tested and used both ways (Mac → phone and phone → Mac), like a real user | "zero bugs end to end" | Owner | in force |
| 12-06 | Claude tests things itself instead of waiting for the owner to find small bugs | Owner shouldn't be the tester | Owner | in force |
| 12-07 | Keep a verified / not-verified ledger instead of claiming "zero bugs" | Honest status; see CONTINUITY-PLAN 2b–2d | Claude | in force |
| 12-08 | New feature: Wired Internet (the phone's internet over the USB cable, every Android, one tap, no adb) | Owner's request: no hotspot needed | Owner | in force (verified 10:27) |
| 12-08 | All the owner's goals and bug reports tracked in one table (CONTINUITY-PLAN 0b) | Nothing the owner asked for gets lost | Owner | in force |
| 12-08 | All decisions tracked in this file | Easier to track | Owner | in force |

## 2. Users, connections and transports

| Date | Decision | Why | By | Status |
|---|---|---|---|---|
| 12-06 | Real users have Wi-Fi only: no USB debugging, no adb, maybe Bluetooth. adb is Claude's test channel only | "nobody's gonna use ADB" | Owner | in force |
| 12-06 | Mirroring/control first built on scrcpy over adb (3ea71f5), then rebuilt on the phone's accessibility service so it works over Wi-Fi with no adb (d238b85) | adb isn't available to real users | Owner → Claude | adb path **replaced** as the default; kept as an option |
| 12-07 | **Cable first**: when the paired phone is on the Mac's USB, every feature runs over the cable; otherwise Wi-Fi, switching automatically mid-session | Owner: "each and every feature should work wired way" | Owner | in force |
| 12-07 | The cable link uses Android Open Accessory (AOA), not adb or MTP: same encrypted session as Wi-Fi, no USB debugging | Works on any phone with no developer settings; carries every feature | Claude | in force |
| 12-07 | Phone Files runs over the link (cable or Wi-Fi) through a link-backed MTP phone, instead of needing the phone's file mode | Files work while the cable link runs and over Wi-Fi | Claude | in force |
| 12-07 | UDP wake packet + Bonjour for instant reconnect (~1 s) | Reconnect used to take 20–25 s | Claude | in force |
| 12-08 | **Why the link doesn't use the 40–44 MB/s file mode (MTP):** the phone's USB is in one mode at a time. In file mode the Mac sees only files; notifications, clipboard, mirror, camera and the rest need the accessory mode. Switching modes makes the phone disconnect and reconnect on USB, and each reconnect has dropped the cable on the current A-to-C cable + dock | One mode at a time; switches are risky on this cable | Claude | in force |
| 12-08 | Cable speed: the Mac reads a whole frame per USB read (phone → Mac 21 → ~30 MB/s). Mac → phone stays ~15 MB/s: Android's accessory driver gives at most 16 KB per read (tested: bigger buffers and chunks change nothing) | Measured, 200 MB each way, checksums identical | Claude | in force |
| 12-08 | **Planned (later):** a "Fast file transfer" toggle. Tapping it brings up Android's USB menu (File transfer / Android Auto) so big copies run at file-mode speed (~40–44 MB/s); the UI tells the user plainly what to tap and what pauses meanwhile (the cable link moves to Wi-Fi), and switches back when done | Owner: unlock the fast channel with one tap and a clear UI | Owner | planned |
| 12-08 | Planned: send big files to the phone over file mode automatically when the cable is in | Same speed gain without asking | Claude | planned (after the C-to-C cable) |

## 3. Cable reliability

| Date | Decision | Why | By | Status |
|---|---|---|---|---|
| 12-07 | Cable recovery: a "reopened" marker (zero-length frame), phone retries, software re-plug, Wi-Fi always replaces a stale cable session | The cable can stall; Wi-Fi must cover | Claude | in force |
| 12-08 | Ferry never makes the phone re-appear on USB while the Mac is locked (c6609be) | First theory: macOS locks out reconnecting accessories while locked | Claude | in force (theory later found partial) |
| 12-08 | Mac waits until the phone's USB has been still for 6 s before switching modes | realme's System UI forces file mode ~4 s after every plug-in | Claude | in force |
| 12-08 | When the port drops data with the cable in, Ferry says once (at most every 15 min) to re-plug and carries on over Wi-Fi | No software can bring the port back | Claude | in force |
| 12-08 | Cable drops treated as hardware (A-to-C cable + dock) until a USB-C to C cable proves otherwise. A 1 s USB keepalive was tried and didn't help | Drops happen idle with Ferry and every script stopped, on both ports | Claude | in force; retest on C-to-C (plan 3.6) |
| 12-08 | macOS "Allow accessories to connect" was a wrong lead; never change it on the owner's behalf | It happens on "Always allow" too; it's the owner's security setting | Claude | in force |
| 12-08 | Handshake: the phone re-sends the same hello when the Mac reopens the cable; the Mac skips repeated hellos and leftover frames; the Mac flushes a phone session stuck mid-frame | Fixed ~5 min flapping after wake (3.5) and 35 s recovery after a crash mid-transfer | Claude | in force (0.4.41–0.4.42) |
| 12-08 | Temporary keepalive for this Mac + this phone is not part of Ferry | Owner: "just a temporary solution until my C2C cable arrives" | Owner | in force |

## 4. Wired Internet

| Date | Decision | Why | By | Status |
|---|---|---|---|---|
| 12-08 | Design: a user-space translator from RNDIS (every Android's USB tethering) to a macOS utun, lossless, no kernel driver | Owner's own design; works on every Android | Owner | in force |
| 12-08 | A small root helper (ferry-netd) creates the utun and sets the route/DNS; installed once with the Mac password; serves only the signed Ferry app; removes route and DNS the moment Ferry disconnects | macOS needs root for routes; safety | Claude | in force |
| 12-08 | The password box must say why: permission to share the phone's internet with the Mac over the cable. The claim "nobody else can do this" is left out | Owner wants the reason shown; the claim can't be verified | Owner / Claude | built; the new text not yet seen on screen |
| 12-08 | Phone side: one tap checks the real tethering state and taps the right switch; Back only while Settings is in front | Old build hit Bluetooth tethering and quit the app | Claude | in force (0.4.40) |
| 12-08 | Menu checkmark means "running"; the title says why it's off | It said "working" when it wasn't | Claude | in force |

## 5. Features

| Date | Decision | Why | By | Status |
|---|---|---|---|---|
| 12-06 | Mirroring: no screen-cast prompt, ever: Ferry's accessibility service presses "Cast" itself | Owner: the prompt "is stressing me out" | Owner | in force |
| 12-06 | Mirroring targets: ≥ 60 fps, low latency (5–10 ms asked; ~60 ms acceptable for video), touch exactly like a real finger | Owner | Owner | in force (72–90 fps measured) |
| 12-06 | Locked phone: the PIN is typed on the Mac, the phone screen stays dark, relocks after. Mirroring a locked phone itself is impossible (Android stops capture) | Owner's phone-in-another-room use case | Owner / platform | in force |
| 12-06 | The phone gets its brightness back the moment a real finger touches it | Don't leave the owner with a dark phone | Claude | in force |
| 12-06 | Hotspot must turn on by itself and the Mac joins | Owner: "no auto working" | Owner | built, not run end to end |
| 12-06 | Camera: every control (lens, front/back, zoom, focus, exposure, torch, quality), cable or Wi-Fi | Owner: "it sucks" without them | Owner | in force |
| 12-06 | Transfer progress on the phone, in the Ferry window and in the notch island | Owner | Owner | in force |
| 12-06 | No repeated notifications, even after reconnects or restarts | Owner's bug report | Owner | in force |
| 12-06 | Universal Clipboard: reverse-engineer the owner's ClipRelay idea and do better; skip password-manager and sensitive clips; 256 KB text cap, 20 MB file cap | Owner suggestion; privacy | Owner / Claude | in force |
| 12-08 | Universal Control: push the pointer past the right edge onto the phone | Continuity parity | Claude | in force |
| 12-08 | Messages and Recent Photos: built, but the owner opens them first (Claude never reads them) | Privacy | Owner / Claude | in force |
| 12-08 | Not possible on this platform (⛔): Mac camera/mic for other apps (needs a paid signed driver), call audio, unlocking the Mac with the phone, reading saved Wi-Fi passwords | Platform walls | Claude | in force |

## 6. Updates, distribution and signing

| Date | Decision | Why | By | Status |
|---|---|---|---|---|
| 12-06 | No paid $99 Apple Developer account; unnotarized app with Gatekeeper "Open Anyway" is fine | Owner: many open-source apps do this | Owner | in force |
| 12-06 | The Mac carries the phone APK and updates an older phone silently | Users shouldn't sideload by hand | Claude | in force |
| 12-08 | On realme, Ferry presses through the install "security scan" and closes the "Installed" screen itself | realme blocked silent updates | Claude | in force |
| 12-08 | realme's install guard (com.oplus.stdsp, the "security scan / Continue installation" screen) removed from the owner's phone for users 0 and 10 (`pm uninstall -k --user`). Restore: `adb shell cmd package install-existing com.oplus.stdsp`. Google Play Protect and Android's installer stay. After the removal Android asked once to confirm an update (Ferry pressed it); the next update was fully silent. Ferry's code for the realme screens stays for other users, but can no longer be tested on this phone | Owner asked; it refused one update | Owner | in force |
| 12-08 | Phone updates wait until transfers, mirroring and the camera are done; a refused install is retried after a minute, up to 3 times | An update cut a 500 MB send in half; realme refused one install | Claude | in force (0.4.44) |
| 12-06 | Ask before pushing to GitHub or changing the release | Owner | Owner | in force (nothing pushed since 7f664fc) |
| 12-06 | Before deleting or reinstalling, commit everything; bundle backups in ~/Ferry-backups | Nothing lost | Owner | in force |

## 7. UI

| Date | Decision | Why | By | Status |
|---|---|---|---|---|
| 12-05 | Notch "Dynamic Island" for transfers, following Apple's Live Activities guidance: not jumpy, nothing cut off, instant hover response | Owner's review | Owner | in force |
| 12-05 | The storage bar is a read-only indicator, not a slider | Owner's bug report | Owner | in force |
| 12-06 | One main screen on Mac and phone: every feature one tap away | Owner | Owner | in force; phase 5 polish later |
| 12-06 | ⌃⌥F opens Ferry's menu from anywhere | The menu bar hides in full-screen apps | Claude | in force |
| 12-08 | UI must be mature enough to tell the user exactly what to do (e.g. which USB option to pick) | Owner | Owner | in force for new UI |

## 8. How we work

| Date | Decision | Why | By | Status |
|---|---|---|---|---|
| 12-06 | Subagents only Haiku, few and reused; keep usage lean | One Opus fan-out used 50% of a 5-hour limit | Owner | in force |
| 12-06 | Answer in English | Owner | Owner | in force |
| 12-06 | Be stubborn; no "limitations" talk, find a way | Owner | Owner | in force |
| 12-07 | Privacy on the owner's devices: never open or screenshot Photos, WhatsApp, Instagram, the camera roll or the notification shade; don't keep notification text or file listings; no calls or SMS without a number the owner agrees to; never type the owner's PIN or passwords | Owner | Owner | in force |
| 12-07 | Don't change security settings (macOS or phone) without the owner's OK | Owner | Owner | in force |
| 12-07 | Tests must not pop crash dialogs or windows on the owner's screen | ferry-uitest crashed visibly once | Owner | in force |
| 12-08 | When the owner is busy, work headless (logs, adb, test hooks); don't take over the screen | Owner watching YouTube | Owner | in force |
| 12-08 | Phone stays awake while plugged in (stay_on_while_plugged_in = 7) until the goal is reached, then back to 0 | Owner | Owner | in force (still 7) |
| 12-08 | Never quit Ferry normally during USB tests (quit resets USB); use kill -9 | Test hygiene | Claude | in force |

## Fast lane (2026-12-08)
- Big sends (≥300 MB) on the cable go over the phone's file mode (MTP, ~40 MB/s); everything else moves to Wi-Fi meanwhile, and the cable link comes back after. Only when the phone is on the Mac's Wi-Fi.
- First live run (0.4.45): after Ferry left the cable link the realme came back as charging + debugging (22d9:2769), not file mode; realme's 4 s auto-switch fires only on a real plug-in. The lane waited 30 s, fell back to Wi-Fi (4 MB/s), and the two mode changes cost the port (3.6, re-plug).
- So: give up after 10 s, never try again on that phone until a try works, and send leftovers once the cable link is back.
- Open: how the phone gets itself into file mode: Developer options "Default USB configuration = File transfer" (no taps, test first) or Ferry tapping File transfer in Settings (briefly visible on the phone). Break-even ≈ switch overhead × 23 MB; set the threshold from a measured run.
- 2026-12-08 later runs:
  - Root cause of the slow "fast" copy: Ferry's file browser stayed on the same phone over the link (Wi-Fi) when the USB file-mode phone appeared. Fixed: it moves to the better route when nothing is copying. Raw file mode on the realme: 38 MB/s up, 42 MB/s down.
  - With the phone in file mode: 1 GB in 32 s end to end (copy 37 MB/s), vs 64-71 s on the cable link; cable link back 8 s after; hashes match; no drops on this re-plug.
  - Getting the phone into file mode is the hard part, and must work on every Android (owner): "Default USB configuration" doesn't apply when the accessory mode ends (realme); realme posts no USB notification; Android's USB Preferences screen exists but is private to Settings (Permission Denial for apps).
  - So the phone now tells the Mac up front whether it can switch (control service on, unlocked, screen on, USB Preferences open to apps). If not, Ferry never leaves the cable: plain link send, no wait, no drop. On phones where the screen is open to apps, Ferry taps "File transfer" (label read from Settings, any language) and goes Back.
  - Phone progress notification redraws at most once a second (was ~3/s; System UI hit 82% CPU).
  - Test files are deleted from both ends after every run, by exact name.
- 2026-12-08 (owner): **If the phone can't switch itself to File transfer, bring up the phone's own USB pop-up and let the person switch.** The UI must make this obvious enough that anyone does it: say what to tap, why (how much faster), and that nothing else stops meanwhile. Nothing tapped → the normal cable link, no harm. Built (0.4.50):
  - Universal route: the system's "Charging this device via USB · Tap for more options" notification, which every phone posts once the cable carries no data mode. Ferry opens it (realme: it only expands the shade, so Ferry taps the notification there, as a finger would), then taps "File transfer" (label read from Settings, any language) and closes what it opened. If nothing gets picked in ~20 s, Ferry closes the shade/pop-up again.
  - Ferry's control service off: the same pop-up opens with a hint over it: "Ferry: tap “File transfer” to send 1.0 GB to your Mac 2× faster"; the Mac waits 25 s for the person, then uses the cable link. Not counted as a failure.
  - A failed automatic try turns the lane off for that phone for a day (not for good).
  - Never while the Mac is locked (macOS blocks new USB devices then; mode changes risk the port).
- 2026-12-08 21:06 **Fast lane works on its own (phone 0.4.55):** Ferry leaves the cable link, opens the phone's USB notification, picks "File transfer / Android Auto" in realme's "Use USB for" pop-up within 2 s, copies 1 GB at 37 MB/s, and the cable link comes back: 1 GB in 30-31 s end to end (cable link alone: ~63 s). Run twice, hashes identical, no drops, nothing touched on the phone by hand. What it took:
  - realme's pop-up label is plain text beside a separate radio button: Ferry presses the radio on the label's row (else taps the label like a finger).
  - Labels are matched on letters only ("File transfer / Android Auto", any slash or space); never "Photo transfer (PTP)" or the "File transfer options" heading.
  - Never press Back on System UI's pop-up after picking: on realme that cancels the choice. Only a Settings page is closed with Back; the shade is put away once the phone is really in file mode.
  - Ferry looks every half second while waiting (the pop-up sends no event Ferry hears) and searches every window, not only the focused one.
- Also: a send cut off by a connection change is sent again (up to 3 times, within 2 min); a File transfer the person picks on the phone is kept (rest on Wi-Fi) until the phone is unplugged; the phone app removes its own half-files left from a crash at start-up; no fast lane while another send runs on the cable.
- 2026-12-08 21:22 **The person's own File transfer pick, checked by hand (phone 0.4.57-0.4.58):** the owner tapped "File transfer": kept, everything else on Wi-Fi, the Mac copying over file mode. Then "Charging only": back on the cable link in 12 s. Fixes it took:
  - The phone's "File transfer was picked" message used to die with the cable (Wi-Fi not up yet), so the Mac undid the pick 10 s later. The phone now remembers the pick and repeats it on every new session.
  - In File transfer, Android keeps listing Ferry's old accessory, and the phone retried the cable handshake 20 times in 40 s. It now waits for the next mode change instead.
  - `scripts/bundle.sh` rebuilds the phone app when its sources are newer than the APK. A stale APK labelled with the new version made the Mac send an old phone app as an update.
  - Fast lane re-run after this: 1 GB at 36.9 MB/s, hashes identical, cable link back in 8 s, a single retry instead of 20.
- 2026-12-08 22:20 **Stuck Universal Control pointer (owner saw it).** Universal Control was on (22:16:46) when a test restarted the Mac app with kill -9; the phone never got "hide", so Ferry's arrow stayed in the corner of the phone. Phone 0.4.59: the pointer is removed whenever the link ends, and after a minute with no Mac movement (it returns on the next move).
- 2026-12-08 22:15 Phone Files over the link survive a cable ↔ Wi-Fi hand-over: writes are re-sent on the new session (a write at an offset is safe to repeat), reads woken by the old session closing or answered "link gone" are asked again, and requests made between sessions wait up to 15 s. The Mac's cable handshake now skips a misaligned tail of the phone's cut-off session (looks for the hello) instead of failing with "bad length" and waiting ~20 s.
- 2026-12-08 22:40 **Phase 5, Mac hub:** every feature is a tile or switch in one window (added Photos, Wired Internet, Share Wi-Fi, Universal Control and Phone Do Not Disturb; tiles in four rows: See and control, Send, Phone, Internet). A "Needs you" box at the top lists every step only the person can do, with why and a "Show on Phone" button where Ferry can start it: tap File transfer for the fast lane (with size and the 35 s fallback), re-plug the cable when the port dropped its data, turn on the phone's control service, allow All files access. The window scrolls instead of growing past the screen. A phone app update no longer shows as "Sent 1 file".
- 2026-12-08 22:36 **No window at login or in tests:** Ferry greeted every launch with its window, so each test restart put it on the owner's screen. Now it opens only for a launch the person makes (not as a login item), and test launches set FERRY_QUIET=1.
- 2026-12-08 22:50 Phone 0.4.63 reports at each session whether Android still asks for "restricted settings" (realme: allowed). The phone app update ends the notch island and hub progress like any send (one update left the island stuck on screen), without a Recent line. The "re-plug the cable" note survives a Mac app restart.
- 2026-12-08 23:05 **Cable cut mid-send (3.11):** a cable session that hears no hello within 1.5 s clears the phone's stuck old session at once, instead of waiting out the 10 s handshake timeout. **Wi-Fi share:** phone 0.4.64 taps Save only in the system screen that handles "add Wi-Fi network" (com.android.settings or whatever app the phone resolves for that action), never in another app.
- 2026-12-08 23:15 "Last seen on the cable" is saved when it is a minute newer than the *saved* time (it compared with the last tick, so it stopped saving). Phone 0.4.65: the Wi-Fi Save tap logs the app it skips; the Mac logs how much of the cable-clearing burst went out.
- 2026-12-08 23:35 **Cable drop, phone side:** the Mac tells the phone over Wi-Fi (its wake packet, five tries in 10 s) when it loses a cable session; the phone ends a cable session that has been silent for 3 s on such a wake. Chosen over a shorter phone silence timer, which would also end idle but healthy cable sessions (the Mac pings every 10 s). **Phone logs** made while no link is up are kept (20 lines) and sent at the next session.
- 2026-12-09: Hotspot: one button joins and, while on the hotspot, leaves it (phone turns the hotspot off through the control service, same Settings path as turning it on, so every brand). macOS hides Wi-Fi names, so "on the hotspot" = the router Ferry saw right after joining, or the router is the phone.
- 2026-12-09: The saved hotspot password is read off the main thread: macOS can ask for the Mac password first, and Ferry froze behind that prompt.
- 2026-12-09: Lock When Phone Leaves tells the person when Bluetooth isn't usable (off or not allowed), 10 s after it's turned on, with where to fix it.
- 2026-12-09: Phone message show_app opens Ferry's main screen from the Mac (used by tests; universal, via the overlay background-start path).
- 2026-12-09: The Wi-Fi share result is kept for 60 s on the phone and resent at the next session: saving a network makes Android re-check Wi-Fi and drop the link for ~15 s.
- 2026-12-09: Phone message open_settings opens a system Settings screen (android.settings.* actions only), used by tests to undo what they changed.
- 2026-12-09: Settings switches (hotspot, USB tethering) are found by trying every row whose title matches, not only the first: page headers repeat the name and have no switch.
- 2026-12-09: Instant-Hotspot style: the phone reads its hotspot's name and password from the Settings page it already opened to flip the switch, and sends them over the encrypted link; the Mac never asks. Hidden (dotted) passwords are not sent; then the Mac asks once.
- 2026-12-09: The Mac joins the hotspot with CoreWLAN in Ferry's own process once Location is allowed: macOS hides new Wi-Fi names from apps (and their networksetup) without it. A failed join turns Wi-Fi off and on so macOS returns to its usual network.
- 2026-12-09 Fewer permissions (owner: "cut down permissions while keeping every feature"). Phone setup now asks only what the basics need (notifications, background, maker auto-start); control, overlay, SMS, calls, Bluetooth and camera sit under "Optional, asked when you use them", and a feature used from the Mac that lacks one asks on the phone right then with one line of why (texts, calls, walk-away lock; camera, screen, photos and messages already did). Mac already asks each permission only on first use (Location at hotspot, Bluetooth at walk-away lock, Accessibility at Universal Control). "Share Wi-Fi" left the main screen (only feature that needs the admin password; still in the menu).
- 2026-12-09 Verified ask-on-use (0.4.78): owner set Ferry's Camera permission to Don't allow; "Camera" from the Mac → the phone showed Android's "Allow Ferry to take pictures and record video?" at once. Earlier, with Camera allowed and the phone's camera privacy switch on, the Mac reported "blocked by the phone's privacy switch". SMS ask path not exercised: Android still reports SEND_SMS granted on this realme.
- 2026-12-09 Trust rule (owner): a normal user only plugs the cable, shares a Wi-Fi and picks the USB mode; every extra settings trip costs trust. Modify, don't rebuild. Done (0.4.79): phone setup = notification access only (Android allows no other way); the battery exemption is Android's one-tap pop-up asked once after pairing; auto-start, phone control, overlay and the rest moved to "Extras (not needed)". Phone Screen without control no longer opens Accessibility: it goes to Android's one-tap share prompt and the Mac says "View only". Ferry no longer flips its own "Modify system settings" switch to dim the screen. Mac: "Wi-Fi Control" (adb) tile and the "Needs you" nags for phone control and all-files access removed; those stay in the menu / are asked when used. Still a settings trip: Phone Files over Wi-Fi (All files access) and Universal Control (Mac Accessibility), both asked only when used.
- 2026-12-09 Every feature reachable from both screens (owner): phone gets "Open on your Mac" tiles (Webcam, Messages, Photos, Phone files) that open that window on the Mac (new mac_open message); Mac hub gets a "Phone's Page" tile (Handoff), which says what to do when nothing is open. Mirror box came back only because phone control was off (owner's W19 test): with it off, Android always shows its share box. Owner decision: phone control (Accessibility) is the one permission Ferry asks for; with it, Ferry handles the rest itself.
- 2026-12-09 One switch (owner): phone control is setup's first and main step again (2e43772's demotion undone: share-box auto-press, dimming, Mac "Needs you" item). With it on, Ferry answers its own Android permission prompts ("While using the app"/"Allow", only prompts naming Ferry, never the camera privacy switch or security settings) and its battery prompt. Mac: no self-granting is possible (SIP-protected TCC; tccutil only resets; PPPC needs MDM), so Local Network + Notifications at launch, the rest on first use; owner agreed.
- 2026-12-09 Mirror asked while the phone was locked: Android's share box sat under the lock screen and timed out. Now Ferry waits while locked and asks the moment the phone is unlocked, when the control service presses Start (0.4.83).
- 2026-12-09 Contacts (owner): the phone's contacts are read live when the Mac's Contacts window opens and dropped when it closes (nothing stored either side); search by name or digits, Call (phone dials over its SIM) or Text (Messages opens to that number; existing thread if any). Replaces the "Call" number box on the Mac hub; a typed number still works. Phone gets a Contacts tile that opens it on the Mac. Verified 0.4.84/85: 463 contacts in ~1 s from the Mac tile and from the phone tile (counts only checked; no names viewed). Real call/text still need a number the owner agrees to.
- 2026-12-09: Opening Ferry again (Dock, Finder, Spotlight) shows the main screen, not the file browser; the file browser opens only from Phone Files. The owner opened Ferry and only saw storage files.
- 2026-12-09: Call voice on the Mac tested for real over Bluetooth hands-free: dial, answered state and hang-up work from the Mac, but macOS refuses the voice channel to apps ("unsupported"). Calls from the Mac stay a remote for the phone's call; the probe stays as a test hook only (no Bluetooth use at launch).
- 2026-12-09: Product rule from the owner: Ferry is a translator. It speaks the open languages macOS accepts from any device (USB file transfer, USB tethering, USB webcam, Bluetooth, Quick Share) or its own link, and never imitates an iPhone or uses Apple Account keys. Audit: nothing in Ferry fakes Apple identity; doors and asks per feature are in FEATURES-ON-SCREEN.md.
- 2026-12-09: Recent on the main screen keeps one row per event (a repeat moves to the top), so phone-app updates no longer fill it.
- 2026-12-09: USB webcam mode (Android's standard UVC door) is not offered on the realme RMX3853: its USB choice lists only Charging only, File transfer, Photo transfer, USB tethering and MIDI (owner checked). The maker decides; nothing an app can switch on. Not built; to be checked on the Nothing phone.
- 2026-12-09: Camera add-on (Apple's Camera Extension, a system extension) chosen by the owner, then found blocked on this Mac: macOS installs system extensions only when they are signed with an Apple Developer Program Team ID (Developer ID + notarization, plus the system-extension entitlement's provisioning profile). This Mac has no code-signing identity from Apple (Ferry is self-signed) and SIP is on, as it should stay. The old DAL plug-in route is gone on current macOS. Needs the owner's Apple Developer account ($99/year), which real users' Gatekeeper also needs for Ferry itself.
- 2026-12-09: Ferry needs no Developer options. Removed the adb/scrcpy code (Control Phone over Wi-Fi menu item, the hidden scrcpy mirror path, the hub chip, the bundled scrcpy server). Phone Screen runs on the phone's own screen share (Ferry presses Start) plus the one Ferry switch; verified after removal.
- 2026-12-09: The owner has no Apple Developer account and won't buy one (open source, no budget). The private macOS calls (lock now, hide pointer) stay, as the owner accepted.
- 2026-12-09: Camera stripped entirely (owner). Ferry's own camera worked, but Zoom/Meet need a camera extension that needs a paid Apple account, and the OBS route costs every user a ~500 MB app. Removed: Mac Camera window, tile, menu item, hooks; phone CameraService/CameraActivity, Webcam tile, camera permission (CAMERA, FOREGROUND_SERVICE_CAMERA). Phone app 0.4.86 is 113 KB; Mac app 2.4 MB.
- 2026-12-09: Final pass: every tile must show the person that it worked. Ring and Clipboard now report the phone's answer on the hub; Ring is a toggle (second click stops).
- 2026-12-09: The phone's "This screen" tile asks the Mac to open Phone Screen (like Messages/Photos do) instead of starting a capture the Mac had no window for.
- 2026-12-09: The hub uses the normal macOS title bar over its scroll view, so scrolled tiles never overlap the title.
- 2026-12-09: The owner's trackpad felt laggy: Ferry's "push past the right edge to use the phone" fired by accident (5 times in 30 s at 11:51, once during a call), freezing and hiding the Mac pointer, once for 2 s when the phone was slow. Trackpad hardware and logs were clean. Turned the feature off on this Mac (owner's OK). Now it starts only on a deliberate push (held against the edge 0.3 s and 160 points, was 40 points), never during a phone call, and the Mac pointer is taken only after the phone answers (it no longer freezes while waiting). Not yet retested with the phone; stays off until then.
- 2026-12-09: Black areas in Phone Screen (Quick Share, and any app that marks its screens secure, such as banking apps) are Android's protection: screen capture gets black for those windows. Ferry can't and won't get around it. Verified 12:40: the phone's own gesture bar showed over the black, and the black cleared seconds after Quick Share closed.
- 2026-12-09: Phone 0.4.93 tells each new session about a call that's already going (a Mac restarted mid-call didn't know, so the right-edge guard couldn't see the call).
- 2026-12-09: Right-edge handoff retested with the phone (owner's OK) and switched back on: a quick flick at the edge does nothing, a deliberate push hands over once the phone answers.
- 2026-12-09: Owner tested everything on the cable (12:45–12:55): all worked except Wired Internet; Phone Screen felt laggier than before; the right-edge handoff showed nothing. Causes and fixes:
  - Wired Internet: Ferry's on/off setting was stuck off (a click on the Mac tile while it said "connecting…" turned it off, and off was remembered for good), so the phone's sharing was ignored. Now a new offer from the phone (USB tethering switched on, or plugged in with it on) turns it back on, and a click while connecting does nothing. Verified 12:57: default route via utun4, HTTPS 200 in 0.39 s.
  - Right-edge handoff: after a handoff ended right after a move, a "pending" flag stayed set and the Mac never sent the pointer to the phone again until Ferry restarted. Fixed; also the pointer now enters 8% into the phone, going back needs a real push (160 phone px, not in the first 0.8 s; it was 60 px, so a wobble ended it), and the phone shows a one-line hint at most every 10 minutes (phone 0.4.94). Verified: two handoffs in a row, the phone reported "pointer: shown" both times.
- 2026-12-09: Clicks from the Mac felt slow (owner). Cause: each gesture segment replayed the time the finger had already been held, so a click arrived late by its own length and a slow click became a long-press; drags paid the same per step. Now a still finger lifts at once and moving segments last 8–24 ms (40 for the last). The drawn pointer now looks like Android's (white, dark edge). Phone 0.4.95; not yet measured (phone locked). A real Android pointer needs a mouse the phone sees as hardware: possible over the cable with AOA HID, not over Wi-Fi; awaiting the owner's choice.
- 2026-12-09: Android's own pointer for the right-edge handoff (owner: "Yes, build it"). On the cable Ferry plugs a USB mouse into the phone through AOA 2 HID for the length of the handoff (fresh HID id each time, unplugged when it ends): Android draws its pointer, and clicks, drags, right click and the wheel are real mouse input, not gestures. Ferry pushes the pointer to the left edge and a little way in at the start, and keeps its own estimate for the way back. Over Wi-Fi, or if the phone refuses the mouse, the drawn pointer and gestures stay. Verified 13:15: the realme accepted the mouse while USB tethering (Wired Internet) used the cable, Wired Internet kept working. Feel not yet judged by the owner.
- 2026-12-09: Owner's verdict on the USB-mouse handoff: "way better". Three asks, and what was done (phone 0.4.96):
  - Scrolling on the phone didn't work. 508 scroll events reached Ferry; a 6-notch wheel test on Ferry's own screen moved nothing (pointer height unknown, cause not found). The phone now tells the Mac when something scrolled; if two scrolls move nothing, Ferry scrolls by dragging instead (started well inside the screen), for the rest of the run.
  - More seamless crossing. Ferry now gets ready while you push (asks the phone at 40 points; plugs in the USB mouse in the background at 90 points, only with a phone on the cable; the 0.3 s Android needs used to freeze the crossing; a slow mouse never holds up the drawn pointer). Push 130 points / 0.25 s (was 160 / 0.3). On the cable, a 2-pixel strip at the phone's left edge feels Android's pointer: Ferry puts the pointer at the same height the Mac's left from, and brings it back at the phone's height after a short push past the edge (45 points), instead of guessing where Android's accelerated pointer is.
  - Over Wi-Fi. Android only draws its own pointer for a USB or Bluetooth mouse; Wi-Fi can't carry a mouse Android recognizes. So Wi-Fi keeps the drawn pointer, entering right at the edge, with the faster gesture clicks. Correction (same day): some Mac apps (BlueKiwi, KeyPad) do act as a Bluetooth keyboard and mouse to phones, so Android's real pointer without the cable may be possible over Bluetooth, after a one-time pairing. Unbuilt and unproven on current macOS; offered to the owner.
  - Phone 0.4.97. Not yet tested on the phone (owner was using it).
- 2026-12-09 13:57: Wi-Fi handoff checked on the phone (0.4.97): crossing, drag-scrolling (300 points moved Ferry's list about a third of the screen) and the short push back all work. Cable part waits for the cable (dropped data at 13:56).
- 2026-12-09 14:02–14:13: Cable handoff checked on the phone: the edge sensor feels Android's pointer, the wheel scrolls (the earlier no-scroll was the pointer resting on something unscrollable), the short push back works. Height matching: Android accelerates fast mouse moves unpredictably (2–12×), so Ferry now parks the pointer in the top-left corner and moves it down at an even pace it can learn. Not yet tested (owner using it). A black Phone Screen with only the gesture bar is the owner's notification panel open (owner): wait, don't send input.
- 2026-12-09 14:29: Height matching on the cable settled: push to the edge, wait for the edge sensor, one even-paced move with Android's speed-up learned and remembered; lands within 1–2% in one step, pointer handed back in about 0.4–0.6 s. Mistake: I reinstalled Ferry at 14:29:44 while the owner had crossed over (14:29:19), which pulled the pointer back mid-use; now I check the handoff is off and quiet for a minute before any reinstall.
- 2026-12-09 14:31: Measured the final crossing on the cable: lands within 1–4% of the Mac's height in one move, pointer back in the user's hand in 0.37–0.55 s (six heights, owner's OK, Ferry's own screen).
- 2026-12-09 evening: Owner: no UI work now (a separate UI session later); every feature must work as it should. Owner checked Photos, Messages (works, poor UI), Files; turned Developer options off; Lock-when-away later.
- 2026-12-09 evening: The phone's control service was found off since 14:53 with its switch still on; the phone app had not ended then (its next end was a force-stop "by user request" at 17:48, which also left the switch on). Android starts such a service again only after a reinstall or a toggle, so the Mac now reinstalls the same phone app once per launch when the phone says "switched on, not running" (checked again after 20 s). The phone reports Android's own record of why its app last ended, plus Ferry's crash stack, so the next stop is explained. Phone app updates now wait for a call to end (one was sent during the owner's call at 15:06Z; harmless, but not again).
- 2026-12-09 evening: Bluetooth: Ferry needs no classic pairing with the Mac (presence is its own BLE beacon, Contacts goes over the link). Contact sharing can stay off; forgetting the Mac on the phone is fine.
- 2026-12-09 20:55: File re-sends after a link change now count only real drops against their 3 tries; the Mac's own move from Wi-Fi back to the cable is free (at most 6 such moves). Before, one cable drop and the move back used two of the three tries, the likely cause of the one "gave up after 3 tries" (3.11b). Mac only; cut loops 8/8 sends, 8/8 reads and 4/4 on the fix arrived identical.
- 2026-12-09 21:50: Cable link: the Mac pings every second on the cable and the phone ends a cable session silent for 3 s, so Wi-Fi takes over in 3–4 s after the port drops (3.12). On the cable the Mac skips leftover bytes before the phone's hello instead of waiting out a 10 s timeout (3.13). Ferry's own re-plug is no longer read as the person picking File transfer (3.20). Files shared from the phone are sent again after a link change (3.22, phone 0.4.106). Owner's earlier rule kept: no push yet.
- 2026-12-09 22:40: Files from the phone now arrive in Downloads as a hidden part file and take their real name only when complete, like a browser download. A quit or crash of Ferry mid-way can no longer leave a half file that looks complete (3.23). Mac only.
