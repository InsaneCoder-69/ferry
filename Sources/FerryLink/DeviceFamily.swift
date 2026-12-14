import AppKit
import UserNotifications
import LinkCore
import CryptoKit

/// The Mac side of the device keyring (ecosystem plan step 3): the list of devices that trust each other, the
/// "Add <device> to your Ferry devices?" confirm, "Your Ferry Devices" in the menu (remove one: it is locked out
/// everywhere within a minute), joining another Mac's devices, and the "keyring" test hooks.
/// Owned by LinkController; main thread unless noted. Kept out of LinkController.swift so the steps merge cleanly.
final class DeviceFamily: NSObject {
    unowned let link: LinkController
    let keyring: Keyring
    let sync: KeyringSync
    /// Join requests waiting for the person, by notification id.
    private var pending: [String: JoinRequest] = [:]

    static var keyringURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FerryLink", isDirectory: true).appendingPathComponent("keyring.json")
    }

    init(link: LinkController) {
        self.link = link
        let d = UserDefaults.standard
        if d.string(forKey: "macId") == nil { d.set(UUID().uuidString, forKey: "macId") }
        // SECURITY fix 3: the key from the Keychain if it was moved there; nil url when the Keychain didn't answer this
        // run (the file, which only has the marker, stays as it is for the next launch).
        let id = link.vaultIdentity.flatMap { try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: $0) }
        keyring = Keyring(selfId: d.string(forKey: "macId")!, selfName: Host.current().localizedName ?? "Mac", kind: "mac",
                          url: link.keyringFileUnsafe ? nil : DeviceFamily.keyringURL, legacy: link.store, identity: id)
        sync = KeyringSync(keyring: keyring)
        super.init()
    }

    func start(_ server: LinkServer) {
        server.keyring = keyring
        server.onJoin = { [weak self] r in
            // onCancel is set here, on the server queue, before the request can end; both hops reach main in order.
            let id = "join:" + UUID().uuidString
            r.onCancel = { DispatchQueue.main.async { self?.cancelled(id) } }
            DispatchQueue.main.async { self?.ask(r, id) }
        }
        server.onPeerSynced = { [weak self] id in self?.sync.compared(with: id) }
        keyring.onChange = { [weak self] gone in DispatchQueue.main.async { self?.changed(removed: gone) } }
        keyring.onArrivals = { [weak self] added, via in DispatchQueue.main.async { self?.arrived(added, via: via) } }
        sync.kick()
        linkLog("keyring: \(keyring.list.live.count) devices (version \(keyring.list.version)); this Mac's key \(keyring.fingerprint.prefix(8))")
    }

    /// Phones this Mac can serve: code pairings and phones of the keyring.
    var phoneIds: [String] {
        Array(Set(link.store.pairs.keys).union(keyring.list.live.filter { $0.kind == "phone" }.map(\.id))).sorted()
    }
    var hasPhone: Bool { !phoneIds.isEmpty }

    // MARK: list changes

    private func changed(removed: [String]) {
        link.server.refreshServiceName()      // SECURITY fix 4: the last old phone gone → the generic Bonjour name
        if let s = link.session, removed.contains(s.peerId) {
            linkLog("keyring: closing the link to \(s.peerName): removed from your Ferry devices")
            s.close("removed from your Ferry devices")
        }
        if let s = link.session, !s.isClosed { s.send(["t": "keyring", "list": keyring.list.text]) }
        sync.kick()
        link.refreshMacBeacon(allowPrompt: false)
        link.rebuildMenu()
    }

    /// Review, "Lock down the device list": a device that came in another device's list (not confirmed on this Mac)
    /// is shown, so nothing joins silently. The person removes it from Your Ferry Devices if they don't know it.
    private func arrived(_ added: [KeyringMember], via: String?) {
        let from = via.flatMap { keyring.list.member(id: $0)?.name } ?? "another of your devices"
        for m in added {
            let what = m.kind == "mac" ? "Mac" : "phone"
            link.post(id: "arrived:" + m.fingerprint, title: "\(m.name) was added to your Ferry devices",
                      body: "\(from) added the \(what) “\(m.name)”. If you don't know it, remove it: Ferry menu → More → Your Ferry Devices.")
        }
    }

    /// A phone session opened: it hears the list (an old phone ignores the message; a new one answers with what it has).
    func sessionStarted(_ s: Session) { s.send(["t": "keyring", "list": keyring.list.text]) }

    func message(_ m: [String: Any]) {
        if m["t"] as? String == "keyring_log" {
            for l in m["lines"] as? [String] ?? [] { linkLog(l) }
            return
        }
        guard let t = m["list"] as? String, let l = KeyringList(text: t) else { return linkLog("keyring: unreadable list from the phone") }
        if keyring.merge(l, from: link.session?.peerId) { linkLog("keyring: updated from \(link.phoneName) (version \(keyring.list.version))") }
        // The phone lacks something we have: tell it (both sides then hold the same list and stop).
        if keyring.list.text != t { link.session?.send(["t": "keyring", "list": keyring.list.text]) }
    }

    // MARK: someone asks to join

    /// The asking device went away, or 2 minutes passed: take the question down.
    private func cancelled(_ id: String) {
        guard pending.removeValue(forKey: id) != nil else { return }
        link.center.removeDeliveredNotifications(withIdentifiers: [id])
        linkLog("keyring: the join request ended without an answer")
    }

    private func ask(_ r: JoinRequest, _ id: String) {
        pending[id] = r
        let c = UNMutableNotificationContent()
        c.title = "Add \(r.name) to your Ferry devices?"
        c.body = "Click Add only if \(r.name) shows \(spaced(r.sas)). It will connect to this Mac and your other Ferry devices."
        c.categoryIdentifier = "JOIN"
        c.userInfo = ["join": id]
        c.sound = .default
        link.center.getNotificationSettings { [weak self] st in DispatchQueue.main.async {
            guard let self else { return }
            if st.authorizationStatus == .authorized || st.authorizationStatus == .provisional {
                self.link.center.add(UNNotificationRequest(identifier: id, content: c, trigger: nil))
            } else {
                self.confirm(id)          // notifications are off for Ferry: ask in a window instead (the person just asked to join)
            }
        } }
        linkLog("keyring: asking the person to add \(r.kind) \(r.name) (number \(r.sas))")
    }

    /// The notification's buttons; clicking the banner itself opens the question in a window.
    func answer(_ id: String, action: String) {
        switch action {
        case "ADD": decide(id, true)
        case "DONT", UNNotificationDismissActionIdentifier: decide(id, false)
        default: confirm(id)
        }
    }

    private func confirm(_ id: String) {
        guard let r = pending[id] else { return }
        RunLoop.main.perform(inModes: [.common]) { [self] in
            let a = NSAlert()
            a.messageText = "Add \(r.name) to your Ferry devices?"
            a.informativeText = "Click Add only if \(r.name) shows \(spaced(r.sas)). It will connect to this Mac and your other Ferry devices."
            a.addButton(withTitle: "Add"); a.addButton(withTitle: "Don't Add")
            NSApp.activate(ignoringOtherApps: true)
            decide(id, a.runModal() == .alertFirstButtonReturn)
        }
    }

    private func decide(_ id: String, _ add: Bool) {
        guard let r = pending.removeValue(forKey: id) else { return }
        link.center.removeDeliveredNotifications(withIdentifiers: [id])
        r.decide(add)
        if add { link.post(id: "joined", title: "Added \(r.name)", body: "It connects to this Mac and your other Ferry devices from now on.") }
    }

    private func spaced(_ sas: String) -> String { "\(sas.prefix(3)) \(sas.suffix(3))" }

    // MARK: menu

    func menuItem() -> NSMenuItem {
        let top = NSMenuItem(title: "Your Ferry Devices", action: nil, keyEquivalent: "")
        let m = NSMenu()
        m.addItem(NSMenuItem(title: "These trust each other. Remove one to lock it out everywhere.", action: nil, keyEquivalent: ""))
        let l = keyring.list
        for d in l.live {
            let me = d.id == keyring.selfId
            let i = NSMenuItem(title: "\(d.name) (\(me ? "this Mac" : d.kind == "mac" ? "Mac" : "phone or tablet"))",
                               action: me ? nil : #selector(removeDevice(_:)), keyEquivalent: "")
            i.target = self; i.representedObject = d.id; i.toolTip = me ? nil : "Remove \(d.name) from your Ferry devices…"
            m.addItem(i)
        }
        for (id, p) in link.store.pairs.sorted(by: { $0.key < $1.key }) where l.member(id: id) == nil {
            let i = NSMenuItem(title: "\(p["name"] ?? "Phone") (paired with a code)", action: #selector(removeDevice(_:)), keyEquivalent: "")
            i.target = self; i.representedObject = id; m.addItem(i)
        }
        m.addItem(.separator())
        let j = NSMenuItem(title: "Join Another Mac's Devices…", action: #selector(joinAnotherMac), keyEquivalent: ""); j.target = self
        j.toolTip = "Adds this Mac to the devices of another Mac running Ferry on this Wi-Fi. You confirm on that Mac."
        m.addItem(j)
        top.submenu = m
        return top
    }

    @objc func removeDevice(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        let name = keyring.list.member(id: id)?.name ?? link.store.pairs[id]?["name"] ?? "this device"
        let a = NSAlert()
        a.messageText = "Remove \(name) from your Ferry devices?"
        a.informativeText = "It stops connecting to this Mac and to your other Ferry devices within a minute. To use it again, pair or join it again."
        a.addButton(withTitle: "Remove"); a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return }
        remove(id)
    }

    @discardableResult
    func remove(_ id: String) -> Bool {
        let ok = keyring.remove(id: id)
        linkLog("keyring: remove \(id): \(ok ? "removed; every device drops it once it hears the new list" : "not found")")
        return ok
    }

    @objc func joinAnotherMac() { join(ask: true) }

    /// Looks for other Ferry Macs on this network (3 s), then joins the one picked; that Mac's person confirms.
    /// ask false (test hook): joins the first one found, no windows.
    func join(ask: Bool, retry: Bool = true) {
        if keyring.selfRemoved { keyring.renew() }          // this Mac was removed before: join with a new key
        sync.browsingForJoin = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in
            sync.strangers { found in DispatchQueue.main.async { [self] in
                guard !found.isEmpty else {
                    sync.browsingForJoin = false
                    linkLog("keyring: join: no other Ferry Mac found on this network")
                    if ask { alert("No other Ferry Mac found", "Open Ferry on the other Mac, on the same Wi-Fi as this one, and try again.") }
                    return
                }
                var pick = found[0]
                if ask {
                    let a = NSAlert()
                    a.messageText = "Join another Mac's Ferry devices"
                    a.informativeText = "This Mac will connect to that Mac's phones and other devices. You confirm on that Mac."
                    for f in found.prefix(3) { a.addButton(withTitle: f.name) }
                    a.addButton(withTitle: "Cancel")
                    NSApp.activate(ignoringOtherApps: true)
                    let i = a.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
                    guard i >= 0, i < min(found.count, 3) else { sync.browsingForJoin = false; return }
                    pick = found[i]
                }
                linkLog("keyring: asking \(pick.name) to add this Mac")
                var waiting: NSAlert?
                var cancelled = false
                var client: KeyringClient?
                client = sync.join(pick.endpoint, onNumber: { sas, name in DispatchQueue.main.async { [self] in
                    linkLog("keyring: join: \(name) shows \(sas)")
                    guard ask else { return }
                    let a = NSAlert(); waiting = a
                    a.messageText = "Confirm on \(name)"
                    a.informativeText = "Click Add on \(name) if it shows \(spaced(sas))."
                    a.addButton(withTitle: "Cancel")
                    NSApp.activate(ignoringOtherApps: true)
                    if a.runModal() == .alertFirstButtonReturn, waiting === a {
                        waiting = nil; cancelled = true; client?.close(); linkLog("keyring: join cancelled here")
                    }
                } }) { o in DispatchQueue.main.async { [self] in
                    sync.browsingForJoin = false
                    if waiting != nil { waiting = nil; NSApp.abortModal() }
                    switch o {
                    case .ok:
                        linkLog("keyring: this Mac joined \(pick.name)'s devices (\(keyring.list.live.count) devices)")
                        link.post(id: "joined", title: "This Mac joined \(pick.name)'s devices", body: "Phones of those devices connect here too from now on.")
                    case .failed(let why) where why == Session.newKeyNeeded && retry:
                        keyring.renew(); join(ask: ask, retry: false); return
                    case .failed(let why):
                        linkLog("keyring: join failed: \(why)")
                        if ask && !cancelled { link.post(id: "joined", title: "This Mac didn't join \(pick.name)'s devices", body: "\(why). Try again with both Macs awake and on the same Wi-Fi.") }
                    }
                    sync.kick(); link.rebuildMenu()
                } }
            } }
        }
    }

    private func alert(_ title: String, _ text: String) {
        let a = NSAlert(); a.messageText = title; a.informativeText = text
        NSApp.activate(ignoringOtherApps: true); a.runModal()
    }

    // MARK: test hooks (linkTestHook only)

    /// keyring · keyring:remove:<id> · keyring:approve · keyring:deny · keyring:join · keyring:sync
    func hook(_ c: String) {
        let arg = c.dropFirst("keyring".count)
        switch arg {
        case "":
            keyring.describe().forEach { linkLog($0) }
            sync.describe { lines in lines.forEach { linkLog($0) } }
            if let s = link.session { s.send(["t": "keyring_log"]) }       // the phone logs its own list here too
        case _ where arg.hasPrefix(":remove:"): remove(String(arg.dropFirst(":remove:".count)))
        case ":approve", ":deny":
            guard let id = pending.keys.sorted().last else { return linkLog("keyring: no join request waiting") }
            linkLog("keyring: test \(arg == ":approve" ? "approves" : "declines") \(pending[id]?.name ?? "?")")
            decide(id, arg == ":approve")
        case ":join": join(ask: false)
        case ":sync": sync.kick(); linkLog("keyring: comparing lists with the other Macs now")
        default: linkLog("keyring: unknown hook \(c)")
        }
    }
}
