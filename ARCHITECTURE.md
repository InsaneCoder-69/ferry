# Architecture: a tiny native MTP file manager for Apple Silicon Macs

Working name: to be chosen. It must not use "Android File Transfer" or Google's icon.

Every claim below carries a label:

- **[measured]**: measured on this Mac (M2, macOS 27.2.1, Swift 6.4.2) during the design. Probes are in `probes/`.
- **[source]**: taken from Apple SDK headers or from Android's own source (AOSP). Links are at the end.
- **[unverified]**: reasoned, but not yet tested against a real phone.

---

## 1. Verdict

| Goal | Confidence | Why |
|---|---|---|
| App ≤ 3–5 MB installed | **Certain** [measured] | A representative UI + MTP codec + USB code compiles to **54–112 KB**. Everything else comes from macOS itself. Realistic total: **~1–2 MB** including the icon. |
| Low RAM | **Met while copying; idle 4 MB over** [measured] | AppKit list showing 50,000 files: **25 MB**. Same list in SwiftUI: **69 MB**. The finished app: 29 MB open (bare AppKit is 24 MB), 35–38 MB copying, peak 45 MB (section 5). |
| Native Apple Silicon, future-proof | **Certain** [measured] | arm64 binary, links only system frameworks. No Rosetta, no bundled libraries. |
| Can reach the phone and speak MTP | **Proven on one phone** [measured] | realme phone: exclusive open 1–3 ms, OpenSession + GetDeviceInfo in ~2 ms, 5/5 runs, phone released cleanly every time. **One open case:** when `ptpcamerad` already holds the phone, seize is ignored (section 4.2). |
| Works with any Android | **High for stock Android 4+, unverified for vendor stacks** | Protocol and descriptors are taken from AOSP's own MTP server. Samsung and others need a test matrix. |
| Fast transfers | **Measured: at the cable's limit** [measured] | realme phone over USB 2.0: **43.9 MB/s up, 43.7 MB/s down**, which is the practical ceiling of USB 2.0. Head-to-head with Google's app is impossible here (it can't launch without Rosetta). |

---

## 2. How Google's app got small, and why we don't need its code

Measured from `/Applications/Android File Transfer.app` v1.0.12 [measured]:

| Part | Size | What it is |
|---|---|---|
| Main executable | 367 KB | Cocoa UI (x86_64 only) |
| `libmtp.dylib` | 199 KB | **Open-source MTP library (LGPL)** |
| `libusb.dylib` | 127 KB | **Open-source USB library (LGPL)** |
| Agent helper executable | 100 KB | Auto-launches the app when a phone is plugged in |
| KeystoneRegistration | 1.8 MB | Google's auto-updater |
| Breakpad ×2 | ~1.5 MB | Google's crash reporter (shipped twice: app + agent) |
| Icons, images, licences | ~0.5 MB | |
| **Total installed** | **6.4 MB** | (the ~3 MB you remember is probably the compressed download) |

Key points:

- Google's app runs on **open-source libmtp**. Its whole "engine" is public code.
- The code that actually transfers files is **~0.8 MB**. More than half the bundle is Google's updater and crash reporter.
- It is small because it is a plain Cocoa app that borrows everything else from macOS. We do the same, without libmtp or libusb: the protocol is about 2,000 lines we can write ourselves from the spec.
- It is **Intel-only**. On this Mac Rosetta isn't installed, and launching the app fails with error -10669 [measured]. Apple says Intel-only apps stop launching in macOS 28 (expected fall 2027) [source].

No reverse engineering is needed or planned. We implement the public MTP/PTP protocol from the spec and AOSP's Apache-licensed source.

---

## 3. Size budget

Probe results, arm64, `-Osize`, stripped [measured]:

| Probe | Binary | Notes |
|---|---|---|
| AppKit file list (50k rows) | **54 KB** | Pure AppKit |
| SwiftUI app: sidebar, sortable table, context menu, drag-and-drop, progress bar, MTP container codec, IOUSBHost session actor | **112 KB** | Bundled as an `.app`: 120 KB on disk, 31 KB zipped |

Both link only to system libraries: AppKit/SwiftUI, Foundation, IOUSBHost and the Swift runtime that ships inside macOS. Nothing gets bundled.

Projected full app:

| Item | Estimate |
|---|---|
| Executable (full UI + MTP engine + both transports), arm64 | 0.4–0.8 MB |
| Universal (arm64 + x86_64) if Intel Macs wanted | ×2 → ~1–1.6 MB |
| App icon (`.icns`) | 0.1–0.3 MB |
| Localised strings, licences | < 0.1 MB |
| **Total** | **~0.6–2 MB**. Hard cap in CI: **3 MB**. |

What would break the budget, so we avoid it:

- **Sparkle updater** (multi-MB framework). Use a ~50-line "new version on GitHub?" check plus a Homebrew cask instead.
- **Bundled libraries** (libusb, libmtp, Rust runtime, Qt, Electron).
- **Crash-reporting SDKs.** macOS already writes crash logs; users attach them to GitHub issues.
- **Embedded images.** Use SF Symbols (built into macOS, 0 bytes).

---

## 4. Architecture

```
┌─────────────────────────── one process, one window ───────────────────────────┐
│ UI (AppKit)                                                                   │
│   NSSplitView: devices/storages sidebar │ NSOutlineView file browser          │
│   drag-and-drop in/out · Quick Look · progress/queue panel · keyboard nav     │
├───────────────────────────────────────────────────────────────────────────────┤
│ Library layer (Swift)                                                         │
│   ObjectCache (handle → name/size/date/parent) · TransferQueue · Resume log   │
├───────────────────────────────────────────────────────────────────────────────┤
│ MTP engine (pure Swift, no dependencies)                                      │
│   Session actor: one transaction at a time · operation builders               │
│   Container codec (12-byte header) · dataset parsers (DeviceInfo, ObjectInfo, │
│   PropList) · capability detection from GetDeviceInfo                         │
├──────────────────────────────── protocol MTPTransport ────────────────────────┤
│ A. USBHostTransport (primary, proven)  │ B. ImageCaptureTransport (last resort│
│                                        │    only; catalogs media, see 4.2)    │
│    IOUSBHost, interface opened with    │    ImageCaptureCore:                 │
│    .deviceSeize; bulk IN/OUT +         │    requestSendPTPCommand +           │
│    interrupt pipe; async I/O           │    ptpEventHandler (macOS 12+)       │
└────────────────────────────────────────┴──────────────────────────────────────┘
        hot-plug: IOServiceAddMatchingNotification on USB interfaces
```

### 4.1 Language and UI: Swift + AppKit

*This replaces my earlier suggestion of a Rust core with a SwiftUI interface.* The research changed the answer:

- **Rust buys nothing here.** Speed is bounded by USB and the phone (section 6), not by CPU. The fastest USB API on macOS is Apple's IOUSBHost, which Swift calls directly. A Rust core would add its own standard library, a USB crate that wraps an older Apple USB API, and a C bridge to the UI. That is more size and more moving parts for no speed gain. (Rust's size overhead is an estimate; Rust isn't installed here, so it wasn't measured.)
- **AppKit over SwiftUI.** The file list is the whole app, and AppKit's `NSTableView`/`NSOutlineView` recycles rows. At 50,000 files it used **25 MB vs 69 MB** [measured], and it is half the binary. SwiftUI can still be used for a small settings window if wanted.
- **No Xcode required.** Everything builds with the Command Line Tools (`swiftc` / SwiftPM), which is how the probes were built [measured].

