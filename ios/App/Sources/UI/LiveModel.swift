// LIVE-1: the "Live heart rate" and "Motion" screens of the Ring tab's menu. Platform independent; LiveViews.swift draws
// them. One live session at a time, foreground only: leaving the screen, the app going to the background and the Stop
// button all stop it (`stop`), and RingCore's LiveSession ends it at its own time limit. Nothing of the stream is kept
// beyond the screen: the beats and samples live in memory, the session's counts go to the sync log (LiveSummary.line).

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
    /// LIVE-4: the card that started the running session, so another card leaving does not stop it (`stop(owner:)`).
    private var owner: UUID?
    /// LIVE-4: the running session, detached from the caller's task; `stopping` once asked to stop, so a start waits.
    private var runTask: Task<Void, Never>?
    private var stopping = false
    /// LIVE-4 review, N1 and N2: the heart rate cards on screen, the `stop()` calls so far, the app's phase (`start`).
    private var present: Set<UUID> = []
    private var stops = 0
    private var background = false
    private var heart = HeartRatePage()
    private var motion = MotionPage()
    private var recognizer: MotionRecognizer
    private var actions: GestureActions
    private var trigger = GestureTrigger()
    /// When a Shortcut was last opened: none for `cooldown` after it, across sessions (the app comes back from Shortcuts
    /// and the session starts again).
    private var lastAction: TimeInterval?
    /// 5 s: when the app stays in front after an open (Shortcuts missing, the open refused) a gesture done again, or
    /// the next one of a series, does not run it again at once; once back from Shortcuts the new session's 3 s settle
    /// (GestureTrigger) already passed most of it.
    static let cooldown: TimeInterval = 5
    private var recentBeats: [LiveBeat] = []
    /// The Motion screen's observer, replaced by the next (as before LIVE-4).
    private var changed: @Sendable () -> Void = {}
    /// LIVE-4: one per heart rate card, dropped once its owner is gone; the Ring tab's and a metric page's can both be alive.
    private var observers: [(owner: Weak, body: @Sendable () -> Void)] = []
    private struct Weak { weak var object: AnyObject? }
    private var framesSinceRedraw = 0

    /// `make`: nil while no ring is paired. `onDetect`: the haptic. `log`: the Motion session's gesture line (GEST-0).
    /// `openURL`, `now`: GEST-3's Shortcuts.
    public init(make: @escaping @Sendable () -> LiveStreaming?, store: GestureStore, onDetect: @escaping @Sendable () -> Void = {},
                log: Log? = nil, openURL: @escaping @Sendable (URL) -> Void = { _ in },
                now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.make = make
        self.log = log
        self.store = store
        self.onDetect = onDetect
        self.openURL = openURL
        self.now = now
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

    private func notify() {
        let bodies = lock.withLock {
            observers.removeAll { $0.owner.object == nil }
            return [changed] + observers.map(\.body)
        }
        for body in bodies { body() }
    }

    public var heartRate: HeartRatePage { lock.withLock { heart } }
    public var motionPage: MotionPage { lock.withLock { motion } }
    public var isRunning: Bool { lock.withLock { running != nil } }

    /// Starts a session of `kind` unless one runs; one that is stopping is waited for first. Returns once it has ended.
    /// A cancelled caller starts nothing, and the session runs detached from the caller's task: a cancel reaching RingCore
    /// would end it without its OFF and restore, leaving the ring streaming (LIVE-4 review, F1).
    ///
    /// A start that waited begins only if it is still wanted (LIVE-4 review, N1 and N2). Each is checked under the lock,
    /// after the wait: the app is in front, `owner`'s card is on screen (`appeared`, `stop(owner:)`), and no `stop()` (the
    /// Stop button, the Motion screen left) came since the start was asked for.
    public func start(_ kind: LiveKind, owner: UUID? = nil) async {
        let asked = lock.withLock { stops }
        while true {
            let next: Next = lock.withLock {
                guard !Task.isCancelled, !background, stops == asked, owner.map(present.contains) ?? true else { return .refused }
                if running != nil { return stopping ? runTask.map(Next.wait) ?? .refused : .refused }
                guard let made = make() else {
                    setMessage(kind, "Pair a ring first.")
                    return .refused
                }
                running = kind
                current = made
                self.owner = owner
                recentBeats = []
                switch kind {
                case .heartRate: heart = HeartRatePage(bpm: nil, pulses: heart.pulses, message: "Hold still…", running: true)
                case .motion:
                    (motion.running, motion.message, motion.trace) = (true, nil, [])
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
                    let summary = await made.run(kind) { [weak self] event in self?.handle(event) }
                    finish(kind, summary)
                }
                runTask = run
                return .run(run)
            }
            switch next {
            case .wait(let ending): await ending.value   // then every check again
            case .run(let run): return await run.value
            case .refused: return notify()
            }
        }
    }

    private enum Next { case wait(Task<Void, Never>), run(Task<Void, Never>), refused }

    private func finish(_ kind: LiveKind, _ summary: LiveSummary) {
        let gestures: String? = lock.withLock {
            running = nil
            current = nil
            self.owner = nil
            runTask = nil
            stopping = false
            recentBeats = []
            let text = Self.text(summary.end, kind)
            // Nothing measured stays on the page once the session ended (the app switcher's snapshot too).
            switch kind {
            case .heartRate: (heart.running, heart.message, heart.bpm) = (false, text, nil)
            case .motion:
                (motion.running, motion.message, motion.trace) = (false, text, [])
                if recognizer.teaching != nil {
                    recognizer.cancelTeaching()
                    motion.teaching = nil
                }
            }
            return kind == .motion ? recognizer.stats.line() : nil
        }
        if let gestures { log?.note("ble", "\(gestures)") }
        notify()
    }

    /// The Stop button, leaving the Motion screen: the session stops, and a start still waiting for it begins nothing.
    public func stop() {
        lock.withLock { stops += 1 }
        stop { _ in true }
    }

    /// LIVE-4: a heart rate card came on screen (`onAppear`); until `stop(owner:)` its starts are accepted.
    public func appeared(_ owner: UUID) { lock.withLock { _ = present.insert(owner) } }

    /// LIVE-4: a card went away (`onDisappear`). Its session stops, but only if that card started it: on a tab switch
    /// SwiftUI may show the other tab's card (which starts its own) before the old one goes. A start of its own that has
    /// not begun yet (waiting, or not yet run) begins nothing.
    public func stop(owner: UUID) {
        lock.withLock { _ = present.remove(owner) }
        stop { $0 == owner }
    }

    private func stop(if mine: (UUID?) -> Bool) {
        lock.withLock { () -> LiveStreaming? in
            guard let current, mine(owner) else { return nil }
            stopping = true
            return current
        }?.stop()
    }

    /// The scene's phase (OuraRingApp): the background stops the session and starts none (foreground only).
    public func phaseChanged(background: Bool) {
        lock.withLock { self.background = background }
        if background { stop { _ in true } }
    }

    /// The next three motions become the gesture `name`. Needs the Motion session running. A name a built-in or a
    /// taught gesture has, in any case, is refused.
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
        var redraw = false
        var detected = false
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
            case .motion(let samples):
                for sample in samples {
                    motion.trace.append(Vec3(Double(sample.x), Double(sample.y), Double(sample.z)) / 1000)
                    let output = recognizer.add(sample)
                    var found: String?
                    if case .detected(let detection)? = output { found = detection.name }
                    if let alone = trigger.step(moving: recognizer.moving, detected: found), let url = shortcutURL(alone) {
                        action = url
                        lastAction = now()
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
                    case .recorded(let count)?:
                        motion.teaching = Self.teachingText(recognizer.teaching?.name ?? "", count)
                        redraw = true
                    case .taught?:
                        motion.teaching = nil
                        motion.gestures = rows()
                        taught = true
                        redraw = true
                    case nil:
                        break
                    }
                }
                if motion.trace.count > Self.traceLength { motion.trace.removeFirst(motion.trace.count - Self.traceLength) }
                framesSinceRedraw += 1
                if framesSinceRedraw >= 3 {   // two samples a frame at 50 Hz: ~8 redraws a second
                    framesSinceRedraw = 0
                    redraw = true
                }
            }
        }
        if taught { save() }
        if detected { onDetect() }
        if let action { openURL(action) }
        if redraw || detected { notify() }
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
        (Gestures.builtIn.map { GestureRow(name: $0, builtIn: true) }
            + recognizer.templates.map { GestureRow(name: $0.name, builtIn: false) })
            .map { row in
                var row = row
                row.shortcut = actions.shortcuts[row.name]
                return row
            }
    }

    /// Under the lock. The URL of the Shortcut `gesture` runs now: the switch on, a Shortcut given, nothing being
    /// taught, and none opened within `cooldown`.
    private func shortcutURL(_ gesture: String) -> URL? {
        guard actions.run, recognizer.teaching == nil, let shortcut = actions.shortcuts[gesture] else { return nil }
        if let lastAction, now() - lastAction < Self.cooldown { return nil }
        return GestureActions.url(running: shortcut)
    }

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

    /// Under the lock.
    private func setMessage(_ kind: LiveKind, _ text: String) {
        switch kind {
        case .heartRate: heart.message = text
        case .motion: motion.message = text
        }
    }

    static func teachingText(_ name: String, _ count: Int) -> String {
        "Do “\(name)”, then hold still: \(count) of \(Gestures.recordings)"
    }

    static let notAvailable = "Live heart rate isn't available from this ring."

    static func text(_ end: LiveEnd, _ kind: LiveKind) -> String {
        switch end {
        case .stopped: return "Stopped."
        case .timeLimit: return kind == .motion ? "Stopped after 2 minutes." : "Stopped after 5 minutes."
        case .noBeats: return notAvailable
        case .refused: return kind == .heartRate ? notAvailable : "The ring refused live motion."
        case .sync: return "Stopped: a sync needed the ring."
        case .wizard: return "Stopped: ring setup needed the ring."
        case .linkLost: return "The link to the ring was lost."
        case .busy: return "The ring is busy syncing. Try again in a minute."
        case .noRing: return "Pair a ring first."
        case .latched: return "Ring sync is stopped; the Ring tab says why."
        case .connectFailed: return "The ring could not be reached. Keep it near the phone and try again."
        case .authFailed: return "The ring did not accept this phone's key."
        case .guardRefused: return "The app refused to send a command to the ring."
        case .stateFailed: return "The app could not save its state, so nothing was started."
        }
    }
}

