# Ferry: Android File Transfer for Apple Silicon Macs

**Move files between your Android phone and your Mac, and use the phone from the Mac: notifications, messages, calls, clipboard, its screen and more. Free, open source, about 2.5 MB, native to Apple silicon.**

[![CI](https://github.com/InsaneCoder-69/ferry/actions/workflows/ci.yml/badge.svg)](https://github.com/InsaneCoder-69/ferry/actions/workflows/ci.yml)
[![Latest release](https://img.shields.io/github/v/release/InsaneCoder-69/ferry)](https://github.com/InsaneCoder-69/ferry/releases/latest)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

![Ferry showing an Android phone's folders like a Finder window](docs/browser.png)

Google's [Android File Transfer](https://www.android.com/filetransfer/) is Intel-only, no longer maintained, and runs on Apple silicon only through Rosetta 2, which Apple is phasing out. The usual replacements are either paid or heavy apps that bundle a whole web browser to show a file list. Ferry does the one job, properly:

| | Ferry |
|---|---|
| Price | Free, MIT licensed, no account, no ads, no telemetry |
| Download | about 1 MB (the app is about 2.5 MB installed; the phone app is about 115 KB) |
| Memory | about 28 MB open, 28–38 MB while copying, even for multi-GB files |
| Speed | as fast as the cable: ~40–44 MB/s on a USB 2.0 phone (1 GB in ~25 s) |
| Runs on | Apple silicon Macs (M1 and later), macOS 13 Ventura or later |
| Needs | nothing else for file transfer: no drivers, no kernel extensions, no admin password, no Rosetta |

It works with any Android phone that offers **File transfer** (MTP) over USB: Samsung, Pixel, OnePlus, Xiaomi, realme, Oppo, Vivo, Motorola, Nothing and the rest.

## Ferry link: your Android phone, built into your Mac

Pair once, and the phone and the Mac work together over Wi-Fi, and over the USB cable when it's plugged in (the cable is faster and keeps working without Wi-Fi). Open Ferry on either device: every feature is one tap or click on its main screen. On the Mac, Ferry is also in the menu bar (⌃⌥F).

| Feature | How |
|---|---|
| Notifications | Phone notifications show on the Mac; reply and dismiss from the banner. Do Not Disturb follows the Mac |
| Clipboard | Copy on one, paste on the other; or send it with one tap |
| Files | Both ways: the Files tile, drop files on the menu-bar icon, Finder → Services → Send to Phone, or the phone's share sheet. Over the cable, big files use the faster USB file-transfer lane when the phone allows it |
| Phone files | Browse, open, copy and delete the phone's files from a Mac window, over the cable or Wi-Fi |
| Photos | The phone's newest photos in a Mac window; drag them out |
| Messages | Read and send the phone's text messages from the Mac; one-time codes appear with a Copy button |
| Contacts and calls | Search the phone's contacts and call or text them from the Mac; incoming-call banner with Answer / Decline |
| Phone screen | See the phone on the Mac and control it with mouse and keyboard, over the cable or Wi-Fi |
| Pointer past the right edge | Push the Mac's pointer past the right edge of the screen and it carries on onto the phone; push back to return. Over the cable the phone shows Android's own pointer at the same height, with real clicks, drags and the scroll wheel; over Wi-Fi Ferry draws the pointer |
| Quick Share | Any Android phone can send files, text and links to the Mac from its Quick Share sheet; the Mac can send to phones in Quick Share receive mode |
| Hotspot | One click: the phone turns its hotspot on and the Mac joins it, nothing typed |
| Wired Internet | Turn on USB tethering on the phone and the Mac uses the phone's internet over the cable (asks the Mac password once) |
| Phone's page | Open on the Mac the web page the phone has open |
| Ring and battery | Find your phone; its battery level is in the menu |
| Walk-away lock | The Mac locks when the phone leaves (Bluetooth distance, or the link dropping) |

Ferry never pretends to be an iPhone and uses no Apple account: each feature goes through Ferry's own link or a standard door macOS opens to any device. The phone needs no Developer options.

**Install (no App Store, no Google Play):** download from [the release page](https://github.com/InsaneCoder-69/ferry/releases/tag/link-preview-1).
- **Android:** open `Ferry.apk` on the phone and allow installing from your browser. Android 13 or newer.
- **Mac:** unzip `Ferry-mac.zip`, move Ferry to Applications, then open it. The first time, macOS says it can't check the app: go to System Settings → Privacy & Security → Open Anyway. (Ferry isn't notarized; it's signed with a stable self-signed certificate so your permission choices survive updates.)

**Pair:** on the Mac, Open Ferry → Pair a Phone. On the phone, open Ferry, tap your Mac and type the 6-digit code.

**Permissions:** the phone asks for one switch, Accessibility → "Ferry: use from Mac" (plus Android's own notification access, if you want notifications); with it Ferry answers its own prompts. The Mac asks for Local Network and Notifications when it first opens, and for Bluetooth, Location or Accessibility only when you first use a feature that needs them.

**For the cable:** plug the phone in and leave its USB mode as it is (Ferry switches it), or pick USB tethering for Wired Internet. If macOS asks whether to allow the accessory, allow it.

**What it can't do (platform limits):** call audio stays on the phone (macOS gives call audio only to iPhones); Quick Share to a phone needs that phone's Quick Share screen open; Android's own pointer needs the cable (over Wi-Fi Ferry draws one).

### Privacy

- **What never leaves your two devices.** Notifications, messages, contacts, calls, clipboard, files, photos and the phone's screen travel only between your phone and your Mac. They go over the cable, your Wi-Fi, Bluetooth or the phone's own private network. Everything is encrypted end to end with keys made when you pair (see [docs/LINK-PROTOCOL.md](docs/LINK-PROTOCOL.md)). Today the two device names are still visible on your Wi-Fi while the devices connect; that fix is listed in [docs/SECURITY.md](docs/SECURITY.md).
- **No telemetry, no account, no servers.** Ferry sends nothing to us or anyone else: no analytics, no crash reports and no ads.
- **Bug reports are yours to send.** "Save Log for a Bug Report…" (Mac) and "Share a log for a bug report" (phone) only run when you start them. The log they produce has names, addresses, phone numbers, Wi-Fi names and app names removed. You choose where it goes.
- **Far apart (coming, not in this build).** When your phone and Mac aren't near each other, they will be able to reach each other through a small relay, and the Mac will be able to wake a sleeping phone through Firebase Cloud Messaging. Neither can read what you send.
  - **The relay sees:** a random room id, message sizes, timing and both IP addresses. It holds a message for at most 60 seconds. The code is in [relay/](relay/), so you can run your own.
  - **Firebase sees:** the phone's push token and a wake with no content.
- **Who can get in.** The security review and its open findings are in [docs/SECURITY.md](docs/SECURITY.md).

### Supported devices

| | Supported | Tested on |
|---|---|---|
| Phone | Android 13 or newer (any maker) | realme GT 6T (RMX3853, Android 16) and Nothing CMF Phone 1 (A015, Android 16); Android 13, 14 and 16 emulators |
| Mac | macOS 13 Ventura or newer, Apple silicon | a MacBook Air with Apple silicon, macOS 27.2 (27.2.1) |

Other makers and real Android 13–15 phones aren't tested yet; [compatibility reports](https://github.com/InsaneCoder-69/ferry/issues) are welcome.

Known walls (Android or macOS doesn't allow it, so Ferry does something else):
- No direct Wi-Fi while both stay on their home network (Apple's AWDL): an Android app can't send raw Wi-Fi frames. Ferry uses the same Wi-Fi, Bluetooth LE for small things, the phone's own private network for big jobs, and its relay when apart.
- Universal Control, Sidecar and Handoff need the same Apple Account, so Ferry builds its own versions over its link.
- The phone's camera can't be offered to other Mac apps (that needs a paid Apple developer team).
- Call audio stays on the phone.
- A locked phone's screen can't be mirrored. You type its PIN on the Mac instead.
- The phone's clipboard reaches the Mac only when you send it: by the tile, the share sheet or the notification action.
- Ferry can't unlock the Mac. It locks it when the phone leaves.
- On Android 15+, one-time codes in other apps' notifications are hidden. They still show for SMS once you allow Messages.
- On Android 13+, the control switch needs "Allow restricted settings" in App info first, because Ferry is installed from a file.
- Play Protect may warn about an app installed from a file, at install and on updates. Tap "Install anyway"; Ferry only talks to your own Mac.
- UPI and banking apps refuse to pay while any app's control (Accessibility) switch is on. Ferry turns its own switch off when one opens, and a notification brings it back with one tap afterwards (Android lets an app turn it off, never on).

## Install

**Easiest: one line in Terminal** (downloads the latest release, puts it in Applications and opens it):

```bash
curl -fsSL https://raw.githubusercontent.com/InsaneCoder-69/ferry/main/install.sh | bash
```

**Or download it yourself:**

1. Download **Ferry.zip** from the [latest release](https://github.com/InsaneCoder-69/ferry/releases/latest) and double-click it.
2. Drag **Ferry** into your **Applications** folder.
3. Open it. The first time, macOS says it can't verify the developer: click **Done**, then open **System Settings → Privacy & Security**, scroll down and click **Open Anyway** next to Ferry. You only do this once.

Why the warning: Apple only skips it for apps notarized under a paid Apple Developer account. Ferry is a free project, so it's signed but not notarized. The full source is right here; if you'd rather not trust a download, [build it yourself](#build-from-source) in a minute.

## Use

1. Plug your phone into the Mac with a USB cable and **unlock** the phone.
2. On the phone, tap the **USB** notification ("Charging this device via USB") and choose **File transfer** (sometimes "File transfer / Android Auto" or "Transfer files").
3. Open Ferry. Your phone's storage appears like a Finder window.

Then:

- **Copy to the phone:** drag files or folders from Finder into Ferry (onto a folder row to put them inside it), or use **Copy to Phone…** (⌘O).
- **Copy to the Mac:** drag files out of Ferry into Finder, or **Download to Downloads** (⌥⌘D) / **Download To…** (⇧⌘D).
- **Organise:** **New Folder** (⇧⌘N), rename by clicking a name, **Delete** (it asks first).
- **Watch a copy from anywhere:** switch to another app and a live progress island grows out of the MacBook notch (a small pill at the top of the screen on Macs without one). Point at it to see the file, speed, time left and a Stop button.

![A copy in progress, with speed and time left](docs/transferring.png)

<p align="center"><img src="docs/island-open.png" width="560" alt="The notch island, open, during a copy"></p>

## If it doesn't see your phone

- **Unlock the phone.** Android hides your files while it's locked; Ferry says so and opens it as soon as you unlock.
- **Choose File transfer** in the phone's USB notification. "Charging only", "PTP" or "MIDI" won't show your files.
- **Quit Photos, Image Capture and Preview** if they're open: macOS's camera service can grab the phone first. Ferry tells you when another app is holding it.
- **Try another cable or port.** Some cables only charge.
- Still stuck? Unplug, plug back in, and choose File transfer again. Then [open an issue](https://github.com/InsaneCoder-69/ferry/issues) with your phone model and Android version.

## Why it's small and fast

Ferry speaks MTP (the protocol Android uses for File transfer) directly through Apple's own USB API, in Swift. There is no bundled browser, no libusb or libmtp, and no background helper. Files stream straight between disk and USB, so memory stays flat whether you copy 1 MB or 50 GB. It's written from the public MTP/PTP specifications and Android's open-source MTP server, and contains no code from Google's app. Every design decision and measurement is in [ARCHITECTURE.md](ARCHITECTURE.md).

Details that matter in practice:

- Copies stop within a second when you press Stop, and a stopped upload never leaves a half-written file on the phone.
- If a name already exists it asks **Replace** or **Skip**, with "Apply to all".
- Quitting mid-copy asks first, then finishes cleanly.
- If the cable comes out, it says what didn't finish, and picks the phone up again by itself when you plug it back in.
- Animations use Core Animation and turn off with **Reduce Motion**.

## Build from source

Needs only the Xcode Command Line Tools (`xcode-select --install`). Full Xcode is not required.

```bash
swift build -c release
.build/release/mtpcli help
```

Run the offline tests, which use a simulated phone, so no device is needed:

```bash
swift run mtpkit-selftest               # engine: 124 checks
swift run ferry-harness                 # app logic (states, queue, conflicts, stop, unplug, quit): 87 checks
swift run ferry-uitest /tmp/ferry-ui    # the real window: drops, drag-out, rename, delete, alerts, Stop, Quit: 37 checks
swift run ferry-uitest /tmp/ferry-ui --drop   # the app's own test run loses the phone mid-upload: reports and quits
swift run ferry-uitest /tmp/ferry-ui --hover  # moves the real pointer onto the notch island and off it, timing open/close
swift run ferry-shots /tmp/ferry-shots  # renders the window in each state to PNG
```

With a phone attached, `ferry-uitest <dir> --real` runs the same UI checks inside a new top-level folder that the app creates and deletes again on quit. It never lists anything else on the phone. `FERRY_TEST_FOLDER=<name>` gives the app itself the same mode, for trying it on a personal phone.

Build the app itself:

```bash
scripts/bundle.sh       # builds the phone app and the Mac app, strips and signs build/Ferry.app
open build/Ferry.app
```

### Command line: `mtpcli`

The same engine, from Terminal (build it as above):

```bash
mtpcli devices                          # connected phones
mtpcli info                             # model, features, storage space
mtpcli ls -l /DCIM/Camera               # list a folder
mtpcli get /DCIM/Camera/IMG_1234.jpg ~/Desktop/
mtpcli --resume get /Movies/big.mp4     # continue an interrupted download
mtpcli put ~/Music/song.flac /Music
mtpcli mkdir /Backups/2026
mtpcli mv /Download/a.pdf b.pdf         # rename
mtpcli mv /Download/b.pdf /Documents    # move into a folder
mtpcli -r rm /Backups/old               # delete a folder and its contents
mtpcli bench 256                        # speed test in a temporary folder, cleaned up afterwards
```

Paths start at the storage root. `@0x2a/name` addresses an object by handle. Use `-s 2` for a second storage (SD card) and `-d 2` for a second phone.

### More detail on phones that won't open

If the phone shows up but doesn't answer (seen on a realme phone after it had sat locked for a while), wake and unlock it. If that doesn't help, unplug it, plug it back in and choose File transfer. `mtpcli status` asks the phone for its USB-level status without opening a session or touching files; `mtpcli reset` also sends PTP Device Reset.

macOS's Image Capture service (`ptpcamerad`) claims phones when Photos, Image Capture or Preview look for cameras, and it doesn't hand them over. Quit those apps and run the command again. MTPKit deliberately does **not** force the phone away by resetting its USB configuration: that stops Android's MTP server (verified, see ARCHITECTURE.md §10).

### Source layout

| Path | What |
|---|---|
| `Sources/MTPKit/` | Engine: containers, datasets, USB transport, session, transfers |
| `Sources/mtpcli/` | Command-line tool |
| `Sources/FerryCore/` | App logic without views: device states, hot-plug, transfer queue, conflicts, confinement |
| `Sources/FerryUI/`, `Sources/Ferry/` | The AppKit app |
| `Sources/FerryLink/`, `Sources/LinkCore/` | Ferry link on the Mac: pairing, the encrypted link over Wi-Fi and USB (Android Open Accessory), the main screen and every phone feature |
| `Sources/ferry-netd/` | Wired Internet's small network helper (installed once with the Mac password) |
| `android/` | The phone app (plain Java, no Gradle): `android/build.sh` builds `Ferry.apk` |
| `Sources/FakePhone/` | A simulated Android MTP responder, for tests only (never linked into the app or CLI) |
| `Sources/mtpkit-selftest/`, `Sources/ferry-harness/`, `Sources/ferry-uitest/`, `Sources/ferry-shots/` | Offline tests and screenshots |
| `scripts/` | `bundle.sh` (builds the phone app too and puts it inside Ferry.app, so the Mac can update the phone), signing and the icon generator |
| `docs/` | The link protocol, the feature table, the decision log and the test plan |
| `probes/` | The feasibility experiments the design was based on |

## Contributing

Bug reports, phone compatibility reports and pull requests are welcome. Please run `swift run mtpkit-selftest` and `swift run ferry-harness` before sending a change; CI runs them on every push.

Ferry only reads the folders you open. Its own tests use a simulated phone, and the real-phone tests work only inside a temporary folder they create and delete.

## License

[MIT](LICENSE). Android is a trademark of Google LLC. Ferry is not affiliated with Google or Apple.
