# Ferry master plan: from here to a Mac + Android pair that beats Apple's

Written 2026-12-11 (evening, IST) from every Ferry plan, log and decision so far, plus the research report
"Ferry continuity and relay options" (2026-12-11). **This is the one index.** The other documents keep the evidence:

| Document | What it holds | Use it for |
|---|---|---|
| `docs/decision.md` | every decision, who made it, why | before changing anything that a decision covers |
| `docs/CONTINUITY-PLAN.md` | feature parity table (1.x), rigorous tests and bugs (3.x), dated run logs (2b–2s) | the history and evidence behind a feature |
| `docs/ECOSYSTEM-PLAN.md` | the "devices know each other" steps 0–6, measured facts, tally, results R1–R23 | link-level evidence and pass bars |
| `docs/FEATURES-ON-SCREEN.md` | where each feature is reached on both screens, which door it uses | UX and permissions |
| `docs/LINK-PROTOCOL.md` | the wire messages | any protocol change |
| this file | where we are, what to do next, in what order, how, and how it is tested | deciding the next action |

---

## 0. How to work this plan (read first, every agent)

### 0.1 Item format
Every item below has the same fields. An agent takes the **first item whose "Needs" are met**, in phase order, unless the
owner says otherwise.

- **ID** — stable name, used in commits and logs (`P1.4`, `P3.2` …).
- **Now** — state today, with the evidence row (R-row in ECOSYSTEM-PLAN, 1.x / 3.x in CONTINUITY-PLAN).
- **Needs** — `nobody` (agent alone), `owner` (a person's hands or decision), `night` (phone unplugged and idle for hours),
  `cable` (the USB-C to USB-C cable, due 2026-12-13), `second phone`, `account` (an online service), or an earlier item.
- **How** — files, functions, hooks, exact steps.
- **Test** — what is run, on which device, and the pass bar. A result counts only if the log shows it; name the device.
- **If it fails** — what to do next instead of guessing.

### 0.2 Working rules (all agents, every item)
1. **Evidence before claims.** Count only what the logs show. A cause is "suspected" until a log or a repeat proves it.
   Every result names the device and build (e.g. "realme RMX3853 Android 16, phone 0.4.137, Mac 8526181").
2. **One diagnostic run before a batch.** Never start a 10-trial batch before one trial with good logs has passed.
3. **Batch phone updates.** A phone update restarts the app and costs the cable link once: run cable tests before
   shipping a phone update, and ship phone changes together.
4. **Deploy** only with the project's quiet deploy script (no windows pop on the Mac). Never quit Ferry normally during
   USB tests (it hands USB back); kill it.
5. **Push** only `feature/continuity-link`, fast-forward, by name, after `kit/localci.sh` exits 0, after scanning the full
   diff for personal data (names, numbers, emails, serials, Wi-Fi and hotspot names, caller names). Never main, never force.
6. **Privacy.** Never open, read or screenshot personal apps or content (photos, chats, messages, the notification
   shade). No real calls or texts except between numbers the owner names. Never type the owner's PIN or passwords.
   If a Phone Screen snapshot shows a personal app, delete it at once and do not describe it.
7. **The owner's devices are in use.** Anything that takes the Mac off its Wi-Fi, opens a Mac window, makes a sound,
   closes the lid or loads the Mac (emulators) waits for a break the owner agrees to. Off-Wi-Fi tests run as one script
   that returns by itself, and the return time is told to the owner **before** it starts (the agent goes silent while the
   Mac has no internet). Device-specific rules for the owner's machines are in the private handoff, not in this repo.
8. **Before telling the owner what to tap,** check in code what triggers the prompt.
9. **Every Android, every Mac.** Phone-side choices use AOSP behaviour; brand quirks are fallbacks only. Prefer changing
   an existing permission's use over adding a permission. State which makers and versions a test did not cover.
10. **Clean up.** Delete own test files by exact name; kill own background jobs, emulators and `caffeinate`; restore the
    Mac clipboard; unpair test devices and remove them from the keyring.

### 0.3 Legend
✅ met with logged evidence · 🟡 built, not proven · 🔴 not built · ⛔ platform wall (what Ferry does instead is stated) ·
✂️ removed by the owner · ❓ owner decision pending.

---

## 1. Where we are (2026-12-11, 18:30 IST)

### 1.1 Builds and code
| | State |
|---|---|
| Branch | `feature/continuity-link`; pushed at `69be9ef`; local commit `4f7ee90` (docs R23) not pushed yet |
| Mac app | Swift package, ad-hoc signed (no Apple team), 3.0 MB on disk, CI size gate 5 MB; installed build `8526181` |
| Phone app | Java, no Gradle (`android/build.sh`), minSdk 33 (Android 13), targetSdk 36, **debug-signed**; 0.4.137 (code 150) |
| Test kit | `kit/` is the maintainers' private test kit beside the repo (not in it): `localci.sh`, `hook.sh` (drives the Mac app's test hooks), `safedeploy.sh`, `step4.sh`, `privhold.sh`, `hotspotrun.sh`, `batthour.sh`. Hooks themselves are in the Mac app (`LinkController.swift`, `DeviceFamily.swift`) |
| Tests | `kit/localci.sh`: phone build + 4 host tests (124 checks), Swift release build, `mtpkit-selftest`, `ferry-harness` (869 checks), bundle |
| Test devices | realme RMX3853 (Android 16), MacBook Air (macOS 27.2.1, Apple silicon); Android 13/14/16 emulators; a second phone (make and Android version not yet recorded) |

