// The drain engine: one sync session over one connection (design v3 G2; the state table of amendment 3 C3-G2
// as changed by amendment 14 G-2 and amendment 15 G-5; the evidence rules of C3-G1 as changed by amendment 14
// G-1 and amendment 15 G-1; batches split by amendment 1 G2-4; START as the Project Agent ruled on amendment
// 15, S1 and S2).
//
// Each state of the table is one method below, named after it. Rows are tried top to bottom and the first
// that matches wins; a frame no row names is ignored and counted. "Persist" is one `StateStore.update`; when
// it throws the session ends END(error) and nothing later in the row happens. A write that throws is a lost
// link. Every END disconnects (except a skip because the link is another's: a session of the same ring runs,
// or the wizard holds the gate), then applies `Schedule.afterSession` once.

// Not in the J test build (RING_J_TEST, design v3 J): it can neither pair nor sync.
#if !RING_J_TEST
import Foundation

public struct DrainDependencies: Sendable {
    public var transport: RingTransport
    public var cipher: BlockCipher
    public var digest: RingDigest
    public var clock: RingClock
    public var zone: TimeZoneProvider
    public var ids: IDSource
    public var state: StateStore
    public var keys: KeyStore
    public var sink: BatchSink
    public var notifier: Notifier
    public var log: Log
    public var appInfo: (app: String, os: String, model: String)
    /// Shared with the app's `PairingFlow` (amendment 14 G-5).
    public var gate: SessionGate
    /// SYNC-PROGRESS: where the session's phase is published for the Today strip; nil publishes nothing.
    public var progress: SyncProgressBoard?

    public init(transport: RingTransport, cipher: BlockCipher, digest: RingDigest, clock: RingClock,
                zone: TimeZoneProvider, ids: IDSource, state: StateStore, keys: KeyStore, sink: BatchSink,
                notifier: Notifier, log: Log, appInfo: (app: String, os: String, model: String), gate: SessionGate,
                progress: SyncProgressBoard? = nil) {
        self.transport = transport
        self.cipher = cipher
        self.digest = digest
        self.clock = clock
        self.zone = zone
        self.ids = ids
        self.state = state
        self.keys = keys
        self.sink = sink
        self.notifier = notifier
        self.log = log
        self.appInfo = appInfo
        self.gate = gate
        self.progress = progress
    }
}

public final class DrainEngine: @unchecked Sendable {
    // The bounds of the table.
    static let connectTimeoutMs: UInt64 = 30_000
    static let authTimeoutMs: UInt64 = 5_000
    static let clockSettleMs: UInt64 = 1_000
    static let batteryTimeoutMs: UInt64 = 5_000
    static let quietMs: UInt64 = 6_000
    static let flushBoundMs: UInt64 = 60_000
    static let collectBoundMs: UInt64 = 60_000
    static let maxPasses = 200
    /// WP-D2 ruling 1 (rule T): a fetch at the top with fewer records than this is the ring's live tail, and the
    /// third such fetch in a row ends the session.
    static let tailRecords = 32
    static let tailFetches = 3
    /// a14 G-2: a fetch whose chunk payloads exceed this is discarded (also the parser's memory bound,
    /// Project Agent ruling on the WP5a review).
    static let maxFetchBytes = 16_777_216
    static let restartQuietMs: UInt64 = 21_600_000   // the 6-hour rule
    /// Flush-released frames kept to compare with the fetches [M 9]; more are counted only.
    static let maxReleasedKept = 1024
    /// a14 G-2: the authentication weights.
    static let authSilenceWeight = 3
    static let authLostWeight = 2
    static let authLatchWeight = 6
    static let backOffSteps: [UInt64] = [0, 100, 1000]
    /// PKG-7 (D4): the counter's zero may move by this much between two own clock records without comment: 5 s for the
    /// whole seconds they carry and the link, plus 200 ppm of the time between them (the drift bound assumed, A1).
    static let epochToleranceMs: UInt64 = 5_000
    static let epochDriftDivisor: UInt64 = 5_000
    /// A3's limit for the monotonic clock's rate against network time, 50 ppm (#7951a897): drift within it is not a step.
    static let monoDriftDivisor: UInt64 = 20_000
    /// PKG-7 (D4, F4a): a forward move of the zero this large (or any counter that went back) is a restart or a stall,
    /// and sticky. Smaller moves are the clock's: the reference follows them.
    static let restartJumpMs: Int64 = 600_000
    /// PKG-7 (rule CLEAN): the chain's boot must have begun this long before the buffer was emptied, beyond the drift
    /// allowance: phone clock error the chain cannot see, drift beyond A1, and the ring's first record after an erase.
    static let cleanMarginMs: Int64 = 3_600_000
    /// PKG-7 (rule SPAN, F5): the longest comparison that may admit a controlled reset's epoch. With A1, a restart of
    /// the boot running at the emptying (a jump of an hour or more) stays above `restartJumpMs` for any span up to
    /// 50 min / 200 ppm = 10.4 days; 7 days keeps that up to ~300 ppm.
    static let maxSpanMs: UInt64 = 7 * 86_400_000

    /// PKG-7: what a controlled reset (WP-R CR4) may trust. The session ended caught up and put its own clock record in
    /// the chain over a comparison of at most 7 days; no restart (or jump of 10 min or more) was ever seen; no re-read is
    /// under way; and the chain's boot began an hour, plus 200 ppm of the time since, before the buffer was emptied.
    /// `sessionStartMono` is the phone's monotonic reading when the session started: with it, the epoch must carry a
    /// reading of the same phone boot taken after it (by this session's FINAL, at PREP). Whole seconds of the phone's
    /// clock cannot tell this session's epoch from one set less than a second before it started (model seed 3565).
    /// z7 (G5): an epoch with a reading and no `sessionStartMono` refuses; only a phone with no monotonic clock at all
    /// keeps the whole-second term.
    /// z7 (G1): the epoch must come from a comparison (`span_ms > 0`). A first link (R16's pairing, a re-anchor, the
    /// migration, a take-over's new entry) has none: one own 0x42 whose time field was damaged in transit would set the
    /// epoch early with nothing to catch it (A12). CR4 then waits for the next caught-up session.
    /// z7 (the Project Agent's #e759ca13): no re-read from 0 is pending for records the cursor passed unread. A cursor
    /// above the counter's reach (a record stored ahead of the ring's clock) strands, in sorted order, what the ring
    /// writes below it; FINAL notes it (`aheadOfTheCounter`), and CR4 waits until that re-read began.
    /// z7 (b), the Project Agent's ruling on that note's residual: `ring` is what CR4's own re-read from 0 left
    /// (`beginResetRead`), judged only once it completed: caught up, `replaying` cleared, and the cursor back at or past
    /// the one it started from. Whatever lay below a cursor, from any cause, has then been read again.
    /// z7e (H3): and `read` is the re-read whose FINAL cleared `replaying` (`reset_read_done`, cleared by the next FINAL):
    /// a `ResetRead` kept past its own attempt is refused.
    /// z7e (H6): `resetSafe` is `resetRefusal(...) == nil`; the App's stop text comes from the term, so the two cannot drift.
    /// z7f (J1, fix 2; the Project Agent's #d990f35f and #b232f402): `token` is what the FINAL of the page's own session
    /// that completed this read handed back, for the ring `serial`, and `nowMono` the phone's monotonic reading at the
    /// judgement, which must lie within `resetFreshMs` of the token's, in the same phone boot. The wall clock plays no
    /// part. Internal: the App judges through `resetRefusal(serial:...)`, which takes this engine's token.
    static func resetSafe(ring: RingState, end: SessionEnd, sessionStartMs: UInt64, sessionStartMono: MonoReading? = nil,
                          read: ResetRead, serial: String, token: ResetReadToken?, nowMono: MonoReading?) -> Bool {
        resetRefusal(ring: ring, end: end, sessionStartMs: sessionStartMs, sessionStartMono: sessionStartMono, read: read,
                     serial: serial, token: token, nowMono: nowMono) == nil
    }

    /// z7f (J1, fix 2): CR4 is judged within this of the FINAL that completed its re-read (section 8: the page holds the
    /// gate, connects, authenticates, judges from memory, then commits and sends the reset at once). K3: it covers the last
    /// uploads, the server check and one 60 s connect with its authentication, no retry; a later judgement refuses.
    public static let resetFreshMs: UInt64 = 120_000

    /// z7g (K3): CR4's wait for the outbox to empty ends this long after the token's reading, so that the steps after it
    /// fit in `resetFreshMs` at their longest: CR5's server check 20 s, CR6's connect 60 s, its authentication 10 s (nonce
    /// and result, 5 s each), and 5 s for the commits and the write.
    static let resetUploadShareMs: UInt64 = 25_000

    /// z7f (J1, fix 2): what the FINAL of the page's own session (`resetRead:`) hands back when it completes that read:
    /// the read's id, the ring's serial and the phone's monotonic reading at that FINAL. Held by this engine, in memory
    /// only; never persisted, and internal, so the App never holds one. An app restarted since has none. The ring's next
    /// session to start takes it, whether or not it reaches FINAL, and so does the first judgement, held or not.
    struct ResetReadToken: Equatable, Sendable {
        let id: String
        let serial: String
        let mono: MonoReading
    }

    /// z7f (J5): CR4 is not offered until Device run 1 shows [M 8] sorted order and rule T firing on the owner's ring;
    /// a later commit flips this (PKG-7a section 8).
    public static let controlledResetOffered = false

    /// z7e (H6): the first of CR4's terms that fails, in the order the App's stop texts are chosen (PKG-7a section 8).
    public enum ResetTerm: String, Equatable, Sendable {
        /// The re-read from 0 did not complete: `replaying` kept (a cut session, the app left, the cap), an owner's ask to
        /// read again not started yet (`read_again_asked_ms`), or the re-read that completed is not this attempt's.
        case reReadIncomplete
        /// z7f (J1): no token for this read, or the judgement came more than `resetFreshMs` after the FINAL that
        /// completed it: a session other than the page's completed the read, another session started since, the read was
        /// already judged once, the app or the phone restarted, or the phone has no monotonic clock.
        case judgedLate
        /// The re-read completed, but its last session stopped short (R7: no own 0x42 of this session kept at the top).
        case stoppedShort
        /// `restart_seen_ms` set, or a restart's counter-back note pending.
        case restart
        /// The clock record is not this session's because the reference froze (`frozen_since_ms`); re-anchor is offered.
        case frozen
        /// No clean time (`clean_before_ms`).
        case noCleanTime
        /// The epoch is a first link's (span 0).
        case firstLink
        /// The cursor ended below where the re-read began, no epoch, an epoch from an earlier session (time or monotonic
        /// reading), or a span over 7 days: sync once more.
        case syncAgain
        /// A record stored ahead of the ring's clock: its note is pending.
        case aheadNote
        /// The ring's zero lies less than 1 h plus the allowance before the clean time.
        case cleanTerm
    }

    static func resetRefusal(ring: RingState, end: SessionEnd, sessionStartMs: UInt64, sessionStartMono: MonoReading? = nil,
                             read: ResetRead, serial: String, token: ResetReadToken?, nowMono: MonoReading?) -> ResetTerm? {
        // PKG-7a (#00ad2ed0): an owner's ask to read again, pending until its session starts, refuses as `replaying` does.
        guard !ring.replaying, ring.readAgainAskedMs == nil, ring.resetReadDone == read.id else { return .reReadIncomplete }
        guard let t = token, t.id == ring.resetReadDone, t.serial == serial, let n = nowMono,
              let fresh = n.elapsedMs(since: t.mono), fresh <= Self.resetFreshMs else { return .judgedLate }
        // The FINAL that clears `replaying` is never a pass limit's or a yield's, so this is `stoppedShort`.
        guard end == .caughtUp else { return .stoppedShort }
        guard ring.restartSeenMs == nil else { return .restart }
        guard ring.cursorMs >= read.fromMs else { return .syncAgain }
        guard let clean = ring.cleanBeforeMs else { return .noCleanTime }
        guard let epoch = ring.clockEpoch else { return .syncAgain }
        guard epoch.atMs + 1000 >= sessionStartMs else { return ring.frozenSinceMs != nil ? .frozen : .syncAgain }
        guard epoch.spanMs > 0 else { return .firstLink }
        guard epoch.spanMs <= Self.maxSpanMs else { return .syncAgain }
        if let note = ring.restart, !note.crossoverDone, note.counterBack { return note.ahead ? .aheadNote : .restart }
        if let m = sessionStartMono {
            guard let em = epoch.mono, let after = em.elapsedMs(since: m), after > 0 else { return ring.frozenSinceMs != nil ? .frozen : .syncAgain }
        } else if epoch.mono != nil {
            return .syncAgain
        }
        let chainNow = Int64(epoch.atMs) - epoch.offsetMs
        let allowance = max(0, chainNow - Int64(clean)) / Int64(Self.epochDriftDivisor)
        return epoch.epochMs + Self.cleanMarginMs + allowance <= Int64(clean) ? nil : .cleanTerm
    }

    /// z7 (b): the cursor CR4's re-read started from; only `beginResetRead` makes one. z7e (H3): with the id it wrote
    /// to `reset_read_id`.
    public struct ResetRead: Equatable, Sendable {
        public let fromMs: UInt64
        public let id: String
        init(fromMs: UInt64, id: String) { self.fromMs = fromMs; self.id = id }
    }

