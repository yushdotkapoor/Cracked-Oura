// PKG-7 prototype (scratch only): carried item B (seed 1573). A widening learned during a re-read from 0 makes every later
// fetch of the re-read start below the marker; where records are denser than the fetch's cap over that window, the re-read
// crawls. Prints one line per variant. z6 (F12): asserts T8, the re-read's first session ends caught up having learned
// no widening, and nothing is lost.
import XCTest
@testable import RingCore

final class Pkg7WideningProbeTests: XCTestCase {
    func testAWideningLearnedInAReReadFromZero() {
        for per in [8, 32, 4096] {
            let w = DrainWorld()
            if ProcessInfo.processInfo.environment["WIDEN_REALTIME"] != "0" {
                w.ring.realTime = true   // the counter follows the phone clock (needs the PKG-7 model's DrainSim)
                w.ring.bootAtMs = w.now - 40 * 3_600_000
                Pkg7Model.seed(w)
            }
            w.ring.perFetch = per
            w.ring.emptyIsFF = false
            w.ring.add(50)
            // A dense stretch: a 100 ms window holds per - 2 records (a live tail is 1 ms apart in the model; R16: 27 a second).
            w.ring.add(1200, step: UInt64(max(1, 100 / max(1, per - 2) + 1)))
            w.ring.add(50)
            XCTAssertEqual(w.session(), .ok)
            w.upload()
            // A re-read from 0, as the 6-hour rule leaves it; its second fetch is a spurious ff (WP-D2 carried item B).
            w.setRing { $0.cursorMs = 0; $0.marker = nil; $0.replaying = true; $0.fetchBackMs = 0 }
            let first = w.ring.fetchStarts.count
            w.ring.fetchMode = { k, _ in k == first + 2 ? .ff : .normal }
            var sessions: [String] = []
            for k in 0 ..< 6 {
                w.pass(3_600_000)
                let before = w.ring.fetchStarts.count
                w.log.clear()
                let o = w.session()
                if ProcessInfo.processInfo.environment["WIDEN_LOG"] == "1" { print("WLOG per \(per): " + w.log.lines.filter { !$0.contains("fetch: back") }.joined(separator: " | ")) }
                w.upload()
                if o == .ok, w.lastEnd == nil { XCTFail("per \(per): an ok session with no end") }
                sessions.append("\(o == .ok ? w.lastEnd.map { "\($0)" } ?? "no end" : "\(o)") \(w.ring.fetchStarts.count - before) fetches back \(w.ringState.fetchBackMs)")
                if k == 0 {
                    XCTAssertEqual(o, .ok, "per \(per)"); XCTAssertEqual(w.lastEnd, .caughtUp, "per \(per)")
                    XCTAssertEqual(w.ringState.fetchBackMs, 0, "per \(per): a widening learned in the re-read (rule W)")
                }
                if !w.ringState.replaying { break }
            }
            print("WIDEN per \(per): \(sessions.joined(separator: "; ")); lost \(w.neverUploaded.count)")
            XCTAssertEqual(w.neverUploaded.count, 0, "per \(per)")
        }
    }
}
