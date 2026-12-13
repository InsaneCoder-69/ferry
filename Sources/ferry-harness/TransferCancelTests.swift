import Foundation
import LinkCore

/// Cancelling a link transfer from either device (file_cancel). Same vectors as the phone's TransfersTest.
func transferCancelTests() {
    test("file cancel: message format both ways, old and odd messages") {
        check(TransferCancel(message: ["t": "file_cancel", "all": true]) == .all, "all")
        let one = TransferCancel(message: ["t": "file_cancel", "dir": "to_mac", "id": NSNumber(value: 77), "rid": "r-1"])
        check(one == .one(dir: .toMac, id: 77, rid: "r-1"), "one, every field")
        check(TransferCancel(message: ["t": "file_cancel", "rid": "r-1"]) == .one(dir: nil, id: nil, rid: "r-1"), "rid only")
        check(TransferCancel(message: ["t": "file_cancel", "dir": "to_phone", "id": NSNumber(value: 5)]) == .one(dir: .toPhone, id: 5, rid: nil), "id only")
        check(TransferCancel(message: ["t": "file_cancel"]) == nil, "neither id nor rid: ignored")
        check(TransferCancel(message: ["t": "file_cancel", "id": NSNumber(value: 0)]) == nil, "id 0: ignored")
        check(TransferCancel(message: ["t": "file_cancel", "id": NSNumber(value: -3)]) == nil, "negative id: ignored")
        check(TransferCancel(message: ["t": "file_cancel", "rid": ""]) == nil, "empty rid: ignored")
        check(TransferCancel(message: ["t": "file_cancel", "dir": "sideways", "id": NSNumber(value: 5)]) == nil, "unknown direction: ignored")
        check(TransferCancel(message: ["t": "file_bad", "rid": "r-1"]) == nil, "another message type")
        check(TransferCancel(message: ["t": "file_cancel", "all": false, "rid": "r-2"]) == .one(dir: nil, id: nil, rid: "r-2"), "all false is not all")
        // Round trip through JSON, the way the link carries it.
        for c in [TransferCancel.all, .one(dir: .toPhone, id: 0x6FFF_FFFF, rid: "abc"), .one(dir: .toMac, id: nil, rid: "x")] {
            let d = try JSONSerialization.data(withJSONObject: c.message)
            let back = try JSONSerialization.jsonObject(with: d) as? [String: Any] ?? [:]
            check(TransferCancel(message: back) == c, "round trip \(c)")
        }
        check(TransferCancel.all.message["t"] as? String == "file_cancel" && TransferCancel.all.message["all"] as? Bool == true, "all on the wire")
    }

    test("file cancel: which transfer a cancel names") {
        let c = TransferCancel.one(dir: .toMac, id: 9, rid: "r")
        check(c.matches(dir: .toMac, id: 9, rid: nil), "same id")
        check(c.matches(dir: .toMac, id: 10, rid: "r"), "same rid, a later try with a new id")
        check(!c.matches(dir: .toPhone, id: 9, rid: "r"), "other direction: not this one")
        check(!c.matches(dir: .toMac, id: 10, rid: "q"), "unknown id and rid: ignored")
        check(!c.matches(dir: .toMac, id: 10, rid: nil), "no rid to compare")
        check(TransferCancel.one(dir: nil, id: nil, rid: "r").matches(dir: .toPhone, id: 1, rid: "r"), "no direction: either way")
        check(TransferCancel.all.matches(dir: .toPhone, id: 1, rid: nil) && TransferCancel.all.matches(dir: .toMac, id: 2, rid: "z"), "all: every transfer")
    }

    test("file cancel: a cancelled rid is never resumed (kept 20 min, lookups don't consume)") {
        let k = CancelledRids(), t0 = Date(timeIntervalSince1970: 1_000_000)
        check(!k.contains("a", now: t0), "unknown")
        k.add("a", now: t0)
        check(k.contains("a", now: t0) && k.contains("a", now: t0.addingTimeInterval(60)), "asked twice: still cancelled")
        check(k.contains("a", now: t0.addingTimeInterval(15 * 60 + 1)), "past the 15 min a half file waits for its resume")
        check(!k.contains("a", now: t0.addingTimeInterval(20 * 60 + 1)), "forgotten after 20 min")
        k.add(nil, now: t0); k.add("", now: t0)
        check(!k.contains(nil, now: t0) && !k.contains("", now: t0), "no rid: nothing kept")
        k.add("b", now: t0); k.add("c", now: t0.addingTimeInterval(21 * 60))
        check(!k.contains("b", now: t0.addingTimeInterval(21 * 60)) && k.contains("c", now: t0.addingTimeInterval(21 * 60)), "old entries pruned")
    }

    test("file cancel: the finished line says Cancelled, never failed") {
        let one = LinkBatchSummary(done: 0, failed: 0, cancelled: 1, toPhone: true)
        check(one.ok && one.cancelledOnly && one.title == "Cancelled", one.title)
        let three = LinkBatchSummary(done: 0, failed: 0, cancelled: 3, toPhone: false)
        check(three.ok && three.cancelledOnly && three.title == "Cancelled 3 files", three.title)
        let mixed = LinkBatchSummary(done: 2, failed: 0, cancelled: 1, toPhone: true)
        check(mixed.ok && !mixed.cancelledOnly && mixed.title == "Sent 2 files to the phone, 1 cancelled", mixed.title)
        let recv = LinkBatchSummary(done: 1, failed: 0, cancelled: 2, toPhone: false)
        check(recv.title == "Received 1 file from the phone, 2 cancelled", recv.title)
        let bad = LinkBatchSummary(done: 0, failed: 1, cancelled: 1, toPhone: true)
        check(!bad.ok && !bad.cancelledOnly && bad.title == "The file didn't copy, 1 cancelled: send it again", bad.title)
        // Without cancels, the lines are what they were.
        check(LinkBatchSummary(done: 1, failed: 0, cancelled: 0, toPhone: true).title == "Sent 1 file to the phone", "sent")
        check(LinkBatchSummary(done: 3, failed: 0, cancelled: 0, toPhone: false).title == "Received 3 files from the phone", "received")
        check(LinkBatchSummary(done: 2, failed: 1, cancelled: 0, toPhone: true).title == "2 files done, 1 didn't copy: send those again", "partly failed")
        check(LinkBatchSummary(done: 0, failed: 2, cancelled: 0, toPhone: true).title == "2 files didn't copy: send them again", "all failed")
        check(!LinkBatchSummary(done: 0, failed: 2, cancelled: 0, toPhone: true).ok, "failed is not ok")
    }
}
