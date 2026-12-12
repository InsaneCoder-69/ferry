import Foundation
import LinkCore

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
}
