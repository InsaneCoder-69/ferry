import Foundation

/// Multi-device simultaneous hub registry. Lets the Mac keep a paired phone AND a paired tablet connected
/// concurrently with split roles (e.g. phone handles calls/SMS/notifications, tablet handles Sidecar/files/clipboard)
/// without kicking the second paired keyring device off with `bye/busy`.
/// Fully backward-compatible with a single phone.
public enum DeviceRoles {
    public enum FormFactor: String, Equatable, Sendable {
        case phone
        case tablet
        case unknown
    }

    public struct Role: OptionSet, Equatable, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }

        public static let comms     = Role(rawValue: 1 << 0)   // calls, SMS, notifications, OTP
        public static let display   = Role(rawValue: 1 << 1)   // Sidecar / extended display
        public static let files     = Role(rawValue: 1 << 2)   // file transfer, FsClient, folder sync
        public static let clipboard = Role(rawValue: 1 << 3)   // clipboard sync
        public static let auto      = Role(rawValue: 0)

        public static let allPhone: Role = [.comms, .files, .clipboard]
        public static let allTablet: Role = [.display, .files, .clipboard]
    }

    public struct Peer: Equatable, Sendable {
        public let id: String
        public var name: String
        public var formFactor: FormFactor
        public var transportKind: String
        public var role: Role
        public var connectedAt: TimeInterval

        public init(id: String, name: String, formFactor: FormFactor = .phone,
                    transportKind: String = "wifi", role: Role = .auto, connectedAt: TimeInterval = 0) {
            self.id = id
            self.name = name
            self.formFactor = formFactor
            self.transportKind = transportKind
            self.role = role == .auto ? (formFactor == .tablet ? .allTablet : .allPhone) : role
            self.connectedAt = connectedAt
        }
    }

    public struct Registry: Sendable {
        public static let maxConcurrentPeers = 4
        private var peers: [String: Peer] = [:]
        private var preferredCommsId: String?
        private var preferredDisplayId: String?

        public init() {}

        public var count: Int { peers.count }
        public var all: [Peer] { peers.values.sorted { $0.connectedAt < $1.connectedAt } }

        /// Registers or updates a connected paired device. Never kicks a different paired device unless over
        /// `maxConcurrentPeers`, keeping single-phone setups identical to before.
        @discardableResult
        public mutating func connect(_ peer: Peer) -> Bool {
            if peers[peer.id] == nil && peers.count >= Self.maxConcurrentPeers {
                return false
            }
            peers[peer.id] = peer
            if peer.role.contains(.comms) && preferredCommsId == nil {
                preferredCommsId = peer.id
            }
            if peer.role.contains(.display) && (peer.formFactor == .tablet || preferredDisplayId == nil) {
                preferredDisplayId = peer.id
            }
            return true
        }

        public mutating func disconnect(id: String) {
            peers.removeValue(forKey: id)
            if preferredCommsId == id {
                preferredCommsId = peers.values.first(where: { $0.role.contains(.comms) })?.id
            }
            if preferredDisplayId == id {
                preferredDisplayId = peers.values.first(where: { $0.role.contains(.display) && $0.formFactor == .tablet })?.id
                    ?? peers.values.first(where: { $0.role.contains(.display) })?.id
            }
        }

        public func peer(id: String) -> Peer? { peers[id] }

        /// Decides whether an incoming connection from `incomingId` should replace an existing session (`true` only
        /// for the same device reconnecting) or run concurrently (`false` for another paired device).
        public func shouldReplaceExisting(incomingId: String) -> Bool {
            peers[incomingId] != nil
        }

        public mutating func assignRole(id: String, role: Role) {
            guard var p = peers[id] else { return }
            p.role = role
            peers[id] = p
            if role.contains(.comms) { preferredCommsId = id }
            if role.contains(.display) { preferredDisplayId = id }
        }

        public var primaryComms: Peer? {
            if let id = preferredCommsId, let p = peers[id] { return p }
            return peers.values.first(where: { $0.role.contains(.comms) }) ?? all.first
        }

        public var primaryDisplay: Peer? {
            if let id = preferredDisplayId, let p = peers[id] { return p }
            return peers.values.first(where: { $0.role.contains(.display) && $0.formFactor == .tablet })
                ?? peers.values.first(where: { $0.role.contains(.display) })
        }

        public mutating func clear() {
            peers.removeAll(keepingCapacity: false)
            preferredCommsId = nil
            preferredDisplayId = nil
        }
    }
}
