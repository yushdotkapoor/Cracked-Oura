// GEST-1: "Record gestures" (from the Motion screen): labelled motion for tuning the gestures. Platform independent;
// RecordGesturesView.swift draws it. Samples are kept only between the owner's tap on Record and the end of that step;
// a step the stream, the screen or a call interrupts is thrown away and done again. The finished steps stay on the phone
// until the owner sends them, and the phone's copy goes only once the server has confirmed it. The log gets counts and
// fixed words, never a sample or a label.

import Foundation
import RingCore

/// What LiveModel tells the recorder while its screen is open (`LiveModel.record`).
public enum MotionTap: Equatable, Sendable {
    /// A new motion session: what comes next belongs to it.
    case began
    case samples([AcmSample])
    /// Samples were lost before the next ones.
    case gap
    case ended(LiveEnd)
}

public final class GestureRecorder: @unchecked Sendable {
    public enum StepState: Equatable, Sendable { case todo, skipped, done }

    public enum Phase: Equatable, Sendable {
        /// Nothing is recorded: Record, Skip, another step, Send and Delete can be tapped.
        case ready
        /// Record was tapped; a session with enough time left is on its way.
        case connecting
        case recording
        case sending
    }

    public struct Row: Equatable, Sendable {
        public var label: GestureLabel
        public var state: StepState
    }

    public struct Page: Equatable, Sendable {
        public var rows: [Row] = GestureLabel.allCases.map { Row(label: $0, state: .todo) }
        /// The step shown; nil once each is done or skipped (the end).
        public var current: GestureLabel? = GestureLabel.allCases.first
        public var phase = Phase.ready
        /// The cues given so far in this step.
        public var cue = 0
        /// For a second from each cue: do it now.
        public var now = false
        public var secondsLeft = 0
        public var message: String?
        public var hasRecording: Bool { rows.contains { $0.state == .done } }
    }

    private struct Take {
        var label: GestureLabel
        var samples: [[Int16]] = []
        var gaps: [Int] = []
        var cues: [Int] = []
        var startedAt: TimeInterval
    }

    /// Spare session time a step needs beyond its own length, in samples (5 s).
    static let margin = 5 * GestureLabel.second
    static let sessionLength = Int(LiveSession.motionLimitMs / 1000) * GestureLabel.second
    static let again = "This step was not kept. Tap Record to do it again."

    private let live: LiveModel
    private let store: GestureRecordingStore
    /// Sends the body; nil once the server confirmed it, else what to tell the owner.
    private let upload: @Sendable ([UInt8]) async -> String?
    private let onCue: @Sendable () -> Void
    private let keepScreenOn: @Sendable (Bool) -> Void
    private let log: Log?
    private let now: @Sendable () -> TimeInterval
    /// Never held while LiveModel, the store or a hook is called.
    private let lock = NSLock()
    /// Taken before `lock`, never inside it: one save or delete at a time, so a save cannot bring back what Delete took.
    private let fileLock = NSLock()
    private var shown = Page()
    private var steps: [GestureStep] = []
    private var loaded = false
    private var take: Take?
    /// The samples of the running session so far; nil while none runs, or one that began before the screen opened.
    private var sessionSamples: Int?
    /// Connecting: the session to record in has not begun yet.
    private var waitsForNew = false
    private var changed: @Sendable () -> Void = {}

    init(live: LiveModel, files: FileStore, upload: @escaping @Sendable ([UInt8]) async -> String?,
         onCue: @escaping @Sendable () -> Void = {}, keepScreenOn: @escaping @Sendable (Bool) -> Void = { _ in }, log: Log? = nil,
         now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.live = live
        store = GestureRecordingStore(files: files)
        self.upload = upload
        self.onCue = onCue
        self.keepScreenOn = keepScreenOn
        self.log = log
        self.now = now
    }

    public func onChange(_ body: @escaping @Sendable () -> Void) { lock.withLock { changed = body } }
    private func notify() { lock.withLock { changed }() }

    public var page: Page { lock.withLock { shown } }

    // MARK: The screen

    /// The screen appeared: the ring streams motion for it (nothing is kept yet), and the steps finished before are shown.
    public func open() {
        if !lock.withLock({ loaded }) {
            let read = try? store.load()
            lock.withLock {
                guard let read else {
                    shown.message = "The recording on this phone could not be read just now. Leave this screen and open it again."
                    return
                }
                (loaded, steps, shown.message) = (true, read, nil)
                for i in shown.rows.indices where read.contains(where: { $0.label == shown.rows[i].label }) { shown.rows[i].state = .done }
                advance(after: nil)
            }
        }
        live.record { [weak self] in self?.heard($0) }
        notify()
    }

