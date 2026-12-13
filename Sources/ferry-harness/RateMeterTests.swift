import Foundation
import LinkCore

/// 12-13: the speed shown during a copy is the last few seconds' rate, not an average since the start.
func rateMeterTests() {
    test("speed: last 3 s, not since the start; a resumed part never counts") {
        var m = RateMeter()
        m.add(now: 0, moved: 0)
        check(m.rate == nil, "no speed before a second of samples")
        // 30 MB/s for 4 s, then the phone's storage slows to 10 MB/s.
        for i in 1...40 { m.add(now: Double(i) / 10, moved: Int64(i) * 3_000_000) }
        check(abs((m.rate ?? 0) - 30_000_000) < 1, "steady 30 MB/s reads 30")
        var b = Int64(120_000_000)
        for i in 41...100 { b += 1_000_000; m.add(now: Double(i) / 10, moved: b) }
        check(abs((m.rate ?? 0) - 10_000_000) < 400_000, "after the slow-down it reads 10, not a falling average (\(m.rate ?? 0))")
        check(m.secondsLeft(remaining: 50_000_000).map { abs($0 - 5) < 0.3 } == true, "time left from the current rate")
        m.add(now: 11, moved: 0)
        check(m.rate == nil, "a new batch starts clean")
    }
}
