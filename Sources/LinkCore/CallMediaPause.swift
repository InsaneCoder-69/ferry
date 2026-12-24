import Foundation

/// Pure state machine for auto-pausing Mac media when a phone call rings or connects.
/// Safety rule: only resumes playback if Ferry itself initiated the pause, so unrelated audio or manually paused
/// media is never accidentally toggled.
public struct CallMediaPause: Sendable {
    public enum CallState: String, Equatable, Sendable {
        case idle
        case ringing
        case offhook
    }

    public enum Action: Equatable, Sendable {
        case none
        case pauseMacMedia
        case resumeMacMedia
    }

    public private(set) var enabled: Bool
    public private(set) var pausedByFerry: Bool = false
    public private(set) var lastState: CallState = .idle

    public init(enabled: Bool = true) {
        self.enabled = enabled
    }

    public mutating func setEnabled(_ on: Bool) {
        enabled = on
        if !on { pausedByFerry = false }
    }

    public mutating func onCallState(_ state: CallState, macMediaPlaying: Bool) -> Action {
        let prev = lastState
        lastState = state
        guard enabled else { return .none }
        switch state {
        case .ringing, .offhook:
            if prev == .idle && macMediaPlaying && !pausedByFerry {
                pausedByFerry = true
                return .pauseMacMedia
            }
            return .none
        case .idle:
            if pausedByFerry {
                pausedByFerry = false
                return .resumeMacMedia
            }
            return .none
        }
    }

    public mutating func reset() {
        pausedByFerry = false
        lastState = .idle
    }
}