    /// The screen was left.
    public func close() {
        interrupt()
        live.record(nil)
        lock.withLock { sessionSamples = nil }
    }

    /// The screen was left, or the app is no longer in front (a call, another app): the step under way is dropped.
    public func interrupt() { drop("The recording was interrupted.") }

    /// The step to do next: any, also one that is done (its samples stay until the new ones are complete).
    public func select(_ label: GestureLabel) {
        lock.withLock {
            guard shown.phase == .ready else { return }
            (shown.current, shown.message) = (label, nil)
        }
        notify()
    }

    public func skip() {
        lock.withLock {
            guard shown.phase == .ready, let label = shown.current, let i = shown.rows.firstIndex(where: { $0.label == label }) else { return }
            if shown.rows[i].state == .todo { shown.rows[i].state = .skipped }
            shown.message = nil
            advance(after: label)
        }
        notify()
    }

    /// The owner's tap on Record: the step begins with the next sample if the running session has time for all of it,
    /// else with the first of a fresh one, so that no step spans a restart.
    public func record() {
        let (started, fresh): (Bool, Bool) = lock.withLock {
            guard loaded, shown.phase == .ready, let label = shown.current else { return (false, false) }
            (shown.phase, shown.message, shown.cue, shown.now) = (.connecting, nil, 0, false)
            shown.secondsLeft = label.length / GestureLabel.second
            let fits = sessionSamples.map { $0 + label.length + Self.margin <= Self.sessionLength } ?? false
            waitsForNew = !fits
            return (true, !fits)
        }
        guard started else { return }
        keepScreenOn(true)
        if fresh { live.freshMotion() }
        notify()
    }

    /// Under the lock: the next step not done nor skipped, after `label` first.
    private func advance(after label: GestureLabel?) {
        let from = label.flatMap { l in shown.rows.firstIndex { $0.label == l } }.map { $0 + 1 } ?? 0
        shown.current = (shown.rows[from...] + shown.rows[..<from]).first { $0.state == .todo }?.label
    }

    private func drop(_ why: String) {
        let dropped: Bool = lock.withLock {
            guard shown.phase == .connecting || shown.phase == .recording else { return false }
            (take, waitsForNew) = (nil, false)
            (shown.phase, shown.cue, shown.now, shown.message) = (.ready, 0, false, why + " " + Self.again)
            return true
        }
        guard dropped else { return }
        keepScreenOn(false)
        notify()
    }

    // MARK: The stream

    private func heard(_ tap: MotionTap) {
        switch tap {
        case .began:
            if lock.withLock({ take != nil }) { drop("The ring's stream started again.") }
            lock.withLock { (sessionSamples, waitsForNew) = (0, false) }
        case .samples(let samples):
            add(samples)
        case .gap:
            lock.withLock {
                guard let count = take?.samples.count, count > 0, take?.gaps.last != count else { return }
                take?.gaps.append(count)
            }
        case .ended(let end):
            let waits: Bool = lock.withLock {
                sessionSamples = nil
                guard shown.phase == .connecting, end == .stopped || LiveModel.retries(end) else { return false }
                waitsForNew = true
                if end != .stopped { shown.message = LiveModel.text(end, .motion) + " Trying again…" }
                return true
            }
            if waits { notify() } else { drop(LiveModel.text(end, .motion)) }
        }
    }

