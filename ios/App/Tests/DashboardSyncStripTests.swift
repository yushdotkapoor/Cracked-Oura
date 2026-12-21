// The ring-sync strip: from the rings of state.json and the Status screen's real lines, by their kind and action only.

import Foundation
import XCTest
import RingCore
@testable import OuraRing

final class DashboardSyncStripTests: XCTestCase {
    private static let now: UInt64 = 1_800_000_000_000, hour: UInt64 = 3_600_000
    private let serial = "RING0001"

    /// A ring that synced and gave new data an hour ago.
    private func ring(_ change: (inout RingState) -> Void = { _ in }) -> RingState {
        let at = Self.now - Self.hour
        var ring = RingState(peripheralId: "p", hardwareId: nil, firmware: nil, bootloader: nil, api: nil, cursorMs: 0, marker: nil,
                             fetchBackMs: 0, ffAtTop: false, clockRecordKnown: true, ownClockMissed: false, replaying: false,
                             unreachableSuspected: false, lastEvidenceMs: at, lastNewDataMs: at, lastDrainMs: at, nextAttemptMs: 0,
                             retryStep: 0, damagedStreak: 0, authFailStreak: 0, registrationPending: false, verificationPending: false)
        change(&ring)
        return ring
    }

    private func state(_ change: (inout AppState) -> Void = { _ in }) -> AppState {
        var state = AppState(v: 1, rings: [serial: ring()], outbox: [], tzLog: [], lastTz: nil, rejectionsInARow: 0,
                             syncLatch: nil, uploadPause: nil, drainPause: nil, wizard: nil)
        change(&state)
        return state
    }

    /// The lines the Status screen shows for `state`.
    private func lines(_ state: AppState, server: ServerReport? = nil) -> [StatusLine] {
        StatusLines.lines(state: state, rejected: 0, server: server, nowMs: Self.now) { "t\($0)" }
    }

    private func strip(_ state: AppState?, _ lines: [StatusLine]) -> SyncStrip { SyncStrip.make(state: state, lines: lines) { "t\($0)" } }
    private func strip(_ state: AppState) -> SyncStrip { strip(state, lines(state)) }

    func testARingThatSyncedShowsItsTimeAndBattery() {
        let at = Self.now - Self.hour
        var state = self.state()
        XCTAssertEqual(strip(state), SyncStrip(kind: .ok, text: "Ring synced t\(at)", showsSyncNow: true))
        state.rings[serial]!.batteryPercent = 64
        XCTAssertEqual(strip(state).text, "Ring synced t\(at)", "a percentage without its time is not shown, as on Status")
        state.rings[serial]!.batteryAtMs = at
        XCTAssertEqual(strip(state), SyncStrip(kind: .ok, text: "Ring synced t\(at) · battery 64%", showsSyncNow: true))
        state.rings[serial]!.lastDrainMs = 0
        XCTAssertEqual(strip(state).text, "Ring not synced yet · battery 64%")
    }

    /// The toolbar's pill, of strips that `make` builds: the sync time alone, the state otherwise, in its tone.
    func testThePillShowsTheSyncTime() {
        let at = Self.now - Self.hour
        var state = self.state()
        state.rings[serial]!.batteryPercent = 64
        state.rings[serial]!.batteryAtMs = at
        let ok = strip(state)
        XCTAssertEqual(ok.pill, "t\(at)", ok.text)
        XCTAssertEqual(ok.tone, .good)
        XCTAssertEqual(strip(self.state()).pill, "t\(at)")
        state.rings[serial]!.lastDrainMs = 0
        XCTAssertEqual(strip(state).pill, "Not synced")
        let attention = strip(self.state { $0.syncLatch = Pause(reason: "any", atMs: 1) })
        XCTAssertEqual(attention.pill, "Attention")
        XCTAssertEqual(attention.tone, .warn)
        let pair = strip(self.state { $0.rings = [:] })
        XCTAssertEqual(pair.pill, "Pair ring")
        XCTAssertEqual(pair.tone, .neutral)
    }

    func testTheRingThatSyncedLastIsShown() {
        func ring(_ drained: UInt64, _ percent: Int) -> RingState {
            self.ring { ($0.lastDrainMs, $0.batteryPercent, $0.batteryAtMs) = (drained, percent, 1) }
        }
        for rings in [["A": ring(5, 10), "B": ring(9, 20), "C": ring(7, 30)], ["A": ring(9, 20), "B": ring(5, 10)],
                      ["A": ring(9, 20), "B": ring(9, 10), "C": ring(9, 30)]] {
            XCTAssertEqual(strip(self.state { $0.rings = rings }, []).text, "Ring synced t9 · battery 20%")
        }
    }

