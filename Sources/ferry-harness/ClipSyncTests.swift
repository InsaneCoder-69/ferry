import Foundation
import LinkCore

/// Unit tests for ClipSync: sequence-matched receipts, offline mutual exclusion,
/// relay/Wi-Fi handover retries beyond 60 s, 30 min stale cutoff, and inline size limits.
func clipSyncTests() {
    test("ClipSync: seq-matched receipts and stale receipt rejection") {
        var cs = ClipSync()
        let t0 = Date(timeIntervalSince1970: 1_000)
        let first = cs.localText("alpha", connected: true, now: t0)
        check(first != nil && first!.text == "alpha" && first!.seq == 1, "first text gets seq 1")
        let second = cs.localText("beta", connected: true, now: t0.addingTimeInterval(1))
        check(second != nil && second!.text == "beta" && second!.seq == 2, "second text gets seq 2")
        // Late receipt for seq 1 must NOT clear seq 2.
        check(!cs.confirm(seq: 1, utf16Length: 5), "stale seq 1 receipt ignored")
        check(cs.unconfirmed?.seq == 2, "seq 2 stays unconfirmed")
        // File receipt must NOT clear pending text.
        check(!cs.confirm(seq: 2, utf16Length: 4, clipFile: true), "file receipt ignored for text")
        check(cs.unconfirmed?.seq == 2, "seq 2 still unconfirmed after file receipt")
        // Exact receipt clears seq 2.
        check(cs.confirm(seq: 2, utf16Length: 4), "matching seq 2 receipt confirms")
        check(cs.unconfirmed == nil, "unconfirmed cleared")
        // Duplicate copy is skipped without force, sent with force.
        check(cs.localText("beta", connected: true, now: t0.addingTimeInterval(2)) == nil, "duplicate skipped")
        check(cs.localText("beta", connected: true, now: t0.addingTimeInterval(2), force: true)?.seq == 3, "forced resend gets new seq")
    }

    test("ClipSync: legacy receipt without seq matches utf16 length") {
        var cs = ClipSync()
        _ = cs.localText("héllo😀", connected: true, now: Date())
        check(!cs.confirm(seq: nil, utf16Length: 3), "mismatched legacy length rejected")
        check(cs.unconfirmed != nil, "still unconfirmed after mismatch")
        check(cs.confirm(seq: nil, utf16Length: ("héllo😀" as NSString).length), "matching legacy utf16 length confirms")
        check(cs.unconfirmed == nil, "cleared by legacy receipt")
    }

    test("ClipSync: unconfirmed copy survives close after 60 s (relay/idle timeout), expires after 30 min") {
        var cs = ClipSync()
        let t0 = Date(timeIntervalSince1970: 10_000)
        _ = cs.localText("important", connected: true, now: t0)
        // Simulate silent relay timeout 5 minutes later (> old 60 s bug!).
        let resend = cs.linkClosed(now: t0.addingTimeInterval(300))
        check(resend == "important", "5-minute unconfirmed copy queued on close")
        let act = cs.linkOpened(currentText: "important", now: t0.addingTimeInterval(305))
        check(act.text?.text == "important", "re-sent when link returns")
        check(cs.unconfirmed?.seq == act.text?.seq, "re-send tracks new seq")
        // Close after 31 minutes: stale copy dropped.
        let expired = cs.linkClosed(now: t0.addingTimeInterval(305 + 31 * 60))
        check(expired == nil && cs.waitingText == nil, "31-minute-old unconfirmed copy dropped")
    }

    test("ClipSync: offline text/file mutual exclusion and remote copy clearing") {
        var cs = ClipSync()
        let t0 = Date(timeIntervalSince1970: 20_000)
        let img = ClipSync.PendingFile(url: URL(fileURLWithPath: "/tmp/a.png"), name: "a.png", isText: false, digest: ClipSync.digest(Data([1, 2, 3])))
        check(!cs.localFile(img, connected: false), "offline file queued")
        check(cs.waitingFile == img, "waitingFile stored")
        // Copying text while still offline must clear waitingFile so the image can't overwrite the newer text on reconnect.
        check(cs.localText("newer text", connected: false, now: t0) == nil, "offline text queued")
        check(cs.waitingFile == nil && cs.waitingText == "newer text", "text clears waitingFile")
        // Copying a file after text clears waitingText.
        check(!cs.localFile(img, connected: false, force: true), "second offline file queued")
        check(cs.waitingText == nil && cs.waitingFile == img, "file clears waitingText")
        // Remote copy arrives from phone: clears stale pending Mac copy so reconnect won't overwrite phone.
        cs.receivedRemoteText("from phone")
        check(cs.waitingText == nil && cs.waitingFile == nil && cs.unconfirmed == nil, "remote text clears all pending")
        let act = cs.linkOpened(currentText: "from phone", now: t0.addingTimeInterval(5))
        check(act.text == nil && act.file == nil, "nothing stale sent on reconnect")
    }

    test("ClipSync: handover promotion and clipboard change guard") {
        var cs = ClipSync()
        let t0 = Date(timeIntervalSince1970: 30_000)
        _ = cs.localText("handover", connected: true, now: t0)
        // Direct attach without onClose (USB <-> Wi-Fi replacement) promotes unconfirmed.
        let act = cs.linkOpened(currentText: "handover", now: t0.addingTimeInterval(120))
        check(act.text?.text == "handover", "unconfirmed promoted on handover at 2 min")
        // If clipboard changed locally before reconnect, stale waitingText is discarded.
        _ = cs.linkClosed(now: t0.addingTimeInterval(125))
        let act2 = cs.linkOpened(currentText: "something else", now: t0.addingTimeInterval(130))
        check(act2.text == nil && cs.waitingText == nil, "changed clipboard drops stale waitingText")
        // Large text threshold check.
        check(ClipSync.shouldInlineText(String(repeating: "a", count: ClipSync.inlineTextLimitBytes)), "256 KB inline ok")
        check(!ClipSync.shouldInlineText(String(repeating: "a", count: ClipSync.inlineTextLimitBytes + 1)), "over 256 KB uses clipText file")
    }
}
