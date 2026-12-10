// A cancel of `run`'s task that lands right after a ring reply the wizard must still act on: an unusable nonce
// reply counts (A26 §1, A28 §6.2), and a result other than 00 latches (A28 §4). The cancel is fired from the log
// note the wizard writes on that reply: after the reply arrived, before the wizard acted on it, which is the
// owner's tap landing in that window on a device. The run itself returns the cancel's stop on every path
// (A28 §7.10); what the ring's reply decided stays persisted. Ported from the WP5c reviewer's ReviewM1RaceTests
// and ReviewBypassTests.

import Foundation
import XCTest
@testable import RingCore

final class PairingCancelRaceTests: XCTestCase {
    /// What a run cancelled by `arm`'s trigger returned, and the state, notifications, pages and trace at the cancel.
    struct Cut { let outcome: PairingOutcome?; let before: AppState; let notes: Int; let shown: Int; let lines: Int }

    private func runCancelling(_ w: PairingWorld, arm: (@escaping () -> Void) -> Void, disarm: () -> Void) -> Cut? {
        let task = Box<Task<Void, Never>?>(nil)
        let snap = Box<(AppState, Int, Int, Int)?>(nil)
        arm {
            guard snap.value == nil else { return }
            task.value?.cancel()
            snap.value = (w.state, w.notifier.kinds.count, w.owner.shown.count, w.trace.lines.count)
        }
        let flow = w.flow, serial = w.serial
        let ended = ResultBox<PairingOutcome>()
        task.value = w.sim.executor.start { ended.set(await flow.run(serial: serial)) }
        XCTAssertTrue(w.advance(until: { ended.value != nil }))
        w.settle()
        disarm()
        guard let s = snap.value else {
            XCTFail("the cancel never fired")
            return nil
        }
        return Cut(outcome: ended.value, before: s.0, notes: s.1, shown: s.2, lines: s.3)
    }

    /// Cancels right after the wizard notes a line containing `trigger`.
    private func runCancelling(_ w: PairingWorld, on trigger: String) -> PairingOutcome? {
        runCancelling(w, arm: { fire in w.log.onNote = { if $0.contains(trigger) { fire() } } }, disarm: { w.log.onNote = nil })?.outcome
    }

    private func wizardCallsAfter(_ w: PairingWorld, _ c: Cut) -> [String] {
        Array(w.trace.lines.dropFirst(c.lines).filter { $0.hasPrefix("wizard: ") })
    }

    /// Count 1 (one block, silence). The Retry's nonce request is answered `2f 02 2f 00` and the cancel lands
    /// right after that reply. §6.2: "An unusable reply to the nonce request adds 1 when it arrives" → 2 → latch,
    /// count 0; the run returns the cancel's stop. The next Retry writes nothing more to the ring.
    func testAnUnusableNonceReplyThenACancelStillCountsAndLatches() {
        let w = PairingWorld()
        w.ring.authMode = { _ in .silence }
        guard case .stopped(.r10, _) = w.run() else { return XCTFail("setup") }
        XCTAssertEqual(w.wizard?.authNoResult, 1)
        XCTAssertEqual(w.ring.writes.auths, 1)
        w.ring.nonceAnswer = { $0 == 2 ? .status(0x00) : nil }
        XCTAssertEqual(runCancelling(w, on: "nonce request: a reply of"), .stopped(at: .r10, reason: PairingWorld.interruptedWarned))
        XCTAssertEqual(w.state.syncLatch?.reason, PairingFlow.noResultLatchReason, "the unusable reply makes the count 2 and latches")
        XCTAssertEqual(w.wizard?.authNoResult, 0)
        let nonces = w.ring.nonceRequests
        XCTAssertEqual(w.run(), .latched(reason: PairingFlow.noResultLatchReason), "the next run, from the persisted latch")
        XCTAssertEqual(w.ring.nonceRequests - nonces, 0, "latched: nothing more is written")
        XCTAssertEqual(w.ring.writes.auths, 1, "one block in all, as without the cancel")
    }

    /// The same at count 0: the unusable reply is counted (1) although the cancel lands right after it; the run
    /// stops with the interrupted text. The next Retry's one block, silent, makes the count 2 and latches.
    func testAnUnusableNonceReplyThenACancelAtCount0StillCounts() {
        let w = PairingWorld()
        w.ring.nonceAnswer = { $0 == 1 ? .status(0x00) : nil }
        XCTAssertEqual(runCancelling(w, on: "nonce request: a reply of"), .stopped(at: .r10, reason: PairingWorld.interruptedWarned))
        XCTAssertEqual(w.wizard?.authNoResult, 1, "the reply counts")
        XCTAssertNil(w.state.syncLatch)
        w.ring.authMode = { _ in .silence }
        XCTAssertEqual(w.run(), .latched(reason: PairingFlow.noResultLatchReason))
        XCTAssertEqual(w.ring.writes.auths, 1)
    }