### 4.2 Getting the phone away from macOS (the critical piece)

Facts:

- Android's MTP interface reports USB class **Still Image (camera)**, subclass 1, protocol 1. It has bulk IN, bulk OUT and interrupt IN endpoints, interface string `"MTP"`, and Microsoft compat ID `"MTP"` [source: AOSP `MtpDescriptors.cpp`].
- Because it looks like a camera, macOS's Image Capture service (`ptpcamerad`) opens it, and other apps get "exclusive access" errors [source: Apple forums].
- Apple's `IOUSBHost` has `IOUSBHostObjectInitOptionsDeviceSeize`. It *"will request the current owner of the underlying kernel service to close"* [source: `IOUSBHostDefinitions.h`, macOS 27.2 SDK]. Apple DTS told an MTP developer to test with IOUSBHost before blaming Image Capture [source].
- `IOUSBHostObjectInitOptionsDeviceCapture` needs the `com.apple.vm.device-access` entitlement, which Apple grants restrictively. **We don't plan on it.**
- `ImageCaptureCore` exposes `ICCameraDevice.requestSendPTPCommand(_:outData:completion:)` and `ptpEventHandler` (macOS 12+) [source: SDK headers]. This sends raw PTP/MTP commands *through* Apple's own stack with no fight over the device.

What the field test showed (section 10) [measured]:

