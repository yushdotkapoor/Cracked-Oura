// The install and what follows it: R9's outcomes (acknowledged, refused, lost; amendment 1 G1-2), the
// keyless probe after a lost install, R10's authentication, R12's reconnect test, and the sync latch (v3 G1,
// G3; amendment 3 C3-G4).
//
// Probes are numbered over the ring's life: R6 is the first, R8 the second, a probe after a lost install the
// third. Connections of the wizard's ring: R5-R6 the first, R7-R10 the second, R12-R15 the third (when the
// install link stays up), then the engine's R16 session.

import XCTest
@testable import RingCore

final class PairingInstallTests: XCTestCase {
    // MARK: A lost install (a1 G1-2)

    /// The ring stores the key and the link drops before `25 01 00`: the wizard reconnects, the keyless probe
    /// answers `KEYED`, so `install_state` becomes "acked" with `install_ack_inferred`; R10 authenticates once,
    /// and a result 01 (or 02) latches. Nothing authenticates again.
    func testALostInstallThenAKeyedProbeIsAckedAuthenticatesOnceAndResult01Latches() {
        for result: UInt8 in [0x01, 0x02] {
            let name = "result \(DrainEngine.hexByte(result))"
            let reason = "authentication refused (result \(DrainEngine.hexByte(result)))"
            let w = PairingWorld()
            w.ring.installMode = { _ in .dropAfterStoring }
            w.ring.authMode = { _ in .result(result) }
            XCTAssertEqual(w.run(), .latched(reason: reason), name)
            XCTAssertEqual(w.ring.installs, 1, name)
            XCTAssertEqual(w.ring.auths, 1, "\(name): R10 authenticates once")
            XCTAssertEqual(w.ring.probes, 3, "\(name): R6, R8, and the probe after the lost install")
            XCTAssertEqual(w.trace.count(prefix: "wizard: connect"), 3, "\(name): the probe ran on a new connection")
            XCTAssertEqual(Array(w.owner.shown.suffix(4)), [.r9, .r9, .r10, .r10], "\(name): R10's page, then the latch's")
            let wz = w.wizard!
            XCTAssertTrue(wz.installAckInferred, name)
            XCTAssertEqual(wz.installState, .refused, "\(name): a failed R10 leaves nothing to authenticate (Start over leads to R2)")
            XCTAssertFalse(wz.authOk, name)
            XCTAssertEqual(w.state.syncLatch?.reason, reason, name)
            XCTAssertEqual(w.notifier.kinds, ["sync_latch"], name)
            XCTAssertNil(w.state.rings[w.serial], name)

            // The latch is still set: a result 01 cleared `install_sent_before`, so a1:390's text in its latched form
            // (the PA's ruling 3); 02 kept it, so §3.2's latched form.
            let advice = result == 0x01 ? PairingFlow.latchedStartOverToR2Text : PairingFlow.flagLatchedText
            let text = PairingFlow.refusedCause + " " + advice
            let calls = w.ring.totalCalls
            XCTAssertEqual(w.run(), .stopped(at: .r9, reason: text), name)
            XCTAssertEqual(w.ring.totalCalls, calls, "\(name): nothing is sent after the latch")
            w.relaunch()
            XCTAssertEqual(w.run(), .stopped(at: .r9, reason: text), name)
            XCTAssertEqual(w.ring.totalCalls, calls, "\(name): nor after a relaunch")
        }
    }