    /// z7 (b): CR4's own session reads the ring from 0, as E2's re-read does (cursor 0, no marker, no back-off,
    /// `replaying`, so rule W learns no window). The caller commits this before the session and runs sessions back to
    /// back while one ends at the pass limit; any other end leaves the re-read to the next sessions and CR4 refused.
    /// z7e (H3): a fresh id in `reset_read_id`; the FINAL that clears `replaying` moves it to `reset_read_done`.
    /// z7f (J1, fix 4): the App cannot choose the id; only tests pass one.
    public static func beginResetRead(_ ring: inout RingState) -> ResetRead {
        beginResetRead(&ring, id: UUID().uuidString)
    }

    static func beginResetRead(_ ring: inout RingState, id: String) -> ResetRead {
        let read = ResetRead(fromMs: ring.cursorMs, id: id)
        ring.cursorMs = 0
        ring.marker = nil
        ring.fetchBackMs = 0
        ring.replaying = true
        ring.resetReadId = id
        ring.resetReadDone = nil
        return read
    }

    /// z7e (H3), at every FINAL, after its epoch step: the FINAL that clears `replaying` completes the reset re-read in
    /// progress; any other FINAL ends a completed one, so only the attempt's own last session can be judged with it.
    /// z7f (J1, fix 1): the caller passes `wasReplaying` only for a read that was pending when its session started; a
    /// `beginResetRead` committed while a session ran is not that session's to complete.
    static func noteResetRead(_ ring: inout RingState, wasReplaying: Bool) {
        if wasReplaying, !ring.replaying, let id = ring.resetReadId {
            ring.resetReadDone = id
            ring.resetReadId = nil
        } else {
            ring.resetReadDone = nil
        }
    }

    /// z7g (K1), in every commit of a running session that writes the ring (`persist`, ACCEPT, FINAL): a read begun since
    /// the session started is dropped. This session's commits may put the cursor back above 0, and a later session would
    /// then complete a read that never started from 0. CR4 refuses until the next `beginResetRead`.
    private static func dropForeignRead(_ ring: inout RingState, _ s: Session) {
        if ring.resetReadId != s.readIdAtStart { ring.resetReadId = nil }
    }

    /// PKG-7 (rule CLEAN): the most a phone's clock may differ from the server's for a clean time to cross between them.
    public static let maxSkewMs: UInt64 = 300_000

    /// PKG-7 (rule CLEAN, take-over and migration): the server's `clean_before_ms`, adopted once, when this phone's clock
    /// is within 5 min of the server's on the same response. Two 5-min allowances (the phone that reported it, this one)
    /// are taken off. Nil when either value is missing or the clocks differ more.
    public static func adoptedCleanBefore(serverValueMs: UInt64?, serverNowMs: UInt64?, phoneNowMs: UInt64) -> UInt64? {
        guard let value = serverValueMs, let serverNow = serverNowMs else { return nil }
        let skew = phoneNowMs > serverNow ? phoneNowMs - serverNow : serverNow - phoneNowMs
        guard skew <= Self.maxSkewMs, value >= 2 * Self.maxSkewMs else { return nil }
        return value - 2 * Self.maxSkewMs
    }

    /// PKG-7 (rule CLEAN): adopts the server's clean time into an entry that has none (a take-over's new entry, a kept
    /// entry without one, the migration of a pairing made before PKG-7), with the monotonic reading of this moment. An
    /// existing chain is cleared, so that the next FINAL links afresh in this frame (the clean term then covers what the
    /// chain no longer compares). False when nothing was adopted.
    @discardableResult
    public static func adoptCleanBefore(_ ring: inout RingState, serverValueMs: UInt64?, serverNowMs: UInt64?,
                                        phoneNowMs: UInt64, mono: MonoReading?) -> Bool {
        guard ring.cleanBeforeMs == nil, let mono = mono,
              let value = adoptedCleanBefore(serverValueMs: serverValueMs, serverNowMs: serverNowMs, phoneNowMs: phoneNowMs)
        else { return false }
        ring.cleanBeforeMs = value
        ring.cleanFrame = PhoneReading(wallMs: phoneNowMs, mono: mono)
        ring.clockEpoch = nil
        ring.frozenSinceMs = nil
        return true
    }

    /// PKG-7 (re-anchor, the Project Agent's #faf77f1b): the owner's way out of a sticky `restart_seen_ms` that no counter
    /// going back proved (a phone step or drift the monotonic clock could not link), or of a frozen reference
    /// (`frozen_since_ms`, z7 G8: a backward move the same steps left), from CR4's refusal page. Drops the chain and the
    /// marks, and adopts the server's clean time afresh, as a take-over's new entry does: the next FINAL
    /// measures the epoch directly in this phone's frame, so the clean term decides alone, and a real restart since the
    /// reset keeps CR4 refused. False, with nothing changed, when a guard fails; the caller logs either way.
    @discardableResult
    public static func reanchor(_ ring: inout RingState, serverValueMs: UInt64?, serverNowMs: UInt64?,
                                phoneNowMs: UInt64, mono: MonoReading?) -> Bool {
        guard ring.restartSeenMs != nil || ring.frozenSinceMs != nil, ring.restart.map({ !$0.counterBack || $0.ahead }) ?? true,
              !ring.replaying,
              let mono = mono,
              let value = adoptedCleanBefore(serverValueMs: serverValueMs, serverNowMs: serverNowMs, phoneNowMs: phoneNowMs)
        else { return false }
        ring.cleanBeforeMs = value
        ring.cleanFrame = PhoneReading(wallMs: phoneNowMs, mono: mono)
        ring.clockEpoch = nil
        ring.restartSeenMs = nil
        ring.readAgainStartedMs = nil   // review 4942d64f, N3: display only, it goes with the mark
        ring.frozenSinceMs = nil
        return true
    }

    /// PKG-7 (E2, R1/R2): the re-read from 0 once a restart's counter passed the old top: cursor 0, no marker, no back-off,
    /// `replaying` (so rule W learns no window).
    static func readFromStart(_ ring: inout RingState) {
        ring.cursorMs = 0
        ring.marker = nil
        ring.fetchBackMs = 0
        ring.replaying = true
    }

    /// PKG-7a (the Project Agent's ruling of 2026-12-18, option A): Status offers "Read the ring again from the start" only
    /// while a restart is marked that no counter going back proved (`restart_seen_ms` set, its note's `counter_back`
    /// false): a phone clock set forward after a relaunch leaves records below the cursor that nothing else re-reads. A
    /// frozen reference (a step back) heals once the phone's clock is right, so it is not offered there. Nor while an ask
    /// waits or any re-read runs (#0a8eaab2, N1: a second tap would start it again from 0). #07f51326 (F1): offered
    /// again once a re-read is done, even for the same mark: the mark is sticky until a re-anchor clears it, and a
    /// second forward step under it would strand records with no way out. An extra re-read costs only time.
    public static func readAgainOffered(_ ring: RingState) -> Bool {
        ring.restartSeenMs != nil && ring.restart?.counterBack == false && !ring.replaying && ring.readAgainAskedMs == nil
    }

    /// The owner's tap: notes the ask, and nothing else; the next session's start runs E2's re-read
    /// (`takeReadAgain`), so a session running now is never changed in its middle. False, with nothing changed, when
    /// it is not offered. Once noted the ask stands on its own: a re-anchor in the same tap clears the mark, not it.
    @discardableResult
    public static func askReadAgain(_ ring: inout RingState, nowMs: UInt64) -> Bool {
        guard readAgainOffered(ring) else { return false }
        ring.readAgainAskedMs = nowMs
        return true
    }

    /// At a session's start, before it reads the ring: an owner's ask becomes E2's re-read, and is cleared;
    /// `read_again_started_ms` keeps when, for Status.
    static func takeReadAgain(_ ring: inout RingState, nowMs: UInt64) -> Bool {
        guard ring.readAgainAskedMs != nil else { return false }
        ring.readAgainAskedMs = nil
        ring.readAgainStartedMs = nowMs
        readFromStart(&ring)
        return true
    }

    /// PKG-7 (rule CLEAN, R15): the snapshot this phone may report to the server, only while its monotonic clock shows
    /// that the phone clock did not step since the snapshot (by more than the 2 s of whole seconds and reading).
    public static func reportableCleanBefore(snapshotMs: UInt64, snapshotMono: MonoReading?, nowMs: UInt64,
                                             nowMono: MonoReading?) -> UInt64? {
        guard let a = snapshotMono, let elapsed = nowMono?.elapsedMs(since: a), nowMs >= snapshotMs else { return nil }
        let step = Int64(nowMs - snapshotMs) - Int64(elapsed)
        return abs(step) <= 2_000 ? snapshotMs : nil
    }

    let deps: DrainDependencies
    /// Internal so that tests can replace its encoder to show a guard refusal.
    let sender: CommandSender
    private let lock = NSLock()
    private var running = false
    private var resetTokens: [String: ResetReadToken] = [:]
    private var hookAfterGateDecision: (@Sendable () async -> Void)?
    /// Every command of a session is sent outside the wizard (amendment 14 G-6).
    private let context = SendContext(inPairing: false, wizard: nil)

    public init(_ deps: DrainDependencies) {
        self.deps = deps
        sender = CommandSender(transport: deps.transport, clock: deps.clock, digest: deps.digest, log: deps.log)
    }

    /// Tests only, nil in the app: awaited right after the gate's decision at START and before this engine's
    /// own lock, so that a test can run another call in between (Project Agent addendum 3 to ORDER 3).
    var afterGateDecision: (@Sendable () async -> Void)? {
        get { lock.withLock { hookAfterGateDecision } }
        set { lock.withLock { hookAfterGateDecision = newValue } }
    }

    /// z7f (J1, fix 2): the token this engine holds for `serial`, for tests.
    func resetReadToken(serial: String) -> ResetReadToken? {
        lock.withLock { resetTokens[serial] }
    }

    /// z7f (J1, fix 2; #d990f35f, #b232f402): CR4's judgement as the page makes it, as its last step before the reset
    /// command: the stored state of `serial` and the phone's monotonic clock now, with the token this engine holds for
    /// it. The token is taken first, so it serves one judgement, held or refused; a new attempt is needed after either.
    /// `end`, `sessionStartMs`, `sessionStartMono` and `read` are the page's, from its last session (section 8).
    public func resetRefusal(serial: String, end: SessionEnd, sessionStartMs: UInt64, sessionStartMono: MonoReading?,
                             read: ResetRead) -> ResetTerm? {
        let token = lock.withLock { resetTokens.removeValue(forKey: serial) }
        guard let ring = (try? deps.state.read())?.rings[serial] else { return .reReadIncomplete }
        return Self.resetRefusal(ring: ring, end: end, sessionStartMs: sessionStartMs, sessionStartMono: sessionStartMono,
                                 read: read, serial: serial, token: token, nowMono: deps.clock.monotonic())
    }

    /// z7g (K3): how long CR4's page may still wait for the outbox to empty, from the token's monotonic reading; 0: stop
    /// before CR5 and reset nothing. Nil, nothing to count from: stop at once, with no judgement and no further ring step.
    /// It does not take the token and admits nothing: `resetRefusal` still checks `resetFreshMs` before CR6's commit.
    public func resetUploadTimeLeftMs(serial: String) -> UInt64? {
        guard let t = lock.withLock({ resetTokens[serial] }), let elapsed = deps.clock.monotonic()?.elapsedMs(since: t.mono)
        else { return nil }
        return Self.resetUploadShareMs - min(elapsed, Self.resetUploadShareMs)
    }

    /// Runs one session for the ring `serial`. `fromPairing` is true only for the wizard's R16 drain, which
    /// runs while the wizard holds the gate. Sessions of one ring are exclusive (`SessionGate`), and this
    /// engine runs one at a time: a call while one runs returns `.skipped(.alreadyRunning)` without touching
    /// the transport. `finishSoon` is the caller's background time running out (WP-D2 ruling 2): once it says true,
    /// the session, unless `fromPairing`, ends at its next yield point as for a waiting wizard; the fetch in flight
    /// is still sealed. Asked of this call's session only, so an expiry before it starts is not lost and one never
    /// reaches another caller's session on this shared engine.
    public func runSession(serial: String, fromPairing: Bool = false,
                           finishSoon: @escaping @Sendable () -> Bool = { false }) async -> SessionOutcome {
        await runSessionEnded(serial: serial, fromPairing: fromPairing, finishSoon: finishSoon).outcome
    }

    /// `runSession`, and how the session ended (WP-D2). z7f (J1, fix 2): `resetRead` is CR4's page's read, given only
    /// by the page's own sessions; a FINAL of such a session that completes that read leaves its token with this engine.
    public func runSessionEnded(serial: String, fromPairing: Bool = false, resetRead: ResetRead? = nil,
                                finishSoon: @escaping @Sendable () -> Bool = { false })
        async -> (outcome: SessionOutcome, end: SessionEnd) {
        var okEnd = SessionEnd.caughtUp
        let outcome = await run(serial: serial, fromPairing: fromPairing, resetRead: resetRead, finishSoon: finishSoon,
                                okEnd: &okEnd)
        switch outcome {
        case .ok: return (outcome, okEnd)
        case .skipped: return (outcome, .skipped)
        case .latched, .error: return (outcome, .error)
        }
    }

