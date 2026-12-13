# Ferry Fabric: making a Mac and any Android know each other (plan, 2026-12-10)

> Next actions live in [docs/MASTER-PLAN.md](MASTER-PLAN.md); this file keeps the evidence.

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

## Step 0 result (realme RMX3853, Android 16, MacBook Air; 2026-12-10 20:33–21:36 IST)

Build: phone 0.4.117, Mac 21d8f1e (helper's steps 0–1 merged). Driven by scratchpad step0.sh: `blescan` every 5 min (13 scans), Mac beacon held off 20:52–20:58 and 21:16–21:22 (`beacon:off`/`beacon:on`).

| Question | Answer (from the log) |
|---|---|
| Can a normal app associate with the Mac? | **Yes.** Offer on Ferry's screen → Android's dialog → Allow: associated 4 s after the offer, id 6, no Mac prompt (Ferry already had Bluetooth on the Mac). Background run reported "allowed". |
| Does Android watch the Mac's presence? | **Yes.** "Mac nearby" at once after association; "out of range" 9–10 s after the Mac's beacon stopped. |
| Does the Mac change its Bluetooth address every 15 min? | **Not seen.** Same resolvable private address (68:CA:C4:…) in all 11 scans that saw the beacon over 61 min, across 5 token slots and 3 beacon restarts. The plan's "about every 15 min" assumption did not hold while the Mac was awake. Untested: after sleep, Bluetooth restart, reboot. |
| What keeps presence alive? | **The address, not Ferry's token** (proven 21:42 with 0.4.118): with Ferry's beacon off, the token scan found nothing, yet Android reported "Mac nearby"; the address scan then saw an advertisement that is not Ferry's beacon from the same address (rssi −50), i.e. macOS's own Bluetooth advertising. So Android knows the Mac is near even when Ferry on the Mac is not running, as long as the Mac's Bluetooth is on. |
| Noise | Presence flaps ("out of range", back in 1–6 s) every 2–5 min with the beacon on, about every 30 s with it off. Disappearing only logs, and "nearby" does nothing while the link is up, so no harm; step 1 must never act on a single "out of range". |
| Android 36 quirk | Each arrival fired both `onDevicePresenceEvent` and the old `onDeviceAppeared` → fixed in 0.4.118 (old callbacks ignored on 36+). |

Verdict: **go for step 1** (association + presence works on Android 16 and costs the person one tap). The open part, whether presence survives an address change, is answered by step 1's own overnight test (the Mac sleeps → new address on wake?). **Step 2 does not depend on it**: the phone finds the Mac's GATT service by Ferry's token UUID, whatever the address.
Not covered: Android 13–15 (callbacks differ: by address below 36), other phone makers, Intel Macs.
Seen during the test, not caused by it as far as the log shows: the cable data line dropped at 20:36, 20:44 and 20:53 (Wi-Fi took over each time; the last one in the same second the owner's call started).

## Night run results (2026-12-10 22:00 → 12-11 02:00 IST; realme RMX3853 Android 16 + Android 13/14 emulators)

| Step | State | Evidence |
|---|---|---|
| 0 | done (go) | section above |
| 1 companion association + presence | works on the realme; on Android 14 a Mac not found ends with a toast and **one** more offer 24 h later | association id 6 since 20:33; presence event 3 (a Bluetooth connection ending) no longer counts as "out of range" (0.4.129) |
| 2 Bluetooth side channel | **passes on the real phone** (clipboard Mac → phone, link door closed so only Bluetooth is left) | warm 10/10, 0.33–0.67 s; cold (after the 60 s idle disconnect) 10/10 delivered, median 2.57 s, 8/10 ≤ 3 s, worst 4.13 s (first send after an update, which refreshes Android's copy of the Mac's services). Measured from the Mac copy to the Mac's "out clip"; the phone answers clip_ok in the same second. Phone → Mac and ring over Bluetooth not run (ring would sound at night) |
| 3 device keyring | works with one Mac: a phone removed is refused within 1 s, stops retrying, joins back without a code with one Add; the realme migrated to the keyring by itself on update | Android 14 emulator; Mac and realme lists match (version 6, digest 0bcc77df…). Not run: a second Mac (none here), two phones served at once (one at a time by design for now, see below) |
| 4 private network | **passes on the real phone** (12-11 07:32 IST, owner allowed Nearby devices on first use) | 100 MB Mac → phone over the phone's network in 19.1 s (5.5 MB/s), SHA-256 identical on the phone; the Mac back on its own Wi-Fi 5.7 s and 5.1 s after the job ended. Joining the phone's network took 21.1 s the first time, 8.7 s the second. Not run: Android 13–15 (no band choice), away from home Wi-Fi for real |
| 5 | owner chose: no watch profile; notification access through Android's own box on the step 1 association | built in phone 0.4.131 (41d762e, 6b39b90, 16695a4), passes on the Android 13 and 16 emulators; on the realme since 04:25Z 12-11 (box not shown there: its access was already on) |
| 6 | owner decision (relay hosting) | not started |

Fixes the live runs forced (all on the real phone unless said): Bluetooth channel never listened after a restart (Android sends no presence event while the Mac stays near); its own disconnect read as "Mac out of range"; a start with the screen off held the connection forever; Android's stale copy of the Mac's 15-minute services ("no Ferry channel", refreshed once per connection now); a failed connection retried every 6 s (now 30 s); two phones on one Mac swapped the link every second (now the first keeps it, the other waits with "busy" and retries once a minute, the cable still wins); a removed phone retried forever.

## Day run results (2026-12-11 08:00–10:00 IST; realme RMX3853 Android 16, Mac d4fa72a → c15c3ca; Android 13/14/16 emulators for step 5)

| Item | State | Evidence |
|---|---|---|
| 4: Known Networks bug | **fixed, passes on the real phone** (d4fa72a) | The Mac joins the phone's one-time network with CoreWLAN's private no-remember call (`associateToNetwork:…remember:NO`), and removes it with `networksetup -removepreferredwirelessnetwork` if it was added anyway (not needed in any round). 3 rounds: every round logged "not in Known Networks"; afterwards 0 `AndroidShare_` in Known Networks and no new System keychain item (only the two from this morning's old build remain; deleting them needs the owner's admin password). No password prompt. Not run live: the fallback removal and the crash-recovery path (`quit()` after a crash) |
| 4: 100 MB | passes | 104.9 MB Mac → phone in 9.43 s (11.1 MB/s; was 19.1 s this morning), SHA-256 783359ac… identical on the phone (fsget), file deleted after |
| 4: join time | 7.3 s, 10.3 s, 7.4 s (this morning: 21.1 s, 8.7 s) | New timing log per scan. Rounds: AP seen on the first 3.5 s scan (2 rounds); once missed by the first scan and seen 2 s later in a cached (0.0 s) scan. **Suspected, not proven:** the phone's network becomes visible a few seconds after the phone reports it up; this morning's 21 s first round (the first-ever use, with the Nearby devices prompt) missed 6 scans before seeing it. Measure more rounds before changing the scan |
| 4: home again | 5.4–5.9 s after the job | 3 rounds; pass bar 10 s |
| two phones at once | passes again | Android 16 emulator + realme on d4fa72a: the realme never lost its session in 2.5 min; the emulator got "waits its turn; the Mac is serving realme RMX3853" and retried once a minute exactly (02:33:17, 02:34:17); emulator unpaired after |
| 2: phone → Mac copy over Bluetooth | **bug found by reading the code, fixed (0.4.130), live test needs the owner** | The copy watcher kept the old "link up only" gate, so a copy on the phone with the door closed never reached the Bluetooth channel (notifications had no such gate). A copy made far from the Mac is dropped after the 8 s search, never delivered later |
| 2: Mac code size | +72.3 KB (budget 60 KB) | release builds, stripped: 2,120,048 bytes before step 2 (acfd696) → 2,192,384 after (a0b2db5): wire format and keys +38.2 KB, Mac GATT service +34.2 KB. See "Sizes" for the rest |
| 5: evidence | gathered on Android 13, 14, 16 emulators | kit/step5/FINDINGS.md and screenshots; recommendation in the step 5 write-up; owner decides |
| 5: notification box (owner's choice, no watch profile) | **built (0.4.131), passes on the Android 13 and 16 emulators**; deployed to the realme 04:25:17Z (owner's yes): updated itself over Wi-Fi 3 s after the send, association still on, no errors; the box itself was not exercised there | The notification step calls `requestNotificationAccess` when Ferry has its step 1 association, and the association offer now comes right after the one switch. Wiped emulators, app installed from Files (restricted), plain association made by a lab-only test screen (the real one needs the Mac's beacon). Android 13, still restricted: tap → "Allow notification access for Ferry?" (Settings' own window) → Allow → on, step ticked. Android 16, after the one switch's walk and App info ⋮ → Allow restricted settings tapped by hand: same box, one tap, on. Android 16, still restricted: Android's "App was denied access" box instead; Ferry logs "still off" and the step goes back to the usual walk; that box also unlocked App info's "Allow restricted settings" (absent on a fresh install). Removing the association left notification access on (13 and 16, also after a force-stop). With the one switch on (Android 16, third wiped run): the box stayed up 6 s untouched, access off, then on after a hand tap. Ferry's screen-share auto-answer would have pressed Allow on it (it accepts any system window naming Ferry, Settings included); fixed in 16695a4: while the box is up no auto-answer touches a Settings window (by code: no screen share ran during the test). Not tested: Android 14 and 15, the realme, the association offer's new place (needs a paired emulator that can see the Mac's beacon) |
| cable | lost its data line at 03:01 during the step 4 tests | While the cable link was switched off for the tests (`usbLink=NO`), the phone's cable handshake failed (EIO) at 03:01:13 and the phone went straight to file mode, which the phone logs as "File transfer picked" (suspected: its own fallback, no person's tap). The Mac's port then lost data (issue 3.6); needs one re-plug |

