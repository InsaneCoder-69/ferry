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
    }

    test("menu icon: one logo; state is a badge") {
        check(MenuIconState.pick(paired: true, linked: true, wiredPrimary: false) == .linked && MenuIconState.linked.badge == "none", "linked: no badge")
        check(MenuIconState.pick(paired: true, linked: false, wiredPrimary: false).badge == "ring", "not linked: ring")
        check(MenuIconState.pick(paired: false, linked: false, wiredPrimary: false).badge == "ring", "unpaired: ring")
        check(MenuIconState.pick(paired: true, linked: true, wiredPrimary: true).badge == "cable", "Wired Internet primary: cable dot")
    }
}