    /// The session; `okEnd` is how FINAL ended it, read when the outcome is `ok`.
    private func run(serial: String, fromPairing: Bool, resetRead: ResetRead?, finishSoon: @escaping @Sendable () -> Bool,
                     okEnd: inout SessionEnd) async -> SessionOutcome {
        // LIVE-1 (audit A): a live session that did not write OFF and the restore is cleaned up first, in its own connection
        // (authentication, OFF, restore). Nothing when no cleanup is pending; the gate decides as for any session. A cleanup
        // that failed at its connect or authentication ends this wake as this session would have failed there (audit
        // 5ac69fe3, N1): one wake adds to auth_fail_streak once, and waits for one connect.
        if !fromPairing, let failure = await LiveSession(serial: serial, deps: deps).cleanUp()?.failure {
            return end(serial: serial, failure, battery: nil, okEnd: .error)
        }
        // START, first step (amendment 17 G-5 rule 1): the gate decides in one locked step. When it refuses,
        // the session is skipped with no transport call, no state change and no START row tried.
        var decision = deps.gate.beginSession(serial: serial, fromPairing: fromPairing)
        if decision == .liveRunning {
            // LIVE-1: a live session gives way. It sends its OFF and restore and drops its link before this goes on.
            deps.log.note("drain", "a live session holds the ring: stopping it first")
            await deps.gate.stopLive(serial: serial)
            decision = deps.gate.beginSession(serial: serial, fromPairing: fromPairing)
        }
        if let hook = afterGateDecision { await hook() }
        switch decision {
        case .alreadyRunning, .liveRunning:   // live again: one started in between; this session is skipped
            deps.log.note("drain", "skipped: a session of this ring is running")
            return .skipped(.alreadyRunning)
        case .gateHeld:
            deps.log.note("drain", "skipped: the wizard holds the gate")
            return .skipped(.gateHeld)
        case .pairingWaits:
            deps.log.note("drain", "skipped: the wizard is waiting to start")
            return .skipped(.pairingWaits)
        case .started:
            break
        }
        defer { deps.gate.endSession(serial: serial) }
        // One engine has one transport, so it runs one session at a time, another ring's included. Refused
        // like the gate's refusals: that session owns the link.
        let free: Bool = lock.withLock {
            if running { return false }
            running = true
            resetTokens[serial] = nil   // z7f (J1): a session after the completing FINAL ends that read's judgement
            return true
        }
        guard free else {
            deps.log.note("drain", "skipped: a session is already running")
            return .skipped(.alreadyRunning)
        }
        defer { lock.withLock { running = false } }

        // START's rows (a3:299-302). A skip there is END(skipped): one disconnect, so that a ring the system
        // connected is not left connected with no session (Project Agent ruling S1; a3:295).
        let key: [UInt8]
        do {
            let state = try deps.state.read()
            guard state.rings[serial] != nil else { return await skip("no ring entry") }
            guard let k = try deps.keys.key(serial: serial), k.count == 16 else { return await noKey() }
            key = k
        } catch let error as KeyStoreError where error.wrongKeyLength {
            return await noKey()   // a stored item of another length is no key (WP-P ruling E)
        } catch {
            return await skip("state or key unreadable")
        }
        do {
            let state = try deps.state.refreshOutboxPause(nowMs: deps.clock.nowMs())
            if state.syncLatch != nil || state.drainPause != nil { return await skip("latch or drain pause") }
        } catch {
            return await skip("state unreadable")
        }

        let outcome: SessionOutcome
        var battery: BatchHeader.Battery?
        do {
            let zone = deps.zone.current()
            var state = try deps.state.recordZone(name: zone.name, utcOffsetS: zone.utcOffsetSeconds, nowMs: deps.clock.nowMs())
            if state.rings[serial]?.readAgainAskedMs != nil {   // PKG-7a: the owner's ask, here and never mid-session
                state = try deps.state.update { s in
                    guard var r = s.rings[serial], Self.takeReadAgain(&r, nowMs: deps.clock.nowMs()) else { return }
                    s.rings[serial] = r
                }
                deps.log.note("drain", "rebase: the owner asked to read the ring again; this session reads from the start")
            }
            guard let ring = state.rings[serial] else { throw StateStoreError.unreadable }
            let session = Session(serial: serial, key: key, id: deps.ids.uuid(), ring: ring, fromPairing: fromPairing,
                                  finishSoon: finishSoon)
            session.resetReadAsked = resetRead?.id
            deps.progress?.set(.connecting)
            let opened = await RingLink.withConnection(transport: deps.transport, clock: deps.clock,
                                                       connectTimeoutMs: Self.connectTimeoutMs, sender: sender) { link in
                await self.drain(session, link)
            }
            battery = session.battery
            okEnd = session.end
            switch opened {
            case .ran(let result): outcome = result
            case .connectFailed: outcome = .error(reason: "connect failed")
            case .connectTimedOut: outcome = .error(reason: "connect timed out")
            }
        } catch {
            // Before any connect: END disconnects as a skipped session does (ruling S1).
            await deps.transport.disconnect()
            outcome = .error(reason: "state commit failed")
        }

        if !fromPairing {
            if case .ok = outcome { deps.progress?.set(.done) } else { deps.progress?.set(.failed) }
        }
        // After `end` saved the session: the strip reads the state file again once the board is empty.
        defer { if fromPairing { deps.progress?.clear() } }
        // A28 §7.10: R16's session ended by a cancel of the wizard's run is no outcome of the ring's: nothing
        // of it is saved (gap-g3-1).
        if fromPairing && Task.isCancelled {
            deps.log.note("drain", "session cancelled: \(Self.describe(outcome)), not saved")
            return outcome
        }
        return end(serial: serial, outcome, battery: battery, okEnd: okEnd)
    }

    /// END: the disconnect happened in withConnection; now Schedule.afterSession, once, and the END line.
    private func end(serial: String, _ outcome: SessionOutcome, battery: BatchHeader.Battery?, okEnd: SessionEnd) -> SessionOutcome {
        let now = deps.clock.nowMs()
        var tellLow = false
        do {
            try deps.state.update { state in
                guard var ring = state.rings[serial] else { return }
                Schedule.afterSession(&ring, outcome: outcome, nowMs: now)
                if let battery {   // for the status screen (v3:1338)
                    tellLow = ring.takeBattery(percent: battery.percent, atMs: battery.atMs)
                }
                state.rings[serial] = ring
            }
            // Only once saved, so that a commit that fails cannot make it repeat. The level goes to the owner, never to the log.
            if tellLow, let battery {
                deps.notifier.notify(kind: "battery_low", text: "Your ring's battery is low: \(battery.percent)%. Charge it soon.")
            }
        } catch {
            deps.log.note("drain", "schedule not persisted")
        }
        deps.log.note("drain", "session ended: \(Self.describe(outcome, okEnd))")
        return outcome
    }

    // MARK: Session

    /// The session variables of C3-G2, and what the session carries into its batches.
    final class Session {
        let serial: String
        let key: [UInt8]
        let id: String
        let fromPairing: Bool
        let finishSoon: @Sendable () -> Bool
        /// The latest committed state of the ring, refreshed after every persist and before every decision
        /// that reads it, so that a concurrent upload result is never undone.
        var ring: RingState
        var rebaseUsed = false
        var acceptedAny = false
        var ownClockSeen = false
        /// An accepted fetch kept this session's own 0x42, new or delivered again, and no rollback took it back (WP-D2
        /// rulings R7, R7a'): only FINAL's caught up reads it. FRESH reads `ownClockSeen`, never rolled back: a delivered
        /// own 0x42 rules out a counter restart before this session's clock command (round 4 item 14).
        var ownClockKept = false
        var hadOkFetch = false
        var replayed: Bool
        var freshAfterEmpty = false
        var passes = 0
        /// Frames no row names: ignored, and counted in the log at the end of the session.
        var ignored = 0
        /// LIVE-1: the status byte of the restore's reply (`2f .. 23`), as hex; nil while none was read.
        var restoreStatus: String?
        var sentClockS: UInt64 = 0
        /// PKG-7 (S11): the monotonic reading taken with `sentClockS`.
        var sentMono: MonoReading?
        var fetchBackMs: UInt64
        var battery: BatchHeader.Battery?
        var clockSet: BatchHeader.ClockSet?
        var seq = 0
        var accepted = Set<RecordKey>()
        /// The last accepted record's ring_ms and the phone time at its fetch's summary: the anchor.
        var lastAccepted: (ringMs: UInt64, summaryAtMs: UInt64)?
        /// Tail fetches in a row (rule T), and flushes sent (for the END line).
        var tailFetches = 0
        var flushes = 0
        /// The yield was the background task's expiry, not a waiting wizard (for the FINAL line).
        var expired = false
        /// How FINAL ended the session.
        var end = SessionEnd.caughtUp
        var firstFetchStart: UInt64?
        /// The latest fetch start that skipped records, the records it skipped, and those it delivered (as a set, and in
        /// its order): the ACCEPT of a repeat at that start stops before a record only the repeat skips (WP-D round 3); a
        /// repeat that lacks a delivered one is no top (WP-D2 ruling R8' (b)), and if it lacks one past the marker, it
        /// stops before its first record the first read did not deliver before that one (R10). An earlier start is
        /// forgotten.
        var skipRepeat: (start: UInt64, skipped: Set<RecordKey>, delivered: Set<RecordKey>, records: [RingRecord])?
        /// A fetch of this session said bytes were left and none since brought anything new (ruling R8' (c)).
        var capPending = false
        /// The fetch in EVAL is a skip repeat that contradicts the first read whatever it brings (ruling R8' (b)), or
        /// follows a cap no fetch answered, so contradicts it if it brings nothing new (R8' (c)). ACCEPT and FRESH learn
        /// nothing from such a fetch (R8' addenda 3 and 4). A rollback (R8' (a)) is no top, but its own referee: it
        /// takes back the suspect ACCEPT's learning, and FRESH reads `ownClockSeen`, which no rollback takes back.
        var contradicts = false
        var afterCap = false
        /// Records a repeat skipped on both reads, left out for good, from any start of this session (WP-D2 ruling
        /// R4): a later fetch that skips only these is not repeated, and rule T ignores them.
        var leftOut = Set<RecordKey>()
        /// The marker an ACCEPT of this session took from a record only that fetch delivered (WP-D, cursor-3).
        var unconfirmed: Unconfirmed?
        /// The one fetch again from that ACCEPT's start, in flight.
        var confirming: Unconfirmed?
        /// A rollback set `replaying`; the next commit of a marker past it clears it (round 3 item 10).
        var replayingByRollback = false
        /// The marker at the start of the session: an earlier session delivered it.
        let startMarker: Marker?
        /// z7f (J1, fix 1): the reset re-read pending at the session's start; only that one can this session's FINAL
        /// complete.
        let readIdAtStart: String?
        /// z7f (J1, fix 2): the read CR4's page runs this session for; nil for any other session.
        var resetReadAsked: String?
        /// Flush-released frames (tag, then the payload after the reference's u32 time) no fetch delivered yet.
        var released: [[UInt8]] = []
        var releasedCount = 0
        var releasedFetched = 0
        /// For the log only: the records the current fetch's ACCEPT sealed, and the last confirmation's outcome.
        var fetchNew = 0
        var confirmation = "none"
        /// PKG-7: the ring_ms of the own 0x42 `ownClockKept` stands for (taken back with it).
        var ownClockKeptMs: UInt64?
        /// SYNC-PROGRESS: the cursor at PREP and the ring's counter then, estimated from the clock epoch; display only.
        var progressFrom: UInt64 = 0
        var progressTop: UInt64?

        init(serial: String, key: [UInt8], id: String, ring: RingState, fromPairing: Bool,
             finishSoon: @escaping @Sendable () -> Bool) {
            self.serial = serial
            self.key = key
            self.id = id
            self.fromPairing = fromPairing
            self.finishSoon = finishSoon
            self.ring = ring
            replayed = ring.replaying
            fetchBackMs = ring.fetchBackMs
            startMarker = ring.marker
            readIdAtStart = ring.resetReadId
        }
    }

    /// A marker one fetch delivered, with that fetch's start and the marker and cursor held before its ACCEPT, and
    /// the evidence fields and `accepted_any` as that ACCEPT would have left them without the marker's record, and
    /// `ownClockKept` before that fetch (WP-D2 ruling R7a').
    struct Unconfirmed {
        let key: RecordKey
        let start: UInt64
        let marker: Marker?
        let cursorMs: UInt64
        let lastNewDataMs: UInt64
        let lastEvidenceMs: UInt64
        let unreachableSuspected: Bool
        let acceptedAny: Bool
        let ownClockKept: Bool
        let ownClockKeptMs: UInt64?
    }

    /// A record's identity, (tag, ring_ms, body); `ctl` is not part of it (v3 A1).
    struct RecordKey: Hashable {
        let tag: UInt8
        let ringMs: UInt64
        let body: [UInt8]
        init(_ r: RingRecord) {
            tag = r.tag
            ringMs = r.ringMs
            body = r.body
        }
    }

    private enum Next {
        case prep, flush, fetch, fresh
        case final(FinalEntry)
        case end(SessionOutcome)
    }

    /// How FINAL was entered.
    private enum FinalEntry {
        /// By a FRESH row: the anchor when the session earned one.
        case normal
        /// At `passes` = 200: no anchor.
        case passLimit
        /// A yield to the wizard: no anchor, and `replaying` is never cleared.
        case yield
    }

