# Every feature, and where a person reaches it (owner's rule: all of it on both main screens)

| Feature | Mac (Ferry window) | Phone (Ferry app) |
|---|---|---|
| See and control the phone screen | Phone Screen tile | This screen tile |
| Notifications with reply | automatic (listed under Automatic) | automatic (listed) |
| Clipboard both ways | Clipboard tile + automatic | Clipboard tile + automatic |
| Send files | Files tile | Files tile |
| Browse phone files | Phone Files tile | Phone files tile (opens on the Mac) |
| Messages (read, send) | Messages tile | Messages tile (opens on the Mac) |
| Recent photos | Photos tile | Photos tile (opens on the Mac) |
| Calls: see, answer, dial | Contacts tile (Call; or type a number) + incoming automatic | Contacts tile (opens on the Mac) |
| Ring / find the phone | Ring tile | listed |
| Hotspot (one click, nothing typed) | Hotspot tile (click again to leave) | Hotspot tile |
| Wired internet | Wired Internet tile | Wired internet tile |
| Quick Share | Quick Share tile + Receive switch | Quick Share tile |
| Handoff (phone's open page) | Phone's Page tile | automatic |
| Universal Control | switch "Use the phone past the right edge" | automatic once the one switch is on |
| Lock the Mac when the phone leaves | switch | listed |
| Do Not Disturb sync | switch | automatic |
| Battery and status | status line | — |
| Pair | Pair a Phone tile | Pair a Mac tile |
| Share this Mac's Wi-Fi (needs the Mac's admin password) | menu only (owner's trust rule) | — |
| Contacts (live, nothing kept): search, Call, Text | Contacts tile | Contacts tile (opens on the Mac) |

Permissions (owner's decision, 2026-12-09): the phone asks for one switch, Accessibility → "Ferry: use from Mac"; with it Ferry
answers its own prompts. Notification access is Android's own separate switch. The Mac asks Local Network and Notifications at
first launch; Bluetooth, Location and Accessibility only when the feature that needs them is first used. macOS lets no app
grant itself permissions (System Integrity Protection), so that is the floor.

## Which door each feature uses (owner's rule, 2026-12-09: translate into languages macOS speaks to everyone; never pretend to be an iPhone)

Nothing in Ferry imitates an Apple device or uses Apple Account keys. Each feature either goes through Ferry's own link
(Ferry speaks on both ends) or through a standard door macOS opens to any device.

| Feature | Door | Mac asks for |
|---|---|---|
| Phone screen, control | Ferry link; the phone's own screen-share (you press Start, or turn on "Start screen sharing without asking" in the phone app) | nothing |
| Notifications with reply | Ferry link → macOS notifications | Notifications (first launch) |
| Clipboard, Handoff page, Do Not Disturb, Ring, battery | Ferry link | nothing |
| Send files, Photos, Messages, Contacts | Ferry link (cable or Wi-Fi) | nothing |
| Phone Files over the cable | standard USB file transfer (MTP) | nothing |
| Calls: dial, answer, hang up | Ferry link; the phone's SIM. Voice stays on the phone: macOS gives call voice only to iPhones (tested over Bluetooth hands-free 2026-12-09) | nothing |
| Hotspot | the phone's normal hotspot; the Mac joins it like any network | Location (macOS shows network names only with it), first use |
| Quick Share | Google's open Quick Share protocol | Local Network (first launch) |
| Universal Control | Ferry link; Ferry reads the pointer at the screen edge | Accessibility, first use |
| Lock when the phone leaves | Bluetooth LE distance | Bluetooth, first use |
| Wired Internet | the phone's standard USB tethering + Ferry's network helper | the Mac password, once |
| Share this Mac's Wi-Fi (menu only) | reads the Wi-Fi password from the keychain | the Mac password, each time |
| Open the browser's page on the phone (Handoff Mac→phone, 12-11) | More: Open <browser> Page on Phone + menu | automatic (listed) |
| Far apart through a relay (12-11) | More: Far-Apart Relay… + menu | automatic once the Mac sets it |
| Log for a bug report, personal fields removed (12-11) | More: Save Log for a Bug Report… + menu | Share a log for a bug report button |
| Pause control while paying (D10, 12-11) | status line says paused | automatic; Extras: control switch |
| Open Ferry at login (D9, 12-11) | More: Open Ferry at Login switch + menu | (Mac only) |

Soft spots, told to the owner: two private macOS calls (lock the screen now; hide the pointer while it is on the phone) can
change with a macOS update; both fall back safely (display sleep; pointer stays visible). Wired Internet and Wi-Fi sharing
need the Mac password, which the trust rule counts as a cost. Ferry needs no Developer options on the phone: the adb/scrcpy
paths were removed 2026-12-09 (owner: users never turn Developer options on).

Removed 2026-12-09 (owner): the phone camera on the Mac (webcam). Not in Ferry on either side; no camera permission on the phone.

## Ferry 2.2.0 modular additions (lazy, opt-in, RAM-capped)

| Feature | Module(s) | Honest availability / wall note |
|---|---|---|
| Per-app floating windows | `AppStream.swift`, `AppLauncherWindow.swift`, `AppMirrorWindow.swift`, `AppCatalog.java`, `AppWindowService.java` | Up to 2 concurrent `VirtualDisplay` windows; OEMs blocking secondary displays fall back cleanly to Phone Screen |
| Multi-device simultaneous hub | `DeviceRoles.swift` | Phone + tablet coexist concurrently with split roles (max 4 peers) |
| Android Tablet Sidecar (off by default) | `SidecarDisplay.swift`, `SidecarActivity.java` | Uses private macOS `CGVirtualDisplay` lookup; reports unavailable honestly if absent |
| Audio Bridge + Call Auto-Pause | `CallMediaPause.swift`, `AudioBridgeProto.swift`, `AudioBridgeMac.swift`, `AudioBridge.java` | IMA-ADPCM 4:1 codec (no external libs); Wireless Mic detects BlackHole/loopback automatically; native mic plugin needs paid Team ID |
| Folder Sync (opt-in) | `FolderSync.swift`, `FolderSync.java` | Streaming 64 KB chunks, concurrency 1, atomic temp+rename, paused on cellular/relay by default |
| Guest Wi-Fi QR | `QrCode.swift`, `QrMatrix.java`, `WifiShare.swift` | Pure Swift/Java V1–4 QR matrix + macOS `CIQRCodeGenerator` |
| Continuity Sketch | `SketchActivity.java` | Pure Canvas pen/highlighter/undo/clear, single recycled bitmap |
| Cross-Device Quick Search | `QuickSearchWindow.swift` | Zero background indexing RAM; queries lazily when opened |
| Notification rules | `NotifRules.swift` | Per-app mute, allowlist, and Focus priority |
| RCS button in Messages | `MessagesWindow.swift` | Opens Google Messages Web honestly (Android keeps RCS private) |
| Material 3 Expressive + 5 locales | `M3Theme.java`, `values-{hi,es,fr,de}/strings.xml`, `OemDoctor.java` | Pure Java dynamic color + 5-step onboarding checklist (no Compose/Kotlin/AndroidX) |
