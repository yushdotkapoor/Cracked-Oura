// PKG-7: the pairing's state as R16 leaves it, the take-over's, and the CR4 predicate under test.
import Foundation
@testable import RingCore

enum Pkg7Model {
    /// As R16's FINAL leaves it after a reset at R2 on this phone: the epoch of the ring's counter in this phone's clock,
    /// and R2's page time (this phone's clock, `pageAgoMs` before now; the owner reset after the page) as the clean time.
    static func seed(_ w: DrainWorld, pageAgoMs: UInt64 = 0) {
        let phoneNow = w.phone.nowMs()
        let epoch = Int64(phoneNow) - Int64(w.ring.counterNow())
        let mono = w.phone.monotonic()
        w.setRing {
            $0.clockEpoch = ClockEpoch(epochMs: epoch, atMs: phoneNow, offsetMs: 0, mono: mono, spanMs: 0)
            $0.cleanBeforeMs = phoneNow - pageAgoMs
        }
    }

    /// What the server stores at R15 (rule CLEAN): the phone's clean time when its clock is within 5 min of the server's,
    /// else nothing.
    static func serverValue(_ w: DrainWorld) -> UInt64? {
        let phoneNow = w.phone.nowMs(), serverNow = w.now
        let skew = phoneNow > serverNow ? phoneNow - serverNow : serverNow - phoneNow
        return skew <= DrainEngine.maxSkewMs ? w.ringState.cleanBeforeMs : nil
    }

    /// A take-over (WP-R RA6/RA7) on another phone whose clock differs from the server's by `skewMs`: a new entry reads
    /// from cursor 0 with no chain, and adopts the server's clean time with the skew check (rule CLEAN). The model marks
    /// the read from 0 as a re-read itself (RA6 sets no flag for it) so that its invariant allows records sealed again.
    static func takeOverNewPhone(_ w: DrainWorld, serverValue: UInt64?, skewMs: Int64) {
        w.phone.rebootPhone()
        w.phone.offsetMs = skewMs
        let phoneNow = w.phone.nowMs(), serverNow = w.now, mono = w.phone.monotonic()
        w.setRing {
            $0.cursorMs = 0
            $0.marker = nil
            $0.fetchBackMs = 0
            $0.authFailStreak = 0
            $0.ffAtTop = false
            $0.clockRecordKnown = false
            $0.ownClockMissed = false
            $0.unreachableSuspected = false
            $0.replaying = false
            $0.clockEpoch = nil
            $0.restartSeenMs = nil
            $0.restart = nil
            $0.cleanBeforeMs = nil
            $0.cleanFrame = nil
            $0.frozenSinceMs = nil   // z7e (H8): RA6's new entry starts without the old entry's freeze mark
            DrainEngine.adoptCleanBefore(&$0, serverValueMs: serverValue, serverNowMs: serverNow, phoneNowMs: phoneNow, mono: mono)
        }
    }

    /// A take-over on this phone (case d): RA6 sets cursor 0 and keeps every other field, the PKG-7 fields among them.
    static func takeOverSamePhone(_ w: DrainWorld) {
        w.setRing {
            $0.cursorMs = 0
            $0.marker = nil
            $0.fetchBackMs = 0
            $0.authFailStreak = 0
        }
    }

    /// z7 (G4), z7e (H1, strict): `cli ring set-clean-before`'s own bound, rule CLEAN for the migration, from what the
    /// server stores. Only the ring's first upload batch counts (the first the server stored), and only when it read
    /// from 0 (`cursor_start_ms` 0), is its session's first batch (`seq` 0, the Project Agent's #3007c930: part 1 of a
    /// split fetch) and holds the ring's own 0x42 (the 0x42 record whose seconds are the header's `clock_set.unix_s`; of
    /// several, the one with the largest `ring_ms`, which gives the earliest bound, as the server's CLI does, D2):
    /// that record's epoch (`unix_s * 1000 - ring_ms`) plus the batch's smallest `ring_ms` (its rows, all
    /// first-inserted), less 1 h. The CLI sets this value, or refuses an owner's `--at-ms` above it. Nil (refuse)
    /// otherwise: a first read of more than one fetch puts the own 0x42 in a later batch, whose smallest `ring_ms` need
    /// not be the boot's first (the checker's B10), and so does a split fetch's later part that arrived first.
    static func cliCleanBound(_ w: DrainWorld) -> UInt64? {
        w.arrivedBatches().first.flatMap { cliCleanBound(header: $0.header, records: $0.records) }
    }