    /// A result 01 at R10 (the flag true) with the cancel landing right after it arrived: §4 and §7 point 1
    /// still latch, set "refused", take the 1 off and clear the flag, and the latch is notified. A latch from a
    /// real ring reply is never dropped for a cancel (the reviewer's mutant MC6); the run returns the cancel's stop.
    func testAResult01ThenACancelStillLatches() {
        let w = PairingWorld()
        w.ring.authMode = { _ in .result(0x01) }
        XCTAssertEqual(runCancelling(w, on: "authentication refused (result 01)"), .stopped(at: .r10, reason: PairingFlow.interruptedText), "result 01 cleared the flag: no warning")
        XCTAssertEqual(w.state.syncLatch?.reason, "authentication refused (result 01)")
        XCTAssertEqual(w.wizard?.installState, .refused)
        XCTAssertEqual(w.wizard?.authNoResult, 0)
        XCTAssertEqual(w.wizard?.installSentBefore, false)
        XCTAssertEqual(w.notifier.kinds, ["sync_latch"])
        XCTAssertEqual(w.ring.writes.auths, 1)
    }

    /// The control without a cancel: the same schedule latches at the unusable reply.
    func testAnUnusableNonceReplyWithoutACancelLatches() {
        let w = PairingWorld()
        w.ring.authMode = { _ in .silence }
        guard case .stopped(.r10, _) = w.run() else { return XCTFail("setup") }
        w.ring.nonceAnswer = { $0 == 2 ? .status(0x00) : nil }
        XCTAssertEqual(w.run(), .latched(reason: PairingFlow.noResultLatchReason))
        XCTAssertEqual(w.wizard?.authNoResult, 0)
        XCTAssertEqual(w.ring.writes.auths, 1)
    }

    /// A cancel after a usable nonce, before §6.2's +1 (fired as the wizard computes its block): no +1, no block,
    /// nothing persisted after the cancel; `evenIfCancelled` must not reach that persist (the reviewer's ME3). The
    /// following authentications then count as the design says: two blocks without a result, then the latch.
    func testACancelBetweenAUsableNonceAndTheCountPersistsNothing() {
        for start in [0, 1] {
            let w = PairingWorld()
            if start == 1 {
                w.ring.authMode = { _ in .silence }
                guard case .stopped(.r10, _) = w.run() else { return XCTFail("setup") }
            }
            let blocks = w.ring.writes.auths
            let firstEncrypt = Box(true)
            guard let c = runCancelling(w, arm: { fire in
                XorCipher.onEncrypt = {
                    if firstEncrypt.value {
                        firstEncrypt.value = false
                        fire()
                    }
                }
            }, disarm: { XorCipher.onEncrypt = nil }) else { return }
            XCTAssertEqual(w.state, c.before, "start \(start): nothing persisted after the cancel")
            XCTAssertEqual(w.ring.writes.auths, blocks, "start \(start): no block")
            XCTAssertEqual(c.outcome, .stopped(at: .r10, reason: PairingWorld.interruptedWarned), "start \(start)")
            w.ring.authMode = { _ in .silence }
            for _ in 0 ..< 3 where w.state.syncLatch == nil { _ = w.run() }
            XCTAssertNotNil(w.state.syncLatch, "start \(start)")
            XCTAssertEqual(w.ring.writes.auths, 2, "start \(start): two blocks without a result, then the latch")
        }
    }

    /// `commit()` refuses after a cancel unless asked not to (the reviewer's ME2): a cancel while R17's page is up
    /// leaves the wizard persisted and the run returns the cancel's stop at R17, not `.finished`.
    func testACancelOnR17sPageLeavesTheWizard() {
        let w = PairingWorld()
        guard let c = runCancelling(w, arm: { fire in
            let base = w.owner.onShow
            w.owner.onShow = { step in
                base?(step)
                if step == .r17 { fire() }
            }
        }, disarm: {}) else { return }
        XCTAssertEqual(c.outcome, .stopped(at: .r17, reason: PairingWorld.interruptedWarned))
        XCTAssertNotNil(w.wizard, "R17's commit did not run")
        XCTAssertEqual(w.state, c.before, "nothing persisted after the cancel")
    }

