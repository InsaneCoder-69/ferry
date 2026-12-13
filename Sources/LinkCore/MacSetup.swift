import Foundation

/// P5.1 (12-13): the Mac's setup in one ordered list, the twin of the phone's "Needs you: N of M done" list. Each step
/// says what it is for, has one button that does it or opens the exact Settings page, and is ticked when done. Before,
/// the Mac's permissions were asked in five places (launch, Universal Control, the phone's Bluetooth request, the menu,
/// a failed hotspot join) and nothing showed what was left.
public enum MacSetup {
    public enum Ask: Equatable { case notAsked, allowed, denied }

    public struct State: Equatable {
        public var paired: Bool
        public var notifications: Ask
        public var openAtLogin: Bool
        public var bluetooth: Ask
        public var accessibility: Bool
        public init(paired: Bool, notifications: Ask, openAtLogin: Bool, bluetooth: Ask, accessibility: Bool) {
            self.paired = paired; self.notifications = notifications; self.openAtLogin = openAtLogin
            self.bluetooth = bluetooth; self.accessibility = accessibility
        }
    }

    public enum Id: String { case pair, notifications, login, bluetooth, accessibility }

    public struct Step: Equatable {
        public let id: Id
        public let text: String
        public let done: Bool
        /// Optional steps are listed after the needed ones and don't count toward "N of M".
        public let optional: Bool
        public let button: String
    }

    /// The steps in the order they should be done. Pairing comes first: Bluetooth is only worth asking once there is a
    /// phone to look for, so its button waits for a paired phone.
    public static func steps(_ s: State) -> [Step] {
        var a: [Step] = []
        a.append(Step(id: .pair, text: "Pair your Android phone (scan the code on the phone)", done: s.paired, optional: false,
                      button: "Pair a Phone…"))
        a.append(Step(id: .notifications,
                      text: "Mac notifications for Ferry: calls, texts, codes and files from the phone show up here",
                      done: s.notifications == .allowed, optional: false,
                      button: s.notifications == .notAsked ? "Allow" : "Open Settings"))
        a.append(Step(id: .login, text: "Open Ferry at login, so the phone links again after the Mac restarts",
                      done: s.openAtLogin, optional: false, button: "Turn On"))
        a.append(Step(id: .bluetooth,
                      text: "Bluetooth for Ferry: wake and ring the phone with no Wi-Fi, and lock the Mac when you walk away",
                      done: s.bluetooth == .allowed, optional: false,
                      button: s.bluetooth == .denied ? "Open Settings" : "Allow"))
        a.append(Step(id: .accessibility,
                      text: "Optional: use this Mac's mouse and keyboard on the phone (Accessibility)",
                      done: s.accessibility, optional: true, button: "Allow…"))
        return a
    }

    /// "2 of 4 done", counting the needed steps only; nil once they are all done (the list then hides).
    public static func header(_ s: State) -> String? {
        let need = steps(s).filter { !$0.optional }
        let done = need.filter(\.done).count
        return done == need.count ? nil : "SET UP FERRY: \(done) of \(need.count) done"
    }

    /// A step whose button can't work yet says why instead (Bluetooth before pairing).
    public static func blocked(_ step: Step, _ s: State) -> String? {
        step.id == .bluetooth && !s.paired && !step.done ? "after pairing" : nil
    }
}
