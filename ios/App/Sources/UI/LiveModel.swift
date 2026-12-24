// LIVE-1: the "Live heart rate" and "Motion" screens of the Ring tab's menu. Platform independent; LiveViews.swift draws
// them. One live session at a time, foreground only. Nothing of the stream is kept: the beats and samples live in memory,
// the session's counts go to the sync log (LiveSummary.line).
//
// LIVE-5: live runs whenever the app is in front (`phaseChanged`): heart rate, or motion while the Motion screen is open
// (`motionScreen`). The background stops it; the next return to the front starts it again. An end that can clear by
// itself is tried again after a back-off while the app is in front (`retries`); one that cannot waits for the next
// return to the front, or "Try again" (`resume`). The Motion screen's Stop holds motion until then, its Start, or the
// screen left; heart rate has no Stop. GEST-2: a Shortcut the app opened puts it in the background and mostly brings it
// back within seconds, so motion runs on for `awayMs` then, and the next gesture needs no new connection. A sync that is
// due always goes first (RingLive), and live comes back at once when the drain ends (`ringFreed`).
//
// GEST-6: with Run Shortcuts on and a Shortcut given, gestures work on every screen: one session streams heart rate and
// motion together (`LiveKind.both`) and goes on from screen to screen. Whether a ring sends both is not known, so the
// first session that gets only one of them settles it for now (`alone`): then motion runs everywhere, and heart rate on the
// "Live heart rate" screen; or heart rate everywhere, if motion does not come alone either. Two sessions in a row that get
// neither settle it the same way (`silent`). The next return to the front tries both again, unless the ring
// refused (`refused`) or the session was kept behind a Shortcut.

import Foundation
import RingCore

/// One live session of the paired ring (`AppServices.liveStream`); a test's fake.
public protocol LiveStreaming: Sendable {
    func run(_ kind: LiveKind, onEvent: @escaping @Sendable (LiveEvent) -> Void) async -> LiveSummary
    func stop()
}

public final class LiveModel: @unchecked Sendable {
    public struct HeartRatePage: Equatable, Sendable {
        /// From the recent valid beats (`rate`); nil until there are `fewestValid`.
        public var bpm: Int?
        /// Moves on with every valid beat, for the pulse.
        public var pulses = 0
        public var message: String?
        public var running = false
        /// Not running, and not started again by itself while the app stays in front: the card offers "Try again".
        public var canTryAgain = false
        /// GEST-6: motion runs in its place; `message` says why.
        public var givesWay = false
    }

    public struct GestureRow: Equatable, Sendable {
        public var name: String
        public var builtIn: Bool
        /// The confidence of the last time it was seen ("built-in" has none).
        public var lastConfidence: Double?
        public var seen = 0
        /// GEST-3: the Shortcut this gesture runs, if any.
        public var shortcut: String?
    }

    public struct MotionPage: Equatable, Sendable {
        /// The last two seconds, in g.
        public var trace: [Vec3] = []
        public var gestures: [GestureRow] = []
        /// The last gesture seen, and a count that moves on each time, for the flash.
        public var flash: GestureDetection?
        public var flashes = 0
        /// "Wave like this: 1 of 3"
        public var teaching: String?
        public var message: String?
        public var running = false
        /// GEST-3: the "Run Shortcuts" switch.
        public var runShortcuts = false
        /// GEST-6: why no gesture runs its Shortcut now: motion did not come, and heart rate runs on the other screens.
        public var notWorking: String?
        /// GEST-2: a gesture made now can run its Shortcut: the hand has been still for a moment (GestureTrigger), no cooldown.
        public var ready = false
    }

    static let traceLength = 100
    /// LIVE-3: the shown rate comes from the valid intervals among this many beats, once `fewestValid` are in.
    static let window = 15
    static let fewestValid = 5
    /// This many beats in a row with none valid are "No reading".
    static let invalidRun = 5

