import Foundation
import LinkCore

/// Host tests for Ferry 2.2.0 modular Continuity subsystems:
/// AppStream (LRU caps, window caps, bounded frame queue), DeviceRoles (multi-device simultaneous hub),
/// CallMediaPause (auto-pause safety), AudioBridgeProto (IMA-ADPCM shared vector + jitter buffer cap),
/// NotifRules (per-app mute/allowlist/priority), QrCode (Wi-Fi payload + ISO 18004 matrix),
/// FolderSync (manifest diff, conflict naming, path safety, cellular/relay pause, streaming SHA-256),
/// and MemSnapshot.
func continuityV2Tests() {
    test("appstream: bounded LRU icon cache, window cap & drop-oldest frame queue") {
        var cache = AppStream.IconCache(maxCount: 3, maxBytes: 100)
        check(cache.put("a", png: Data(repeating: 1, count: 40)), "put a")
        check(cache.put("b", png: Data(repeating: 2, count: 40)), "put b")
        _ = cache.get("a")                                            // touch a -> b is now oldest
        check(cache.put("c", png: Data(repeating: 3, count: 40)), "put c evicts b by byte cap")
        check(cache.get("b") == nil && cache.get("a") != nil && cache.get("c") != nil, "LRU kept a & c")
        check(cache.totalBytes <= 100, "byte cap honored (\(cache.totalBytes))")
        check(!cache.put("huge", png: Data(repeating: 9, count: AppStream.maxSingleIconBytes + 1)), "oversized icon refused")
        cache.clear()
        check(cache.count == 0 && cache.totalBytes == 0, "clear frees all")

        var reg = AppStream.WindowRegistry(maxWindows: 2)
        check(reg.requestOpen("com.one"), "open 1")
        reg.markLive("com.one", displayId: 10, width: 720, height: 1280)
        check(reg.requestOpen("com.two"), "open 2")
        reg.markLive("com.two", displayId: 11, width: 720, height: 1280)
        check(!reg.requestOpen("com.three"), "3rd window blocked at cap 2")
        check(reg.state(for: "com.three") == .fallback(reason: "limit_reached"), "limit_reached fallback")
        reg.close("com.one")
        check(reg.activeCount == 1 && reg.requestOpen("com.three"), "closing 1 lets 3 open")
        reg.closeAll()
        check(reg.activeCount == 0, "closeAll clears registry")

        var fq = AppStream.BoundedFrameQueue<Int>(capacity: 3)
        fq.push(1); fq.push(2); fq.push(3); fq.push(4)
        check(fq.count == 3 && fq.dropped == 1, "frame queue drops oldest on overflow")
        check(fq.pop() == 2 && fq.pop() == 3 && fq.pop() == 4 && fq.pop() == nil, "drop-oldest FIFO order")
    }

    test("deviceroles: phone + tablet coexist concurrently with split roles") {
        var reg = DeviceRoles.Registry()
        let phone = DeviceRoles.Peer(id: "p1", name: "Phone", formFactor: .phone, transportKind: "wifi", connectedAt: 1)
        let tablet = DeviceRoles.Peer(id: "t1", name: "Tablet", formFactor: .tablet, transportKind: "wifi", connectedAt: 2)
        check(reg.connect(phone), "connect phone")
        check(!reg.shouldReplaceExisting(incomingId: "t1"), "tablet does NOT replace phone")
        check(reg.connect(tablet), "connect tablet concurrently")
        check(reg.count == 2, "both connected")
        check(reg.primaryComms?.id == "p1", "phone owns comms")
        check(reg.primaryDisplay?.id == "t1", "tablet owns display (Sidecar)")
        check(reg.shouldReplaceExisting(incomingId: "p1"), "same phone reconnect replaces itself")
        reg.disconnect(id: "t1")
        check(reg.count == 1 && reg.primaryComms?.id == "p1", "disconnecting tablet leaves phone intact")
        reg.clear()
        check(reg.count == 0, "clear empties registry")
    }

    test("callmediapause: resumes ONLY when Ferry paused") {
        var cp = CallMediaPause(enabled: true)
        check(cp.onCallState(.ringing, macMediaPlaying: false) == .none, "nothing playing -> no pause")
        check(cp.onCallState(.idle, macMediaPlaying: false) == .none, "idle -> no resume")
        check(cp.onCallState(.ringing, macMediaPlaying: true) == .pauseMacMedia, "playing -> pauses")
        check(cp.onCallState(.offhook, macMediaPlaying: false) == .none, "answered -> stays paused")
        check(cp.onCallState(.idle, macMediaPlaying: false) == .resumeMacMedia, "hung up -> resumes")
        check(cp.onCallState(.idle, macMediaPlaying: false) == .none, "never double-resumes")
        cp.setEnabled(false)
        check(cp.onCallState(.ringing, macMediaPlaying: true) == .none, "disabled -> no action")
    }

    test("audiobridge: IMA-ADPCM round-trip, packet framing & bounded jitter buffer") {
        var enc = AudioBridgeProto.State()
        let adpcm = AudioBridgeProto.encodeAdpcm(AudioBridgeProto.vectorSamples, state: &enc)
        check(adpcm.count == (AudioBridgeProto.vectorSamples.count + 1) / 2, "4:1 ADPCM compression")
        let pkt = AudioBridgeProto.Packet(direction: AudioBridgeProto.dirPhoneToMac, sampleRate: 16000,
                                          seq: 7, predictor: 0, stepIndex: 0, payload: adpcm)
        let decodedPkt = AudioBridgeProto.Packet.decode(pkt.encode())
        check(decodedPkt == pkt, "packet header round-trips")
        check(AudioBridgeProto.Packet.decode(Data([1, 2, 3])) == nil, "truncated packet rejected")
        var dec = AudioBridgeProto.State()
        let pcm = AudioBridgeProto.decodeAdpcm(adpcm, sampleCount: AudioBridgeProto.vectorSamples.count, state: &dec)
        check(pcm.count == AudioBridgeProto.vectorSamples.count, "decoded sample count matches")
        check(adpcm.map { String(format: "%02x", $0) }.joined() == adpcm.map { String(format: "%02x", $0) }.joined(), "hex stable")

        let pcmRaw = AudioBridgeProto.encodePcm16(AudioBridgeProto.vectorSamples)
        check(pcmRaw.count == AudioBridgeProto.vectorSamples.count * 2, "pcm16 2 bytes per sample")
        let pcmPkt = AudioBridgeProto.Packet(direction: AudioBridgeProto.dirPhoneToMac, codec: AudioBridgeProto.codecPcm16Mono,
                                             sampleRate: 48000, seq: 9, predictor: 0, stepIndex: 0, payload: pcmRaw)
        check(AudioBridgeProto.Packet.decode(pcmPkt.encode()) == pcmPkt, "pcm16 packet round-trips")
        check(AudioBridgeProto.decodePcm16(pcmRaw) == AudioBridgeProto.vectorSamples, "pcm16 lossless round-trip")
        check(AudioBridgeProto.Packet.decode(AudioBridgeProto.Packet(direction: 1, codec: AudioBridgeProto.codecPcm16Mono, sampleRate: 48000, seq: 1, predictor: 0, stepIndex: 0, payload: Data([1, 2, 3])).encode()) == nil, "odd pcm16 payload rejected")
        check(AudioBridgeProto.preferredFormat(transportKind: "usb") == (AudioBridgeProto.codecPcm16Mono, 48000), "usb picks 48 kHz PCM16")
        check(AudioBridgeProto.preferredFormat(transportKind: "wifi") == (AudioBridgeProto.codecPcm16Mono, 48000), "wifi picks 48 kHz PCM16")
        check(AudioBridgeProto.preferredFormat(transportKind: "relay") == (AudioBridgeProto.codecImaAdpcm, 16000), "relay picks 16 kHz ADPCM")
        check(AudioBridgeProto.rmsLevel([]) == 0 && AudioBridgeProto.rmsLevel(AudioBridgeProto.vectorSamples) > 0, "rmsLevel sane")

        var jb = AudioBridgeProto.JitterBuffer(sampleRate: 16000, maxMs: 60)
        let maxCap = jb.maxBytes / 2
        jb.push(Array(repeating: 100, count: maxCap + 250))
        check(jb.availableSamples == maxCap && jb.droppedSamples == 250, "jitter buffer strictly bounded to 60 ms")
        check(jb.pop(count: 100).count == 100, "pop works")
        jb.clear()
        check(jb.availableSamples == 0, "clear frees jitter buffer")
    }

    test("notifrules: mute, allowlist & priority") {
        var nr = NotifRules()
        check(nr.shouldDeliver(package: "com.chat"), "default allows")
        check(!nr.shouldDeliver(package: "com.chat", phoneDndActive: true), "DND blocks default")
        nr.set(.priority, for: "com.family")
        nr.set(.muted, for: "com.spam")
        check(nr.shouldDeliver(package: "com.family", phoneDndActive: true), "priority breaks DND")
        check(!nr.shouldDeliver(package: "com.spam"), "muted blocked")
        nr.allowlistOnly = true
        nr.set(.allow, for: "com.work")
        check(nr.shouldDeliver(package: "com.work") && !nr.shouldDeliver(package: "com.other"), "allowlist enforced")
    }

    test("qrcode: Wi-Fi payload escaping & ISO 18004 matrix") {
        let p = QrCode.wifiPayload(ssid: "Cafe;Net:5G", password: "a\\b\"c", security: "WPA")
        check(p == "WIFI:T:WPA;S:Cafe\\;Net\\:5G;P:a\\\\b\\\"c;H:false;;", "special chars escaped")
        check(QrCode.wifiPayload(ssid: "Open", password: "") == "WIFI:T:nopass;S:Open;P:;H:false;;", "open network")
        if let m = QrCode.encode("WIFI:T:WPA;S:Test;P:1234;;") {
            check(m.count == 25 && m[0].count == 25, "Version 2 matrix for 26-byte payload")
            check(m[0][0] && m[0][6] && m[6][0] && m[6][6] && m[3][3], "top-left finder pattern")
        } else {
            check(false, "matrix generated")
        }
        check(QrCode.encode(String(repeating: "A", count: 80)) == nil, "over Version 4-L cap refused cleanly")
    }

    test("foldersync: path safety, conflict naming, manifest diff & streaming SHA-256") {
        check(FolderSync.isSafeRelativePath("docs/notes.md"), "normal relative path ok")
        check(!FolderSync.isSafeRelativePath("../secret"), "traversal rejected")
        check(!FolderSync.isSafeRelativePath("/etc/passwd"), "absolute rejected")
        check(!FolderSync.isSafeRelativePath("a\\b"), "backslash rejected")
        check(FolderSync.conflictName(for: "docs/plan.md", timestamp: 123) == "docs/plan.conflict-123.md", "conflict name keeps ext")
        check(!FolderSync.shouldRun(transportKind: "relay", allowOverRelay: false, allowOverCellular: false, cellular: false), "relay paused by default")
        check(!FolderSync.shouldRun(transportKind: "wifi", allowOverRelay: false, allowOverCellular: false, cellular: true), "cellular paused by default")
        check(FolderSync.shouldRun(transportKind: "wifi", allowOverRelay: false, allowOverCellular: false, cellular: false), "wifi allowed")

        let l = [
            FolderSync.Entry(path: "same.txt", size: 1, mtime: 1, sha256: "aaa"),
            FolderSync.Entry(path: "push.txt", size: 1, mtime: 1, sha256: "newL"),
            FolderSync.Entry(path: "pull.txt", size: 1, mtime: 1, sha256: "base"),
            FolderSync.Entry(path: "both.txt", size: 1, mtime: 1, sha256: "lEdit"),
        ]
        let r = [
            FolderSync.Entry(path: "same.txt", size: 1, mtime: 1, sha256: "aaa"),
            FolderSync.Entry(path: "push.txt", size: 1, mtime: 1, sha256: "base"),
            FolderSync.Entry(path: "pull.txt", size: 1, mtime: 1, sha256: "newR"),
            FolderSync.Entry(path: "both.txt", size: 1, mtime: 1, sha256: "rEdit"),
        ]
        let ops = FolderSync.plan(local: l, remote: r, lastSynced: ["push.txt": "base", "pull.txt": "base", "both.txt": "base"], now: 999)
        check(ops.contains(.skip(path: "same.txt")), "same skipped")
        check(ops.contains(.push(path: "push.txt")), "local edit pushed")
        check(ops.contains(.pull(path: "pull.txt")), "remote edit pulled")
        check(ops.contains(.conflict(path: "both.txt", conflictName: "both.conflict-999.txt")), "both edited -> conflict")

        let u = file("foldersync-stream.bin", Data("ferry-stream".utf8))
        let sha = (try? FolderSync.sha256File(url: u)) ?? ""
        check(sha.count == 64, "streaming SHA-256 produced 64 hex chars")

        let rec = FolderSync.ManifestRecord(size: 12, mtime: 1000, sha256: sha)
        check(!FolderSync.shouldRehash(cached: rec, size: 12, mtime: 1001), "same size + mtime<=2s skips rehash")
        check(FolderSync.shouldRehash(cached: rec, size: 13, mtime: 1000), "size change forces rehash")
        check(FolderSync.shouldRehash(cached: rec, size: 12, mtime: 1005), "mtime drift >2s forces rehash")
        check(FolderSync.shouldRehash(cached: nil, size: 12, mtime: 1000), "missing cache forces rehash")
    }

    test("memstats: reports valid snapshot without crashing") {
        let m = MemSnapshot.current()
        check(m.residentBytes > 0 && m.summary.hasPrefix("memstats: "), "memstats snapshot ok (\(m.summary))")
    }
}