    /// The yield (G-5 rule 7 as amendment 20 section 2 states it; the Project Agent's final ruling): for a session
    /// that is not `fromPairing`, once an `enterPairing()` call waits, every row whose Next is FLUSH or FETCH
    /// takes FINAL instead and its action is not performed: no REBASE, no cursor reset, no back-off step. The
    /// one exception, the ACCEPT row "new is not empty", seals first. So no fetch is sent after the call
    /// beyond the one already in flight. Each such row asks this before its action; nil: the row goes on.
    /// `finishSoon` saying true yields the same way (WP-D2 ruling 2).
    private func yieldPoint(_ s: Session) -> Next? {
        guard !s.fromPairing else { return nil }
        if s.finishSoon() {
            s.expired = true
            deps.log.note("drain", "yield: the background time ran out")
            return .final(.yield)
        }
        guard deps.gate.pairingWaits else { return nil }
        deps.log.note("drain", "yield: the wizard is waiting")
        return .final(.yield)
    }

    private func drain(_ s: Session, _ link: RingLink) async -> SessionOutcome {
        deps.progress?.set(.unlocking)
        var next = await auth(s, link)
        while true {
            switch next {
            case .prep: next = await prep(s, link)
            case .flush: next = await flush(s, link)
            case .fetch: next = await fetchAndCollect(s, link)
            case .fresh: next = fresh(s)
            case .final(let entered): next = final(s, entered: entered)
            case .end(let outcome):
                await readSensors(s, link, after: outcome)
                if s.ignored > 0 { deps.log.note("drain", "\(s.ignored) frames ignored") }
                if let status = s.restoreStatus { deps.log.note("drain", "daytime heart rate automatic: status \(status)") }
                // [M 9] and WP-D2 ruling 3: counts only, no record bytes; whether the flush hands over the tail.
                if s.flushes > 0 {
                    deps.log.note("drain", "flush: \(s.flushes) sent, \(s.releasedCount) released, \(s.releasedFetched) also fetched")
                }
                return outcome
            }
        }
    }

    /// METRICS-1: the sensors' modes, read in an ordinary sync once FINAL has saved everything: the outcome is decided, so
    /// no reply, refusal or silence can fail or latch the session. Not for the wizard's drain, CR4's re-read, or a session
    /// that yields; a wizard that comes, or the background time running out, ends the reads.
    private func readSensors(_ s: Session, _ link: RingLink, after outcome: SessionOutcome) async {
        guard outcome == .ok, !s.fromPairing, s.resetReadAsked == nil, s.end != .yield, s.end != .expiry else { return }
        await SensorIO.readAll(serial: s.serial, sender: sender, deps: deps) {
            !link.isLost && !s.finishSoon() && !deps.gate.pairingWaits
        }
    }

    /// END(skipped) from a START row: one disconnect, nothing else, and the schedule unchanged.
    private func skip(_ reason: String) async -> SessionOutcome {
        await deps.transport.disconnect()
        deps.log.note("drain", "skipped: \(reason)")
        return .skipped(.other)
    }

    public static let noKeyReason = "this ring's key is not on this phone"
    /// COLLECT's `2f 02 00 41` (v3:1064); the wizard's R16 then offers the bundling page (v3:1142).
    public static let fetchRefusedReason = "extended fetch refused"

    /// START with the ring's key absent from the key store (a phone restored from a backup, which carries no
    /// this-device-only item): as a skip, one disconnect; and the latch, so that no connect is armed for a
    /// session that cannot authenticate and the status screen says why (critic-signing-identity-keychain-4).
    /// Deviation from a3:299-300 (audit critic-4), accepted by the Project Agent: that START row skipped.
    private func noKey() async -> SessionOutcome {
        await deps.transport.disconnect()
        let now = deps.clock.nowMs()
        var latched = false
        do {
            try deps.state.update { state in
                guard state.syncLatch == nil else { return }   // a latch already set stays as it is
                state.syncLatch = Pause(reason: Self.noKeyReason, atMs: now)
                latched = true
            }
        } catch {
            deps.log.note("drain", "skipped: no ring key; latch not persisted")
            return .skipped(.other)
        }
        guard latched else {
            deps.log.note("drain", "skipped: no ring key")
            return .skipped(.other)
        }
        deps.log.note("drain", "latched: no ring key")
        deps.notifier.notify(kind: "sync_latch", text: "Ring sync stopped: \(Self.noKeyReason). Open the app to see why.")
        return .latched(reason: Self.noKeyReason)
    }

    // MARK: AUTH, AUTH_NONCE, AUTH_RESULT

    private func auth(_ s: Session, _ link: RingLink) async -> Next {
        if let end = await send(.nonce, s) { return end }
        let timer = link.arm(afterMs: Self.authTimeoutMs)
        var nonce: [UInt8]?
        while nonce == nil {
            switch await link.next() {
            case .notification(let bytes):
                let frames = Self.replyFrames(bytes)
                if let end = refusal(s, in: frames) { return end }
                guard let frame = frames.first(where: { $0.tag == 0x2f && $0.payload.first == 0x2c }) else {
                    s.ignored += max(frames.count, 1)
                    continue
                }
                guard frame.payload.count == 16 else { return .end(.error(reason: "nonce of another length")) }
                nonce = Array(frame.payload.dropFirst())
            case .timeout(let id) where id == timer: return .end(.error(reason: "no nonce"))
            case .lost: return .end(.error(reason: "link lost"))
            default: continue
            }
        }
        link.disarm(timer)
        let block: [UInt8]
        do {
            block = try Auth.block(nonce: nonce!, key: s.key, cipher: deps.cipher)
        } catch {
            return .end(.error(reason: "cipher failed"))
        }
        do {
            try await sender.send(.authenticate(block: block), context: context)
        } catch is GuardError {
            return latch(s, reason: "guard refused a frame")
        } catch {
            return authFailed(s, weight: Self.authLostWeight)   // the link was lost while the block was sent
        }
        let resultTimer = link.arm(afterMs: Self.authTimeoutMs)
        while true {
            switch await link.next() {
            case .notification(let bytes):
                let frames = Self.replyFrames(bytes)
                if let end = refusal(s, in: frames) { return end }
                guard let frame = frames.first(where: { $0.tag == 0x2f && $0.payload.count == 2 && $0.payload[0] == 0x2e }) else {
                    s.ignored += max(frames.count, 1)
                    continue
                }
                let result = frame.payload[1]
                guard result == 0x00 else {
                    return latch(s, reason: "authentication refused (result \(Self.hexByte(result)))")
                }
                link.disarm(resultTimer)
                if let end = persist(s, { $0.authFailStreak = 0 }) { return end }
                // LIVE-1: daytime heart rate back to AUTOMATIC first, so that a live session the app could not end (killed)
                // leaves CONNECTED_LIVE on until this sync at most. Its reply (0x23) is read in PREP's waits.
                if let end = await send(.daytimeHeartRateAuto, s) { return end }
                return .prep
            case .timeout(let id) where id == resultTimer: return authFailed(s, weight: Self.authSilenceWeight)
            case .lost: return authFailed(s, weight: Self.authLostWeight)
            default: continue
            }
        }
    }

    /// AUTH_RESULT without a result: the weight is added to `auth_fail_streak`; at 6 or more the latch is set
    /// in the same commit (amendment 14 G-2).
    private func authFailed(_ s: Session, weight: Int) -> Next {
        // A wait the wizard's cancel ended is no result of the ring's (A28 §7.10, gap-g3-1).
        if s.fromPairing && Task.isCancelled { return .end(.error(reason: "cancelled")) }
        let now = deps.clock.nowMs()
        var latched = false
        let reason = "authentication failed repeatedly"
        if let end = persist(s, { ring in
            ring.authFailStreak = ring.authFailStreak > Int.max - weight ? Int.max : max(ring.authFailStreak, 0) + weight
            latched = ring.authFailStreak >= Self.authLatchWeight
        }, alsoState: { state in
            if latched { state.syncLatch = Pause(reason: reason, atMs: now) }
        }) { return end }
        if latched {
            deps.notifier.notify(kind: "sync_latch", text: "Ring sync stopped: \(reason). Open the app to see why.")
            return .end(.latched(reason: reason))
        }
        return .end(.error(reason: weight == Self.authSilenceWeight ? "no authentication result" : "link lost"))
    }

    // MARK: PREP

    private func prep(_ s: Session, _ link: RingLink) async -> Next {
        // PREP's row leads to FLUSH: asked before it, no clock and no battery command is sent.
        if let yield = yieldPoint(s) { return yield }
        if deps.progress != nil { startProgress(s) }
        let now = deps.clock.nowMs()
        s.sentClockS = now / 1000
        s.sentMono = deps.clock.monotonic()
        if let end = await send(.setClock(unixSeconds: s.sentClockS, tzByte: 0), s) { return end }
        s.clockSet = BatchHeader.ClockSet(unixS: s.sentClockS, tzByte: 0, atMs: now)
        let settle = link.arm(afterMs: Self.clockSettleMs)
        settling: while true {
            switch await link.next() {
            case .notification(let bytes):
                let frames = Self.replyFrames(bytes)
                if let end = refusal(s, in: frames) { return end }
                s.ignored += ignoredCount(s, frames)
            case .timeout(let id) where id == settle: break settling
            case .lost: return .end(.error(reason: "link lost"))
            default: continue
            }
        }
        if let end = await send(.battery, s) { return end }
        let wait = link.arm(afterMs: Self.batteryTimeoutMs)
        while true {
            switch await link.next() {
            case .notification(let bytes):
                let frames = Self.replyFrames(bytes)
                if let end = refusal(s, in: frames) { return end }
                for frame in frames {
                    if let battery = Replies.battery(frame, atMs: deps.clock.nowMs()) {
                        s.battery = battery
                        link.disarm(wait)
                        return yieldPoint(s) ?? .flush
                    }
                }
                s.ignored += ignoredCount(s, frames)
            case .timeout(let id) where id == wait: return yieldPoint(s) ?? .flush   // battery null
            case .lost: return .end(.error(reason: "link lost"))
            default: continue
            }
        }
    }

    // MARK: FLUSH, FLUSH_WAIT

    private func flush(_ s: Session, _ link: RingLink) async -> Next {
        if let end = await send(.flush, s) { return end }
        s.flushes += 1
        var quiet = link.arm(afterMs: Self.quietMs)
        let bound = link.arm(afterMs: Self.flushBoundMs)
        defer { link.disarm(bound) }
        while true {
            switch await link.next() {
            case .notification(let bytes):
                link.disarm(quiet)
                quiet = link.arm(afterMs: Self.quietMs)
                let frames = Self.replyFrames(bytes)
                if let end = refusal(s, in: frames) { return end }
                for frame in frames {
                    if frame.tag == 0x29 {
                        link.disarm(quiet)
                        return yieldPoint(s) ?? .fetch
                    }
                    if frame.tag >= 0x41 {   // counted, not stored; kept to compare with what the fetch delivers [M 9]
                        s.releasedCount += 1
                        if frame.payload.count >= 4, s.released.count < Self.maxReleasedKept {
                            s.released.append([frame.tag] + frame.payload.dropFirst(4))
                        }
                    } else {
                        s.ignored += 1
                    }
                }
                if frames.isEmpty { s.ignored += 1 }
            case .timeout(let id) where id == quiet || id == bound: return .end(.error(reason: "flush timed out"))
            case .lost: return .end(.error(reason: "link lost"))
            default: continue
            }
        }
    }

    // MARK: FETCH, COLLECT

    private func fetchAndCollect(_ s: Session, _ link: RingLink) async -> Next {
        let start = s.confirming?.start
            ?? (s.ring.marker != nil ? (s.ring.cursorMs > s.fetchBackMs ? s.ring.cursorMs - s.fetchBackMs : 0) : s.ring.cursorMs)
        let back = s.confirming != nil ? "again" : s.ring.marker != nil ? String(s.fetchBackMs) : "none"
        if s.firstFetchStart == nil { s.firstFetchStart = start }
        if let board = deps.progress, board.current?.phase != .reading { board.set(.reading) }
        // drain-6: the 180-day reference from the marker's record on, except in the confirmation's re-read, whose
        // records are searched for a marker only EVAL knows.
        var parser = EnvelopeParser(referenceFrom: s.confirming == nil ? s.ring.marker.map { ($0.tag, $0.ringMs) } : nil)
        var chunkBytes = 0
        var damaged = false
        link.dropNotifications()
        let sentAtMs = deps.clock.nowMs()
        if let end = await send(.fetch(startMs: start), s) { return end }
        var summary: FetchSummary?
        var parse = FetchParse(records: [], damaged: false)
        var doneAtMs: UInt64?
        s.fetchNew = 0
        // One counts-only line per fetch sent, after its EVAL (audit drain-2: M 6 to 10 and M 24). No ring_ms, no
        // record byte: below start and descents show a ring that delivers in storage order after a reboot [M 8].
        defer {
            let records = parse.records
            let result = summary.map { Self.hexByte($0.result) } ?? "none"
            let n = summary.map { String($0.count) } ?? "none"
            let left = summary.map { String($0.bytesLeft) } ?? "none"   // rule T reads it (WP-D2 ruling 1)
            let below = records.filter { $0.ringMs < start }.count
            let descents = zip(records, records.dropFirst()).filter { $1.ringMs < $0.ringMs }.count
            let far = parse.skipped.count
            let doneMs = doneAtMs ?? deps.clock.nowMs()
            let ms = doneMs >= sentAtMs ? doneMs - sentAtMs : 0   // the wall clock may step back
            deps.log.note("drain", "fetch: back \(back), result \(result), n \(n), left \(left), envelopes \(parser.envelopes), records \(records.count), new \(s.fetchNew), far ahead \(far), below start \(below), descents \(descents), \(chunkBytes) bytes, \(ms) ms")
        }
        var quiet = link.arm(afterMs: Self.quietMs)
        var bound = link.arm(afterMs: Self.collectBoundMs)
        defer {
            link.disarm(quiet)
            link.disarm(bound)
        }
        while true {
            switch await link.next() {
            case .notification(let bytes):
                link.disarm(quiet)
                quiet = link.arm(afterMs: Self.quietMs)
                let (frames, leftover, leftoverIs2f) = Self.split(bytes)
                if leftover {
                    if bytes.first == 0x2f || leftoverIs2f || frames.contains(where: { $0.tag == 0x2f }) {
                        damaged = true   // v3 G2 "Frames": leftover bytes in a notification with a 0x2f frame
                    } else {
                        s.ignored += 1   // not a fetch notification
                        continue
                    }
                }
                for frame in frames {
                    if frame.tag == 0x2f, frame.payload.first == 0x43 {
                        chunkBytes += frame.payload.count
                        if chunkBytes > Self.maxFetchBytes {
                            return .end(.error(reason: "fetch too large"))   // the parser is dropped with the fetch
                        }
                        if !damaged { parser.push(chunkPayload: frame.payload) }
                        link.disarm(bound)
                        bound = link.arm(afterMs: Self.collectBoundMs)
                    } else if let answer = FetchSummary.parse(frame) {
                        let at = deps.clock.nowMs()
                        summary = answer
                        doneAtMs = at
                        parse = parser.finish()
                        return evaluate(s, summary: answer, parse: parse, damaged: damaged || parse.damaged, start: start,
                                        summaryAtMs: at)
                    } else if frame == Frame(tag: 0x2f, payload: [0x00, 0x41]) {
                        return .end(.error(reason: Self.fetchRefusedReason))
                    } else if let end = refusal(s, in: [frame]) {
                        return end
                    } else if frame.tag == 0x2f, frame.payload == [0x2f, 0x00] {
                        return .end(.error(reason: "the ring answered 0x2f, code 00"))
                    } else {
                        s.ignored += 1
                    }
                }
            case .timeout(let id) where id == quiet || id == bound:
                return .end(.error(reason: "fetch timed out"))
            case .lost:
                return .end(.error(reason: "link lost"))
            default:
                continue
            }
        }
    }