## Frozen run 0.4.132 (2026-12-11; realme RMX3853 Android 16 + MacBook Air)

**Freeze:** commit `94dfa95` on `feature/continuity-link` (pushed), phone 0.4.132 (versionCode 145). Deployed with
`safedeploy.sh`; the Mac log shows `phone app: version 145, this Mac carries 145` at 04:52:33Z (10:22:33 IST); the
phone updated itself over the cable in 3 s and the cable link was back at 04:52:42Z. Bundle `ferry-94dfa95.bundle`.
No code changes from here until the tally is written.

What went into the freeze (Phase A):
- Step 5 box timer: 1 s → 2.5 s; a miss opens the Settings page *this time*, and only a second miss in a row gives the
  box up for good (was: one miss gave it up forever). A box that shows resets the count. Error and "back, still off"
  still give it up at once.
- Checked in code, docs fixed: the no-link phone→Mac send logs "gave up" and posts "Not sent" (67318a5); 3.26's
  USB2-active gap has its second sign (3969d7b).
- 🟡 walk (CONTINUITY-PLAN section 3): no item has a proven cause left to fix in code. 3.25 → overnight/lid; 3.16 →
  click timing; 3.9 / 3.11b → cut runs; 3.13 ×2, 3.26, 3.6, 3.4 → Sunday's USB-C to USB-C cable; 3.17 → ✅ on the cable,
  a Bluetooth pointer is the owner's later choice.
