// The WP6d reviewer's regression test (testR13DoesNotShowConnectionFailureFromBackgroundCleanup), copied
// from the reviewer's own DeltaPairingIntegrationTests.swift; main's names needed no change.

import Foundation
import XCTest
@testable import OuraRing
@testable import RingCore

private struct DeltaUnusedServer: ServerAPI {
    private func unused() -> ServerError { ServerError(status: nil, code: "review-unused", retryAfter: nil) }
    func status() async throws -> ServerStatus { throw unused() }
    func ring(serial: String) async throws -> RingInfo? { throw unused() }
    func escrowKey(serial: String, keyHex: String) async throws { throw unused() }
    func markKeyVerified(serial: String, keySha256: String, offlineCopyConfirmed: Bool, checkOnly: Bool) async throws { throw unused() }
    func register(serial: String, hardwareId: String?, firmware: String?, bootloader: String?, api: String?, tz: String, utcOffsetSeconds: Int,
                  startHintMs: UInt64?, cleanBeforeMs: UInt64?, phoneNowMs: UInt64) async throws -> RingInfo { throw unused() }
}
private struct DeltaSilentOwner: OwnerPrompt {
    func ask(_ question: OwnerQuestion) async -> OwnerAnswer { .cancelled }
    func show(step: PairingStep, message: String) async {}
}
final class DeltaPairingIntegrationTests: XCTestCase {
    func testR13DoesNotShowConnectionFailureFromBackgroundCleanup() async throws {
        let w = try BackgroundWorld(), id = BackgroundLinksTests.ringA, serial = "RINGA"
        try w.addRing(serial, ok: false)
        try w.store.update { s in
            s.rings[serial]?.peripheralId = id
            s.wizard = WizardState(serial: serial, part: "reset", keySha256: nil,
                escrowConfirmed: true, offlineCopyConfirmed: true, ownerResetConfirmed: true,
                peripheralId: id, hardwareId: nil, firmware: nil, bootloader: nil, api: nil,
                promptSeen: true, probeClass: nil, bondProven: true, resetEvidence: nil,
                installState: .acked, installAttempts: 1, installAckInferred: false,
                authOk: true, verifiedReported: true, reconnectOk: true, bundlingApproved: false)
        }
        let log = PausingLog(), driver = FakeDriver()
        let links = BLERingLinks(central: BLECentral(driver: driver), log: log)
        let coordinator = BackgroundCoordinator(state: w.store, gate: w.gate, links: links, clock: w.clock,
                                               log: log, sessions: { _ in nil }, wake: w.timers.wake)
        links.report(to: coordinator)
        let transport = links.transport(serial: serial, peripheralId: id)
        let flow = PairingFlow(transport: transport, cipher: AESCipher(), digest: CryptoKitDigest(), clock: SystemClock(),
                              zone: TestZone(), server: DeltaUnusedServer(), keys: w.keys, owner: DeltaSilentOwner(),
                              state: w.store, drain: w.session(serial) as! DrainEngine, notifier: SilentNotifier(),
                              log: log, gate: w.gate, keyedProbeReply: .refused)
        coordinator.start()
        await waitUntil("background connection starts") { driver.starts.count == 1 }
        driver.emit(.ready(peripheralId: id))
        XCTAssertEqual(log.entered.wait(timeout: .now() + 5), .success)
        let done = Flag()
        let run = Task { let result = await flow.run(serial: serial); done.set(); return result }
        let responder = Task {
            while !done.isSet && driver.starts.count < 2 { await Task.yield() }
            if driver.starts.count >= 2 { driver.emit(.ready(peripheralId: id)) }
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        log.resume.signal()
        let result = await run.value
        await responder.value
        if case .stopped(at: .r13, reason: let reason) = result, reason.contains("could not connect") {
            XCTFail("REAL PAIRING OUTCOME: \(reason); driver starts=\(driver.starts.count), no automatic retry")
        }
        await waitUntil("old cleanup completes") { log.all.contains("background: stale connect ended") }
        links.cancel(serial: serial)
    }
}