    // MARK: EVAL

    private func evaluate(_ s: Session, summary: FetchSummary, parse: FetchParse, damaged: Bool, start: UInt64,
                          summaryAtMs: UInt64) -> Next {
        // WP-D (critic-far-future-record-cursor-1): a record more than 180 days above what the fetch delivered
        // before it is no longer damage, which a record stored on the ring repeats at every fetch from that
        // cursor, re-pairing included. The fetch is repeated once, so that damage in transit is still read again
        // (G2 rule 7's intent). What both reads skip is left out for good. A record only the repeat skips jumped
        // in transit, or was written between the reads as a delta from a skipped record: the ACCEPT stops before
        // it, so the cursor never passes it, and a later fetch reads it again.
        var keep = parse.records.count
        var cut = false
        // WP-D2 ruling R8': a fetch that contradicts an earlier answer of this session is never the top and teaches
        // nothing that rests on reaching the top or on absence: (a) it rolls back an ACCEPT; (b) it is a skip repeat
        // that lacks a record the first read from its start delivered; (c) a fetch before it said bytes were left and
        // none since brought anything new. The main ACCEPT and the [M 7] row check these, and no path learns `ff_at_top`
        // from it; ACCEPT and FRESH check (b) and (c) through `s` (addendum 4). Rule T cannot fire on it: (a)
        // and (b) follow a fetch that ended the row of tail fetches, and a tail fetch brings something new, which ends
        // (c). The empty return after a rollback keeps the false the rolled-back ACCEPT set.
        var rolledBack = false
        let short = s.skipRepeat.map { $0.start == start && !$0.delivered.isSubset(of: Set(parse.records.map(RecordKey.init))) } ?? false
        let afterCap = s.capPending
        if summary.bytesLeft > 0 { s.capPending = true }
        s.contradicts = short
        s.afterCap = afterCap
        let tails = s.tailFetches   // rule T counts tail fetches in a row: every other fetch ends the row
        s.tailFetches = 0
        let leftOut = s.leftOut   // as earlier fetches left it (R4): the repeat below adds to it after rule T
        if !damaged, !parse.skipped.isEmpty {
            let skipped = Set(parse.skipped.map(RecordKey.init))
            if let first = s.skipRepeat, first.start == start {
                s.leftOut.formUnion(skipped.intersection(first.skipped))
                if let i = parse.skipped.firstIndex(where: { !first.skipped.contains(RecordKey($0)) }) {
                    keep = parse.skippedAt[i]
                    cut = true
                    deps.log.note("drain", "fetch: stopping before a record only the repeat skipped")
                }
            } else if !skipped.isSubset(of: leftOut) {   // R4: what both reads of a repeat skipped needs no third
                if let yield = yieldPoint(s) { return yield }
                s.skipRepeat = (start, skipped, Set(parse.records.map(RecordKey.init)), parse.records)
                deps.log.note("drain", "fetch: \(parse.skipped.count) more than 180 days above the records before; fetching again")
                return .fetch
            }
        }
        // WP-D2 ruling R10 (amended): a repeat that lacks a record X its first read delivered past the marker, and this
        // session has not accepted (R8' (b)), stops before its first record the first read did not deliver before X:
        // one placed after X, or one written between the reads. So the cursor never passes X. A record before the
        // marker is a replay the ACCEPT would not take (drain-6): no cut for it. A cut is no top. The next fetch starts
        // above S (the cursor moved), or FINAL ends the session (nothing new kept), so no repeat from S recurs, and the
        // pass limit bounds the rest.
        if !damaged, short, let first = s.skipRepeat {
            let keys = Set(parse.records.map(RecordKey.init))
            let order = first.records.map(RecordKey.init)
            let past = s.ring.marker.flatMap { position(of: $0, in: first.records) }.map { $0 + 1 } ?? 0   // all, if none
            if let x = order[past...].firstIndex(where: { !keys.contains($0) && !s.accepted.contains($0) }) {
                let before = Set(order[..<x])
                if let i = parse.records.firstIndex(where: { !before.contains(RecordKey($0)) }), i < keep {
                    keep = i
                    cut = true
                    deps.log.note("drain", "fetch: stopping before a record the first read did not deliver before one the repeat lacks")
                }
            }
        }
        if damaged {
            let now = deps.clock.nowMs()
            var pause = false
            if let end = persist(s, { ring in
                ring.damagedStreak = ring.damagedStreak < Int.max ? max(ring.damagedStreak, 0) + 1 : Int.max
                pause = ring.damagedStreak >= 2
            }, alsoState: { state in
                if pause && state.drainPause == nil { state.drainPause = Pause(reason: StateStore.pauseDamaged, atMs: now) }
            }) { return end }
            return .end(.error(reason: "damaged fetch"))
        }
        // v3 G1 "Summary" [M 9]: `n` is logged against the parsed count; a mismatch has no effect. Two
        // numbers, no record bytes.
        if Int(summary.count) != parse.records.count + parse.skipped.count {
            deps.log.note("drain", "fetch summary n = \(summary.count), \(parse.records.count + parse.skipped.count) records parsed")
        }
        if !s.released.isEmpty {
            let fetched = Set(parse.records.map { [$0.tag] + $0.body })
            let before = s.released.count
            s.released.removeAll { fetched.contains($0) }
            s.releasedFetched += before - s.released.count
        }
        if !parse.skipped.isEmpty {
            deps.log.note("drain", "fetch: \(parse.skipped.count) skipped, more than 180 days above the records before")
        }
        if let end = refreshRing(s) { return end }
        // `damaged_streak` is zeroed only by a non-empty ACCEPT (C3-G2, Project Agent ruling m4): a clean fetch
        // that accepts nothing leaves the row of damaged fetches standing, so damaged and clean-but-empty
        // fetches in turn still reach the drain pause.
        let records = parse.records
        if let u = s.unconfirmed, records.contains(where: { RecordKey($0) == u.key }) { s.unconfirmed = nil }   // twice
        if let c = s.confirming {
            s.confirming = nil
            if records.contains(where: { RecordKey($0) == c.key }) {
                s.confirmation = "delivered"
                if summary.bytesLeft > 0 {
                    // WP-D2 (drain-3): a re-read the ring cut at its cap proves the record, not that the ff before was
                    // at the top. No `ff_at_top`; no top for FRESH's rules, `replaying` or the anchor: FINAL as after
                    // a cut, unless the re-read brought new records; the next session reads on from the marker.
                    cut = true
                    deps.log.note("drain", "ff at the top: the marker's record was delivered again, below the cap")
                } else {
                    // Delivered again, so the ff before was the top [M 7]; the marker is found below as usual. Unless this
                    // fetch contradicts an earlier answer (R8'): it teaches nothing (ruling R8' addendum).
                    if !s.ring.ffAtTop, !short, !afterCap, let end = persist(s, { $0.ffAtTop = true }) { return end }
                    deps.log.note("drain", "ff at the top: the marker's record was delivered again")
                }
            } else if !records.isEmpty || summary.result == 0x00 || summary.result == 0xff {
                // The marker's record was damaged in transit: back to the marker before it, read from this fetch.
                // 00 with nothing (round 4 item 14) proves nothing either way: no `ff_at_top`, but back all the same,
                // so a spurious marker never holds the cursor; the next session reads from the marker before. So does
                // ff with nothing (WP-D2, drain-8): the ring delivered records from that start before, so one of the
                // two answers was a fault; keeping the marker kept a shifted one, its anchor and `ff_at_top`.
                // No anchor: that ACCEPT took it from the damaged record, and an earlier fetch's is none (item 8).
                // `replaying` until a marker past the rollback is committed (item 10): if that commit fails, the
                // next session reads the records the rolled-back ACCEPT sealed as a replay, with no evidence and
                // no anchor from them.
                s.confirmation = "rolled back"
                rolledBack = true
                if let end = rollBack(s, to: c) { return end }
                deps.log.note("drain", "ff at the top: the marker's record was not delivered again")
                if records.isEmpty { return .fresh }
            }
        }
        let marker = s.ring.marker
        let result = summary.result
        if result == 0x00, marker == nil {
            // Never the top (WP-D2 ruling R5b): one empty 00 from a ring with no marker may be a fault, as R5's ff.
            let kept = Array(records.prefix(keep))
            return accept(s, new: kept.filter { !s.accepted.contains(RecordKey($0)) }, fetched: kept,
                          markerFound: false, reachedTop: false, skipped: !parse.skipped.isEmpty, cut: cut,
                          summary: summary, start: start, summaryAtMs: summaryAtMs)
        }
        if result == 0x00, let marker, let position = position(of: marker, in: records) {
            let kept = Array(records.prefix(max(keep, position + 1)))
            let new = kept[(position + 1)...].filter { !s.accepted.contains(RecordKey($0)) }
            // Rule T (WP-D2 ruling 1): a fetch at the top (`bytes_left` 0, under 32 records past the marker, not cut,
            // nothing skipped but what an earlier fetch left out for good) whose last record is new is the ring's
            // live tail, which R16 showed never ends. Replays before the marker do not count (R1): `fetch_back_ms` at
            // 1000 holds a second of tail. The third in a row leaves its new records on the ring for the next
            // session and ends as a fetch with nothing new: the marker stays on the record the fetch before
            // accepted last and this one delivered again, so FRESH runs, FINAL anchors on a record delivered twice,
            // and `replaying` may clear.
            if !cut, summary.bytesLeft == 0, records.count - position - 1 < Self.tailRecords,
               parse.skipped.allSatisfy({ leftOut.contains(RecordKey($0)) }), let last = new.last, last == records.last {
                if tails + 1 >= Self.tailFetches {
                    deps.log.note("drain", "tail: \(new.count) new left for the next session")
                    return accept(s, new: [], fetched: Array(records.prefix(position + 1)), markerFound: true,
                                  reachedTop: true, skipped: !parse.skipped.isEmpty, cut: false, summary: summary,
                                  start: start, summaryAtMs: summaryAtMs)
                }
                s.tailFetches = tails + 1
            }
            return accept(s, new: new, fetched: kept, markerFound: true, reachedTop: !cut && !rolledBack && !short && !afterCap && position == records.count - 1,
                          skipped: !parse.skipped.isEmpty, cut: cut, summary: summary, start: start, summaryAtMs: summaryAtMs)
        }
        if marker != nil, result == 0x00 || result == 0xff {
            if s.fetchBackMs < 1000 {
                if let yield = yieldPoint(s) { return yield }
                s.fetchBackMs = s.fetchBackMs < 100 ? 100 : 1000   // in memory until a fetch is accepted
                return .fetch
            }
            if result == 0xff, s.hadOkFetch || s.ring.ffAtTop {
                s.fetchBackMs = s.ring.fetchBackMs
                // WP-D (critic-far-future-record-cursor-3): this session took the marker from a record that one
                // fetch delivered and none since. A corrupt last record, under 180 days ahead, also gets ff here,
                // and FRESH on it sent a FINAL anchor at its ring_ms, kept the cursor above the data, and set
                // `ff_at_top` and later `own_clock_missed` for good. That fetch is made once again, without a
                // rebase, on a ring that learned `ff_at_top` too: EVAL learns if it delivers the record again.
                if let u = s.unconfirmed {
                    if let yield = yieldPoint(s) { return yield }
                    s.unconfirmed = nil
                    s.confirming = u
                    deps.log.note("drain", "ff at the top: fetching the marker's record again")
                    return .fetch
                }
                // [M 7]: the ring answers ff at the top of its buffer. Not a fetch that contradicts an earlier one (R8'),
                // nor a capped ff (R2b), nor the session's first fetch (ruling R9: one ff there may be a fault, as R5's).
                let contradicts = rolledBack || short || afterCap
                if !contradicts, let end = persist(s, { $0.ffAtTop = true }) { return end }
                s.freshAfterEmpty = !contradicts && s.hadOkFetch && summary.bytesLeft == 0
                return .fresh
            }
            if !s.rebaseUsed {
                if let yield = yieldPoint(s) { return yield }
                deps.log.note("drain", "rebase: marker lost")
                return rebase(s, restartSignal: false)
            }
            // WP-D2 (drain-5): the marker this session took from a record one fetch delivered, maybe shifted in
            // transit, is taken back, so that the cursor does not wait above the data for a later complete session.
            if let u = s.unconfirmed {
                s.unconfirmed = nil
                if let end = rollBack(s, to: u) { return end }
                deps.log.note("drain", "marker lost: the marker this session took is taken back")
            }
            return .end(.error(reason: "marker lost"))
        }
        if result == 0xff, marker == nil {
            // Unreachable today: no marker comes with cursor 0 on every path that writes them (WP-D choice (a),
            // checked by DrainWorld.session). A resume cursor (WP-R) would reach it: see Envelope.swift's jump check.
            if s.ring.cursorMs > 0 {
                if let yield = yieldPoint(s) { return yield }
                deps.log.note("drain", "cursor reset: ff without a marker")
                if let end = persist(s, { ring in
                    ring.cursorMs = 0
                    ring.replaying = true
                }) { return end }
                s.replayed = true
                return .fetch
            }
            s.hadOkFetch = true   // an empty buffer
            // Not `fresh_after_empty` (WP-D2 ruling R5): one ff from a ring with no marker may be a fault, so the
            // session ends stopped short, never caught up. Nor would it clear `replaying`: after a rebase or a cursor
            // reset the ring held records, so ff at 0 does not show that the re-read is done (found by the model
            // test with one refused start during a re-read). A ring that is really empty clears it later, at the
            // first empty fetch at the top.
            s.freshAfterEmpty = false
            return .fresh
        }
        return .end(.error(reason: "fetch result \(Self.hexByte(result))"))
    }

