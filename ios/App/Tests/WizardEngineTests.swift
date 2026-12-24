// PA ruling 2a (a14 G-4, one engine per ring and transport): a fresh pairing's R16 drains through the
// wizard's own DrainEngine, and once R12 has made the ring's entry the background makes another through
// AppServices.engine(serial:). These tests use the real DrainEngine, StateStore and SessionGate over one
// scripted ring, and show whether the two engines can run at once, or lose, repeat or regress anything.

import Foundation
import XCTest
@testable import OuraRing
@testable import RingCore

#if DEBUG   // the scripted fakes (Sources/UI/Debug) exist in debug builds only (review item 18)
final class WizardEngineTests: XCTestCase {
    struct Record: Hashable {
        let ringMs: UInt64
        let tag: UInt8
        let body: [UInt8]
    }

    final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: T?
        var value: T? {
            get { lock.withLock { _value } }
            set { lock.withLock { _value = newValue } }
        }
    }

    /// The records of every batch the outbox holds, in outbox order (BatchFile's layout).
    static func batchRecords(_ w: WizardWorld) throws -> [Record] {
        var records: [Record] = []
        for entry in w.state.outbox {
            let body = try XCTUnwrap(try w.files.read(w.store.path(of: entry)))
            func u32(_ at: Int) -> Int { (0 ..< 4).reduce(0) { $0 | Int(body[at + $1]) << (8 * $1) } }
            var at = 8 + u32(4)
            let count = u32(at)
            at += 4
            for _ in 0 ..< count {
                let ms = (0 ..< 8).reduce(UInt64(0)) { $0 | UInt64(body[at + $1]) << (8 * UInt64($1)) }
                let length = Int(body[at + 11])
                records.append(Record(ringMs: ms, tag: body[at + 8], body: Array(body[at + 12 ..< at + 12 + length])))
                at += 12 + length
            }
            XCTAssertEqual(at, body.count, "batch \(entry.file) read to its end")
        }
        return records
    }

    private func session(_ w: WizardWorld, _ engine: DrainEngine, fromPairing: Bool,
                         file: StaticString = #filePath, line: UInt = #line) -> SessionOutcome? {
        let outcome = Box<SessionOutcome>()
        let done = w.spawn { [serial = w.serial] in outcome.value = await engine.runSession(serial: serial, fromPairing: fromPairing) }
        XCTAssertTrue(w.drive(until: { done.isSet }), "the session never ended", file: file, line: line)
        return outcome.value
    }

    /// A paired ring after a full first pairing, its R16 engine (the wizard's) and the background's.
    private func paired() throws -> (WizardWorld, wizard: DrainEngine, background: DrainEngine) {
        let w = try WizardWorld()
        XCTAssertEqual(w.run().kind, .finished)
        XCTAssertEqual(w.engines.count, 1)
        return (w, w.engines[0], w.makeEngine())
    }

    /// Run at once: never. Whichever engine is inside its session, the other's call is refused by the shared
    /// gate before any transport call; while the wizard holds the gate, the background's is refused too.
    func testTheTwoEnginesNeverRunAtOnce() throws {
        let (w, wizard, background) = try paired()
        w.ring.addRecords(2)

        // The background's session is running; the wizard's R16 engine is called inside it.
        let inner = Box<SessionOutcome>()
        background.afterGateDecision = { [serial = w.serial] in inner.value = await wizard.runSession(serial: serial, fromPairing: true) }
        var connects = w.ring.connectCalls
        XCTAssertEqual(session(w, background, fromPairing: false), .ok)
        XCTAssertEqual(inner.value, .skipped(.alreadyRunning))
        XCTAssertEqual(w.ring.connectCalls, connects + 1, "only the running session connected")
        background.afterGateDecision = nil

        // The wizard's R16 engine is running; the background's is called inside it.
        w.ring.addRecords(2)
        inner.value = nil
        wizard.afterGateDecision = { [serial = w.serial] in inner.value = await background.runSession(serial: serial) }
        connects = w.ring.connectCalls
        XCTAssertEqual(session(w, wizard, fromPairing: true), .ok)
        XCTAssertEqual(inner.value, .skipped(.alreadyRunning))
        XCTAssertEqual(w.ring.connectCalls, connects + 1)
        wizard.afterGateDecision = nil

        // The wizard holds the gate (a run in flight): the background's session is refused.
        let entered = Box<SessionGate.Entry>()
        let done = w.spawn { entered.value = await w.gate.enterPairing() }
        XCTAssertTrue(w.drive(until: { done.isSet }))
        XCTAssertEqual(entered.value, .entered)
        connects = w.ring.connectCalls
        XCTAssertEqual(session(w, background, fromPairing: false), .skipped(.gateHeld))
        XCTAssertEqual(w.ring.connectCalls, connects)
        w.gate.leavePairing()
    }

    /// Lose, repeat or regress: nothing. Sessions alternating between the two engines leave exactly the
    /// outbox records and ring state that one engine running the same sessions leaves, with no record twice,
    /// none skipped, and the cursor never moving back.
    func testAlternatingEnginesEndAsOneEngineDoes() throws {
        func sessions(alternating: Bool) throws -> (records: [Record], ring: RingState, stored: [Record], cursors: [UInt64]) {
            let (w, wizard, background) = try paired()
            var cursors = [try XCTUnwrap(w.state.rings[w.serial]).cursorMs]
            for n in 0 ..< 6 {
                w.ring.addRecords(3)
                w.clock.pass(3 * 3_600_000)
                let engine = alternating && n % 2 == 1 ? wizard : background
                XCTAssertEqual(session(w, engine, fromPairing: engine === wizard), .ok, "session \(n)")
                cursors.append(try XCTUnwrap(w.state.rings[w.serial]).cursorMs)
            }
            let stored = w.ring.stored.map { Record(ringMs: $0.ringMs, tag: $0.tag, body: $0.body) }
            var ring = try XCTUnwrap(w.state.rings[w.serial])
            ring.sensors = nil   // METRICS-1: the wizard's session reads no sensor, so the last read is an older one
            return (try Self.batchRecords(w), ring, stored, cursors)
        }
        let two = try sessions(alternating: true)
        let one = try sessions(alternating: false)

        XCTAssertEqual(two.records, one.records, "the same records, in the same order")
        XCTAssertEqual(two.ring, one.ring, "the same cursor, marker, fetch-back and schedule")
        XCTAssertEqual(two.cursors, one.cursors)
        XCTAssertEqual(two.cursors, two.cursors.sorted(), "the cursor never moves back: \(two.cursors)")
        XCTAssertGreaterThan(two.cursors.last!, two.cursors.first!)

        XCTAssertEqual(Set(two.records).count, two.records.count, "no record twice")
        let newest = try XCTUnwrap(two.records.map(\.ringMs).max())
        let held = Set(two.records)
        let missing = two.stored.filter { $0.ringMs <= newest && !held.contains($0) }
        XCTAssertEqual(missing, [], "no record the ring held up to the newest fetched one is missing")
        XCTAssertEqual(two.stored.filter { $0.tag == 0x60 }.count, 5 + 18)
        XCTAssertEqual(two.records.filter { $0.tag == 0x60 }.count, 5 + 18, "every data record is in a batch")
    }
}
#endif
