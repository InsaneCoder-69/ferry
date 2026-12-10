# Ferry Link wire protocol, version 1

The Mac listens on TCP port **47130** and advertises Bonjour `_ferrylink._tcp`. The phone connects. Byte order is big-endian throughout.

## Framing

Every frame is `[u32 length][body]`, where `length` counts the body only. Maximum body size: 2 MiB. A larger frame closes the connection.

## Handshake (plaintext JSON bodies)

1. Phone → Mac: `{"v":1,"mode":"pair"|"resume","id":<phoneId>,"name":<str>,"ek":<b64 32 bytes>}`
2. Mac → Phone: `{"v":1,"id":<macId>,"name":<str>,"ek":<b64>,"auth":<b64 HMAC>}`, or `{"err":<reason>}` followed by close.
3. Phone → Mac: `{"auth":<b64 HMAC>}`

The Mac drops any connection that has not finished the handshake within 10 seconds.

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
| `battery` | phone→Mac | `level` (0–100), `charging` |
| `clip` | both | `text` |
| `notif` | phone→Mac | `key`, `app`, `appName`, `title`, `text`, `reply` (bool) |
| `notif_rm` | phone→Mac | `key` |
| `reply` | Mac→phone | `key`, `text` |
| `dismiss` | Mac→phone | `key` |
| `ring` | Mac→phone | |
| `file` | both | `id`, `name`, `size`, then 0x02 chunks |
| `file_end` | both | `id` |
| `mirror_start` | Mac→phone | Mac's mirror window opened. The phone asks the user (Android requires consent per session) |
| `mirror_stop` | Mac→phone | window closed |
| `mirror_key` | Mac→phone | decoder lost sync: resend the stream header and a keyframe |
| `camera_start` | Mac→phone | `front` (bool). Phone opens the camera (permission asked once) and streams 1280×720 H.264, video flag 4 |
| `camera_stop` / `camera_key` | Mac→phone | stop the camera / resend header and keyframe |
| `camera_state` | phone→Mac | `state`: asking / on / off; `rot` sensor orientation (degrees); `front`; `reason` when off |
| `hotspot_prompt` | Mac→phone | ask the user to turn the hotspot on: notification, and the tethering screen opened directly when "Display over other apps" is allowed |
| `hotspot_state` | phone→Mac | `on`: true when the hotspot is already on (best effort) |
| `mirror_state` | phone→Mac | `state`: `asking`, `on` (with `w`, `h`, `rot` = Surface.ROTATION_*), `off` (with `reason`) |
| `otp` | phone→Mac | `code`, `from`: a one-time code read from an incoming SMS |
| `sms_send` | Mac→phone | `to`, `text`, `id` |
| `sms_result` | phone→Mac | `id`, `ok`, `error` |
| `ping` | both | the Mac sends one every 10 s and drops the connection after 30 s without hearing from the phone; the phone sends one every 25 s and drops it after 30 s of silence from the Mac |
| `pong` | phone→Mac | the phone's answer to each `ping` |
| `mac_beacon` | phone→Mac | the phone is about to make an Android companion association: start the Mac beacon now (may ask for Bluetooth on the Mac) |
| `mac_beacon_state` | Mac→phone | `state`: `advertising`, `starting`, `off`, `poweredOff`, `unauthorized`, `unsupported` or `failed`; sent on `mac_beacon` and on every change |

