# Ferry: your Android phone, built into your Mac

**Notifications, messages, calls, clipboard, files, photos, the phone's screen and its internet, on your Mac. Near or far apart. Free, open source, no account, native to Apple silicon.**

The Android–Mac ecosystem: Continuity, AirDrop-style sharing, texts and calls, screen mirroring and a walk-away lock, for any Android phone and any Apple silicon Mac.

[![CI](https://github.com/InsaneCoder-69/ferry/actions/workflows/ci.yml/badge.svg)](https://github.com/InsaneCoder-69/ferry/actions/workflows/ci.yml)
[![Latest release](https://img.shields.io/github/v/release/InsaneCoder-69/ferry)](https://github.com/InsaneCoder-69/ferry/releases/latest)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

![Ferry's window on the Mac, in dark and light: every feature is one click, on Liquid Glass cards](docs/link-window.png)

![The phone app, in dark and light: pairing in three steps, setup steps, and every feature as a card](docs/phone-app.png)

iPhone owners get Continuity: copy on one device, paste on the other; texts and calls on the Mac; AirDrop; the Mac unlocked and locked by the phone nearby. Android owners on a Mac get none of it. Ferry builds that ecosystem for any Android phone, with its own encrypted link between your phone and your Mac, and nothing in between that can read it.

| | Ferry |
|---|---|
| Price | Free, MIT licensed, no account, no ads, no telemetry |
| Size | the Mac app is under 10 MB (stays lean, ~5 MB today); the phone app is under 5 MB (F-Droid build under 2 MB) |
| Runs on | Apple silicon Macs (M1 and later), macOS 13 Ventura or later; Android 13 or later, any maker |
| Links | USB cable, the same Wi-Fi, Bluetooth, the phone's own private Wi-Fi, and far apart over mobile data |
| Needs | no drivers, no kernel extensions, no Developer options on the phone, no Apple or Google account |

## What it does

Pair once. After that the phone and the Mac find each other by themselves, over whatever link is best at the moment, and every feature is one click in Ferry's window (above), its menu-bar icon or ⌃⌥F.

**See and control**

| Feature | How |
|---|---|
| Phone Screen | The phone's screen in a Mac window, driven with the Mac's mouse and keyboard. Over the cable, Wi-Fi, or far apart over mobile data |
| Pointer past the right edge | Push the Mac's pointer off the right edge of the screen and it carries on onto the phone; push back to return |
| Phone Files | Browse, open, copy and delete the phone's files from a Mac window, over the cable or Wi-Fi |
| Photos | The phone's newest photos in a Mac window; drag them out |

**Send**

| Feature | How |
|---|---|
| Files | Both ways: the Files tile, drop files on the menu-bar icon, Finder → Services → Send to Phone, or the phone's share sheet. A transfer cut off by a link change resumes where it stopped |
| Clipboard | Copy on one, paste on the other, text and pictures |
| Quick Share | Any Android phone nearby can send files, text and links to the Mac from its Quick Share sheet; the Mac can send to phones in Quick Share receive mode |
| Messages | Read and send the phone's text messages from the Mac; one-time codes appear with a Copy button |

**Phone**

| Feature | How |
|---|---|
| Notifications | The phone's notifications as Mac banners; reply and dismiss from the banner. Do Not Disturb follows both ways |
| Calls and contacts | Incoming-call banner with Answer and Decline; search the phone's contacts and call or text them from the Mac |
| Ring | Find your phone from the Mac, or your Mac from the phone (works over Bluetooth too, with no shared Wi-Fi) |
| Media | What plays on the phone shows in the Mac's Now Playing, and the Mac's media keys and headset buttons control it; the phone can play, pause and skip on the Mac |
| Battery | The phone's battery on the Mac, and the Mac's battery on the phone, with one low-battery alert |
| Phone's page | Open on the Mac the web page the phone has open |
| Your Devices | See and remove paired phones and Macs; a lost Mac can be forgotten from the phone |

**Internet**

| Feature | How |
|---|---|
| Hotspot | One click: the phone turns its hotspot on and the Mac joins it, nothing typed |
| Wired Internet | The phone's internet over the USB cable. The menu bar shows when the cable is carrying the Mac's internet, with live download and upload speed; the Mac's Wi-Fi stays joined, so a pulled cable falls back to it |

**Automatic**

| Feature | How |
|---|---|
| Walk-away lock | The Mac locks when the phone leaves (Bluetooth distance, or the link dropping). It never locks while a phone is plugged in |
| Far apart | Phone at home, Mac at work: they still reach each other. They try a direct path first, then a small relay; the Mac can wake a sleeping phone |
| Starts by itself | Ferry opens at login and the phone reconnects on its own: about a minute after the Mac powers on, everything works |
| Setup in one list | Both apps list what's left to set up, why, and one button each. Nothing is asked before it's needed |

Built with [Claude Code](https://claude.com/claude-code): most commits carry a Claude co-author line. The Mac app isn't notarized (macOS asks you to "Open Anyway" once) and the phone app comes from a file, so Play Protect may ask to scan it. [Get it](#get-it) says what to expect.

Ferry never pretends to be an iPhone and uses no Apple account: each feature goes through Ferry's own link, or a standard door macOS opens to any device.

**What it can't do (Android or macOS doesn't allow it):** call audio stays on the phone (macOS gives call audio only to iPhones); a locked phone's screen can't be mirrored (type its PIN on the Mac instead); Ferry can lock the Mac but not unlock it; banking and UPI apps refuse to work while any app may control the phone, so Ferry steps aside while one is open.

## Get it

**Mac:** one line in Terminal (details in [Install](#install)):

```bash
curl -fsSL https://raw.githubusercontent.com/InsaneCoder-69/ferry/main/install.sh | bash
```

**Phone:** download **Ferry.apk** from the [latest release](https://github.com/InsaneCoder-69/ferry/releases/latest) and open it on the phone (Android 13 or newer). After that the Mac keeps the phone app up to date by itself. Phones without Google services: take **Ferry-no-google.apk** instead.

Or install it **over the cable from your Mac** (Ferry's menu → More → Install Phone App over Cable…), or with Obtainium. The cable avoids Play Protect's sideloading block in countries where it applies. All three ways: [docs/INSTALL-ANDROID.md](docs/INSTALL-ANDROID.md).

What Android shows when you install an app from a file, so nothing comes as a surprise:

- **"Install unknown apps."** Android asks once to let your browser or Files app install an app. This is Android's normal rule for any app that isn't from a store.
- **Google Play Protect** may ask to scan Ferry, or warn about it, because it isn't from the Play Store and asks for powerful permissions (below). You never need to turn Play Protect off. Each release lists the SHA-256 of every file and of the phone app's signing certificate, so you can check you have the real Ferry.
- **"Restricted setting."** Notification access and Accessibility ("Ferry: use from Mac") are locked for apps installed from a file until you allow them once. Ferry explains this before Android does and walks you through it.

Why those permissions: notification access mirrors notifications to the Mac, Accessibility lets you control the phone from the Mac, and SMS brings texts and one-time codes to the Mac. Everything they touch travels only between your phone and your Mac, encrypted end to end ([Privacy](#privacy)). Ferry is open source, so you can read exactly what it does.

**Pair:** on the Mac, Ferry → Pair a Phone. On the phone, open Ferry, tap your Mac and type the 6-digit code.

## Privacy

- **What never leaves your two devices.** Notifications, messages, contacts, calls, clipboard, files, photos and the phone's screen travel only between your phone and your Mac, encrypted end to end with keys made when you pair ([docs/LINK-PROTOCOL.md](docs/LINK-PROTOCOL.md)). Between up-to-date devices, names travel only inside that encryption; on your Wi-Fi the Mac shows up as `Ferry-` and four random characters.
- **No telemetry, no account.** Ferry sends nothing about you to us or anyone else: no analytics, no crash reports, no ads.
- **Update check.** Once a day the Mac asks GitHub whether a newer Ferry is out (one request to `api.github.com`, which sees your IP address like any web page; nothing about you or your phone is sent), and tells you in a notification. Update quits Ferry and runs the same installer as above. Ferry's menu → More → Check for Updates Automatically turns it off. The phone app needs nothing: the Mac updates it.
- **Far apart.** When your phone and Mac aren't near each other, they meet through a small relay ([relay/](relay/)), on Cloudflare's free plan. The relay sees a random room id, message sizes, timing and both IP addresses, and can't read anything. It holds a message for at most 60 seconds. To wake a sleeping phone, the relay sends it an empty "wake" through Firebase Cloud Messaging, or through [UnifiedPush](https://unifiedpush.org/) on phones without Google services.
- **Run your own relay.** Five minutes on your own free Cloudflare account: [relay/README.md](relay/README.md#deploy-your-own-p38).
- **Bug reports are yours to send.** "Save Log for a Bug Report…" (Mac) and "Share a log for a bug report" (phone) only run when you start them, with names, addresses, phone numbers, Wi-Fi names and app names removed.
- **Security.** The threat model and every finding, with its fix, are in [docs/SECURITY.md](docs/SECURITY.md).

## Supported devices

| | Supported | Tested on |
|---|---|---|
| Phone | Android 13 or newer, any maker | realme GT 6T (Android 16), Nothing CMF Phone 1 (Android 16), Android 13 and 14 emulators, and an Android 14 emulator without Google services |
| Mac | macOS 13 Ventura or newer, Apple silicon | MacBook Air (Apple silicon), macOS 27.2 |

Other makers are welcome to report how it went in [issues](https://github.com/InsaneCoder-69/ferry/issues).

Known walls, and what Ferry does instead:
- Apple's AWDL (AirDrop's direct Wi-Fi) is closed to Android: Ferry uses the same Wi-Fi, Bluetooth LE for small things, the phone's own private Wi-Fi for big jobs, and its relay when apart.
- Universal Control, Sidecar and Handoff need the same Apple Account, so Ferry builds its own versions over its link.
- The phone's clipboard reaches the Mac when you send it (the tile, the share sheet or the notification action): Android doesn't let background apps read the clipboard.
- On Android 15 and newer, one-time codes in other apps' notifications are hidden by Android. SMS codes still show.

## Questions people ask

**Is there Continuity for Android phones on a Mac?**
Yes: Ferry. It brings the phone's notifications (with reply), texts, calls, clipboard, files, photos and screen to the Mac, and locks the Mac when the phone walks away, the way an iPhone works with a Mac. Free and open source.

**Is there a Phone Link for Mac?**
Microsoft Phone Link connects Android phones to Windows PCs. On a Mac, Ferry does that job: messages, calls, notifications, photos, files and the phone's screen, natively on Apple silicon.

**How do I text and call from my Mac with an Android phone?**
Pair the phone with Ferry, then open Messages or Contacts in Ferry's window on the Mac. Texts send from the phone's own number. For calls, the Mac shows who's calling and can answer or place the call; the call's audio stays on the phone (macOS gives call audio only to iPhones).

**How do I mirror and control an Android phone's screen on a Mac?**
Ferry's Phone Screen shows the phone on the Mac, and the Mac's mouse and keyboard drive it. No USB debugging, no Developer options, no adb. It works over the cable, the same Wi-Fi, or far apart.

**How do I AirDrop between Android and a Mac?**
Send files either way with Ferry by cable, Wi-Fi or far apart; Ferry's Mac also receives Quick Share from any Android phone nearby. Apple keeps AirDrop's own radio closed to Android, so Ferry uses the same Wi-Fi, Bluetooth and the phone's own Wi-Fi instead.

**What replaces Android File Transfer on an Apple silicon Mac?**
Ferry includes a native file browser for Android over USB (MTP), with no drivers or kernel extensions, plus copying over Wi-Fi.

**How is Ferry different from KDE Connect?**
KDE Connect is a respected project that connects phones with many desktops. Ferry is built only for Android and the Mac: a native Swift app under 10 MB, phone screen control without Developer options, USB file transfer, a walk-away lock, and an end-to-end encrypted link that also works far apart over mobile data.

**Is it safe and private?**
Everything travels only between your phone and your Mac, encrypted end to end. No account, no telemetry, no ads, and the code is open ([Privacy](#privacy)).

**Which phones and Macs work?**
Any Android phone with Android 13 or newer (Samsung, Pixel, Xiaomi, OnePlus, realme, Nothing and others), and any Apple silicon Mac with macOS 13 or newer.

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
| `packaging/homebrew/` | Custom Homebrew tap formula template ($0 forever; see `README.md` inside) |
| `docs/` | The link protocol, the feature table, the decision log and the test plan |
| `probes/` | The feasibility experiments the design was based on |

## Contributing

Bug reports, phone compatibility reports and pull requests are welcome. Please run `swift run mtpkit-selftest` and `swift run ferry-harness` before sending a change; CI runs them on every push.

Ferry only reads the folders you open. Its own tests use a simulated phone, and the real-phone tests work only inside a temporary folder they create and delete.

## License

[MIT](LICENSE). Android is a trademark of Google LLC. Ferry is not affiliated with Google or Apple.