    private let make: @Sendable () -> LiveStreaming?
    private let store: GestureStore
    private let onDetect: @Sendable () -> Void
    private let log: Log?
    /// GEST-3: opens a Shortcut's URL (UIApplication.open in the app), and the clock of `cooldown`.
    private let openURL: @Sendable (URL) -> Void
    private let now: @Sendable () -> TimeInterval
    private let lock = NSLock()
    /// Taken before `lock`, never inside it: one save at a time, each of the templates as they are when it writes.
    private let saveLock = NSLock()
    private var canSave: Bool
    private var current: LiveStreaming?
    private var running: LiveKind?
    /// LIVE-4: the running session, detached from the caller's task; `stopping` once asked to stop, so a start waits.
    private var runTask: Task<Void, Never>?
    private var stopping = false
    /// LIVE-4 review, N1 and N2: the stops so far (a start asked for before one begins nothing) and the app's phase.
    private var stops = 0
    private var background = false
    /// LIVE-5: the app is in front (from `.active` until the background; `.inactive` on the way changes nothing).
    private var inFront = false
    /// GEST-2: the scene is not active (from its first phase on): no Shortcut opens, even if the session runs on.
    private var inactive = false
    /// GEST-2: when the app last asked iOS to open a Shortcut, until the background or the next return uses it up.
    private var leaving: TimeInterval?
    /// GEST-2: the times the app went to the background or came back: a wait of `awayMs` begun before does nothing.
    private var moves = 0
    /// How soon after a Shortcut's open the background counts as caused by it, in s; how long motion then runs on. The
    /// session's own background task (RingLive) keeps the app awake; iOS gives it about 30 s, and its expiry stops it.
    static let leavingS: TimeInterval = 3, awayMs: UInt64 = 15_000
    /// LIVE-5: the Motion screen's Stop was tapped: motion does not start on its own until the next return to the front,
    /// its Start, or the screen opened again (review F4).
    private var motionHeld = false
    /// LIVE-5: the Motion screen is open: it takes the ring for motion.
    private var motionOpen = false
    /// GEST-1: "Record gestures" is open: it takes the ring for motion and gets the samples in place of the recognizer,
    /// so no gesture is detected, taught or run as a Shortcut meanwhile.
    private var recorder: (@Sendable (MotionTap) -> Void)?
    /// GEST-6: the "Live heart rate" screen is open: heart rate goes first if the ring sends only one.
    private var heartRateOpen = false
    /// GEST-6: nil until a session of both missed a stream; then the one that runs in its place, until the next return to
    /// the front that finds no session kept.
    private var alone: Fallback?
    /// GEST-6: what `alone` goes back to then: nil, or what a refusal by the ring settled for this run of the app.
    private var refused: Fallback?
    /// GEST-6: the sessions of both in a row that got neither stream: a ring may send nothing when asked for both.
    private var silent = 0
    /// LIVE-5: the number of the retry planned last; it waits while that is still `retryNumber`.
    private var planned: Int?
    /// `why`: what the screens say about it.
    private struct Fallback { let kind: LiveKind, why: String }
    /// GEST-6: whether the dashboard is unlocked. Asked outside `lock`.
    private let unlocked: @Sendable () -> Bool
    /// GEST-6, under the lock: a gesture can run a Shortcut.
    private var gesturesRun: Bool { actions.run && motion.gestures.contains { $0.shortcut != nil } }
    /// Under the lock: the kind the open screen wants.
    private var wanted: LiveKind {
        if recorder != nil { return .motion }
        guard gesturesRun else { return motionOpen ? .motion : .heartRate }
        guard let alone else { return .both }
        return motionOpen ? .motion : heartRateOpen ? .heartRate : alone.kind
    }
    /// LIVE-5: kinds whose last end cannot clear by itself: not started on their own until the next return to the front.
    private var blocked: Set<LiveKind> = []
    /// LIVE-5: ends in a row that were tried again (the back-off's step), and the number of the latest planned retry:
    /// a start, a stop, the background or a newer retry makes an older one do nothing.
    private var failures = 0
    private var retryNumber = 0
    private let sleep: @Sendable (_ ms: UInt64) async -> Void
    private var heart = HeartRatePage()
    private var motion = MotionPage()
    private var recognizer: MotionRecognizer
    private var actions: GestureActions
    private var trigger = GestureTrigger()
    /// UI-FIX-1: a gesture's Shortcut sheet is open: no gesture opens a Shortcut (typing looks like taps).
    private var sheetOpen = false
    /// GEST-6: the keyboard is up, on any screen: as `sheetOpen`.
    private var typing = false
    /// When a gesture last opened a Shortcut: none for `cooldown` after it, across sessions.
    private var lastAction: TimeInterval?
    /// 3 s: a gesture done again because Shortcuts is slow to appear, or is missing, does not run it twice. Back from a
    /// Shortcut it costs little: the calm before, the gesture and the calm after take about 2 s of it. A Shortcut that
    /// returns at once cannot loop: each open takes a new gesture after the calm.
    static let cooldown: TimeInterval = 3
    private var recentBeats: [LiveBeat] = []
    /// The Motion screen's observer, replaced by the next (as before LIVE-4).
    private var changed: @Sendable () -> Void = {}
    /// LIVE-4: one per heart rate card, dropped once its owner is gone; the Ring tab's and a metric page's can both be alive.
    private var observers: [(owner: Weak, body: @Sendable () -> Void)] = []
    private struct Weak { weak var object: AnyObject? }
    private var framesSinceRedraw = 0

    /// LIVE-5: the waits between tries of an end that can clear by itself, then the last one again.
    static let backOffMs: [UInt64] = [2_000, 5_000, 15_000, 30_000]
    /// GEST-6: a session this long starts the back-off over; one that stops sooner again and again is tried less often.
    static let steadyMs: UInt64 = 60_000

