// SECURITY.md fix 8: who ferry-netd serves. Pure, so it can be checked without root or a signed build
// (compiled with a small driver; see the 12-12 report).

/// How this helper is signed: with Ferry's self-signed certificate (scripts/bundle.sh with "Ferry Self-Signed"),
/// or ad hoc (`codesign --sign -`), which proves nothing about who built it.
enum HelperSigning: Equatable { case certificate, adHoc }

enum PeerDecision: Equatable {
    case allow
    case refuse(String)      // the log line's reason
}

/// The admin-only switch for developer builds (root reads /Library/Preferences, which only an admin can write).
let allowAdHocKey = "AllowAdHocPeers"
let allowAdHocHow = "sudo defaults write /Library/Preferences/dev.ferrylink.netd \(allowAdHocKey) -bool true"

/// - signing: this helper's own signature.
/// - matchesRequirement: the peer passed SecCodeCheckValidity against the requirement (Ferry's identifier, and with a
///   certificate also the same leaf certificate as this helper).
/// - peerPath: the peer's app bundle path; allowAdHoc: the developer switch above.
func peerDecision(signing: HelperSigning, matchesRequirement: Bool, peerPath: String?, allowAdHoc: Bool) -> PeerDecision {
    switch signing {
    case .certificate:
        return matchesRequirement ? .allow
            : .refuse("not the Ferry app signed with this helper's certificate (an ad-hoc or other build)")
    case .adHoc:
        guard allowAdHoc else {
            return .refuse("this helper is ad-hoc signed, so no app can be verified; install a build signed with Ferry's certificate (developer builds: \(allowAdHocHow))")
        }
        guard matchesRequirement else { return .refuse("not the Ferry app (identifier)") }
        return peerPath == "/Applications/Ferry.app" ? .allow : .refuse("ad-hoc Ferry outside /Applications/Ferry.app")
    }
}