    /// A cancel that lands after R17's commit (at the wizard's "finished" note) cannot hide the finished pairing
    /// (the reviewer's MH1).
    func testACancelAfterR17sCommitStillFinishes() {
        let w = PairingWorld()
        guard let c = runCancelling(w, arm: { fire in w.log.onNote = { if $0 == "finished" { fire() } } },
                                    disarm: { w.log.onNote = nil }) else { return }
        XCTAssertEqual(c.outcome, .finished)
        XCTAssertNil(w.wizard)
    }

    /// For each latch path a cancel right after the latch's notification (the latch is persisted by then): run 1
    /// returns the cancel's stop, the latch stays, and the next run returns what it returns without the cancel.
    func testTheNextRunAfterACancelledLatch() {
        let paths: [(name: String, setUp: (PairingWorld) -> Void, runFirst: Bool)] = [
            ("R10 result 01", { $0.ring.authMode = { _ in .result(0x01) } }, false),
            ("R10 result 02", { $0.ring.authMode = { _ in .result(0x02) } }, false),
            ("R10 nonce refused 03", { $0.ring.nonceAnswer = { _ in .status(0x03) } }, false),
            ("R10 two without a result", { $0.ring.authMode = { _ in .silence } }, true),
            ("R10 unusable nonce at count 1", { w in
                w.ring.authMode = { _ in .silence }
                w.ring.nonceAnswer = { $0 == 2 ? .status(0x00) : nil }
            }, true),
            ("R12 result 01", { $0.ring.authMode = { $0 == 1 ? .normal : .result(0x01) } }, false),
            ("R12 two without a result", { $0.ring.authMode = { $0 == 1 ? .normal : .silence } }, true),
        ]
        for p in paths {
            let a = PairingWorld()
            p.setUp(a)
            if p.runFirst { _ = a.run() }
            _ = a.run()
            let withoutCancel = a.run()
            let b = PairingWorld()
            p.setUp(b)
            if p.runFirst { _ = b.run() }
            guard let c = runCancelling(b, arm: { fire in b.notifier.onNotify = { if $0 == "sync_latch" { fire() } } },
                                        disarm: { b.notifier.onNotify = nil }) else { continue }
            XCTAssertNotNil(b.state.syncLatch, p.name)
            if case .stopped(_, let reason)? = c.outcome, reason.hasPrefix(PairingFlow.interruptedText) {} else {
                XCTFail("\(p.name): \(String(describing: c.outcome))")
            }
            XCTAssertEqual(b.run(), withoutCancel, "\(p.name): the next run is as without the cancel")
        }
    }

    /// f3a1575's `evenIfCancelled` records only the unusable reply's +1: everything else in the state is as at the
    /// cancel (at count 2 the latch too), nothing is shown, only the latch is notified, nothing but the scope's
    /// one disconnect reaches the ring, and the run returns the cancel's stop from count 0 and from count 1.
    func testTheBypassPersistsOnlyTheCount() {
        for start in [0, 1] {
            let w = PairingWorld()
            if start == 1 {
                w.ring.authMode = { _ in .silence }
                guard case .stopped(.r10, _) = w.run() else { return XCTFail("setup") }
            }
            let nth = start + 1
            w.ring.nonceAnswer = { $0 == nth ? .status(0x00) : nil }
            guard let c = runCancelling(w, arm: { fire in w.log.onNote = { if $0.contains("nonce request: a reply of") { fire() } } },
                                        disarm: { w.log.onNote = nil }) else { return }
            var expected = c.before
            if start == 0 {
                expected.wizard?.authNoResult = 1
            } else {
                expected.wizard?.authNoResult = 0
                XCTAssertNotNil(w.state.syncLatch, "count 2 latches")
                expected.syncLatch = w.state.syncLatch
            }
            XCTAssertEqual(w.state, expected, "start \(start): only the count (and at 2 the latch) changed")
            XCTAssertEqual(wizardCallsAfter(w, c), ["wizard: disconnect"], "start \(start)")
            XCTAssertEqual(w.owner.shown.count, c.shown, "start \(start): no page")
            XCTAssertEqual(w.notifier.kinds.count - c.notes, start == 1 ? 1 : 0, "start \(start): only the latch's notification")
            XCTAssertEqual(c.outcome, .stopped(at: .r10, reason: PairingWorld.interruptedWarned), "start \(start)")
        }
    }
}