    /// `make`: nil while no ring is paired. `onDetect`: the haptic. `log`: the Motion session's gesture line (GEST-0).
    /// `openURL`, `now`: GEST-3's Shortcuts. `sleep`: the back-off's wait (a test's own). `unlocked`: the dashboard's lock.
    public init(make: @escaping @Sendable () -> LiveStreaming?, store: GestureStore, onDetect: @escaping @Sendable () -> Void = {},
                log: Log? = nil, openURL: @escaping @Sendable (URL) -> Void = { _ in },
                now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                unlocked: @escaping @Sendable () -> Bool = { true },
                sleep: @escaping @Sendable (_ ms: UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0 * 1_000_000) }) {
        self.make = make
        self.log = log
        self.sleep = sleep
        self.store = store
        self.onDetect = onDetect
        self.openURL = openURL
        self.now = now
        self.unlocked = unlocked
        let loaded = store.load()
        recognizer = MotionRecognizer(templates: loaded.templates)
        actions = store.loadActions()
        canSave = loaded.canSave
        motion.message = loaded.problem
        motion.runShortcuts = actions.run
        motion.gestures = rows()
    }

    public func onChange(_ body: @escaping @Sendable () -> Void) { lock.withLock { changed = body } }

    /// LIVE-4: `body` is called on each change while `owner` lives.
    public func onChange(for owner: AnyObject, _ body: @escaping @Sendable () -> Void) {
        lock.withLock {
            observers.removeAll { $0.owner.object == nil }
            observers.append((Weak(object: owner), body))
        }
    }

    /// `motionOnly`: nothing but the trace moved on, which only the Motion screen draws.
    private func notify(motionOnly: Bool = false) {
        let bodies = lock.withLock {
            observers.removeAll { $0.owner.object == nil }
            return [changed] + (motionOnly ? [] : observers.map(\.body))
        }
        for body in bodies { body() }
    }

    public var heartRate: HeartRatePage {
        lock.withLock {
            if gesturesRun, let alone, alone.kind == .motion, running == .motion {
                return HeartRatePage(pulses: heart.pulses, message: alone.why, canTryAgain: true, givesWay: true)
            }
            var page = heart
            page.message = kept(page.message)
            // GEST-6: what is wanted now need not be what ended last: if it cannot start by itself, the card has the button.
            if running == nil, blocked.contains(wanted) { page.canTryAgain = true }
            return page
        }
    }
    public var motionPage: MotionPage {
        lock.withLock {
            var page = motion
            page.message = kept(page.message)
            if gesturesRun, let alone, alone.kind == .heartRate {   // Start shows only while no session runs
                page.notWorking = alone.why + (motion.running ? "" : " Tap Start to try again.")
            }
            return page
        }
    }
    /// LIVE-5: a retry waits for its back-off now.
    var retryWaits: Bool { lock.withLock { planned == retryNumber } }

    /// Under the lock: `message`, without its promise of a retry unless one waits now (a screen or the switch may have
    /// changed what is wanted since).
    private func kept(_ message: String?) -> String? {
        guard planned != retryNumber, let message, message.hasSuffix(" " + Self.again) else { return message }
        return String(message.dropLast(Self.again.count + 1))
    }
    public var isRunning: Bool { lock.withLock { running != nil } }

    /// Starts a session of `kind` unless one runs; one that is stopping is waited for first. Returns once it has ended.
    /// A cancelled caller starts nothing, and the session runs detached from the caller's task: a cancel reaching RingCore
    /// would end it without its OFF and restore, leaving the ring streaming (LIVE-4 review, F1).
    ///
    /// A start that waited begins only if it is still wanted (LIVE-4 review, N1 and N2). Each is checked under the lock,
    /// after the wait: the app is not in the background, the kind did not end for good meanwhile, and no stop (Stop, the Motion screen opened or left) came since
    /// the start was asked for.
    public func start(_ kind: LiveKind) async { await start(kind, asked: lock.withLock { stops }) }

    private func start(_ kind: LiveKind, asked: Int) async {
        while true {
            let next: Next = lock.withLock {
                guard !Task.isCancelled, !background, stops == asked, !blocked.contains(kind) else { return .refused }
                if running != nil { return stopping ? runTask.map(Next.wait) ?? .refused : .refused }
                guard let made = make() else {
                    if kind.hasMotion { motion.message = "Pair a ring first." }
                    if kind.hasHeartRate || alone?.kind == .motion { (heart.message, heart.canTryAgain) = ("Pair a ring first.", true) }
                    return .noRing
                }
                running = kind
                current = made
                recentBeats = []
                if kind.hasHeartRate { heart = HeartRatePage(bpm: nil, pulses: heart.pulses, message: "Hold still…", running: true) }
                if kind.hasMotion {
                    (motion.running, motion.message, motion.trace, motion.ready) = (true, nil, [], false)
                    // No motion or stats of the last session. Teach can be tapped before Start: its name stays (no
                    // recording is made outside a session).
                    let teaching = recognizer.teaching?.name
                    recognizer = MotionRecognizer(templates: recognizer.templates)
                    if let teaching { recognizer.teach(teaching) }
                    trigger = GestureTrigger()
                }
                // Its end is handled inside, so once it is done the session has fully ended (a waiting start relies on it).
                let run = Task {
                    notify()
                    if kind == .motion { lock.withLock { recorder }?(.began) }
                    let summary = await made.run(kind) { [weak self] event in self?.handle(event) }
                    finish(kind, summary)
                }
                runTask = run
                return .run(run)
            }
            switch next {
            case .wait(let ending): await ending.value   // then every check again
            case .run(let run): return await run.value
            case .noRing:   // GEST-1: a recorder waiting for a session is told that none comes
                if kind == .motion { lock.withLock { recorder }?(.ended(.noRing)) }
                return notify()
            case .refused: return notify()
            }
        }
    }

    private enum Next { case wait(Task<Void, Never>), run(Task<Void, Never>), noRing, refused }

    /// GEST-6, under the lock, as a session ends: what it says about streaming both. True: another kind runs in its place now.
    private func settle(_ kind: LiveKind, _ summary: LiveSummary) -> Bool {
        if summary.acmFrames + summary.beats > 0 { silent = 0 } else if summary.end == .bothSilent { silent += 1 }
        if kind == .both, summary.end == .oneStream || silent > 1 {
            silent = 0
            alone = Fallback(kind: .motion, why: Self.givesWay(summary.gone))
            if summary.refused { refused = alone }
            return true
        }
        guard kind == .motion, alone != nil, summary.end == .noMotion || summary.refused else { return false }
        alone = Fallback(kind: .heartRate, why: "Gestures don't work now. \(Self.text(summary.end, .motion))")
        if summary.refused { refused = alone }
        return wanted != .motion
    }

    private func finish(_ kind: LiveKind, _ summary: LiveSummary) {
        if kind == .motion { lock.withLock { recorder }?(.ended(summary.end)) }   // before a next session can begin
        let (gestures, retry, now): (String?, (ms: UInt64, number: Int)?, Bool) = lock.withLock {
            running = nil
            current = nil
            runTask = nil
            stopping = false
            recentBeats = []
            let inPlace = alone?.kind == .motion   // before `settle` changes it
            // GEST-6: a session with motion at its limit begins again at once: each second without one misses gestures.
            let now = settle(kind, summary) || kind.hasMotion && summary.end == .timeLimit && !holds(kind)
            let retry = now ? nil : plan(kind, summary)
            // "Sent nothing" only of a session that got nothing.
            let came = summary.end == .bothSilent && summary.acmFrames + summary.beats > 0
            let text = { (page: LiveKind) in
                (came ? "The ring stopped sending." : Self.text(summary.end, page)) + (retry == nil ? "" : " " + Self.again)
            }
            // Nothing measured stays on the page once the session ended (the app switcher's snapshot too).
            if kind.hasHeartRate {
                (heart.running, heart.message, heart.bpm) = (false, text(.heartRate), nil)
                // GEST-6: a ring that sent no motion either may just be on its charger.
                if summary.end == .noBeats, alone != nil { heart.message = "No heart rate could be read." }
                heart.canTryAgain = blocked.contains(kind)
            }
            // GEST-6: the card says what keeps motion away now. Not for a stop: heart rate may be wanted next, and what the
            // card says of it stays.
            if kind == .motion, inPlace, summary.end != .stopped {
                (heart.message, heart.canTryAgain) = (text(.motion), blocked.contains(kind))
            }
            if kind.hasMotion {
                (motion.running, motion.message, motion.trace, motion.ready) = (false, text(.motion), [], false)
                if recognizer.teaching != nil {
                    recognizer.cancelTeaching()
                    motion.teaching = nil
                }
            }
            return (kind.hasMotion && recorder == nil ? recognizer.stats.line() : nil, retry, now)
        }
        if let gestures { log?.note("ble", "\(gestures)") }
        notify()
        if let retry {
            Task { [weak self, sleep] in
                await sleep(retry.ms)
                let due: Bool? = self?.lock.withLock {
                    guard self?.retryNumber == retry.number else { return false }
                    self?.planned = nil   // it waits no longer
                    return true
                }
                if due == true { self?.ensure() }
            }
        } else if now || summary.end == .stopped {
            ensure()   // a switch between motion and heart rate whose own start was refused, at most
        }
    }

    /// LIVE-5, under the lock, as a session ends: tried again after the back-off while the app is in front and not
    /// held, if its end can clear by itself (`retries`); else the kind waits for the next return to the front.
    private func plan(_ kind: LiveKind, _ summary: LiveSummary) -> (ms: UInt64, number: Int)? {
        guard inFront, !background, !holds(kind), summary.end != .stopped else { return nil }
        guard Self.retries(summary.end) else {
            blocked.insert(kind)
            return nil
        }
        if summary.durationMs >= Self.steadyMs { failures = 0 }   // it streamed: the back-off starts over
        let ms = Self.backOffMs[min(failures, Self.backOffMs.count - 1)]
        failures += 1
        retryNumber += 1
        planned = retryNumber
        return (ms, retryNumber)
    }

    /// LIVE-5: the ends that can clear by themselves. Ring setup (`wizard`) too: while it holds the ring a try is
    /// refused without touching the radio (RingLive), and live comes back by itself once setup is done.
    static func retries(_ end: LiveEnd) -> Bool {
        switch end {
        case .connectFailed, .linkLost, .busy, .sync, .timeLimit, .wizard, .motionStopped, .oneStream, .bothSilent: return true
        case .stopped, .noBeats, .noMotion, .refused, .noRing, .latched, .authFailed, .guardRefused, .stateFailed: return false
        }
    }

    /// LIVE-5: starts what is wanted now (`wanted`) unless something runs. Nothing
    /// while the app is not in front, for motion after its Stop, or for a kind whose last end cannot clear by itself. A session still
    /// stopping is waited for (`start`).
    private func ensure() {
        let wanted: (kind: LiveKind, asked: Int)? = lock.withLock {
            guard inFront, !background else { return nil }
            let kind = self.wanted
            guard !holds(kind), !blocked.contains(kind), running == nil || stopping else { return nil }
            retryNumber += 1   // a retry planned before does nothing
            return (kind, stops)
        }
        guard let wanted else { return }
        Task { await self.start(wanted.kind, asked: wanted.asked) }
    }

    /// Under the lock.
    private func holds(_ kind: LiveKind) -> Bool { kind.hasMotion && motionHeld }

    /// The Motion screen's Stop button (shown while a session runs): the session stops, a start still waiting begins
    /// nothing, and motion does not start on its own until the next return to the front, its Start or the screen opened
    /// again (LIVE-5, review F4). Heart rate has no Stop.
    public func stop() {
        lock.withLock { motionHeld = motionOpen }
        halt()
    }

    /// LIVE-5, the heart rate card's "Try again" and the Motion screen's Start: what is wanted starts again, also when its
    /// last end could not clear by itself.
    ///
    /// GEST-6: from the card while motion runs in heart rate's place, both are tried again.
    public func resume(_ kind: LiveKind) {
        let both: Bool = lock.withLock {
            if kind == .motion { motionHeld = false }
            blocked = []
            failures = 0
            guard kind == .heartRate, alone?.kind == .motion, wanted == .motion else { return false }
            (alone, refused) = (nil, nil)
            return true
        }
        if both { halt() }
        ensure()
    }

    /// LIVE-5 review F6: a drain ended (BackgroundCoordinator): the ring is free, so live tries now with its back-off
    /// started over, instead of after a wait of up to 30 s that the drain's `busy` and `sync` ends stepped it to.
    public func ringFreed() {
        lock.withLock { failures = 0 }
        ensure()
    }

    /// GEST-6, a screen came or went: a session that already streams what is wanted goes on, so no gesture is missed.
    private func follow() {
        let goesOn = lock.withLock { running != nil && !stopping && running == wanted }
        if !goesOn { halt() }
        ensure()
        notify()   // what the card offers goes by what is wanted
    }

    /// GEST-6: the "Live heart rate" screen opened or was left. It changes the session only if the ring sends one at a time.
    public func heartRateScreen(open: Bool) {
        let changed: Bool = lock.withLock {
            defer { heartRateOpen = open }
            return heartRateOpen != open && recorder == nil && gesturesRun && alone != nil
        }
        if changed { follow() }
    }

    /// LIVE-5: the Motion screen opened (it takes the ring for motion) or was left (heart rate comes back).
    /// Review F4: a Stop on the Motion screen holds motion while the screen is open; leaving it lets that go.
    public func motionScreen(open: Bool) {
        let changed: Bool = lock.withLock {
            guard motionOpen != open else { return false }
            motionOpen = open
            motionHeld = false
            sheetOpen = false   // the sheet is this screen's: it goes with it, whatever SwiftUI tells
            if !open {   // so does teaching: the session may go on (GEST-6)
                recognizer.cancelTeaching()
                motion.teaching = nil
            }
            failures = 0
            return recorder == nil   // GEST-1: its screen, over this one, keeps the ring
        }
        if changed { follow() }
    }

    /// GEST-1: "Record gestures" opened (`tap` gets the motion sessions' samples) or was left (nil: the next session
    /// starts with a new recognizer, which saw nothing of the recording).
    func record(_ tap: (@Sendable (MotionTap) -> Void)?) {
        let restart: Bool = lock.withLock {
            recorder = tap
            return tap == nil || running != .motion || stopping   // stopping: what comes after it may be heart rate
        }
        guard restart else { return }
        halt()
        ensure()
    }

    /// GEST-1: a motion session from its start, also when Stop held motion or its last end could not clear by itself.
    func freshMotion() {
        lock.withLock {
            motionHeld = false
            blocked.remove(.motion)
            failures = 0
        }
        halt()
        ensure()
    }

    /// The running session stops; a start asked for before begins nothing; a planned retry does nothing.
    private func halt() {
        let session: LiveStreaming? = lock.withLock {
            stops += 1
            retryNumber += 1
            guard let current else { return nil }
            stopping = true
            return current
        }
        session?.stop()
    }

    /// The scene's phase (OuraRingApp). The background stops the session and starts none (foreground only), but for
    /// motion as a Shortcut opens, which runs on for up to `awayMs`; becoming active after it (a cold start too) starts live
    /// again, clears Stop's hold and the kinds that could not clear by themselves. `.inactive` on the way (Control Center, the app switcher) changes nothing.
    public func phaseChanged(active: Bool, background: Bool) {
        let (front, away): (Bool, Int?) = lock.withLock {
            self.background = background
            if active, inactive { (trigger, motion.ready) = (GestureTrigger(), false) }   // the calm before starts here
            inactive = !active
            let front = active && !inFront
            var away: Int?
            if background || front {
                moves += 1
                if background, let leaving, now() - leaving < Self.leavingS, running?.hasMotion == true, !stopping,
                   recorder == nil, recognizer.teaching == nil { away = moves }
                leaving = nil
            }
            if active { inFront = true }
            if background { (inFront, typing) = (false, false) }   // not on the return: the keyboard may be up again by then
            if front, running == nil || stopping { (alone, silent) = (refused, 0) }   // GEST-6: no session was kept: both are tried again
            if front { (motionHeld, blocked, failures) = (false, [], 0) }
            return (front, away)
        }
        if let away {
            Task { [weak self, sleep] in
                await sleep(Self.awayMs)
                guard let self, lock.withLock({ self.moves == away }) else { return }
                halt()
            }
        } else if background { halt() }
        if front { ensure() }
    }

    /// The next three motions of about one size become the gesture `name`. Needs the Motion session running. A name a
    /// built-in or a taught gesture has, in any case, is refused.
    public func teach(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lock.withLock {
            let taken = (Gestures.builtIn + recognizer.templates.map(\.name)).contains { $0.lowercased() == trimmed.lowercased() }
            if taken {
                motion.message = "A gesture is already called “\(trimmed)”. Choose another name."
                return
            }
            recognizer.teach(trimmed)
            motion.teaching = Self.teachingText(trimmed, 0)
        }
        notify()
    }

    public func cancelTeaching() {
        lock.withLock {
            recognizer.cancelTeaching()
            motion.teaching = nil
        }
        notify()
    }

    public func forget(_ name: String) {
        let mapped = lock.withLock {
            if let template = recognizer.templates.first(where: { $0.name == name }), let text = Self.likeText(template),
               motion.message == text { motion.message = nil }
            recognizer.forget(name)
            defer { motion.gestures = rows() }
            return actions.shortcuts.removeValue(forKey: name) != nil
        }
        save()
        if mapped { saveActions() }
        notify()
    }

    /// GEST-3: the Shortcut `gesture` runs, by its name in the Shortcuts app; blank clears it.
    public func setShortcut(_ shortcut: String, for gesture: String) {
        let trimmed = shortcut.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.withLock {
            guard let i = motion.gestures.firstIndex(where: { $0.name == gesture }) else { return }
            actions.shortcuts[gesture] = trimmed.isEmpty ? nil : trimmed
            motion.gestures[i].shortcut = actions.shortcuts[gesture]
        }
        saveActions()
        notify()
    }

    /// A gesture's Shortcut sheet opened or closed. Closing starts the trigger anew: a gesture made while it was open, and
    /// the hand's move to close it, open nothing (GestureTrigger's calm before).
    public func shortcutSheet(open: Bool) {
        lock.withLock {
            sheetOpen = open
            if !open { trigger = GestureTrigger() }
        }
    }

    /// GEST-6: the keyboard came up or went, on any screen (OuraRingApp): as the sheet, typing looks like taps.
    public func keyboard(shown: Bool) {
        lock.withLock {
            typing = shown
            if !shown { trigger = GestureTrigger() }
        }
    }

    /// The sheet's "Run it now": the Shortcut `name` once, through the same URL and opener as a gesture's. The owner's own
    /// tap, so the switch and the gestures' cooldown do not count. Blank does nothing.
    public func runShortcut(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = GestureActions.url(running: trimmed) else { return }
        lock.withLock { leaving = now() }
        openURL(url)
    }

    /// GEST-3: the "Run Shortcuts" switch: off, gestures are only shown (trying or teaching them runs nothing).
    public func setRunShortcuts(_ on: Bool) {
        lock.withLock {
            actions.run = on
            motion.runShortcuts = on
        }
        saveActions()
        notify()
    }

    // MARK: Events

    private func handle(_ event: LiveEvent) {
        if let recorder = lock.withLock({ recorder }) {
            switch event {
            case .motion(let samples): return recorder(.samples(samples))
            case .motionGap: return recorder(.gap)
            case .beat, .beatsStopped: break
            }
        }
        let unlocked = self.unlocked()
        var redraw = false, trace = false
        var detected = false, haptic = false
        var taught = false
        var action: URL?
        lock.withLock {
            switch event {
            case .beatsStopped:
                redraw = true
                (heart.bpm, heart.message, recentBeats) = (nil, "No reading", [])
            case .beat(let beat):
                redraw = true
                recentBeats = Array((recentBeats + [beat]).suffix(Self.window))
                heart.bpm = Self.rate(recentBeats)   // an invalid beat too: it may leave too few valid ones
                if beat.valid {
                    heart.pulses += 1
                    heart.message = heart.bpm == nil ? "Hold still…" : nil
                } else {
                    let last = recentBeats.suffix(Self.invalidRun)
                    let none = last.count == Self.invalidRun && !last.contains(where: \.valid)
                    heart.message = none ? "No reading" : heart.bpm == nil ? "Hold still…" : nil
                }
            case .motionGap:
                break
            case .motion(let samples):
                if alone?.kind == .heartRate { (alone, refused) = (Fallback(kind: .motion, why: Self.givesWay(nil)), nil) }   // GEST-6: it came after all, on the Motion screen
                for sample in samples {
                    motion.trace.append(Vec3(Double(sample.x), Double(sample.y), Double(sample.z)) / 1000)
                    let output = recognizer.add(sample)
                    var found: String?
                    if case .detected(let detection)? = output { found = detection.name }
                    if let alone = trigger.step(moving: recognizer.moving, detected: found), let url = shortcutURL(alone, unlocked: unlocked) {
                        (action, haptic) = (url, true)
                        lastAction = now()
                        leaving = lastAction
                        recognizer.stats.actionsRun += 1
                    }
                    switch output {
                    case .detected(let found)?:
                        motion.flash = found
                        motion.flashes += 1
                        if let i = motion.gestures.firstIndex(where: { $0.name == found.name }) {
                            motion.gestures[i].seen += 1
                            motion.gestures[i].lastConfidence = found.confidence
                        }
                        detected = true
                        // GEST-6: on the other screens only a Shortcut that opens is felt, not every movement that looks like a gesture.
                        haptic = haptic || motionOpen
                    case .recorded(let count)?:
                        motion.teaching = Self.teachingText(recognizer.teaching?.name ?? "", count)
                        redraw = true
                    case .taught(let template)?:
                        motion.teaching = nil
                        motion.message = Self.likeText(template)
                        motion.gestures = rows()
                        taught = true
                        redraw = true
                    case nil:
                        break
                    }
                }
                motion.ready = trigger.ready && !coolingDown
                if motion.trace.count > Self.traceLength { motion.trace.removeFirst(motion.trace.count - Self.traceLength) }
                framesSinceRedraw += 1
                if framesSinceRedraw >= 3 {   // two samples a frame at 50 Hz: ~8 redraws a second
                    framesSinceRedraw = 0
                    trace = motionOpen
                }
            }
        }
        if taught { save() }
        if haptic { onDetect() }
        if let action { openURL(action) }
        if redraw || detected || trace { notify(motionOnly: !redraw) }
    }

    /// The mean valid interval without the shortest and the longest third, as a rate: misread beats fall out, and unlike
    /// the median it does not flip between the two ends of a breath's swing.
    private static func rate(_ beats: [LiveBeat]) -> Int? {
        let sorted = beats.filter(\.valid).map(\.ibiMs).sorted()
        guard sorted.count >= fewestValid else { return nil }
        let kept = sorted.dropFirst(sorted.count / 3).dropLast(sorted.count / 3)
        return Int((60_000 * Double(kept.count) / Double(kept.reduce(0, +))).rounded())
    }

    /// Under the lock.
    private func rows() -> [GestureRow] {
        (Gestures.builtIn.filter { name in !recognizer.templates.contains { $0.name == name } }.map { GestureRow(name: $0, builtIn: true) }
            + recognizer.templates.map { GestureRow(name: $0.name, builtIn: false) })
            .map { row in
                var row = row
                row.shortcut = actions.shortcuts[row.name]
                return row
            }
    }

    /// Under the lock. The URL of the Shortcut `gesture` runs now: the switch on, a Shortcut given, nothing being
    /// taught, no Shortcut sheet nor keyboard open, the app active, and none opened within `cooldown`. GEST-6: outside the Motion screen
    /// the dashboard must be unlocked too: a locked app has not checked who holds the phone, and codes are typed then.
    private func shortcutURL(_ gesture: String, unlocked: Bool) -> URL? {
        guard actions.run, unlocked || motionOpen, !sheetOpen, !typing, !inactive, recognizer.teaching == nil, !coolingDown,
              let shortcut = actions.shortcuts[gesture] else { return nil }
        return GestureActions.url(running: shortcut)
    }

    /// Under the lock.
    private var coolingDown: Bool { lastAction.map { now() - $0 < Self.cooldown } ?? false }

    /// Outside the lock, as `save`.
    private func saveActions() {
        let failed: Bool = saveLock.withLock {
            let current = lock.withLock { actions }
            return (try? store.saveActions(current)) == nil
        }
        guard failed else { return }
        lock.withLock { motion.message = "The Shortcut is not saved on this phone: it lasts until the app is closed." }
        notify()
    }

    /// Outside the lock (the write syncs to disk). A template that cannot be saved stays for this run; the screen says so.
    private func save() {
        let failed: Bool = saveLock.withLock {
            let (templates, allowed) = lock.withLock { (recognizer.templates, canSave) }
            guard allowed else { return true }
            do {
                try store.save(templates)
                return false
            } catch {
                return true
            }
        }
        guard failed else { return }
        lock.withLock { motion.message = "The gesture is not saved on this phone: it lasts until the app is closed." }
        notify()
    }

    static func teachingText(_ name: String, _ count: Int) -> String {
        "Do “\(name)”, then hold still: \(count) of \(Gestures.recordings). If the count stays, tap Cancel and start again."
    }

    /// What teaching a built-in gesture under another name does.
    static func likeText(_ template: GestureTemplate) -> String? {
        template.like.map { "“\(template.name)” looks like a \($0), so it now counts in place of \($0). Forget it to undo that." }
    }

    static let notAvailable = "Live heart rate isn't available from this ring."
    /// GEST-6: the heart rate card while motion runs in its place: what is known, and no more. Only a refusal of motion
    /// beside heart rate says that the ring does not send both.
    static func givesWay(_ gone: String?) -> String {
        let gone = gone ?? ""
        if gone.hasPrefix("heart rate refused") { return "Not live: your ring refused live heart rate. Your gestures still work." }
        let known = gone.hasPrefix("motion refused") ? "Not live: your ring doesn't send motion together with heart rate"
            : "Not live now: your ring didn't keep sending heart rate and motion together"
        return known + ", and your gestures need motion. The Live heart rate screen shows it, and gestures wait there."
    }
    /// LIVE-5: after an end that is tried again.
    static let again = "Live starts again by itself."

    static func text(_ end: LiveEnd, _ kind: LiveKind) -> String {
        switch end {
        case .stopped: return "Stopped."
        case .timeLimit: return kind == .motion ? "Stopped after 30 minutes." : "Stopped after 5 minutes."
        case .noBeats: return notAvailable
        case .oneStream: return "The ring didn't keep sending heart rate and motion together."
        case .bothSilent: return "The ring sent nothing."
        case .noMotion: return "The ring sent no motion."
        case .motionStopped: return "The ring stopped sending motion."
        case .refused: return kind == .heartRate ? notAvailable : "The ring refused live motion."
        case .sync: return "Stopped: a sync needed the ring."
        case .wizard: return "Stopped: ring setup needed the ring."
        case .linkLost: return "The link to the ring was lost."
        case .busy: return "The ring is busy syncing."
        case .noRing: return "Pair a ring first."
        case .latched: return "Ring sync is stopped; the Ring tab says why."
        case .connectFailed: return "The ring could not be reached. Keep it near the phone."
        case .authFailed: return "The ring did not accept this phone's key."
        case .guardRefused: return "The app refused to send a command to the ring."
        case .stateFailed: return "The app could not save its state, so nothing was started."
        }
    }
}