    /// The same lost install with a ring that answers 00: the pairing finishes with the acknowledgement
    /// inferred, and one install was sent.
    func testALostInstallThenAKeyedProbeFinishesWhenR10Succeeds() {
        let w = PairingWorld()
        w.ring.installMode = { _ in .dropAfterStoring }
        let atR11 = Box<WizardState?>(nil)
        let base = w.owner.onShow
        w.owner.onShow = { step in
            base?(step)
            if step == .r11 { atR11.value = w.wizard }
        }
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.ring.installs, 1)
        XCTAssertEqual(w.ring.key, w.key)
        XCTAssertEqual(atR11.value?.installState, .acked)
        XCTAssertEqual(atR11.value?.installAckInferred, true)
        XCTAssertEqual(atR11.value?.authOk, true)
        XCTAssertEqual(w.trace.count(prefix: "wizard: connect"), 4, "R5, R7, the probe after the lost install, R12")
    }

    /// The ring stores the key and its acknowledgement is lost with the link still up: the probe runs on the
    /// same link, answers `KEYED`, and the pairing goes on.
    func testASilentInstallIsProbedOnTheSameLink() {
        let w = PairingWorld()
        w.ring.installMode = { _ in .silent }
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.ring.installs, 1)
        XCTAssertEqual(w.ring.probes, 3)
        XCTAssertEqual(w.trace.count(prefix: "wizard: connect"), 3, "no extra connection")
        XCTAssertEqual(w.ring.key, w.key)
    }

    /// The install frame never arrives (no reply, the link stays up): the probe says the ring is still reset,
    /// so R8 runs again and a second install is sent.
    func testAnInstallThatNeverArrivedIsSentAgainAfterR8() {
        let w = PairingWorld()
        w.ring.installMode = { n in n == 1 ? .ignore : .ack }
        let atR11 = Box<WizardState?>(nil)
        let base = w.owner.onShow
        w.owner.onShow = { step in
            base?(step)
            if step == .r11 { atR11.value = w.wizard }
        }
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.ring.installs, 2)
        XCTAssertEqual(w.ring.probes, 4, "R6, R8, the probe after the silence, R8 again")
        XCTAssertEqual(atR11.value?.installAttempts, 2)
        XCTAssertEqual(atR11.value?.installAckInferred, false)
        XCTAssertEqual(w.owner.shown.filter { $0 == .r8 }.count, 2)
    }

    /// Two installs that never arrive: the wizard stops and never sends a third, also on the next run, until
    /// "Start over" (which goes back to R5).
    func testTwoInstallsThatNeverArriveStopWithNoThirdUntilStartOver() {
        let w = PairingWorld()
        w.ring.installMode = { n in n <= 2 ? .ignore : .ack }
        XCTAssertEqual(w.run(), .stopped(at: .r9, reason: PairingFlow.twoInstallsText))
        XCTAssertEqual(w.ring.installs, 2)
        XCTAssertEqual(w.wizard?.installAttempts, 2)
        XCTAssertEqual(w.wizard?.installState, .unknown)

        XCTAssertEqual(w.run(), .stopped(at: .r9, reason: PairingFlow.twoInstallsText))
        XCTAssertEqual(w.ring.installs, 2, "no third install")
        w.relaunch()
        XCTAssertEqual(w.run(), .stopped(at: .r9, reason: PairingFlow.twoInstallsText))
        XCTAssertEqual(w.ring.installs, 2, "no third install after a relaunch")

        XCTAssertNoThrow(try w.flow.startOver())
        XCTAssertEqual(w.wizard?.installAttempts, 0)
        XCTAssertEqual(w.wizard?.ownerResetConfirmed, true, "back to R5, not R2")
        let from = w.owner.shown.count
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.ring.installs, 3)
        XCTAssertEqual(w.shown(from: from).first, .r5)
    }

    /// The link drops before the install reaches the ring: reconnect, the probe says reset, R8 and a second
    /// install run on that new link.
    func testALinkLostBeforeTheInstallArrivedReconnectsAndInstallsAgain() {
        let w = PairingWorld()
        w.ring.installMode = { n in n == 1 ? .dropWithoutStoring : .ack }
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.ring.installs, 2)
        XCTAssertEqual(w.trace.count(prefix: "wizard: connect"), 4)
        XCTAssertEqual(w.ring.key, w.key)
    }

    /// After a lost install a probe that is no evidence of a reset (`BAT` without `KEYED_PROBE_REPLY` .refused,
    /// or an unknown reply) stops, shows the bytes, and sends nothing more.
    func testAnUnreadableProbeAfterALostInstallStops() {
        let cases: [(String, WizRing.ProbeAnswer, String)] = [
            ("battery", .battery, "0d 06 50"),
            ("other", .bytes([0x77, 0x02, 0x01, 0x02]), "77 02 01 02"),
        ]
        for reply in [KeyedProbeReply.unknown, .battery] {
            for (kind, answer, bytes) in cases {
                let name = "\(reply) \(kind)"
                let w = PairingWorld()
                w.ring.installMode = { _ in .dropWithoutStoring }
                w.ring.probeAnswer = { n in n == 3 ? answer : nil }
                w.keyedProbeReply = reply   // WP-P B: a new reset part refuses both, so only the flow past R2 has it
                w.crash(at: .r5)
                guard case .stopped(.r9, let reason) = w.run() else {
                    XCTFail(name)
                    continue
                }
                XCTAssertTrue(reason.contains(bytes), "\(name): \(reason)")
                XCTAssertEqual(w.ring.installs, 1, name)
                XCTAssertEqual(w.ring.auths, 0, name)
                XCTAssertEqual(w.ring.probes, 3, name)
                XCTAssertEqual(w.writes().last, Frames.probe, "\(name): nothing after the probe")
            }
        }
    }

    /// Evidence B also allows the second install, after a silent first one or a lost link.
    func testEvidenceBAllowsASecondInstall() {
        for first in [WizRing.InstallMode.ignore, .dropWithoutStoring] {
            let w = PairingWorld(keyedProbeReply: .refused)
            w.ring.resetProbe = .battery
            w.ring.installMode = { n in n == 1 ? first : .ack }
            XCTAssertEqual(w.run(), .finished, "\(first)")
            XCTAssertEqual(w.ring.installs, 2, "\(first)")
            XCTAssertEqual(w.ring.key, w.key, "\(first)")
        }
    }

    /// Review m3: the acknowledgement comes 10 ms after R9's 5 s, while the probe after the silence waits on
    /// the same link. A 0x25 frame is not a reply to the probe: it is ignored, the probe's own reply says
    /// `KEYED`, the acknowledgement is inferred and the pairing finishes in the same run.
    func testALateAcknowledgementIsNotTakenAsTheProbesReply() {
        let w = PairingWorld()
        w.ring.onWrite = { [unowned ring = w.ring] bytes in
            ring.latencyMs = bytes.count == 18 && bytes.starts(with: Frames.installPrefix) ? PairingFlow.installTimeoutMs + 10 : 20
        }
        let atR11 = Box<WizardState?>(nil)
        let base = w.owner.onShow
        w.owner.onShow = { step in
            base?(step)
            if step == .r11 { atR11.value = w.wizard }
        }
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.ring.installs, 1)
        XCTAssertEqual(w.ring.probes, 3, "R6, R8, and the probe after the silence")
        XCTAssertEqual(atR11.value?.installAckInferred, true, "the probe decided")
        XCTAssertEqual(w.log.count(containing: "R9 probe after a lost install: keyed"), 1)
        XCTAssertEqual(w.trace.count(prefix: "wizard: connect"), 3, "no extra connection")
    }

    /// Review m4: a 0x25 frame whose status is 00 but whose length is not 1 (`25 02 00 00`), or with no status
    /// byte (`25 00`), is not a refusal: the install is "unknown" and the probe decides. Here it says the
    /// ring is still reset, so R8 runs again and the second install is acknowledged.
    func testA25FrameWithStatus00OfAnotherLengthIsUnknownAndTheProbeDecides() {
        let cases: [(String, [UInt8])] = [("25 02 00 00", [0x25, 0x02, 0x00, 0x00]), ("25 00", [0x25, 0x00])]
        for (name, reply) in cases {
            let w = PairingWorld()
            w.ring.installMode = { n in n == 1 ? .frame(reply) : .ack }
            let afterFirst = Box<WizardState?>(nil)
            let base = w.owner.onShow
            w.owner.onShow = { step in
                base?(step)
                if step == .r8, w.ring.installs == 1 { afterFirst.value = w.wizard }
            }
            XCTAssertEqual(w.run(), .finished, name)
            XCTAssertEqual(afterFirst.value?.installState, .unknown, name)
            XCTAssertEqual(w.ring.installs, 2, name)
            XCTAssertEqual(w.ring.probes, 4, "\(name): R6, R8, the probe after the reply, R8 again")
            XCTAssertEqual(w.log.count(containing: "R9 install refused"), 0, name)
            XCTAssertEqual(w.ring.key, w.key, name)
        }
    }

    // MARK: A refused install

    /// A 0x25 frame with a status other than 00, or `2f 02 2f xx`, is a refusal: `install_state` "refused", no
    /// authentication, then or after a relaunch. The only install, refused outright (`25 01 xx`, `2f 02 2f xx`):
    /// wizard-1's stop; a refusal of another shape keeps §3.2's text (the review).
    func testARefusedInstallStopsWithNoAuthenticationAlsoAfterARelaunch() {
        let outright = PairingWorld.everyInstallRefusedStop, other = PairingFlow.refusedCause + " " + PairingFlow.flagText
        let cases: [(String, WizRing.InstallMode, String)] = [
            ("25 01 01", .status(0x01), outright),
            ("25 01 02", .status(0x02), outright),
            ("25 02 01 00", .frame([0x25, 0x02, 0x01, 0x00]), other),
            ("2f 02 2f 03", .frame([0x2f, 0x02, 0x2f, 0x03]), outright),
        ]
        for (name, mode, text) in cases {
            let w = PairingWorld()
            w.ring.installMode = { _ in mode }
            XCTAssertEqual(w.run(), .stopped(at: .r9, reason: text), name)
            XCTAssertEqual(w.wizard?.installState, .refused, name)
            XCTAssertEqual(w.wizard?.installAttempts, 1, name)
            XCTAssertEqual(w.ring.writes.auths, 0, name)
            XCTAssertFalse(w.ring.writes.contains(Frames.nonce), "\(name): no nonce request")
            let calls = w.ring.totalCalls
            w.relaunch()
            XCTAssertEqual(w.run(), .stopped(at: .r9, reason: text), name)
            XCTAssertEqual(w.ring.totalCalls, calls, "\(name): the ring is not touched again")
            XCTAssertNil(w.state.syncLatch, name)
        }
    }

    // MARK: R10

    /// No result to the authentication block: the first stops at R10 and the next run retries R10 on its own
    /// connection; a second in a row latches. The install stays "acked", so "Start over" is refused.
    func testR10WithoutAResultStopsOnceAndLatchesTheSecondTime() {
        let w = PairingWorld()
        w.ring.authMode = { _ in .silence }
        guard case .stopped(.r10, _) = w.run() else { return XCTFail() }
        XCTAssertEqual(w.ring.auths, 1)
        XCTAssertEqual(w.wizard?.installState, .acked)
        XCTAssertEqual(w.wizard?.authOk, false)
        XCTAssertNil(w.state.syncLatch)

        let from = w.owner.shown.count
        XCTAssertEqual(w.run(), .latched(reason: "authentication failed twice without a result"))
        XCTAssertEqual(w.shown(from: from), [.r10])
        XCTAssertEqual(w.ring.auths, 2)
        XCTAssertEqual(w.ring.installs, 1)
        XCTAssertEqual(w.wizard?.installState, .acked)
        XCTAssertNotNil(w.state.syncLatch)
        XCTAssertThrowsError(try w.flow.startOver())
    }

    /// A lost link during R10 counts as no result; a 00 on the retry clears the count and the pairing finishes.
    func testR10LinkLostOnceThenRetriedFinishes() {
        let w = PairingWorld()
        w.ring.authMode = { n in n == 1 ? .drop : .normal }
        guard case .stopped(.r10, _) = w.run() else { return XCTFail() }
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.ring.installs, 1)
        XCTAssertNil(w.state.syncLatch)
    }

    /// Review MR15: a 00 clears the count of authentications without a result. A silent R10, a Retry whose R10
    /// answers 00, then a silent R12: the count is one again, so R12 stops for Retry and nothing latches.
    func testA00ClearsTheCountOfAuthenticationsWithoutAResult() {
        let w = PairingWorld()
        w.ring.authMode = { n in n == 1 || n == 3 ? .silence : .normal }
        guard case .stopped(.r10, _) = w.run() else { return XCTFail() }
        XCTAssertEqual(w.run(), .stopped(at: .r12, reason: PairingFlow.reconnectFailureText))
        XCTAssertNil(w.state.syncLatch)
        XCTAssertEqual(w.ring.auths, 3)
        XCTAssertEqual(w.run(), .finished)
    }

    // MARK: The nonce request refused, and the persisted no-result count (amendment 22 items 3 and 4)

    /// a22 item 3, the review's R8 schedule: the install is acknowledged but the nonce request is answered
    /// `2f 02 2f 02`. That counts like a result other than 00: latch and "refused" at the first run, no block,
    /// and `auth_no_result` unchanged. After `clearLatch` "Start over" is allowed and, with the flag kept
    /// (02, amendment 28 §4.4), leads to R5 (amendment 28 §1.1 on U:51).
    func testANonceRequestRefusedAtR10LatchesAndRefusesTheInstall() throws {
        let w = PairingWorld()
        w.ring.nonceAnswer = { $0 == 1 ? .status(0x02) : nil }
        XCTAssertEqual(w.run(), .latched(reason: "the ring refused the nonce request (2f 02 2f 02)"))
        XCTAssertEqual(w.wizard?.installState, .refused)
        XCTAssertEqual(w.wizard?.authNoResult, 0)
        XCTAssertEqual(w.ring.auths, 0, "no block")
        XCTAssertEqual(w.notifier.kinds, ["sync_latch"])
        try w.store.clearLatch()
        XCTAssertNoThrow(try w.flow.startOver())
        XCTAssertEqual(w.wizard?.ownerResetConfirmed, true, "back to R5")
        XCTAssertEqual(w.wizard?.installState, InstallState.none)
    }

    /// a22 item 3: the same refusal at R12 latches and leaves the install "acked"; at R13 (resumed) too.
    func testANonceRequestRefusedAtR12OrR13LatchesOnly() {
        for (step, n) in [(PairingStep.r12, 2), (.r13, 3)] {
            let w = PairingWorld()
            if step == .r13 { w.crash(at: .r14) }   // R13 resumed: its own connection and authentication
            w.ring.nonceAnswer = { $0 == n ? .status(0x05) : nil }
            XCTAssertEqual(w.run(), .latched(reason: "the ring refused the nonce request (2f 02 2f 05)"), "\(step)")
            XCTAssertEqual(w.wizard?.installState, .acked, "\(step)")
            XCTAssertEqual(w.log.count(containing: "latched at \(step.rawValue)"), 1, "\(step)")
        }
    }

    /// The Project Agent's ruling on a22 item 3: `2f 02 2f 00`, or a reply of another length, to the nonce
    /// request counts as an authentication without a result, with no block sent: one stops (`auth_no_result`
    /// 1, persisted), and a second across a relaunch latches; one followed by a 00 does not latch.
    func testANonceRequestAnswered2f022f00OrAnotherLengthCountsAsNoResult() {
        let replies: [(String, WizRing.ProbeAnswer)] = [("2f 02 2f 00", .status(0x00)),
                                                         ("another length", .bytes([0x2f, 0x05, 0x2c, 1, 2, 3, 4]))]
        for (name, reply) in replies {
            let w = PairingWorld()
            w.ring.nonceAnswer = { $0 <= 2 ? reply : nil }
            guard case .stopped(.r10, _) = w.run() else { return XCTFail(name) }
            XCTAssertNil(w.state.syncLatch, name)
            XCTAssertEqual(w.wizard?.authNoResult, 1, name)
            w.relaunch()
            XCTAssertEqual(w.run(), .latched(reason: "authentication failed twice without a result"), name)
            XCTAssertEqual(w.wizard?.authNoResult, 0, "\(name): back to 0 with the latch")
            XCTAssertEqual(w.wizard?.installState, .acked, name)
            XCTAssertEqual(w.ring.auths, 0, "\(name): no block")

            let v = PairingWorld()
            v.ring.nonceAnswer = { $0 == 1 ? reply : nil }
            guard case .stopped(.r10, _) = v.run() else { return XCTFail(name) }
            v.relaunch()
            XCTAssertEqual(v.run(), .finished, name)
            XCTAssertNil(v.state.syncLatch, name)
        }
    }

    /// a22 item 4: one authentication without a result, a relaunch, a second one: latch. A 00 between them:
    /// no latch.
    func testTheNoResultCountSurvivesARelaunch() {
        let w = PairingWorld()
        w.ring.authMode = { _ in .silence }
        guard case .stopped(.r10, _) = w.run() else { return XCTFail() }
        XCTAssertEqual(w.wizard?.authNoResult, 1)
        w.relaunch()
        XCTAssertEqual(w.run(), .latched(reason: "authentication failed twice without a result"))
        XCTAssertEqual(w.ring.auths, 2)

        let v = PairingWorld()
        v.ring.authMode = { n in n == 1 || n == 3 ? .silence : .normal }   // R10, R10 again (00), R12
        guard case .stopped(.r10, _) = v.run() else { return XCTFail() }
        v.relaunch()
        XCTAssertEqual(v.run(), .stopped(at: .r12, reason: PairingFlow.reconnectFailureText))
        XCTAssertEqual(v.wizard?.authNoResult, 1, "the 00 at R10 reset it; R12 counted one")
        v.relaunch()
        XCTAssertEqual(v.run(), .finished)
        XCTAssertNil(v.state.syncLatch)
    }

    /// a22 item 4: nothing else resets the count: not a result other than 00 (here a refused nonce request),
    /// not `clearLatch`, not "Start over", not a relaunch.
    func testOnlyA00OrTheLatchResetsTheNoResultCount() throws {
        let w = PairingWorld()
        w.ring.authMode = { $0 == 1 ? .silence : .normal }
        w.ring.nonceAnswer = { $0 == 2 ? .status(0x02) : nil }
        guard case .stopped(.r10, _) = w.run() else { return XCTFail() }
        XCTAssertEqual(w.wizard?.authNoResult, 1)
        XCTAssertEqual(w.run(), .latched(reason: "the ring refused the nonce request (2f 02 2f 02)"))
        XCTAssertEqual(w.wizard?.authNoResult, 1)
        try w.store.clearLatch()
        XCTAssertEqual(w.wizard?.authNoResult, 1)
        try w.flow.startOver()
        XCTAssertEqual(w.wizard?.authNoResult, 1)
        w.relaunch()
        XCTAssertEqual(w.wizard?.authNoResult, 1)
    }

    /// a22 item 4: a wizard record written without `auth_no_result` decodes with 0.
    func testAWizardRecordWithoutTheCountDecodesWithZero() throws {
        let w = PairingWorld()
        w.owner.script["confirmReset"] = [.no]
        guard case .stopped(.r2, _) = w.run() else { return XCTFail() }
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(w.wizard)) as? [String: Any])
        XCTAssertNotNil(json.removeValue(forKey: "auth_no_result"))
        let decoded = try JSONDecoder().decode(WizardState.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(decoded.authNoResult, 0)
        var stored = w.wizard
        stored?.resetPage?.mono = nil   // never stored (the ruling of 2026-12-17)
        XCTAssertEqual(decoded, stored)
    }

    /// Another result than 00 at R10 latches and refuses the install, so nothing authenticates again.
    func testR10WithAnotherResultLatchesAndRefusesTheInstall() {
        let w = PairingWorld()
        w.ring.authMode = { _ in .result(0x02) }
        XCTAssertEqual(w.run(), .latched(reason: "authentication refused (result 02)"))
        XCTAssertEqual(w.wizard?.installState, .refused)
        XCTAssertEqual(w.ring.auths, 1)
        XCTAssertEqual(w.notifier.kinds, ["sync_latch"])
    }

    // MARK: Guard refusals and the latch

    /// A frame the Allowlist refuses is never written and sets the latch (G3): a command it does not know at
    /// R13, and an install of a key whose hash is not the wizard's `key_sha256`.
    func testAGuardRefusalLatchesAndTheFrameIsNotWritten() {
        let other: [UInt8] = Array(repeating: 0x11, count: 16)
        let cases: [(String, @Sendable (Command) -> [UInt8], PairingStep)] = [
            ("unknown frame at R13", { c in c == .daytimeHeartRateAuto ? [0x2f, 0x01, 0x99] : c.encoded() }, .r13),
            ("another key at R9", { c in if case .installKey = c { return Command.installKey(other).encoded() }; return c.encoded() }, .r9),
        ]
        for (name, encode, step) in cases {
            let w = PairingWorld()
            w.flow.sender.encode = encode
            XCTAssertEqual(w.run(), .latched(reason: "guard refused a frame"), name)
            XCTAssertNotNil(w.state.syncLatch, name)
            XCTAssertFalse(w.ring.writes.contains([0x2f, 0x01, 0x99]), name)
            XCTAssertFalse(w.ring.writes.contains(Command.installKey(other).encoded()), name)
            XCTAssertEqual(w.owner.shown.last, step, name)
            let calls = w.ring.totalCalls
            XCTAssertEqual(w.run(), .latched(reason: "guard refused a frame"), name)
            XCTAssertEqual(w.ring.totalCalls, calls, "\(name): the latch keeps the wizard off the ring")
        }
    }

    /// Review MR02b: the wizard's send context carries `install_state` as committed. While the install is
    /// "unknown" (a silent install) the Allowlist refuses an authentication frame: here the probe after the
    /// silence is encoded as one. It is never written, and the refusal latches.
    func testAnAuthenticationFrameWhileTheInstallIsUnknownIsRefused() {
        let w = PairingWorld()
        w.ring.installMode = { _ in .silent }
        let batteries = Box(0)
        let block = Command.authenticate(block: Array(repeating: 0x33, count: 16)).encoded()
        w.flow.sender.encode = { c in
            guard c == .battery else { return c.encoded() }
            batteries.value += 1
            return batteries.value == 3 ? block : c.encoded()   // R6, R8, then the probe after the silence
        }
        XCTAssertEqual(w.run(), .latched(reason: "guard refused a frame"))
        XCTAssertEqual(w.wizard?.installState, .unknown)
        XCTAssertEqual(w.ring.writes.auths, 0)
        XCTAssertEqual(w.ring.probes, 2)
        XCTAssertEqual(w.owner.shown.last, .r9)
    }

    /// After authentication a `2f 02 2f xx` refusal latches (R13), as does a refused battery read at R12.
    func testARefusalAfterAuthenticationLatches() {
        let w = PairingWorld()
        w.ring.refuseAfterAuth = { $0 == Frames.daytimeHR ? 0x05 : nil }
        XCTAssertEqual(w.run(), .latched(reason: "the ring refused a command (2f 02 2f 05)"))
        XCTAssertEqual(w.owner.shown.last, .r13)
        XCTAssertNotNil(w.state.rings[w.serial], "R12 had created the entry")

        let v = PairingWorld()
        v.ring.batteryAfterAuth = .status(0x05)
        XCTAssertEqual(v.run(), .latched(reason: "the ring refused a command (2f 02 2f 05)"))
        XCTAssertEqual(v.owner.shown.last, .r12)
        XCTAssertNil(v.state.rings[v.serial], "R12 did not pass")
    }

    /// With the latch set the wizard opens no connection; at R16 it does not start the engine.
    func testTheLatchKeepsTheWizardOffTheRing() {
        let w = PairingWorld()
        try! w.store.update { $0.syncLatch = Pause(reason: "earlier", atMs: 1) }
        XCTAssertEqual(w.run(), .latched(reason: "earlier"))
        XCTAssertEqual(w.ring.totalCalls, 0)
        XCTAssertEqual(w.owner.shown.last, .r5)

        let v = PairingWorld()
        let base = v.owner.onShow
        v.owner.onShow = { step in
            base?(step)
            if step == .r15 { try! v.store.update { $0.syncLatch = Pause(reason: "meanwhile", atMs: 1) } }
        }
        XCTAssertEqual(v.run(), .latched(reason: "meanwhile"))
        XCTAssertEqual(v.engineTransport.calls, 0, "no R16 session")
        XCTAssertEqual(v.owner.shown.last, .r15)
    }

    // MARK: R12

    /// R12's connect fails: the page says so in the design's words, no entry is created, "Start over" is refused,
    /// and "Retry" resumes at R12 and finishes.
    func testR12ConnectFailureShowsTheTextAndRetryResumesAtR12() {
        let w = PairingWorld()
        w.ring.connectFails = { $0 == 3 }
        XCTAssertEqual(w.run(), .stopped(at: .r12, reason: PairingFlow.reconnectFailureText))
        XCTAssertNil(w.state.rings[w.serial])
        let before = w.wizard
        XCTAssertEqual(before?.authOk, true)
        XCTAssertEqual(before?.verifiedReported, true)
        XCTAssertEqual(before?.reconnectOk, false)
        XCTAssertThrowsError(try w.flow.startOver()) { XCTAssertEqual($0 as? GuardError, .notAllowed) }
        XCTAssertEqual(w.wizard, before, "a refused Start over changes nothing")

        let from = w.owner.shown.count
        XCTAssertEqual(w.run(), .finished)
        XCTAssertEqual(w.shown(from: from), [.r12, .r13, .r14, .r15, .r16, .r17])
        XCTAssertEqual(w.ring.installs, 1)
    }

    /// The link drops while R12 holds it for 30 s: the reconnect test fails with the same text; Retry finishes.
    func testR12LinkLostDuringTheHoldFails() {
        let w = PairingWorld()
        w.ring.dropAfterOpen = { $0 == 3 ? 10_000 : nil }
        XCTAssertEqual(w.run(), .stopped(at: .r12, reason: PairingFlow.reconnectFailureText))
        XCTAssertNil(w.state.rings[w.serial])
        XCTAssertEqual(w.wizard?.reconnectOk, false)
        XCTAssertEqual(w.run(), .finished)
    }

    /// Review MR17: R12 needs a battery reply it can read. `2f 02 2f 00` (no refusal, no battery) or a 0x0d
    /// frame too short to read fails the reconnect test: no entry, no latch; Retry finishes.
    func testR12NeedsABatteryReplyItCanRead() {
        let cases: [(String, WizRing.ProbeAnswer)] = [("2f 02 2f 00", .status(0x00)), ("0d 02 50 00", .bytes([0x0d, 0x02, 0x50, 0x00]))]
        for (name, answer) in cases {
            let w = PairingWorld()
            w.ring.batteryAfterAuth = answer
            XCTAssertEqual(w.run(), .stopped(at: .r12, reason: PairingFlow.reconnectFailureText), name)
            XCTAssertNil(w.state.rings[w.serial], name)
            XCTAssertNil(w.state.syncLatch, name)
            XCTAssertEqual(w.wizard?.reconnectOk, false, name)
            w.ring.batteryAfterAuth = .battery
            XCTAssertEqual(w.run(), .finished, name)
        }
    }

    /// R12's authentication with a result other than 00 latches but does not refuse the install (it was proven
    /// at R10).
    func testR12AuthenticationRefusedLatches() {
        let w = PairingWorld()
        w.ring.authMode = { $0 == 2 ? .result(0x01) : .normal }
        XCTAssertEqual(w.run(), .latched(reason: "authentication refused (result 01)"))
        XCTAssertEqual(w.wizard?.installState, .acked)
        XCTAssertNil(w.state.rings[w.serial])
    }

    /// A second `run` while one runs returns at once and leaves the gate as it was.
    func testASecondRunWhileOneRunsReturnsAtOnce() {
        let w = PairingWorld()
        w.owner.holdMs[.r7] = 60_000
        let first = w.start()
        XCTAssertTrue(w.advance(until: { w.owner.shown.last == .r7 }))
        XCTAssertTrue(w.gate.pairingActive)
        let flow = w.flow, serial = w.serial
        let second = w.sim.run { await flow.run(serial: serial) }
        guard case .stopped(.p1, let reason)? = second else { return XCTFail("\(String(describing: second))") }
        XCTAssertTrue(reason.contains("already running"))
        XCTAssertTrue(w.advance(until: { first.value != nil }))
        XCTAssertEqual(first.value, .finished)
        w.checkAfterRun()
    }
}