    /// Takes back the ACCEPT that took the marker from `c`'s record: marker, cursor, evidence and `ownClockKept` as
    /// before it, no anchor (item 8), and `replaying` until a marker past the rollback is committed (item 10): if that
    /// commit fails, the next session reads the records the rolled-back ACCEPT sealed as a replay.
    private func rollBack(_ s: Session, to c: Unconfirmed) -> Next? {
        let setReplaying = !s.ring.replaying
        if let end = persist(s, { ring in
            ring.marker = c.marker
            ring.cursorMs = c.cursorMs
            ring.replaying = true
            ring.lastNewDataMs = c.lastNewDataMs
            ring.lastEvidenceMs = c.lastEvidenceMs
            ring.unreachableSuspected = c.unreachableSuspected
        }) { return end }
        if setReplaying { s.replayingByRollback = true }
        s.lastAccepted = nil
        s.acceptedAny = c.acceptedAny
        s.ownClockKept = c.ownClockKept   // R7a': an own 0x42 only the rolled-back fetch delivered vouches for nothing
        s.ownClockKeptMs = c.ownClockKeptMs
        return nil
    }

    /// REBASE: cursor 0, no marker, no back-off, `replaying`; on a restart signal also `unreachable_suspected`
    /// and `last_evidence_ms` = now (and, for the clock signal, `own_clock_missed`, set by the caller).
    private func rebase(_ s: Session, restartSignal: Bool, setOwnClockMissed: Bool = false) -> Next {
        let now = deps.clock.nowMs()
        if let end = persist(s, { ring in
            ring.cursorMs = 0
            ring.marker = nil
            ring.fetchBackMs = 0
            ring.replaying = true
            if setOwnClockMissed { ring.ownClockMissed = true }
            if restartSignal {
                ring.unreachableSuspected = true
                ring.lastEvidenceMs = now
            }
        }) { return end }
        s.rebaseUsed = true
        s.replayed = true
        s.fetchBackMs = 0
        s.replayingByRollback = false   // a replay now
        s.unconfirmed = nil   // defensive: after a rebase only an ACCEPT, which sets it anew, leads to the ff row
        return .fetch
    }

    // MARK: ACCEPT

    /// `reachedTop`: the fetch delivered nothing beyond the marker (or nothing at all).
    /// `skipped`: the fetch skipped records (no anchor from it).
    /// `cut`: the repeat stopped before a record only it skipped, which is still to be read (round 3 item 2).
    private func accept(_ s: Session, new: [RingRecord], fetched: [RingRecord], markerFound: Bool, reachedTop: Bool,
                        skipped: Bool, cut: Bool, summary: FetchSummary,
                        start: UInt64, summaryAtMs: UInt64) -> Next {
        let now = deps.clock.nowMs()
        let keptBefore = s.ownClockKept
        let keptBeforeMs = s.ownClockKeptMs
        if let own = fetched.first(where: { isOwnClock($0, s) }) {   // R7a': new, or delivered again
            // PKG-7 (F8): the first copy kept since `ownClockKept` was last false; a rollback takes both back.
            if !s.ownClockKept || s.ownClockKeptMs == nil { s.ownClockKeptMs = own.ringMs }
            s.ownClockKept = true
        }
        guard let last = fetched.last, !new.isEmpty else {
            // New is empty: when the fetch held records, the marker moves to its last record (a14 G-2). That
            // record is the marker found or one accepted earlier in this session: delivered twice.
            if let last = fetched.last {
                let marker = Marker(tag: last.tag, ringMs: last.ringMs, bodySha256: KeyHash.sha256Hex(key: last.body, digest: deps.digest))
                let moved = s.ring.marker != marker   // item 20: only a marker past the rollback ends its `replaying`
                if let end = persist(s, { ring in
                    ring.marker = marker
                    ring.cursorMs = last.ringMs
                    if !s.contradicts, !s.afterCap, !ring.replaying { ring.fetchBackMs = s.fetchBackMs }   // R8' addendum 3; PKG-7 W
                    if s.replayingByRollback, moved { ring.replaying = false }
                }) { return end }
                if moved { s.replayingByRollback = false }
            }
            s.hadOkFetch = true
            // Deviation (conservative; reported): `fresh_after_empty` only when the fetch reached the top, i.e.
            // it delivered nothing beyond the marker. A fetch whose later records were all accepted earlier in
            // this session is a re-read after a rebase that has not reached the top; clearing `replaying` at
            // FINAL then would let the next session deliver the records this session accepted after that
            // fetch's last record again as new data, with an anchor on an old record (found by the model test
            // with a ring that delivers in storage order after a counter restart). `replaying` stays set until
            // an empty fetch at the top. Nor when the ring said bytes are left (WP-D2 ruling R2): a capped fetch that
            // ends at the marker is no top, so it ends stopped short and keeps `replaying`.
            s.freshAfterEmpty = reachedTop && summary.bytesLeft == 0
            if summary.bytesLeft > 0 { deps.log.note("drain", "bytes left with nothing delivered") }
            // Round 4 item 18: a fetch that skipped records need not have ended at the top, so an earlier fetch's
            // pair (cut at the event cap, perhaps) is no anchor; the next clean session anchors. Nor does one the
            // ring cut at its cap (WP-D2, drain-3).
            if skipped || summary.bytesLeft > 0 { s.lastAccepted = nil }
            // Round 4 item 19: after a cut a record above is still to be read, so this is no top. None of FRESH's
            // rules (its own 0x42 may lie above the cut) and no third read: the next session reads from here.
            if cut { return .final(.normal) }
            return .fresh
        }
        let own = new.filter { isOwnClock($0, s) }
        let marker = Marker(tag: last.tag, ringMs: last.ringMs, bodySha256: KeyHash.sha256Hex(key: last.body, digest: deps.digest))
        let snapshot: AppState
        do { snapshot = try deps.state.read() } catch { return .end(.error(reason: "state unreadable")) }
        var batches: [(id: String, body: [UInt8])] = []
        var entries: [OutboxEntry] = []
        for part in BatchSplit.parts(new) {
            let id = deps.ids.uuid()
            let header = makeHeader(s, batchId: id, final: false, cursorStartMs: start, cursorEndMs: part.last!.ringMs,
                                    capturedAtMs: summaryAtMs, anchor: nil, state: snapshot)
            batches.append((id, BatchFile.encode(headerJSON: header.json(), records: part)))
            entries.append(OutboxEntry(batchId: id, serial: s.serial, file: id + ".orb", attempts: 0, nextTryMs: 0,
                                       fetchedAtMs: now, ownClockRecords: part.filter { isOwnClock($0, s) }.count,
                                       tzAtMs: header.carriedTzAtMs))
            s.seq += 1
        }
        let newData = new.count > own.count
        let held = (marker: s.ring.marker, cursorMs: s.ring.cursorMs, acceptedAny: s.acceptedAny)
        // The evidence without the last record, for a rollback that takes it back (round 3, item 1).
        let rest = new.dropLast()
        let restOwn = rest.contains { isOwnClock($0, s) }
        let restNewData = rest.contains { !isOwnClock($0, s) }
        var without = (lastNewDataMs: UInt64(0), lastEvidenceMs: UInt64(0), unreachableSuspected: false)
        var clockLearned = false
        do {
            let state = try deps.state.update(sealing: batches) { state in
                guard var ring = state.rings[s.serial] else { throw StateStoreError.unreadable }
                if s.replayingByRollback { ring.replaying = false }
                // R8' addenda 3 and 4: from a skip repeat that lacks a record the first read delivered, no widening,
                // clock record, evidence or anchor is learned (it may be the wrong one of the two); a later fetch
                // teaches them. New records answer a cap, so (c) does not apply here.
                let learns = !s.contradicts
                without = (ring.lastNewDataMs, ring.lastEvidenceMs, ring.unreachableSuspected && !(restOwn && learns))
                if !ring.replaying, markerFound, restNewData, learns { without = (now, now, false) }
                ring.marker = marker
                ring.cursorMs = last.ringMs
                Self.dropForeignRead(&ring, s)
                if learns, !ring.replaying { ring.fetchBackMs = s.fetchBackMs }   // PKG-7 rule W: none learned in a re-read
                ring.damagedStreak = 0
                if !own.isEmpty, learns {
                    clockLearned = !ring.clockRecordKnown
                    ring.clockRecordKnown = true
                    ring.unreachableSuspected = false
                }
                // Evidence rule 2 (C3-G1, Y G-1): only a found marker, outside a replay, with a record other
                // than the session's own 0x42; the own 0x42 alone moves neither time.
                if !ring.replaying, markerFound, newData, learns {
                    ring.lastNewDataMs = now
                    ring.lastEvidenceMs = now
                    ring.unreachableSuspected = false
                }
                state.rings[s.serial] = ring
                state.outbox.append(contentsOf: entries)
            }
            s.ring = state.rings[s.serial]!
        } catch {
            return .end(.error(reason: "state commit failed"))
        }
        if clockLearned { deps.log.note("drain", "clock record known: the ring logs the clock command") }   // [M 10]
        s.fetchNew = new.count
        if s.ring.replaying { s.fetchBackMs = s.ring.fetchBackMs }   // PKG-7 rule W: back to the kept step after a found marker
        s.capPending = summary.bytesLeft > 0   // R8' (c): new records answer an earlier cap
        s.replayingByRollback = false
        if !own.isEmpty { s.ownClockSeen = true }
        s.acceptedAny = true
        s.hadOkFetch = true
        s.freshAfterEmpty = false
        // An earlier fetch of this session, or of an earlier session, delivered the marker's record too.
        let twice = s.accepted.contains(RecordKey(last)) || s.startMarker.map { position(of: $0, in: [last]) != nil } ?? false
        s.unconfirmed = twice ? nil : Unconfirmed(key: RecordKey(last), start: start, marker: held.marker, cursorMs: held.cursorMs,
                                                  lastNewDataMs: without.lastNewDataMs,
                                                  lastEvidenceMs: without.lastEvidenceMs,
                                                  unreachableSuspected: without.unreachableSuspected,
                                                  acceptedAny: held.acceptedAny || !rest.isEmpty, ownClockKept: keptBefore,
                                                  ownClockKeptMs: keptBeforeMs)
        for record in new { s.accepted.insert(RecordKey(record)) }
        // The anchor never comes from the first record of a fetch, lone or not: nothing checks its ring_ms
        // (critic-far-future-record-cursor-2). Nor from a fetch that skipped records: a record kept after a skip
        // may share its corrupt clock. Round 3 item 8: only the session's last accepting fetch gives the anchor, so
        // one that gives none clears an earlier fetch's (cut at the event cap, its last record may lie hours below
        // its summary time). So does a later fetch with nothing new that skipped (round 4 item 18, above), and a fetch
        // the ring cut at its cap, whose last record may lie hours below its summary time (WP-D2, drain-3).
        s.lastAccepted = !s.contradicts && !skipped && summary.bytesLeft == 0 && (new.count > 1 || new.last != fetched.first)
            ? (new.last!.ringMs, summaryAtMs) : nil
        for entry in entries { deps.sink.sealed(batchId: entry.batchId) }
        if let top = s.progressTop {
            deps.progress?.read(SyncProgress.fraction(start: s.progressFrom, cursor: s.ring.cursorMs, top: top))
        }
        s.passes += 1
        if s.passes >= Self.maxPasses { return .final(.passLimit) }
        return yieldPoint(s) ?? .flush   // the records are sealed first
    }

