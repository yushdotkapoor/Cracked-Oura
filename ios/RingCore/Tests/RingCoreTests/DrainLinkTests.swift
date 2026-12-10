// CommandSender and RingLink: the guard before every write, requests with a bound, the connect bound and
// the disconnect rule (C3-G2 START rows as changed by amendment 14 G-2 and amendment 15 G-5).
//
// The battery frame's layout (0d 06 <percent> 00 00 01 f0 0f) follows a test vector of open_oura,
// https://github.com/Th0rgal/open_oura at commit e57c43c (crates/oura-protocol/src/device.rs:124), used here as test
// data under its licence:
//
//   MIT License
//
//   Copyright (c) 2026 Thomas Marchand
//
//   Permission is hereby granted, free of charge, to any person obtaining a copy
//   of this software and associated documentation files (the "Software"), to deal
//   in the Software without restriction, including without limitation the rights
//   to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//   copies of the Software, and to permit persons to whom the Software is
//   furnished to do so, subject to the following conditions:
//
//   The above copyright notice and this permission notice shall be included in all
//   copies or substantial portions of the Software.
//
//   THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//   IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//   FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//   AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//   LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//   OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//   SOFTWARE.

import XCTest
@testable import RingCore

final class DrainLinkTests: XCTestCase {
    private let sync = SendContext(inPairing: false, wizard: nil)

    private func world() -> (Sim, SimRing, CommandSender, RecordingLog) {
        let sim = Sim(nowMs: 1_000_000)
        let ring = SimRing(clock: sim.clock, key: Array(1 ... 16))
        let log = RecordingLog()
        let sender = CommandSender(transport: ring, clock: sim.clock, digest: TestSHA256(), log: log)
        return (sim, ring, sender, log)
    }

    private func open<T: Sendable>(_ sim: Sim, _ ring: SimRing, _ sender: CommandSender,
                                   _ body: @escaping @Sendable (RingLink) async -> T) -> RingLink.Opened<T>? {
        sim.run {
            await RingLink.withConnection(transport: ring, clock: sim.clock, connectTimeoutMs: 30_000, sender: sender, body)
        }
    }

    func testSendRefusedByTheGuardWritesNothingAndLogsNoBytes() {
        let (sim, ring, sender, log) = world()
        sender.encode = { _ in [0x24, 0x10] + [UInt8](repeating: 0xab, count: 16) }   // the key install frame
        let thrown = sim.run { () -> String in
            do {
                try await sender.send(.battery, context: SendContext(inPairing: false, wizard: nil))
                return "sent"
            } catch let error as GuardError {
                return "\(error)"
            } catch {
                return "other \(error)"
            }
        }
        XCTAssertEqual(thrown, "\(GuardError.notAllowed)")
        XCTAssertEqual(ring.writeCalls, 0)
        XCTAssertEqual(log.lines, ["ble: guard refused a frame: tag 0x24 length 18"])
        XCTAssertFalse(log.lines.joined().contains("ab"), "frame bytes must not be logged")
    }

    func testSendWritesTheEncodedCommand() {
        let (sim, ring, sender, _) = world()
        ring.connectMode = .ok
        let outcome = open(sim, ring, sender) { _ in
            (try? await sender.send(.flush, context: SendContext(inPairing: false, wizard: nil))) != nil
        }
        guard case .ran(true)? = outcome else { return XCTFail("\(String(describing: outcome))") }
        XCTAssertEqual(ring.writes, [[0x28, 0x01, 0x00]])
    }

    func testRequestWithoutAConnection() {
        let (sim, _, sender, _) = world()
        let result = sim.run { () -> LinkError? in
            do {
                _ = try await sender.request(.battery, context: SendContext(inPairing: false, wizard: nil), timeoutMs: 5000) { _ in true }
                return nil
            } catch {
                return error as? LinkError
            }
        }
        XCTAssertEqual(result, .notConnected)
    }

    func testRequestReturnsTheAcceptedFrameAndDropsOthers() {
        let (sim, ring, sender, _) = world()
        let outcome = open(sim, ring, sender) { _ in
            try? await sender.request(.battery, context: SendContext(inPairing: false, wizard: nil), timeoutMs: 5000) { $0.tag == 0x0d }
        }
        guard case .ran(let frame?)? = outcome else { return XCTFail("\(String(describing: outcome))") }
        XCTAssertEqual(frame, Frame(tag: 0x0d, payload: [0x50, 0x00, 0x00, 0x01, 0xf0, 0x0f]))
    }

