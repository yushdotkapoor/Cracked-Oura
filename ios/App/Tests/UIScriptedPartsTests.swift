// Review item 12: the debug build's `-scriptedFakes` parts (Sources/UI/Debug). Without the argument the app
// runs on the live parts; with it, on the scripted ring and server, through the app's own wiring (AppServices,
// AppScreens, the central and its transports), and a pairing reaches every page of G1 without the Keychain,
// the app's directory, Bluetooth or the network.

import Foundation
import XCTest
@testable import OuraRing
@testable import RingCore

final class UIScriptedPartsTests: XCTestCase {
    func testWithoutTheArgumentTheLivePartsAreChosen() {
        XCTAssertEqual(AppPartsChoice.from([]), .live)
        XCTAssertEqual(AppPartsChoice.from(["/path/OuraRing"]), .live)
        XCTAssertEqual(AppPartsChoice.from(["/path/OuraRing", "-scriptedFakesX", "scriptedFakes"]), .live)
        XCTAssertEqual(AppPartsChoice.from(["/path/OuraRing", "-scriptedFakes"]), .scripted)
    }

    /// The scheme's run: Start with RING0001 on the wizard's screen, the owner's default answers, and the app's
    /// own services and screens over the scripted parts.
    func testTheScriptedPartsReachEveryG1Page() throws {
        guard SimExecutor.isAvailable else { throw XCTSkip("the simulation needs TaskExecutor (iOS 18, macOS 15)") }
        PairingFlow.processEnded()
        let root = NSTemporaryDirectory() + "ouraring-scripted-" + UUID().uuidString.lowercased()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let executor = SimExecutor(), clock = SimClock(nowMs: WizardWorld.start), log = RecordingLog()
        let fakes = try ScriptedFakes(root: root, clock: clock, log: log, run: { executor.start($0) })
        XCTAssertTrue(fakes.parts.directory.hasPrefix(root), "a temporary directory, not the app's")
        XCTAssertTrue(fakes.parts.accounts is MemoryKeychain)
        XCTAssertTrue(fakes.parts.identities is MemoryIdentities)
        XCTAssertTrue(fakes.parts.connections is NoConnections)
        let services = AppServices(fakes.parts)
        let screens = fakes.screens(services: services, pkcs12: FakePKCS12(passphrase: "unused", identity: FakeIdentity(certificateDER: [0x30])))
        let model = screens.wizard
        let seen = SeenPages()
        model.onChange { [unowned model] in seen.note(model.page) }

        var groups: [String] = []
        let done = ResultFlag()
        executor.start {
            await model.perform(.start, text: ScriptedFakes.serial)
            done.set()
        }
        for _ in 0 ..< 2_000_000 {
            executor.runUntilIdle()
            let page = model.page
            seen.note(page)
            if done.isSet { break }
            if page.kind == .question {
                if case .keyGroups(let shown) = page.entry { groups = shown }
                let (action, text) = try XCTUnwrap(WizardWorld.defaultAnswer(page, groups: groups))
                executor.start { await model.perform(action, questionId: page.questionId, text: text) }
                continue
            }
            guard clock.advance() else { break }
        }
        let pages = seen.pages
        XCTAssertTrue(done.isSet, "the run never ended: \(pages.last.map { "\($0)" } ?? "-")")
        XCTAssertEqual(model.page.kind, .finished, "\(model.page)")
        let steps = pages.compactMap { [.working, .question, .waiting].contains($0.kind) ? $0.step : nil }
            .reduce(into: [PairingStep]()) { if $0.last != $1 { $0.append($1) } }
        XCTAssertEqual(steps.filter { $0 != .syncWait }, WizardPagesTests.g1, "each page of G1 once, in order")
        // The ring, the server and the state are the scripted ones.
        let state = try services.state.read()
        XCTAssertEqual(state.rings[ScriptedFakes.serial]?.peripheralId, ScriptedRingDriver.peripheralId)
        XCTAssertNil(state.wizard)
        XCTAssertEqual(fakes.server.rings[ScriptedFakes.serial]?.state, "registered")
        XCTAssertTrue(fakes.ring.writes.count > 10, "the flow ran over the scripted Bluetooth driver")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root + "/Ring/state.json"))
    }

    /// Every page the model offered, in order.
    private final class SeenPages: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [WizardPage] = []
        var pages: [WizardPage] { lock.withLock { all } }
        func note(_ page: WizardPage) { lock.withLock { if all.last != page { all.append(page) } } }
    }

    /// The debug app's clock moves with the phone's time and fires what falls due; `advance(upTo:)` fires
    /// nothing later than its limit.
    func testTheScriptedClockMovesInRealTime() async {
        let clock = SimClock(nowMs: 1_000)
        let fired = ResultFlag()
        clock.schedule(afterMs: 50) { fired.set() }
        XCTAssertFalse(clock.advance(upTo: 1_049))
        XCTAssertFalse(fired.isSet)
        let running = clock.runInRealTime(everyMs: 5)
        await clock.sleep(ms: 100)
        XCTAssertTrue(fired.isSet)
        XCTAssertGreaterThanOrEqual(clock.nowMs(), 1_100)
        running.cancel()
        await running.value
    }
}
