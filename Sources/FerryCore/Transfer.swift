import Foundation
import MTPKit

/// A folder on the phone: a storage plus a folder handle (`MTPSession.root` for the top of the storage).
public struct FolderRef: Hashable {
    public let storage: UInt32
    public let handle: UInt32
    public init(storage: UInt32, handle: UInt32) { self.storage = storage; self.handle = handle }
    /// The folder an object lives in.
    public static func containing(_ obj: MTPObject) -> FolderRef {
        FolderRef(storage: obj.storageID, handle: obj.parent == 0 ? MTPSession.root : obj.parent)
    }
}

/// One file or folder being copied. Progress fields are written by the MTP worker and read by the UI.
public final class Transfer {
    public enum Direction { case toPhone, toMac }
    public enum Status: Equatable { case waiting, running, done, failed(String), cancelled, skipped }

    public let id: Int
    public let direction: Direction
    public let name: String
    public let isFolder: Bool
    /// Upload: the Mac file. Download: where it goes.
    public let local: URL
    let destination: FolderRef?     // upload target folder
    let object: MTPObject?          // download source
    let parent: Transfer?
    /// False for drag-out file promises: Finder already chose a free name.
    let askOnConflict: Bool
    var completion: ((Transfer) -> Void)?

    private let lock = NSLock()
    private var _status = Status.waiting
    private var _done: UInt64 = 0
    private var _size: UInt64
    private var _cancel = false
    private var _started: Date?
    private var _finished: Date?

    init(id: Int, direction: Direction, name: String, isFolder: Bool, local: URL, destination: FolderRef?, object: MTPObject?,
         size: UInt64, parent: Transfer?, askOnConflict: Bool = true) {
        self.id = id; self.direction = direction; self.name = name; self.isFolder = isFolder; self.local = local
        self.destination = destination; self.object = object; self._size = size; self.parent = parent; self.askOnConflict = askOnConflict
    }

    private func locked<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }
    public var status: Status { locked { _status } }
    public var bytesDone: UInt64 { locked { _done } }
    public var size: UInt64 { locked { _size } }
    public var started: Date? { locked { _started } }
    public var finished: Date? { locked { _finished } }
    public var isFinished: Bool { switch status { case .waiting, .running: return false; default: return true } }

    /// Asks the transfer to stop. A running copy stops at the next segment boundary (under a second on USB 2.0).
    public func cancel() { locked { _cancel = true } }
    var isCancelRequested: Bool { locked { _cancel } || (parent?.isCancelRequested ?? false) }

    func setProgress(_ done: UInt64, _ total: UInt64) { locked { _done = done; _size = total } }
    func markRunning() { locked { _status = .running; _started = Date() } }
    func finish(_ s: Status) {
        locked {
            _status = s; _finished = Date()
            if s == .done && !isFolder { _done = _size }
        }
    }
}

/// What the user chose when a name already exists at the destination.
public enum ConflictChoice { case replace, skip }

public struct ConflictQuestion {
    public let name: String
    public let toPhone: Bool
    public let isFolder: Bool
}

/// The transfer panel's numbers, computed from the current batch.
public struct TransferSummary {
    public var active = false
    public var current: Transfer?
    public var filesDone = 0
    public var filesTotal = 0
    public var bytesDone: UInt64 = 0
    public var bytesTotal: UInt64 = 0
    public var failed: [Transfer] = []
    public var cancelled = 0
    public var skipped = 0
    public var elapsed: TimeInterval = 0
    public var bytesPerSecond: Double { elapsed > 0.5 ? Double(bytesDone) / elapsed : 0 }
    public var secondsLeft: Double? {
        let r = bytesPerSecond
        return r > 0 && bytesTotal > bytesDone ? Double(bytesTotal - bytesDone) / r : nil
    }
}