- Step 3 gaps (a phone can't add or remove devices; one device joining two groups merges them): not in any pass bar,
  left out of this freeze (owner: "no", 12-11).

| # | Test (device) | Pass bar | Result on 0.4.132 | Verdict |
|---|---|---|---|---|
| C1.3 | Versions + keyring (realme + Mac) | phone 145 = Mac 145; one keyring | 04:53:14Z: both keyring v6, digest 0bcc77dfa8ec48f0, 2 devices; `version 145, this Mac carries 145` | met |
| C1.1 | Mac → phone copy, Bluetooth only (door closed), realme | 20/20 delivered, ≤ 3 s | 04:56:49–05:20:50Z: **20/20** confirmed on the phone ("on the phone's clipboard"), 0.30–0.92 s. All 20 "held": the phone's screen stayed on (owner's own use), one Bluetooth connection for 26 min; no cold (screen-off) trial in this run. Diagnostic trial 04:54:01Z: 1 s | met (held); cold not re-run |
| C1.2 | Cut mid-send (3.9 / 3.11b), Mac → phone, realme | no decrypt error; no "gave up" | 6 real mid-send cuts (2 × 40 MB, 4 × 200 MB; `linkclose` and `door` at 2–9 s): **6/6 identical** by SHA-256, re-sends went over the cable at 14–16 MB/s, moves to the cable "not counted as a try". 0 "gave up". 2 phone BAD_DECRYPT lines, both the old cable session ended by the Mac's deliberate clearing in the same second (intended), none on an established session. 4 more runs finished before their cut (40 MB in < 3 s) and are not counted | met |
| C2.5 | Ring over Bluetooth ×2 (door closed, cable out), realme | rings ≤ 3 s; stops from Mac and phone | Ring 1 05:58:23Z: rang the same second, stopped from the Mac the same second (05:58:29Z). Ring 2 06:08:44Z: rang in 1 s; stopped by the owner's Stop at 18 s (phone shows no ring_stop from the Mac; an earlier try ran to the 20 s auto-stop untouched) | met |
| C2.6 | Phone → Mac copy over Bluetooth ×3, realme | each on the Mac ≤ 3 s | Phone sent 3 (11:37:28, 11:37:36, 11:38:43 IST "clip: pulled after a copy" + "ble: out clip"); Mac got **2/3**, each the same second. The 3rd (2 chars) went out in the same second as the Mac's ring and never arrived; phone→Mac copies have no receipt, so nothing re-sent it (suspected collision) | behind (2/3) |
| C2.7 | Notification over Bluetooth, realme | app name + title on the Mac | 6+ "Bluetooth channel: in notif" 05:58–06:07Z, shown as "notification from <app>" | met |
| C2.4 | Step 5 box on the realme | one tap turns access on | Not run: the owner twice turned off Ferry's *Allow notifications* (phone exit record "a permission changed (NotificationService--PermissionHelper)" 11:16:24 and 11:27:17; other apps' notifications kept arriving, so notification access stayed on); Ferry's helper then re-allowed its own notification permission by design. The box itself was never opened (no "setup:" line). Finding: Notification access is hard to find on realme; Ferry should offer the exact page | not run |
| C2.8 | Step 4 truly away (phone Wi-Fi off), realme | link over the private network | **Failed on 0.4.132, bug found and fixed in 0.4.133 (e960784).** 06:20:16Z privnet_start went over Bluetooth; the phone started its network in 1 s (11:50:17 "private network up (wpa3-transition, 2.4+5 GHz)") but its privnet_ready was dropped by the Bluetooth allowlists on both sides → "round ended: noanswer". A first try (06:19:33Z) went over a Wi-Fi session that had just died (phone Wi-Fi switched off seconds before; the Mac noticed at 06:19:59Z by timeout) → also noanswer: a round asked over a dying session has no Bluetooth fallback (finding) | behind → re-run on 0.4.133 |
| C2.13 | Battery hour (door closed, unplugged, face down), realme | < 1 % in 1 h | 96 % (06:31:27Z) → 95 % (07:32:10Z), door closed 06:32:08–07:32:08Z, Bluetooth only. The phone reports whole percents, so 1 point is anywhere from just over 0 % to just under 2 %: not provable either way. Also seen: Ferry's battery mode read "unrestricted, bucket 5" at 06:31:27Z and "optimised, bucket 10" at 07:32:10Z (suspected: realme dropped the exemption while idle; matters for overnight) | borderline: not proven met; the overnight run (8+ h) gives a finer rate |
| R1 | Re-freeze 0.4.133 (e960784) by safedeploy, realme + Mac | version 146 = 146 | 07:37:02Z "phone app: version 146, this Mac carries 146" (phone updated over the cable in 2 s); keyring both sides v6 digest 0bcc77dfa8ec48f0, 2 devices (07:37:10Z); bundle ferry-e960784.bundle verified | met |
| R2 | Mac→phone copy over Bluetooth only (door closed), 0.4.133, realme | every copy arrives | 3/3: 0.62, 0.63, 0.91 s, all held (07:37:58–07:38:39Z); clipboard restored | met |
| R4 | Mac→phone copy over Bluetooth only (door closed), 0.4.133, realme, meant as screen-off ("cold") | 10/10, ≤ 3 s | 08:04:24–08:15:48Z: **10/10**, 0.32–0.94 s, all "held" (one Bluetooth connection from 08:03:03Z for the whole run, so the phone's screen was on); clipboard restored | met (held); cold still not run |
| R3 | Step 4 truly away (phone Wi-Fi switched off, cable out), 0.4.133, realme | link over the private network | Bluetooth half fixed: 07:48:25Z and 07:49:13Z privnet_start out and privnet_ready back over Bluetooth in 1 s, the phone logged "private network up (wpa3-transition, 2.4+5 GHz)" both times (13:18:26, 13:19:14 IST). But the Mac never saw the network in 22–26 s of scans (5–8 networks seen) → "round ended: join:not found"; Mac back home in 0.5 s. Same phone config was seen in 4–6 s in every earlier round with the phone's Wi-Fi on. Suspected: the realme does not broadcast its private network while its Wi-Fi switch is off (unproven; the phone does not log the channel it got) | behind → **backlog** (owner, 12-11): diagnose after the tally (log the real channel; test "Wi-Fi on, not joined" which is the real away case) |
| R5 | Step 5 box on the realme, 0.4.133 (owner turned Ferry's *Notification access* off, opened Ferry, tapped "Mirror notifications to the Mac", tapped Allow) | one tap turns notification access on | 08:43:18Z "setup: asked for notification access with Android's box (step 1 association)" → 08:43:25Z "back from Android's notification box, access on". A first try at 08:41:42Z turned off *Allow notifications* instead (exit record "a permission changed (NotificationService--PermissionHelper)"); the exact page was then opened on the phone with `phonesettings:android.settings.ACTION_NOTIFICATION_LISTENER_SETTINGS` | met |
| R6 | Click timing 3.16 on the cable (`mirrorlat`, Ferry's own screen, "This screen" tile), realme | a click lands within ~1 frame | Cable session 08:44:27Z (after the owner's re-plug). 6 timed taps 08:47:12–08:47:36Z: **1 reading**, 153 ms from touch to the first changed frame; the other 5 gave none (the tile's press shows too little change for the meter's 4 KB frame threshold; Ferry's screen has no other harmless tap target). Cable frame age 29–43 ms median at the time | partial: not enough readings to judge |
| R7 | Step 4 100 MB over the phone's network + home Wi-Fi back (phone Wi-Fi on, cable out), realme | 100 MB < 30 s; home < 10 s | 08:50:16Z round: Mac **took 24.0 s to find the network** (8 scans "not seen", most of them cached 0.0 s scans; earlier rounds 7–10 s), then **104.9 MB in 5.40 s (19.4 MB/s)**, home **5.5 s** after the job, not in Known Networks. Start to file done 32 s. SHA-256 identical on the phone (`fsget` 09:16:03Z), file deleted on both ends | met on the transfer (the measure the earlier rows used) and home time; end to end 32 s because of the slow join (suspected: cached scans) |
| R8 | Phone Screen over the phone's network (phone Wi-Fi on, cable out, home screen pages swiped by `swipeL/R`), realme | ~60 fps | Try 1 (08:51:46Z): link up in 4.9 s, then the session over the phone's network timed out after ~2 min with the window open (last phone stats 08:53:57Z, phone "session ended (wifi): Read timed out", new session 08:54:36Z, Mac left the network 08:54:48Z): **finding**, cause not known. Try 2 (08:55:51Z): joined in 7.4 s, **16 swipes at 53–61 fps**, frame age 36–38 ms median (p95 52–68 ms), 0 dropped; home 8.2 s after the window closed | met (try 2); the try 1 drop goes to the backlog |
| R9 | Lid closed (step 1), cable out, realme | link back ≤ 60 s after wake | Clamshell sleep 08:58:12Z → full wake 09:15:03Z (pmset). The link came back 2 s into a maintenance dark wake (09:13:12Z → session open 09:13:14Z, phone "back after 14 min") and was live at full wake: no new session needed, `state` connected 09:15:40Z | met |
| R10 | Step 4 truly away on 0.4.134 (phone Wi-Fi off, cable out), realme | link over the private network | 09:45:07Z and 09:47:18Z: **noanswer** both times. The phone heard the Mac ask every ~33 s and connected, but each try ended "ble: disconnected (subscribe failed 1)" (9 in a row, 15:15–15:19 phone time): Android kept an old copy of the Mac's Bluetooth services from before three Mac app restarts, and only a *missing* service triggered a refresh. Fixed in 0.4.135 (refresh once per connection on a failed subscribe too), sent over the cable 09:52:42Z → version 148 = 148 at 09:52:59Z | failed → fixed |
| R11 | Step 4 truly away on 0.4.135 (phone Wi-Fi off, cable out, owner using the phone), realme | link over the private network | Cable out 09:53:29Z → phone came in over Bluetooth 09:53:43Z (14 s, by itself). Round 09:54:05Z: privnet_start out, privnet_ready back in 1 s; Mac left home Wi-Fi 09:54:08Z. Real scans (3.6 s) only at +3.6, +17.5 and +31.3 s, every scan in between answered from macOS's cache in 0.0 s, the by-name scan too; the network was seen on the third real scan (5 GHz ch 149, rssi -24); **joined in 35.1 s** (timeout 40 s), link up 09:54:43Z; home again 5.5 s after the job; phone's network not in Known Networks | **met, slow** (1 round; 5 s from the timeout) |
| R12 | Step 4 truly away, rounds 2 and 3 on 0.4.135 (phone Wi-Fi off, cable out, owner using the phone), realme | link over the private network | Phone back over Bluetooth by itself before each (09:55:29Z, 09:57:27Z); privnet_ready in ≤ 1 s both times. 09:56:16Z: seen on the second real scan (+17.5 s), **joined in 21.2 s**. 09:57:27Z: seen at +7.7 s in a 0.0 s (cached) scan that had grown from 7 to 14 networks, so the cache is also filled by scans the Mac makes on its own; **joined in 11.6 s**. Home 5.5 s / 5.4 s after the job; none in Known Networks | **met** (3/3 with R11: 35.1, 21.2, 11.6 s) |
| R13 | Phone Screen held idle over the phone's network (phone Wi-Fi on, cable out, phone on Home), 0.4.135 + Mac a446f74, realme | stays up ≥ 3 min | Round 09:59:27Z, joined in 7.2 s (first real scan, 5 GHz ch 40); Phone Screen 09:59:40Z, 10–15 fps idle, 0 dropped. 10:00:55Z the new radio log: **"the Mac's Wi-Fi: another network, rssi -69"** (phone's network had been -43): about 78 s after joining, the Mac went back to a network it knows. 10:01:17Z the session timed out (22 s later); 10:01:18–20Z the link came back over home Wi-Fi from the phone's home address ("a link came from another address") and Phone Screen carried on; round ended "phonelost", Mac on home Wi-Fi. Same ~2 min drop as R8 try 1. Suspected cause: macOS auto-join prefers a remembered network over the phone's unremembered one (no airportd log to prove it). Real-world effect: where the Mac knows a Wi-Fi the phone isn't on, Phone Screen over the phone's network would drop after ~80 s | **behind** (reproduced, cause suspected) |
| R14 | Phone→Mac copy over Bluetooth only (door closed 10:03:16Z, phone Wi-Fi on, screen on), owner copied a word 3× ~8 s apart, 0.4.135 + Mac a446f74, realme | every copy arrives, with a receipt | Phone came in over Bluetooth 12 s after the door closed. Mac: "in clip" → "clip from phone" → "out clip_ok" at 10:08:22, 10:08:30, 10:08:38Z; phone: "out clip" and "in clip_ok" in the same second each time (15:38:22/30/39 phone time). **3/3**, no re-send needed | **met** (was 2/3 with no receipt in C2.6) |
| R15 | R13's cause, from the Mac's own Wi-Fi log (airportd, ControlCenter) | — | Both drops (08:54:06Z and 10:00:49Z) came 2 s after the menu bar's Wi-Fi menu opened (ControlCenter "opening new popup" 08:54:04Z / 10:00:47Z) and were joins asked by WiFiAgent: a network picked by hand, not macOS. The phone's network was healthy (rssi -31, beacons normal) until then. The only two WiFiAgent joins of the day; all others were Ferry's | cause **proven**: a manual switch |
| R16 | Manual switch while Phone Screen runs over the phone's network, Mac 11922a9 (phone 0.4.135), realme | the link follows within seconds | Joined 7.2 s, picture 10:19:24Z. Owner picked home Wi-Fi: 10:22:07Z "the Mac was moved to another Wi-Fi; ending the round" (radio check, ≤ 5 s), round ended "moved", nothing re-joined. But the link came back only at 10:22:24Z: the phone's private session ended on its 17 s read timeout ("Read timed out" 15:52:24 phone time); it had ignored the Mac's wakes from home Wi-Fi because it still had a session. Fixed in phone 0.4.136 (149): a wake from another address while the session is over the private network ends it and reconnects. Deployed over Wi-Fi 10:24:08Z, version 149 = 149 | 17 s → fix to re-test |
| R17 | R16 re-run on phone 0.4.136 (149) + Mac 11922a9, realme | the link follows within seconds | Joined 7.3 s, picture 10:25:15Z. Owner picked home Wi-Fi: 10:26:51Z move seen, round ended "moved" 10:26:52Z; phone: "the Mac woke the phone from another network … reconnecting there" (15:56:53 phone time); **session back 10:26:52Z, Phone Screen picture again 10:26:53Z** (~2 s from the switch, was 17 s); phone's network off 10:27:03Z. Owner feedback: leaving home Wi-Fi at all reads as a Wi-Fi fault (menu shows no home network ticked) | **met** |
| R18 | Click timing 3.16 over Wi-Fi with the new probe (phone 0.4.137 + Mac be75104), Ferry's own screen, blank spot right of the title, 10 clicks (down/up 40 ms apart), realme | a click lands within ~1 frame | 11:00:4xZ: **10/10 lifted 4–11 ms after the up arrived** (within one 16.7 ms frame); held 43–54 ms; the down played 3–42 ms after it arrived and the up was dispatched 0–1 ms after it arrived every time, so nothing waited; round trip down sent → lift reported 58–67 ms. The 12-11 late lifts (7/10 at 20–43 ms) were over the cable with the older probe; cable not re-run yet | **met over Wi-Fi**; cable to re-run |
| R19 | Click timing 3.16 over the cable with the new probe (phone 0.4.137, cable session 11:02:03Z), empty home-screen wallpaper, 10 clicks, realme | a click lands within ~1 frame | **10/10 lifted 2–6 ms after the up arrived**; held 37–47 ms; the down played 3–22 ms after it arrived, the up dispatched 0–1 ms after it arrived; round trip 45–50 ms. With R18: 20/20 within a frame. The earlier 7/10 late lifts (R6, 0.4.134) were all on Ferry's own "This screen" tile, whose press runs in the same app process as the touch replay; suspected cause (not proven): that press's own work delays the replay's callbacks. Not seen on any other target | **met** (cable and Wi-Fi) |
| R20 | Step 4 join speed: airportd's rules, then 3 rounds with the phone's Wi-Fi off on Mac 5f5fac4 (live slot to the by-name scan), phone 0.4.137, realme | faster than 35.1 / 21.2 / 11.6 s | airportd log: an app gets one live scan per 10 s counted from the end of its last; a second process (two test binaries) is answered from the same cache; Ferry's three slow live scans (15:24) all covered channel 149 and still missed the network; the by-name scan had never run live. Rounds 11:16:40Z and 11:17:36Z: **seen on the first live by-name scan (+3.5/3.6 s, ch 149) and joined in 7.3 s both**; home 8.3 / 7.7 s after; not in Known Networks. Round 11:16:10Z: **noanswer** — the phone's Wi-Fi had just gone off, the Mac's dead Wi-Fi session only timed out at 11:16:28Z, and the 3 s "asked again over Bluetooth" was dropped in silence by MacBeacon.bleSend while the link counted as up (fixed: the side channel sends regardless, else it logs) | **2/2 at 7.3 s**; the dead-link re-ask fixed, to re-test |
| R21 | R20's dead-link case re-run on Mac e2badf7 (owner: phone Wi-Fi on, ~30 s, off), realme | the round goes through | Wi-Fi session 11:27:23Z; phone over Bluetooth 11:28:32Z while the Mac's session still counted as up; round 11:28:33Z (link: network); 11:28:36Z "asked again over Bluetooth", **out privnet_start, in privnet_ready the same second** (re-ask fix works), but the round ended noanswer 11:28:58Z: LinkController.bleMessage dropped every Bluetooth message while any session was open. Fixed: a Bluetooth message from the phone proves its link is gone, so a non-cable session is ended and the message handled | re-ask **fixed**; answer drop fixed, to re-test |
| R22 | R21 re-run on Mac 8526181 (owner: phone Wi-Fi on, ~30 s, off), realme | the round goes through | Wi-Fi session 11:31:23Z; phone over Bluetooth 11:32:54Z; round 11:32:55Z (link: network); 11:32:58Z re-ask out, privnet_ready in, "ending the Mac's stale session" in the same second; first live by-name scan (+3.6 s) missed, second (+17.5 s) saw it on ch 149; **joined in 21.3 s**; home 5.5 s after the job; not in Known Networks | **met** (dead-link case). Join times with the phone's Wi-Fi off on the by-name scan: 7.3, 7.3, 21.3 s; the phone's network is sometimes not visible 2–6 s after Android reports it up (cause on the phone side, unknown) |
| R23 | Phone's normal hotspot as the Mac's only internet (Hotspot tile via hook, cable in, then owner unplugs), realme, Mac 8526181 | Mac joins with nothing typed, has internet, the link moves to the hotspot when the cable goes, home again after | tile 11:49:45Z; phone sent name+password 11:49:58Z; associated 11:50:00Z (a second association 11:50:04Z: the saved pair and the phone's pair both started a join, harmless); internet 200 in 0.11 s; cable out 11:51:49Z, **Wi-Fi link over the hotspot 3 s later**; Phone Screen 15 fps, frame age 54 ms median / 268 ms p95; internet still 200; leave 11:52:17Z, phone switched it off, **home 17 s after leaving** | **met**. Slow part: 10 s from the tile to the phone's first answer (not yet explained) |
| R24 | No-Google phone wake (P3.6), emulator Android 14 without Google + ntfy, 0.4.215 | a relay wake reaches Ferry | Wake → ntfy → Ferry in ~1 s; link held through 2.5 min deep Doze; a killed Ferry was restarted by Android in 2 s. **Pass** |
| R25 | Force stop (P1.15), owner, realme 0.4.216 | back without a tap | On the relay 22 s after the force stop, direct 2 s later. Android turned "use from Mac" off (Android's rule); the owner turned it back on. **Pass, with that note** |
| R26 | Mac restart (P1.17), realme on mobile data | linked with no window and no tap | Ferry started at login 26 s after boot; realme on the relay 54 s after boot, direct 3 s later. **Pass** |
| R27 | False walk-away locks, 12-13 (P4.6) | no lock while the person is at the Mac | Six causes fixed with harness checks: solo test, phone on the cable, another paired phone near, a far-apart link dropping, a removed phone left as the wake target. **Fixed, watch overnight** |
| R28 | 2.0.0 design pass, phone (Android 14 emulator, light and dark) and Mac (macOS 27, light and dark) | every feature readable and reachable in both modes | Phone: own palette, drawn icons, numbered pairing, step rows; Mac: Liquid Glass tiles, even rows. realme updated to 2.0.0 (230) over the cable with the control switch kept. **Pass; owner review pending** |


### Tally against the pass bars (Phase D, 2026-12-11 14:55 IST; realme RMX3853 Android 16 + MacBook Air, 0.4.132/0.4.133)

Owner, 14:50 IST: the night tests (overnight, screen-off Bluetooth copies, emulator re-runs) and the real call/text are
moved to tonight or later; fixes start now, so those rows will run on the next build, not on 0.4.133.

| Step | Pass bar | Result | Verdict |
|---|---|---|---|
| 1 | link back ≤ 60 s after the Mac wakes; 5/5 nights | lid closed 17 min: back 2 s into a dark wake, live at full wake (R9) | **met** (lid); nights **not run** (0/5, tonight) |
| 2 | Mac copy pasteable ≤ 3 s, 20/20 | 20/20 in 0.30–0.92 s (C1.1) + 3/3 (R2) + 10/10 (R4), all with the phone's screen on ("held") | **met** held; screen-off **not run** (needs the phone off the charger: tonight) |
| 2 | phone → Mac copy | 2/3 with no receipt (C2.6); on 0.4.135 3/3 with receipts over Bluetooth only (R14) | **met** |
| 2 | ring; notification | ring 2/2, stops from Mac and phone (C2.5); notifications arrive (C2.7) | **met** |
| 2 | 1 h idle < 1 % | 96 → 95 % (C2.13), whole-percent reading | **not proven** either way |
| 3 | second device joins with one tap; removal ≤ 1 min | not re-run on the frozen build; earlier Android 14 emulator: one Add, refused within 1 s | **not run** (moved); a second Mac does not exist here |
| 4 | 100 MB < 30 s; home < 10 s | 5.40 s transfer (R7), 9.4 s this morning; home 5.5 s / 8.2 s | **met**; one join took 24 s (end to end 32 s) |
| 4 | Phone Screen ~60 fps | 53–61 fps, 36–38 ms frame age (R8) | **met**; first try's link timed out after ~2 min |
| 4 | works with no shared Wi-Fi (phone Wi-Fi off) | 0.4.135: 35.1, 21.2, 11.6 s (R11, R12); with the by-name live scan: 7.3, 7.3, 21.3 s (R20, R22), incl. the phone's Wi-Fi going off seconds before | **met** (6 rounds); a join is 7 s when the phone's network is visible at the first live scan, else +14 s per scan (macOS: one live scan per 10 s) |
| 5 | one tap turns notification access on | realme: Android's box + one Allow (R5); Android 13/16 emulators passed on 0.4.131 | **met**; 0.4.132's timer change not re-run on emulators |
| 6 | relay | deferred by the owner | **not run** |
| — | cut mid-send (3.9 / 3.11b) | 6/6 identical, 0 "gave up" (C1.2) | **met** |
| — | click timing (3.16) | phone-side probe: 20/20 lifted within a frame, 2–11 ms after the up (R18 Wi-Fi, R19 cable) | **met**; late lifts seen only on Ferry's own tile (suspected same-process work) |
| — | cable rows (3.6 / 3.4 / 3.13 / 3.26, fast lane, Wired Internet long run) | waits for the USB-C to USB-C cable (Sunday) | **not run** |

Not possible here: a second Mac, real Android 13/14/15 phones and other makers, Intel Macs.

**Backlog (owner, 12-11 13:30 IST):** step 4 with the phone's Wi-Fi switched off (R3). Findings for after the tally: phone→Mac copy has no receipt (C2.6); a round asked over a dying session has no Bluetooth fallback (C2.8); Ferry should regain its own notification permission without waiting for the app to open, respecting a repeated off; Ferry should open the exact Notification access page (realme hides it); turning the phone's Wi-Fi off also ended the cable session for 2 s (07:46:17Z, "network: lost (the link was up)" → "session ended (usb)", suspected); Ferry's battery exemption read "optimised" after the idle hour (C2.13, suspected realme).

## The steps

Hours are focused work plus the phone tests. The size figures are estimates from how much code each step adds (Java compiles to about 20–25 bytes per line, Swift to about 60–80).

| # | Step | What the person gets | Work | Phone size | Mac size | Test that decides it |
|---|---|---|---|---|---|---|
| 0 | Settle the facts above that are still unknown: a 2-hour throwaway build (Mac advertises over Bluetooth LE, phone associates, presence watched for 1 h with the Mac's address changing) | nothing yet: a yes/no for steps 1 and 2 | 2 h | 0 | 0 | `onDeviceAppeared` fires after at least 2 Mac address changes. If not: bond first and retest; if still no, drop presence and keep only the association |
| 1 | Companion association, no profile: at pairing, one extra tap ("Allow Ferry to connect to MacBook Air?") | Android itself knows the Mac: Ferry may run and start in the background without battery-settings trips, and is woken when the Mac comes near (if step 0 says yes) | 6 h | +6 KB | +15 KB | overnight test (3.25): link back within 60 s of the Mac waking, 5 of 5 nights; no battery-optimisation prompt needed on a fresh install |
| 2 | Bluetooth LE side channel: a small encrypted channel over Bluetooth for when the two are not on the same Wi-Fi | wake, clipboard, a notification's title, "the Mac wants you" reach the phone with no shared Wi-Fi (café, office, phone on mobile data) | 14 h | +12 KB | +60 KB | with Wi-Fi off on the phone: copy on the Mac → pasteable on the phone within 3 s, 20 of 20; 1 h idle costs under 1% battery |
| 3 | Device keyring: the pairing key becomes a family; a trusted device can vouch for a new one | a second Mac, a tablet or a new phone joins with one confirm on a device you already have; no codes | 10 h | +8 KB | +45 KB | a second device joins with one tap and works with all the others; removing one device locks it out everywhere within 1 min |
| 4 | Private network when there is no Wi-Fi: Bluetooth asks the phone for its local-only hotspot, the Mac joins it for big transfers and Phone Screen | files and Phone Screen anywhere, no router, no internet needed | 12 h | +6 KB | +40 KB | no shared Wi-Fi: a 100 MB file in under 30 s, Phone Screen at 60 fps; the Mac is back on its own network within 10 s of the end. Costs the Mac its Wi-Fi while on: so only on request, never silently |
| 5 | Notification access in one tap: Android's own box on the step 1 association (owner chose this over the watch profile, 12-11, because that dialog says "watch") | "Allow notification access for Ferry?" → Allow, instead of the Settings page; SMS, contacts and calls keep their own Android prompts | 3 h | +1 KB (measured: dex +2.2 KB, +1.0 KB compressed) | 0 | fresh install, association made: one tap turns notification access on (Android 13 even while restricted; 14 QPR3+ after restricted settings are allowed) |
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

Measured 2026-12-11 (release build, stripped `Ferry` binary; file sizes move in 16 KB pages, so small steps look lumpy):

| Mac binary at | Bytes | Change | Plan budget |
|---|---|---|---|
| before steps 2–4 (acfd696) | 2,120,048 | | |
| step 2 (a0b2db5) | 2,192,384 | +72.3 KB (wire format and keys +38.2, Mac GATT service +34.2) | +60 KB |
| step 4 alone, on acfd696 (dafe8b5) | 2,237,952 | +117.9 KB | +40 KB |
| steps 2 + 4 merged (83a375a) | 2,293,760 | +173.7 KB | |
| step 3 merged (9209225) | 2,535,440 | +241.7 KB | +45 KB |
| today (c15c3ca) | 2,554,432 | +434.4 KB since acfd696 (+20 %) | +145 KB for 2–4 |
| today built with `-Osize` | 2,260,248 | −294.2 KB (−11.5 %; code section −16.6 %) | |

Owner 12-11: the limit is 5 MB (the CI gate), so this is accepted. The whole app is 3.0 MB on disk today (binary, 0.28 MB icon, 0.16 MB phone app, network helper), past the 2.7 MB planned
for after step 5. Step 3's keyring is about 115 KB of compiled code spread over dozens of functions (largest 5 KB): no single
cut. Swift came out at roughly 150–200 bytes per line of source, 3–5 times what the step budgets assumed.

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