/// The sheet a tap on a gesture opens (LiveViews.swift `ShortcutSheet`). It owns the gesture's name, so Save has it in
/// whatever order SwiftUI dismisses; the alert before read it from a state its own dismissal cleared.
public struct ShortcutEdit: Identifiable, Equatable, Sendable {
    public let gesture: String
    /// The Shortcut it has now, "" for none: what the field starts with.
    public let current: String
    public var id: String { gesture }

    public init(_ row: LiveModel.GestureRow) { (gesture, current) = (row.name, row.shortcut ?? "") }

    public var title: String { "Shortcut for \(gesture)" }
    public static let steps = "First make the shortcut in Apple's Shortcuts app. Then type its exact name here. Your gestures do not appear in the Shortcuts app."
    public static let runNote = "Runs the shortcut with the name above, so you can check it. To run it by gesture, save it and turn on Run Shortcuts on the Motion screen."

    /// Blank clears it.
    public func save(_ typed: String, to model: LiveModel) { model.setShortcut(typed, for: gesture) }
}

/// LIVE-4: what the live heart rate card says (LiveViews.swift `LiveHeartRateCard`), on the Ring menu's screen and at the
/// top of every heart rate metric page.
public struct LiveCardFace: Equatable, Sendable {
    /// "Live now" while a session runs, so the number is never taken for the day's value.
    public let title: String
    /// The rate, "–" before there is one; nil while no session runs: the card is then one quiet line.
    public let bpm: String?
    public let line: String?
    /// The card's one button: only when live does not run and will not start again by itself. Never a Stop.
    public let button: String?

