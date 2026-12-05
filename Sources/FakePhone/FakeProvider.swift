import Foundation
import MTPKit
import FerryCore

/// Serves one simulated phone to a PhoneController, as USBPhoneProvider serves real ones.
public final class FakeProvider: PhoneProvider {
    public let phone: FakePhone
    public var name = "Pixel Fake"
    /// Set to simulate macOS holding the phone (e.g. "ptpcamerad").
    public var busyOwner: String?
    public var pluggedIn = true
    private var changed: (() -> Void)?

    public init(_ phone: FakePhone) { self.phone = phone }
    public func startWatching(_ changed: @escaping () -> Void) { self.changed = changed }
    /// Simulates a hot-plug notification.
    public func notify() { DispatchQueue.main.async { self.changed?() } }

    public func phones() -> [PhoneDescriptor] {
        guard pluggedIn else { return [] }
        return [PhoneDescriptor(id: 1, name: name, owner: busyOwner, open: { [self] in
            if let o = busyOwner { throw MTPError.deviceBusy(owner: o) }
            if phone.unplugged { phone.reenumerate() }
            return phone
        }, isPresent: { [self] in pluggedIn })]
    }

    /// Adds sample objects. Returns the handle.
    @discardableResult
    public func add(_ name: String, folder: Bool = false, parent: UInt32 = 0, size: Int = 0, modified: String = "20261204T183000") -> UInt32 {
        let h = phone.nextHandle
        phone.nextHandle += 1
        phone.objects[h] = FakePhone.Obj(storage: phone.storageID, parent: parent, name: name, folder: folder,
                                         data: Data(count: size), modified: modified)
        return h
    }
}
