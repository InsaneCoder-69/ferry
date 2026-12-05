import SwiftUI
import IOUSBHost
import UniformTypeIdentifiers

// ---- MTP/PTP container codec (representative of the real core) ----
enum ContainerType: UInt16 { case command = 1, data = 2, response = 3, event = 4 }
struct Container {
    var type: ContainerType; var code: UInt16; var txid: UInt32; var params: [UInt32]; var payload: Data
    func encode() -> Data {
        var d = Data(capacity: 12 + params.count * 4 + payload.count)
        func put32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func put16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        put32(UInt32(12 + params.count * 4 + payload.count)); put16(type.rawValue); put16(code); put32(txid)
        params.forEach(put32); d.append(payload); return d
    }
    static func decode(_ d: Data) -> Container? {
        guard d.count >= 12 else { return nil }
        func u32(_ o: Int) -> UInt32 { d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt32.self) }.littleEndian }
        func u16(_ o: Int) -> UInt16 { d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt16.self) }.littleEndian }
        guard let t = ContainerType(rawValue: u16(4)) else { return nil }
        let len = Int(u32(0)); var ps: [UInt32] = []
        if t != .data { var o = 12; while o + 4 <= min(len, d.count) { ps.append(u32(o)); o += 4 } }
        return Container(type: t, code: u16(6), txid: u32(8), params: ps, payload: t == .data ? d.subdata(in: 12..<min(len, d.count)) : Data())
    }
}
func ptpString(_ d: Data, _ off: inout Int) -> String {
    let n = Int(d[off]); off += 1; var u: [UInt16] = []
    for _ in 0..<n { u.append(UInt16(d[off]) | UInt16(d[off+1]) << 8); off += 2 }
    return String(decoding: u.dropLast(), as: UTF16.self)
}

actor Session {
    var iface: IOUSBHostInterface?
    var txid: UInt32 = 0
    func open(service: io_service_t) throws {
        iface = try IOUSBHostInterface(__ioService: service, options: [.deviceSeize], queue: nil, interestHandler: nil)
    }
    func send(_ code: UInt16, _ params: [UInt32]) throws -> Data {
        txid += 1
        let c = Container(type: .command, code: code, txid: txid, params: params, payload: Data())
        let buf = NSMutableData(data: c.encode())
        guard let iface else { return Data() }
        let out = try iface.copyPipe(withAddress: 0x01)
        var n = 0
        try out.__sendIORequest(with: buf, bytesTransferred: &n, completionTimeout: 5)
        return buf as Data
    }
}

// ---- UI representative of the real app ----
struct Item: Identifiable, Hashable { let id: UInt32; let name: String; let size: UInt64; let modified: Date; let isFolder: Bool }
@MainActor final class Model: ObservableObject {
    @Published var items: [Item] = (0..<2000).map { Item(id: UInt32($0), name: "IMG_\($0).jpg", size: UInt64($0) * 1_234_567, modified: .now, isFolder: $0 % 10 == 0) }
    @Published var path: [String] = ["Internal storage", "DCIM", "Camera"]
    @Published var progress: Double = 0.42
    @Published var selection = Set<Item.ID>()
    @Published var sort = [KeyPathComparator(\Item.name)]
}
struct ContentView: View {
    @StateObject var m = Model()
    var body: some View {
        NavigationSplitView {
            List { Section("Pixel 9") { Label("Internal storage", systemImage: "internaldrive"); Label("SD card", systemImage: "sdcard") } }
        } detail: {
            VStack(spacing: 0) {
                HStack { ForEach(m.path, id: \.self) { Text($0); Image(systemName: "chevron.right").font(.caption) } ; Spacer() }.padding(8)
                Table(m.items, selection: $m.selection, sortOrder: $m.sort) {
                    TableColumn("Name", value: \.name) { i in Label(i.name, systemImage: i.isFolder ? "folder" : "doc") }
                    TableColumn("Size") { i in Text(ByteCountFormatter.string(fromByteCount: Int64(i.size), countStyle: .file)) }
                    TableColumn("Modified") { i in Text(i.modified, style: .date) }
                }
                .onDrop(of: [.fileURL], isTargeted: nil) { _ in true }
                .contextMenu(forSelectionType: Item.ID.self) { _ in Button("Copy to Mac…") {}; Button("Rename") {}; Button("Delete", role: .destructive) {} }
                ProgressView(value: m.progress).padding(8)
            }
            .toolbar { Button { } label: { Image(systemName: "folder.badge.plus") } }
        }
    }
}
@main struct ProbeApp: App { var body: some Scene { WindowGroup { ContentView() } } }