    /// The bound from the ring's first stored batch.
    static func cliCleanBound(header: [String: Any], records: [RingRecord]) -> UInt64? {
        guard let session = header["session"] as? [String: Any], (session["cursor_start_ms"] as? NSNumber)?.uint64Value == 0,
              (session["seq"] as? NSNumber)?.intValue == 0,
              let cs = header["clock_set"] as? [String: Any], let unixS = (cs["unix_s"] as? NSNumber)?.uint64Value,
              let own = records.filter({ r in
                  r.tag == 0x42 && r.body.count >= 4 && UInt64(r.body[0]) | UInt64(r.body[1]) << 8 | UInt64(r.body[2]) << 16 | UInt64(r.body[3]) << 24 == unixS
              }).max(by: { $0.ringMs < $1.ringMs }),
              let smallest = records.map(\.ringMs).min() else { return nil }
        let value = Int64(unixS * 1000) - Int64(own.ringMs) + Int64(smallest) - 3_600_000
        return value > 0 ? UInt64(value) : nil
    }

    /// The CLI's guard (z7, G4): an owner's value is taken only at or below the bound.
    static func cliAccepts(_ w: DrainWorld, _ valueMs: UInt64) -> Bool {
        guard let bound = cliCleanBound(w) else { return false }
        return valueMs <= bound
    }

    /// z7's terms on a session as if it were the reset's own (no re-read: the pre-check the attack suites assert on).
    /// z7e (H3): the read-id term is (b)'s, so the pre-check gives the ring a completed read of its own. z7f (J1): judged
    /// at that read's FINAL, with its token, so the freshness term holds.
    static func cr4(_ ring: RingState, _ startMs: UInt64, _ startMono: MonoReading?) -> Bool {
        var r = ring
        r.resetReadDone = "pre-check"
        let at = MonoReading(bootId: "pre-check", ms: 0)
        return DrainEngine.resetSafe(ring: r, end: .caughtUp, sessionStartMs: startMs, sessionStartMono: startMono,
                                     read: .init(fromMs: 0, id: "pre-check"), serial: "pre-check",
                                     token: .init(id: "pre-check", serial: "pre-check", mono: at), nowMono: at)
    }

    struct Attempt { var held = false, complete = false, sessions = 0, fetches = 0, end = "", term = "" }

    /// z7 (b): the owner's CR4. Its own re-read from 0, sessions back to back while one ends at the pass limit (at most
    /// `maxSessions`), then the predicate on what the last one left.
    static func attempt(_ w: DrainWorld, maxSessions: Int = 10, afterSession: (SessionOutcome) -> Void = { _ in }) -> Attempt {
        var read = DrainEngine.ResetRead(fromMs: 0, id: "")
        w.setRing { read = DrainEngine.beginResetRead(&$0) }
        var a = Attempt()
        let fetchesBefore = w.ring.fetchStarts.count
        var outcome: SessionOutcome, start: UInt64, startMono: MonoReading?
        repeat {
            a.sessions += 1
            start = w.phone.nowMs(); startMono = w.phone.monotonic()
            outcome = w.session(resetRead: read)   // z7f: the page's own sessions
            afterSession(outcome)
        } while outcome == .ok && w.lastEnd == .passLimit && a.sessions < maxSessions
        a.fetches = w.ring.fetchStarts.count - fetchesBefore
        let caught = outcome == .ok && w.lastEnd == .caughtUp
        a.complete = caught && !w.ringState.replaying
        a.end = (outcome == .ok ? "ok" : "failed") + "/" + (w.lastEnd.map { "\($0)" } ?? "-") + (w.ringState.replaying ? "/replaying" : "")
        // z7e (H6): the App's stop text, from the last session's end as it came (a failed session has none). z7f (J1): one
        // judgement at once, through the engine, which takes its token.
        let term = outcome != .ok ? nil : w.lastEnd.map { end in
            w.engine.resetRefusal(serial: w.serial, end: end, sessionStartMs: start, sessionStartMono: startMono, read: read) }
        a.held = caught && term == .some(nil)
        a.term = outcome != .ok ? "failed" : term.map { $0.map(\.rawValue) ?? "held" } ?? "-"
        return a
    }
}