- **`ptpcamerad` is not running by default.** It started only after an ImageCaptureCore client (our own browse test) asked for cameras. Photos, Image Capture and Preview would trigger it the same way.
- **When nobody holds the interface**, opening it directly works instantly and MTP runs at full speed.
- **When `ptpcamerad` holds the interface, it ignores `.deviceSeize`.** We tried 10 retries over 3 s, and a device-level seize as well.
- **Unconfiguring and reconfiguring the device without matching frees the interface, but it stops Android's MTP server.** AOSP's `MtpServer::run()` exits on the FunctionFS DISABLE event and nothing restarts it [source]. **Never do this.**
- **The ImageCaptureCore route builds a catalog of the phone's media as soon as a session opens.** That reads photo metadata the user didn't ask for. It is a last resort at most, never the default.

Plan:

1. On hot-plug, open the MTP interface immediately. We usually win the race, because `ptpcamerad` only starts when something asks for cameras.
2. If `ptpcamerad` holds it, show: "macOS Photos/Image Capture is using your phone. Quit it and click Retry." `IOServiceAddInterestNotification` tells us the moment it's released.
3. **Open question:** whether ImageCaptureCore's `requestCloseSession` from our process makes `ptpcamerad` let go. Test it without opening a session, so no catalog is built.

**[unverified]**: behaviour when the phone is plugged in while Photos is open, and on other phone brands.

### 4.3 Compatibility with "any Android"

Built from what Android's own MTP server implements [source: AOSP `MtpServer.cpp`, `mtp.h`]:

- **Core ops used:**
  - GetDeviceInfo, Open/CloseSession, GetStorageIDs, GetStorageInfo, GetObjectHandles, GetObjectInfo
  - GetObject, GetPartialObject, SendObjectInfo, SendObject
  - DeleteObject, MoveObject, CopyObject, SetObjectPropValue (rename)
- **Fast paths, used only when the device advertises them in GetDeviceInfo:**
  - `GetObjectPropList` (0x9805)
  - `GetPartialObject64` (0x95C1)
  - `SendPartialObject` (0x95C2), `TruncateObject` (0x95C3), `BeginEditObject` / `EndEditObject` (0x95C4/5)
- **Capability-driven, not a device table.** Decide behaviour from the advertised op list and from responses (for example, fall back to per-object GetObjectInfo if GetObjectPropList errors). We do **not** copy libmtp's per-device quirk table, which is LGPL. We learn quirks from our own test matrix and document them.
- **Device matching:**
  - Any interface with class 6/1/1 or interface string "MTP".
  - Also probe vendor-specific (0xFF) interfaces named "MTP", for older phones and non-AOSP stacks. *[unverified: that older Android/vendor stacks use 0xFF is from memory.]*
  - Confirm via GetDeviceInfo's extension string (`"microsoft.com: 1.0; android.com: 1.0;"` on AOSP) [source].
- **Known user-facing states, with friendly UI:**
  - Phone is in "Charging only" mode: show "Choose File transfer on your phone".
  - Phone is locked and exposes no storage: show "Unlock your phone", and refresh on the StoreAdded event (0x4004).
  - Phone is in PTP mode: offer read-only photos.

### 4.4 Transfer engine

- **Measured reality check.** On a USB 2.0 phone, request size and pipelining made **no difference**: 64 KB single requests and 4 MB × 4 in flight both gave ~44 MB/s. The bus is the limit. Pipelining stays in the design for USB 3 phones, but it is unproven there; the gains that matter on USB 2.0 are per-file overhead and browsing.
- **Drain stale replies on connect** [measured]. If a client dies mid-transaction, the phone keeps its unread reply queued and accepts no new command until the host reads it. On connect: read bulk-IN with a short timeout until empty, then OpenSession, treating "session already open" (0x201E) as success. This caused every "phone not responding" failure in our tests.
- **One transaction at a time.** MTP sessions are strictly sequential, so parallel copies over one cable are impossible. Speed comes from keeping that one pipe full.
- **Big, overlapping USB reads.**
  - Queue several async bulk-IN requests of ~1–2 MiB each (`IOUSBHostPipe` async I/O) so the bus never idles between requests.
  - Android's sender works in 2 MiB chunks (`MAX_FILE_CHUNK_SIZE`) with async I/O on its side [source: `MtpFfsHandle.cpp`].
- **Stream to disk.**
  - Write each chunk straight to the destination file (`pwrite`) from a small reused buffer pool.
  - RAM stays flat (a few MB) whether the file is 1 MB or 40 GB.
  - Optionally `F_NOCACHE` so huge copies don't evict the user's file cache.
