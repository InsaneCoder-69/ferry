import AppKit
final class DS: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let names = (0..<50000).map { "IMG_\($0).jpg" }; let sizes = (0..<50000).map { Int64($0) * 1_234_567 }
    func numberOfRows(in t: NSTableView) -> Int { names.count }
    func tableView(_ t: NSTableView, viewFor c: NSTableColumn?, row: Int) -> NSView? {
        let id = c!.identifier; let v = (t.makeView(withIdentifier: id, owner: nil) as? NSTextField) ?? { let f = NSTextField(labelWithString: ""); f.identifier = id; return f }()
        v.stringValue = id.rawValue == "n" ? names[row] : ByteCountFormatter.string(fromByteCount: sizes[row], countStyle: .file); return v
    }
}
let app = NSApplication.shared; app.setActivationPolicy(.regular)
let w = NSWindow(contentRect: .init(x: 200, y: 200, width: 900, height: 600), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
let t = NSTableView(); let ds = DS()
for (id, title) in [("n", "Name"), ("s", "Size")] { let c = NSTableColumn(identifier: .init(id)); c.title = title; c.width = 400; t.addTableColumn(c) }
t.dataSource = ds; t.delegate = ds; let sv = NSScrollView(); sv.documentView = t; sv.hasVerticalScroller = true
w.contentView = sv; w.makeKeyAndOrderFront(nil); app.activate(ignoringOtherApps: true); app.run()
