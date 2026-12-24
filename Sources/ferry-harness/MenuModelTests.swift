import Foundation
import LinkCore

/// The menu bar quick panel and icon (owner's walkthrough, 12-13).
func menuModelTests() {
    test("menu: status, needs you, core actions, switches, then Open Ferry / Save Log / Quit; greyed when not linked") {
        let linked = MenuModel.State(paired: true, linked: true, phoneName: "Pixel", battery: "82%", kind: "usb",
                                     needs: ["Allow it again."], browserName: "Safari", lockOn: true)
        let e = MenuModel.entries(linked), ids = e.map(\.id)
        check(e.first?.title == "Pixel — 82%, over the cable", "status line: name, battery, how: \(e.first?.title ?? "")")
        check(ids.prefix(2) == ["status", "needs0"], "needs you right under the status")
        for id in ["screen", "send", "files", "photos", "messages", "ring", "page", "login", "lock", "dnd", "edge", "open", "log", "quit"] {
            check(ids.contains(id), "has \(id)")
        }
        check(Array(ids.suffix(3)) == ["open", "log", "quit"], "ends with Open Ferry, Save Log, Quit")
        check(ids.firstIndex(of: "screen")! < ids.firstIndex(of: "login")!, "actions before switches")
        check(e.first { $0.id == "lock" }?.kind == .toggle(true), "switch state shown")
        check(e.allSatisfy { $0.kind == .separator || $0.kind == .info || $0.enabled }, "linked: everything usable")
        let off = MenuModel.entries(.init(paired: true, linked: false))
        check(off.first?.title == "Phone not connected", "not linked: said so")
        check(off.filter { ["screen", "send", "photos", "messages", "ring", "page", "dnd"].contains($0.id) }.allSatisfy { !$0.enabled }, "phone actions greyed when not linked")
        check(off.first { $0.id == "files" }?.enabled == true && off.first { $0.id == "open" }?.enabled == true, "Phone Files (USB file mode) and Open Ferry still work")
        let none = MenuModel.entries(.init(paired: false, linked: false)).map(\.id)
        check(none.contains("pair") && !none.contains("screen") && !none.contains("lock"), "unpaired: pair first, no phone actions")
        check(!ids.contains("bigdata") && MenuModel.entries(.init(paired: true, linked: true, relaySet: true)).contains { $0.id == "bigdata" },
              "mobile-data switch only with the relay set (it means nothing without)")
        check(MenuModel.how(kind: "wifi", onTether: true) == "over the cable (Wired Internet)" && MenuModel.how(kind: "direct", onTether: false) == "far apart (direct)", "plain words for each link")
        check(e.first { $0.id == "page" }?.title == "Open Safari Page on Phone", "page item names the browser")
        // 12-16 owner: cable in, phone charging, but the Mac's port turned its data off: say that, not "not connected".
        check(MenuModel.status(.init(paired: true, linked: false, cableDataOff: true)) == MenuModel.cableDataOffLine, "cable in, no data: said so")
        check(MenuModel.status(.init(paired: true, linked: true, phoneName: "Pixel", kind: "wifi", cableDataOff: true))
              == "Pixel, over Wi-Fi (cable in, no data: re-plug it)", "on Wi-Fi with a dead cable: both said")
        check(MenuModel.status(.init(paired: true, linked: true, phoneName: "Pixel", kind: "usb", cableDataOff: true)) == "Pixel, over the cable",
              "a live cable session wins over a stale data-off note")
    }

    test("menu icon: one logo; state is a badge") {
        check(MenuIconState.pick(paired: true, linked: true, wiredPrimary: false) == .linked && MenuIconState.linked.badge == "none", "linked: no badge")
        check(MenuIconState.pick(paired: true, linked: false, wiredPrimary: false).badge == "ring", "not linked: ring")
        check(MenuIconState.pick(paired: false, linked: false, wiredPrimary: false).badge == "ring", "unpaired: ring")
        check(MenuIconState.pick(paired: true, linked: true, wiredPrimary: true).badge == "cable", "Wired Internet primary: cable dot")
    }

    test("clip history: MRU dedup, cap, size limit, preview, clear") {
        let h = ClipHistory(maxItems: 3, maxBytes: 12)
        h.record("first", fromPhone: false)
        h.record("second", fromPhone: true)
        h.record("third", fromPhone: false)
        h.record("second", fromPhone: false)
        check(h.entries.map(\.text) == ["second", "third", "first"], "dedup moves item to front")
        check(h.entries[0].fromPhone == false, "re-copy updates source")
        h.record("fourth", fromPhone: true)
        check(h.entries.map(\.text) == ["fourth", "second", "third"], "evicts oldest past maxItems")
        h.record("", fromPhone: false)
        h.record(String(repeating: "x", count: 13), fromPhone: false)
        check(h.entries.count == 3, "ignores empty and oversized entries")
        check(h.entries[0].preview == "📱 fourth", "phone preview badge")
        h.record("a\n\tb   c", fromPhone: false)
        check(h.entries[0].preview == "💻 a b c", "collapses whitespace in preview")
        h.clear()
        check(h.entries.isEmpty, "clear removes all entries")
    }

    test("notification actions: parse bounds, ids, stable category") {
        let raw: [[String: Any]] = [
            ["idx": 0, "title": "  Mark as read\n"],
            ["idx": 0, "title": "Duplicate idx"],
            ["idx": -1, "title": "Bad idx"],
            ["idx": 1, "title": "   "],
            ["idx": 2, "title": "Archive this very long conversation title"],
            ["idx": 3, "title": "Mute"],
            ["idx": 4, "title": "Overflow"]
        ]
        let acts = NotifActions.parse(raw)
        check(acts.count == 3, "capped at 3 valid actions (got \(acts.count))")
        check(acts[0] == .init(idx: 0, title: "Mark as read"), "trimmed and cleaned title")
        check(acts[1].idx == 2 && acts[1].title.count == NotifActions.maxTitleChars && acts[1].title.hasSuffix("…"), "clipped long title")
        check(acts[2] == .init(idx: 3, title: "Mute"), "kept 3rd valid action")
        check(NotifActions.actionIndex(NotifActions.actionId(2)) == 2, "round-trips action id")
        check(NotifActions.actionIndex("REPLY") == nil && NotifActions.actionIndex("ACT:99") == nil, "rejects invalid action ids")
        check(NotifActions.categoryId(canReply: true, actions: []) == "PHONE_REPLY", "empty falls back to PHONE_REPLY")
        check(NotifActions.categoryId(canReply: false, actions: []) == "PHONE", "empty falls back to PHONE")
        let c1 = NotifActions.categoryId(canReply: true, actions: acts)
        let c2 = NotifActions.categoryId(canReply: true, actions: acts)
        let c3 = NotifActions.categoryId(canReply: false, actions: acts)
        check(c1 == c2 && c1 != c3 && c1.hasPrefix("PHONE_A_R_"), "stable distinct dynamic category id")
    }
}
