import CryptoKit
import Foundation

/// Pure state machine for autonomous Mac -> phone clipboard delivery and retry.
/// Tracks sequence numbers so stale `clip_ok` receipts cannot clear newer copies,
/// keeps pending text and pending files mutually exclusive so older offline copies
/// never overwrite newer ones on reconnect, and retries unconfirmed copies across
/// link drops or handovers (Wi-Fi <-> USB <-> relay <-> direct) up to 30 minutes.
public struct ClipSync {
    /// Text up to 256 KB UTF-8 goes inline as JSON `{"t":"clip","text":...,"seq":...}`;
    /// larger text (up to 20 MB) goes as a `clip:true, clipText:true` file transfer so
    /// Android never hits Binder's ~1 MB transaction limit and nothing is silently dropped.
    public static let inlineTextLimitBytes = 256 * 1024
    public static let maxTextFileBytes = 20 << 20
    public static let staleWindow: TimeInterval = 30 * 60

    public struct PendingFile: Equatable {
        public let url: URL
        public let name: String
        public let isText: Bool
        public let digest: Data?
        public init(url: URL, name: String, isText: Bool = false, digest: Data? = nil) {
            self.url = url; self.name = name; self.isText = isText; self.digest = digest
        }
    }

    public struct OutgoingText: Equatable {
        public let seq: Int
        public let text: String
    }

    public struct ReconnectAction: Equatable {
        public let text: OutgoingText?
        public let file: PendingFile?
    }

    public private(set) var waitingText: String?
    public private(set) var waitingFile: PendingFile?
    public private(set) var unconfirmed: (seq: Int, text: String, at: Date)?
    public private(set) var lastSentDigest: Data?
    private var nextSeq = 1

    public init() {}

    public static func digest(_ text: String) -> Data {
        Data(SHA256.hash(data: Data(text.utf8)))
    }

    public static func digest(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    /// True if `text` should be sent as an inline JSON clip message; false if it needs a `clipText` file transfer.
    public static func shouldInlineText(_ text: String) -> Bool {
        text.utf8.count <= inlineTextLimitBytes
    }

    /// Returns true if this text differs from the last text sent or received.
    public func isNewText(_ text: String) -> Bool {
        Self.digest(text) != lastSentDigest
    }

    /// Records text sent outside the main state machine (e.g. transient OTP or legacy path) to prevent bounce-back.
    public mutating func markSeenText(_ text: String) {
        lastSentDigest = Self.digest(text)
    }

    /// Records non-text clipboard payload digest (image/file key) to prevent duplicate sends.
    public mutating func markSeenDigest(_ digest: Data) {
        lastSentDigest = digest
    }

    /// Handles a new local text copy on the Mac. Returns the outgoing message when connected, or nil when queued offline.
    public mutating func localText(_ text: String, connected: Bool, now: Date = Date(), force: Bool = false) -> OutgoingText? {
        let d = Self.digest(text)
        if !force && d == lastSentDigest { return nil }
        waitingFile = nil
        if !connected {
            waitingText = text
            unconfirmed = nil
            lastSentDigest = d
            return nil
        }
        let seq = allocSeq()
        waitingText = nil
        unconfirmed = (seq, text, now)
        lastSentDigest = d
        return OutgoingText(seq: seq, text: text)
    }

    /// Handles a new local file, image, or oversized-text file copy on the Mac.
    /// Returns true if the caller should send it immediately; false if queued for reconnect.
    public mutating func localFile(_ file: PendingFile, connected: Bool, force: Bool = false) -> Bool {
        if !force, let d = file.digest, d == lastSentDigest { return false }
        waitingText = nil
        unconfirmed = nil
        if let d = file.digest { lastSentDigest = d }
        if !connected {
            waitingFile = file
            return false
        }
        waitingFile = nil
        return true
    }

    /// Called when a clipboard text, image, or file arrives from the phone: the phone's copy is newer,
    /// so any stale pending Mac copy must not overwrite it on the next reconnect.
    public mutating func receivedRemoteText(_ text: String) {
        waitingText = nil
        waitingFile = nil
        unconfirmed = nil
        lastSentDigest = Self.digest(text)
    }

    public mutating func receivedRemoteFile(digest: Data?) {
        waitingText = nil
        waitingFile = nil
        unconfirmed = nil
        lastSentDigest = digest
    }

    /// Processes a `clip_ok` receipt from the phone. Returns true if it matched the pending copy.
    /// `clipFile` receipts are ignored so file confirmations never clear pending text.
    @discardableResult
    public mutating func confirm(seq: Int?, utf16Length: Int?, clipFile: Bool = false, fromBle: Bool = false) -> Bool {
        if clipFile { return false }
        var matched = false
        if let u = unconfirmed {
            let match: Bool
            if let seq { match = (seq == u.seq) }
            else if let utf16Length { match = ((u.text as NSString).length == utf16Length) }
            else { match = true }
            if match {
                unconfirmed = nil
                matched = true
            }
        }
        if fromBle, let wt = waitingText {
            let match: Bool
            if let utf16Length { match = ((wt as NSString).length == utf16Length) }
            else { match = true }
            if match {
                waitingText = nil
                matched = true
            }
        }
        return matched
    }

    /// Called when the active link closes. If a copy sent on it was never confirmed (and isn't older than 30 min),
    /// queues it for the next link and returns its text so the caller can also try Bluetooth.
    public mutating func linkClosed(now: Date = Date()) -> String? {
        defer { unconfirmed = nil }
        guard let u = unconfirmed, now.timeIntervalSince(u.at) < Self.staleWindow, waitingText == nil, waitingFile == nil else {
            return nil
        }
        waitingText = u.text
        return u.text
    }

    /// Called when a new link attaches (including USB <-> Wi-Fi <-> relay handovers).
    /// Returns the single newest pending clipboard item to send, if it still matches the Mac clipboard.
    public mutating func linkOpened(currentText: String?, now: Date = Date()) -> ReconnectAction {
        if let f = waitingFile {
            waitingFile = nil
            waitingText = nil
            unconfirmed = nil
            return ReconnectAction(text: nil, file: f)
        }
        if waitingText == nil, let u = unconfirmed, now.timeIntervalSince(u.at) < Self.staleWindow {
            waitingText = u.text
            unconfirmed = nil
        } else if let u = unconfirmed, now.timeIntervalSince(u.at) >= Self.staleWindow {
            unconfirmed = nil
        }
        guard let t = waitingText else {
            return ReconnectAction(text: nil, file: nil)
        }
        waitingText = nil
        guard currentText == t else {
            return ReconnectAction(text: nil, file: nil)
        }
        let seq = allocSeq()
        unconfirmed = (seq, t, now)
        lastSentDigest = Self.digest(t)
        return ReconnectAction(text: OutgoingText(seq: seq, text: t), file: nil)
    }

    private mutating func allocSeq() -> Int {
        let s = nextSeq
        nextSeq += 1
        return s
    }
}
