// A START that ends END(skipped), as the Project Agent ruled on amendment 15 (S1): while the wizard holds
// the gate the session makes no transport call (amendment 15 G-5); skipped for any other reason it
// disconnects once, so a ring the system connected is not left connected with no session (a3:295).

import XCTest
@testable import RingCore

final class DrainGateTests: XCTestCase {
    // MARK: S1

    func testASkipAfterDidConnectDisconnectsOnceExceptForTheGate() {
        let reasons: [(String, (DrainWorld) -> Void)] = [
            ("state unreadable", { $0.files.seed("/app/state.json", Array("{\"v\":2}".utf8)) }),
            ("no ring entry", { w in try! w.store.update { $0.rings = [:] } }),
            ("no key", { $0.keys.remove(serial: $0.serial) }),
            ("phone locked", { $0.keys.locked = true }),
            ("sync latch", { w in try! w.store.update { $0.syncLatch = Pause(reason: "x", atMs: 1) } }),
            ("drain pause", { w in try! w.store.update { $0.drainPause = Pause(reason: StateStore.pauseDamaged, atMs: 1) } }),
            ("outbox full", { $0.files.seed("/app/Outbox/x.orb", size: Int(StateStore.outboxLimitBytes)) }),
            ("gate", { $0.gate.enterPairing() }),
        ]
        for (reason, setUp) in reasons {
            let w = DrainWorld()
            w.ring.add(3)
            setUp(w)
            w.ring.didConnect()
            let gate = reason == "gate"
            XCTAssertEqual(w.session(linkStaysUp: gate), .skipped, reason)
            XCTAssertEqual(w.ring.events, gate ? ["didConnect"] : ["didConnect", "disconnect"], reason)
            XCTAssertEqual(w.ring.totalCalls, gate ? 0 : 1, reason)
        }
    }

    /// END(error) at START, before any connect (the zone cannot be committed): one disconnect too.
    func testAStartThatCannotCommitTheZoneDisconnectsOnce() {
        let w = DrainWorld()
        w.ring.didConnect()
        w.faulty.refuse = { $0.hasPrefix("/app/state") }
        XCTAssertEqual(w.session(), .error(reason: "state commit failed"))
        XCTAssertEqual(w.ring.events, ["didConnect", "disconnect"])
        XCTAssertEqual(w.ring.totalCalls, 1)
    }
}
