// The screenshots of mac-check.sh's --sim-run: `-scriptedFakes -scriptedScreen <name>` starts the scripted app and
// plays it to one screen by itself, as `simctl` cannot tap. docs/dev/mac-first-build.md says what each must show;
// ScriptedScreenTests plays each on Linux against the same models.
//
// Debug builds only: a release build compiles none of this.

#if DEBUG
import Foundation
import RingCore

enum ScriptedScreen: String, CaseIterable, Sendable {
    static let argument = "-scriptedScreen"

    /// Today with only the tiles and the alerts, and a ring that has synced; with the other small sections.
    case tiles, rest
    case locked, noServer = "no-server", noAccess = "no-access", code
    /// The server stops answering once the page is up.
    case stale
    case status, server
    /// The host question is open; Server is popped and pushed again.
    case hostAgain = "host-again"
    /// The wizard, pushed on the Ring tab, waits for a sync to end; and the same after a visit to Trends and back.
    case waiting = "wizard-waiting", left = "wizard-left"
    /// The Sleep and Trends tabs, and the sleep score's metric screen over Today: ScriptedDetailBodies' pages.
    case sleep, trends, metric

    /// The metric screen's route: the captured metric page's id and last day, at the screen's default 30 days.
    static let metricRoute = MetricRoute("sleep.score", end: DashboardDay("2026-11-30")!)!

    static func from(_ arguments: [String]) -> ScriptedScreen? {
        guard let at = arguments.firstIndex(of: argument), at + 1 < arguments.count else { return nil }
        return ScriptedScreen(rawValue: arguments[at + 1])
    }

    /// The sections Today shows; nil for the whole page.
    var kinds: Set<String>? {
        switch self {
        case .tiles: return ["tiles", "alerts"]
        case .rest: return ["week", "tags", "workouts", "from_a_newer_server"]
        default: return nil
        }
    }
}

extension ScriptedFakes {
    static let host = "scripted.example:27443"

    /// Plays to `screen`. `show` moves the app as the owner's taps would; `pauseMs` leaves each step on the screen.
    func play(on screens: AppScreens, pauseMs: UInt64 = 1_000, show: @escaping @MainActor @Sendable (AppNavigation) -> Void) async {
        guard let screen else { return }
        let clock = parts.clock
        func pause() async { await clock.sleep(ms: pauseMs) }
        func until(_ reached: () -> Bool) async {
            for _ in 0 ..< 10 where !reached() { await pause() }
        }
        func isLoaded() -> Bool { if case .loaded = dashboard.state { return true } else { return false } }
        var at = AppNavigation()
        switch screen {
        case .rest, .locked, .noServer, .noAccess: break
        case .tiles:
            await until(isLoaded)
            addRing(to: screens, copies: 2)
            await screens.today.reload()
        case .code:
            await until { dashboard.state.accessButton != nil }
            dashboard.getAccess()
        case .stale:
            await until(isLoaded)
            addRing(to: screens, copies: 1)
            network.turnOff()
            await screens.today.reload()
        case .status:
            addRing(to: screens, copies: 2)
            at.pane = .ring
            await show(at)
        case .server:
            at.showServer()
            await show(at)
        case .hostAgain:
            at.showServer()
            await show(at)
            let hosts = screens.server.hosts
            Task { _ = await hosts.confirm(host: Self.host) }
            await pause()
            at.ringPath = []
            await show(at)
            await pause()
            at.showServer()
            await show(at)
        case .sleep, .trends, .metric:
            await until(isLoaded)
            switch screen {
            case .sleep: at.pane = .sleep
            case .trends: at.pane = .trends
            default: at.todayPath = [ScriptedScreen.metricRoute]
            }
            await show(at)
        case .waiting, .left:
            await screens.services.gate.enterPairing()   // never left: the wizard waits for it as for a running sync
            at.follow(.pair)   // the Ring tab with its wizard pushed
            await show(at)
            let wizard = screens.wizard
            if let start = wizard.page.button(.start) { Task { await wizard.perform(start, text: Self.serial) } }
            guard screen == .left else { return }
            await until { wizard.page.kind == .waiting }
            await pause()
            at.pane = .trends
            await show(at)
            await pause()
            at.pane = .ring
            await show(at)
        }
    }

    /// A ring that synced two hours ago; under two confirmed copies of its key is a warning on the Ring tab.
    private func addRing(to screens: AppScreens, copies: Int) {
        let now = parts.clock.nowMs(), synced = now - min(now, 2 * 3_600_000)
        server.rings[Self.serial]?.confirmedCopies = copies
        server.rings[Self.serial]?.keyEscrowed = true
        _ = try? screens.services.state.update { state in
            var ring = RingState(peripheralId: ScriptedRingDriver.peripheralId, hardwareId: nil, firmware: nil, bootloader: nil, api: nil,
                                 cursorMs: 0, marker: nil, fetchBackMs: 0, ffAtTop: false, clockRecordKnown: false, ownClockMissed: false,
                                 replaying: false, unreachableSuspected: false, lastEvidenceMs: synced, lastNewDataMs: synced, lastDrainMs: synced,
                                 nextAttemptMs: now + 3_600_000, retryStep: 0, damagedStreak: 0, authFailStreak: 0,
                                 registrationPending: false, verificationPending: false)
            ring.batteryPercent = 64
            ring.batteryAtMs = synced
            state.rings[Self.serial] = ring
        }
    }
}
#endif