    public init(_ page: LiveModel.HeartRatePage) {
        title = page.running ? "Live now" : "Live heart rate"
        button = !page.running && page.canTryAgain ? "Try again" : nil
        bpm = page.running ? page.bpm.map { "\($0)" } ?? "–" : nil
        line = page.message
    }

    /// The metric pages that get the card: those drawn as heart rate.
    public static func offered(_ route: MetricRoute) -> Bool { MetricFace.signal(route.id.text) == .heartRate }

    /// LIVE-5: live shows on the dashboard's pages (Today, the heart rate metric pages) only while the dashboard is
    /// unlocked: never while locked, nor before its access is set up.
    public static func unlocked(_ state: DashboardState) -> Bool {
        switch state {
        case .loading, .loaded, .stale, .noData, .needsUpdate: return true
        case .noServer, .noPasscode, .noAccess, .enteringCode, .asking, .accessFailed, .locked, .refused: return false
        }
    }

    /// LIVE-5 review F5: the Ring menu's live heart rate screen while the dashboard is locked.
    public static let lockedLine = "Live heart rate shows once the dashboard is unlocked on the Today tab."

    /// LIVE-5: Today's live line, the rate only while one is flowing and the dashboard is unlocked; nil hides the line.
    public static func today(_ page: LiveModel.HeartRatePage, _ state: DashboardState) -> String? {
        guard unlocked(state), page.running, let bpm = page.bpm else { return nil }
        return "\(bpm)"
    }

