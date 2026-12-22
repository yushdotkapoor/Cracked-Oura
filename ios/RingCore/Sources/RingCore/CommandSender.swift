// Sending to the ring and waiting for its answers (design v3 G3 "Guard", C3-G4; amendment 14 G-4, G-6).
//
// CommandSender is the only caller of `RingTransport.write`: it encodes a closed `Command`, checks the bytes
// against the Allowlist immediately before the write, and writes. RingLink holds one connection: it connects
// within a bound, reads the transport's notification stream from one task for the whole session, keeps the
// session's timers, and disconnects at the end.
//
// Only structured concurrency is used (task groups, no unstructured `Task {}`), so every task of a session is
// a child of the caller's task: a cancelled caller cancels them all, and a test that runs the caller on its
// own executor runs all of them there.

import Foundation

/// Why a request or a connection did not produce an answer.
public enum LinkError: Error, Equatable {
    /// `request` was called with no connection open through `RingLink`.
    case notConnected
    /// No accepted frame arrived in time.
    case timeout
    /// The link was lost, or the write threw.
    case linkLost
}

public final class CommandSender: @unchecked Sendable {
    private let transport: RingTransport
    private let clock: RingClock
    private let digest: RingDigest
    private let log: Log
    private let lock = NSLock()
    private var _link: RingLink?
    /// The encoder; replaced only by tests, to show what a guard refusal does.
    var encode: @Sendable (Command) -> [UInt8] = { $0.encoded() }

    public init(transport: RingTransport, clock: RingClock, digest: RingDigest, log: Log) {
        self.transport = transport
        self.clock = clock
        self.digest = digest
        self.log = log
    }

    /// The connection that `request` reads from; set by `RingLink.withConnection` for its duration.
    var link: RingLink? {
        get { lock.withLock { _link } }
        set { lock.withLock { _link = newValue } }
    }

    /// Encodes `command`, checks it against the Allowlist in `context`, then writes it. Throws
    /// `GuardError.notAllowed` (nothing is written) or what the transport throws.
    public func send(_ command: Command, context: SendContext) async throws {
        let bytes = encode(command)
        do {
            try Allowlist.check(bytes, context: context, digest: digest)
        } catch {
            log.note("ble", "guard refused a frame: \(Self.describe(bytes))")
            throw error
        }
        try await transport.write(bytes)
    }

    /// Sends `command`, then waits up to `timeoutMs` after the write returned for a frame for which `accept`
    /// is true. Notifications received before the write are dropped; frames that `accept` refuses are dropped.
    /// A notification is split leniently unless `lenient` is false, and the frame parser never applies that to
    /// a 0x2f notification (G2). Throws `GuardError.notAllowed`, `LinkError.timeout`, `LinkError.linkLost`
    /// (also when the write throws) or `LinkError.notConnected`.
    ///
    /// The wait starts once the write returned (ios-protocol-safety-3): a write with response that iOS holds
    /// while the owner reads its pairing prompt (R5's first write) does not use up the reply's time.
    ///
    /// GEST-6: `split`, a live session's own (`LiveParse.withMotion`), reads a notification first; where it gives nil, and
    /// for every other caller, the frame parser does as before.
    public func request(_ command: Command, context: SendContext, timeoutMs: UInt64, lenient: Bool = true,
                        split: (@Sendable ([UInt8]) -> [Frame]?)? = nil,
                        accept: @Sendable (Frame) -> Bool) async throws -> Frame {
        guard let link else { throw LinkError.notConnected }
        link.dropNotifications()
        do {
            try await send(command, context: context)
        } catch let error as GuardError {
            throw error
        } catch {
            throw LinkError.linkLost
        }
        let timer = link.arm(afterMs: timeoutMs)
        defer { link.disarm(timer) }
        while true {
            switch await link.next() {
            case .notification(let bytes):
                guard let frames = split?(bytes) ?? (try? FrameParser.parse(bytes, lenient: lenient)) else { continue }
                if let frame = frames.first(where: accept) { return frame }
            case .timeout(let id) where id == timer:
                throw LinkError.timeout
            case .lost:
                throw LinkError.linkLost
            default:
                continue
            }
        }
    }

    /// What may be logged of a frame: its tag and length, never its bytes (G2 "Logging").
    static func describe(_ bytes: [UInt8]) -> String {
        guard let tag = bytes.first else { return "empty" }
        return "tag 0x\(String(tag, radix: 16)) length \(bytes.count)"
    }
}