/// LIVE-4: what the live heart rate card says (LiveViews.swift `LiveHeartRateCard`), on the Ring menu's screen and at the
/// top of every heart rate metric page.
public struct LiveCardFace: Equatable, Sendable {
    /// "Live now" while a session runs, so the number is never taken for the day's value.
    public let title: String
    /// The rate, "–" before there is one; nil while no session runs: the card is then one quiet line and Start.
    public let bpm: String?
    public let line: String?
    /// Stop while true, else Start.
    public let running: Bool

    public init(_ page: LiveModel.HeartRatePage) {
        running = page.running
        title = running ? "Live now" : "Live heart rate"
        bpm = running ? page.bpm.map { "\($0)" } ?? "–" : nil
        line = page.message
    }

    /// The metric pages that get the card: those drawn as heart rate.
    public static func offered(_ route: MetricRoute) -> Bool { MetricFace.signal(route.id.text) == .heartRate }
}

/// The paired ring's live session in the app: the ring's pending connect is cancelled once the session holds the
/// ring's slot (a pending connect would keep the link busy), and the arming is re-checked after it. The session runs
/// inside a background task (audit A, item 4), so that a stop on the way to the background still sends OFF and the
/// restore before iOS suspends the app; begun before the session, as a begin at the stop could come after the suspend.
/// Its expiry stops the session.
struct RingLive: LiveStreaming {
    let session: LiveSession
    let serial: String
    let services: AppServices

