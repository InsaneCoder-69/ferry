# Ferry Fabric: making a Mac and any Android know each other (plan, 2026-12-10)

Goal (owner): the two devices know each other with no help, like Apple's devices do, on any Mac and any Android.
Every step changes the current apps; nothing is rebuilt. Each step has a test that decides whether it stays.

## Facts this plan stands on

Measured on the realme RMX3853 (Android 16) with Ferry's `probe` hook (0.4.112), 2026-12-10 17:05 IST:

| Fact | Value | Meaning |
|---|---|---|
| `REQUEST_COMPANION_RUN_IN_BACKGROUND` | normal | any app gets it with a companion association |
| `REQUEST_COMPANION_START_FOREGROUND_SERVICES_FROM_BACKGROUND` | normal | same |
| `REQUEST_OBSERVE_COMPANION_DEVICE_PRESENCE` | normal | the phone can be woken when the Mac is near |
| `REQUEST_COMPANION_PROFILE_WATCH` | normal | one-tap grant of notifications, SMS, contacts, phone, call log; but Android's dialog calls the device a watch |
| `REQUEST_COMPANION_PROFILE_COMPUTER` | signature, privileged | **not available** to Ferry (Google's Phone Hub only) |
| `REQUEST_COMPANION_SELF_MANAGED` (association with no radio) | signature, privileged | **not available** |
| `BLUETOOTH_CONNECT` / `SCAN` | dangerous (the "Nearby devices" group Ferry already holds for advertising) | one more grant in a group already allowed |
| Phone Bluetooth | **off** on the owner's phone | every Bluetooth step needs it on |
| Wi-Fi Aware / Wi-Fi Direct | no / yes | Wi-Fi Direct is useless here (no Mac support); Aware is absent |
| Wi-Fi + hotspot at once | yes | the local-only hotspot does not cost the phone its Wi-Fi |
| Local-only hotspot (Android 8+) | needs `NEARBY_WIFI_DEVICES` on 13+; no internet; the system picks the name and password | a private network for the Mac when there is no shared Wi-Fi |

From Android's and Apple's documentation (not yet measured):
- A companion association is always made through a system dialog that the person taps once, and the device must be found by Bluetooth or Wi-Fi scanning. A Mac can be found over Bluetooth LE only.
- Presence watching for a Bluetooth LE device follows its address. Macs change their Bluetooth address about every 15 minutes, so presence may need the two to be bonded. **Unknown; step 1 tests it first.**
- `onDeviceAppeared` is a short call: real work must start a foreground service (allowed with the permission above).
- A force-stopped Android app receives nothing until it is opened again, companion or not. Nothing fixes that without the phone maker.
- macOS: Core Bluetooth can scan and advertise from an ordinary app with no special signing. A sleeping Mac cannot be woken by Bluetooth.

## The steps

Hours are focused work plus the phone tests. The size figures are estimates from how much code each step adds (Java compiles to about 20–25 bytes per line, Swift to about 60–80).

| # | Step | What the person gets | Work | Phone size | Mac size | Test that decides it |
|---|---|---|---|---|---|---|
| 0 | Settle the facts above that are still unknown: a 2-hour throwaway build (Mac advertises over Bluetooth LE, phone associates, presence watched for 1 h with the Mac's address changing) | nothing yet: a yes/no for steps 1 and 2 | 2 h | 0 | 0 | `onDeviceAppeared` fires after at least 2 Mac address changes. If not: bond first and retest; if still no, drop presence and keep only the association |
| 1 | Companion association, no profile: at pairing, one extra tap ("Allow Ferry to connect to MacBook Air?") | Android itself knows the Mac: Ferry may run and start in the background without battery-settings trips, and is woken when the Mac comes near (if step 0 says yes) | 6 h | +6 KB | +15 KB | overnight test (3.25): link back within 60 s of the Mac waking, 5 of 5 nights; no battery-optimisation prompt needed on a fresh install |
| 2 | Bluetooth LE side channel: a small encrypted channel over Bluetooth for when the two are not on the same Wi-Fi | wake, clipboard, a notification's title, "the Mac wants you" reach the phone with no shared Wi-Fi (café, office, phone on mobile data) | 14 h | +12 KB | +60 KB | with Wi-Fi off on the phone: copy on the Mac → pasteable on the phone within 3 s, 20 of 20; 1 h idle costs under 1% battery |
| 3 | Device keyring: the pairing key becomes a family; a trusted device can vouch for a new one | a second Mac, a tablet or a new phone joins with one confirm on a device you already have; no codes | 10 h | +8 KB | +45 KB | a second device joins with one tap and works with all the others; removing one device locks it out everywhere within 1 min |
| 4 | Private network when there is no Wi-Fi: Bluetooth asks the phone for its local-only hotspot, the Mac joins it for big transfers and Phone Screen | files and Phone Screen anywhere, no router, no internet needed | 12 h | +6 KB | +40 KB | no shared Wi-Fi: a 100 MB file in under 30 s, Phone Screen at 60 fps; the Mac is back on its own network within 10 s of the end. Costs the Mac its Wi-Fi while on: so only on request, never silently |
| 5 | One-tap permissions with the watch profile (owner's decision: the dialog says "watch") | notification access, SMS, contacts and calls granted in one tap instead of about 6 dialogs and a Settings page | 3 h | +2 KB | 0 | a fresh install needs at most 2 taps for every feature except the control switch |
| 6 | Away from home: an end-to-end-encrypted relay | links, texts and notifications between the two when they are far apart | 20 h + hosting | +10 KB | +50 KB | a link opened on the phone at a café opens on the home Mac within 5 s; the relay sees only sealed bytes. Needs a decision: who runs the relay (a free tier or the owner's own) |

Order: 0 → 1 → 2 → 4 → 3 → 5 (if the owner accepts the "watch" wording) → 6 (if wanted).
Total: about 67 hours for 0–5, about 87 with the relay.

## What it won't do (platform limits, any approach)

- Wake a sleeping Mac by Bluetooth or Wi-Fi.
- Survive a force-stop on Android (Android blocks everything until the app is opened).
- Read RCS chat messages (they stay inside Google Messages).
- Put call audio on the Mac without classic Bluetooth pairing (macOS gives apps no hands-free role).
- Grant the control switch (Accessibility) automatically: always a person's tap in Settings.

## Sizes

| | Today | After steps 0–5 | After 0–6 |
|---|---|---|---|
| Mac app | 2.5 MB (2.07 MB code, 0.28 MB icon, 0.13 MB the phone app it carries for updates) | about 2.7 MB | about 2.75 MB |
| Phone app | 128 KB | about 165 KB | about 175 KB |

## The "swap the weight" idea (owner, 12-10)

Idea: if Ferry grows, keep the Mac app light and let the phone app carry the bulk.

The Mac's 2.07 MB of code is mostly work that can only happen on the Mac:
- the windows
- decoding the phone's screen video
- USB host control for the cable link
- the Wired Internet translator
- receiving Quick Share from other phones
- the notch island
- the pointer handoff

None of it can run on the phone, because the phone has no access to the Mac's screen, USB ports or network. The phone app is small because Android itself provides what Ferry uses there.

What could move is almost nothing:
- the 0.13 MB phone app the Mac carries for silent updates (removing it would mean updating the phone by hand)
- the 0.28 MB icon (could shrink to about 0.05 MB)

Decision: **not worth it.** Both apps stay well under the owner's limits (Mac ≤ 5 MB, phone ≤ 7–8 MB) even after the whole plan.