### 1.2 What works today (evidence)
| Area | Result | Evidence |
|---|---|---|
| Cable link (AOA, no USB debugging) | ✅ every feature over the cable, switch to Wi-Fi ~2 s | CONTINUITY 0.1 |
| Same-Wi-Fi link, reconnect ~1 s, survives restarts and updates | ✅ | CONTINUITY 0.2–0.5, 3.3 |
| Link back after the Mac's lid was closed 17 min | ✅ 2 s into a dark wake | ECOSYSTEM R9 |
| Bluetooth LE side channel (no shared Wi-Fi) | ✅ Mac→phone copy 20/20 in 0.30–0.92 s; phone→Mac 3/3 with receipts; ring; notifications | ECOSYSTEM tally, R14 |
| Phone's private network (no shared Wi-Fi, big jobs) | ✅ 100 MB in 9.4 s; joins 7.3/7.3/21.3 s with phone Wi-Fi off; Mac home again 5.5 s after; never saved on the Mac | R7, R20–R22 |
| Phone's normal hotspot, nothing typed | ✅ internet through the phone; link moved to it 3 s after unplug; home 17 s after leaving | R23 |
| Phone Screen | ✅ 53–61 fps, 36–38 ms frame age (private network); 15 fps idle over hotspot | R8, R23 |
| Click timing from the Mac | ✅ 20/20 lifted within a frame (2–11 ms) | R18, R19 |
| Notifications with reply, ring, battery, DND sync, live status, Handoff phone→Mac page | ✅ | CONTINUITY 1.4, 1.18, 1.19, 1.24, 1.25, 1.16 |
| Files both ways, Phone Files, resume after a cut | ✅ 300 MB each way on the cable 15 MB/s; cut mid-send 6/6 identical | 1.6, 1.23, C1.2 |
| Universal Control (pointer past the right edge) | ✅ built and verified; scroll and seamlessness still open (3.17) | 1.17 |
| Device keyring, two phones on one Mac | ✅ on emulators (one Mac) | night/day runs |
| Notification access in one tap (Android's own box) | ✅ realme + Android 13/16 emulators | step 5 |
| Wired Internet (phone's internet over the cable) | ✅ verified once; long run waits for the C-to-C cable | 2d, 3.6 |
| Fast lane (big files over the phone's file mode) | ✅ 1 GB in 30 s on realme | 0b |

### 1.3 Not proven yet
- A whole night with the phone asleep and unplugged (3.25: built, not seen; 0 of 5 nights).
- Mac→phone copy with the phone's screen off ("cold"), and 1 h idle battery under 1 % (one whole-percent reading only).
- Real calls and texts both ways (1.12, 1.14), any phone maker other than realme, real Android 13–15 phones, a fresh
  install from scratch (never run), the locked-phone PIN typed on the Mac (1.3).
- Cable rows 3.4, 3.6, 3.13, 3.26 and the Wired Internet hour (wait for the C-to-C cable).
- Away from home (no relay exists; step 6 was deferred).

### 1.4 Walls (proven or documented) and what Ferry does instead
| Apple has | Why Ferry can't copy it | Ferry instead |
|---|---|---|
| AWDL: talk directly while staying on home Wi-Fi | An Android app cannot send raw Wi-Fi frames; OWL needs special Linux cards (research report). The Mac's Wi-Fi Aware interface `nan0` exists but its API is `@available(macOS, unavailable)` on macOS 27.2 (checked on the test Mac 2026-12-11); the realme reports no Wi-Fi Aware (ECOSYSTEM facts) | Bluetooth LE for small items, same-Wi-Fi LAN, the phone's private network for big jobs, relay when both have internet (Phase 3). Watch Apple's release notes for Mac Wi-Fi Aware (P6.9) |
| Universal Control / Sidecar / Handoff between Apple devices | Gated by the same Apple Account (iCloud keys, Secure Enclave), not by the radio. Pretending to be an Apple device was blocked within 3 days for Beeper Mini (2023). Owner rule: never pretend to be an iPhone | Ferry's own versions over its own link (FEATURES-ON-SCREEN "Which door") |
| Call audio on the Mac | Tested 2026-12-09: macOS hands-free role pairs, dial and hang-up work, voice channel returns `kIOReturnUnsupported` (1.13) | Calls are seen, answered, declined and dialled from the Mac; the voice stays on the phone |
| Mirroring a locked phone | Android stops screen capture on lock | PIN typed on the Mac, phone kept dark, relocked after (1.3, to be proven with the owner typing the PIN) |
| Background clipboard read on the phone | Android 10+: only the focused app or default keyboard | Mac→phone automatic; phone→Mac by tile, share or notification action (1.5) |
| Auto Unlock | No public API to unlock the Mac session | Lock the Mac when the phone leaves (1.20) |
| One-time codes in mirrored notifications (Android 15+) | Hidden unless the app holds a system-only permission | Codes show on the phone; owner rejected the watch profile that would grant it (step 5) |
| Phone camera in other Mac apps | Needs a Camera Extension signed by a paid Apple team | ✂️ camera removed by the owner (1.8–1.10) |

---

## 2. The goal, as numbers ("better than Apple" made testable)

| Quality | Bar Ferry must meet | Apple today (for comparison) | Status |
|---|---|---|---|
| Copy Mac→phone | warm ≤ 1 s, cold (screen off, idle) ≤ 3 s, 20/20 | Universal Clipboard: "briefly", no published number | warm ✅; cold 🟡 |
| Copy phone→Mac | ≤ 1 tap, ≤ 2 s, 20/20 | automatic | 🟡 3/3 so far (R14); one tap is the Android wall |
| Click on the phone from the Mac | within one frame (≤ 16 ms after the up) | no published number | ✅ |
| Phone Screen | ≥ 55 fps, frame age ≤ 50 ms median on cable, LAN and the private network | iPhone Mirroring: no published number | 🟡 53–61 fps, 36–38 ms on the private network (R8); cable and LAN not re-measured on 0.4.13x; owner reports it feels laggier than before (P4.11) |
| Reconnect after the Mac wakes | pass: ≤ 60 s, 5/5 nights (step 1 bar); target ≤ 5 s | instant | lid ✅ (2 s, R9); nights 🟡 0/5 |
| No shared Wi-Fi, small items | ≤ 3 s, Mac never leaves its Wi-Fi | AWDL: Mac stays on Wi-Fi | BLE ✅; relay 🔴 |
| No shared Wi-Fi, 100 MB | ≤ 30 s including join and return | AirDrop ~10 s (suspected) | 🟡 transfer 9.4–19.1 s, joins 7–21 s; one end-to-end run 32 s (tally) |
| Far apart (phone on mobile data) | link ≤ 5 s, copy ≤ 3 s, wake from Doze ≤ 10 s | Apple's proximity features stop when apart | 🔴 Phase 3 |
| Battery, phone idle with link held | ≤ 1 % per hour, measured in mAh (P0.3) | no published number | 🟡 |
| Setup | fresh install → every feature working in ≤ 5 min, every manual step shown with a "Show me" button, 0 dead ends, done by a first-time user without help | sign in once | 🔴 never run (P1.9) |
| Security | every byte between the devices sealed with pairing keys; adverts reveal nothing to strangers; relay sees only sealed bytes | AWDL frames are unencrypted; old adverts leaked state (research) | link ✅; relay 🔴 |
| Cost to every user | $0, open source | $0 with Apple hardware | ✅ |
| Reach | any Android 13+ (decision D5), any Apple-silicon or Intel Mac on a supported macOS | Apple devices only | realme only so far |

---

## 3. The architecture, decided

### 3.1 Which link carries what (the "link ladder")
Ferry always uses the best path that exists, without asking, and moves mid-task. Chosen from the research debate and
Ferry's own measurements (research report, "best link for each situation").

| Situation | Order (first that works wins) | Remote service? |
|---|---|---|
| Cable plugged in | cable (AOA) → same-Wi-Fi LAN → BLE | no |
| Same Wi-Fi | LAN (phone connects to the Mac) → BLE when the network isolates clients → relay (Phase 3) | only on isolating networks |
| No shared Wi-Fi, nearby, both have internet | BLE for signals and small items → **relay for clipboard, notifications, texts, files ≤ 20 MB** (Phase 3) → phone's private network for Phone Screen and big files | relay, so the Mac keeps its Wi-Fi |
| No shared Wi-Fi, Mac has no internet | BLE → phone's private network → phone's normal hotspot (gives the Mac internet too) | no |
| Far apart | push wake → relay rendezvous → direct (IPv6 first) → relay | yes |
| Phone asleep, nearby | companion presence + BLE nudge → link | no |
| Phone asleep, far | high-priority push with a short visible notice → relay | yes |
| Phone without Google Play services | all local paths unchanged; far apart via UnifiedPush distributor, else "far apart unavailable" (no always-on socket: battery) | UnifiedPush (optional) |

### 3.2 Which outside service does what, and when it enters
| Service | Role | Enters at | Cost | Who owns it (decision D1) |
|---|---|---|---|---|
| none | everything nearby | today | $0 | — |
| GitHub | code, releases, CI | today | $0 | owner |
| Cloudflare Workers + Durable Objects (free plan) | wake sender holding the FCM key, rendezvous (address exchange), small sealed mailbox as the last fallback | P3.2 | $0 up to 100,000 requests/day per account (fails, does not bill, above it); never upgraded (4.2) | ❓ D1 |
| Firebase Cloud Messaging | wake a sleeping phone far away | P3.3 | $0 | ❓ D1 |
| STUN (`stun.cloudflare.com`, free and unlimited per Cloudflare's docs) | lets the two devices find a direct path far apart | P3.5 | $0 | nobody (public) |
| UnifiedPush (ntfy or other distributor) | wake on phones without Play services | P3.6 | $0 | user's own choice |
| Apple Developer Program | notarization | never at ₹0 (4.2: not needed) | $99/year | — |
| Cloudflare TURN | relayed media | not used: 1,000 GB/month free, then $0.05/GB, and no proof it stops instead of billing | — | — |

Rules for every service: the service never sees plaintext (sealed with the pairing keys already used on the link,
`LinkCrypto.java` / `Sources/LinkCore/Crypto.swift`); a wake push carries only an opaque token; the relay URL is a
setting so anyone can run their own Worker from the repo; Ferry works fully nearby with every service down.

---

## 4. Owner decisions (gates) — each blocks only the items named

| ID | Question | Recommendation | Blocks |
|---|---|---|---|
| D1 | Who owns the relay and push accounts (Cloudflare, Firebase) for a public open-source app? **Decided 12-11: the owner makes both free accounts (project email); step list kept privately in the kit.** | A project-owned free Cloudflare account and Firebase project (neither asks for a card on the free plan: suspected, check at sign-up); Worker code in the repo so anyone can self-host and point Ferry at it | P3.2–P3.7 |
| D2 | Distribution: GitHub-only sideload, or also Google Play / F-Droid? | GitHub (the Mac carries and updates the phone app) now; Play later needs the Accessibility declaration video and SMS policy review; F-Droid forbids the FCM library | P6.3, P3.3 design |
| D3 | Notarize the Mac app ($99/year)? | Decided 12-11: no. The one-line installer avoids "Open Anyway" at ₹0 (4.2 rule 4) | — |
| D4 | Phone mic as a Mac microphone (audio plug-in, 1.11)? **Decided 12-12: later, not this release (owner).** | Later; large, needs the Mac password once | P4.10 |
| D5 | Android floor: stay at Android 13 (minSdk 33) or reach 10–12? | Stay at 13: notification-access box, Bluetooth and hotspot rules assume 13+; CONTINUITY-PLAN's "10–16" wording is outdated | P6.6 |
| D6 | Second phone: make, model, Android version, SIM? **Answered 12-11: CMF Phone 1 (Nothing, base model), Jio SIM; Android version not yet given.** | Record it; it unlocks P1.9–P1.12 | P1.9–P1.12 |
| D7 | Phone as an extra Mac screen (private `CGVirtualDisplay`, may break on macOS updates)? **Decided 12-12: later, not this release (owner).** | Experiment only after Phases 1–3 | P4.9 |
| D8 | Release signing key for the phone app (today: debug key) — **decided 12-11: make it now (made)** | Make one project release key now, kept offline with a backup; every future APK signed with it (a key change forces users to reinstall) | P0.2 |
| D9 | Open Ferry at login on the Mac? **Decided 12-11: yes, on by default with a menu switch.** Today it is not a login item: after the Mac restarted (2026-12-11 17:43 IST) the link stayed down ~4.5 h until Ferry was opened by hand | Yes, on by default with a switch in the menu (`SMAppService.mainApp`, no window at login, decision 12-08 kept); macOS shows its own "login item added" notice once | P1.17 |
| D10 | UPI and bank apps refuse to pay while any Accessibility service is on (owner, 12-11). What does Ferry do? | **Decided 12-11: all three** — (1) every core feature works with Ferry's control switch off (the switch is an optional extra for remote control); (2) payment pause: when a UPI or bank app opens, Ferry switches its own service off at once (`disableSelf`) and shows one notification to switch it back on afterwards (only the person can); (3) updates install without the helper where Android allows (`setRequireUserAction`) | P1.18 |

---

### 4.2 ₹0 forever (owner, 2026-12-11, late: "turn the cost down to zero legally… without degrading the quality")
This replaces every "paid upgrade" in 4.1. Nothing in this plan depends on money, sponsors or ads. The rules:

1. **No item may need money.** A paid service is never upgraded; when a free limit is reached, Ferry sheds the
   least important far-apart traffic (P3.7) and points to "run your own relay" (P3.8). Nearby features have no limit.
2. **The hosted part stays tiny.** The project's Worker only sends wakes and exchanges addresses; data goes directly
   between the devices (P3.5 is now required, not optional). The sealed mailbox carries only small items and only
   when no direct path exists.
3. **No per-user state on any server.** No accounts, no stored history: a new phone or Mac pairs again and costs
   nothing on any server. GitHub Releases host both apps.
4. **Mac install: one Terminal line, no Apple fee, no "Open Anyway".** `install.sh` downloads with curl, which does not
   set the quarantine mark (Apple DTS on the developer forums), so Gatekeeper never asks (suspected until P6.8 tests
   it on a fresh Mac). It already exists in the repo. Cost to quality: a pasted Terminal line instead of a double-click.
   The browser download stays as the second way, with the "Open Anyway" guide. Homebrew's main cask repo is closed to
   apps that fail Gatekeeper (disabled from 2026-09-01, Homebrew 5.0 notes and discussion #7050); a project tap with
   a source-built formula is possible later.
5. **Android install: no fee; one-time setup only where Google enforces verification** (P6.3a). Google's verified
   account is the only thing money would buy; no waiver for open source, non-profits or India was found on Google's
   FAQ or full-distribution pages (read 2026-12-11; the only waiver is for the 50-device limited account). At ₹0 the phone app stays unregistered.
   Correction (2026-12-14): since 2026-09-30 verification applies only to installs from 7 participating stores in
   Brazil, Indonesia, Singapore and Thailand; Google's FAQ says direct sideloads are not covered "yet". From January
   2027 it rolls out worldwide through those stores, then gradually to all install sources. Once it reaches
   sideloading, each new phone does Google's "advanced flow" once, or installs over the cable with adb
   (docs/INSTALL-ANDROID.md), which stays exempt. Elsewhere, install is as today. **This is the one place ₹0 costs quality**, and it conflicts
   with the rule "users never open Developer options". The owner asked for both ₹0 and no loss of quality; they
   collide only here. **Default chosen by Claude, the owner can overrule:** ₹0 wins, and the rule becomes "only once
   per phone, only where Google requires it, guided step by step by the Mac, and switched off again after".
6. **Nobody's time is bought either.** Volunteers, emulators and free device labs test; the owner never needs to pay
   for a device or a service.

### 4.1 Zero budget (owner, 2026-12-11: no money at all; "choose whatever path"; superseded by 4.2 where they differ)
Every choice below costs ₹0. Where this table and 4.2 differ, 4.2 wins: no paid upgrade is planned.

| Gate | Chosen path at ₹0 | Paid alternative (not planned) |
|---|---|---|
| D1 relay and push | Free Cloudflare account (Workers + Durable Objects free plan) and free Firebase project, created by the owner. The relay code lives in the repo with a one-click "deploy your own" so anyone can run their own copy on their own free account; the project's shared relay only sends wake pushes and carries small items. Apply to Cloudflare's open-source credits (Project Alexandria) once Ferry has users | none needed |
| D2 distribution | GitHub Releases for both apps (the Mac carries the phone app); unregistered with Google, so a one-time "advanced flow" per phone only where verification is enforced (4.2 rule 5, P6.3a). F-Droid (free, builds from source; no Google libraries, so its build wakes through UnifiedPush only) and IzzyOnDroid; Obtainium works with GitHub Releases | none (4.2) |
| D3 Mac signing | Ad-hoc signed; installed with the one-line `install.sh` (curl, no quarantine mark, no "Open Anyway"); browser download with the "Open Anyway" guide as the second way. Homebrew's main cask repo disabled Gatekeeper-failing casks on 2026-09-01, so no official cask; a project tap is possible | none (4.2) |
| D8 signing key | A free self-made release key (`keytool`) | none |
| CI, website, issues | GitHub Actions (standard macOS runners free and unlimited for public repos), GitHub Pages, GitHub Issues | none |
| Test devices | the owner's phones, emulators, Samsung Remote Test Lab (free, real Samsung phones in a browser, suspected still available) for setup screens, volunteer testers from GitHub | none |
| Income | none needed (4.2); no ads ever | — |

## 5. The phases

Order: **P0 → P1 → P2 → P3 → P4 → P5 → P6.** P1 items that need nobody run while owner-needed items wait for one
grouped break. P3 may start as soon as D1 is decided and P1.1–P1.3 have results.

### Phase 0 — Guardrails (~3 h; nobody except P0.2)

**P0.1 Push the pending commit and point the old plans here** — ✅ done (`8e4852f` pushed, pointers in both old plans).
- Now: `4f7ee90` local. Needs: nobody.
- How: (pointer lines added to `docs/CONTINUITY-PLAN.md` and `docs/ECOSYSTEM-PLAN.md` with this plan:
  "Next actions live in docs/MASTER-PLAN.md".) Run `kit/localci.sh`, scan the diff, push.
- Test: localci exits 0; scan finds no personal data.

**P0.2 Phone release signing key (D8)**
- Now (12-11 night): 🟡 D8 decided (make it now): key made 12-11 22:56 IST (RSA 4096, 100 years, alias `ferry`,
  CN=Ferry), kept outside the repo with its password only in the owner's login Keychain; a release-signed build was
  verified (certificate digest checked) and the debug build restored. Left: the owner's offline backup of the key
  file; switching the realme (one reinstall) after the P1.1 nights, before the first public release. Code ready: `build.sh` signs with `$FERRY_RELEASE_KS` (password in `$FERRY_RELEASE_KS_PASS`,
  alias `$FERRY_RELEASE_ALIAS`, default `ferry`) when set, else the debug key. The phone reports an update refused for a
  different key (`update_result` with `key`), and the Mac asks for one reinstall (notice + Needs you) and stops resending.
- Before: `android/build.sh` signed with `~/.android/debug.keystore`.
- Needs: owner (D8). Changing the key forces a reinstall on every installed phone, which costs the pairing and the
  control switch: never on the owner's phone while P1.1 nights are being counted; do it once, before the first public release.
- How: `keytool -genkeypair` a project key (RSA 4096, 30 years) outside the repo; `build.sh` uses it when an env var names
  it, else the debug key (CI keeps working). Back it up offline. Migration: a debug-signed install cannot update to a
  release-signed APK; the Mac's updater must say "reinstall once" (check `Updater.java` and the Mac's APK sender).
- Test: release APK installs fresh on an emulator; debug→release update is refused and the Mac shows the reinstall text.
- If it fails: keep the debug key until the first public release, but never publish two keys.

**P0.3 Precise battery reading** — 🟡 12-12 06:55 realme 0.4.155: `battread` gives 5002.0 mAh (charging, current 0); the drain pair needs the phone unplugged. Built in phone 0.4.138 (`uah`/`ua` in `battery`, hook `battread`, `kit/batthour.sh`
  prints mAh/h); not deployed: night 1 runs on 0.4.137.
- Before: battery was reported in whole percent; the 1 h idle test (C2.13) read 96 → 95 % and proved nothing.
- How: phone reports `BatteryManager.BATTERY_PROPERTY_CHARGE_COUNTER` (µAh) and `CURRENT_NOW` with the battery line it
  already sends; `kit/batthour.sh` reads µAh at start and end. Public API, no permission.
- Test: two readings 10 min apart on the realme give a plausible drain (tens of mAh per hour); on a phone that returns
  `Integer.MIN_VALUE`, fall back to percent and say so in the result.

**P0.4 Self-returning test scripts for every off-Wi-Fi test** — ✅ `bash -n` passes for every kit script; all three print
  "back home by", have the Wi-Fi watchdog, and pipe their output through `kit/redact.sed` (checked on a real log). Dry run
  waits for an agreed break.
- Before: `kit/privhold.sh`, `kit/hotspotrun.sh`, `kit/step4.sh` existed (private kit).
- How: every script prints "back home by HH:MM" first, has a watchdog (abort, then Wi-Fi power-cycle), and redacts Wi-Fi
  and hotspot names in its output.
- Test: `bash -n`; one dry run.

### Phase 1 — Prove the basics (mostly tests; ~2 days wall time)

Grouping for the owner (one break per group, exact steps and minutes told in advance):
- **Nobody:** P1.4, P1.5, P1.6 (Mac-side), P1.13.
- **Owner break A (~15 min, daytime):** P1.7 (owner types the PIN themself), P1.15, P1.16.
- **Second phone, when the owner chooses (the owner said "later"):** P1.9, P1.11, P1.12 (calls and texts between the owner's two phones).
- **Night:** P1.1, P1.2, P1.3 (and P1.10 emulators if the Mac may be loaded).
- **Cable day (2026-12-13):** P1.14.

**P1.1 Overnight, phone asleep and unplugged (3.25, step 1 bar)**
- Now: built (Doze-safe alarm retries, held logs, "back after N min" line), never seen; 0/5 nights.
- Needs: night; owner unplugs the phone (or turns off "stay awake while charging"); the Mac awake (`caffeinate -i -t 36000`).
- How: no probes during the night (a probe would wake the phone and spoil both this test and P1.3; a copy would also
  overwrite both clipboards). The Mac stays awake and logs passively: link up/down, wake packets sent, the phone's held
  lines arrive when it reconnects. In the morning, before the phone is touched: one test clip via the hook (then restore
  the Mac clipboard), timed to the phone's receipt; then one Mac sleep/wake cycle, timed to link up.
- Which build counts: nights 1–2 run on the installed build to find problems; the 5-night count starts on the P2.2
  build and no phone update ships until it ends (an update restarts the count).
- Test: no link gap longer than the phone's own deep sleep explains (from its "slept M min" lines); morning clip
  delivered ≤ 60 s; link back ≤ 60 s after the Mac wake; 5 of 5 nights. Record the phone's "network lost/back" lines.
- If it fails: if the phone logs its network cut at night, the phone maker's night standby is the cause: add the
  universal hint to setup (3.25 c). If the network stayed up but no reconnect happened, read the alarm lines.
- Night 1, 12-12→13, 0.4.189: uncounted. Wi-Fi link dropped 00:58 IST ("timeout"), relinked 07:25 (6 h 27 min); 02:48–07:22 the Mac itself was blocked by a Keychain prompt after a mid-night deploy. The phone sent no held lines from the gap, so the cause is unknown.
- Night 2, 12-13→14, 2.0.0 (230), unplugged 01:12 IST at 80 %: uncounted (the 5-night count starts on the P2.2 build). The phone logged "network: lost" at 01:42 with no network at all (ENETUNREACH), relinked by itself at 06:35: gap 292 min, the phone slept 287 of them, 23 tries (20 woken by the sleep-proof timer). The gap is the phone's own night network cut (likely the maker's sleep standby), not Ferry: the 3.25 c setup hint is the fix. The Mac stayed awake all night; no lock ("phone is near over Bluetooth: not locking" at the drop). Battery 3892 → 3702 mAh over 01:12–06:35 (network off, ~35 mAh/h) and 3702 → 3536 over 06:35–08:56 (link held, ~71 mAh/h, whole phone, battery saver on): needs a clean P1.3 hour. The morning clip and Mac sleep/wake were not run: the owner was already using both at 09:10.

**P1.2 Cold Bluetooth copies (screen off, phone idle)**
- 12-12 04:34–05:08 realme 0.4.149, screen off, idle (but on the cable, charging), door closed: **FAIL 3/10 ≤ 3 s**
  (5.45, 2.59, 2.61, 47.8 s, then 5 × no delivery in 60 s, one 0.61 s on a held channel). Phone lines: the want scan
  matched (sometimes ~2 min after the Mac began asking), then the connect scan failed to register (code 2, exactly 2 s
  later) every 5 s. Fix 0.4.150: on that failure connect to the device the ask came from; otherwise retry 30 s apart.
  Likely also part of it: the realme still has Ferry battery-optimised (P1.6). Rerun below.
- 05:15–05:38 rerun on 0.4.150: **8/8 delivered** (was 5 lost), 4.3–6.7 s, still over 3 s: the scan failed (code 2) every
  time and the fallback to the asking device opened in ~2 s. 0.4.151 goes straight to that device (scan only if it ever
  shows no Ferry channel). Rerun below.
- 05:42–06:05 on 0.4.151: **8/8 delivered, 6/8 ≤ 3 s** (2.32–2.9; 3.75, 4.32), median 2.6 s; phone connects ~1–2 s after
  the ask. The rest is the want scan's low-power duty cycle: 0.4.152 makes it balanced. Rerun below.
- 06:10–06:33 on 0.4.152 (balanced): 8/8 delivered, 5/8 ≤ 3 s, median 2.61 s: no gain, so 0.4.153 goes back to low
  power. **Status: 🟡 delivery fixed (16/16 since 0.4.151), speed 11/16 ≤ 3 s, worst 4.3 s.** Left: the Mac side's ask
  latency (macOS advertising interval) and the realme battery exemption (P1.6), then rerun 10 with the phone unplugged.
- 12-12 14:33–15:01 realme 0.4.168, relay off and door closed (re-armed every 4 copies), Bluetooth the only way:
  **10/10 delivered, 10/10 ≤ 3 s** (0.30–1.15 s, median 0.6 s), all on a held channel; clipboard, relay and door
  restored after. Proves the copy path over Bluetooth; the resend fix (92cd54c) was not exercised (no link closed
  during a copy); the cold case (channel dropped after long idle) still needs the night run, phone face down.
- Now: all earlier runs were held with the screen on.
- Needs: night or the phone face down, unplugged, 30 min idle.
- How: 10 Mac→phone copies 3 min apart with the Wi-Fi door closed (`door:<s>`), phone receipts counted.
- Test: 10/10 delivered, ≤ 3 s each (bar from step 2).
- If it fails: log whether Android's Bluetooth stack or Ferry's GATT reconnect is the delay (BleChannel lines).

**P1.3 Idle battery with the link held**
- Needs: P0.3, the phone unplugged and untouched; not on the same hour as P1.2 (copies wake the phone).
- How: `kit/batthour.sh` with µAh, no probes inside the hour; one hour Wi-Fi link held, one hour Bluetooth only.
- Test: ≤ 1 %/h of the phone's capacity in each mode; report mAh/h.

- 12-12 11:10–12:12, realme 0.4.162, unplugged, Bluetooth only (Wi-Fi and cable refused), owner's normal light use:
  5004.0 → 4964.0 mAh = 40 mAh in 62 min (≈0.8 %/h). P0.3's precise reading works for both ends.
**P1.4 Hotspot tile: the unexplained 10 s (R23)** — ✅ 12-12 morning: 3 rounds pass on the realme (details below)
- 12-12 night: rounds blocked by a macOS Keychain password prompt: a new Ferry build can't read the saved hotspot
  password without the Mac's password (likely part of the 10 s). Fixed (0.4.146): with the phone connected, the tap asks the phone first
  and reads the Keychain only after 2 s without an answer; the phone's pair is compared by a hash in defaults, not a
  Keychain read. The 3 rounds still to run; the prompt left on screen 03:44 needs the owner (Cancel is fine).
- 04:20 round on 0.4.148: the tap asked the phone at 0.0 s (no Keychain), but a locked phone can't turn its hotspot on, and
  25 s later the Mac opened a modal password window. Fixed in 0.4.149 (`hotspot_wait`: waits 2 min with "Unlock your phone";
  checked: no modal, gave up quietly at 148 s). Rounds need the owner awake (phone unlocked).
- 12-11 night: 🟡 built (Mac logs keychain read ms and each hop "N s after the tap"; phone logs the ask; the saved pair
  joins only after 2 s without the phone's answer). Needs the 3 rounds.
- Before: tap 11:49:45Z → first phone answer 11:49:55Z.
- Needs: nobody (reads logs), then one owner-approved hotspot run (self-returning).
- How: timestamp each hop in `LinkController.joinHotspot` / `joinHotspotWith` (Location check, `hotspot_prompt` send) and
  on the phone in `HotspotHelper.java` (receive, Settings opened, state read, creds sent). Suspected first: the main-thread
  hop through `HotspotJoin.saved()` (keychain read) or the phone opening Settings before answering. Also remove the
  double association (11:50:00Z and 11:50:04Z: saved pair and phone pair both start a join): start the saved-pair join only
  if the phone has not answered within 2 s.
- Test: tap → phone answer ≤ 2 s; one association per round; 3 rounds on the realme.
- 12-12 morning, owner present, realme 0.4.156, Mac 3ae2334: ✅ 3 rounds pass (one association each, internet through
  the phone, link over the hotspot after unplug, Phone Screen over it, home ≤ 12 s after leaving). Phone answer 2.5 s /
  0.0 s (already on; name 2.2 s) / 1.6 s; tap → associated 14 s / 7 s / 20 s; unplug → link 3 s / 2 s / 8 s.
  Found on the way: (a) with control off (payment pause at 07:54) the phone only opens its Hotspot page and the Mac gave
  up silently: now `hotspot_wait {why:"tap"}` and a 2 min wait with a notice (0.4.156); (b) the realme's 2.4 GHz hotspot
  never answers the Mac's name probe and the scan cache never refreshed: a round failed after 120 s while the menu bar
  listed it; the live scan slot now alternates name probe / full scan (3ae2334; round 3 found it on the full scan).
  Left: join time is set by the 10 s live-scan rule (20 s worst); trying the full scan first would cut ~10 s.

**P1.5 The phone's private network sometimes invisible for a few seconds (item 11)** — ✅ 12-12: with the first look at 2 s, 12/12 joined: median 7.3 s, worst 13.7 s (bars 8 / 15 s) s
- 12-11 night: 🟡 built (phone sends the requested channels with `privnet_ready`; the Mac's first look waits until 3 s after
  "up"; defaults key `privnetFirstLook` sets it for A/B rounds, 0 = old behaviour). Needs the 12 rounds.
- Before: one join took 21.3 s because the first live scan missed it (R22).
- How: phone logs the configuration it was given (`LocalOnlyHotspotReservation.getSoftApConfiguration()`: band,
  channel, security) and the moment Android reports it up (`PrivNet.java`). The live-frequency callback
  (`WifiManager.registerSoftApCallback`) is a system API, not available to Ferry; the Mac's scan result already logs the
  channel it was seen on. The Mac schedules its one live scan per 10 s (airportd rule) to start ≥ 3 s after the phone's
  "up" message instead of immediately (`HotspotJoin.swift` join loop).
- Test: 6 rounds with the phone's Wi-Fi off and 6 with it on but not joined to home; median join ≤ 8 s, worst ≤ 15 s.
- If it fails: record which case misses and leave the scan timing as it is.
- 12-12 morning, owner present, realme 0.4.157 (cable out, hold 20 s, Phone Screen each round, home by itself each time):
  🟡 12/12 joined on the first look, link up and Phone Screen over it every round. Phone Wi-Fi off: 7.8 / 8.2 / 7.7 / 8.0
  / 8.2 / 8.2 s (median 8.1); Wi-Fi on, not joined: 7.9 / 10.4 / 7.9 / 8.2 / 8.1 / 7.9 s (median 8.0). All 12: median
  8.05 s (bar ≤ 8 s: misses by 0.05 s), worst 10.4 s (bar ≤ 15 s ✅). About 3 s of each join is the deliberate wait
  before the first look (`privnetFirstLook`); it was never needed today, so an A/B with a shorter wait is the next step.
  Found on the way (first set): after the owner picked home Wi-Fi mid-round, the Mac's stop went out on the dead
  session, the phone kept its network, and the next round's re-ask reused it with stale "Mac left" state (stopped 1 s
  in). Fixed in 0.4.157: stop over link + Bluetooth with the round's `rd`, phone ignores stops for other rounds and
  resets session state on a re-ask (PrivNetRulesTest +4). The second set ran on the fix with no stray stop.
- 12-12 late morning, A/B of the first-look wait (realme 0.4.162, cable out, 6 rounds each): 1 s, Wi-Fi on not
  joined: 8.5 / 14.0 / 7.3 / 7.3 / 7.2 / 7.3 (one miss); 2 s, Wi-Fi on not joined: 7.1 / 7.3 / 7.3 / 7.2 / 7.3 / 13.7
  (one miss); 2 s, Wi-Fi off: 7.5 / 7.3 / 7.6 / 7.2 / 7.3 / 7.3. ✅ At 2 s (now the default, da0392a), 12 rounds:
  median 7.3 s, worst 13.7 s. A miss costs one extra 10 s scan slot; it comes when the phone's network starts
  beaconing just after the first look.

**P1.6 Battery mode flipped to "optimised" after updates (item 10)**
- 12-13 evening (0.4.214): ✅ built, device check left: the phone restores the mode itself with Android's prompt when unlocked and the control switch is on, checks 1.5 s after an update; the Mac retries a request held back meanwhile ("Waiting for the phone (Android is holding Ferry back)"). Cause: Ferry's network held while optimised, not the process (12-13 13:11–13:13 log).
- 12-11 night: 🟡 built (`battery_mode` at session start, unlock and Ferry's screen; Mac Needs-you line with Show on Phone →
  `battery_setup`). Shown only when it was allowed once; no repeat logic needed: it is a status line, not a notification.
- Before: seen on the realme after an update and once after an idle hour (suspected realme).
- How: the phone checks `PowerManager.isIgnoringBatteryOptimizations` at every service start and after every update
  (`Updater.java` path); if it changed from allowed to optimised, the Mac shows one "Needs you" line with a "Show on phone"
  button that opens `ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` (already declared); never repeated within 24 h.
- Test: flip the setting on an emulator → one Mac line within 10 s; flip back → the line goes.

- 12-12 correction (re-check of the day's log): the realme DID flip to "optimised" after each update (04:43, 07:15,
  07:37, 07:45); Ferry put it back by itself at the next unlock, 2–4 min later ("background run allowed again"). In that
  window push wakes were slow (relay rounds at 07:46/07:47: 32 s and 60 s). 🟡 heals, but each update opens a gap.
- 12-12 afternoon: still flips after every update (16 times today; back 10 s to 13 min later, seen only at the next
  unlock or session). 0.4.181: while flipped, the phone looks again every 30 s for 15 min and logs the real gap, so
  the Mac's line clears as soon as Android restores it. Left: the gap numbers; whether Ferry can shorten it (it can't
  set the mode itself, only ask).
- 12-12 22:38 (0.4.188 update): flipped again; the 30 s re-check logged "allowed again after 540 s or less" and the
  Mac's line cleared by itself. First measured gap: ~9 min.
**P1.7 Phone Screen on a locked phone, PIN typed on the Mac (1.3)** — ✅ 12-12 (one minor bug open, below)
- Needs: owner break A; the owner types their own PIN on the Mac.
- Test: unlock works, the phone's screen stays dark, relocks when the window closes.
- 12-12 morning, realme 0.4.161, owner typed the PIN in the Mac's box: ✅ unlocked, screen stayed at its lowest
  backlight, picture 2 s after the unlock, relocked when the window closed. First try (0.4.160) found a bug: unlocked
  and touches worked but no picture (the phone's after-unlock share never ran on ColorOS); fixed both sides in 0.4.161.
  🐞 Minor, owner: "ship it with the next major fix": in the second before the phone reports unlocked, the Mac's box
  briefly says the PIN is wrong. 🟡 Fixed in f2867b6 (the box waits up to 6 s for the phone's answer); owner's look left.
  12-12 23:33 owner: unlocked, "kind of slow"; log: first try found no keypad (3 swipes 0.8 s apart), the second
  unlocked. 0.4.189: looks every 150 ms, swipes up to 5 times, answers on unlock → 23:43 ✅ first try, 11 s from
  the window to unlocked including typing; owner: "faster, no issues". No wrong-PIN flash seen either time.

**P1.8 Notification-access box on the real phone (step 5)** — ✅ done (R5: Android's box + one Allow on the realme).
- Re-run only if the step changes, or on the second phone inside P1.9.

**P1.9 Fresh install from scratch (never run)**
- Needs: second phone (D6) so the owner's phone is not unpaired.
- How: install from the GitHub APK like a stranger; pair; follow only what the screens say. Count taps, prompts, minutes,
  dead ends. Screens recorded by `ferry-shots` on the Mac only.
- Test: every feature works in ≤ 5 min, 0 dead ends, every prompt explained before it appears.
- 12-12 16:30–16:35 🟡 on an Android 16 virtual phone, 0.4.175, app data wiped, following only the screens (the Mac was
  not fresh; the APK went in by adb, not a browser download, so Android's restricted-settings block did not apply):
  open → Android's notification box (not explained first) → typed the Mac's address (the emulator can't see the Mac
  on the network) and the code → linked. Then the "reconnects by itself" box (explained) → Android's device search,
  which on the emulator ends in "turn Bluetooth on" → Cancel → Android's "run in background" box (dismissed; stays
  reachable under Extras). Notifications: 3 taps. Control switch: 4 taps. Setup about 4 minutes, 0 dead ends.
  Fixed after (0.4.177–178): no box at first open; after pairing Android's notification box, then the background box,
  one at a time (they had stacked), both named in the pair section first; checked on a fresh virtual phone.
  Still to do: the browser download (restricted settings), every feature once (P1.11), a fresh Mac.
  - Side finding: the control service is unhooked briefly by uiautomator's screen dump (test tooling only). Made the
    service's cleanup clear only its own copy, so a new copy bound before the old one is gone can't be lost.

**P1.10 Emulators: Android 13 and 14 (step 5 timer, step 3 keyring join and removal)**
- Needs: Mac load allowed; AVDs booted with `-wipe-data`; afterwards `unpair:` and `keyring:remove:` for the emulator ids.
- Test: box shows (13/16); keyring join one tap, removal refused ≤ 1 min (14).
- 12-12 15:05–15:20 ✅ on 0.4.169/170. Android 14: join = one tap + Add, same number both sides, linked ~1 s after
  Add; removal: an active link closes at once, a waiting phone is refused at its next try (52–54 s); rejoin makes a new
  key; "Forget every Mac" (security fix 5) drops trust, no retries in 60 s. Android 13: notification box on first
  open; join one tap, linked 1 s; auto-Allow (fix 1) pressed Ferry's own SMS box and left Camera's alone (still denied
  after 6 s; Camera's box came while no Ferry request was armed, so a foreign box during an armed Ferry ask is untested); Phone Screen with the control switch on: Start pressed, 60 fps target, Modify system settings switched on
  by Ferry and the screen dimmed (today's universal dim works beyond the realme); log export opens with version and
  Android header (its hidden names checked by the shared tests only, not read from the export). Fixed: removed/forgot phone showed no Pair/Join section (21d3857), used code left in the box
  (2d46d22), Phone Screen window carried over to a different phone and asked it to share (7ce86ac).
  12-12 16:00–16:15, Android 14 on 0.4.172→0.4.173:
  - "All files access" opened by itself on link (seen on 13 and 14). Fixed (f47cb26, owner: "Only when needed"): the
    Mac asks only while its Phone Files window is visible. Check: 0 asks on link; opening Phone files on the phone
    asked at once.
  - Updates were held while the realme's cable answer was pending, which a solo test never clears (why the CMF missed
    0.4.172). Fixed (bfab2f5): a pending cable answer holds an update for 12 s at most. Check: the test phone was sent
    the update 10 s after linking with the realme on the cable; it asked for "Install unknown apps" (one switch), then
    installed and restarted in 1 s. No confirm box came up, so fix 2's auto-press was not exercised (Android 14 lets
    an app update itself silently once allowed). Android 13 (16:25) the same, even with Ferry's installer of record set
    to another store. The CMF's real confirm box (08:17, Android 16, after fix 2 landed) was gone and the new version
    running 3 s later, but no "pressed" line survived the restart: ambiguous, not a pass. Fix 2 stays unexercised.
  - Log export read from the share preview: Mac and Wi-Fi names, addresses and ids hidden, but received file names on
    "file saved:" lines were not. Fixed in 0.4.174 (51e3218), same rule and vector on both sides.

**P1.11 Second maker and Android version: every feature once**
- Needs: second phone. Run the FEATURES-ON-SCREEN list both ways, Wi-Fi and Bluetooth, the private network (note: before
  Android 16 the system picks a 2.4 GHz band), the one switch with the restricted-settings detour.
- Test: each row pass/fail with the device named; any maker-specific fix goes behind an AOSP-first path.
- 12-12 midday, CMF Phone (Nothing A015, Android 16), installed as a new user would (APK link in Chrome; Play
  Protect blocked it until the owner turned it off), ~15 min. ✅ pairing with the Mac's code (the first 3 tries were
  refused by the battery-hour test door, not a Ferry fault); ✅ link over Wi-Fi, battery reading, push target; ✅ file
  Mac→phone 3 MB in 0.58 s; ✅ Bluetooth after the companion pairing; ✅ Phone Screen 14–39 fps, 30 ms frame age, but
  two Mac-side stalls of 3.7 s (felt as "super laggy": to fix); ✅ control over the cable (USB mouse/keyboard), faster
  than the realme's. ❌ phone→Mac clipboard with the control switch off (Android allows no background clipboard read).
  New-user UX findings (owner: "feels like a scam app"), for P5: Play Protect warning; notification access greyed out
  until "Allow restricted settings" (Ferry must explain before Android blocks it); with the control switch off the
  screen-share prompt came only as a notification and the Mac said nothing; owner's rule is no share prompt at all:
  only possible with the control switch on (it presses Start), so first-run setup must ask for the switch up front.

**P1.12 Calls and texts, both ways, between the owner's two phones**
- Needs: owner names both numbers; the owner places and answers on the second phone.
- Test: incoming call shows on the Mac; answer and decline from the Mac; dial from the Mac (Contacts tile); text in and
  reply from the Mac; text sent from the Messages window. Voice stays on the phone (1.13 wall).

- 12-12: ✅ dial from the Mac (owner's named number): the realme placed the call, voice on the phone as designed.
  Left: incoming answer/decline from the Mac, texts (owner names the words), after lunch.
**P1.13 Backlog left from the tally (ECOSYSTEM R3)** — (b) and (c) 🟡 built in 0.4.138 ((b): after an unlock, an invisible
  activity asks once, the helper presses Allow; never again after a refusal or a second off; rule host-tested in
  `PrivNetRulesTest`. (c): Ferry's own page with a fallback to the list). (a) needs the cable.
- 12-12 04:28 emulator Android 14, 0.4.149: (b) ✅ revoked → unlock → Ferry's ask screen, the helper pressed Allow,
  granted again (logged "back on"); (c) ✅ the step opens `Settings$NotificationAccessDetailsActivity` for Ferry.
  Realme half not run (it means revoking on the owner's phone).
- (a) turning the phone's Wi-Fi off ended the cable session for 2 s (suspected): reproduce once with the cable in.
- (b) Ferry regains its own "Allow notifications" when it was revoked, respecting a repeated off (once, then never).
- (c) open the exact Notification access page (`ACTION_NOTIFICATION_LISTENER_DETAIL_SETTINGS` with Ferry's component;
  fall back to the list page).
- Test: each on the realme and one emulator.

**P1.14 Cable day (USB-C to USB-C cable, 2026-12-13)**
- 3.6: 10 min idle, 10 mode changes, Wired Internet for an hour — no data drop.
- 3.4: cable overnight. 3.13: 8 cable mid-read cuts, relink ≤ 2 s. 3.26: File transfer picked during the cable link →
  Phone Files falls back to the link. Fast lane: 1 GB to the phone, hash identical. 3.9: cut loop for an hour, no decrypt error.
- If drops continue on the new cable, it is no longer "the cable": open a Ferry bug with the port logs.
- 12-13 09:32–09:43 IST, realme 0.4.194 on the USB-C cable, owner present: ⚠️ "fast lane 1 GB in 71 s (14 MB/s)"
  was WRONG: the phone was locked, the lane fell back and the copy went over the cable link. Read back 24 MB/s,
  sha256 identical (test file deleted both sides). ✅ 5 unplug/replug cuts and 2 File
  transfer picks: Wi-Fi took over within 1 s every time, no session lost; File transfer kept until unplug.
  ❌ cable back after a replug or after leaving File transfer: 4–14 s (bar ≤ 2 s). Causes in the log: the Mac polls
  USB every 5 s, then waits 2–7 s before the accessory switch, once "Failed to create IOUSBHostInterface". Fix in
  progress (IOKit matching notifications, cut the waits). Mode-change loop (10) and Wired Internet hour not run.
- **Rules for copies on the cable (owner's spec, 12-13; built in the lab, not yet tested on a device):**
  - **A. The person picked File transfer.** (as built 12-13, `CablePick`; replaces the 2-min `FilePickHold`)
    - Android carries the cable link (accessory) OR File transfer (MTP), never both: while the pick holds, Ferry's
      link runs over Wi-Fi/relay, and Ferry's copies use the file mode (Mac→phone sends of any size, Phone Files).
    - The pick holds until unplug (absent ≥ 3 s; shorter gaps are re-enumeration) or the phone leaves File transfer
      (Charging etc.). It survives a Mac relaunch (`usbUserPick`). **Owner decision pending:** hold vs return to the
      cable link after copies.
    - realme: "Charging" is file mode with data locked (USB broadcast `mtp` without `unlocked`), so the phone counts
      File transfer only with `unlocked` (0.4.199). The Mac infers a pick from the cable only with no link up.
    - A copy cut by the pick goes on over File transfer (resend waits 2.5 s for the pick message).
  - **F. The person chooses the lane (owner 12-13, replaces the automatic 300 MB rule in B and the D offer;
    0.4.202, `LaneAsk`).** A copy of 50 MB or more over the cable asks: Fast lane (~40 MB/s; the rest moves to
    Wi-Fi, or pauses with no Wi-Fi in common) or Cable link (~15 MB/s; everything stays). Fast lane: Ferry switches
    the phone itself where it can; when it can't, fails, or the files stay closed, it opens the phone's USB options,
    tells the person on the phone and the Mac to tap File transfer (and unlock / fingerprint), and waits 2 min. The
    cable link is used then only if the person picks it or nothing is tapped. Own tests 12-13 16:24–16:28: ✅ fast
    (auto) 40.8 MB/s, ✅ cable link 15.2 MB/s with no switching, ✅ person path: menu opened, no tap by Ferry, after
    the tap files open in ~1 s, 40.9 MB/s. Pick timing fix (0.4.201): 3/3 + 1 fast after, vs 4/9 slow before.
  - **B. Plugged in, no pick.** Everything runs on the cable link, files included. One exception, unchanged: files of 300 MB and up use the fast lane when the phone shares a Wi-Fi with the Mac.
  - **C. Wired Internet on.** The link runs over the tether.
    - With no session, the Mac wakes the phone on its tether address.
    - A Wi-Fi session gets `cable_ip` (the Mac's tether address), at most once a minute. The phone moves its session there if it is not on the cable accessory (`CableRoute`, `TetherMove`).
  - **D. Cable only, no Wi-Fi in common, a copy of 300 MB or more.**
    - It goes over the cable link, so the rest keeps working, and Needs you shows: "Copying over the cable link (about 14 MB/s) so everything else keeps working. Faster lane: about 3× faster, but other features pause until the copy ends."
    - It has a "Use the faster lane" button. That moves the copy to the phone's file mode, and the status says other features pause.
    - The cable link comes back when the copy ends or fails. It uses the fast lane's own path (`usb_files`); there is no new phone prompt.
  - **E. Wired Internet status.** While the tether is the Mac's primary route (State:/Network/Global/IPv4 PrimaryInterface equals the tether's utun), the menu bar icon becomes a cable and the menu says "Internet: from your phone over the cable". It is checked every 5 s and clears when the tether stops. 12-15: every second while on, with live ↓/↑ speed in the menu, the menu bar title and the window's Wired Internet tile; Wi-Fi stays joined on standby (owner decision, decision.md).
- 12-13 13:45–14:57 IST, own runs (sendfile hook, 1 GB test file, realme 0.4.199/0.4.200, owner present):
  - ✅ fast lane 1 GB in 26 s (41.3 / 40.8 / 40.5 MB/s, 3 runs) vs cable link 15.5 MB/s. realme runs USB 2.0 here.
  - Fixed on the way: update APK took the File transfer route into Download (never installed); a name already in
    Download sent the whole copy over the cable link; 3 resets in 1 s while leaving the link put realme back in
    Charging; the lane gave up 1 s before realme unlocked storage; an unpicked USB pop-up was left open.
  - ❌ open: twice file mode said "unlocked" but the Mac's MTP session listed no storage for 15–29 s (14:37, 14:44);
    once the phone's helper didn't find "File transfer" in realme's "Use USB for" pop-up for 20 s. Logging added
    (0.4.200 + 9015980); not yet reproduced with it. 14:42–14:51 results void: two test loops overlapped (my error).
- 12-12 22:16 (0.4.187, eb63d60): after a phone update over the cable the Mac reopens the cable instead of
  re-plugging: ✅ cable back in 1 s ("back after the update without a re-plug"; was 12 s on Wi-Fi every update).
- 12-12 17:59 (old cable, after the close-handler fix 9877f1a that re-enabled the Wi-Fi wake on a cable drop):
  `usbdrop` → the realme on Wi-Fi in 3 s, back on the cable when the 20 s hold ended; 1/1, no decrypt error.

**P1.15 Control switch heals itself (CONTINUITY 0.9)**
- 12-13 23:36, owner force-stopped Ferry in Settings: ✅ back by itself, linked on the relay 22 s later and direct 2 s after. Android also switched the control service off (on at 23:07, off after): Android turns an app's Accessibility switch off on force stop and no app may turn it back on, so the person toggles it once (Ferry lists it under "Needs you"). Heal-by-reinstall stays for the "on but not running" case.
- Now: 🟡 the phone reports its switch state and why the app last ended; the Mac reinstalls the same phone app once
  when the switch is on but the service is not running. Never seen healing on its own.
- Needs: owner OK (the test turns the control service off on the realme); daytime, phone idle.
- How: stop the service the way Android does (force-stop from Settings, done by the owner); watch the Mac log for the
  20 s second look and the reinstall; the phone's service must come back without a tap.
- Test: service running again ≤ 60 s, 3/3; if the restricted-settings screen appears, record it (sideload only).
- If it fails: the Mac's "Needs you" line must say exactly what to tap (P5.4), never fail silently.
- 12-12, realme Android 16, owner force-stopped Ferry: the app was back in 2 s, but Android turned the Accessibility
  switch itself off (setup line: "its switch in Settings is off"), so no app can heal it: the "service down, switch on"
  case this item heals does not happen on this phone. The fallback holds: Phone Screen and the PIN box said "Turn on
  Ferry: use from Mac on the phone first". 🟡 heal unproven (other makers may keep the switch on: CMF, P1.11).

**P1.16 Clipboard leftovers (CONTINUITY 1.5)**
- Now: 🟡 a Mac picture pasted inside a phone app, and a file copied on the phone reaching the Mac, never seen.
- Needs: owner's hand on the phone (≈ 2 min), with a test picture and test file the agent created (no personal content).
- Test: picture pastes intact in the phone's notes app; a file copied in the phone's Files app arrives on the Mac via
  the tile, hash identical. Delete both test files by exact name after.
- 12-12, realme 0.4.161, owner's hand: ✅ the Mac's test picture (64 KB) reached the phone clipboard in < 1 s and
  pasted in a note; the Files app's "Copy" is a folder copy (not the clipboard) on ColorOS, as on most file managers,
  so the route for a file is Share → Ferry: arrived on the Mac with an identical SHA-256. Test files deleted both sides.

**P1.17 Ferry running after a Mac restart (D9)**
- 12-13 23:40 restart (owner): ✅ booted 18:10:49Z, Ferry started at login with no window at 18:11:15 (26 s), the realme (mobile data) linked over the relay at 18:11:43 (54 s from boot) and direct at 18:11:46.
- Now: 🟡 built 12-11 night (D9 yes): `SMAppService.mainApp` registered once on the first launch from /Applications
  (never a test build; never re-added after the person turns it off), menu switch "Open Ferry at Login", no window when
  launched at login (old Apple-event flag, or login item on and < 15 min since boot). Not deployed (deploying would also
  update the phone during the P1.1 nights). Found 12-11 night: Ferry is not a login item, so a restart leaves the phone unreachable until it is opened.
- Needs: D9. How: `SMAppService.mainApp.register()` behind a menu switch, on by default; at login FERRY_QUIET behaviour
  (no window). Test: restart the Mac; `session open` within 60 s of the desktop appearing, no window.

- 12-12 restart: ✅ Ferry started by itself (login item) ~1 min after boot and took the cable; link timing not
  measurable (a login start kept no log). Since 22e076d/924f216 Ferry keeps ~/Library/Logs/Ferry/ferry.log, so the
  next ordinary restart gives the number. Owner declined a second restart today.
**P1.18 Payments keep working (D10)** — 🟡 built 12-11 night (0.4.139+): control switch is an optional extra; payment
  pause verified on the Android 14 emulator with a test bank app (pauses ≈ 0.6 s after it opens, quiet notification,
  back on → "back on after a payment pause", notification gone); the Mac is told "paused" (also after a reconnect);
  updates already ask Android for no user action. Left: the owner sees it once with a real UPI app on the realme.
- 12-12: ✅ payment pause fired for real on the realme (owner opened a UPI app, 07:54); ✅ with the switch off, a phone
  update (0.4.162) installed by itself in 12 s, no tap; back on from the notification after the payment.
- 12-12 14:27: ✅ second real payment (owner confirmed): the pause fired on 0.4.168. Left on for 40 min after, through
  two updates. Owner: it should come back on by itself after paying. Android lets only the person enable an
  Accessibility service (the same rule payment apps rely on), so 0.4.172 makes the way back sure and short: the
  reminder is re-posted at the next unlock when an app update dropped it (emulator: update → 0 reminders, unlock → 1),
  and the phone and Mac both name the one-gesture way (Android's Accessibility shortcut set to Ferry: hold both
  volume keys).
- 12-12 19:27 (owner out, Mac asleep, 0.4.184): ✅ third real payment pause, logged and reported to the Mac at the next
  link.
- Now: 🔴 owner, 12-11: UPI apps block payments while Ferry's control switch is on, so people switch it off and lose
  control features. How: (1) audit every `FerryInput` use and give each core feature a path without it; (2) payment
  pause in `FerryInput` (known UPI and bank apps → `disableSelf()`, Mac told, one phone notification "Turn control back
  on" opening Ferry's own Accessibility page); (3) `PackageInstaller` sessions with `setRequireUserAction(NOT_REQUIRED)`
  and `UPDATE_PACKAGES_WITHOUT_USER_ACTION` so updates need no helper once Ferry installed itself.
- Test: with the switch off, every row of FEATURES-ON-SCREEN that needs no control works; opening a payment app on the
  emulator turns the service off within 1 s and shows the notification; an update installs with the switch off.

### Phase 2 — Fix and harden from Phase 1 (nobody, then re-test)
- **P2.1** Every Phase 1 failure gets a fix with a host test where possible (`ferry-harness` for Mac state machines,
  `android/test/*Test.java` for phone rules), then the same Phase 1 test again on the same device.
- **P2.2** One phone update for all phone fixes (rule 0.2.3), cable tests first.
- **P2.3** Tally update in ECOSYSTEM-PLAN with R-rows; push after localci.
  - 12-14: ✅ R24–R28 added (no-Google wake, force stop, Mac restart, false locks, 2.0.0 design); localci passed at b4fbd08.
- Exit: every Phase 1 bar met on the realme, the second phone and the emulators, or a named wall.

### Phase 3 — Relay: no shared Wi-Fi without leaving it, and far apart (needs D1; ~45 h with P3.5 required)

**P3.1 Spike: can the phone receive FCM without Gradle?** (nobody, 4 h) — 🟡 build half PASSED 12-11 night (docs/P3.1-SPIKE.md):
  firebase-messaging 26.0.3 + 77 required artifacts (9.5 MB download, Google Maven + Maven Central) compile and dex with
  bare SDK tools; APK +2.8 MB with plain d8 (fails), **+567 KB with R8** using the libraries' own keep rules (passes
  ≤ 1 MB). Manifest merged by hand (re-check at every Firebase update). Left: a token on the realme (needs D1's
  google-services.json values), cold start, and the choice of R8 for release builds (lab patch kept outside the repo).
- Now: the phone app builds with bare SDK tools; the Firebase SDK is a set of AAR libraries with dependencies.
  Whether FCM works without them is unknown (the old raw registration intents are not documented any more).
- How: in a lab branch, unpack `firebase-messaging` and its required AARs into `android/libs`, extend `build.sh` (aapt2
  for their resources, javac/d8 for their classes); measure APK size and cold-start; register a token on the realme.
- Test: a token is issued; APK growth recorded. Pass: ≤ 1 MB added (phone budget 7–8 MB).
- If it fails or is too big: UnifiedPush only, plus "far apart works while Ferry's notification is showing" (P3.6).

**P3.2 Relay Worker (Cloudflare, free plan)** (account per D1; 12 h) — 🟡 12-11 night: room id and auth token
  derivation on Mac and phone with matching vectors (`RelayToken.swift` / `.java`, harness + `RelayTokenTest`);
  `relay/` Worker + Durable Object written, syntax-checked only (no npm install); untested and undeployed until D1.
  Open for P3.4: held frames sealed with old session keys after a wake; no end-to-end ack; idle-room expiry and room
  spam on the free plan; confirm at deploy that no Cloudflare log keeps the path (it holds the room id).
- How: new folder `relay/` in the repo (TypeScript Worker + one Durable Object per paired pair, keyed by a room id
  derived from the pairing secret, never the pair's id or a name). WebSocket with hibernation; holds sealed frames up to 60 s for a peer that is waking.
  The Mac keeps one outbound WebSocket only while it has no local link to the phone; the phone connects only when woken
  or when its local links are all gone. Message format: the link's existing frames, sealed with the existing session keys.
  Scope since 4.2: wake, address exchange for P3.5, and small sealed items (clipboard text, notifications, a text
  reply) only when no direct path forms; never files or Phone Screen.
- Security: the Worker authenticates each side with a token derived from the pairing secret (HKDF labels
  "ferry-relay-room" for the room id, "ferry-relay-auth" for the token; the room pins the token's hash on first use and
  compares in constant time), stores nothing after delivery, logs no payload (LINK-PROTOCOL "Relay auth").
- Test: Mac and phone exchange a clipboard frame through the Worker with local links forced closed (`door:`), ≤ 1 s
  round trip from home Wi-Fi; Worker logs show only sizes.

**P3.3 Push wake (FCM via the Worker)** (after P3.1, P3.2; 6 h) — 🟡 built 12-11/12 night: github build carries the FCM
  receiver (Firebase settings from gitignored push.properties), Push.start at service start, push_token every session;
  Worker /v1/push + /v1/wake (RS256 via WebCrypto, `node relay/test/wake.mjs` 57/57); the Mac registers the target and
  asks for a wake when it opens a room (≤ 1 per 10 min). Left: D1 (accounts, FCM_SA_JSON), the Doze test, 7-day demotion check.
- How: the Mac asks the Worker "wake my phone" (authenticated as in P3.2); the Worker holds the FCM service-account key
  as a secret and sends a high-priority message with only an opaque token. The phone starts its foreground service,
  connects to the relay. Open question for P3.1: FCM demotes high-priority messages that lead to no visible
  notification (judged over 7 days, research report), but decision 12-06 forbids repeated notifications. First try:
  the wake updates Ferry's existing ongoing service notification ("Connected to your Mac") instead of posting a new one;
  measure over 7 days whether wakes stay high priority. If they are demoted, the owner decides between a short visible
  notice and slower wakes.
- Test: phone in deep Doze (screen off 30+ min, unplugged), on mobile data: wake → relay link ≤ 10 s, 10/10.

- 12-12, realme 0.4.163 + relay redeploy (Cloudflare, Firebase FCM): Wi-Fi and cable refused, relay wake sent 07:15:54,
  phone "push: wake (fcm)" ~1 s later, relay session 07:16:00 (6 s; was 45 s before the fix: a stale hello held by the
  relay broke the handshake, "phone auth failed", and the woken phone gave up after 8 s). ✅ wake → link in 6 s.
  Re-check: that 6 s pass was luck (the Mac's room opened 4 s after the wake); the phone's 25 s wait only covered the
  relay's opening reply, not the handshake. Fixed in 0.4.165 (c53e333). Then 3/3 with Wi-Fi and cable refused, battery
  allowed: wake → link 9 s (room 7 s after the wake), 6 s, 13 s (room 11 s after the wake: this morning's failing case).
**P3.4 Ladder integration** (8 h) — 🟡 built 12-11 night and run on the realme through a LAN stand-in relay
  (`FERRY_STUBRELAY`, hook `relay:<url>`, `door:180`): door closed → relay session in 8 s; a request/answer over it;
  door open → the cable replaced the relay at once. Relay sessions ping every 5 min (frame quota); phone relay tries
  back off 30 s → 30 min (push resets); hand-overs under one lock; relay never replaces nearby. Left: the Wi-Fi way back
  (nearby probe) with no cable, the mobile-data test of the bar once D1 exists.
  12-12: Phone Screen / big files rule built both sides (FarGuard, 0.4.182): over the relay they wait (Mac files queue
  and go when a local link comes; copied files and the phone's shares are refused with what to do); over direct only
  with the new menu opt-in "Phone Screen and Big Files over Mobile Data" (off; cost shown). Tested: the decision
  table both sides; wiring compile-only until the live check. Not guarded yet: Phone Files, big Recent Photos videos.
  12-12 22:20–22:45 owner check on the realme over the real relay (door: cable and Wi-Fi refused): ✅ clipboard both
  ways (Mac→phone 2 s), a notification, a small file, Messages window, Ring (ringing in 1 s) — owner: "all worked";
  ✅ Mac and phone status lines clear (owner). Found and fixed: the hold note was covered by the 0.6 s start note
  (0.4.188), the phone's tile toast cut to 2 lines (now a box), USB control switched on for a held window and the relay
  session dropped 6 s later (now off while held; the next two held windows kept the relay up), the note named a menu
  setting the owner couldn't find (now a button that also turns the direct path on), its text centring lost on a click.
  22:51 button → direct path (owner): first try "the phone did not dial", retry 2 min later (now 15 s, doubling), then
  up in 2.8 s (IPv6 local); Phone Screen over direct, no share prompt: ✅ works but 🐞 laggy (owner): phone sent 4.9
  Mbit/s into a 4 Mbit/s cap; frame age 166 ms median, 888 ms p95 (Wi-Fi ~55 ms). DirectStream has no latency bound
  for video: with the helper (bounded video queue / back-pressure to the encoder).
- How: `LinkController` gains a relay session kind beside usb/wifi; it is used only when no local link exists; a local
  link replaces it at once (the way Wi-Fi replaces a stale cable session today). Phone Screen and files > 20 MB stay on
  local links by default; far apart they may use a direct path (P3.5) only if the person turns on "Phone Screen and
  big files over mobile data" (off by default, with the data cost shown); never the relay.
- Test (at home, no travel needed): phone on mobile data with its Wi-Fi off, Mac on home Wi-Fi: copy both ways ≤ 3 s,
  notification ≤ 3 s, a text reply ≤ 5 s (direct path or mailbox), a 10 MB file over a direct path only (skipped and
  logged if none forms); then turn the phone's Wi-Fi back on: link moves to LAN ≤ 5 s.

**P3.5 Direct path before relay** (required since 4.2; 12 h)
- Why: at ₹0 the project's relay can carry wakes and address exchange for everyone, but not everyone's data. Data
  must go straight between the devices whenever the networks allow it.
- How: after the wake, both sides send their addresses through the Worker: IPv6 addresses, plus the public IPv4
  address and port learned from free STUN (`stun.cloudflare.com`). Both then send UDP to each other at the same time
  (hole punching) and run the link's existing sealed frames over it (QUIC or the link's own framing over UDP); try
  for 2 s, then fall back to the sealed mailbox for small items only. Phone Screen and big files far apart stay off
  unless the person opts in (P3.4); with no direct path, the Mac says so instead of relaying them.
- Test: record how often a direct path forms on the owner's carrier and home router, and on a second carrier
  (P1.12's phone, if the owner chooses); success rate and setup time are logged per network, never names.
- Pass: direct path ≤ 3 s when it forms; fallback never slower than without P3.5.
- 12-12 🟡 part 1 built (ecc19a9, not wired): STUN client, candidate list and an authenticated hole punch on one UDP
  socket, Mac and phone byte-compatible (shared vectors; harness 1021 checks, DirectPathTest 67; a Swift-against-Java
  punch on loopback IPv4/IPv6 won in 0–3 ms). Design and wiring steps: docs/P3.5-DIRECT.md. Left: relay frames need
  their class (today all class 2) before offers can ride them; the phone's STUN name lookup; the reliable sealed stream
  over the socket; wiring in LinkController / LinkService; then the real-network test above.
- 12-12 🟡 part 2 built (649534d, off by default: Mac UserDefaults / phone pref `directPath`; test hook `direct:on|off`
  sets both): class-1 relay notes for offer/answer, the phone's STUN lookup, a reliable sealed UDP stream (SACK, loss
  detection, AIMD, keepalive), and the wiring (a direct session parks the relay one as its fallback). Loopback: harness
  1101 checks, DirectStreamTest 56, Swift↔Java 5 MB each way at 10 % loss, hashes equal.
  Live on the realme (0.4.176, home network, nearby link closed by `door:`; relay = the real Worker): direct path up in
  1.1–2.0 s after the relay link, 3/3; round trips 13–115 ms (relay: 0.7–1.8 s). Fallback when the direct path ends:
  first try the phone went back to the relay and the Mac didn't (its close handler lost the session, also breaking the
  cable-drop Wi-Fi wake, which never fired); fixed (9877f1a), then both sides back on the relay in < 1 s.
  12-12 17:33–17:45, realme on mobile data (owner turned Wi-Fi off; it came back on Wi-Fi at 17:45), Mac at home: a
  direct path formed in 1.5 s; round trips 76–166 ms (relay 515–1082 ms); cut → both back on the relay in < 1 s. Which
  address kind won (IPv4 public vs IPv6) was not logged then; now it is (no addresses), so the next run says whether it
  was a punch through the carrier's NAT. Found: the phone listened for offers only if its switch was on when its relay
  link opened, and the Mac never tried again after a loss. Built in 0.4.179, not yet exercised on a device: the phone
  checks the switch per offer; the Mac retries from relayTick (1 min doubling to 15 min, reset on a win or new session).
  🐞 Open, blocks turning the switch on by default ("fallback never slower"): 4 times today (11:17, 11:23, 11:29,
  12:06 UTC), a relay relink right after a cut got "bad hello" on the Mac and "short frame" on the phone, costing
  13–20 s. Likely the relay's held frames of the old session reaching the new one (hold.js keeps them for a
  reconnecting side). Affects plain relay relinks too (P3.4), not only direct.
  🟡 Fixed in 4cb12f4 (Mac) + 85db45b/4d28d6f (phone, 0.4.180–181): both sides skip frames before the other's handshake
  frame (≤ 1000, logged once), on the relay and the cable; a handshake frame on the phone's old relay session ends it
  as "the Mac started a new relay session". Harness and host tests fail without the fix.
  🐞 STILL OPEN, live 12-12 evening: relinks are SLOWER than the 13–20 s baseline. 0.4.180: hung (old phone session
  never ended). 0.4.183 (stale frame on first skip): 34/29/62 s. 0.4.184 (stale at room open, handshaking room kept):
  25/62/32 s, with "handshake timeout" after a skipped leftover. Unexplained: what the phone does between "ended this
  relay session" and its next hello (30 s backoff? auth failure on a held old reply?); the 6–8 s from close to room
  open; whether a pre-0.4.180 phone (CMF 0.4.171) fails on {"stale":1}. Next: read the phone's lines per round on an
  emulator over the real relay; target < 10 s or revert the series to the baseline.
  Found (round 2 phone lines): the phone's next relay try is booked when a try STARTS (relayWait, 30 s+), so after a
  short session it sat out the rest; 0.4.186: a relay session that was up ending → next relay try at once.
  0.4.186 live: 19/29/17/75 s (handshake timeouts left). 0.4.187 (Mac: new room 1 s after a close, handshake +15 s
  once after a skipped leftover; phone: 25 s wait right after a relay session; stale at room open only after a relay
  session that just ended): ✅ 14/18/16/13 s, 4/4, no timeouts, no bad hello — inside the old 13–20 s, and steady.
  Left: under 10 s (the phone still tries Wi-Fi first, then connects TLS); the bar for default-on direct is met.
- 12-12 evening: Mac asleep 19:11–21:51 with the phone away: the phone's relay tries (every 10–35 min) found no room,
  as designed (a sleeping Mac links nothing); it relinked on Wi-Fi the moment the Mac woke.
  Left: more networks and carriers (success rate per network); the decisions in
  docs/P3.5-DIRECT.md (keep the relay parked, retry rule, timeouts, big files and Phone Screen over direct).

**P3.6 Phones without Play services** (4 h) — 🟡 built 12-11/12 night: UnifiedPushReceiver (no library, token-checked,
- 12-13 night: ✅ on an Android 14 emulator with no Google services, F-Droid build + ntfy 1.25.2: relay wake → ntfy → Ferry in ~1 s ("push: wake (unifiedpush)"). The link also survives deep Doze (2.5 min) and Android restarts a killed Ferry in 2 s. Fixed: a first ask missed while ntfy was not running is re-sent on every link try (0.4.216; got the address 1 s after ntfy started).
  https endpoints only) in both builds. Left: emulator test with a distributor app (needs a download: owner OK), the
  connector's extra names checked against the spec, distributor chosen by the person (review: any app declaring the action is picked).
- How: UnifiedPush receiver (distributor app chosen by the user) as an alternative wake; if none, far apart is shown
  as unavailable instead of holding a battery-costly socket.
- Test: an emulator image without Play services + ntfy app: wake ≤ 15 s.

**P3.7 Free-tier watch** (2 h) — 🟡 12-11 night: relay/src/policy.js (1-byte class prefix; shed mailbox at 70 %,
- 12-13 night: ✅ live meter read from the owner's dashboard (last 24 h, a heavy test day): 271 requests (0.3 % of the 100,000/day free cap), 0 errors, CPU P50 2.05 ms / P99 4.76 ms (free cap 10 ms), memory 1.6 MB. Subrequests: 39 FCM sends, 37 Google token fetches (the token is fetched almost every wake: cache it, about 55 ms saved per wake), 1 ntfy. Durable Object usage not on that page.
- 12-13 23:28: token now kept in the Meter's storage (53b3e37), deployed to the project relay; a test wake right after: "sent" and the realme got "push: wake (fcm)" in 2 s.
  address exchange 85 %, wakes and connections 97 %; 2,000 frames per room a day; close 4429 "far apart is busy today;
  nearby works"); one Meter Durable Object, batched writes, ≈ 7 % overhead; `node relay/test/load.mjs` passes. Live check waits for D1.
- How: the Worker counts requests per day; at 70 % of the free cap it rejects new non-essential frames (clipboard
  images) first; a public status line in the README says what happens at the cap.
- Test: a load script shows the shedding order.
- Budget (research report, Cloudflare pricing page 2026-11): 100,000 requests/day per account; incoming WebSocket
  messages count 20 to 1, outgoing are free. A far-apart session that goes direct (P3.5) costs about 5–10 requests
  (wake, address exchange, close), so one free account carries roughly 10,000–20,000 far-apart sessions a day
  (estimate, to be measured in P3.4). Add the Mac's standing WebSocket while it is away from the phone: each
  reconnect after sleep or a network change is a request (estimate 5–20 a day per away Mac). Durable Objects on the
  free plan also cap active time at 13,000 GB-s a day (about 29 hours of one object awake, at 128 MB), so the
  objects must hibernate between messages; over any free limit, that operation fails with an error, not a bill
  (Cloudflare Durable Objects pricing page). Nearby use costs no requests at all. Rules: relay only when no local link
  exists (already the rule), a per-pair daily quota in the Durable Object, never a paid plan (4.2 rule 1), and the
  "deploy your own" path below. Cloudflare's open-source credits (Project Alexandria) are applied for when Ferry
  has users; they are free, not money.
- At the cap, in order: refuse mailbox items for the rest of the day (the Mac shows "far apart is busy today; nearby
  works; run your own relay in 5 minutes"), then refuse new address exchanges; wakes stay last. One account per
  project: never split traffic across extra accounts to get around a limit (against the provider's terms).

**P3.8 Deploy-your-own relay** (4 h; zero budget, MASTER-PLAN 4.1) — 🟡 12-11 night: relay/README "Deploy your own"
- 12-13 evening: ✅ a second free Cloudflare account (owner's) runs the relay; the realme on mobile data linked through it (14:12:40, then direct in 3 s) and back on the project relay (14:15:06). Fixed on the way: wakes and the push target stay on the project relay (0.4.215, `wake:` hook); a relay change ends sessions on the old relay on both sides; README: register a workers.dev subdomain first.
  in 5 steps (button TODO); the Mac's "Relay address" setting comes with P3.4; second-account test waits for D1.
- How: `relay/README.md` with a "Deploy to Cloudflare" button and a 5-step guide; the Mac app's settings take a relay
  URL; the wake-push part stays on the project's Worker (it holds the FCM key, which cannot be shared), the data part
  can be anyone's.
- Test: a second free Cloudflare account (owner's choice) runs the relay; P3.4's test passes through it.

**P3.9 Two phone builds: with and without Google's push library** (4 h; after P3.1) — ✅ 12-12: `FERRY_FLAVOR=github|fdroid`;
  fdroid has 0 Google/androidx/kotlin classes (android/push/check-fdroid.sh in CI and localci); same package and key;
  fdroid 185 KB, github 909 KB with FCM (R8, -dontoptimize); a checkout without the libraries builds without FCM.
- How: `build.sh` flag: the GitHub build includes the FCM receiver; the F-Droid build leaves it out and wakes only
  through UnifiedPush (F-Droid forbids non-free libraries). Same source, same features otherwise.
- Test: both build in localci; the F-Droid build contains no Google classes (`dexdump | grep -c com.google` = 0).

### Phase 4 — Features past parity (after Phase 2)

**P4.1 Universal Control polish (3.17)** — the pointer crossing already exists (1.17, `UniversalControl.swift`).
- Needs: P2; owner's hands for the feel check.
- How: (a) scroll: the phone reports whether a scroll moved anything; the drag-scroll fallback (0.4.96) becomes the
  default where wheel notches move nothing; (b) crossing: no visible jump, pointer appears at the same height within one
  frame; (c) over Wi-Fi, not only the cable's USB mouse (AOA HID): the accessibility pointer path; (d) a real keyboard
  typed by hand (never tried).
- Test: 10/10 crossings both ways, 10/10 scrolls move the page, typing 50 characters without loss, on the cable and Wi-Fi.
- If it fails: log the event path (`UsbHid.swift` vs gesture path) before changing timing.
- 12-12 afternoon, owner on the CMF and the realme (0.4.167–0.4.168): owner found the landing spot, speed, scroll,
  landscape and "not clear when it is on the Mac or the phone" off. Done: two-finger scroll is one finger dragging on
  the phone in every direction (was a USB wheel: no sideways, home pages turned the wrong way, macOS coasting sent
  616 notches in 17 s), the finger follows the fingers whatever the Mac's scroll setting (Phone Screen too); pointer
  speed-up learned per phone (CMF 2.3, realme ~8 px per unit; one Mac-wide value before); the phone tells the Mac when
  it turns (landscape); the Mac's cursor moves at once on return (macOS ignored it 0.25 s after the warp: "trackpad
  feels laggy"); the Mac's right edge glows while pushing and stays lit with the phone's name while the mouse is
  there, the phone's left edge glows as the way back; no bounce back for 0.7 s; the USB mouse stays plugged 2 min so
  the next crossing starts where the pointer left (no flight from the phone's middle). **Owner on the realme: "so
  good".** Left: the 10/10 counts; the CMF on 0.4.168; Android's pointer acceleration still makes speed approximate.
  12-12 23:25 realme 0.4.188, owner: "really good"; the log shows 2 round trips (each "on"/"off"), scrolling 115
  and 98 events, all moved. Owner reported done after them, so the 10/10 count is 2/2 logged.

**P4.2 Handoff Mac→phone** — 🟡 built 12-11 night: menu "Open <browser> Page on Phone" for the browser used last
  (Safari, Chrome, Brave, Edge, Vivaldi, Arc; AppleScript reads only the address, only on the click; macOS asks once
  per browser), `open_url` → phone opens it via the background-open path or a tap-to-open notification; addresses
  never logged; hook `openurl`. Left: the 10/10 test (realme tonight, second phone later).
  12-12 23:28 realme 0.4.188: ✅ 10/10 (`openurl` × 10, 8 s apart): "open url: opened in the browser" 10 times.
- Needs: P2. How: a menu and share item "Open on phone" for the frontmost browser page on the Mac
  (`NSWorkspace`/browser scripting, read only the URL); the phone posts a tap-to-open notification (Android blocks
  background activity starts) that opens `ACTION_VIEW`.
- Test: 10/10 pages open on the realme and the second phone. If it fails: fall back to sending the link as a clip.

**P4.3 Phone→Mac copy with fewer taps**
- 12-12: the ongoing notification already carries "Send clipboard to Mac" whenever linked (LinkService notification
  builder); left is the owner's 10-copy timing on the realme.
  12-12 23:27 realme, owner: "it works… it passes" (Mac log: the phone's copy pulled and received).
- Needs: P2. How: keep the tile and share; add an action "Send copy to Mac" on Ferry's ongoing notification while
  Ferry is in front and a copy is detected (Android allows the read only then).
- Test: 10/10 copies arrive ≤ 2 s. If it fails: the tile stays the path; document it.

**P4.4 Resumable files across link changes and the relay**
- 12-13 evening: ✅ over mobile data (direct path): 20 MB cut at 11 MB resumed and identical by SHA-256; the phone hears the cut in 2 s (was 31 s: a lingering direct close was freed before it went out, fixed 45b478c).
- 12-12 night: 🟡 built both ways (0.4.146): every send has a resume id (`rid`); a cut-off half file is kept
  15 min (Mac: hidden `.part`; phone: pending download); a re-send asks `file_q`, gets `file_have`, continues with
  `from`. Old peers don't answer in 10 s → from 0 as before.
- 12-12 04:16 realme 0.4.148 (`kit/resumetest.sh`, 200 MB Mac→phone, cut at 2–3 s ≈ 15–25 %): **5/5 resumed, hash
  identical**, 0 decrypt lines (3 same-link cuts, 2 cable→Wi-Fi; handovers resume twice). Fixed on the way: the
  phone's orphan sweep ran on every cable retry and deleted halves and Wi-Fi downloads in progress; handover left the
  old stream open; `file_bad` replaces silent loss. Left: Wi-Fi→relay pair and phone→Mac direction on a device.
  12-12 23:44 realme 0.4.189: 200 MB Mac→phone cut at 2 s by the door (cable+Wi-Fi refused): half kept on the phone
  (30 MB), the send held on the relay (P3.4), sent when the door opened — ✅ identical, but 🐞 whole again (the held
  send lost its resume id) → fixed in 2c0f91c. 23:58 phone→Mac (owner's share) cut at 13 MB: ✅ "resuming at
  13369344", sha256 identical.
- Needs: P3.4. How: extend the `.ferry-part-` scheme (3.24) to resume from the last confirmed offset instead of
  re-sending. Test: cut at 50 % on each link pair (cable→Wi-Fi, Wi-Fi→relay), resume, hash identical, 5/5.

**P4.5 Messages window quality (owner complaint)**
- Needs: owner names what is poor (agents never open messages). How: changes in `MessagesWindow.swift` only after the
  owner's list. Test: owner sign-off.

**P4.6 Lock when the phone leaves (1.20)**
- 12-13 night: three false locks found in the log and fixed (0.4.216, WalkAwayHold, harness): a phone plugged into the Mac with a stuck cable link (21:40), a one-phone test, another paired phone turned away nearby in the last 90 s.
- Needs: owner walking away with the phone. How: re-run the BLE distance lock with the rotating token.
- Test: 5/5 walk-aways lock ≤ 30 s; 0 false locks in 1 h at the desk. If false locks: raise the threshold, never
  shorten the delay.
- 12-13 morning, realme 0.4.193, owner walking freely (owner: enough rounds, "it works"): ✅ 2/2 locked 30 s and 35 s
  after "phone seems far"; 0 false locks while at the desk. Found on the way: (a) the phone's Bluetooth was off and the
  lock silently never fired; (b) after Bluetooth came on the Mac heard the phone only after a relink; (c) the fixed
  300 s gap after a lock left the Mac unlocked if the owner came back, unlocked and left again within 5 min. (c) fixed
  in 7d7703b (re-arms when the phone reads near again; live: "armed" logged at the owner's return); (a)+(b) fixed in
  ea3b9a0 (0.4.194, presence_state line on both sides, beacon restarts on Bluetooth on), not yet on the phone. The lock
  stays on for daily use.

**P4.7 Quick Share both ways (1.6)**
- Needs: another Android with Quick Share (the second phone). Test: 10/10 each way, files identical.

**P4.8 Wi-Fi password sharing Mac→phone (1.21)**
- Needs: owner OK (adds a network to the phone). Test: Android's "Save network?" pressed, network saved, Mac told.

**P4.9 Phone as extra Mac screen** ❓D7
- Needs: D7 = yes; Phases 1–3 done. How: `CGVirtualDisplay` (private, 17 symbols present on macOS 27.2) →
  ScreenCaptureKit → VideoToolbox encode → phone `MediaCodec` decode; behind a switch, off by default.
- Test: 30 fps, ≤ 80 ms, survives Mac sleep; falls back cleanly if the private API is missing.

**P4.10 Phone mic on the Mac** ❓D4
- Needs: D4 = yes. How: audio server plug-in installed once with the Mac password + phone mic stream (1.11).
- Test: a call app on the Mac picks "Ferry Phone Mic"; 10 min without dropouts.

**P4.11 Phone Screen feel (owner: "laggier than before")**
- 12-13 night: owner accepts ~30 fps over mobile data as usable; no change wanted.
- 12-13 23:30 owner session over mobile data (direct path, rtt ~90 ms): only 20–27 fps, frame age p95 380–575 ms; the encoder paused 8 times in 20 s on "frames queued 150–166 ms" while the path delivered 2.5–4.7 Mbit/s against a 1.5–2.1 Mbit/s target. The 150 ms pause line (VideoGate.HIGH_MS) looks too tight for a ~90 ms mobile path: look at it with a longer run. Owner found it fine.
- Needs: nobody for measurement; owner for the feel check. How: measure fps and frame age on the cable, LAN and private
  network on the current build with `mirrorsnap`/Mac log; compare with the 72–90 fps of 12-07 (0b); check the frame-rate
  rule against the real phone (lessons: an emulator-tuned rule once capped it to 15 fps).
- Test: bars of section 2 on all three links. If it fails: bisect between builds before changing the encoder
  (realtime priority and repeat-frame are already set in `MirrorService.java`).
- 12-12 CMF (0.4.165, Wi-Fi): 19–36 fps, frame age 33 ms median, 58 ms p95; the encoder 23 ms median. Owner: "a low
  grade screen recording", no dimming, red sharing dot stays after ✕, two share boxes. Fixed in 0.4.166: 16 Mbit/s on
  Wi-Fi and the cable (was 6), 4 on the relay, changed in place when the link moves; frame rate aims at the Mac's
  screen (this Mac: 60 Hz; up to 120 on ProMotion when the encoder can, never below 60); ✕ ends sharing (pause kept
  only for link drops, 1 min); no rebuild of the share screen when a cable's keyboard/mouse attaches (configChanges);
  "Modify system settings" asked once when first needed (no step ever asked for it, so new phones never dimmed).
  Left: the owner's look at sharpness and the dot on the CMF.
- The CMF's morning stalls (p95 479 ms and 1395 ms) came in the 10 s after "usb control: on" twice out of 5; the other
  3 (incl. both this afternoon) were 53–70 ms p95, and StallWatch logged no Mac stall all day. Not reproduced: watch
  the first CMF session on 0.4.166+ before changing anything.

**P4.12 Recent Photos (1.22)**
- Needs: the owner opens it first (agents never look at photos). Test: owner confirms the 24 newest show and one
  opens on the Mac.
- 12-13 morning, realme 0.4.193: ✅ owner: "the photos are shown" (newest first).

### Phase 5 — UX: the easiest pair on any Mac and any Android
Bars are counted on the fresh-install test (P1.9) by a first-time user and on `ferry-shots` renders. Every P5 item
needs P2 done; agents render screens with `ferry-shots` (never pop windows on the owner's Mac); the owner judges in P5.7.

**P5.1 Setup in one checklist**
- 12-13 evening: 🟡 the Mac now has its own ordered setup list in the Ferry window (pair, notifications, open at login, Bluetooth; Accessibility optional), each with why, one button and a tick (MacSetup, harness-tested); "Your Devices" tile to remove a phone. Left: the fresh-install timing on the second phone.
- How: the phone (`MainActivity.java`) and the Mac (`HubWindow.swift`) each show one ordered list of what is left,
  each line with why, a "Show me" button that opens the exact screen, and a tick when done (exists in parts as the
  "Needs you" boxes). Every prompt is preceded by its line (check in code what triggers it).
- Test: fresh install on the second phone: ≤ 5 min to every feature, 0 dead ends, 0 unexplained prompts.
- If it fails: the step that confused is rewritten first, then re-run with a new person if possible.

**P5.2 Every feature one click away** (FEATURES-ON-SCREEN is the checklist) — 🟡 12-12: audit in kit/review/P5.2-AUDIT.md;
  every row ≤ 1 click; Ferry window "More" row (relay, bug-report log, open page on phone, open at login); phone lists
  Handoff, Do Not Disturb sync, Universal Control. Left: owner walk (P5.7).
- How: compare the table with `HubWindow.swift` and the phone's tiles. Test: each row reachable in ≤ 1 click; only
  "Share this Mac's Wi-Fi" stays menu-only (owner's trust rule).

**P5.3 Plain status** — 🟡 12-12: Ferry window status names cable / Wi-Fi / the phone's own network / relay with what is
  limited there (`linkDescription`). Left: Bluetooth-only wording, the forced-state walk.
- How: the Mac status line names the link (cable, Wi-Fi, Bluetooth, phone's network, relay) and what is limited on it.
- Test: force each link (`door:`, unplug, `privnet:test`); every state shows text.

**P5.4 Errors that say what to do** — 🟡 12-11 night: the grep found 8 user-visible texts that named a failure
- 12-13 night: forced failures in the harness: 18 file errors each checked to name an action; 6 bare texts fixed ("Not found:", "Already exists:", "Could not open the phone:" …) and the relay big-file note now says "try again in a minute, or bring the phone near".
  without an action (transfer bar and summary, file alerts, Quick Share, text-message results, phone pairing); each now
  says what to do. Left: see each once in a forced failure (Phase 5 walk); MTP error descriptions ("general error",
  "USB error: …") still reach the file alert body under the new action line. 12-12: those now say what to do too
  (storage full, read-only, busy, item changed, cut off, unplug and replug), the phone's code name kept in brackets.
- How: grep every user-visible string in `Sources/` and `android/res/values` for bare "failed"/"error"; rewrite each
  as an action. Test: grep returns none; each rewritten message seen once in a forced failure.

**P5.5 Instant feel**
- 12-13 night: ✅ island hover: the pointer entering expands it in the same event (NotchIsland: no delay on the way in; leaving waits 120 ms on purpose, against flicker). Phone Screen first picture: ~2 s over mobile data including Android's capture consent (start 18:00:46, stream 18:00:48; the window shows its start note at once); owner accepts it. All P5.5 bars met or owner-accepted.
- Bars: notch island hover ≤ 100 ms, menus ≤ 100 ms, Phone Screen first frame ≤ 1 s (start note before that).
- How: time with the Mac's own logs and `ferry-uitest` (off-screen). If slow: profile before changing.
- 12-12 (hook `uitime`, live app, realme linked): menu rebuild median 21 ms, max 41 ms; Ferry window refresh median
  14 ms — both ✅ under 100 ms. Left: island hover, Phone Screen first frame (needs a share on the phone).

**P5.6 Accessibility and screen sizes** — 🟡 12-12: VoiceOver labels (Ferry window tiles, main window, transfer bar,
  notch island as a progress indicator), TalkBack descriptions and headings on the phone, dark-mode colour fixes, every
  Mac window ≤ 900×560 pt. Left: device walk at 360 dp with large fonts, VoiceOver pass by a person.
- How: VoiceOver labels on every Mac control, TalkBack labels on the phone, dark mode, 13-inch Mac and small phone.
- Test: `ferry-shots` renders all; VoiceOver reads every control.

**P5.8 Design pass for 2.0.0** — 🟡 12-14: owner: "improve the dark mode… improve both of them… aesthetically beautiful".
- Phone: one palette for light and dark set by Ferry (no theme alphas), drawn Material icons in tinted badges, status card
  that cross-fades and pulses while linked, numbered pairing card with one filled Pair button, step rows with check circles,
  Forget in red; motion off when the phone's animations are off. Checked on the Android 14 emulator in both modes.
- Mac: Liquid Glass tiles (NSGlassEffectView, interactive on macOS 27; plain cards before 26), colour washes behind,
  even rows of four. Checked in both modes. Left: the owner's look on the realme (2.0.0 deployed) and Android 13/16 emulators.

**P5.7 Owner walkthrough**
- 12-13 night: ✅ owner tried everything in the current Mac app and is satisfied ("everything works"). Log: Phone Screen over mobile data (direct path), two 1.4 MB sends to the phone in 0.8 s each, 0 failures.
- The owner judges every screen once, including the Wired Internet password text (never seen on screen, 0b) and the
  Mac hub; findings go back into P5.1–P5.6.

### Phase 6 — Release and keep it healthy
- **P6.1** 🟡 12-11 night: docs/SECURITY.md threat model (assets, 6 attackers, update chain), read from code, not
  tested on devices; 8 fixes before release (1 high: the Accessibility auto-Allow matched any app whose name contains
  "Ferry"; 5 med; 2 low). Security review: threat model for pairing, keyring, BLE adverts (rotating token), relay tokens, update channel
  (APK carried by the Mac, signature checked). Fix findings before the release.
- **P6.2** ✅ 12-11 night (README "Privacy"; relay/Firebase part marked "coming"; device-name caveat until fix 4).
  Privacy statement in the README: what never leaves the devices; what the relay and push service can see
  (timing and size, not content).
- **P6.3** Distribution per D2: GitHub release with both apps. Mac: the website's first instruction is the one-line
- 12-13 evening: 🟡 scripts/release.sh (dry run by default; Ferry.zip as install.sh expects; prints the gh command); install.sh tested into a temp folder: no quarantine. Left: owner picks a version above v1.0.0, release key, publishing.
  `install.sh` (no quarantine mark, so no "Open Anyway": documented by Apple DTS; checked on the test Mac 12-11,
  macOS 27.2.1: a file fetched with curl carries no `com.apple.quarantine`, only `com.apple.provenance`; launch on a
  Mac that never ran Ferry stays suspected until P6.8's fresh-install test); the browser download is the second way, with "Open Anyway" steps and
  screenshots (System Settings → Privacy & Security → Open Anyway). F-Droid and IzzyOnDroid listings; Obtainium
  instructions; later, a project Homebrew tap with a source-built formula. Note: the latest public release is v1.0.0
  (2026-12-05, 550 KB), so the one-line install gives an old build until a new release is cut (P6.8).
- **P6.3a Android developer verification (Google), at ₹0.** Since August 2026 Google requires apps installed outside
  Play on certified Android phones to come from a verified developer. Correction (2026-12-14): today this covers only
  installs from 7 participating stores in Brazil, Indonesia, Singapore and Thailand (since 2026-09-30), not direct
  sideloading; from January 2027 worldwide through those stores, then gradually all install sources (Google's FAQ).
  Separately, Play Protect's enhanced fraud protection (India, Singapore and others) already blocks browser and
  file-manager installs of apps asking for SMS, notification or Accessibility access; the cable install avoids both. The verified account costs
  $25 (no waiver for open source or India found on the FAQ or full-distribution pages, read 2026-12-11), so at ₹0 Ferry stays unregistered
  (4.2 rule 5). Google's FAQ, quoted facts:
  - Unregistered apps install and update only with the "advanced flow" on, or through ADB.
  - Advanced flow: turn on developer mode, a check that nobody is coaching you, restart, wait one day, confirm with
    the PIN or fingerprint, then allow unverified apps for 7 days or **indefinitely**. One-time per phone; developer
    options need not stay on.
  - ADB installs and updates are exempt and skip the wait.
  How:
  1. The Mac detects a blocked install (the phone app's install or update fails with a verification status, or the
     user says the phone refused it) and opens a step-by-step screen for the advanced flow with screenshots per maker,
     ending with "choose Indefinitely, then turn Developer options off again".
  2. The day-one gap: the phone app cannot be installed until the wait ends. Optional, only if testers ask: the Mac
     installs it the same day over the cable with ADB (needs USB debugging on until the wait ends; one source warns
     Google may restrict ADB if it is abused: suspected).
  3. The Mac's silent updater (`Updater.java`, PackageInstaller with no user action): whether it keeps working with
     the advanced flow on "indefinitely" is **not stated** by Google. If it fails, the Mac says "allow unverified
     apps again" instead of failing quietly.
  4. Beta testers can also use the free limited account (50 devices, no ID; it needs a Google payments profile:
     whether that needs a card is unconfirmed).
  Exit, only if money ever appears from anywhere: the $25 verified account removes steps 1–3 for everyone with no
  code change. Test: a volunteer's certified phone in an enforced country, or the realme once India is enforced:
  fresh install, advanced flow, then three Mac-sent updates; log each result.
- **P6.3b Updates when installed from F-Droid.** F-Droid signs apps it builds with its own key unless the build is
  reproducible; the Mac's silent updater (APK signed with Ferry's key) would then fail with a signature mismatch.
  How: the phone reports its signing certificate; the Mac updates only phones signed with Ferry's key and otherwise
  says "Update Ferry from F-Droid". Better: make the build reproducible so F-Droid ships Ferry's own signature.
  Test: an F-Droid-signed install gets the message, never a failed install.
- **P6.4** No notarization (D3 decided 12-11): the one-line installer is the Mac path.
- **P6.4a Owner-only accounts, all free, in order of need:** Cloudflare and Firebase (Phase 3) → Android Developer
  Console limited account (only if beta testers in enforced countries need it). No paid account is planned (4.2).
  Each account ties the owner's identity to the project; the owner decides when.
- **P6.5** ✅ 12-11 night: feature branch pushes + a phone job (SDK 36 via sdkmanager, `android/build.sh` with host
  tests, APK artifact); first GitHub run green (Mac 2 m 19 s, phone 23 s); actions moved to v5 (Node 20 notices). Was: CI on GitHub (`.github/workflows/ci.yml` runs on pushes to main and on pull requests only) gains the
  feature branch and every step of the local CI (phone host tests, harness, size gate).
- **P6.6** 🟡 12-11 night (README "Supported devices"; second maker waits for P1.11 on the CMF Phone 1).
  Support matrix in the README: Android 13+ (D5), macOS versions tested, makers tested (from P1.11), known walls (1.4).
- **P6.7** 🟡 built 12-11 night (phone part rides in 0.4.138). Crash and log export the user starts themself (no telemetry): one button on each side bundles the last
  logs with personal fields removed. Mac: menu "Save Log for a Bug Report…" (last 6,000 lines, which include the
  phone's forwarded lines; hook `logsave` writes the same text to `$TMPDIR/ferry-log-test.txt`). Phone: "Share a log
  for a bug report" under Extras (its app's own logcat lines, ≤ 100,000 characters, share sheet). Rules in
  `LogRedact.swift` / `LogRedact.java`, same 13 vectors in `ferry-harness` and `LogRedactTest`: known names as whole
  words (device, user's first and last name, paired and keyring devices, saved hotspot, home Wi-Fi), quoted text,
  Wi-Fi names in join lines, notification keys and app names, addresses, numbers, ids. Checked offline over all
  24,748 Mac log lines in reports/ (`FERRY_REDACT=<file> ferry-harness`): 0 names, addresses, app names or ids left.
  Known gaps: file names in some transfer lines; on the phone, keyring device names other than the paired Mac.
  Left: one real phone export on the emulator (the logcat UID scope is unverified).
- **P6.8** 🟡 12-11 night: docs/RELEASE.md checklist (CI debug-key guard drafted, not in ci.yml: CI has no release
- 12-13 evening: 🟡 fix 6 done: scripts/check-apk-signer.sh fails a debug-signed APK; CI job checks release assets. Left: pin docs/release-cert.sha256 at the first release-key build.
  key; release zip must be named Ferry.zip for install.sh). Release checklist: version bump both sides, localci, fresh-install test, upgrade-from-previous test, tag.
- **P6.9** ✅ 12-11 night: watch list in docs/RELEASE.md. Watch list, checked at every macOS/Android release: Mac Wi-Fi Aware availability; Android's local-network
  permission when Ferry targets SDK 37 (must the private network and USB link ask?); the private CoreWLAN no-remember
  join still present; Quick Share–AirDrop interop reaching more phones.

---

## 6. Timeline (owner time in bold)

| When | Agent alone | Owner |
|---|---|---|
| 12-11 night | P0.1 ✅, P0.3, P0.4 ✅; P1.4, P1.5, P1.6, P1.13 b/c, P0.2 code, P6.5 (all 🟡 built, phone 0.4.138 not deployed) | **unplug the phone at bedtime (P1.1 night 1; P1.3 one hour)** |
| 12-12 Sat | read the night; P1.5; P1.2 (face down 30 min); P2 fixes; P3.1 spike if D1 known | **break A ~15 min (P1.7, P1.15, P1.16); decide D1, D6, D8** |
| 12-13 Sun | P1.14 cable rows | **plug the C-to-C cable** |
| 12-13 night | P1.1 night 2 | unplug at bedtime |
| 12-14 → 12-18 | P2.2 one phone update, then the 5-night count; P3.2–P3.4 | 5 nights unplugged; **second-phone block ~60 min whenever the owner chooses (P1.9, P1.11, P1.12)** |
| 12-17 → | P3.5 (required), P3.6–P3.9, Phase 4 by priority, Phase 5 | **owner walkthrough (P5.7)** |
| release | Phase 6 (₹0 rules, 4.2) | **D2 listings (F-Droid, IzzyOnDroid)** |

---

## 7. Measurement methods (so every agent measures the same way)
- **Copy latency:** Mac copy time (Mac log "out clip") → phone receipt ("clip_ok"); phone→Mac: phone log → Mac paste-ready line.
- **Join time:** `privnet` round log "joined … in N s" (from the join start, not from the request).
- **Home again:** "back on the Mac's own network N s after the job ended".
- **Click timing:** phone-side `touch_done` (held / lift / downdone / upsent) via `mirrorlat:x,y`.
- **Phone Screen:** Mac log "mirror: N fps … frame age … median / p95".
- **Battery:** µAh charge counter at start and end (P0.3), per hour, phone unplugged, screen off; state the link mode.
- **Night:** `pmset -g log` for the Mac's sleep/wake before blaming the phone; phone "back after N min, slept M min" lines.
- **Every result:** device, build, link, count (k of n), time in UTC as the logs show it.

## 8. Device matrix
| Device | Use | Limits |
|---|---|---|
| realme RMX3853, Android 16 | primary phone | the owner's personal phone: privacy rules apply |
| second phone (D6) | fresh install, other maker/version, calls and texts partner | to be recorded |
| Android 13/14/16 emulators | permission flows, keyring | no real radio timing; wipe data for permission tests |
| MacBook Air, macOS 27.2.1, Apple silicon | the only Mac | no Intel Mac, no second Mac |

## Appendix A — every open row in the older plans, mapped
| Old row | Plan item |
|---|---|
| CONTINUITY 0.6 Bluetooth presence | done for step 1 (ECOSYSTEM step 0); P1.1, P4.6 |
| 0.7 other brands | P1.11 |
| 0.8 maker battery killers | P1.1 (3.25 c hint), P1.6 |
| 0.9 control switch heal | P1.15 |
| 1.1 control feel; owner "clicks slow" | click timing ✅ (R18–R19); P4.1, P4.11 |
| 1.3 locked phone, PIN on the Mac | P1.7 |
| 1.5 clipboard leftovers | P1.16 |
| 1.6 Quick Share | P4.7 |
| 1.11 phone mic | P4.10 (D4) |
| 1.12 calls, 1.14 texts send and codes | P1.12 |
| 1.15 hotspot | ✅ R23; P1.4 |
| 1.17 keyboard by hand, 3.17 scroll | P4.1 |
| 1.20 lock when away | P4.6 |
| 1.21 Wi-Fi sharing | P4.8 |
| 1.22 Recent Photos | P4.12 |
| 0b Wired Internet password text | P5.7 |
| 0b fast-lane hint path, other brands | P1.14, P1.11 |
| 0b half-file sweep after a phone crash | P1.14 (needs a crash test the owner allows) |
| 0b fresh install | P1.9 |
| 0b "Phone Screen laggier than before" | P4.11 |
| 0b Messages UI poor | P4.5 |
| 0b notch hover instant | P5.5 |
| 3.4, 3.6, 3.9, 3.11b, 3.13, 3.26 | P1.14 |
| 3.16 click timing | ✅ R18–R19 |
| 3.25 overnight | P1.1 |
| ECOSYSTEM step 3 second Mac | not planned: no second Mac exists here |
| ECOSYSTEM step 6 relay | Phase 3 (D1) |
| ECOSYSTEM backlog R3 (a)–(c) | P1.13 |
| Not possible here | Intel Macs, real Android 13–15 phones beyond the second phone (P1.11 covers one) |