    func testRequestTimesOutAtItsBound() {
        let (sim, ring, sender, _) = world()
        ring.batteryMode = .silence
        let outcome = open(sim, ring, sender) { _ -> (LinkError?, UInt64) in
            let before = sim.clock.nowMs()
            do {
                _ = try await sender.request(.battery, context: SendContext(inPairing: false, wizard: nil), timeoutMs: 5000) { _ in true }
                return (nil, 0)
            } catch {
                return (error as? LinkError, sim.clock.nowMs() - before)
            }
        }
        guard case .ran(let (error, waited))? = outcome else { return XCTFail() }
        XCTAssertEqual(error, .timeout)
        XCTAssertEqual(waited, 5000)
    }

    func testRequestSeesALostLinkAndAWriteThatThrows() {
        for drop in [true, false] {
            let (sim, ring, sender, _) = world()
            if drop { ring.dropAfterWrite = 1 } else { ring.failWrite = 1 }
            let outcome = open(sim, ring, sender) { _ -> LinkError? in
                do {
                    _ = try await sender.request(.battery, context: SendContext(inPairing: false, wizard: nil), timeoutMs: 5000) { _ in true }
                    return nil
                } catch {
                    return error as? LinkError
                }
            }
            guard case .ran(let error)? = outcome else { return XCTFail() }
            XCTAssertEqual(error, .linkLost, "drop \(drop)")
        }
    }

    func testNotificationsBeforeTheWriteAreDropped() {
        let (sim, ring, sender, _) = world()
        ring.flushMode = .replyWith([[0x0d, 0x06, 0x11, 0x00, 0x00, 0x01, 0xf0, 0x0f]])   // a stale battery frame
        let outcome = open(sim, ring, sender) { _ -> Frame? in
            _ = try? await sender.request(.flush, context: SendContext(inPairing: false, wizard: nil), timeoutMs: 5000) { $0.tag == 0x29 }
            return try? await sender.request(.battery, context: SendContext(inPairing: false, wizard: nil), timeoutMs: 5000) { $0.tag == 0x0d }
        }
        guard case .ran(let frame?)? = outcome else { return XCTFail() }
        XCTAssertEqual(frame.payload.first, 0x50, "the stale battery frame (0x11) was taken")
    }

    func testConnectThatThrowsIsDisconnected() {
        let (sim, ring, sender, _) = world()
        ring.connectMode = .fail
        let outcome = open(sim, ring, sender) { _ in true }
        guard case .connectFailed? = outcome else { return XCTFail("\(String(describing: outcome))") }
        XCTAssertEqual(ring.events, ["connect", "disconnect"])
        XCTAssertEqual(ring.notificationCalls, 0)
    }

    func testConnectBoundIs30Seconds() {
        let (sim, ring, sender, _) = world()
        ring.connectMode = .hang
        let before = sim.clock.nowMs()
        let outcome = open(sim, ring, sender) { _ in true }
        guard case .connectTimedOut? = outcome else { return XCTFail("\(String(describing: outcome))") }
        XCTAssertEqual(sim.clock.nowMs() - before, 30_000)
        XCTAssertEqual(ring.events, ["connect", "disconnect"])
        XCTAssertEqual(sim.clock.sleeping, 0)
    }

    func testAConnectThatSucceedsAfterTheBoundIsDisconnectedAgain() {
        let (sim, ring, sender, _) = world()
        ring.connectMode = .late(ms: 45_000)
        let outcome = open(sim, ring, sender) { _ in true }
        guard case .connectTimedOut? = outcome else { return XCTFail("\(String(describing: outcome))") }
        XCTAssertEqual(ring.events, ["connect", "disconnect", "disconnect"])
        XCTAssertFalse(ring.connected)
    }