    /// GEST-6: why Today has no live line while motion runs in heart rate's place; nil otherwise, and while locked.
    public static func todayNote(_ page: LiveModel.HeartRatePage, _ state: DashboardState) -> String? {
        unlocked(state) && page.givesWay ? page.message : nil
    }
}

/// The paired ring's live session in the app: the ring's pending connect is cancelled once the session holds the
/// ring's slot (a pending connect would keep the link busy), and the arming is re-checked after it. LIVE-5 review F1:
/// that cancel takes away the wake at the ring's next attempt, so the coordinator is told (`liveTookRing`): a sync due by
/// then takes the ring back at once, else a timer does at its time. The session runs
/// inside a background task (audit A, item 4), so that a stop on the way to the background still sends OFF and the
/// restore before iOS suspends the app; begun before the session, as a begin at the stop could come after the suspend.
/// Its expiry stops the session.
struct RingLive: LiveStreaming {
    let session: LiveSession
    let serial: String
    let services: AppServices

    func run(_ kind: LiveKind, onEvent: @escaping @Sendable (LiveEvent) -> Void) async -> LiveSummary {
        // LIVE-5: live is always on while the app is in front, so it never takes the ring from a sync: one that is due or
        // armed for now, a session or ring setup holding the ring, goes first. Nothing is touched and nothing logged; the
        // model tries again after its back-off.
        if services.syncGoesFirst(serial: serial) { return LiveSummary(kind: kind, end: .busy) }
        let links = services.links
        let coordinator = services.coordinator!
        let serial = serial
        let session = session
        let endRunTime = await services.parts.runTime { session.stop() }
        let summary = await session.run(kind, prepare: {
            links.cancel(serial: serial)
            coordinator.liveTookRing(serial: serial)
        }, onEvent: onEvent)
        await endRunTime()
        services.coordinator.recheckArming()
        return summary
    }