    func run(_ kind: LiveKind, onEvent: @escaping @Sendable (LiveEvent) -> Void) async -> LiveSummary {
        let links = services.links
        let serial = serial
        let session = session
        let endRunTime = await services.parts.runTime { session.stop() }
        let summary = await session.run(kind, prepare: { links.cancel(serial: serial) }, onEvent: onEvent)
        await endRunTime()
        services.coordinator.recheckArming()
        return summary
    }

    func stop() { session.stop() }
}

extension AppServices {
    /// LIVE-1: a live session of the paired ring (the first by serial), on its one transport; nil while none is paired.
    public func liveStream() -> LiveStreaming? {
        guard let serial = (try? state.read())?.rings.keys.sorted().first,
              let peripheralId = (try? state.read())?.rings[serial]?.peripheralId else { return nil }
        let p = parts
        let deps = DrainDependencies(
            transport: links.transport(serial: serial, peripheralId: peripheralId), cipher: p.cipher, digest: p.digest,
            clock: p.clock, zone: p.zone, ids: p.ids, state: state, keys: p.keychain, sink: uploader, notifier: p.notifier,
            log: p.log, appInfo: p.appInfo, gate: gate)
        return RingLive(session: LiveSession(serial: serial, deps: deps), serial: serial, services: self)
    }
}
