// The screens `mac-check.sh --sim-run` photographs (Sources/UI/Debug/ScriptedScreens.swift), played on Linux over the
// same models: what each screenshot must show is what the models show here. The test stands in for the views: it tells
// Today and the wizard when their tab comes and goes.

import Foundation
import XCTest
@testable import OuraRing
@testable import RingCore

#if DEBUG
final class ScriptedScreenTests: XCTestCase {
    /// The tabs as RootView has them, and the Server screens shown.
    @MainActor private final class Shell {
        let screens: AppScreens
        private(set) var at = AppNavigation()
        private(set) var history: [AppNavigation] = []
        /// What the Server screen showed when it was last popped.
        private(set) var hostWhenPopped: String?

        init(_ screens: AppScreens) {
            self.screens = screens
            screens.today.phaseChanged(to: .active)
            screens.today.appeared()
        }

        func show(_ next: AppNavigation) {
            if at.pane == .today, next.pane != .today { screens.today.disappeared() }
            // The wizard is on screen while the Ring tab shows it pushed.
            func wizard(_ n: AppNavigation) -> Bool { n.pane == .ring && n.ringPath.last == .setup }
            if wizard(at), !wizard(next) { screens.wizard.leave() }
            if at.ringPath == [.server], next.ringPath.isEmpty { hostWhenPopped = screens.server.hosts.host }
            at = next
            history.append(next)
        }
    }

    private func play(_ screen: ScriptedScreen, _ check: @MainActor (Shell) async throws -> Void) async throws {
        PairingFlow.processEnded()
        let root = NSTemporaryDirectory() + "ouraring-scripted-" + UUID().uuidString.lowercased()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let clock = SimClock(nowMs: SystemClock().nowMs()), running = clock.runInRealTime(everyMs: 1)
        let fakes = try ScriptedFakes(root: root, clock: clock, log: RecordingLog(), screen: screen, run: { body in Task { await body() } })
        let screens = fakes.screens(services: AppServices(fakes.parts), pkcs12: FakePKCS12(passphrase: "unused", identity: FakeIdentity(certificateDER: [0x30])))
        screens.launch()
        let shell = await Shell(screens)
        await fakes.play(on: screens, pauseMs: 300) { shell.show($0) }
        try await check(shell)
        _ = screens.server.hosts.answer(false)   // ends what still waits
        screens.wizard.leave()
        running.cancel()
        await running.value
    }

    private static func macCheck() throws -> String {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("scripts/mac-check.sh")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { throw XCTSkip("mac-check.sh is not readable here") }
        return text
    }

    func testTheMacScriptPhotographsEveryScreen() throws {
        let line = try XCTUnwrap(try Self.macCheck().split(separator: "\n").first { $0.hasPrefix("shots=\"") })
        XCTAssertEqual(line.dropFirst(7).dropLast().split(whereSeparator: \.isWhitespace).map(String.init), ScriptedScreen.allCases.map(\.rawValue))
        XCTAssertEqual(ScriptedScreen.from(["app", "-scriptedFakes", "-scriptedScreen", "wizard-left"]), .left)
        for none in [["app"], ["app", "-scriptedScreen"], ["app", "-scriptedScreen", "other"]] { XCTAssertNil(ScriptedScreen.from(none)) }
    }

    func testTodaysScreens() async throws {
        try await play(.tiles) { shell in
            let today = shell.screens.today
            XCTAssertEqual(today.face.page?.sections.map(\.kind), ["tiles", "alerts", "verdict"])
            XCTAssertEqual(today.strip.kind, .ok)
            XCTAssertTrue(today.strip.text.hasPrefix("Ring synced ") && today.strip.text.hasSuffix(" · battery 64%"), today.strip.text)
            XCTAssertTrue(today.strip.showsSyncNow)
        }
        try await play(.rest) { shell in
            let today = shell.screens.today
            await waitUntil("the page") { today.face.page != nil }
            XCTAssertEqual(today.face.page?.sections.map(\.kind), ["week", "tags", "workouts", "from_a_newer_server", "verdict"])
            XCTAssertEqual(today.strip.kind, .pair)
        }
        try await play(.stale) { shell in
            let face = shell.screens.today.face
            XCTAssertNotNil(face.page)
            XCTAssertTrue(face.text?.hasPrefix("Can't reach your server. This was loaded at ") == true, face.text ?? "-")
            XCTAssertEqual(face.button?.title, "Retry")
            XCTAssertEqual(shell.screens.today.strip.kind, .attention)
        }
    }