- **Files over 4 GB.**
  - The MTP data-length field is 32-bit, so Android sends `0xFFFFFFFF` and ends with a short packet [source].
  - Downloads use `GetPartialObject64` in segments: no 4 GB limit, and it allows **resume after a cable drop**.
  - Uploads send size `0xFFFFFFFF` and terminate with a short packet, which Android's receiver supports [source]. Or, for resume, they use BeginEdit → SendPartialObject → EndEdit.
- **Fast browsing.**
  - One `GetObjectPropList` round trip per folder (name, size, date, format) instead of one request per file.
  - Results go into an in-memory cache and are updated live from device events (ObjectAdded/Removed/InfoChanged, 0x4002–0x4007) [source]. Going back to a folder is instant.
- **Cancel cleanly without relying on the phone.**
  - The PTP-over-USB "Cancel" class request is sent, but the realme **ignores it** and keeps streaming [measured]. So the engine never depends on it.
  - Transfers move in 32 MiB segments (GetPartialObject64 down; BeginEdit → SendPartialObject → EndEdit up). A cancel lets the current segment finish, discards what still arrives, and stops at the boundary. Worst case is one segment, under a second at USB 2.0 (0.50 s and 0.53 s measured). This needs the Android extensions (GetPartialObject64, Begin/EndEdit). On a phone without them, a cancel must wait for the whole file to finish streaming, because the phone keeps sending regardless.
  - A cancelled download keeps its `.mtpart` file for `--resume`. A cancelled upload deletes the partial object on the phone.
  - Ctrl-C must never interrupt the thread doing USB I/O: a signal aborts the in-flight request (`kIOReturnAborted`) and leaves the phone mid-transfer. The CLI ignores SIGINT and receives it through a dispatch source instead [measured: this was the cause of a 30 s hang].
- **Batching.**
  - Small files are the slow case (per-file SendObjectInfo/SendObject round trips).
  - Pipeline what we can: prepare the next file's metadata while the current one streams, and avoid any UI work per file.

### 4.5 Lifecycle and footprint

- **No background agent by default.** The app opens on demand. An optional "Open when a phone connects" setting uses a ~20 KB login item (`SMAppService`), not a second full app like Google's.
- No network access except the optional update check. No telemetry, no crash SDK.
- **Sandbox:** not required for direct download. If we ever ship on the Mac App Store, add `com.apple.security.device.usb`.

---

## 5. RAM budget

| State | Target | Basis |
|---|---|---|
| Idle window, no phone | ≤ 25 MB | AppKit probe: 25 MB with 50k rows [measured] |
| Browsing 50k-file DCIM folder | ≤ 35 MB | +~100 bytes/object cache |
| Copying a 40 GB file | ≤ 40 MB | fixed 4–8 MB buffer pool |

