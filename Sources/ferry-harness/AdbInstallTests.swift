import Foundation
import LinkCore

/// First install of the phone app over the cable (plan: "First install over ADB from the Mac").
func adbInstallTests() {
    test("adb install: where adb is looked for") {
        let c = AdbInstall.candidates(home: "/Users/a", env: ["ANDROID_HOME": "/opt/sdk/", "ANDROID_SDK_ROOT": "relative/path"])
        check(c == ["/Users/a/Library/Android/sdk/platform-tools/adb", "/opt/homebrew/bin/adb", "/usr/local/bin/adb", "/opt/sdk/platform-tools/adb"], "\(c)")
        check(AdbInstall.candidates(home: "/Users/a", env: ["ANDROID_HOME": "/opt/homebrew/bin/.."]).count == 4, "absolute ANDROID_HOME added")
        check(AdbInstall.candidates(home: "/Users/a", env: ["ANDROID_HOME": "/Users/a/Library/Android/sdk"]).count == 3, "no duplicate")
    }
    test("adb install: devices list") {
        let out = """
        * daemon not running; starting now at tcp:5037
        * daemon started successfully
        List of devices attached
        1A2B3C4D       device usb:1-1 product:shiba model:Pixel_8 device:shiba transport_id:1
        R58N12345      unauthorized usb:1-2 transport_id:2
        emulator-5554\toffline

        """
        let d = AdbInstall.devices(out)
        check(d == [.init(serial: "1A2B3C4D", state: "device", model: "Pixel_8"), .init(serial: "R58N12345", state: "unauthorized", model: ""),
                    .init(serial: "emulator-5554", state: "offline", model: "")], "\(d)")
        check(d[0].name == "Pixel 8" && d[1].name == "R58N12345", "names")
        check(AdbInstall.devices("List of devices attached\n\n").isEmpty, "none")
        check(AdbInstall.devices("XYZ no permissions (user in plugdev group); see [http://...]")[0].state == "no permissions", "no permissions")
    }
    test("adb install: which phone") {
        let p8 = AdbInstall.Device(serial: "A", state: "device", model: "Pixel_8"), un = AdbInstall.Device(serial: "B", state: "unauthorized", model: "")
        let off = AdbInstall.Device(serial: "C", state: "offline", model: "")
        check(AdbInstall.pick([]) == .none, "none")
        check(AdbInstall.pick([un, p8]) == .one(p8), "the ready one wins")
        check(AdbInstall.pick([un]) == .needsAllow(un), "needs Allow on the phone")
        check(AdbInstall.pick([off]) == .offline(off), "offline")
        let p2 = AdbInstall.Device(serial: "D", state: "device", model: "")
        check(AdbInstall.pick([p8, p2]) == .several([p8, p2]), "two ready: ask")
        check(AdbInstall.message(.none)!.contains("USB debugging") && AdbInstall.message(.one(p8)) == nil, "messages")
    }
    test("adb install: command and outcomes") {
        check(AdbInstall.installArgs(serial: "A", apk: "/x/Ferry.apk") == ["-s", "A", "install", "-r", "/x/Ferry.apk"], "replace only, no -g, no -d")
        check(AdbInstall.outcome(exit: 0, output: "Performing Streamed Install\nSuccess\n") == .installed, "success")
        check(AdbInstall.outcome(exit: 1, output: "adb: failed to install x.apk: Failure [INSTALL_FAILED_UPDATE_INCOMPATIBLE: Existing package io.github.ferry_mtp.ferry signatures do not match newer version; ignoring!]") == .otherKey, "other key")
        check(AdbInstall.outcome(exit: 1, output: "Failure [INSTALL_FAILED_VERSION_DOWNGRADE]") == .newerThere, "downgrade")
        check(AdbInstall.outcome(exit: 1, output: "Failure [INSTALL_FAILED_INSUFFICIENT_STORAGE]") == .noSpace, "storage")
        check(AdbInstall.outcome(exit: 1, output: "Failure [INSTALL_FAILED_USER_RESTRICTED: Install canceled by user]") == .blockedByPhone, "maker switch")
        check(AdbInstall.outcome(exit: 1, output: "Failure [INSTALL_FAILED_OLDER_SDK: Requires newer sdk version #33 (current version is #30)]") == .oldAndroid, "old Android")
        check(AdbInstall.outcome(exit: 1, output: "Failure [INSTALL_FAILED_VERIFICATION_FAILURE]") == .rejected, "verifier")
        check(AdbInstall.outcome(exit: 1, output: "adb: device 'A' not found") == .lostPhone, "unplugged")
        check(AdbInstall.outcome(exit: 1, output: "error: device not found") == .lostPhone, "unplugged (older adb)")
        check(AdbInstall.outcome(exit: 1, output: "adb: device offline") == .lostPhone, "offline")
        check(AdbInstall.outcome(exit: 0, output: "Success but also INSTALL_FAILED_OLDER_SDK") == .oldAndroid, "a failure word wins over Success")
        check(AdbInstall.outcome(exit: 1, output: "Success") == .failed("Success"), "Success with a failing exit isn't success")
        check(AdbInstall.outcome(exit: 2, output: "") == .failed("adb exited with 2"), "empty output")
        check(AdbInstall.message(.installed, phone: "Pixel 8").contains("turn USB debugging off"), "says to turn debugging off after")
    }
}
