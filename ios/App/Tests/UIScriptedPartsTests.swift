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
        #if DEBUG
        XCTAssertEqual(AppPartsChoice.from(["/path/OuraRing", "-scriptedFakes"]), .scripted)
        #else
        XCTAssertEqual(AppPartsChoice.from(["/path/OuraRing", "-scriptedFakes"]), .live, "a release build ignores it")
        #endif
    }

    #if DEBUG   // the scripted fakes (Sources/UI/Debug) exist in debug builds only (review item 18)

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
        let start = try XCTUnwrap(model.page.button(.start))
        executor.start {
            await model.perform(start, text: ScriptedFakes.serial)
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
                let button = try XCTUnwrap(page.button(action))
                executor.start { await model.perform(button, text: text) }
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

    /// The detail bodies are the backend's captured files, byte for byte, so that a new capture cannot leave them behind.
    func testTheScriptedDetailBodiesAreTheCapturedFiles() throws {
        for (name, text) in [("night", ScriptedDetailBodies.night), ("week", ScriptedDetailBodies.week),
                             ("metrics", ScriptedDetailBodies.metrics), ("metric", ScriptedDetailBodies.metric)] {
            XCTAssertEqual(Array(text.utf8), try DashboardDetailPagesTests.fixture(name + "_export_only"), name)
        }
    }

    /// Today over the scripted facade, with no server: locked, unlocked by any owner, three days, and every kind
    /// of section with the fields the backend's captured page has.
    func testTheScriptedPartsShowTheDashboard() async throws {
        let root = NSTemporaryDirectory() + "ouraring-scripted-" + UUID().uuidString.lowercased()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let log = RecordingLog()
        let model = try ScriptedFakes(root: root, clock: SimClock(nowMs: WizardWorld.start), log: log, run: { _ in }).dashboard
        await model.refresh()
        XCTAssertEqual(model.state, .locked)
        await model.unlock()
        for (index, day) in ScriptedDashboardServer.days.enumerated().reversed() {
            guard case .loaded(let page) = model.state else { return XCTFail("\(model.state)") }
            XCTAssertEqual(page.day.text, day)
            try DashboardSectionsTests.check(Array(ScriptedDashboardServer.page(index).utf8), day)
            XCTAssertEqual(page.sections.map(\.kind), DashboardSectionsTests.known + ["from_a_newer_server"])
            await model.previousDay()
        }
        XCTAssertNil(model.day.previous)
        XCTAssertEqual(log.lines.count, 3)
        // "Get access" over the scripted server: one code is granted.
        let fresh = DashboardModel(server: ScriptedDashboardServer(log: log), tokens: MemoryDashboardTokens(), clock: SimClock(nowMs: WizardWorld.start))
        await fresh.refresh()
        XCTAssertEqual(fresh.state, .noAccess(device: "iphone"))
        for (code, expected) in [("WXYZ-2345", DashboardState.accessFailed(.notGranted)), (ScriptedDashboardServer.code, .locked)] {
            fresh.getAccess()
            await fresh.submit(code)
            XCTAssertEqual(fresh.state, expected)
        }
        // The scripted page's fields are the server's.
        func shapes(_ body: [UInt8]) throws -> [String: Set<String>] {
            var found: [String: Set<String>] = [:]
            func walk(_ json: Any, _ path: String) {
                if let object = json as? [String: Any] {
                    found[path, default: []].formUnion(object.keys)
                    for (key, child) in object { walk(child, path + "." + key) }
                }
                for child in json as? [Any] ?? [] { walk(child, path + "." + ((child as? [String: Any])?["spark"] == nil ? "-" : "tile")) }
            }
            let page = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(body)) as? [String: Any])
            for section in page["sections"] as? [[String: Any]] ?? [] { walk(section, section["kind"] as? String ?? "") }
            found["page"] = Set(page.keys)
            return found
        }
        let captured = try shapes(try DashboardSectionsTests.fixture("all_kinds"))
        var scripted = try shapes(Array(ScriptedDashboardServer.page(0).utf8))
        XCTAssertEqual(scripted.removeValue(forKey: "from_a_newer_server"), ["kind", "fallback"])
        scripted["tags.night_tags.-"] = scripted.removeValue(forKey: "tags.tags.-")   // the captured day's tag is the night's
        XCTAssertEqual(scripted, captured)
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

    /// Review item 17: the central cancels while the fake connect is pending. Past the connect's 100 ms the
    /// ring is not connected again, the cancelled attempt gets no event, and the driver's job has returned:
    /// nothing is left waiting for notifications.
    func testACancelledConnectStaysCancelled() throws {
        guard SimExecutor.isAvailable else { throw XCTSkip("the simulation needs TaskExecutor (iOS 18, macOS 15)") }
        let executor = SimExecutor(), clock = SimClock(nowMs: WizardWorld.start)
        let ring = UIRing(clock: clock, serial: ScriptedFakes.serial)
        let returned = ResultFlag()
        let driver = ScriptedRingDriver(ring: ring, run: { body in executor.start { await body(); returned.set() } })
        let events = CallList()
        driver.setHandler { attempt, event in events.add("\(attempt) \(event)") }
        driver.start(attempt: 1, peripheralId: nil, afterMs: 0)
        executor.runUntilIdle()
        XCTAssertFalse(ring.connected, "the connect is pending")
        XCTAssertFalse(returned.isSet)
        driver.cancel()
        let deadline = clock.nowMs() + 10 * ring.connectMs
        while clock.advance(upTo: deadline) { executor.runUntilIdle() }
        executor.runUntilIdle()
        XCTAssertFalse(ring.connected, "the cancelled connect connected the ring")
        XCTAssertTrue(returned.isSet, "the driver's job is still waiting")
        XCTAssertEqual(events.all, [])
    }

    /// Item 17's fix does not wedge the driver: after a cancelled first attempt, a second connects, gets its
    /// events (ready, then the bond proof) and its writes reach the ring.
    func testASecondConnectAfterACancelledOneWorks() throws {
        guard SimExecutor.isAvailable else { throw XCTSkip("the simulation needs TaskExecutor (iOS 18, macOS 15)") }
        let executor = SimExecutor(), clock = SimClock(nowMs: WizardWorld.start)
        let ring = UIRing(clock: clock, serial: ScriptedFakes.serial)
        let driver = ScriptedRingDriver(ring: ring, run: { body in executor.start { await body() } })
        let events = CallList()
        driver.setHandler { attempt, event in events.add("\(attempt) \(event)") }
        driver.start(attempt: 1, peripheralId: nil, afterMs: 0)
        executor.runUntilIdle()
        driver.cancel()
        driver.start(attempt: 2, peripheralId: nil, afterMs: 0)
        executor.runUntilIdle()
        let deadline = clock.nowMs() + 10 * ring.connectMs
        while clock.advance(upTo: deadline) { executor.runUntilIdle() }
        XCTAssertTrue(ring.connected, "the second connect connected the ring")
        XCTAssertEqual(events.all.first.map { $0.hasPrefix("2 ready") }, true, "\(events.all)")
        XCTAssertTrue(events.all.allSatisfy { $0.hasPrefix("2 ") }, "\(events.all)")
        driver.write(attempt: 2, bytes: [0x2f, 0x01, 0x2b])
        executor.runUntilIdle()
        XCTAssertEqual(ring.writes.last, [0x2f, 0x01, 0x2b])
        XCTAssertTrue(events.all.contains("2 wrote(nil)"), "\(events.all)")
        driver.cancel()
        executor.runUntilIdle()
    }
    #endif

    /// Item 12c: under the argument the live parts (Keychain, Bluetooth, the app's directory) are never made,
    /// whichever of OuraRingApp.init and AppDelegate's launch runs first. Both are UIKit-only and no seam
    /// reaches them on Linux, so this reads their sources; `from` and the first-caller-wins `shared` have
    /// runtime tests (above, and BackgroundLinksTests.testTheProcessHasOneSetOfServices).
    func testUnderTheArgumentTheLivePartsAreNeverMade() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        guard let names = FileManager.default.enumerator(atPath: sources.path) else {
            throw XCTSkip("the app's sources are not readable here: \(sources.path)")
        }
        var calls: [String: Int] = [:]
        var text: [String: String] = [:]   // whitespace collapsed
        for case let name as String in names where name.hasSuffix(".swift") {
            let source = try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8)
            text[name] = source.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let count = source.components(separatedBy: "liveParts()").count - 1
            if count > 0 { calls[name] = count }
        }
        XCTAssertEqual(calls, ["AppDelegate.swift": 2, "UI/OuraRingApp.swift": 1], "liveParts(): its definition and two calls")

        // AppDelegate: the parts closure's first statement stops the app under the argument.
        let delegate = text["AppDelegate.swift"] ?? ""
        let closure = delegate.range(of: "AppServices.shared { ").map { String(delegate[$0.upperBound...]) } ?? ""
        XCTAssertTrue(closure.hasPrefix("guard AppPartsChoice.from(CommandLine.arguments) == .live else { preconditionFailure("),
                      String(closure.prefix(120)))
        XCTAssertTrue(closure.contains("} return try Self.liveParts() }"), String(closure.prefix(200)))

        // OuraRingApp: its call is in the `.live` case.
        let app = text["UI/OuraRingApp.swift"] ?? ""
        let live = app.range(of: "case .live:"), call = app.range(of: "AppDelegate.liveParts()"),
            scripted = app.range(of: "case .scripted:")
        XCTAssertTrue(live != nil && call != nil && scripted != nil)
        if let live, let call, let scripted {
            XCTAssertTrue(live.upperBound < call.lowerBound && call.upperBound < scripted.lowerBound)
        }
    }
}