/// One event of a connection, in arrival order.
enum LinkEvent: Equatable {
    case notification([UInt8])
    /// A timer armed with `arm(afterMs:)` expired.
    case timeout(Int)
    /// The notification stream finished (link lost, or our own disconnect), or the waiting task was cancelled.
    case lost
    case connected
    case connectFailed
}

/// One connection's events and timers. Made only by `withConnection`.
///
/// Timers are kept by one ticker task. It sleeps until the earliest deadline; a timer armed with an earlier
/// deadline wakes it, so it can re-plan, by ending a second child that waits for that wake-up. A timeout is
/// therefore posted when the clock reaches its deadline, not later. This needs `RingClock.sleep` to return
/// early when its task is cancelled (the app's clock: `Task.sleep`, which does).
final class RingLink: @unchecked Sendable {
    private let clock: RingClock
    private let lock = NSLock()
    /// Events not yet taken: `queue[head...]`. Taking one moves `head`, so that a long burst of notifications
    /// costs linear time; the array is emptied whenever everything in it has been taken.
    private var queue: [LinkEvent] = []
    private var head = 0
    /// Timers whose `.timeout` is in the queue, so that `disarm` only searches it when there is something to drop.
    private var queuedTimeouts: Set<Int> = []
    private var waiter: CheckedContinuation<LinkEvent, Never>?
    private var deadlines: [Int: UInt64] = [:]
    private var nextTimer = 0
    private var ended = false
    private var streamFinished = false
    private var connectSucceeded = false
    /// `connect()` threw an error that says Bluetooth is off or not allowed (`BluetoothStateError`).
    private var bluetoothOff = false
    /// When the ticker will next wake, and the continuation that wakes it sooner.
    private var plannedWake: UInt64 = .max
    private var wake: CheckedContinuation<Void, Never>?
    private var wakePending = false

    private init(clock: RingClock) {
        self.clock = clock
    }

    /// The outcome of opening a connection.
    enum Opened<T: Sendable>: Sendable {
        case ran(T)
        /// `bluetoothOff`: `connect()` threw a `BluetoothStateError` that says Bluetooth is unavailable.
        case connectFailed(bluetoothOff: Bool)
        case connectTimedOut
    }

    /// Connects (`transport.connect()`, bounded by `connectTimeoutMs`), then reads the notification stream
    /// from one child task and runs `body`; then disconnects and waits for the reader to end. `transport
    /// .disconnect()` is called whenever `connect()` was called, also when it threw or timed out, and again if
    /// a timed-out connect succeeds late. While `body` runs, `sender.request` reads from this connection.
    static func withConnection<T: Sendable>(transport: RingTransport, clock: RingClock, connectTimeoutMs: UInt64,
                                            sender: CommandSender?, _ body: (RingLink) async -> T) async -> Opened<T> {
        let link = RingLink(clock: clock)
        return await withTaskGroup(of: Void.self, returning: Opened<T>.self) { group in
            group.addTask { await link.runTicker() }
            group.addTask {
                do {
                    try await transport.connect()
                    link.lock.withLock { link.connectSucceeded = true }
                    link.post(.connected)
                } catch {
                    let off = (error as? BluetoothStateError)?.bluetoothUnavailable == true
                    link.lock.withLock { link.bluetoothOff = off }
                    link.post(.connectFailed)
                }
            }
            let connectTimer = link.arm(afterMs: connectTimeoutMs)
            var opened: Opened<T>?
            while opened == nil {
                switch await link.next() {
                case .connected:
                    link.disarm(connectTimer)
                    let stream = transport.notifications()
                    group.addTask {
                        for await notification in stream { link.post(.notification(notification)) }
                        link.lock.withLock { link.streamFinished = true }
                        link.post(.lost)
                    }
                    sender?.link = link
                    let result = await body(link)
                    sender?.link = nil
                    opened = .ran(result)
                case .connectFailed:
                    opened = .connectFailed(bluetoothOff: link.lock.withLock { link.bluetoothOff })
                case .timeout(let id) where id == connectTimer:
                    opened = .connectTimedOut
                case .lost:
                    opened = .connectFailed(bluetoothOff: false)   // only when the caller's task was cancelled
                default:
                    continue
                }
            }
            await transport.disconnect()
            link.end()
            group.cancelAll()
            await group.waitForAll()
            if case .connectTimedOut = opened!, link.lock.withLock({ link.connectSucceeded }) {
                await transport.disconnect()   // the connect finished after we gave up on it
            }
            return opened!
        }
    }

