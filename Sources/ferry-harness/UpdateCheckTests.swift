import Foundation
import LinkCore

/// Owner 12-15: the Mac hears about new releases (UpdateCheck, FerryLink/Updater.swift).
func updateCheckTests() {
    test("update check: version compare") {
        check(UpdateCheck.isNewer("v2.2.0", than: "2.1.1"), "2.2.0 > 2.1.1")
        check(UpdateCheck.isNewer("v2.1.10", than: "2.1.9"), "numbers, not text")
        check(UpdateCheck.isNewer("3", than: "2.9.9"), "short tag")
        check(!UpdateCheck.isNewer("v2.1.1", than: "2.1.1"), "same is not newer")
        check(!UpdateCheck.isNewer("v2.1", than: "2.1.0"), "missing parts are 0")
        check(!UpdateCheck.isNewer("v2.0.0", than: "2.1.1"), "older")
        check(!UpdateCheck.isNewer("link-preview-1", than: "1.0.0"), "a non-version tag never counts")
        check(!UpdateCheck.isNewer("v2.2.0-beta", than: "2.1.1"), "suffixes never count")
        check(!UpdateCheck.isNewer("v9.9.9", than: "?"), "unknown own version: no offer")
        check(UpdateCheck.parts("v1.2.3") == [1, 2, 3] && UpdateCheck.parts("1..2") == nil && UpdateCheck.parts("") == nil, "parts")
    }
    test("update check: GitHub's answer") {
        let ok = #"{"tag_name":"v2.2.0","html_url":"https://github.com/InsaneCoder-69/ferry/releases/tag/v2.2.0","draft":false,"prerelease":false}"#
        check(UpdateCheck.parse(Data(ok.utf8)) == UpdateCheck.Release(version: "2.2.0", page: "https://github.com/InsaneCoder-69/ferry/releases/tag/v2.2.0"), "release read")
        let pre = #"{"tag_name":"v2.3.0","prerelease":true}"#
        check(UpdateCheck.parse(Data(pre.utf8)) == nil, "pre-release ignored")
        let odd = #"{"tag_name":"v2.2.0","html_url":"https://evil.example/x"}"#
        check(UpdateCheck.parse(Data(odd.utf8))?.page == "https://github.com/InsaneCoder-69/ferry/releases/latest", "a page off the repo is never opened")
        check(UpdateCheck.parse(Data("nope".utf8)) == nil && UpdateCheck.parse(Data(#"{"tag_name":"x"}"#.utf8)) == nil, "junk refused")
    }
    test("update check: daily, once per version") {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        check(UpdateCheck.due(on: true, last: nil, now: now), "never checked: due")
        check(!UpdateCheck.due(on: true, last: now.addingTimeInterval(-3600), now: now), "an hour ago: not due")
        check(UpdateCheck.due(on: true, last: now.addingTimeInterval(-86_400), now: now), "a day ago: due")
        check(UpdateCheck.due(on: true, last: now.addingTimeInterval(86_400), now: now), "clock moved back: due")
        check(!UpdateCheck.due(on: false, last: nil, now: now), "switched off: never")
        let r = UpdateCheck.Release(version: "2.2.0", page: "")
        check(UpdateCheck.shouldNotify(r, current: "2.1.1", told: nil), "first time: tell")
        check(!UpdateCheck.shouldNotify(r, current: "2.1.1", told: "2.2.0"), "told already: quiet")
        check(UpdateCheck.shouldNotify(UpdateCheck.Release(version: "2.3.0", page: ""), current: "2.1.1", told: "2.2.0"), "a newer one again: tell")
        check(!UpdateCheck.shouldNotify(r, current: "2.2.0", told: nil), "up to date: quiet")
    }
    test("update check: install command") {
        let c = UpdateCheck.installCommand(log: "/Users/a b/it's.log")
        check(c.contains("pgrep -xq Ferry") && c.contains("--proto '=https' --tlsv1.2") && c.contains("raw.githubusercontent.com/InsaneCoder-69/ferry/main/install.sh") && c.contains("mktemp") && !c.contains("| /bin/bash"), "waits, downloads over TLS 1.2+ to temp file, then executes")
        check(c.hasSuffix("> '/Users/a b/it'\\''s.log' 2>&1"), "log path quoted (got \(c))")
    }
}