**Measured on the finished app** (memory footprint, the number Activity Monitor's Memory column shows; `footprint` every 2 s, peak from `/usr/bin/time -l`; one 726 MB video to the real phone and back):

| | Target | Before trimming | After trimming |
|---|---|---|---|
| Open, idle in a folder | ≤ 25 MB | 30 MB | **29 MB** |
| Copying | ≤ 40 MB | 57–62 MB (5.27 GB run) | **35–38 MB** |
| Peak | | 69 MB (5.27 GB run) | **45 MB** (one moment, as the upload hands over to the download) |

What was trimmed:
- **Freed memory the allocator kept.** Short-lived allocations (listings, labels, progress updates) left malloc 45% fragmented: 9 MB freed but still dirty and still counted. The app now hands empty pages back to macOS (`malloc_zone_pressure_relief`) after connecting, after each listing, every 3 s while copying and when a copy ends. This took copying from 42 MB to 38 MB per file, and it no longer creeps up file after file.
- **USB buffers.** The app now uses 256 KB requests instead of 1 MB (three buffers: 3 MB → 0.75 MB). Speed is unchanged, 39.1 / 41.1 MB/s, as the Milestone 1 measurements predicted. `mtpcli` keeps 1 MB.

Idle stays over 25 MB, and that target was unrealistic: on this macOS a bare AppKit window with a 50,000-row list and nothing else uses **24 MB**. Ferry's extra ~5 MB is the window's surfaces, system icons and the USB buffers. "Real memory" in Activity Monitor (RSS, ~87 MB) also counts shared system libraries that every app maps, so it isn't Ferry's own cost.

---

## 6. Speed: what we control and what we don't

- The ceiling is the phone's USB port (USB 2.0 vs 3.x) and its MTP/storage stack. No Mac app can exceed it. Third-party MB/s figures found online were marketing or anecdote, so **we will publish our own benchmarks** (same phone, same files, our app vs OpenMTP vs `adb push` as the upper bound).
- **Measured on a USB 2.0 phone:** 43.9 MB/s up, 43.7 MB/s down, which is the bus ceiling. Request size didn't matter there (section 10).
- What we remove compared with typical clients:
  - per-file listing round trips
  - small USB requests that leave the bus idle (only matters on USB 3; unproven)
  - full-file RAM buffering
  - 4 GB failures
  - restarting from zero after a disconnect
  - UI redraw per file

---

## 7. Distribution

- **Open source**, MIT or Apache-2.0. Our code is clean-room from the spec and AOSP (Apache-2.0), with no LGPL code copied.
- **Signing.** Developer ID + notarization (Apple Developer Program, $99/yr) so it opens with a double-click. Unsigned apps hit heavy Gatekeeper friction on current macOS.
- **Install.** GitHub Releases (`.zip` or `.dmg`, roughly 0.5–1 MB) plus a Homebrew cask.
- **Updates.** A tiny GitHub-release check; Homebrew users get `brew upgrade`.
- **Minimum macOS:** 13 or 14 (IOUSBHost is 10.15+; ImageCaptureCore's PTP command API is 12+). arm64 first; universal is optional and cheap.

---

## 8. Risks

| Risk | Impact | Mitigation |
|---|---|---|
| `ptpcamerad` holds the phone (Photos/Image Capture open) | Medium | **Confirmed: it ignores seize.** Open on hot-plug before it does; otherwise clear "quit Photos, Retry" UI plus a release notification. |
| Reconfiguring USB to free the phone | High | **Confirmed: it stops Android's MTP server.** Never reconfigure. |
| Vendor MTP stacks (Samsung, Xiaomi, Huawei…) deviate | Medium | Capability-driven fallbacks; public test matrix; issue template asking for a protocol log. |
| Apple changes USB rules in future macOS | Low–medium | Only public APIs used; two independent transports. |
| Name/trademark | Low | Own name and icon; "for Android" wording only per Google's brand guidelines. |

---

## 9. Milestones

0. **Feasibility (hours, needs a phone).** Plug in an unlocked phone in File transfer mode. Dump its interface descriptor and current owner (`ioreg`), then run a seize + OpenSession + GetDeviceInfo probe. Also try the ImageCaptureCore route. **This turns the one open question into a fact.**
1. **CLI `mtpcli`:** list storages and folders, download one large file, measure MB/s. **Done 2026-12-05.**
2. **Engine complete:** upload, delete, rename, move, mkdir, >4 GB, resume, events, cancel. **Mostly done.** Still open:
   - device events, which the app's live folder view needs (the CLI doesn't)
   - resuming an interrupted upload (uploads restart from zero)
   - in the engine itself, recovery when the OS aborts a USB request mid-transfer (the CLI avoids the cause; the next session drains anyway)
   - a real 4 GB+ file: that path is covered only by the simulated-phone tests
3. **App:** AppKit browser, drag-and-drop, queue panel, Quick Look, friendly device states. **Done 2026-12-05, except Quick Look** (see §10). Still open:
   - Quick Look of phone files
   - live updates from MTP device events (the list refreshes after the app's own changes, not after changes made on the phone)
   - "Open when a phone connects" login item
   - resuming an interrupted upload, and resuming a download from the app (the CLI has `--resume`)
   - moving files between folders on the phone
   - not yet done by hand with a physical mouse: drag gestures and pulling the cable mid-copy. Their code paths are exercised in-process (§10)
4. **Release:** signing, notarization, Homebrew cask, CI size gate (fail the build if the app is over 3 MB), benchmarks page.
5. **Later:** a File Provider extension so the phone appears in Finder's sidebar (adds a small app extension; measure before committing).

---

## 10. Field test log

### 2026-12-05: realme phone (USB 2.0 high speed), macOS 27.2.1, M2

Test: `probes/Seize.swift`. It reads device identity and status only; no files or photos.

- **Interface matches AOSP exactly** [measured]:
  - Class 6/1/1, string "MTP"
  - Bulk IN 0x81 and bulk OUT 0x01 (512-byte packets)
  - Interrupt IN 0x82 (28-byte packets, interval 6)
  - One configuration, one interface
- **Nothing on macOS held the interface** [measured]. `ptpcamerad` was not running and no user client was attached.
- **`.deviceSeize` open: OK, instant** [measured]. No entitlement or root needed.
- **PTP class request GetDeviceStatus (0x67) on the control pipe: 0x2001 OK** [measured]. The phone's MTP responder answers control requests.
- **First bulk-OUT command (OpenSession, 16 bytes): times out** [measured]. The phone NAKs the data pipe, meaning nothing on the phone side is reading it.
- **Apple's ImageCaptureCore also did not see the phone within 25 s** [measured]. So this is not specific to our code. The phone is most likely not serving MTP data yet. Suspects: USB mode still "charging only"/data locked, or an on-phone "allow access" prompt.
- **Later the same session:**
  - `ptpcamerad` started (most likely triggered by our ImageCaptureCore browse) and held the interface.
  - `.deviceSeize` was refused: error 0x2C9 on every retry, and again after a device-level seize.
  - Unconfiguring and reconfiguring with `matchInterfaces: false` freed the interface, but the phone then answered nothing for over 20 s. This fits AOSP's server exiting on DISABLE.
  - Our probe's cleanup did not restore the interface in that case (a bug, since fixed). The phone re-enumerated by itself shortly after.
- **Clean run** (phone re-enumerated, `ptpcamerad` not running, interface owned by nobody, strategy A only):

| Step | Result |
|---|---|
| Open interface | 1–3 ms |
| GetDeviceStatus (raw) | `08 00 01 20 00 00 00 00`: OK, but 8 bytes where AOSP sends 4, so realme's MTP stack differs slightly from AOSP |
| OpenSession | OK, 0–4 ms |
| GetDeviceInfo | OK, 357 bytes, 2 ms: **realme**, extensions `microsoft.com: 1.0; android.com: 1.0;`, 31 operations |
| Fast-path ops | All supported: GetObjectPropList, GetPartialObject64, SendPartialObject, TruncateObject, Begin/EndEditObject, GetPartialObject, MoveObject, CopyObject |
| GetStorageIDs | 0 storages (phone was locked, as expected) |
| Repeatability | 5/5 runs OK; `ptpcamerad` stayed off; interface returned to normal each time |

- The ~575 ms per run is almost all a deliberate 500 ms wait for stale data. MTP itself took about 10 ms.
- The probe binary is 81 KB.
- **Root cause of the early "phone not responding" runs (likely):** an unread reply left on bulk-IN by an interrupted client. A crashed benchmark run reproduced it exactly, and draining 12 stale bytes fixed it instantly. The earlier "charging-only mode" explanation was probably wrong.

### Speed test (same day, phone unlocked, with the user's OK)

`probes/Bench.swift` creates its own folder, uploads random data, downloads it back, verifies it byte-for-byte, then deletes everything and confirms each handle is gone. It never lists or reads any object it didn't create.

| Test | Result |
|---|---|
| Upload 256 MiB | **6.12 s = 43.9 MB/s** |
| Download 256 MiB, GetObject | **6.15 s = 43.7 MB/s**, identical |
| Download 256 MiB, GetPartialObject64 in 32 MiB segments (resumable path) | 6.29 s = 42.7 MB/s, identical (−2%) |
| 50 × ~100 KB files | upload 13.9 ms/file (72 files/s), download 6.4 ms/file (156 files/s), 50/50 verified |
| 64 MiB with request size 64 KB → 4 MB, 1 → 4 in flight | 43.2–44.0 MB/s in every combination |
| Cleanup | 52/52 test objects deleted and confirmed gone |

- **Link:** USB 2.0 high speed (480 Mbit/s); the practical bulk ceiling is about 40–45 MB/s. **We are at the ceiling.**
- **Free space reported:** 138.6 GB (storage 0x00010001).
- **Small files are limited by the phone** (~14 ms per upload: file creation plus media-database work), not by the protocol.

### Milestone 1: `mtpcli` on the real phone (same day)

Every test ran inside a folder the test itself created at the storage root, addressed by handle (`@0x..`). The phone's own folders were never listed or opened. Each folder was deleted at the end; the last three were also checked afterwards and reported "Not found".

| What | Result |
|---|---|
| Binary | `mtpcli` 243,968 bytes stripped (the stripped copy was run and works) (engine included), arm64. It links only system frameworks and Swift runtime libraries that ship with macOS. Engine and CLI are ~1,400 lines of Swift |
| 1 GiB upload (final build) | 25.5 s = **42.0 MB/s**, peak memory footprint **6.9 MB** (`/usr/bin/time -l`) |
| 1 GiB download (final build) | 26.0 s = **41.4 MB/s**, peak memory footprint **5.4 MB**, byte-identical |
| 300 MB segmented upload (BeginEdit/SendPartialObject/EndEdit) | 42.0–42.1 MB/s, byte-identical |
| Ctrl-C during download (32 MiB segments) | stops in **0.50 s**, partial file kept; `--resume` finished the rest at 41.5 MB/s, byte-identical |
| Ctrl-C during upload | stops in **0.53 s**; the partial file on the phone is deleted |
| Small files, rename, move, duplicate refusal, delete-folder refusal without `-r` | all as expected |
| Offline tests (simulated phone) | 15 tests, 124 checks, all pass; removing the zero-length-packet rule makes 2 of them fail, so they do test it |

Problems found and fixed on the way:

- **The phone ignores PTP Cancel.** In the first version, a Ctrl-C mid-download left about 565 MB queued on the phone. Every later command then failed until a full drain. This led to the segmented design above. The test folder from that run was recovered and deleted.
- **A Ctrl-C took about 30 s to take effect.** The signal aborted the in-flight USB read. The session was then closed while the phone was still mid-segment, so the close waited out the 30 s command timeout. Fixed by moving signal handling off the I/O thread and giving the close a 2 s timeout.
- **Stale replies.** An unread reply left by an interrupted client blocks new commands. The session now drains bulk-IN before OpenSession and treats "session already open" as success.

### Milestone 3: the app on the real phone (same day)

The app ran in its test mode: it creates a new top-level folder, works only inside it, and deletes it again in the same session, verified with a lookup that returns "not found". It never listed the storage root or anything of the owner's.

| What | Result |
|---|---|
| App bundle | **876 KB** (program 606,256 bytes stripped, icon 278 KB), arm64, ad-hoc signed with hardened runtime; links only system frameworks |
| 6 videos, 5.27 GB, Mac → phone → Mac through the app | up **39.9 MB/s** (132 s), down **42.1 MB/s** (125 s); **6 of 6 byte-identical**; test folder deleted and verified gone. Repeated after the fixes below: 40.4 / 41.6 MB/s, 6 of 6 identical, peak memory 69 MB, no errors logged |
| 400 MB round trip, memory | 37 MB uploading, 47–53 MB downloading, peak 60 MB |
| UI on the real phone (`ferry-uitest --real`) | 32 checks, all pass: drop on the list and on a folder row, Replace/Skip alert, drag-out file promise, inline rename (Return and Esc), New Folder, Delete with Cancel and Delete, Stop mid-copy (no partial file), Quit mid-copy (closed in 0.9 s, folder removed) |
| Offline | engine 124 checks, app logic 87 checks, UI 37 checks + cable-pull run, all pass |

Problems found and fixed on the way:

- **A folder handle went stale between two programs.** `mtpcli` created a folder as @0x13; a second later the app's new session got "not found" for it, and so did a fresh `mtpcli`. In Milestone 1, handles did carry across many `mtpcli` runs, so this isn't the normal case: it happened once, right after the phone had stopped answering and been unlocked, so the phone had probably re-added its storage and re-numbered objects (0x13 is a fresh low number). The MTP spec only promises handles within one session. Tests no longer pass handles between programs: the app creates and deletes its own test folder in one session. The orphaned empty folder was then removed by name with `mtpcli`, which meant `mtpcli` read the names at the top of the storage once to find it (nothing was printed). The app itself never lists the top. For the same reason, the Milestone 1 checks that said "Not found" by handle are weaker evidence of deletion than they looked.
- **Quit could hang forever.** If `terminate` ran inside a main-queue block, the "OK to quit" reply was queued on that same queue and never ran. The reply now goes through the main run loop. A harness test reproduces it and fails on the old code.
- **"Try Again" did nothing after some failures.** A failure after connecting left the session open, so a retry thought it was still connected. The session is now closed on failure.
- **The phone stopped answering at the USB level.** Even class requests got no reply after it had sat locked for a while. It recovered after a PTP Device Reset request (or by itself; we can't tell which). The app now gives up on a silent phone after 6 s instead of 30 s and says what to do.
- **The phone dropped off USB during a 5.3 GB test, and the test then hung.** The app only shows that screen after it has seen the phone leave USB, so a disconnect did happen and the phone then came back. When and why is not known: the app kept no log then, and macOS's system log isn't readable from the test shell. The memory trace suggests the copy had stalled for about five minutes before it (a full upload takes 130 s), which looks like the earlier "phone stops answering" problem. Nothing was copied back to the Mac. The app reconnected, but in test mode it refuses to look for its test folder again (that would mean listing the top of the storage), which is correct. Three things were wrong around it, all fixed and covered by tests:
  - the screen said "Not supported by this phone: test folder lost after reconnecting", which blamed the phone; it now says the connection was lost during the test and names the folder to delete;
  - the test run waited forever for a listing that would never come; it now writes its report (what failed, and that the folder is still on the phone) and quits within a second (`ferry-uitest --drop` pulls the simulated cable mid-upload and checks this);
  - nothing recorded why a copy stopped; the app now writes one line per connection or transfer error to stderr (`ferry HH:MM:SS upload of X failed after N bytes: …`).
  The leftover folder was deleted by name with `mtpcli` (the same one-time read of top-level names as above, nothing printed) and confirmed gone.

## 11. Ferry link (the phone features)

Everything above is about file transfer over MTP. Ferry link adds the rest (notifications, clipboard, files, phone
screen, messages, contacts and calls, photos, hotspot, Wired Internet, Quick Share, the pointer past the right edge).
In short:

- **Two apps, one link.** The phone app (`android/`, plain Java, no Gradle, about 115 KB) and the Mac
  (`Sources/FerryLink`, `Sources/LinkCore`) speak an encrypted framed protocol: [docs/LINK-PROTOCOL.md](docs/LINK-PROTOCOL.md).
- **Two roads.** Wi-Fi (Bonjour + TCP) and the USB cable (Android Open Accessory). The link moves between them by
  itself; the cable wins when it is up. Big files can take the faster MTP lane when the phone is in File transfer mode.
- **No Developer options, no Apple account.** The phone needs one switch (Accessibility); each feature goes through
  Ferry's own link or a standard door macOS opens to any device. The full table is in
  [docs/FEATURES-ON-SCREEN.md](docs/FEATURES-ON-SCREEN.md).
- **Pointer past the right edge.** Over the cable the Mac plugs a virtual USB mouse (AOA HID) into the phone, so Android
  shows its own pointer; a 2-pixel strip at the phone's left edge reports where it is, and the Mac moves it to the height
  it left the Mac at a steady pace, learning Android's pointer speed-up. Over Wi-Fi the phone draws Ferry's own pointer.
- **The Mac updates the phone.** `scripts/bundle.sh` puts the phone app inside Ferry.app; the Mac installs newer
  versions over the link.
- **Decisions and tests.** Every design choice is in [docs/decision.md](docs/decision.md); the test plan and bug log in
  [docs/CONTINUITY-PLAN.md](docs/CONTINUITY-PLAN.md).

## Sources

- Apple SDK headers (macOS 27.2): `IOUSBHost.framework/Headers/IOUSBHostDefinitions.h` and `IOUSBHostObject.h` (seize/capture options), `ImageCaptureCore.framework/Headers/ICCameraDevice.h` (`requestSendPTPCommand`, `ptpEventHandler`)
- AOSP MTP server (Apache-2.0): [MtpServer.cpp](https://android.googlesource.com/platform/frameworks/av/+/refs/heads/main/media/mtp/MtpServer.cpp), [MtpDescriptors.cpp](https://android.googlesource.com/platform/frameworks/av/+/refs/heads/main/media/mtp/MtpDescriptors.cpp), [MtpFfsHandle.cpp](https://android.googlesource.com/platform/frameworks/av/+/refs/heads/main/media/mtp/MtpFfsHandle.cpp)
- Apple DTS on MTP devices held open: [developer.apple.com/forums/thread/823965](https://developer.apple.com/forums/thread/823965)
- Rosetta phase-out: [MacRumors, Jun 2025](https://www.macrumors.com/2025/06/10/apple-to-phase-out-rosetta-2/), [MacRumors, macOS 26.4 warnings](https://www.macrumors.com/2026/02/16/macos-tahoe-26-4-rosetta-2-warnings), [AppleInsider](https://appleinsider.com/articles/26/06/12/how-and-when-macos-will-finally-stop-support-for-intel-apps)
- `ptpcamerad` conflicts: [Apple Community thread](https://discussions.apple.com/thread/254788819)
- Probes and rebuild script: `probes/` (`measure.sh`)
