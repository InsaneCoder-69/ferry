import Foundation
import LinkCore

/// SECURITY.md fix 7 (v2): the same vectors as android/test/.../WakeTagTest.java (computed independently with Python).
func wakeTagTests() {
    let k = Data((1...32).map { UInt8($0) })
    let na = Data((0xa0...0xa7).map { UInt8($0) }), nz = Data(count: 8)
    test("wake tag: vectors match the phone's") {
        check(WakeTag.tag(secret: k, privnet: false, slot: 59000000, nonce: na) == "ea30156a978fe905", "plain")
        check(WakeTag.tag(secret: k, privnet: true, slot: 59000000, nonce: na) == "e784634e075885dd", "privnet")
        check(WakeTag.tag(secret: k, privnet: false, slot: -3, nonce: nz) == "cbe4723f162d5bc2", "slot -3")
    }
    test("wake tag: message forms") {
        let d = Date(timeIntervalSince1970: 59000000 * 30 + 5)
        check(WakeTag.message(secret: k, at: d, nonce: na) == "ferry-wake a0a1a2a3a4a5a6a7 ea30156a978fe905", "plain")
        check(WakeTag.message(secret: k, privnet: true, at: d, nonce: na) == "ferry-wake privnet a0a1a2a3a4a5a6a7 e784634e075885dd", "privnet")
        check(WakeTag.message(secret: k) != WakeTag.message(secret: k), "a fresh nonce every time")
    }
}