    func stop() { session.stop() }
}

extension AppServices {
    /// LIVE-5: whether a sync or ring setup comes before a live session now (`RingLive.run`).
    func syncGoesFirst(serial: String) -> Bool {
        if gate.pairingActive || gate.pairingWaits || gate.sessionRunning(serial: serial) || links.pending.contains(serial) { return true }
        guard let state = try? state.read() else { return false }
        return Schedule.due(state, serial: serial, nowMs: parts.clock.nowMs())
    }

    /// LIVE-1: a live session of the paired ring (the first by serial), on its one transport; nil while none is paired.
    public func liveStream() -> LiveStreaming? {
        liveSession().map { RingLive(session: $0.session, serial: $0.serial, services: self) }
    }

    private func liveSession() -> (session: LiveSession, serial: String)? {
        guard let serial = (try? state.read())?.rings.keys.sorted().first,
              let peripheralId = (try? state.read())?.rings[serial]?.peripheralId else { return nil }
        let p = parts
        let deps = DrainDependencies(
            transport: links.transport(serial: serial, peripheralId: peripheralId), cipher: p.cipher, digest: p.digest,
            clock: p.clock, zone: p.zone, ids: p.ids, state: state, keys: p.keychain, sink: uploader, notifier: p.notifier,
            log: p.log, appInfo: p.appInfo, gate: gate)
        return (LiveSession(serial: serial, deps: deps), serial)
    }

    /// METRICS-1: the owner's tap on one of the paired ring's sensors (SensorsModel.tap), as `RingLive.run` runs a live
    /// session: inside a background task, the ring's pending connect cancelled, a sync that is due going first. Then the
    /// arming is re-checked, and live, which gave way, starts again.
    public func switchSensor(_ sensor: RingSensor, on: Bool) async -> SensorSwitch {
        guard let (session, serial) = liveSession() else {
            var none = SensorSwitch(sensor, on: on)
            none.end = .noRing
            return none
        }
        let links = links, coordinator = coordinator!
        let endRunTime = await parts.runTime { session.stop() }
        let did = await session.switchSensor(sensor, on: on, prepare: {
            links.cancel(serial: serial)
            coordinator.liveTookRing(serial: serial)
        })
        coordinator.recheckArming()
        drainEnded(serial)
        await endRunTime()
        return did
    }
}