    func testTheLockAndAccessScreens() async throws {
        for (screen, expected) in [(ScriptedScreen.locked, DashboardState.locked), (.noServer, .noServer), (.noAccess, .noAccess(device: "iphone")),
                                   (.code, .enteringCode(malformed: false))] {
            try await play(screen) { shell in
                let model = shell.screens.today.dashboard
                await waitUntil("\(screen)") { model.state == expected }
                try await Task.sleep(nanoseconds: 50_000_000)
                XCTAssertEqual(model.state, expected, "and it stays")
                XCTAssertEqual(shell.at.pane, .today)
            }
        }
    }

    func testStatusAndServer() async throws {
        try await play(.status) { shell in
            XCTAssertEqual(shell.at.pane, .ring)
            XCTAssertEqual(shell.at.ringPath, [])
        }
        try await play(.server) { shell in
            XCTAssertEqual(shell.at.pane, .ring)
            XCTAssertEqual(shell.at.ringPath, [.server])
            XCTAssertNil(shell.screens.server.hosts.host)
        }
    }

    /// Sleep, Trends and the metric screen over the captured detail bodies. The test asks for what each view asks for.
    func testTheDetailScreens() async throws {
        try await play(.sleep) { shell in
            XCTAssertEqual(shell.at.pane, .sleep)
            let dashboard = shell.screens.today.dashboard
            await dashboard.show([shell.at.night.path])
            let night = try XCTUnwrap(dashboard.face(shell.at.night.path).night)
            XCTAssertEqual(night.day.text, "2026-08-09")
            let sleep = SleepFace(night)
            XCTAssertEqual(sleep.title, "Sun, Aug 9, 2026")
            XCTAssertTrue(sleep.previous != nil && sleep.next != nil, "both arrows")
        }
        try await play(.trends) { shell in
            XCTAssertEqual(shell.at.pane, .trends)
            let dashboard = shell.screens.today.dashboard, week = DashboardPath.week(end: shell.at.weekEnd)
            await dashboard.show([week, .metrics])
            let face = WeekFace(try XCTUnwrap(dashboard.face(week).week))
            XCTAssertEqual(face.title, "Mon, Aug 3, 2026 – Sun, Aug 9, 2026")
            XCTAssertTrue(face.previous != nil && face.next != nil, "both arrows")
            XCTAssertEqual(try XCTUnwrap(dashboard.face(.metrics).metrics).groups.count, 6)
        }
        try await play(.metric) { shell in
            XCTAssertEqual(shell.at.pane, .today)
            XCTAssertEqual(shell.at.todayPath, [ScriptedScreen.metricRoute])
            let dashboard = shell.screens.today.dashboard, path = MetricFace.path(ScriptedScreen.metricRoute, days: .thirty)
            await dashboard.show([path])
            XCTAssertEqual(try XCTUnwrap(dashboard.face(path).metric).label, "Sleep score")
        }
    }

    /// Popping Server leaves the host question open, and the pushed screen asks it again.
    func testTheHostQuestionSurvivesAPop() async throws {
        try await play(.hostAgain) { shell in
            XCTAssertEqual(shell.history.map(\.ringPath), [[.server], [], [.server]])
            XCTAssertEqual(shell.hostWhenPopped, ScriptedFakes.host)
            XCTAssertEqual(shell.screens.server.hosts.host, ScriptedFakes.host)
            XCTAssertTrue(shell.screens.server.hosts.answer(true), "it still takes the answer")
        }
    }

    /// The waiting page, and what a visit to another tab leaves of it: the run is cancelled, as before the dashboard.
    func testTheWizardsWaitingPage() async throws {
        try await play(.waiting) { shell in
            let wizard = shell.screens.wizard
            XCTAssertEqual(shell.at.pane, .ring)
            XCTAssertEqual(shell.at.ringPath, [.setup])
            await waitUntil("the waiting page") { wizard.page.kind == .waiting }
            XCTAssertEqual(wizard.page.text, PairingFlow.finishingSyncText)
        }
        try await play(.left) { shell in
            let wizard = shell.screens.wizard
            await waitUntil("the run's end") { wizard.page.kind == .stopped }
            XCTAssertEqual(shell.history.map(\.pane), [.ring, .trends, .ring])
            XCTAssertEqual(shell.history.map(\.ringPath), [[.setup], [.setup], [.setup]], "the wizard stays pushed")
            XCTAssertEqual(wizard.page.step, .syncWait)
            XCTAssertEqual(wizard.page.text, PairingFlow.leftText)
            XCTAssertNotNil(wizard.page.button(.retry))
            XCTAssertEqual(wizard.runsStarted, 1)
        }
    }
}
#endif
