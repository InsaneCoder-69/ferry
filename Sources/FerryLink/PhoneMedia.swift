import AppKit
import Foundation
import ImageIO
import MediaPlayer
import LinkCore

/// Media controls, Mac side: what plays on the phone shows in macOS's Now Playing (Control Center, the menu bar's Now
/// Playing, the lock screen), and the media keys, AirPods/headset buttons and Control Center's buttons reach the phone.
/// Ferry only takes Now Playing while the phone has a player; with nothing playing there it lets go, so the Mac's own
/// players keep the media keys. Not compiled or run in this change's sandbox: needs a real Mac (see the test script).
final class PhoneMedia {
    /// Sends a "media" message to the phone (LinkController.sendOrBle).
    var send: (([String: Any]) -> Void)?
    /// True when a media key this Mac just pressed for the phone (MacSideBridge) came back here: it is not sent back.
    var isEcho: (() -> Bool)?
    private(set) var now: NowPlaying.Info?
    private var commandsOn = false
    private var targets: [(MPRemoteCommand, Any)] = []
    private var lastArtTrack: String?
    private var lastArtwork: MPMediaItemArtwork?

    /// The phone's "now_playing" message.
    func update(_ m: [String: Any]) {
        guard let i = NowPlaying.parse(m) else { return }
        now = (i.state == "none" || i.state == "stopped") ? nil : i
        if let n = now {
            let track = "\(n.pkg)\u{0}\(n.title)\u{0}\(n.artist)\u{0}\(n.album)"
            if track != lastArtTrack { lastArtTrack = track; lastArtwork = nil }
            if let b64 = m["art"] as? String, !b64.isEmpty, b64.count <= 40_000, let d = Data(base64Encoded: b64) {
                if let src = CGImageSourceCreateWithData(d as CFData, nil),
                   let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) {
                    let size = CGSize(width: cg.width, height: cg.height)
                    // Build a fresh NSImage per request from the immutable CGImage so background calls are thread-safe.
                    lastArtwork = MPMediaItemArtwork(boundsSize: size) { _ in NSImage(cgImage: cg, size: size) }
                    linkLog("media: artwork received (\(d.count) B, \(cg.width)x\(cg.height))")
                } else if let img = NSImage(data: d) {
                    let size = img.size
                    lastArtwork = MPMediaItemArtwork(boundsSize: size) { _ in NSImage(data: d) ?? img }
                    linkLog("media: artwork received (\(d.count) B)")
                }
            }
        } else {
            lastArtTrack = nil; lastArtwork = nil
        }
        publish()
    }

    /// The link ended: nothing plays from the phone any more.
    func clear() { now = nil; publish() }

    /// From the menu, or a remote command: checked against what the player can do, like the phone does.
    @discardableResult func command(_ cmd: String, pos: Int64 = 0) -> Bool {
        guard let m = NowPlaying.command(cmd, pos: pos, for: now) else { return false }
        send?(m)
        return true
    }

    private func publish() {
        let center = MPNowPlayingInfoCenter.default()
        guard let n = now else {
            center.nowPlayingInfo = nil
            center.playbackState = .stopped
            setCommands(false)
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: NowPlaying.clean(n.title.isEmpty ? n.app : n.title),
            MPMediaItemPropertyArtist: NowPlaying.clean(n.artist),
            MPMediaItemPropertyAlbumTitle: NowPlaying.clean(n.album),
            MPNowPlayingInfoPropertyElapsedPlaybackTime: Double(n.position(at: Int64(Date().timeIntervalSince1970 * 1000))) / 1000,
            MPNowPlayingInfoPropertyPlaybackRate: n.playing ? n.rate : 0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue]
        if n.dur > 0 { info[MPMediaItemPropertyPlaybackDuration] = Double(n.dur) / 1000 }
        if let art = lastArtwork { info[MPMediaItemPropertyArtwork] = art }
        center.nowPlayingInfo = info
        center.playbackState = n.playing ? .playing : n.state == "paused" ? .paused : .interrupted
        setCommands(true)
        let rc = MPRemoteCommandCenter.shared()
        rc.playCommand.isEnabled = n.can.contains("play")
        rc.pauseCommand.isEnabled = n.can.contains("pause")
        rc.togglePlayPauseCommand.isEnabled = n.can.contains("play") || n.can.contains("pause")
        rc.nextTrackCommand.isEnabled = n.can.contains("next")
        rc.previousTrackCommand.isEnabled = n.can.contains("prev")
        rc.changePlaybackPositionCommand.isEnabled = n.can.contains("seek")
        rc.stopCommand.isEnabled = n.can.contains("stop")
    }

    private func setCommands(_ on: Bool) {
        guard on != commandsOn else { return }
        commandsOn = on
        let rc = MPRemoteCommandCenter.shared()
        if !on {
            for (c, t) in targets { c.removeTarget(t) }
            targets = []
            return
        }
        func add(_ c: MPRemoteCommand, _ cmd: String) {
            targets.append((c, c.addTarget { [weak self] _ in
                if self?.isEcho?() == true { return .success }
                return self?.command(cmd) == true ? .success : .commandFailed
            }))
        }
        add(rc.playCommand, "play"); add(rc.pauseCommand, "pause"); add(rc.togglePlayPauseCommand, "toggle")
        add(rc.nextTrackCommand, "next"); add(rc.previousTrackCommand, "prev"); add(rc.stopCommand, "stop")
        targets.append((rc.changePlaybackPositionCommand, rc.changePlaybackPositionCommand.addTarget { [weak self] e in
            guard let e = e as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            return self?.command("seek", pos: Int64(max(0, e.positionTime) * 1000)) == true ? .success : .commandFailed
        }))
    }
}
