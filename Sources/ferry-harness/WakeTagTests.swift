import Foundation
import LinkCore

/// SECURITY.md fix 7: the same vectors as android/test/.../WakeTagTest.java (computed independently with Python).
func wakeTagTests() {
    let k = Data((1...32).map { UInt8($0) })
    test("wake tag: vectors match the phone's") {
        check(WakeTag.tag(secret: k, slot: 59000000) == "7e2db8b7faa0a055", "slot 59000000")
        check(WakeTag.tag(secret: k, slot: 0) == "8610c13188de53ec", "slot 0")
        check(WakeTag.tag(secret: k, slot: -3) == "a8e9ca89cf251d4a", "slot -3")
    }
    test("wake tag: message forms") {
        let d = Date(timeIntervalSince1970: 59000000 * 30 + 5)
        check(WakeTag.message(secret: k, at: d) == "ferry-wake 7e2db8b7faa0a055", "plain")
        check(WakeTag.message(secret: k, privnet: true, at: d) == "ferry-wake privnet 7e2db8b7faa0a055", "privnet")
    }
}
