// Bench: the Mac's end of the Bluetooth side channel's wire format (LinkCore's BleWire, BleSession, BleReassembler,
// unchanged), driven over stdin/stdout by bench/gatt.py, which plays the GATT link between it and the phone's Java code.
//   in:  "P <hex>"   one GATT value from the phone (a write on 7A1F0003)
//        "SEND <json>" seal and send a message to the phone (as notifications on 7A1F0004)
//        "IDS <slot>" print the service, write, notify and want UUIDs for this slot
//   out: "P <hex>", "GOT <json>", "REFUSED <why>", "SEALREFUSED", "IDS ..."
import Foundation
import LinkCore

setvbuf(stdout, nil, _IOLBF, 0)
func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
func unhex(_ s: Substring) -> Data { var d = Data(); var i = s.startIndex
    while i < s.endIndex { let j = s.index(i, offsetBy: 2); d.append(UInt8(s[i..<j], radix: 16)!); i = j }; return d }
let env = ProcessInfo.processInfo.environment
let lt = unhex(Substring(env["BLE_LT"]!)), size = Int(env["BLE_MTU"]!)! - 3
var mySalt = Data((0..<BleWire.saltBytes).map { _ in UInt8.random(in: 0...255) })
var session: BleSession?
var re = BleReassembler()
while let line = readLine() {
    if line.hasPrefix("IDS ") {
        let slot = Int64(line.dropFirst(4))!
        let u = BleWire.uuids(secret: lt, slot: slot)
        print("IDS \(hex(u.service)) \(hex(u.write)) \(hex(u.notify)) \(hex(BleWire.wantToken(secret: lt, slot: slot)))")
    } else if line.hasPrefix("P ") {
        let p = unhex(line.dropFirst(2))
        if session == nil {
            guard let ps = BleWire.parseHello(p) else { print("REFUSED not a hello"); continue }
            session = BleSession(lt: lt, phoneSalt: ps, macSalt: mySalt, isMac: true)
            print("P \(hex(BleWire.hello(salt: mySalt)))")
            continue
        }
        switch re.feed(p) {
        case .none: break
        case .refused(let why): print("REFUSED \(why)")
        case .message(let m):
            do { let j = try session!.open(m); print("GOT " + String(decoding: j, as: UTF8.self)) }
            catch { print("REFUSED \(error)") }
        }
    } else if line.hasPrefix("SEND ") {
        guard session != nil, let sealed = session!.seal(Data(line.dropFirst(5).utf8)) else { print("SEALREFUSED"); continue }
        for p in BleWire.packets(sealed, size: size) { print("P \(hex(p))") }
    }
}