    /// The next event; waits for one. Once the stream has finished and every queued event has been taken,
    /// returns `.lost` every time, so that a lost link is never waited on. Returns `.lost` if the waiting
    /// task is cancelled.
    func next() async -> LinkEvent {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<LinkEvent, Never>) in
                let ready: LinkEvent? = lock.withLock {
                    if let event = takeQueued() { return event }
                    if streamFinished || Task.isCancelled { return .lost }
                    waiter = continuation
                    return nil
                }
                if let ready { continuation.resume(returning: ready) }
            }
        } onCancel: {
            let waiting: CheckedContinuation<LinkEvent, Never>? = lock.withLock {
                defer { waiter = nil }
                return waiter
            }
            waiting?.resume(returning: .lost)
        }
    }

    func post(_ event: LinkEvent) {
        let waiting: CheckedContinuation<LinkEvent, Never>? = lock.withLock {
            if let waiter {
                self.waiter = nil
                return waiter
            }
            queue.append(event)
            if case .timeout(let id) = event { queuedTimeouts.insert(id) }
            return nil
        }
        waiting?.resume(returning: event)
    }

    /// Under the lock: the oldest queued event, if any.
    private func takeQueued() -> LinkEvent? {
        guard head < queue.count else { return nil }
        let event = queue[head]
        head += 1
        if head == queue.count {
            queue.removeAll(keepingCapacity: true)
            head = 0
        }
        if case .timeout(let id) = event { queuedTimeouts.remove(id) }
        return event
    }

    /// Arms a timer; its `.timeout(id)` is posted once the clock reaches now + `afterMs`.
    func arm(afterMs: UInt64) -> Int {
        let at = saturatingAdd(clock.nowMs(), afterMs)
        let (id, wake): (Int, CheckedContinuation<Void, Never>?) = lock.withLock {
            nextTimer += 1
            deadlines[nextTimer] = at
            guard at < plannedWake else { return (nextTimer, nil) }
            return (nextTimer, takeWake())
        }
        wake?.resume()
        return id
    }

    /// Under the lock: the ticker's wake-up continuation, or a note that one is due when it has none yet.
    private func takeWake() -> CheckedContinuation<Void, Never>? {
        if let wake {
            self.wake = nil
            return wake
        }
        wakePending = true
        return nil
    }

    /// Disarms a timer and drops its timeout if already queued.
    func disarm(_ id: Int) {
        lock.withLock {
            deadlines[id] = nil
            guard queuedTimeouts.remove(id) != nil else { return }
            queue = Array(queue[head...].filter { $0 != .timeout(id) })
            head = 0
        }
    }

    /// Drops the notifications received so far ("drop notifications received before the write", G2).
    func dropNotifications() {
        lock.withLock {
            queue = Array(queue[head...].filter { if case .notification = $0 { return false } else { return true } })
            head = 0
        }
    }

    /// True once the transport's stream has finished.
    var isLost: Bool { lock.withLock { streamFinished } }

    private func end() {
        let wake: CheckedContinuation<Void, Never>? = lock.withLock {
            ended = true
            return takeWake()
        }
        wake?.resume()
    }

    /// Posts every expired timeout, then sleeps until the earliest deadline or until woken.
    private func runTicker() async {
        while true {
            let now = clock.nowMs()
            let (stop, expired, wait): (Bool, [Int], UInt64?) = lock.withLock {
                if ended { return (true, [], nil) }
                let ids = deadlines.filter { $0.value <= now }.map(\.key).sorted()
                for id in ids { deadlines[id] = nil }
                let earliest = deadlines.values.min()
                plannedWake = earliest ?? .max
                wakePending = false   // this plan already holds every deadline armed so far
                return (false, ids, earliest.map { $0 - now })
            }
            if stop || Task.isCancelled { return }
            for id in expired { post(.timeout(id)) }
            await withTaskGroup(of: Void.self) { group in
                if let wait { group.addTask { await self.clock.sleep(ms: wait) } }
                group.addTask { await self.waitForWake() }
                _ = await group.next()
                group.cancelAll()
            }
        }
    }

    private func waitForWake() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let now: Bool = lock.withLock {
                    if wakePending || ended || Task.isCancelled {
                        wakePending = false
                        return true
                    }
                    wake = continuation
                    return false
                }
                if now { continuation.resume() }
            }
        } onCancel: {
            let waiting: CheckedContinuation<Void, Never>? = lock.withLock {
                defer { wake = nil }
                return wake
            }
            waiting?.resume()
        }
    }
}