    /// Any warning, wherever it is in the lines, and whatever it says.
    func testAnyWarningNeedsAttention() {
        let latched = self.state { $0.syncLatch = Pause(reason: "any", atMs: 1) }
        XCTAssertEqual(strip(latched), SyncStrip(kind: .attention, text: "Ring needs attention", showsSyncNow: false))
        let old = self.state { $0.rings[self.serial]!.lastNewDataMs = Self.now - 37 * Self.hour }
        XCTAssertEqual(strip(old), SyncStrip(kind: .attention, text: "Ring needs attention", showsSyncNow: true))
        let state = self.state()
        let info = StatusLine(.info, "Ring sync is stopped: a warning's words on an info line.")
        let warning = StatusLine(.warning, "")
        XCTAssertEqual(strip(state, [info, info]).kind, .ok, "the text is never read")
        for lines in [[warning, info, info], [info, warning, info], [info, info, warning]] { XCTAssertEqual(strip(state, lines).kind, .attention) }
        XCTAssertEqual(strip(nil, []).kind, .attention, "a state that cannot be read")
    }

    func testWithNoRingItAsksToPairOne() {
        let empty = self.state { $0.rings = [:] }
        let pair = SyncStrip(kind: .pair, text: "Pair your ring", showsSyncNow: false)
        XCTAssertEqual(strip(empty), pair)
        // A phone that is not set up has warnings of its own.
        let lines = self.lines(empty, server: ServerReport.none)
        XCTAssertTrue(lines.contains { $0.kind == .warning })
        XCTAssertEqual(strip(empty, lines), pair)
        // The button is the line's to offer, here too.
        XCTAssertEqual(strip(empty, [StatusLine(.info, "", .syncNow)]), SyncStrip(kind: .pair, text: "Pair your ring", showsSyncNow: true))
    }

    func testSyncNowShowsOnlyWhenALineCarriesIt() {
        let state = self.state()
        for action in [StatusAction.clearLatch(Pause(reason: "any", atMs: 1)), .tryAgainUploads, .resumeSync, .retryRejected] {
            XCTAssertFalse(strip(state, [StatusLine(.info, "Sync now", action)]).showsSyncNow, "\(action)")
        }
        XCTAssertFalse(strip(state, [StatusLine(.info, "Sync now")]).showsSyncNow)
        XCTAssertTrue(strip(state, [StatusLine(.info, ""), StatusLine(.info, "", .syncNow)]).showsSyncNow)
        XCTAssertTrue(strip(state, [StatusLine(.warning, "", .syncNow)]).showsSyncNow)
    }

    // MARK: SYNC-PROGRESS

    private func syncing(_ progress: SyncProgress?, _ state: AppState? = nil) -> SyncStrip {
        let state = state ?? self.state()
        return SyncStrip.make(state: state, lines: lines(state), progress: progress, nowMs: Self.now) { "t\($0)" }
    }

    /// Each phase of a running sync: its words, its pill, no Sync now; phase names, a percentage and a count only.
    func testARunningSyncShowsItsPhase() {
        let cases: [(SyncProgress, String, String)] = [
            (SyncProgress(phase: .connecting), "Syncing: connecting to the ring", "Connecting"),
            (SyncProgress(phase: .unlocking), "Syncing: unlocking the ring", "Unlocking"),
            (SyncProgress(phase: .preparing), "Syncing: preparing the ring", "Preparing"),
            (SyncProgress(phase: .reading), "Syncing: reading the ring", "Reading"),
            (SyncProgress(phase: .reading, readFraction: 0.427), "Syncing: reading the ring, 42%", "Reading 42%"),
            (SyncProgress(phase: .reading, readFraction: 1), "Syncing: reading the ring, 100%", "Reading 100%"),
            (SyncProgress(phase: .uploading), "Syncing: uploading", "Uploading"),
        ]
        for (progress, text, pill) in cases {
            let strip = syncing(progress)
            XCTAssertEqual(strip.text, text)
            XCTAssertEqual(strip.pill, pill)
            XCTAssertEqual(strip.kind, .ok)
            XCTAssertEqual(strip.tone, .neutral)
            XCTAssertFalse(strip.showsSyncNow, "no second sync while one runs")
            XCTAssertEqual(strip.syncing, progress)
            XCTAssertNil(strip.text.range(of: "battery"), "no battery or other value of the ring while syncing")
            // Only the phase's words, a percentage and a count: no digit but those.
            let digits = strip.text.filter(\.isNumber)
            XCTAssertEqual(digits, progress.percent.map(String.init) ?? "", strip.text)
        }
    }