    // MARK: PKG-7

    /// D4, at FINAL: the own 0x42 R7 trusts (the first copy an accepted fetch kept, not taken back by a rollback) against
    /// the chain's reference. Its epoch is the phone time it carries less its ring_ms, taken back to the chain's clock by
    /// the phone clock's steps the monotonic clock measured since the reference (S11).
    /// - The counter went back below the reference's (S10): a restart, whatever the epoch did. Sticky; the crossover
    ///   re-read follows.
    /// - The zero moved forward 10 min or more, or beyond the tolerance when the monotonic clock does not link the two
    ///   (a phone step may then hide part of a restart's jump): a restart or a stall. Sticky; no re-read.
    /// - Otherwise the reference follows (drift, a stall under 10 min, a phone step the monotonic clock measured), with a
    ///   `clock:` line when the move exceeds the tolerance. Backward moves beyond the tolerance follow only when the
    ///   monotonic clock links the two (no phone step can be among them) and stay under 10 min; else the reference stays
    ///   and the predicate fails on `at_ms` (a phone clock set back may hide a restart); `frozen_since_ms` marks it for
    ///   re-anchor (G8) until the reference follows again.
    /// Returns the log lines, written after the commit.
    private func epochStep(_ s: Session, _ ring: inout RingState, now: UInt64, monoNow: MonoReading?) -> [String] {
        guard s.ownClockKept, let ownMs = s.ownClockKeptMs else { return [] }
        let at = s.sentClockS * 1000
        guard let e = ring.clockEpoch else {
            ring.clockEpoch = ClockEpoch(epochMs: Int64(at) - Int64(ownMs), atMs: at, offsetMs: 0, mono: s.sentMono, spanMs: 0)
            // Rule CLEAN: the clean time into this link's clock frame, through the monotonic clock; dropped when unlinked.
            if let clean = ring.cleanBeforeMs {
                if let f = ring.cleanFrame, let fm = f.mono, let elapsed = s.sentMono?.elapsedMs(since: fm) {
                    var step = (Int64(at) - Int64(f.wallMs)) - Int64(elapsed)
                    if abs(step) <= 2_000 { step = 0 }
                    ring.cleanBeforeMs = UInt64(max(0, Int64(clean) + step))
                } else {
                    ring.cleanBeforeMs = nil
                }
            }
            ring.cleanFrame = nil
            return aboveTheCounter(s, &ring, ownMs: ownMs, at: at, now: now, monoNow: monoNow)
        }
        var lines: [String] = []
        var step: Int64 = 0
        var linked = false
        var span = at > e.atMs ? at - e.atMs : 0
        if let em = e.mono, let elapsed = s.sentMono?.elapsedMs(since: em) {
            linked = true
            span = elapsed
            step = (Int64(at) - Int64(e.atMs)) - Int64(span)
            if abs(step) <= 2_000 { step = 0 }   // whole seconds and the two readings
            // A3 (CLOCK_MONOTONIC_RAW runs at the phone's crystal, up to 50 ppm off network time): a step within that drift
            // is not logged as a move of the phone's clock. The line only; `step` and every decision are as before.
            if abs(step) > 2_000 + Int64(span / Self.monoDriftDivisor) {
                lines.append("clock: the phone's clock moved \(step / 1000) s against its monotonic clock")
            }
        }
        let offset = e.offsetMs + step
        let epoch = Int64(at) - offset - Int64(ownMs)
        let tol = Int64(Self.epochToleranceMs + span / Self.epochDriftDivisor)
        let jump = epoch - e.epochMs
        let ownRef = Int64(e.atMs) - e.offsetMs - e.epochMs   // the counter at the reference's own 0x42
        let counterBack = Int64(ownMs) < ownRef
        let restart = counterBack || jump >= (linked ? Self.restartJumpMs : tol + 1)
        if !restart, jump < -tol, !linked || jump <= -Self.restartJumpMs {
            if ring.frozenSinceMs == nil { ring.frozenSinceMs = now }   // G8: re-anchor's way out of a frozen reference
            return lines + ["clock: the counter is \(-jump / 1000) s ahead of the phone's time; no restart"]
        }
        if restart {
            lines.append(counterBack
                ? "restart: the ring's counter restarted (its zero moved \(jump / 1000) s, the counter went back)"
                : "restart: the ring's counter restarted or stalled, or the phone's clock jumped (its zero moved \(jump / 1000) s later); no re-read")
        } else if abs(jump) > tol {
            lines.append("clock: the counter's zero moved \(jump / 1000) s (\(linked ? "the monotonic clock saw no phone step" : "no monotonic link")); the reference follows")
        }
        ring.clockEpoch = ClockEpoch(epochMs: epoch, atMs: at, offsetMs: offset, mono: s.sentMono, spanMs: span)
        ring.frozenSinceMs = nil
        if restart {
            if ring.restartSeenMs == nil { ring.restartSeenMs = now } else { ring.readAgainStartedMs = nil }   // #1ce7ae71: a new event under the mark
            // The old boot's top: no record of it lies above its counter at its end, and the jump (the new zero minus the
            // old one) is that counter, at least the reference's. A jump below the reference's counter was disturbed (a
            // phone step the monotonic clock missed): the reference's counter plus the time since bounds it instead. An
            // earlier boot's top the counter has not passed yet stays the top: its records still lie above the new ones.
            let top = jump >= ownRef ? jump + tol : ownRef + Int64(span) + tol
            let pending = ring.restart.flatMap { $0.crossoverDone ? nil : $0 }
            ring.restart = RestartNote(oldTopMs: max(UInt64(top), pending?.oldTopMs ?? 0), crossoverDone: false,
                                       counterBack: counterBack || pending?.counterBack == true,
                                       ahead: !counterBack && pending?.ahead == true)
        }
        // R1/R2: once the new counter passed the old top, one re-read from 0 (the next session) reads what it left. A re-read
        // from 0 this session started after this session's own 0x42, so after the crossover: it is that re-read.
        if let note = ring.restart, !note.crossoverDone, ownMs > note.oldTopMs {
            ring.restart?.crossoverDone = true
            if !s.rebaseUsed, note.counterBack {
                Self.readFromStart(&ring)
                lines.append("rebase: the counter passed the old top (a restart's, or a record stored ahead of it); the next session reads from 0 again")
            }
        }
        return lines
    }

    /// z7 (G2), at a first link: a cursor above what this boot's counter can have reached by FINAL (the own 0x42's ring_ms
    /// plus the time since it, the larger of the phone's and the monotonic clock's, plus the tolerance) rests on an older
    /// boot's records, so the counter went back below them: a restart. A new entry (a new phone's take-over) carries no
    /// note of it, and in sorted order what this boot writes below that cursor would stay unread. The note makes E2
    /// re-read from 0 once the counter passes it. The cursor, not every record delivered: a record corrupted in transit
    /// moves it only as an unconfirmed marker, and then the cursor held before it counts.
    private func aboveTheCounter(_ s: Session, _ ring: inout RingState, ownMs: UInt64, at: UInt64, now: UInt64,
                                 monoNow: MonoReading?) -> [String] {
        var since = now > at ? now - at : 0
        if let a = s.sentMono, let elapsed = monoNow?.elapsedMs(since: a) { since = max(since, elapsed) }
        let bound = ownMs + since + Self.epochToleranceMs + since / Self.epochDriftDivisor
        let cursor = (s.unconfirmed ?? s.confirming)?.cursorMs ?? ring.cursorMs
        guard cursor > bound else { return [] }
        let pending = ring.restart.flatMap { $0.crossoverDone ? nil : $0 }
        // z7e (H4): within a pending ahead note's record the cursor rests on that record, not on an older boot's: the note
        // stands (with `ahead`), and no restart is marked, so re-anchor stays the owner's way out. A real restart since
        // then is the clean term's: this first link measures the new boot's zero.
        if let p = pending, p.ahead, cursor + Self.epochToleranceMs <= p.oldTopMs {
            return ["ahead: the cursor lies \((cursor - ownMs) / 1000) s above the counter at a first link, within the pending ahead note (a record dated ahead of the ring's clock); no restart marked"]
        }
        if ring.restartSeenMs == nil { ring.restartSeenMs = now } else { ring.readAgainStartedMs = nil }   // #1ce7ae71
        ring.restart = RestartNote(oldTopMs: max(cursor + Self.epochToleranceMs, pending?.oldTopMs ?? 0), crossoverDone: false,
                                   counterBack: true)
        return ["restart: the cursor lies \((cursor - ownMs) / 1000) s above the counter at a first link (an older boot's records); the counter went back"]
    }

    /// z7 (#e759ca13), at every FINAL but a first link's (G2 notes those): a cursor above the counter's reach, the
    /// counter taken from this session's own 0x42 when kept (G2's bound), else from the chain's latest one, plus the time
    /// since it (the monotonic clock's when it links the two) plus the tolerance. It rests on a record the ring stored ahead of its clock, and
    /// what the ring writes below it stays unread in sorted order; while it does, this session's own 0x42 is among
    /// those, so the chain's older one must do. Not a restart (`restart_seen_ms` stays), but the same note: CR4 waits on
    /// it, and E2 re-reads from 0 once the counter passed it.
    private func aheadOfTheCounter(_ s: Session, _ ring: inout RingState, now: UInt64, monoNow: MonoReading?) -> [String] {
        guard let e = ring.clockEpoch, !ring.replaying else { return [] }
        var since: UInt64, counter: Int64
        if s.ownClockKept, let own = s.ownClockKeptMs {   // this session's, as G2's note (the reference may not have followed)
            let at = s.sentClockS * 1000
            since = now > at ? now - at : 0
            if let a = s.sentMono, let elapsed = monoNow?.elapsedMs(since: a) { since = max(since, elapsed) }
            counter = Int64(own) + Int64(since)
        } else {
            since = now > e.atMs ? now - e.atMs : 0
            // After a relaunch `e.mono` is gone (the ruling of 2026-12-17): the phone's clock alone, which a later session
            // with its own 0x42 checks again before CR4 can hold (CR4 needs this session's epoch).
            if let a = e.mono, let elapsed = monoNow?.elapsedMs(since: a) { since = elapsed }
            counter = Int64(e.atMs) - e.offsetMs - e.epochMs + Int64(since)
        }
        let bound = counter + Int64(Self.epochToleranceMs + since / Self.epochDriftDivisor)
        let cursor = Int64((s.unconfirmed ?? s.confirming)?.cursorMs ?? ring.cursorMs)
        guard cursor > bound else { return [] }
        let pending = ring.restart.flatMap { $0.crossoverDone ? nil : $0 }
        ring.restart = RestartNote(oldTopMs: max(UInt64(cursor) + Self.epochToleranceMs, pending?.oldTopMs ?? 0),
                                   crossoverDone: false, counterBack: true, ahead: pending.map { $0.ahead || !$0.counterBack } ?? true)
        return ["ahead: the cursor lies \((cursor - counter) / 1000) s above the counter (a record dated ahead of the ring's clock); the reset waits, and the ring is read from 0 once its counter passes it"]
    }

    // MARK: FRESH

    private func fresh(_ s: Session) -> Next {
        if let end = refreshRing(s) { return end }
        let r = s.ring
        if s.ownClockSeen { return .final(.normal) }
        // R8' addenda 3 and 4: after a fetch that contradicts an earlier answer ((b), or (c)), none of the rules below.
        // It is no top, so this session's own 0x42 may lie above it, and a ring that answered so is not quiet: no
        // `own_clock_missed`, no restart rebase, and no anchor (it may be an old boot's). The next session reads on.
        if s.contradicts || s.afterCap {
            s.lastAccepted = nil
            return .final(.normal)
        }
        if r.clockRecordKnown, !r.ownClockMissed, !s.acceptedAny, !s.rebaseUsed, !r.unreachableSuspected {
            if let yield = yieldPoint(s) { return yield }   // not `own_clock_missed`, no REBASE
            deps.log.note("drain", "rebase: own clock record missing")
            return rebase(s, restartSignal: true, setOwnClockMissed: true)
        }
        if r.clockRecordKnown, !r.ownClockMissed {
            if let end = persist(s, { $0.ownClockMissed = true }) { return end }
            return ownClockNotSeen(s)
        }
        let now = deps.clock.nowMs()
        if !s.acceptedAny, now >= r.lastEvidenceMs, now - r.lastEvidenceMs >= Self.restartQuietMs, !s.rebaseUsed,
           !r.unreachableSuspected {
            if let yield = yieldPoint(s) { return yield }   // no REBASE, no `unreachable_suspected`
            deps.log.note("drain", "rebase: nothing for 6 hours")
            return rebase(s, restartSignal: true)
        }
        return r.clockRecordKnown && r.ownClockMissed ? ownClockNotSeen(s) : .final(.normal)
    }

    /// WP-D2 rulings R3 and R3b': a ring that logs the clock did not deliver this session's own 0x42. After a
    /// counter restart it lies below the cursor, and what this session accepted (rule T's leftovers, say) kept the
    /// rebase from running, or `own_clock_missed` (sticky) already did. No anchor (it would be an old boot's
    /// ring_ms) and not caught up; `replaying` clears as before, at a fetch at the top. A ring that logged its clock
    /// once and never again stays here for good: no ring reset trusts it (fails safe).
    private func ownClockNotSeen(_ s: Session) -> Next {
        s.lastAccepted = nil
        deps.log.note("drain", "own clock record missed: no anchor, stopped below the top")
        return .final(.normal)
    }

