# Ferry Link wire protocol, version 1

The Mac listens on TCP port **47130** and advertises Bonjour `_ferrylink._tcp` under a generic name, `Ferry-` plus 4 hex digits, made once and kept (from 0.4.146; before that it used the computer's name). The TXT record `id` carries the Mac's id. Phones and the other Macs of the keyring tell Macs apart by `id`, never by the name. A phone falls back to the saved name only for a service with no `id`. The phone connects. Byte order is big-endian throughout.

## Framing

Every frame is `[u32 length][body]`, where `length` counts the body only. Maximum body size: 2 MiB. A larger frame closes the connection.

## Handshake (plaintext JSON bodies)

1. Phone → Mac: `{"v":1,"mode":"pair"|"resume","id":<phoneId>,"name":<str>,"ek":<b64 32 bytes>}`, plus `"nm":1` from 0.4.146 (see Names below).
2. Mac → Phone: `{"v":1,"id":<macId>,"name":<str>,"ek":<b64>,"auth":<b64 HMAC>}`, plus `"nms":<b64>` when the hello had `"nm":1`; or `{"err":<reason>}` followed by close.
3. Phone → Mac: `{"auth":<b64 HMAC>}`, plus `"nms":<b64>` when step 2 had it.

The Mac drops any connection that has not finished the handshake within 10 seconds.

**Leftover frames before the hello.** After a cut, the tail of the old session can arrive ahead of the new handshake (on the cable it was in flight; on the relay it was held for the next socket, see Relay frames below). Each side skips such frames instead of failing, at most 1,000 per handshake and never after it:

- **Mac, cable and relay:** a frame that is not a hello is skipped and logged once (`<kind>: skipping a leftover frame before the phone's hello`). On the cable the Mac also looks for the hello's shape byte by byte when the length is impossible.
- **Phone, cable and relay:** a frame that is not a plain JSON object with `err`, or with `ek` and `auth`, is skipped and logged once (`relay:` or `usb: skipping a leftover frame before the Mac's reply`). Sealed frames start with a counter nonce, never `{`. On the cable a zero frame (the Mac reopening) still makes the phone re-send its hello.
- **Phone, on its old relay session:** a plain handshake frame there (the Mac's answer to a newer hello, or its refusal) ends that session with "the Mac started a new relay session", not a cipher error.

**Masked keys in pair mode.** The `ek` fields carry X25519 ephemeral public keys. In resume mode they are sent as they are. In pair mode each side masks its key with a pad derived from the code, as in EKE:

- `wire = (ek with bit 255 set at random) XOR HKDF(code, label)`. The label is `"pw-p2m"` for the phone's key and `"pw-m2p"` for the Mac's.
- The receiver XORs with the same pad, then clears bit 255. X25519 ignores that bit, so randomizing it hides nothing and reveals nothing.

Why: if the keys travelled in the clear, the Mac's `auth` tag would let anyone who connected while a code was showing find the 6-digit code offline in about 5 seconds, and then pair. This was measured against an earlier build. With masked keys, a wrong guess yields a public key whose Diffie-Hellman result nobody knows. An attacker therefore gets exactly one online guess per code, and the code is burned by any attempt.

Remaining weakness: an honest X25519 key is always on the curve, never on its twist. Each observed transcript therefore rules out about half of the candidate codes. An active man-in-the-middle still has to commit to a single guess per pairing, which is about 1 in 500,000. Elligator 2 encoding would remove this; it is not available in CryptoKit or Android's platform APIs.

Key derivation. HKDF-SHA256 throughout, with salt `"ferrylink-v1"` (UTF-8) and 32-byte outputs:

- `dh = X25519(own ephemeral private, peer ephemeral public)`, raw 32 bytes.
- `ikm = dh ‖ code` in pair mode, where `code` is the 6-digit pairing code as UTF-8.
- `ikm = LT ‖ dh` in resume mode, where `LT` is the 32-byte long-term secret stored at pairing.
- `kAuth = HKDF(ikm, "auth")`, `kP2M = HKDF(ikm, "p2m")`, `kM2P = HKDF(ikm, "m2p")`.
- In pair mode only: `LT = HKDF(ikm, "lt")`. Both sides store it, keyed by the peer's id.
- `T = ekPhone ‖ ekMac`. The Mac's auth is `HMAC-SHA256(kAuth, "mac" ‖ T)` and the phone's is `HMAC-SHA256(kAuth, "phone" ‖ T)`. Both are verified in constant time.

Each session uses fresh ephemeral keys, so session keys are forward-secret with respect to `LT`. An attacker without the code (pair) or `LT` (resume) cannot produce a valid auth.

**Names** (SECURITY.md fix 4, from 0.4.146; `LinkNames.swift` and `LinkNames.java`, checked by the harness's NamesTests and the phone's NamesTest). Device names never travel in the clear between a new phone and a new Mac.

- **The phone's hello.** A new phone sends `"name":"Android"` (a placeholder) and `"nm":1`.
- **The Mac's answer.** A new Mac answering such a hello sends `"name":"Mac"` and `nms = seal(macName, "name-m2p")`.
  - Only the holder of the code (pair) or `LT` (resume) can derive `ikm` and open it.
  - The phone opens it only after verifying the Mac's `auth`.
- **The phone's auth frame.** The phone adds `nms = seal(phoneName, "name-p2m")`. The Mac opens it after verifying the phone's `auth`, before it stores the pairing or reports the session, so the stored name is the real one.
- **Sealing.** `seal(name, label) = AES-256-GCM(key = HKDF(ikm, label), nonce = 12 zero bytes, aad = T)`, sent as ciphertext ‖ tag.
  - The name is UTF-8, cut at 128 bytes between characters.
  - Each key seals one message, and `ikm` is new every session, so the fixed nonce is never reused.
  - A sealed name that doesn't open leaves the placeholder; the session still opens.
- **Compatibility for one release:**

  | Phone | Mac | Result |
  |---|---|---|
  | old | new | The Mac gets no `nm`, so it answers with its real name in the clear and no `nms`. The old phone sends its real name in the clear, as before. |
  | new | old | The old Mac ignores `nm` and `nms`. It shows the phone as "Android". The phone takes the Mac's clear name. |

- **Still in the clear:** the keyring's join hello and answer (`"mode":"join"`, the device names shown for the confirm), and the Mac ↔ Mac keyring sync hello.

## Encrypted frames (after step 3)

Body: `nonce(12) ‖ AES-256-GCM ciphertext ‖ tag(16)`. The nonce is 4 zero bytes followed by a u64 counter, which starts at 0 in each direction and increases by 1 per frame. The receiver requires the exact next counter.

The plaintext's first byte is its type:

- `0x01`: a UTF-8 JSON message.
- `0x02`: a file chunk, `u32 fileId ‖ data` (at most 256 KiB of data).
- `0x03`: a screen-mirror video frame, phone → Mac: `u8 flags ‖ u64 ptsMicros ‖ H.264 Annex B`. flags: 1 = stream header (SPS + PPS), 2 = keyframe, 4 = camera stream (phone as webcam) rather than the screen.

## Messages (`"t"` field)

| t | Direction | Fields |
|---|---|---|
| `welcome` | Mac→phone | `paired` (bool) |
| `info` | phone→Mac | `model`, `android` |
| `battery` | phone→Mac | `level` (0–100), `charging`; optional `uah` (charge counter, µAh) and `ua` (current, µA; sign is the maker's) when the phone reports them |
| `battery_mode` | phone→Mac | `allowed` (Android lets Ferry run in the background), `flipped` (it was allowed once and is optimised now); sent with every session start, on unlock and when Ferry's screen opens |
| `battery_setup` | Mac→phone | none: the phone opens Android's battery pop-up (and posts a tap-to-open notice when Android blocks the start) |
| `update_result` | phone→Mac | `ok` false, `status` (PackageInstaller status), `key` (true when the update was refused because the installed copy has another signing key: the Mac asks for one reinstall) |
| `battery_req` | Mac→phone | none: the phone answers with one `battery` message now (battery hour, test hook `battread`) |
| `open_url` | Mac→phone | `url` (http/https only): the page in the Mac's front browser (P4.2, menu "Open … Page on Phone", test hook `openurl` sends example.com); the phone opens it, or posts a tap-to-open notification |
| `open_url_result` | phone→Mac | `opened`: true when the browser opened, false when only the notification could |
| `clip` | both | `text` |
| `notif` | phone→Mac | `key`, `app`, `appName`, `title`, `text`, `reply` (bool) |
| `notif_rm` | phone→Mac | `key` |
| `reply` | Mac→phone | `key`, `text` |
| `dismiss` | Mac→phone | `key` |
| `ring` | Mac→phone | |
| `relay` | Mac→phone | `url` (the Mac's relay; "" = far apart off), `bigOverData` (bool, P3.4: the Mac's opt-in "Phone Screen and Big Files over Mobile Data"; absent = false). Sent on every session and when either changes |
| `photo_refused` | phone→Mac | `id`, `name`, `size`, `why` (`relay`, `relay_on` or `setting_off`): a Recent Photos pick (`photo_get`) over 20 MB kept on the phone while far apart (P3.4); the Mac shows the reason in the Photos window |
| `file` | both | `id`, `name`, `size`, `clip`; from 0.4.146 also `rid` (resume id, same for every try) and `from` (start offset); then 0x02 chunks |
| `file_end` | both | `id` |
| `file_q` | both | `rid`: how much of this resumable send already arrived (P4.4, 0.4.146) |
| `file_have` | both | `rid`, `have` (bytes kept; 0 = none). The re-send then carries `"from": have` in `file`; a half file is kept 15 min. A half file is resumed only for the same `size`. Old peers never answer: the sender waits 10 s (20 s on the relay) and starts from 0 |
| `file_bad` | both | `rid`: the receiver can't continue or discarded this send (0.4.147); the sender sends the file whole again with a new `rid` (the phone, if its send already ended, says "Not sent: share it again") |
| `file_cancel` | both | Stop a transfer (0.4.198). One: `dir` (`to_mac` or `to_phone`, the way the file flows), `id` (the stream's file id) and/or `rid`; all, both ways: `"all": true`. The side that cancels stops at once (no `file_end`), removes its half file, keeps no resume and refuses later `file`/`file_q` for that `rid` (answering `file_cancel`, and `file_have` 0); the other side does the same and never answers with a cancel. A cancel that matches nothing is ignored. Older peers ignore it; their chunks for the stream are dropped by the receiver |
| `mirror_start` | Mac→phone | Mac's mirror window opened. The phone asks the user (Android requires consent per session) |
| `mirror_stop` | Mac→phone | window closed |
| `mirror_key` | Mac→phone | decoder lost sync: resend the stream header and a keyframe |
| `camera_start` | Mac→phone | `front` (bool). Phone opens the camera (permission asked once) and streams 1280×720 H.264, video flag 4 |
| `camera_stop` / `camera_key` | Mac→phone | stop the camera / resend header and keyframe |
| `camera_state` | phone→Mac | `state`: asking / on / off; `rot` sensor orientation (degrees); `front`; `reason` when off |
| `hotspot_prompt` | Mac→phone | ask the user to turn the hotspot on: notification, and the tethering screen opened directly when "Display over other apps" is allowed |
| `hotspot_wait` | phone→Mac | `why`: "locked" (0.4.149): the hotspot comes on after the unlock; the Mac waits up to 2 min with an "Unlock your phone" notification instead of asking for the password |
| `hotspot_state` | phone→Mac | `on`: true when the hotspot is already on (best effort) |
| `mirror_state` | phone→Mac | `state`: `asking`, `on` (with `w`, `h`, `rot` = Surface.ROTATION_*), `off` (with `reason`) |
| `otp` | phone→Mac | `code`, `from`: a one-time code read from an incoming SMS |
| `sms_send` | Mac→phone | `to`, `text`, `id` |
| `sms_result` | phone→Mac | `id`, `ok`, `error` |
| `ping` | both | the Mac sends one every 10 s and drops the connection after 30 s without hearing from the phone; the phone sends one every 25 s and drops it after 30 s of silence from the Mac |
| `pong` | phone→Mac | the phone's answer to each `ping` |
| `mac_beacon` | phone→Mac | the phone is about to make an Android companion association: start the Mac beacon now (may ask for Bluetooth on the Mac) |
| `mac_beacon_state` | Mac→phone | `state`: `advertising`, `starting`, `off`, `poweredOff`, `unauthorized`, `unsupported` or `failed`; sent on `mac_beacon` and on every change |
| `mac_ring` / `mac_ring_stop` | phone→Mac | ring this Mac (find my Mac): a sound and a small window with Stop, for 30 s at most; also over Bluetooth |
| `mac_ring_state` | Mac→phone | `on`, `failed` |
| `mac_media` | phone→Mac | `cmd`: `play_pause`, `next` or `previous` only; the Mac presses that media key (needs Accessibility), never while it shows the phone's own player in Now Playing |
| `mac_media_result` | Mac→phone | `cmd`, `ok`, `why`: `nothing_else_playing`, `needs_accessibility` or `unknown` |
| `mac_battery` | Mac→phone | `pct` 0–100, `charging` (true on AC power too); only Macs with an internal battery send it: on each link, on changes (30 s apart at most once, at once when charging changes) and every 10 min |

`info` also carries `companion`: `on`, `off` or `unsupported` (the phone's Android companion association with this Mac), and `"direct":1` when the phone's direct-path switch is on (P3.5; absent otherwise). The Mac tries a direct path only for a phone that sent it.

`direct_switch` (Mac→phone, test only): `{"t":"direct_switch","on":bool}`, sent by the Mac's `direct:on` / `direct:off` test hook, which sets the Mac's own switch too. The phone stores its switch and sends `info` again.

Unknown `t` values are ignored, never treated as an error.

## Direct sessions (P3.5, off by default)

When both switches are on and the current session is the relay one, the Mac sends an offer note, the phone answers, and both punch UDP for 2 s (`DirectAttempt`). On a win the phone runs the normal resume handshake over the punched path, and the session's `kind` is `"direct"` (no host address, so it is never saved as the Mac's address).

- **Datagrams.** `0xFE ‖ packet number (u64) ‖ AES-256-GCM(...)`, at most 1,200 bytes, keys from the attempt's punch secret. Authenticated by the seal only; the peer address follows the newest authenticated datagram.
- **Reliability** (`DirectStream`). Selective repeat with a 64-segment SACK bitmap, RACK-style loss detection and an RFC 6298 RTO, AIMD congestion control, a 1 MB send buffer, a ping after 15 s idle, dead after 45 s silent or 20 s with data unacked. A clean close sends a close datagram three times.
- **Fallback.** The relay session is parked, not closed (`direct.standby` on the Mac, `relayStandby` on the phone). When the direct session ends, both go back to the parked relay session if it is still open. A failed attempt (no answer in 5 s, no win, no data 3 s after the punch) closes only its socket. A nearby link (Wi-Fi, cable) replaces direct and closes the parked relay session.

## Mac beacon (Bluetooth LE, not on the link)

While a phone is paired and Bluetooth is allowed for Ferry, the Mac advertises one 128-bit service UUID and the local name `Mac` (never the computer's name). macOS lets an app advertise only those two fields, so the token is the UUID itself:

- `slot = floor(unix seconds / 900)` (15 minutes).
- `UUID bytes = 7A 1F 00 02 ‖ HMAC-SHA256(LT, "ferry-mac-adv" ‖ u64be(slot))[0..12]`, written in UUID-string order.
- Test vector: LT = bytes 0x00…0x1F, slot 1984000 → `7A1F0002-7DD6-9580-5896-E3BDC750D89C` (checked by ferry-harness and by android/test/MacTokenTest.java at every phone build).

With several phones paired, the Mac advertises the token of the phone that connected last. The Mac re-advertises at each new slot and whenever the system dropped the advertisement. Without a Bluetooth permission it starts only on the phone's `mac_beacon`, never at launch.

The phone uses it once: Android's companion association dialog (`CompanionDeviceManager.associate`, no device profile) filters on the UUIDs for slots s−1, s and s+1, so only its own Mac matches. Afterwards Android watches the associated device for presence and binds `MacPresenceService`, which reconnects the link at once.

## Bluetooth side channel (ecosystem step 2, not on the link)

A small encrypted channel over Bluetooth LE GATT for when the phone and the Mac share no network and no cable (café, office, phone on mobile data). It carries only these, as the link's own JSON messages:

| t | Direction | Notes |
|---|---|---|
| `wake` | Mac→phone | try the normal link now (sent when the Mac wakes and 5 s after Ferry starts, if no session) |
| `clip` / `clip_ok` | both | clipboard text with the link's rules (concealed/transient Mac copies and Android-sensitive copies never sent); a Mac copy still waits for the link too and is dropped there once the phone sends `clip_ok` |
| `notif` | phone→Mac | `key`, `app`, `appName`, `title` only: never the text, a code or reply actions (both sides strip them) |
| `ring` / `ring_stop` / `ring_state` | Mac→phone / answer | as on the link |
| `mac_ring` / `mac_ring_stop`, `mac_ring_state`, `mac_battery` | phone→Mac / Mac→phone | as on the link |

Anything else is ignored. It is used only while there is no session; when the link comes back the phone closes Bluetooth, and the Mac drops what was waiting.

**GATT.** The Mac publishes a primary service whose UUID is its beacon token (see "Mac beacon") for the current and the previous slot, so a connection made just before the 15-minute change survives it; older slots are removed. Characteristics: `7A1F0003 ‖ token[4..16]` (write with response, phone → Mac) and `7A1F0004 ‖ token[4..16]` (notify, Mac → phone). No Bluetooth pairing or bonding: the channel is encrypted by Ferry.

**Keys.** `K = HKDF(LT, "ferry-ble-v1")` (the link's HKDF, salt `"ferrylink-v1"`). After subscribing to notify, the phone writes a hello `01 ‖ 01 (version) ‖ salt_phone(16)`; the Mac answers with its own hello `01 ‖ 01 ‖ salt_mac(16)`, both fresh random. Then `ikm = K ‖ salt_phone ‖ salt_mac`, `k_p2m = HKDF(ikm, "ferry-ble-p2m")`, `k_m2p = HKDF(ikm, "ferry-ble-m2p")`. Each message is sealed whole with the link's frame cipher (AES-256-GCM, nonce = 4 zero bytes ‖ u64 counter from 0 per direction, the receiver requires the exact next counter). A replayed, skipped, reordered or tampered frame fails and ends the channel; a frame recorded on another connection opens on none (both salts are new each time).

**Framing.** A sealed message (at most 4096 bytes of JSON + 28) is cut to the ATT payload (MTU − 3; the phone asks for 517): first packet `02 ‖ u16be total ‖ bytes`, then `03 ‖ bytes`. A message over 4 KB is refused by the sender and logged (`refused clip, N bytes`), and a receiver refuses an announced size over 4124, a continuation without a start or more bytes than announced.

**Who connects, and when** (battery). The phone is the only one who connects (macOS cannot connect to a phone that is not advertising a service). It connects only while its link is down, it has the companion association, and Android's presence says the Mac is near (or presence has said nothing since Ferry started: one try per 10 min), and one of these happens:
- the phone has a clip or a notification to send;
- the screen comes on (after 4 s, or at once if the link has been down over 30 s), or the link went down with the screen on; the connection is then held while the screen stays on, so a Mac copy is ready to paste;
- the Mac asked: with something waiting and no phone connected, the Mac advertises `want = 7A1F0005 ‖ HMAC-SHA256(LT, "ferry-mac-want" ‖ u64be(slot))[0..12]` instead of its token, for at most 2 minutes. While its link is down and the Mac is near, the phone keeps one low-power filtered scan for the want tokens of slots s−1..s+1 (registered with a PendingIntent, matched by the Bluetooth chip, renewed every slot and on the link's retry alarm).

Finding the Mac is a single 8 s scan for the token (or want) UUIDs of slots s−1..s+1, never continuous. The phone disconnects after 60 s without a message (with the screen off) and asks for the connection's low-power interval once set up. Test vector: LT = 0x00…0x1F, salt_phone = 0x40…0x4F, salt_mac = 0x50…0x5F → K = `16f5c412…181e4b37`, k_p2m = `4aade641…3a2f921c`; the phone's first frame for `{"t":"ring"}` and the want token for slot 1984000 (`7A1F0005-FC6E-6163-F04E-2D760B7048DE`) are checked by ferry-harness and android/test/BleWireTest.java at every phone build.

**Permissions.** Phone: Nearby devices (scan, already held for the beacon probe; connect, asked once the first time the channel is needed, with one line of why: never a setup step). Mac: the Bluetooth permission the beacon already has.

**Logs** (never content): `Bluetooth channel: phone connected / phone disconnected / in clip / out ring / clip waits for the phone / refused …` on the Mac; `ble: connected (why) / disconnected (why) / in wake / out notif / listening for the Mac / Mac not found in 8 s` on the phone.

## Private network (ecosystem step 4)

When the Mac and the phone share no Wi-Fi and the person asks for a big job (a file of 5 MB or more, or Phone Screen), the Mac asks the phone for Android's local-only hotspot (`WifiManager.startLocalOnlyHotspot`: no internet, Android picks the name and password), joins it, and the link comes up over it. These are plain link JSON messages, so either carrier can send them: the link today, the Bluetooth side channel (step 2) once it sets `PrivateNet.sideChannel` on the Mac and passes incoming `privnet_*` messages to `LinkController.privnet.handle` / `PrivNet.onMessage` on the phone (answers go back the way the request came).

| t | Direction | Fields |
|---|---|---|
| `privnet_start` | Mac→phone | `why`: `file`, `screen` or `test`. Start the hotspot (or answer again with the running one). |
| `privnet_state` | phone→Mac | `state`: `asking`: the phone is asking for "Nearby devices" (`NEARBY_WIFI_DEVICES`, never for location; first use only). The Mac waits up to 75 s instead of 25. |
| `privnet_ready` | phone→Mac | `ssid`, `pass` (never logged), `sec` (`wpa2`, `wpa3-transition`, `wpa3`, `open`), `band` (`2.4`, `2.4+5`, … or `any`) |
| `privnet_fail` | phone→Mac | `why`: `permission`, `unsupported`, `incompatible` (the phone's own hotspot is on), `background` (Android refused: not in the foreground), `disallowed`, `no_channel`, `generic` |
| `privnet_busy` | Mac→phone | the Mac still uses the hotspot; sent every 30 s from joining until it leaves |
| `privnet_stop` | Mac→phone | the Mac is done (sent just before it leaves): turn the hotspot off. Sent over the link and Bluetooth; `rd` (from 0.4.157) is the round's id from `privnet_start`'s `rd`, and a phone ignores a stop for another round. On a re-ask with the network still up the phone forgets the last round's session state |
| `privnet_stopped` | phone→Mac | `why`: `idle` (no `privnet_start`/`privnet_busy` for 2 min), `mac_left` (the Mac's link over the hotspot ended and didn't come back in 10 s), `system` (Android stopped it). The Mac goes home. |

Wake: once joined, the Mac sends the UDP datagram `ferry-wake privnet <nonce> <tag>` (SECURITY fix 7, format in WakeTag.swift) to port 47131 of its router on that network (the phone) every second until the link is up. The phone, with its hotspot on, connects back to the sender (closing a Wi-Fi session it still holds to the Mac's old address). A session from that address never becomes the Mac's saved phone address.

The Mac's side of a round (LinkCore/PrivNet.swift, tested by ferry-harness): ask (25 s) → one line ("Your Mac will leave <Wi-Fi> for about a minute to reach the phone directly."; for Phone Screen "while Phone Screen is open") → 2 s later save the marker ("must return to <ssid>", UserDefaults `privnetMarker`) and join (40 s) → wake until the link is up (20 s) → run the job → 2 s after the last job ends: `privnet_stop`, then back to the Mac's own Wi-Fi (rejoin it by name, else Wi-Fi off and on so macOS picks its usual network). It also goes back when the phone's link is gone 10 s, the phone stops the hotspot, the cable link comes, after 15 min (2 h for Phone Screen), on the menu's "Back to <Wi-Fi> Now", at quit (Wi-Fi off and on), and at the next launch when the marker is still there (crash).

It is used only when there is no link but a side channel to ask over: a link over a shared network or the cable is already the better path. Off switch: `defaults write io.github.ferry-mtp.Ferry privnetOff -bool YES`.

Test hooks (Mac, `linkTestHook` only, `dev.ferrylink.cmd`):
- `privnet:test`: one round now, even on a shared Wi-Fi (the request goes over the link). The private link is held while something runs on it (send a file, open Phone Screen), else about 30 s, then the Mac goes home.
- `privnet:test:<path>`: one round that sends that file over the phone's network, then goes home.
- `privnet:abort`: back to the Mac's own Wi-Fi at once.
- `privnet:state`: logs the round's state.

## Relay auth (P3.2, not yet used by the link)

This section covers how the Mac and the phone authenticate to the relay when they are far apart. The relay is a Cloudflare Worker with one Durable Object (a "room") per paired Mac and phone; its code is in `relay/` and its README is `relay/README.md`. The relay never holds the pairing secret. Both values below come from LT (the pairing secret) with the link's HKDF-SHA256 (salt `ferrylink-v1`). Each has its own label, so neither one reveals LT, the link's keys, or the other value.

- `room id = HKDF(LT, "ferry-relay-room")[0..16]`, written as 32 lowercase hex characters. It names the Durable Object. It comes only from the secret, never from the pair id or any name, so it can't be guessed from public data.
- `auth token = HKDF(LT, "ferry-relay-auth")`, 32 bytes. It is sent as `Authorization: Bearer <64 lowercase hex>` and never in the URL.
- Both sides of a pair use the same token. Separate tokens for each side would add nothing, because either side can derive both of them. The side is sent in the `Ferry-Side: mac|phone` header. That header only routes frames and is not authenticated.
- Trust on first use: the room stores SHA-256 of the first token it receives. It compares every later token's hash in constant time and answers 401 if they differ. Apart from that hash, it stores only frames held for a side that is waking. Those are deleted when delivered or after 60 s. Each frame is at most 64 KB, and the room keeps at most 32 frames or 256 KB per side.
- What the relay sees: IP addresses, timing, frame sizes, the room id, and the token while it is in transit (inside TLS). Frames are already sealed with the link's session keys. The relay can drop, delay or replay them, but it can't read or forge them. It logs only sizes and outcomes.
- Test vectors (fake secrets) are in `RelayToken.vectors` (Sources/LinkCore/RelayToken.swift). ferry-harness checks them, and so does android/test/RelayTokenTest.java. For LT = bytes 0x01…0x20: room `5169cd916fcd63e48ab30629b087f79e`, token `7b7eb3ff348eed81b75ffeb60b125c8d6063125cb53202d8e9a0ed10ebebea07`.

### Relay frames and the free tier (P3.7)

- **Frame.** Each WebSocket message is binary: `class(1) ‖ sealed link frame`. The relay forwards it whole, and the receiver drops the class byte before opening the frame.
- **Classes:**
  - `0` wake and link control (hello, close);
  - `1` address exchange for the direct path (P3.5);
  - `2` mailbox item (clipboard text, a notification, a text reply).

  Any other value closes the socket with 1003. A message shorter than 2 bytes or longer than 64 KB is refused.
- **The class byte is cleartext and not authenticated.** Only the two members of a pair can send into their room, so mislabelling only spends their own quota. The receiver should still reject a frame whose sealed message type doesn't match its class (P3.4).
- **Class 1: direct-path notes (P3.5, `DirectNote.swift` / `.java`).** One offer (Mac → phone) or answer (phone → Mac), at most 2,048 bytes: `version 1 ‖ kind (1 offer, 2 answer) ‖ 12-byte nonce ‖ AES-256-GCM(JSON)`, aad = the first 14 bytes. Keys are `HKDF(session ikm, "direct-note-m2p")` and `"direct-note-p2m"`, so they are bound to the relay session that carried the handshake; an offer from another session does not open. Notes are sealed outside the session's frame counter and never enter the link byte stream. The JSON holds candidates `"c"`, a nonce `"n"` and, in the answer, `"re"` (the offer's `n`). Details in `docs/P3.5-DIRECT.md`.
- **`busy:address`.** When the relay sheds a class-1 message it answers with the text `busy:address`. Only that direct attempt is lost; the relay link carries on.
- **Holding.** A class 0 or class 2 frame for an absent side is held for up to 60 s. A class 1 frame is dropped, because an address is only useful live.
  - When a side opens a new socket, the frames it sent on its old one that are still held are dropped: they are the tail of an ended session and would break the next handshake.
  - Frames held for that side (such as the other side's hello) are delivered, oldest first (`relay/src/hold.js`, checked by `node relay/test/held.mjs`).
- **Frame classes.** Handshake, stale-session markers and keepalive pings use class 0 (`RelayTransport.sendControl` on the Mac, `RelaySocket.sendControl` on Android) so they are shed last (past 97 % of the account's day). Address exchanges use class 1 (shed past 85 %). Encrypted mailbox traffic (clipboard, notifications, texts, small files) uses class 2 (shed first past 70 %).
- **Shedding.** The relay counts in 1/20 of a Cloudflare request: a connection is 20, an incoming message is 1. The count resets at 00:00 UTC.
  - A room may send 2,000 frames a day.
  - Of the account's 100,000 requests a day, past 70 % class 2 is refused, past 85 % class 1 too, and past 97 % connections and wakes as well.
  - A refused frame gets the text message `busy:<wake|address|mailbox>` and the socket stays open.
  - A room over its quota, or a connection at 97 %, is closed with code **4429** and the reason `far apart is busy today; nearby works`. The Mac shows the reason as it is and does not retry before the next UTC day, except for wakes.
- **Where it's written down.** The thresholds and the Meter batching are in `relay/src/policy.js`, and `node relay/test/load.mjs` prints the shedding order.

### Waking the phone (P3.3, P3.6)

The relay can wake a phone whose Ferry process is asleep or dead. It sends a push that carries only `{"t":"wake"}`. There is no content, no room id and nothing about the pair. Both endpoints use the room's Bearer token and `Ferry-Side` header, as above. The code is in `relay/src/push.js` and is checked by `node relay/test/wake.mjs`.

- **`POST /v1/push/<room id>`** stores the phone's push target. Either side may register it. Today the phone sends its token to the Mac in a `push_token` link message (`{"fcm": "...", "up": "..."}`), and the Mac registers that body as it is.
  - The body is `{"fcm": "<FCM registration token>"}` or `{"up": "<UnifiedPush endpoint>"}`. If both are set, FCM wins. If neither is set, or both are empty, the target is cleared.
  - Answers: `204`, or `400` with the reason. `DELETE /v1/push/<room id>` also clears the target (`204`).
  - A UnifiedPush endpoint must be https on the default port, with no user or password, a host name (not an IP address) and no local name (`localhost`, `.local`, `.internal` and the like). It may be at most 2,048 characters. This stops the relay being used to reach private addresses.
- **`POST /v1/wake/<room id>`** sends the wake.
  - With FCM: an HTTP v1 data message at high priority with a 60 s TTL. The Worker signs an RS256 JWT with the service-account key (secret `FCM_SA_JSON`) and keeps the OAuth token about 55 min per isolate.
  - With UnifiedPush: a `POST` of `{"t":"wake"}` to the endpoint, with headers `TTL: 60` and `Urgency: high`. Redirects are not followed.
  - Answers:
    - `202` sent;
    - `404` no target;
    - `429` busy (the body is the busy reason);
    - `425` too soon (one wake per room per 5 s; retry in a few seconds, unlike busy);
    - `501` FCM is not configured on this relay;
    - `502` the push service refused. If it said the token or endpoint no longer exists (FCM `UNREGISTERED`, UnifiedPush 404 or 410), the room forgets the target.

  The caller never sees the push service's response body.
- **Free tier.** A push registration and a wake each count as one request (20 units). They also count toward the room's 2,000 a day, and either can be refused as busy (`429`). A wake is in the `wake` class, so it is refused only past 97 % of the account's day.
- **Phone side** (`android/src/.../Push.java`):
  - The github build uses FCM when Google Play services is on the phone and the build has Firebase settings (`android/push.properties`). Otherwise it uses UnifiedPush.
  - The fdroid build has no Google code and uses UnifiedPush only.
  - A wake calls `LinkService.ensure` and then `LinkService.wakeFromPush(ctx, "fcm"|"unifiedpush")`. A new token or endpoint is stored in the link prefs as `pushToken` or `pushEndpoint`, and then `LinkService.pushTokenChanged` is called.
- **UnifiedPush connector**, `UnifiedPushReceiver`, written without the library:
  - Ferry sends `org.unifiedpush.android.distributor.REGISTER` (extras `token`, `application`, `message`) to the saved distributor if it is still installed, otherwise to the first one installed.
  - It receives `org.unifiedpush.android.connector.NEW_ENDPOINT`, `MESSAGE` (`bytesMessage`, `id`; acknowledged with `MESSAGE_ACK`), `UNREGISTERED` and `REGISTRATION_FAILED`.
  - Every broadcast must carry the random token Ferry registered with; anything else is ignored. Endpoints that aren't https are refused on the phone as well.
  - The extra names were written from the public protocol description without the spec at hand. Check them against a real distributor (P3.6 test).
- **Plaintext wake.** The UnifiedPush wake is not Web Push encrypted. It needs a distributor whose server takes a raw `POST` body, which ntfy does. That's fine because the body is the constant `{"t":"wake"}`.

## USB control (not on the link)

Mouse and keyboard control goes over the USB cable, not the network: the Mac registers three HID devices on the phone with Android Open Accessory 2.0 (`ACCESSORY_REGISTER_HID` = 54, `SET_HID_REPORT_DESC` = 56, `SEND_HID_EVENT` = 57, `UNREGISTER_HID` = 55): a one-finger touchscreen (absolute 0–32767, the phone's natural orientation), a boot keyboard, and a consumer-control device (Home 0x223, Back 0x224). No phone app, ADB or permission is involved, and MTP keeps working. Ids are random per run: re-registering an id the phone still held wedged this phone's USB stack in testing.

## Device keyring (ecosystem plan step 3)

The pairing key becomes a family: devices that trust each other, any of which can add a new one (with one confirm) or remove one. Code pairing (above) still works; existing pairings keep their LT and work unchanged.

**Identity.** Each device makes one X25519 key pair on its first run after the update (Mac: `~/Library/Application Support/FerryLink/keyring.json`, 0600; phone: the `link` prefs, `kr_priv` / `kr_pub`). Fingerprint = first 16 bytes of SHA-256(public key), hex.

**The list.** Members (key, id, name, kind `mac` or `phone`; a tablet is a `phone`) plus removed keys. Text form, which is also the wire form:

```
ferry-keyring 2
m <key b64> <id b64> <name b64> <kind> <skey b64 or ->   (one per member, lines sorted)
r <fingerprint>                                          (one per removed key, sorted)
s <member fp> <signer fp> <signature b64>                (one per signed add, sorted)
```

**Signed adds.** `skey` is the device's Ed25519 public key; its private key is `HKDF(raw X25519 private key, "keyring-sign")` used as the Ed25519 seed, so nothing new is stored. A signature covers `"ferry-keyring add\n" ‖ b64(key) ‖ "\n" ‖ b64(id) ‖ "\n" ‖ kind ‖ "\n" ‖ (b64(skey) or "-")` (not the name, so a rename keeps it). Only signatures that verify are kept, one per (member, signer), the smallest text wins. A device's own list trusts itself and every member signed by a trusted member, repeatedly; a removed key never counts. A list heard from another device is read as before (every key not removed). Each device signs: a device its person confirmed with the join number (both ends), every member it trusted when it first loads a `ferry-keyring 1` list, the sender's own entry when it holds a code pairing with the sender, and the sender's own entry again when it had signed it and the sender now lists its signing key. A known key given a different `skey` is removed, like a changed id or kind. Old `ferry-keyring 1` lists (5-field lines, no `s` lines) are still read; devices from before signed adds can't read version 2.

`version` = members ever added + keys removed; `digest` = first 8 bytes of SHA-256(text), hex. Merging is a set union of members and of removed keys, so every device ends with the same list whatever order updates arrive in. A removed key never comes back (a device that re-joins makes a new key; a new key for an id retires the old one). Lists are only accepted over links already authenticated between members, so the link vouches for the sender. Ed25519 is not in the platform APIs of every Android 13 phone, so the phone uses its own RFC 8032 code (`Ed25519.java`, checked against the RFC vectors and the JDK).

**Pair secrets.** For two members: `HKDF(X25519(own identity, peer identity) ‖ lower public key ‖ higher public key, "keyring-pair")` (keys compared as bytes; an all-zero DH is refused). It is used exactly like LT in resume mode. The server uses a code pairing's LT if it has one, else the derived secret; the connecting side tries each secret it has for the id in the server's answer (LT first), so the handshake itself is unchanged. No group secret exists: a removed device only knew its own pair secrets, which every member stops accepting.

**`keyring` message** (both ways, also Mac ↔ Mac): `{"t":"keyring","list":<text>}`. The Mac sends it at the start of every phone session and after every change; the receiver merges, and answers with its own list only if that differs from what it received (both stop after one round). Old phones ignore it. `keyring_log`: Mac → phone asks the phone to log its list; phone → Mac `{"t":"keyring_log","lines":[…]}` (ids, names, kinds, short fingerprints; never secrets).

**Join (mode `"join"`).** A new device asks a member to add it; the member's person confirms. Plain frames, client → server:

1. `{"v":1,"mode":"join","id","name","kind","commit":b64(SHA-256("ferry-join" ‖ ek ‖ idk))}` (ek: a fresh X25519 key; idk: the identity key)
2. server: `{"v":1,"id","name","kind":"mac","ek","idk","sk"}`, or `{"err"}` (busy; this Mac was removed; an old Mac says "bad mode")
3. client: `{"ek","idk","sk"}`; the server checks them against the commitment. `sk` (each side's signing key, 32 bytes) is bound by the transcript; an older device sends none.

`ikm = X25519(ek, ek') ‖ SHA-256(frame 1 ‖ frame 2 ‖ frame 3, as sent)`; `c2s = HKDF(ikm, "join-c2s")`, `s2c = HKDF(ikm, "join-s2c")`; the number both screens show = `u32be(HKDF(ikm, "join-sas")[0..4]) mod 1 000 000`, 6 digits. The commitment stops a man in the middle from choosing keys after seeing both sides, so he gets one 1-in-a-million guess. The server asks its person "Add <name> to your Ferry devices? Click Add only if <name> shows 123 456." (a notification with Add / Don't Add; a window if Ferry's notifications are off), then, encrypted, sends `keyring` (the list with the new member) and `join_ok`, or `join_no` with `why`. The joiner accepts the list only if it holds both handshake keys (and the server's `sk`) under the right ids; after the server added and signed it, the joiner signs the server. At most one waiting request and 5 per 10 minutes per Mac; an unanswered request ends after 2 minutes.

**Mac ↔ Mac.** Each Ferry Mac's Bonjour record carries TXT `id=<macId>`. A Mac browses `_ferrylink._tcp` while its keyring has another Mac, and dials each Mac member whose list may differ (at every change, then every 15 s until compared): resume handshake with `"kind":"mac"`, swap `keyring` messages, close. The server never treats such a session as a phone. A Mac that was just removed is dialed once with the farewell secret (derived from its removed key), so it learns it was removed, stops using keyring secrets and tells its phones.

**Removal.** On the device where the person removes it (Mac menu: Your Ferry Devices → the device → Remove): its keys are marked removed, a code pairing with it is deleted, its open session is closed, and the list goes at once to the connected phone and to every Mac member in reach. Every device that merges the list closes the removed device's session, deletes any code pairing with it and refuses its handshakes (`{"err":"removed from your Ferry devices"}`). A phone whose Mac was removed forgets that Mac.

**Old apps.** An old phone keeps its code pairing (resume with LT, no `kind` in the hello) and ignores `keyring`. An old Mac answers `join` with "bad mode" and never sends `keyring`, so a new phone behaves as before with it.

**Limits of this build.** The Mac still serves one phone session at a time (a second phone or tablet that connects replaces the first, and they then take turns reconnecting). The phone keeps one Mac link at a time: it moves to another Mac of its devices only when its own Mac stops answering and the other one is seen on Bonjour (matched by name). Joining is offered on the phone (Join without a code) and between Macs (Join Another Mac's Devices); a phone cannot yet vouch for a new device or remove one.

### Test hooks (Mac, `dev.ferrylink.cmd`, only with `linkTestHook`)

| Hook | Does |
|---|---|
| `keyring` | logs the list (version, digest, each device with id, kind, short fingerprint, code pairing or keyring), the Mac ↔ Mac sync state, and asks the connected phone to log its own list |
| `keyring:remove:<id>` | removes that device as the menu does (no confirm window) |
| `keyring:approve` / `keyring:deny` | answers the newest waiting join request, as Add / Don't Add |
| `keyring:join` | this Mac joins the first other Ferry Mac it finds on the network (no windows; the number is logged) |
| `keyring:sync` | compares lists with the other Macs now |

Phone side, no new hook: Join without a code in Ferry's pair box, or the existing `ACTION_PAIR` intent with a `host` and no `code`.

Without a phone: `scripts/keyring-e2e.sh` runs the phone's real `Link.join` and `Link.open` (host stand-ins for `android.util.Base64` and `org.json` in `android/test-e2e`) against the Mac's real `LinkServer` (`FERRY_KEYRING_SERVE=<port> ferry-harness`, loopback only, no Bonjour).

## Ferry 2.2.0 Modular Continuity Extensions

All extensions below are strictly lazy (zero buffers/encoders/displays allocated until opened), RAM-capped, and ignore unknown messages on older peers for backward compatibility.

| Subsystem | Messages / Wire Format | RAM & Safety Bounds |
|---|---|---|
| Per-App Windows (`AppStream` / `AppCatalog` / `AppWindowService`) | `app_list`, `app_icon` (`pkg`), `app_open` (`pkg`, `act`, `w`, `h`, `dpi`), `app_close` (`pkg`), `app_input` (`pkg`, `a`, `x`, `y`), `app_state` (`slot`, `live`/`fallback`/`closed`, `reason`); video chunks `0x6F00_0010` (slot 0) / `0x6F00_0011` (slot 1): `u8 flags ‖ H.264 Annex B` | Max 2 concurrent `VirtualDisplay` windows; LRU icon cache max 32 × 48×48 PNG (192 KB); frame queue max 3 (drop-oldest); graceful `os_blocked` fallback; `app_input` routes via `GestureDescription.Builder.setDisplayId` (API 30+) |
| Multi-Device Hub (`DeviceRoles`) | Uses keyring member IDs and form-factor (`phone`/`tablet`) with split roles (`comms`, `display`, `files`, `clipboard`) | Max 4 concurrent paired peers; tracked on Mac session start/close without disturbing single-phone behavior |
| Tablet Sidecar (`SidecarDisplay` / `SidecarActivity`, opt-in, off by default) | `sidecar_open` (`w`, `h`), `sidecar_close`, `sidecar_input` (`a`, `x`, `y`, `stylus`), `sidecar_state`; video chunk `0x6F00_0020`: `u8 flags ‖ H.264 Annex B` | ABI-safe `@convention(c)` `CGVirtualDisplay` creation + `ScreenCaptureKit` → `VideoToolbox` H.264 encode (max 2 queued frames, drop-oldest) |
| Audio Bridge (`AudioBridgeProto` / `AudioBridge` / `AudioCaptureService` / `AudioBridgeMac`) | `audio_start` (`mode`: `mic`/`playback`, `sr`), `audio_stop`, `audio_state`; binary chunk `0x6F00_0001`: 12-byte header (`v=1`, `dir`, `codec=1` IMA-ADPCM, `stepIndex`, `sampleRate`, `seq`, `predictor`, `len`) + 4-bit IMA-ADPCM nibbles | Zero external libs; 4:1 compression (16 kHz mono = 8 KB/s); max 4 in-flight buffers ≈ 80 ms on Mac; targetSdk 36 `foregroundServiceType="mediaProjection\|microphone"` via `AudioCaptureActivity` consent |
| Comms & Notif Media (`Contacts` / `SmsThreads` / `NotifListener`) | `contact_avatar` (`cid`, `png`), `mms_part` (`partId`, `thumb`, `ct`, `data`), `notif.img` (base64 JPEG) | Contact avatars LRU 64 × 64×64 (≤ 256 KB); MMS thumbs ≤ 320 px (≤ 48 KB, cache 24) & full fetch ≤ 2 MB with collision-safe `~/Downloads` save; notif previews ≤ 320 px (≤ 48 KB, pruned temp dir ≤ 20 files) |
| Continuity Sketch (`SketchActivity`) | `sketch_open` (`mime`, `data` ≤ 900 KB base JPEG), `sketch_result` (`mime`: `image/jpeg`, `data`: base64 JPEG ≤ 1 MB) | Phone writes base image to `getCacheDir()` (avoids `TransactionTooLargeException`), downsamples ≤ 1280 px, caps strokes at 500, recycles Bitmap & deletes temp file in `onDestroy()` |
| Folder Sync (`FolderSync` / `FolderSyncRunner`) | `fs_sha` (`path` → `sha256` via `fs_r`) + existing `FsServer`/`FsClient` chunked streaming; `.conflict-<ts>` naming | Concurrency = 1; streams 64 KB chunks to disk; atomic temp+rename (`part: true` + `commit`); rejects `..`/absolute/backslash paths; paused on cellular/relay by default |
| Guest Wi-Fi QR (`QrCode` / `QrMatrix`) | Standard `WIFI:T:<WPA\|WEP\|nopass>;S:<ssid>;P:<pass>;H:<bool>;;` payload | Pure Swift/Java Version 1–4 Byte-mode EC Level L matrix (≤ 78 B; verified with CoreImage `CIDetector`); Mac UI (`Continuity → Guest Wi-Fi QR Code…`) uses `CIQRCodeGenerator`; Android `MORE → Guest Wi-Fi QR` uses `QrMatrix` |
| Call Auto-Pause & Notif Rules (`CallMediaPause` / `NotifRules`) | Local Mac state (opt-in `callAutoPause`, persisted `notifRulesJSON`) | Uses public CoreAudio `kAudioDevicePropertyDeviceIsRunningSomewhere` + Accessibility play/pause; only resumes if Ferry paused; max 200 notification rules |
| RAM Telemetry (`MemSnapshot` / `MemStats`) | Diagnostic-only (`memstats` test hook & `Continuity` submenu summary on Mac); never sent over the network | Zero overhead when idle; `LogRedact`-safe output |
