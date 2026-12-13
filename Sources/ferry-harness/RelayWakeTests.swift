import Foundation
import LinkCore

/// P3.8 (12-13): wakes stay on the first relay (the project's, with the push key) when the rooms move to another.
/// The phone's RelayWakeTest checks the same vectors.
func relayWakeTests() {
    test("relay wake: kept address, the address used, the HTTP form (same vectors as the phone)") {
        for (st, nr, want) in RelayWake.keptVectors { check(RelayWake.keptAfterSet(stored: st, newRelay: nr) == want, "kept \(st ?? "nil") + \(nr ?? "nil")") }
        for (st, r, want) in RelayWake.addressVectors { check(RelayWake.address(stored: st, relay: r) == want, "address \(st ?? "nil") / \(r ?? "nil")") }
        for (b, p, want) in RelayWake.httpVectors { check(RelayWake.http(base: b, path: p) == want, "http \(b)") }
        // The 12-13 case: project relay first, then the person's own: wakes stay on the project's.
        let first = RelayWake.keptAfterSet(stored: nil, newRelay: "wss://ferry-relay.ferryworkerdev.workers.dev")
        let after = RelayWake.keptAfterSet(stored: first, newRelay: "wss://ferry-relay.my-own.workers.dev")
        check(after == "wss://ferry-relay.ferryworkerdev.workers.dev", "a later relay doesn't move the wakes")
        check(RelayWake.http(base: RelayWake.address(stored: after, relay: "wss://ferry-relay.my-own.workers.dev")!, path: "v1/wake/r")
              == "https://ferry-relay.ferryworkerdev.workers.dev/v1/wake/r", "the wake post goes to the project's relay")
    }
}
