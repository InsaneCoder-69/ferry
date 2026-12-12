import Foundation
import LinkCore
import MTPKit
import FerryCore
import FakePhone

/// P3.4 / P3.5: Phone Screen and files over 20 MB: local links always; direct only with the opt-in; relay never.
/// The phone's FarGuardTest checks the same table.
func farGuardTests() {
    test("far guard: Phone Screen by link kind and the opt-in") {
        for k in ["usb", "wifi", "", "other"] {
            check(FarGuard.screen(kind: k, overData: false) == .allow && FarGuard.screen(kind: k, overData: true) == .allow, "\(k): local, always")
        }
        check(FarGuard.screen(kind: "relay", overData: false) == .wait(.relay(settingOn: false)), "relay, opt-in off: waits")
        check(FarGuard.screen(kind: "relay", overData: true) == .wait(.relay(settingOn: true)), "relay, opt-in on: still waits (never the relay)")
        check(FarGuard.screen(kind: "direct", overData: false) == .wait(.settingOff), "direct, opt-in off: waits")
        check(FarGuard.screen(kind: "direct", overData: true) == .allow, "direct, opt-in on: allowed")
    }

    test("far guard: files by size, kind, opt-in and clipboard") {
        let big = FarGuard.bigFileBytes
        check(big == 20_000_000, "20 MB (decimal, as the transfer bar shows)")
        for k in ["relay", "direct"] {
            check(FarGuard.file(kind: k, overData: false, bytes: big) == .allow, "\(k): exactly 20 MB goes")
            check(FarGuard.file(kind: k, overData: false, bytes: 1) == .allow, "\(k): small goes")
            check(FarGuard.file(kind: k, overData: false, bytes: -1) == .allow, "\(k): unknown size counts as small on the Mac")
        }
        check(FarGuard.file(kind: "relay", overData: false, bytes: big + 1) == .wait(.relay(settingOn: false)), "relay, big: waits")
        check(FarGuard.file(kind: "relay", overData: true, bytes: 5_000_000_000) == .wait(.relay(settingOn: true)), "relay, big, opt-in on: waits")
        check(FarGuard.file(kind: "direct", overData: false, bytes: big + 1) == .wait(.settingOff), "direct, big, opt-in off: waits")
        check(FarGuard.file(kind: "direct", overData: true, bytes: big + 1) == .allow, "direct, big, opt-in on: goes")
        check(FarGuard.file(kind: "usb", overData: false, bytes: 5_000_000_000) == .allow && FarGuard.file(kind: "wifi", overData: false, bytes: big * 100) == .allow, "local: any size")
        check(FarGuard.file(kind: "relay", overData: false, bytes: big + 1, clip: true) == .refuse(.relay(settingOn: false)), "a big copied file far apart is not sent")
        check(FarGuard.file(kind: "direct", overData: false, bytes: big + 1, clip: true) == .refuse(.settingOff), "and not over direct without the opt-in")
        check(FarGuard.file(kind: "direct", overData: true, bytes: big + 1, clip: true) == .allow, "but over direct with it")
        check(FarGuard.file(kind: "wifi", overData: false, bytes: big + 1, clip: true) == .allow, "and near")
    }

    test("far guard: the words (data cost, plain directions, no addresses)") {
        check(FarGuard.costLine() == "Uses the phone's mobile data: about 1.8 GB an hour of Phone Screen, plus each file's size", "4 Mbit/s → 1.8 GB an hour: \(FarGuard.costLine())")
        let off = FarGuard.screenNote(.relay(settingOn: false)), on = FarGuard.screenNote(.relay(settingOn: true)), d = FarGuard.screenNote(.settingOff)
        check([off, on, d].allSatisfy { $0.title == "Phone Screen works when you're near" }, "one title")
        check(off.detail.contains("turn on “Phone Screen and Big Files over Mobile Data”") && d.detail.contains("turn on “Phone Screen and Big Files over Mobile Data”"), "says which setting when it would help")
        check(!on.detail.contains("turn on") && on.detail.contains("direct path"), "opt-in already on: no setting advice")
        let f = FarGuard.fileNote(name: "film.mov", bytes: 85_300_000, .settingOff, clip: false)
        check(f.title == "Waits until you're near: film.mov" && f.body.hasPrefix("film.mov (85.3 MB) goes when the phone is on the same Wi-Fi or the cable."), f.body)
        let c = FarGuard.fileNote(name: "big.zip", bytes: 30_000_000, .relay(settingOn: true), clip: true)
        check(c.title == "Not copied to the phone: big.zip" && !c.body.contains("turn on"), c.body)
    }

    test("far guard: Phone Files, Recent Photos and files from older phones (decisions and words)") {
        let big = FarGuard.bigFileBytes
        for k in ["usb", "wifi"] { check(FarGuard.copyWhy(kind: k, overData: false, bytes: big * 50) == nil, "\(k): any copy") }
        for k in ["relay", "direct"] {
            check(FarGuard.copyWhy(kind: k, overData: false, bytes: big) == nil && FarGuard.copyWhy(kind: k, overData: false, bytes: -1) == nil, "\(k): up to 20 MB (or unknown) copies")
        }
        check(FarGuard.copyWhy(kind: "relay", overData: false, bytes: big + 1) == .relay(settingOn: false), "relay: big refused")
        check(FarGuard.copyWhy(kind: "relay", overData: true, bytes: big + 1) == .relay(settingOn: true), "relay with the opt-in: still refused")
        check(FarGuard.copyWhy(kind: "direct", overData: false, bytes: big + 1) == .settingOff, "direct, opt-in off: refused")
        check(FarGuard.copyWhy(kind: "direct", overData: true, bytes: big + 1) == nil, "direct, opt-in on: copies")
        // MTPKit's backstop codes say the same words as the controller's reason.
        check(MTPError.response(op: 0x95C1, code: ResponseCode.ferryFarApart).description == FarGuard.copyNote(.relay(settingOn: false)), "0xAF02 = copyNote (setting would help)")
        check(MTPError.response(op: 0x95C1, code: ResponseCode.ferryFarApart).description == FarGuard.copyNote(.settingOff), "same words for direct without the opt-in")
        check(MTPError.response(op: 0x95C1, code: ResponseCode.ferryFarApartOptInOn).description == FarGuard.copyNote(.relay(settingOn: true)), "0xAF03 = copyNote (opt-in on)")
        check(ResponseCode.name(0xAF02) == "big file while far apart", "code name")
        for w in [FarGuard.Why.relay(settingOn: false), .relay(settingOn: true), .settingOff] {
            check(FarGuard.why(wire: FarGuard.wireName(w)) == w, "wire name round trip: \(FarGuard.wireName(w))")
        }
        check(["relay", "relay_on", "setting_off"] == [FarGuard.wireName(.relay(settingOn: false)), FarGuard.wireName(.relay(settingOn: true)), FarGuard.wireName(.settingOff)], "wire names match the phone's")
        check(FarGuard.why(wire: "") == nil && FarGuard.why(wire: "other") == nil, "unknown wire name")
        check(FarGuard.photoNote(name: "VID_1.mp4", bytes: 85_300_000, .settingOff) == "VID_1.mp4 (85.3 MB) comes only when the phone is near (same Wi-Fi or the cable), never through the far-apart relay. To bring it over the phone's mobile data, turn on “Phone Screen and Big Files over Mobile Data” in Ferry's menu.", "photo note")
        check(!FarGuard.photoNote(name: "v", bytes: -1, .relay(settingOn: true)).contains("turn on") && !FarGuard.photoNote(name: "v", bytes: -1, .relay(settingOn: true)).contains("MB)"), "photo note: opt-in on, no size")
        let i = FarGuard.incomingNote(name: "big.zip", bytes: 30_000_000, .relay(settingOn: false))
        check(i.title == "Not received: big.zip" && i.body.hasPrefix("big.zip (30.0 MB) is over 20 MB") && i.body.contains("turn on"), i.body)
    }

    test("far guard: Phone Files copies over the limit fail at once with the reason, no bytes moved") {
        let (c, p) = ready()
        let f = root()
        let small = file("fg/small.bin", random(500, 11)), bigFile = file("fg/big.bin", random(5_000, 12))
        c.upload([bigFile], to: f)                         // no guard yet: on the phone for the download check
        check(idle(c) && names(p, in: 0).contains("big.bin"), "set-up upload")
        let reason = FarGuard.copyNote(.relay(settingOn: false))
        var asked: [UInt64] = []
        c.transferGuard = { t, id in asked.append(id); return t.size > 1_000 ? reason : nil }    // a 1 KB stand-in for 20 MB
        let ups = c.upload([small, file("fg/big2.bin", random(5_000, 13))], to: f)
        check(idle(c), "uploads settled")
        check(ups[0].status == .done && names(p, in: 0).contains("small.bin"), "small file copies")
        check(ups[1].status == .failed(reason) && ups[1].bytesDone == 0 && !names(p, in: 0).contains("big2.bin"), "big file refused before any byte: \(ups[1].status)")
        let obj = try! list(c, f)!.get().first { $0.name == "big.bin" }!
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("fg-out-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let d = c.download([obj], into: out)[0]
        check(idle(c) && d.status == .failed(reason) && !FileManager.default.fileExists(atPath: out.appendingPathComponent("big.bin").path), "big download refused, nothing written")
        check(!asked.isEmpty, "the guard is asked with the phone's id")
        c.transferGuard = nil
    }
}