`info` also carries `companion`: `on`, `off` or `unsupported` (the phone's Android companion association with this Mac).

Unknown `t` values are ignored, never treated as an error.

## Mac beacon (Bluetooth LE, not on the link)

While a phone is paired and Bluetooth is allowed for Ferry, the Mac advertises one 128-bit service UUID and the local name `Mac` (never the computer's name). macOS lets an app advertise only those two fields, so the token is the UUID itself:

- `slot = floor(unix seconds / 900)` (15 minutes).
- `UUID bytes = 7A 1F 00 02 ‖ HMAC-SHA256(LT, "ferry-mac-adv" ‖ u64be(slot))[0..12]`, written in UUID-string order.
- Test vector: LT = bytes 0x00…0x1F, slot 1984000 → `7A1F0002-7DD6-9580-5896-E3BDC750D89C` (checked by ferry-harness and by android/test/MacTokenTest.java at every phone build).

With several phones paired, the Mac advertises the token of the phone that connected last. The Mac re-advertises at each new slot and whenever the system dropped the advertisement. Without a Bluetooth permission it starts only on the phone's `mac_beacon`, never at launch.

The phone uses it once: Android's companion association dialog (`CompanionDeviceManager.associate`, no device profile) filters on the UUIDs for slots s−1, s and s+1, so only its own Mac matches. Afterwards Android watches the associated device for presence and binds `MacPresenceService`, which reconnects the link at once.

## USB control (not on the link)

Mouse and keyboard control goes over the USB cable, not the network: the Mac registers three HID devices on the phone with Android Open Accessory 2.0 (`ACCESSORY_REGISTER_HID` = 54, `SET_HID_REPORT_DESC` = 56, `SEND_HID_EVENT` = 57, `UNREGISTER_HID` = 55): a one-finger touchscreen (absolute 0–32767, the phone's natural orientation), a boot keyboard, and a consumer-control device (Home 0x223, Back 0x224). No phone app, ADB or permission is involved, and MTP keeps working. Ids are random per run: re-registering an id the phone still held wedged this phone's USB stack in testing.

## Device keyring (ecosystem plan step 3)

The pairing key becomes a family: devices that trust each other, any of which can add a new one (with one confirm) or remove one. Code pairing (above) still works; existing pairings keep their LT and work unchanged.

**Identity.** Each device makes one X25519 key pair on its first run after the update (Mac: `~/Library/Application Support/FerryLink/keyring.json`, 0600; phone: the `link` prefs, `kr_priv` / `kr_pub`). Fingerprint = first 16 bytes of SHA-256(public key), hex.

**The list.** Members (key, id, name, kind `mac` or `phone`; a tablet is a `phone`) plus removed keys. Text form, which is also the wire form:

```
ferry-keyring 1
m <key b64> <id b64> <name b64> <kind>      (one per member, lines sorted)
r <fingerprint>                             (one per removed key, sorted)
```

`version` = members ever added + keys removed; `digest` = first 8 bytes of SHA-256(text), hex. Merging is a set union of members and of removed keys, so every device ends with the same list whatever order updates arrive in. A removed key never comes back (a device that re-joins makes a new key; a new key for an id retires the old one). Lists are only accepted over links already authenticated between members, so the link vouches for the sender. No signatures: lists only travel between members, and Ed25519 is not in the platform APIs of every Android 13 phone.

**Pair secrets.** For two members: `HKDF(X25519(own identity, peer identity) ‖ lower public key ‖ higher public key, "keyring-pair")` (keys compared as bytes; an all-zero DH is refused). It is used exactly like LT in resume mode. The server uses a code pairing's LT if it has one, else the derived secret; the connecting side tries each secret it has for the id in the server's answer (LT first), so the handshake itself is unchanged. No group secret exists: a removed device only knew its own pair secrets, which every member stops accepting.

**`keyring` message** (both ways, also Mac ↔ Mac): `{"t":"keyring","list":<text>}`. The Mac sends it at the start of every phone session and after every change; the receiver merges, and answers with its own list only if that differs from what it received (both stop after one round). Old phones ignore it. `keyring_log`: Mac → phone asks the phone to log its list; phone → Mac `{"t":"keyring_log","lines":[…]}` (ids, names, kinds, short fingerprints; never secrets).

**Join (mode `"join"`).** A new device asks a member to add it; the member's person confirms. Plain frames, client → server:

1. `{"v":1,"mode":"join","id","name","kind","commit":b64(SHA-256("ferry-join" ‖ ek ‖ idk))}` (ek: a fresh X25519 key; idk: the identity key)
2. server: `{"v":1,"id","name","kind":"mac","ek","idk"}`, or `{"err"}` (busy; this Mac was removed; an old Mac says "bad mode")
3. client: `{"ek","idk"}`; the server checks them against the commitment.

`ikm = X25519(ek, ek') ‖ SHA-256(frame 1 ‖ frame 2 ‖ frame 3, as sent)`; `c2s = HKDF(ikm, "join-c2s")`, `s2c = HKDF(ikm, "join-s2c")`; the number both screens show = `u32be(HKDF(ikm, "join-sas")[0..4]) mod 1 000 000`, 6 digits. The commitment stops a man in the middle from choosing keys after seeing both sides, so he gets one 1-in-a-million guess. The server asks its person "Add <name> to your Ferry devices? Click Add only if <name> shows 123 456." (a notification with Add / Don't Add; a window if Ferry's notifications are off), then, encrypted, sends `keyring` (the list with the new member) and `join_ok`, or `join_no` with `why`. The joiner accepts the list only if it holds both handshake keys under the right ids. At most one waiting request and 5 per 10 minutes per Mac; an unanswered request ends after 2 minutes.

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