    // MARK: FINAL

    private func final(_ s: Session, entered: FinalEntry) -> Next {
        let now = deps.clock.nowMs()
        let snapshot: AppState
        do { snapshot = try deps.state.read() } catch { return .end(.error(reason: "state unreadable")) }
        guard let ring = snapshot.rings[s.serial] else { return .end(.error(reason: "state unreadable")) }
        var anchor: BatchHeader.Anchor?
        if s.acceptedAny, !s.replayed, entered == .normal, let last = s.lastAccepted {
            anchor = BatchHeader.Anchor(ringMs: last.ringMs, unixMs: last.summaryAtMs)
        }
        // A yielding FINAL never clears `replaying` (amendment 20 section 2, with its known cost; review of
        // amendment 17, C-1; ORDER 4 ruling 2): the re-read it would end may not be done. Nor does one after a
        // rollback that committed no marker past it (round 3 item 10).
        let clearReplaying = s.freshAfterEmpty && entered != .yield && !s.replayingByRollback
        // PKG-7 (F11): the epoch step runs on the snapshot first, for the header's `cursor_end` and the log line. The commit
        // runs it again on the ring it reads inside the update, not on the snapshot: a Status re-anchor that landed in
        // between (it does not take the gate) is kept; its reset time, read after this session's clock reading, is then
        // dropped (the safe side: CR4 refuses until a status refresh brings it back). The header and log lines may then
        // describe the snapshot;
        // `cursor_end` is diagnosis only on the server (#0a8eaab2, N4; test AReanchorBetweenFinalsSnapshotAndItsCommitSurvives).
        var after = ring
        if clearReplaying { after.replaying = false }
        let monoNow = deps.clock.monotonic()   // z7: read once, so that the snapshot's step and the commit's agree (F11)
        let firstLink = ring.clockEpoch == nil && s.ownClockKept
        var epochLines = epochStep(s, &after, now: now, monoNow: monoNow)
        if !firstLink { epochLines += aheadOfTheCounter(s, &after, now: now, monoNow: monoNow) }
        let id = deps.ids.uuid()
        let header = makeHeader(s, batchId: id, final: true, cursorStartMs: s.firstFetchStart ?? ring.cursorMs,
                                cursorEndMs: after.cursorMs, capturedAtMs: now, anchor: anchor, state: snapshot)
        let entry = OutboxEntry(batchId: id, serial: s.serial, file: id + ".orb", attempts: 0, nextTryMs: 0, fetchedAtMs: now,
                                ownClockRecords: 0, tzAtMs: header.carriedTzAtMs)
        s.end = entered == .passLimit ? .passLimit : entered == .yield ? (s.expired ? .expiry : .yield)
            : s.freshAfterEmpty && s.ownClockKept ? .caughtUp : .stoppedShort   // R7: no own 0x42, no top to trust
        let readDone: String?
        do {
            readDone = try deps.state.update(sealing: [(id, BatchFile.encode(headerJSON: header.json(), records: []))]) { state in
                guard var ring = state.rings[s.serial] else { throw StateStoreError.unreadable }
                let wasReplaying = ring.replaying
                if clearReplaying { ring.replaying = false }
                _ = self.epochStep(s, &ring, now: now, monoNow: monoNow)
                if !firstLink { _ = self.aheadOfTheCounter(s, &ring, now: now, monoNow: monoNow) }
                Self.noteResetRead(&ring, wasReplaying: wasReplaying && ring.resetReadId == s.readIdAtStart)
                Self.dropForeignRead(&ring, s)
                ring.lastDrainMs = now
                state.rings[s.serial] = ring
                state.outbox.append(entry)
            }.rings[s.serial]?.resetReadDone
        } catch {
            return .end(.error(reason: "state commit failed"))
        }
        // z7f (J1, fix 2): the page's own session's FINAL that completed the page's read leaves its token; any other FINAL,
        // and a phone with no monotonic clock, none.
        if let done = readDone, done == s.resetReadAsked, let mono = monoNow {
            lock.withLock { resetTokens[s.serial] = ResetReadToken(id: done, serial: s.serial, mono: mono) }
        }
        s.seq += 1
        deps.sink.sealed(batchId: id)
        for line in epochLines { deps.log.note("drain", "\(line)") }   // a literal: the app's log test fills `line` from the epoch steps
        // gap-g4-3: a replay, the confirmation's outcome and a FINAL with no anchor each leave a line; why none is
        // the first condition of the anchor rule above that failed.
        let replay = s.replayed ? "yes" : "no"
        let replaying = !ring.replaying ? (after.replaying ? "set (a re-read from 0 after a restart)" : "off")
            : !after.replaying ? "cleared" : "kept"
        let why = !s.acceptedAny ? "nothing accepted" : s.replayed ? "a replay" : entered == .passLimit ? "the pass limit"
            : entered == .yield ? (s.expired ? "the background time ran out" : "the wizard waits") : "the last fetch gives none"
        let anchorNote = anchor != nil ? "sent" : "none (\(why))"
        deps.log.note("drain", "final: replay \(replay), replaying \(replaying), confirmation \(s.confirmation), anchor \(anchorNote)")
        return .end(.ok)
    }

    // MARK: Helpers

    /// SYNC-PROGRESS, at PREP, only with a board: the ring's counter now, as `aheadOfTheCounter` counts it from the chain's
    /// reference (the monotonic clock's time since it when it links, else the phone's). No epoch yet: no top, no fraction.
    private func startProgress(_ s: Session) {
        deps.progress?.set(.preparing)
        s.progressFrom = s.ring.cursorMs
        guard let e = s.ring.clockEpoch else { return }
        s.progressTop = Self.counterEstimate(e, nowMs: deps.clock.nowMs(), mono: deps.clock.monotonic())
    }

    /// The ring's counter now from the chain's reference; nil when it is not above 0 or any step overflows (a damaged
    /// state.json must never trap a sync over a display value).
    static func counterEstimate(_ e: ClockEpoch, nowMs: UInt64, mono: MonoReading?) -> UInt64? {
        var since = nowMs > e.atMs ? nowMs - e.atMs : 0
        if let a = e.mono, let elapsed = mono?.elapsedMs(since: a) { since = elapsed }
        let (a, o1) = Int64(clamping: e.atMs).subtractingReportingOverflow(e.offsetMs)
        let (b, o2) = a.subtractingReportingOverflow(e.epochMs)
        let (c, o3) = b.addingReportingOverflow(Int64(clamping: since))
        guard !o1, !o2, !o3, e.atMs <= UInt64(Int64.max), c > 0 else { return nil }
        return UInt64(c)
    }

    /// Sends one command. A guard refusal latches; a write that throws is a lost link.
    private func send(_ command: Command, _ s: Session) async -> Next? {
        do {
            try await sender.send(command, context: context)
            return nil
        } catch is GuardError {
            return latch(s, reason: "guard refused a frame")
        } catch {
            return .end(.error(reason: "link lost"))
        }
    }

    /// LIVE-1: frames of a notification that no row names, the restore's reply (`2f .. 23`) apart: that one is noted.
    private func ignoredCount(_ s: Session, _ frames: [Frame]) -> Int {
        let others = frames.filter { frame in
            guard frame.tag == 0x2f, frame.payload.first == 0x23 else { return true }
            s.restoreStatus = frame.payload.count > 2 ? Self.hexByte(frame.payload[2]) : "none"
            return false
        }
        return frames.isEmpty ? 1 : others.count
    }

    /// `2f 02 2f xx` with xx not 00 is a latch cause in every state that reads the ring: AUTH_NONCE,
    /// AUTH_RESULT, PREP, FLUSH and COLLECT (v3 G3: "during a session"; ruling m6). `2f 02 2f 00` has a row
    /// only in COLLECT (END(error), C3-G2); in the other states it matches no row and is ignored and counted.
    private func refusal(_ s: Session, in frames: [Frame]) -> Next? {
        for frame in frames where frame.tag == 0x2f && frame.payload.count == 2 && frame.payload[0] == 0x2f && frame.payload[1] != 0x00 {
            return latch(s, reason: "the ring refused a command, code \(Self.hexByte(frame.payload[1]))")
        }
        return nil
    }

    private func latch(_ s: Session, reason: String) -> Next {
        let now = deps.clock.nowMs()
        do {
            try deps.state.update { $0.syncLatch = Pause(reason: reason, atMs: now) }
        } catch {
            return .end(.error(reason: "state commit failed"))
        }
        deps.notifier.notify(kind: "sync_latch", text: "Ring sync stopped: \(reason). Open the app to see why.")
        return .end(.latched(reason: reason))
    }

    /// One persist of ring fields (and optionally other state). Returns END(error) when it throws.
    private func persist(_ s: Session, _ change: (inout RingState) -> Void,
                         alsoState: ((inout AppState) -> Void)? = nil) -> Next? {
        do {
            let state = try deps.state.update { state in
                guard var ring = state.rings[s.serial] else { throw StateStoreError.unreadable }
                change(&ring)
                Self.dropForeignRead(&ring, s)
                state.rings[s.serial] = ring
                alsoState?(&state)
            }
            s.ring = state.rings[s.serial]!
            return nil
        } catch {
            return .end(.error(reason: "state commit failed"))
        }
    }

    private func refreshRing(_ s: Session) -> Next? {
        do {
            guard let ring = try deps.state.read().rings[s.serial] else { return .end(.error(reason: "state unreadable")) }
            s.ring = ring
            return nil
        } catch {
            return .end(.error(reason: "state unreadable"))
        }
    }

    /// The first record of the fetch that is the marker: same tag, ring_ms and body hash.
    private func position(of marker: Marker, in records: [RingRecord]) -> Int? {
        records.firstIndex { r in
            r.tag == marker.tag && r.ringMs == marker.ringMs
                && KeyHash.sha256Hex(key: r.body, digest: deps.digest) == marker.bodySha256
        }
    }

    /// The session's own clock record: tag 0x42 whose first four body bytes are the seconds it sent.
    private func isOwnClock(_ r: RingRecord, _ s: Session) -> Bool {
        guard r.tag == 0x42, r.body.count >= 4 else { return false }
        let seconds = UInt64(r.body[0]) | UInt64(r.body[1]) << 8 | UInt64(r.body[2]) << 16 | UInt64(r.body[3]) << 24
        return seconds == s.sentClockS
    }

    private func makeHeader(_ s: Session, batchId: String, final: Bool, cursorStartMs: UInt64, cursorEndMs: UInt64,
                            capturedAtMs: UInt64, anchor: BatchHeader.Anchor?, state: AppState) -> BatchHeader {
        let zone = deps.zone.current()
        let ring = state.rings[s.serial] ?? s.ring
        return BatchHeader(
            batchId: batchId,
            ring: .init(serial: s.serial, hardwareId: ring.hardwareId, firmware: ring.firmware, bootloader: ring.bootloader,
                        api: ring.api),
            session: .init(id: s.id, seq: s.seq, final: final, cursorStartMs: cursorStartMs, cursorEndMs: cursorEndMs,
                           capturedAtMs: capturedAtMs),
            phone: .init(timeMs: deps.clock.nowMs(), tz: zone.name, utcOffsetS: zone.utcOffsetSeconds,
                         app: deps.appInfo.app, os: deps.appInfo.os, model: deps.appInfo.model),
            battery: s.battery, clockSet: s.clockSet, anchor: anchor, tzLog: state.tzLog)
    }

    /// The frames of a single reply, split leniently (never lenient for a 0x2f notification); none when the
    /// notification cannot be split.
    static func replyFrames(_ bytes: [UInt8]) -> [Frame] {
        (try? FrameParser.parse(bytes, lenient: true)) ?? []
    }

    /// The whole frames at the start of a notification, whether bytes were left over, and whether those bytes
    /// begin a 0x2f frame.
    static func split(_ n: [UInt8]) -> (frames: [Frame], leftover: Bool, leftoverIs2f: Bool) {
        var frames: [Frame] = []
        var i = 0
        while i < n.count {
            guard n.count - i >= 2, n.count - i - 2 >= Int(n[i + 1]) else { return (frames, true, n[i] == 0x2f) }
            let length = Int(n[i + 1])
            frames.append(Frame(tag: n[i], payload: Array(n[(i + 2) ..< (i + 2 + length)])))
            i += 2 + length
        }
        return (frames, false, false)
    }

    static func hexByte(_ b: UInt8) -> String {
        let digits = Array("0123456789abcdef")
        return String([digits[Int(b >> 4)], digits[Int(b & 0x0f)]])
    }

    static func describe(_ outcome: SessionOutcome, _ end: SessionEnd? = nil) -> String {
        switch outcome {
        case .ok:
            switch end {
            case .caughtUp?: return "ok (caught up)"
            case .stoppedShort?: return "ok (stopped below the top)"
            case .passLimit?: return "ok (the pass limit)"
            case .yield?: return "ok (the wizard waits)"
            case .expiry?: return "ok (the background time ran out)"
            case nil, .skipped?, .error?: return "ok"   // FINAL sets none of the last two
            }
        case .skipped(let reason): return "skipped (\(reason))"
        case .latched(let reason): return "latched (\(reason))"
        case .error(let reason): return "error (\(reason))"
        }
    }
}
#endif