    private func add(_ samples: [AcmSample]) {
        var cued = false, redraw = false
        let finished: (count: Int, gaps: Int)?
        let time = now()
        (finished, cued, redraw) = lock.withLock {
            sessionSamples = sessionSamples.map { $0 + samples.count }
            if shown.phase == .connecting, !waitsForNew, let label = shown.current {
                (take, shown.phase, shown.message) = (Take(label: label, startedAt: time), .recording, nil)
            }
            guard var t = take else { return (nil, false, false) }
            var cued = false, redraw = false
            for sample in samples where t.samples.count < t.label.length {
                let at = t.samples.count
                if at % GestureLabel.second == 0 {
                    redraw = true
                    shown.now = false
                    shown.secondsLeft = (t.label.length - at) / GestureLabel.second
                }
                if t.label.cuePositions.contains(at) {
                    cued = true
                    t.cues.append(at)
                    (shown.cue, shown.now) = (t.cues.count, true)
                }
                t.samples.append([sample.x, sample.y, sample.z])
            }
            take = t
            guard t.samples.count == t.label.length else { return (nil, cued, redraw) }
            // The server takes 25 to 100: far from the ring's ~49 is a stream that stalled or came in one burst.
            let rate = Double(t.samples.count - 1) / max(time - t.startedAt, 0.001)
            (take, shown.phase, shown.cue, shown.now) = (nil, .ready, 0, false)
            guard (25 ... 100).contains(rate) else {
                shown.message = "The ring's stream was uneven. " + Self.again
                return (nil, cued, true)
            }
            let step = GestureStep(label: t.label, rate: (rate * 10).rounded() / 10, samples: t.samples, gaps: t.gaps, cues: t.cues)
            steps.removeAll { $0.label == t.label }
            steps.append(step)
            if let i = shown.rows.firstIndex(where: { $0.label == t.label }) { shown.rows[i].state = .done }
            advance(after: t.label)
            return ((t.samples.count, t.gaps.count), cued, true)
        }
        if cued { onCue() }
        if lock.withLock({ shown.phase == .ready }), redraw { keepScreenOn(false) }
        if let finished {
            log?.note("ble", "gestures: a step was recorded, \(finished.count) samples, \(finished.gaps) gaps")
            let saved = fileLock.withLock {
                let steps = lock.withLock { self.steps }
                return steps.isEmpty || (try? store.save(steps)) != nil
            }
            if !saved {
                lock.withLock { shown.message = "The recording is not saved on this phone: it lasts until the app is closed." }
            }
        }
        if redraw || cued { notify() }
    }

    // MARK: Send and Delete

    /// The owner's tap on Send. The phone's copy is deleted once the server confirmed it, and only then.
    public func send() async {
        let sent: [GestureStep]? = lock.withLock {
            guard shown.phase == .ready, !steps.isEmpty else { return nil }
            (shown.phase, shown.message) = (.sending, nil)
            return steps
        }
        guard let sent, let body = try? GestureRecordingStore.body(sent) else { return }
        notify()
        let refused = await upload(body)
        lock.withLock { shown.phase = .ready }
        if let refused {
            lock.withLock { shown.message = refused + " The recording is still on this phone." }
            notify()
        } else {
            erase(said: "Sent. Your server has the recording, and this phone's copy is deleted.",
                  failed: "Your server has the recording, but this phone's copy could not be deleted. Tap Delete.")
        }
    }

    /// The owner's tap on Delete, confirmed.
    public func delete() {
        guard lock.withLock({ shown.phase == .ready }) else { return }
        erase(said: "The recording is deleted.", failed: "The recording could not be deleted. Try again.")
    }

    private func erase(said: String, failed: String) {
        fileLock.withLock {
            let gone = (try? store.delete()) != nil
            lock.withLock {
                if gone { (steps, shown) = ([], Page()) }
                shown.message = gone ? said : failed
            }
        }
        notify()
    }

    /// The upload in the app: `POST /gesture-recordings` with the credentials in force.
    static func uploading(credentials: CredentialStore, connections: ConnectionFactory, log: Log) -> @Sendable ([UInt8]) async -> String? {
        { body in
            let client: ServerClient?
            do {
                guard let current = try credentials.current() else { return "Connect this phone to your server first (Server screen)." }
                client = current.client(connections: connections)
            } catch CredentialError.incomplete {
                return "This phone's settings for your server are incomplete. Import a new pairing bundle on the Server screen."
            } catch {
                client = nil   // a Keychain that cannot be read now
            }
            switch await client?.sendGestureRecording(body) ?? .noAnswer(.tls) {
            case .ok:
                log.note("upload", "gestures: sent, \(body.count) bytes")
                return nil
            case .refused(let error):
                let status = error.status ?? 0
                log.note("upload", "gestures: refused, status \(status)")
                return text(status: status, code: error.code)
            case .noAnswer(let failure):
                log.note("upload", "gestures: no answer (\(failure))")
                return "No answer from your server (\(failure))."
            }
        }
    }

    static func text(status: Int, code: String?) -> String {
        switch (status, code) {
        case (401, _), (403, _): return "Your server does not accept this phone's connection."
        case (404, _): return "Your server needs an update before it can take a recording."
        case (429, "rate"): return "Your server takes no more recordings just now. Try again later."
        case (429, "byte_budget"): return "Your server has taken all the data it accepts today. Try again tomorrow."
        case (500, _), (503, _), (507, _): return "Your server could not store the recording. Try again later."
        default: return "Your server did not take the recording (\(status)\(code.map { " " + ServerError.label($0) } ?? ""))."
        }
    }
}