    func testOneReaderPerConnectionAndNothingLeftRunning() {
        let (sim, ring, sender, _) = world()
        let outcome = open(sim, ring, sender) { link -> Bool in
            _ = try? await sender.request(.battery, context: SendContext(inPairing: false, wizard: nil), timeoutMs: 5000) { _ in true }
            return sender.link === link
        }
        guard case .ran(true)? = outcome else { return XCTFail("the sender did not read from the session's link") }
        XCTAssertEqual(ring.consumersPerConnection, [1])
        XCTAssertNil(sender.link)
        XCTAssertEqual(ring.events.last, "disconnect")
        XCTAssertEqual(sim.clock.sleeping, 0)
    }

    func testALostLinkIsNeverWaitedOn() {
        let (sim, ring, sender, _) = world()
        let outcome = open(sim, ring, sender) { link -> [String] in
            _ = link.arm(afterMs: 5000)
            ring.dropLink()
            let before = sim.clock.nowMs()
            var seen: [String] = []
            for _ in 0 ..< 3 { seen.append("\(await link.next())") }
            seen.append("waited \(sim.clock.nowMs() - before)")
            return seen
        }
        guard case .ran(let seen)? = outcome else { return XCTFail() }
        XCTAssertEqual(seen, ["lost", "lost", "lost", "waited 0"])
    }

    func testTimersFireOnceAndDisarmDropsAQueuedTimeout() {
        let (sim, ring, sender, _) = world()
        let outcome = open(sim, ring, sender) { link -> [String] in
            var seen: [String] = []
            let a = link.arm(afterMs: 2000)
            let b = link.arm(afterMs: 3000)
            let c = link.arm(afterMs: 500)
            link.disarm(c)
            while seen.count < 2 {
                if case .timeout(let id) = await link.next() {
                    seen.append(id == a ? "a at \(sim.clock.nowMs() - 1_000_100)" : id == b ? "b at \(sim.clock.nowMs() - 1_000_100)" : "c")
                }
            }
            let d = link.arm(afterMs: 1000)
            await sim.clock.sleep(ms: 1500)   // d's timeout is queued now
            link.disarm(d)
            let e = link.arm(afterMs: 100)
            if case .timeout(let id) = await link.next() { seen.append(id == e ? "e" : "other \(id)") }
            return seen
        }
        guard case .ran(let seen)? = outcome else { return XCTFail() }
        XCTAssertEqual(seen, ["a at 2000", "b at 3000", "e"])
    }

    /// The queue keeps arrival order through takes, drops and disarms (it is indexed, not shifted, so that a
    /// burst of 66,000 notifications from a 16 MiB fetch is taken in linear time).
    func testTheQueueKeepsOrderThroughDropsAndDisarms() {
        let (sim, ring, sender, _) = world()
        let outcome = open(sim, ring, sender) { link -> [LinkEvent] in
            var seen: [LinkEvent] = []
            link.post(.timeout(50))
            link.post(.notification([1]))
            link.post(.notification([2]))
            seen.append(await link.next())                  // timeout 50
            link.post(.timeout(99))
            link.post(.notification([3]))
            seen.append(await link.next())                  // [1]
            link.dropNotifications()                        // drops [2] and [3], keeps timeout 99
            link.post(.notification([4]))
            seen.append(await link.next())                  // timeout 99
            seen.append(await link.next())                  // [4]
            link.post(.notification([0]))
            link.post(.timeout(7))
            link.post(.notification([5]))
            link.post(.timeout(8))
            seen.append(await link.next())                  // [0]
            link.disarm(7)                                  // drops only timeout 7
            link.disarm(99)                                 // already taken: nothing to drop
            seen.append(await link.next())                  // [5]
            seen.append(await link.next())                  // timeout 8
            for byte in UInt8(10) ..< 30 { link.post(.notification([byte])) }
            for _ in 0 ..< 10 { seen.append(await link.next()) }
            link.disarm(8)
            link.post(.timeout(9))
            for _ in 0 ..< 11 { seen.append(await link.next()) }
            return seen
        }
        guard case .ran(let seen)? = outcome else { return XCTFail() }
        let expected: [LinkEvent] = [.timeout(50), .notification([1]), .timeout(99), .notification([4]), .notification([0]),
                                     .notification([5]), .timeout(8)]
            + (UInt8(10) ..< 30).map { .notification([$0]) } + [.timeout(9)]
        XCTAssertEqual(seen, expected)
    }
}