    /// UI-FIX-1: the pill's mark is a ring only while a share is known, else the spinner (a share kept from the reading is
    /// not drawn in another phase); within a session the ring never goes back.
    func testTheMarkIsARingOnlyWithAKnownShare() {
        for phase in [SyncProgress.Phase.connecting, .unlocking, .preparing, .uploading] {
            XCTAssertEqual(syncing(SyncProgress(phase: phase)).syncing?.mark, .spinner, "\(phase)")
            XCTAssertEqual(syncing(SyncProgress(phase: phase, readFraction: 0.4)).syncing?.mark, .spinner, "\(phase)")
        }
        XCTAssertEqual(syncing(SyncProgress(phase: .reading)).syncing?.mark, .spinner, "no share known")
        let board = SyncProgressBoard()
        board.set(.connecting)
        let shown = [0.1, 0.4, 0.2, nil, 0.5].map { (share: Double?) -> SyncProgress.Mark? in
            board.read(share)
            return board.current?.mark
        }
        XCTAssertEqual(shown, [.ring(0.1), .ring(0.4), .ring(0.4), .ring(0.4), .ring(0.5)])
    }

    /// The batch files the upload pass will try, while it runs: not one waiting out its back-off, nor a pending ring's.
    func testUploadCount() {
        var state = self.state()
        func entry(_ id: String, serial: String? = nil, nextTryMs: UInt64 = 0) -> OutboxEntry {
            OutboxEntry(batchId: id, serial: serial ?? self.serial, file: id + ".orb", attempts: 0, nextTryMs: nextTryMs,
                        fetchedAtMs: 1, ownClockRecords: 0, tzAtMs: [])
        }
        state.outbox = ["a", "b", "c"].map { entry($0) } + [entry("later", nextTryMs: Self.now + Self.hour)]
        state.rings["PENDING"] = ring { $0.registrationPending = true }
        state.outbox.append(entry("pending", serial: "PENDING"))
        XCTAssertEqual(StateStore.uploadable(state, nowMs: Self.now).count, 3)
        state.rings["PENDING"] = nil   // a pending registration warns, which would show attention
        state.outbox.removeLast()
        let strip = syncing(SyncProgress(phase: .uploading), state)
        XCTAssertEqual(strip.text, "Syncing: uploading, 3 to upload")
        XCTAssertEqual(strip.pill, "Uploading 3")
        XCTAssertEqual(strip.toUpload, 3)
        XCTAssertEqual(syncing(SyncProgress(phase: .reading), state).text, "Syncing: reading the ring", "the count only while uploading")
    }

    /// N2: a latched ring (its session failed, the upload after it runs) needs attention, not an upload bar. A running
    /// session still shows its phase.
    func testALatchedRingNeedsAttentionWhileItsUploadRuns() {
        let latched = self.state { $0.syncLatch = Pause(reason: "any", atMs: 1) }
        XCTAssertEqual(syncing(SyncProgress(phase: .uploading), latched),
                       SyncStrip(kind: .attention, text: "Ring needs attention", showsSyncNow: false))
        XCTAssertEqual(syncing(SyncProgress(phase: .reading), latched).text, "Syncing: reading the ring")
    }

    /// An ended sync, or none, shows the strip as before; with no ring it still asks to pair one.
    func testAnEndedSyncShowsTheStripAsBefore() {
        let before = strip(self.state())
        for progress in [nil, SyncProgress(phase: .done, readFraction: 1), SyncProgress(phase: .failed)] {
            XCTAssertEqual(syncing(progress), before)
        }
        let empty = self.state { $0.rings = [:] }
        XCTAssertEqual(syncing(SyncProgress(phase: .reading), empty).kind, .pair)
    }

    func testATimeOfAnotherDayHasItsDate() throws {
        let zone = try XCTUnwrap(TimeZone(secondsFromGMT: 3600))
        // 2027-01-15 08:00 UTC is 09:00 in the zone; 23:00 UTC the day before is 00:00 of the same day there.
        let text = SyncStrip.phoneTime(nowMs: Self.now, zone: zone)
        let today = text(Self.now - 9 * Self.hour), yesterday = text(Self.now - 9 * Self.hour - 1)
        XCTAssertFalse(today.contains("2027"), today)
        XCTAssertTrue(yesterday.contains("2027"), yesterday)
    }
}
