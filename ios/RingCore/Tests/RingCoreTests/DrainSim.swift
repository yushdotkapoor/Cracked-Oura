// The drain engine's test world, part 1: a task executor that runs every job on the test thread, a virtual
// clock, and a scripted ring that answers the protocol over a fake transport.
//
// RingCore starts only structured child tasks, so every task of a session inherits the session task's
// executor preference and runs on SimExecutor. The test thread runs ready jobs until none is left, then moves
// the virtual clock to the next sleeper or scheduled ring event. A session is deterministic and takes no
// real time.
//
// The battery frame's layout (0d 06 <percent> 00 00 01 f0 0f) follows a test vector of open_oura,
// https://github.com/Th0rgal/open_oura at commit e57c43c (crates/oura-protocol/src/device.rs:124), used here as test
// data under its licence:
//
//   MIT License
//
//   Copyright (c) 2026 Thomas Marchand
//
//   Permission is hereby granted, free of charge, to any person obtaining a copy
//   of this software and associated documentation files (the "Software"), to deal
//   in the Software without restriction, including without limitation the rights
//   to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//   copies of the Software, and to permit persons to whom the Software is
//   furnished to do so, subject to the following conditions:
//
//   The above copyright notice and this permission notice shall be included in all
//   copies or substantial portions of the Software.
//
//   THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//   IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//   FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//   AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//   LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//   OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//   SOFTWARE.

import Foundation
import XCTest
@testable import RingCore

/// A TaskExecutor, which macOS has from 15 (iOS 18) while the package builds for macOS 14 (iOS 17): gated for
/// that, as the app's tests do (WizardTestWorld.swift). On an older OS a simulation stops at its first job.
/// A stop, not a skip (PA ruling): the owner's Mac runs a newer macOS, and a skip needs `try` at every world.
final class SimExecutor: @unchecked Sendable {
    private let lock = NSLock()
    private var jobs: [UnownedJob] = []

    /// Starts `body` in a task whose jobs this executor runs.
    @discardableResult
    func start(_ body: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        guard #available(macOS 15, iOS 18, tvOS 18, watchOS 11, visionOS 2, *) else { preconditionFailure("no TaskExecutor") }
        return Task(executorPreference: self) { await body() }
    }

    /// Runs queued jobs, and the jobs they queue, until none is left.
    func runUntilIdle() {
        guard #available(macOS 15, iOS 18, tvOS 18, watchOS 11, visionOS 2, *) else { preconditionFailure("no TaskExecutor") }
        while let job = lock.withLock({ jobs.isEmpty ? nil : jobs.removeFirst() }) {
            job.runSynchronously(on: asUnownedTaskExecutor())
        }
    }
}

@available(macOS 15, iOS 18, tvOS 18, watchOS 11, visionOS 2, *)
extension SimExecutor: TaskExecutor {
    func enqueue(_ job: consuming ExecutorJob) {
        let unowned = UnownedJob(job)
        lock.withLock { jobs.append(unowned) }
    }
}

/// Phone time for the tests. `sleep` returns early when its task is cancelled (the contract the app's
/// clock must also keep). Ring events are scheduled on the same timeline.
final class SimClock: RingClock, @unchecked Sendable {
    private let lock = NSLock()
    private var now: UInt64
    private var seq = 0
    private var sleepers: [Int: (at: UInt64, continuation: CheckedContinuation<Void, Never>)] = [:]
    private var cancelledEarly: Set<Int> = []
    private var actions: [(at: UInt64, seq: Int, run: () -> Void)] = []

    init(nowMs: UInt64) {
        now = nowMs
    }

    func nowMs() -> UInt64 { lock.withLock { now } }
    /// PKG-7 (S11): the sim's time is the phone's true time; one phone boot.
    func monotonic() -> MonoReading? { MonoReading(run: "sim", ms: nowMs()) }

    func sleep(ms: UInt64) async {
        let id: Int = lock.withLock {
            seq += 1
            return seq
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let cancelled: Bool = lock.withLock {
                    if cancelledEarly.remove(id) != nil { return true }
                    sleepers[id] = (saturatingAdd(now, ms), continuation)
                    return false
                }
                if cancelled { continuation.resume() }
            }
        } onCancel: {
            let continuation: CheckedContinuation<Void, Never>? = lock.withLock {
                if let sleeper = sleepers.removeValue(forKey: id) { return sleeper.continuation }
                cancelledEarly.insert(id)
                return nil
            }
            continuation?.resume()
        }
    }

    /// Runs `run` on the test thread once the clock reaches now + `afterMs`.
    func schedule(afterMs: UInt64, _ run: @escaping () -> Void) {
        lock.withLock {
            seq += 1
            actions.append((saturatingAdd(now, afterMs), seq, run))
        }
    }

    /// Moves the clock to the earliest sleeper or scheduled event and fires it (sleepers and events at the
    /// same time in the order they were registered). False when nothing is pending.
    func advance() -> Bool {
        enum Due {
            case sleeper(CheckedContinuation<Void, Never>)
            case action(() -> Void)
        }
        let due: Due? = lock.withLock {
            let sleeper = sleepers.min { ($0.value.at, $0.key) < ($1.value.at, $1.key) }
            let index = actions.indices.min { (actions[$0].at, actions[$0].seq) < (actions[$1].at, actions[$1].seq) }
            switch (sleeper, index) {
            case (nil, nil):
                return nil
            case let (s?, i?) where (actions[i].at, actions[i].seq) < (s.value.at, s.key):
                let action = actions.remove(at: i)
                now = max(now, action.at)
                return .action(action.run)
            case let (s?, _):
                sleepers[s.key] = nil
                now = max(now, s.value.at)
                return .sleeper(s.value.continuation)
            case let (nil, i?):
                let action = actions.remove(at: i)
                now = max(now, action.at)
                return .action(action.run)
            }
        }
        switch due {
        case .sleeper(let continuation)?: continuation.resume()
        case .action(let run)?: run()
        case nil: return false
        }
        return true
    }

    /// Moves time forward between sessions.
    func pass(_ ms: UInt64) {
        lock.withLock { now = saturatingAdd(now, ms) }
    }

    var sleeping: Int { lock.withLock { sleepers.count } }

    /// When the next sleeper wakes or scheduled event fires; nil when nothing is pending.
    var nextDueMs: UInt64? {
        lock.withLock {
            let times = sleepers.values.map(\.at) + actions.map(\.at)
            return times.min().map { max($0, now) }
        }
    }
}

final class ResultBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T?
    var value: T? { lock.withLock { _value } }
    func set(_ value: T) { lock.withLock { _value = value } }
}

/// Runs async code to its end on a SimExecutor and a SimClock.
final class Sim: @unchecked Sendable {
    let executor = SimExecutor()
    let clock: SimClock

    init(nowMs: UInt64) {
        clock = SimClock(nowMs: nowMs)
    }

    /// Nil on a deadlock (no job ready, no sleeper, no event) or after `maxSteps` clock moves.
    func run<T: Sendable>(maxSteps: Int = 5_000_000, _ body: @escaping @Sendable () async -> T) -> T? {
        let box = ResultBox<T>()
        executor.start {
            box.set(await body())
        }
        var steps = 0
        while true {
            executor.runUntilIdle()
            if let value = box.value { return value }
            guard steps < maxSteps, clock.advance() else { return nil }
            steps += 1
        }
    }

    /// Starts a task on the executor without waiting for it; `runUntil` drives it.
    func spawn(_ body: @escaping @Sendable () async -> Void) {
        executor.start { await body() }
        executor.runUntilIdle()
    }

    /// Runs every job and every sleeper or event due at or before `ms`, then sets the clock to `ms`.
    func runUntil(ms target: UInt64) {
        while true {
            executor.runUntilIdle()
            guard let next = clock.nextDueMs, next <= target else { break }
            _ = clock.advance()
        }
        if clock.nowMs() < target { clock.pass(target - clock.nowMs()) }
        executor.runUntilIdle()
    }
}

/// An AES stand-in: the ring and the engine must only agree. Key XOR block.
struct XorCipher: BlockCipher {
    /// Called on each encryption, on the calling task (WP5c's cancel-race tests cancel at the wizard's block).
    nonisolated(unsafe) static var onEncrypt: (() -> Void)?
    func encryptBlock(key: [UInt8], block: [UInt8]) throws -> [UInt8] {
        Self.onEncrypt?()
        return zip(key, block).map { $0 ^ $1 }
    }
}

func littleEndianBytes(_ value: UInt64, count: Int) -> [UInt8] {
    (0 ..< count).map { UInt8(truncatingIfNeeded: value >> (8 * UInt64($0))) }
}

/// A ring behind a fake transport. Its store holds records in storage order; each record's body ends with
/// a four-byte id unique over the ring's life, so that tests can follow every record to the server.
/// Everything runs on the test thread (executor jobs and clock events alike), so no field needs a lock.
final class SimRing: RingTransport, @unchecked Sendable {
    struct Gone: Error {}

    enum ConnectMode { case ok, fail, hang, late(ms: UInt64) }
    enum NonceMode { case ok, length(Int), silence, refuse(UInt8) }
    enum AuthMode { case ok, result(UInt8), silence, drop, refuse(UInt8) }
    enum BatteryMode { case reply, silence, refuse(UInt8) }
    enum FlushMode {
        case reply(live: Int), silence, chatter, refuse(UInt8)
        /// 0x29 and these notifications in the same moment (they arrive before the fetch is written).
        case replyWith([[UInt8]])
        /// `live` frames, one every `everyMs`, and never 0x29.
        case trickle(live: Int, everyMs: UInt64)
        /// These frames, then 0x29, in the same moment.
        case releasing([[UInt8]])
    }
    enum FetchMode: Equatable {
        case normal
        /// Answers result ff with no chunk.
        case ff
        /// A summary with this result and no chunk.
        case result(UInt8)
        /// One leftover byte after the last chunk frame of the fetch: damaged (v3 G2 "Frames").
        case damaged
        /// A bad record tag inside an envelope: damaged (the parser).
        case badEnvelope
        case silence
        /// The chunks after the first `n` never come, nor the summary.
        case stall(afterChunks: Int)
        /// Delivers these notifications instead of a fetch answer.
        case notifications([[UInt8]])
        /// The normal answer with `bytes_left` set.
        case bytesLeft(UInt32)
        /// Chunks of empty envelopes, without end (up to four times the fetch bound).
        case endless
        /// The link drops after `n` chunks.
        case dropAfterChunks(Int)
        /// A frame other than a chunk every second, and nothing else.
        case chatter
        /// The first `chunks` chunks, then a frame other than a chunk every second for `forMs`, then nothing.
        case chunksThenChatter(chunks: Int, forMs: UInt64)
        /// The normal answer, one notification every `ms`.
        case slow(ms: UInt64)
        /// The normal answer with chunks of empty envelopes added, so that the chunk payloads of the fetch
        /// (each with its 0x43) add up to exactly `total` bytes.
        case padded(total: Int)
    }
    /// `sorted`: filtered by start, then a stable sort by ring_ms (WP-D2; audit critic-sorted).
    enum Order { case filter, storageOrder, sorted }

    struct Stored: Equatable {
        let ringMs: UInt64
        let tag: UInt8
        let uid: UInt32
        let body: [UInt8]
    }

    let clock: SimClock
    let cipher = XorCipher()
    let digest = TestSHA256()

    // Behaviour, set by tests.
    var key: [UInt8]
    var connectMode = ConnectMode.ok
    var nonceMode = NonceMode.ok
    var authMode = AuthMode.ok
    var batteryMode = BatteryMode.reply
    var batteryPercent: UInt8 = 0x50
    var flushMode = FlushMode.reply(live: 2)
    /// The mode of the ring's nth fetch (from 1, over its life) at `start`.
    var fetchMode: (Int, UInt64) -> FetchMode = { _, _ in .normal }
    var order = Order.filter
    var perFetch = 4096
    /// Answers ff, not an empty 00, when no record is at or after the start [M 7].
    var emptyIsFF = false
    /// Whether the nth clock command (from 1) is logged as a 0x42 record [M 10].
    var logsClock: (Int) -> Bool = { _ in true }
    var latencyMs: UInt64 = 20
    var connectMs: UInt64 = 100
    var chunkBytes = 240
    /// The nth write (from 1, over the ring's life) throws, and the link is lost.
    var failWrite: Int?
    /// The link drops right after the nth write (from 1), before any answer.
    var dropAfterWrite: Int?
    /// When true the ring answers `2f 02 2f 01` to the clock command (a refusal after authentication).
    var refuseClock = false
    /// A frame that no row names, delivered half the latency after every write, so before any answer.
    var stray: [UInt8]?
    /// When set, the stray goes only after this write (from 1).
    var strayAfterWrite: Int?
    /// Added to the record count that every summary states (v3 G1 "Summary": `n`).
    var summaryCountDelta = 0
    /// The live tail of R16 (WP-D2): at every flush the counter catches up with the phone's clock since the
    /// last command and the ring writes this many records, so every fetch from the top brings a few new ones.
    var tailPerFlush = 0
    /// An overwriting buffer: the ring keeps only this many records, dropping the oldest.
    var capacity: Int?
    /// Every record written, dropped or not: its ring_ms and the phone time it was written at.
    private(set) var written: [(ringMs: UInt64, atMs: UInt64)] = []
    /// The phone time of the last command, for the counter's catch-up.
    private var lastCommandMs: UInt64?
    /// PKG-7 model: the counter follows the phone clock (ms since the counter's zero, with a drift), as R16's tail and the
    /// reset-day epoch show; records written between sessions are spread over the time before now. Off by default.
    var realTime = false
    var driftPpm: Int64 = 0
    /// The phone time of the counter's zero (realTime only).
    var bootAtMs: UInt64 = 0
    func counterNow() -> UInt64 {
        let now = clock.nowMs()
        guard now > bootAtMs else { return 0 }
        let elapsed = Int64(now - bootAtMs)
        return UInt64(max(0, elapsed + elapsed * driftPpm / 1_000_000))
    }

    // The ring's data.
    private(set) var store: [Stored] = []
    private(set) var ms: UInt64 = 0
    private var uid: UInt32 = 0
    private(set) var clockCommands = 0
    private var nonce: [UInt8] = []
    private var nonceCounter: UInt8 = 0

    // What the transport saw.
    private(set) var connectCalls = 0
    private(set) var disconnectCalls = 0
    private(set) var writeCalls = 0
    private(set) var notificationCalls = 0
    private(set) var writes: [[UInt8]] = []
    private(set) var writeTimes: [UInt64] = []
    /// Writes the Allowlist refuses in a sync: must stay empty.
    private(set) var refusedWrites: [[UInt8]] = []
    private(set) var events: [String] = []
    private(set) var fetchStarts: [UInt64] = []
    private(set) var endlessBytes = 0
    private(set) var connected = false
    /// `notifications()` calls per connection.
    private(set) var consumersPerConnection: [Int] = []

    private var continuation: AsyncStream<[UInt8]>.Continuation?
    private var stream: AsyncStream<[UInt8]>?
    private var generation = 0

    // LIVE-1: the live streams (LiveSession.swift).
    enum LiveHeartRateMode {
        /// Replies status 00, then one beat every `everyMs` with this interval and validity nibble while the mode is live.
        case beats(ibiMs: UInt16, validity: UInt8, everyMs: UInt64)
        /// Replies to the start with this status, and sends no beat.
        case status(UInt8)
        /// Replies `2f 02 2f xx`.
        case refuse(UInt8)
        /// LIVE-2, a Ring 5 as open_oura saw it: replies status 00, then, only while subscribed (`2f 03 26 02 02`), pushes
        /// 0x80 frames `80 06 time(u32) b0 b1` of one beat each (11-bit interval, 2-bit quality).
        case ring5(ibiMs: UInt16, quality: UInt8, everyMs: UInt64)
    }
    /// LIVE-2: the first beat (`2f .. 28`) comes in the start reply's notification, after the `2f .. 23` frame.
    var packBeatWithReply = false
    /// LIVE-2: the status of the subscription's replies (`2f 03 27 02 xx`); nil sends none.
    var subscriptionReply: UInt8? = 0x00
    /// The second payload byte of those replies (`2f 03 27 xx ..`): 02 as open_oura saw it.
    var subscriptionReplyId: UInt8 = 0x02
    /// Audit 0e01d08d, nit 5: a Ring 5 (`.ring5`) that also sends `2f .. 28` beats of this interval, valid, this often.
    var ring5Also28: (ibiMs: UInt16, everyMs: UInt64)?
    /// LIVE-2: the daytime heart rate subscription is LATEST.
    private(set) var subscribed = false
    /// METRICS-1: the sensors' modes by id (all off, as from the factory), and how the ring answers a read, and a switch:
    /// with `ack` as its status, 0 also taking the mode.
    enum SensorMode { case ok, silence, drop, refuse(UInt8), raw([UInt8]) }
    var sensorModes: [UInt8: UInt8] = [0x0b: 0, 0x04: 0, 0x03: 0]
    var sensorRead: (UInt8) -> SensorMode = { _ in .ok }
    var sensorSwitch = SensorMode.ok
    var sensorAck: UInt8 = 0x00
    /// The ring takes the mode whatever it answers, or never.
    var sensorTakes: Bool?
    var liveHeartRateMode = LiveHeartRateMode.beats(ibiMs: 857, validity: 1, everyMs: 857)
    var acmEveryMs: UInt64 = 40
    /// GEST-6: what the ring answers to the accelerometer's start (nil: nothing); another status or a refusal streams nothing.
    var acmReply: [UInt8]? = [0x07, 0x01, 0x00]
    /// GEST-6: while true no accelerometer frame is sent, whatever was answered.
    var acmPaused = false
    /// The 0x33 frames' length byte: 0x0e fits their 14 bytes; open_oura's Ring 5 vector carries 0x0c for the same size.
    var acmLengthByte: UInt8 = 0x0e
    /// GEST-6: with it each accelerometer frame comes with a beat in one notification, as this puts them together, and no
    /// beat comes alone.
    var packBoth: ((_ motion: [UInt8], _ beat: [UInt8]) -> [UInt8])?
    /// GEST-6: the replies to the subscription's 0 and to OFF come behind an accelerometer frame, in one notification.
    var stopRepliesBehindMotion = false
    /// Whether the ring answers real-time OFF (`07 01 00`).
    var answersOff = true
    /// The status byte of the restore's reply (`2f 03 23 02 xx`).
    var restoreStatus: UInt8 = 0x00
    /// The restore gets no reply.
    var restoreSilent = false
    /// While true the ring sends no beat (the hand moved off), the mode staying live.
    var beatsPaused = false
    /// Daytime heart rate is CONNECTED_LIVE: set by the live start, cleared by the restore; it outlives a disconnect.
    private(set) var heartRateLive = false
    /// The accelerometer streams until this phone time; nil when off. A disconnect stops it.
    private(set) var acmUntilMs: UInt64?
    private var acmLoop: Int?
    private var acmSeq: UInt8 = 0
    /// GEST-1: the sequence numbers skipped before the next frame (frames that were lost on the way).
    var acmLost: UInt8 = 0
    private var pendingConnect: CheckedContinuation<Void, Error>?

    init(clock: SimClock, key: [UInt8]) {
        self.clock = clock
        self.key = key
    }

    var totalCalls: Int { connectCalls + disconnectCalls + writeCalls + notificationCalls }

    // MARK: Data

    /// Writes `n` records, `step` ms apart.
    func add(_ n: Int, step: UInt64 = 1000, tag: UInt8 = 0x60) {
        if realTime {
            let now = counterNow()
            for i in 0 ..< n {
                let back = UInt64(n - 1 - i) * step
                ms = max(ms + 1, now >= back ? now - back : 0)
                append(tag: tag, prefix: [0xaa])
            }
            return
        }
        for _ in 0 ..< n {
            ms += step
            append(tag: tag, prefix: [0xaa])
        }
    }

    /// A counter restart with the buffer kept.
    func reboot(agoMs: UInt64 = 0) {
        ms = 0
        if realTime { bootAtMs = clock.nowMs() - min(agoMs, clock.nowMs()) }
    }

    /// A record stored at `ringMs` (a corrupt timestamp kept in the buffer); the counter is unchanged.
    @discardableResult
    func addStored(ringMs: UInt64) -> Stored {
        let counter = ms
        ms = ringMs
        append(tag: 0x60, prefix: [0xcc])
        ms = counter
        return store.last!
    }

    private func append(tag: UInt8, prefix: [UInt8]) {
        uid += 1
        store.append(Stored(ringMs: ms, tag: tag, uid: uid, body: prefix + littleEndianBytes(UInt64(uid), count: 4)))
        written.append((ms, clock.nowMs()))
        if let capacity, store.count > capacity { store.removeFirst(store.count - capacity) }
    }

    static func uid(ofBody body: [UInt8]) -> UInt32 {
        let b = body.suffix(4).map(UInt32.init)
        return b[b.startIndex] | b[b.startIndex + 1] << 8 | b[b.startIndex + 2] << 16 | b[b.startIndex + 3] << 24
    }

    // MARK: RingTransport

    func connect() async throws {
        connectCalls += 1
        events.append("connect")
        switch connectMode {
        case .ok:
            await after(connectMs)
            open()
        case .fail:
            await after(connectMs)
            throw Gone()
        case .hang:
            try await withCheckedThrowingContinuation { pendingConnect = $0 }
        case .late(let ms):
            await after(ms)   // ignores disconnect, as a connect completing late would
            open()
        }
    }

    func disconnect() async {
        disconnectCalls += 1
        events.append("disconnect")
        close()
        if let pending = pendingConnect {
            pendingConnect = nil
            pending.resume(throwing: Gone())
        }
    }

    func write(_ bytes: [UInt8]) async throws {
        writeCalls += 1
        writes.append(bytes)
        writeTimes.append(clock.nowMs())
        events.append("write " + hexString(Array(bytes.prefix(3))))
        // A sync's table, or a live session's (LIVE-1); the drain's own sends never reach the live frames past its guard.
        if (try? Allowlist.check(bytes, context: SendContext(inPairing: false, wizard: nil), digest: digest)) == nil,
           (try? Allowlist.check(bytes, context: SendContext(inPairing: false, wizard: nil, live: true), digest: digest)) == nil,
           !RingSensor.allCases.contains(where: { sensor in [true, false].contains { on in
               (try? Allowlist.check(bytes, context: SendContext(inPairing: false, wizard: nil, sensors: .set(sensor, on: on)), digest: digest)) != nil
           } }) {
            refusedWrites.append(bytes)
        }
        if failWrite == writeCalls {
            dropLink()
            throw Gone()
        }
        guard connected else { throw Gone() }
        if let stray, strayAfterWrite == nil || strayAfterWrite == writeCalls {
            let gen = generation
            clock.schedule(afterMs: latencyMs / 2) { [self] in
                guard gen == generation else { return }
                continuation?.yield(stray)
            }
        }
        respond(to: bytes)
        if dropAfterWrite == writeCalls { dropLink() }
    }

    func notifications() -> AsyncStream<[UInt8]> {
        notificationCalls += 1
        if !consumersPerConnection.isEmpty { consumersPerConnection[consumersPerConnection.count - 1] += 1 }
        return stream ?? AsyncStream { $0.finish() }
    }

    var lastAttErrorWasInsufficientSecurity: Bool { false }

    /// The system finished a pending connect (`didConnect`): the link is up before any session asks for it.
    func didConnect() {
        events.append("didConnect")
        open()
    }

    /// The link is lost: the stream finishes and answers on the way are dropped.
    func dropLink() {
        events.append("drop")
        close()
    }

    private func open() {
        generation += 1
        let (stream, continuation) = AsyncStream<[UInt8]>.makeStream()
        self.stream = stream
        self.continuation = continuation
        connected = true
        consumersPerConnection.append(0)
    }

    private func close() {
        acmUntilMs = nil
        connected = false
        continuation?.finish()
        continuation = nil
        stream = nil
        generation += 1
    }

    private func after(_ ms: UInt64) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in clock.schedule(afterMs: ms) { c.resume() } }
    }

    /// Delivers each notification `latencyMs` after the previous one's time (the first after the write).
    private func deliver(_ notifications: [[UInt8]], spacingMs: UInt64 = 0, then: (() -> Void)? = nil) {
        let gen = generation
        var delay = latencyMs
        if spacingMs == 0 {
            // All in the same moment: one event, in order.
            clock.schedule(afterMs: delay) { [self] in
                guard gen == generation else { return }
                for n in notifications { continuation?.yield(n) }
            }
        } else {
            for n in notifications {
                clock.schedule(afterMs: delay) { [self] in
                    guard gen == generation else { return }
                    continuation?.yield(n)
                }
                delay += spacingMs
            }
        }
        if let then {
            clock.schedule(afterMs: delay) { [self] in
                guard gen == generation else { return }
                then()
            }
        }
    }

    // MARK: The protocol

    private func respond(to bytes: [UInt8]) {
        defer { lastCommandMs = clock.nowMs() }
        if bytes == [0x2f, 0x01, 0x2b] {
            switch nonceMode {
            case .ok:
                nonceCounter &+= 1
                nonce = (0 ..< 15).map { nonceCounter &+ UInt8($0) }
                deliver([[0x2f, 0x10, 0x2c] + nonce])
            case .length(let n):
                deliver([[0x2f, UInt8(n + 1), 0x2c] + [UInt8](repeating: 7, count: n)])
            case .silence:
                break
            case .refuse(let x):
                deliver([[0x2f, 0x02, 0x2f, x]])
            }
        } else if bytes.starts(with: [0x2f, 0x11, 0x2d]) {
            let expected = try? cipher.encryptBlock(key: key, block: nonce + [0x01])
            switch authMode {
            case .ok: deliver([[0x2f, 0x02, 0x2e, Array(bytes[3...]) == expected ? 0x00 : 0x01]])
            case .result(let x): deliver([[0x2f, 0x02, 0x2e, x]])
            case .silence: break
            case .drop: deliver([], then: { [self] in dropLink() })
            case .refuse(let x): deliver([[0x2f, 0x02, 0x2f, x]])
            }
        } else if bytes.first == 0x12, bytes.count == 11 {
            clockCommands += 1
            let seconds = bytes[2 ..< 10].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            if logsClock(clockCommands) {
                ms = realTime ? max(ms + 1, counterNow()) : ms + 10
                append(tag: 0x42, prefix: littleEndianBytes(seconds, count: 4))
            }
            if refuseClock { deliver([[0x2f, 0x02, 0x2f, 0x01]]) }
        } else if bytes == [0x0c, 0x00] {
            switch batteryMode {
            case .reply: deliver([[0x0d, 0x06, batteryPercent, 0x00, 0x00, 0x01, 0xf0, 0x0f]])
            case .silence: break
            case .refuse(let x): deliver([[0x2f, 0x02, 0x2f, x]])
            }
        } else if bytes == [0x28, 0x01, 0x00] {
            if tailPerFlush > 0 {
                let now = clock.nowMs()
                ms = realTime ? max(ms, counterNow()) : ms + now - (lastCommandMs ?? now)
                for _ in 0 ..< tailPerFlush {
                    ms += 1
                    append(tag: 0x60, prefix: [0xbb])
                }
            }
            switch flushMode {
            case .reply(let live):
                deliver([[UInt8]](repeating: [0x46, 0x02, 0x01, 0x02], count: live) + [[0x29, 0x01, 0x00]])
            case .releasing(let frames):
                deliver(frames + [[0x29, 0x01, 0x00]])
            case .silence:
                break
            case .chatter:
                chatter(generation)
            case .refuse(let x):
                deliver([[0x2f, 0x02, 0x2f, x]])
            case .trickle(let live, let everyMs):
                deliver([[UInt8]](repeating: [0x46, 0x02, 0x01, 0x02], count: live), spacingMs: everyMs)
            case .replyWith(let extra):
                let gen = generation
                clock.schedule(afterMs: latencyMs) { [self] in
                    guard gen == generation else { return }
                    for n in [[0x29, 0x01, 0x00]] + extra { continuation?.yield(n) }
                }
            }
        } else if bytes == [0x2f, 0x03, 0x22, 0x02, 0x01] {
            heartRateLive = false
            if !restoreSilent { deliver([[0x2f, 0x03, 0x23, 0x02, restoreStatus]]) }
        } else if bytes == [0x2f, 0x03, 0x22, 0x02, 0x03] {
            switch liveHeartRateMode {
            case .beats(let ibi, let validity, let every):
                heartRateLive = true
                deliver([[0x2f, 0x03, 0x23, 0x02, 0x00] + (packBeatWithReply ? Self.beat28(ibi, validity) : [])])
                beats(generation, ibi: ibi, validity: validity, everyMs: every)
            case .ring5(let ibi, let quality, let every):
                heartRateLive = true
                deliver([[0x2f, 0x03, 0x23, 0x02, 0x00]])
                pushedBeats(generation, ibi: ibi, quality: quality, everyMs: every)
                if let also = ring5Also28 { beats(generation, ibi: also.ibiMs, validity: 1, everyMs: also.everyMs) }
            case .status(let x): deliver([[0x2f, 0x03, 0x23, 0x02, x]])
            case .refuse(let x): deliver([[0x2f, 0x02, 0x2f, x]])
            }
        } else if bytes.count == 4, bytes.starts(with: [0x2f, 0x02, 0x20]), let mode = sensorModes[bytes[3]] {
            answerSensor(sensorRead(bytes[3]), [0x2f, 0x06, 0x21, bytes[3], mode, 0, 2, 0])
        } else if bytes.count == 5, bytes.starts(with: [0x2f, 0x03, 0x22]), sensorModes[bytes[3]] != nil {
            if sensorTakes ?? (sensorAck == 0) { sensorModes[bytes[3]] = bytes[4] }
            answerSensor(sensorSwitch, [0x2f, 0x03, 0x23, bytes[3], sensorAck])
        } else if bytes == [0x2f, 0x03, 0x26, 0x02, 0x02] || bytes == [0x2f, 0x03, 0x26, 0x02, 0x00] {
            subscribed = bytes[4] == 0x02
            if let x = subscriptionReply { deliver([(subscribed ? [] : behind) + [0x2f, 0x03, 0x27, subscriptionReplyId, x]]) }
        } else if bytes == [0x06, 0x07, 0x20, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00] {
            if let acmReply { deliver([acmReply]) }
            guard acmReply == nil || acmReply == [0x07, 0x01, 0x00] else { return }
            acmUntilMs = clock.nowMs() + 60_000
            if acmLoop != generation {
                acmLoop = generation
                acm(generation)
            }
        } else if bytes == [0x06, 0x04, 0x00, 0x00, 0x00, 0x00] {
            acmUntilMs = nil
            if answersOff { deliver([behind + [0x07, 0x01, 0x00]]) }
        } else if bytes.starts(with: [0x2f, 0x0c, 0x41]) {
            let start = bytes[4 ..< 12].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            fetchStarts.append(start)
            fetch(start: start, mode: fetchMode(fetchStarts.count, start))
        }
    }

    /// At once, not after `latencyMs`: the drain's reads then take no time, and the older tests' clocks stay as they were.
    private func answerSensor(_ mode: SensorMode, _ ok: [UInt8]) {
        let latency = latencyMs
        latencyMs = 0
        defer { latencyMs = latency }
        switch mode {
        case .ok: deliver([ok])
        case .silence: break
        case .drop: deliver([], then: { [self] in dropLink() })
        case .refuse(let x): deliver([[0x2f, 0x02, 0x2f, x]])
        case .raw(let bytes): deliver([bytes])
        }
    }

    private func beats(_ gen: Int, ibi: UInt16, validity: UInt8, everyMs: UInt64) {
        clock.schedule(afterMs: everyMs) { [self] in
            guard gen == generation, heartRateLive else { return }
            if !beatsPaused, packBoth == nil { continuation?.yield(Self.beat28(ibi, validity)) }
            beats(gen, ibi: ibi, validity: validity, everyMs: everyMs)
        }
    }

    static func beat28(_ ibi: UInt16, _ validity: UInt8) -> [UInt8] {
        [0x2f, 0x08, 0x28, 0x02, 0x00, 0x02, 0x00, 0x00, UInt8(ibi & 0xff), validity << 4 | UInt8(ibi >> 8 & 0x0f)]
    }

    private func pushedBeats(_ gen: Int, ibi: UInt16, quality: UInt8, everyMs: UInt64) {
        clock.schedule(afterMs: everyMs) { [self] in
            guard gen == generation, heartRateLive else { return }
            if subscribed, !beatsPaused {
                let t = UInt32(truncatingIfNeeded: clock.nowMs() / 100)
                continuation?.yield([0x80, 0x06, UInt8(t & 0xff), UInt8(t >> 8 & 0xff), UInt8(t >> 16 & 0xff), UInt8(t >> 24),
                                     UInt8(ibi >> 3), UInt8(ibi & 7) | quality << 3])
            }
            pushedBeats(gen, ibi: ibi, quality: quality, everyMs: everyMs)
        }
    }

    private var behind: [UInt8] {
        stopRepliesBehindMotion ? [0x33, acmLengthByte, 0x32, acmSeq, 0x10, 0x00, 0x20, 0x00, 0xe8, 0x03, 0x11, 0x00, 0x21, 0x00, 0xe9, 0x03] : []
    }

    /// Two samples a frame (`33 0e 32 seq` and 12 bytes), one frame every `acmEveryMs`, until `acmUntilMs`.
    private func acm(_ gen: Int) {
        clock.schedule(afterMs: acmEveryMs) { [self] in
            guard gen == generation, let until = acmUntilMs, clock.nowMs() < until else {
                if gen == generation { acmLoop = nil }
                return
            }
            guard !acmPaused else { return acm(gen) }
            acmSeq &+= 1 &+ acmLost
            acmLost = 0
            let frame = [0x33, acmLengthByte, 0x32, acmSeq, 0x10, 0x00, 0x20, 0x00, 0xe8, 0x03, 0x11, 0x00, 0x21, 0x00, 0xe9, 0x03]
            continuation?.yield(packBoth?(frame, Self.beat28(857, 1)) ?? frame)
            acm(gen)
        }
    }

    private func chatter(_ gen: Int, untilMs: UInt64 = .max) {
        guard clock.nowMs() + 1000 <= untilMs else { return }
        clock.schedule(afterMs: 1000) { [self] in
            guard gen == generation else { return }
            continuation?.yield([0x46, 0x02, 0x01, 0x02])
            chatter(gen, untilMs: untilMs)
        }
    }

    func selected(from start: UInt64) -> [Stored] {
        Array(available(from: start).prefix(perFetch))
    }

    /// Everything a fetch from `start` would deliver without the event cap.
    func available(from start: UInt64) -> [Stored] {
        switch order {
        case .filter:
            return store.filter { $0.ringMs >= start }
        case .storageOrder:
            guard let first = store.firstIndex(where: { $0.ringMs >= start }) else { return [] }
            return Array(store[first...])
        case .sorted:
            return store.enumerated().filter { $0.element.ringMs >= start }
                .sorted { ($0.element.ringMs, $0.offset) < ($1.element.ringMs, $1.offset) }.map(\.element)
        }
    }

    private func fetch(start: UInt64, mode: FetchMode) {
        let all = available(from: start)
        let records = Array(all.prefix(perFetch))
        // A fetch the cap cut reports the bytes it held back, as a ring that cuts at its cap would (WP-D2).
        let heldBack = UInt32(clamping: (all.count - records.count) * 16)
        func summary(_ result: UInt8, count n: Int, bytesLeft: UInt32? = nil) -> [UInt8] {
            let left = bytesLeft ?? (n == records.count ? heldBack : 0)
            let count = max(n + summaryCountDelta, 0)
            return [0x2f, 0x0a, 0x42, UInt8(count & 0xff), UInt8(count >> 8 & 0xff), 100]
                + littleEndianBytes(UInt64(left), count: 4) + [0x00, result]
        }
        switch mode {
        case .normal, .bytesLeft:
            var left = heldBack
            if case .bytesLeft(let n) = mode { left = n }
            if records.isEmpty && emptyIsFF {
                deliver([summary(0xff, count: 0)])
            } else {
                deliver(Self.chunks(records, size: chunkBytes) + [summary(0x00, count: records.count, bytesLeft: left)])
            }
        case .ff:
            deliver([summary(0xff, count: 0)])
        case .result(let x):
            deliver([summary(x, count: 0)])
        case .damaged:
            var chunks = Self.chunks(records, size: chunkBytes)
            if chunks.isEmpty { chunks = [[0x2f, 0x01, 0x43]] }
            chunks[chunks.count - 1].append(0x00)
            deliver(chunks + [summary(0x00, count: records.count)])
        case .badEnvelope:
            let bad: [UInt8] = [0x2f, 0x08, 0x43, 0x05, 0x00, 0x11, 0x10, 0x01, 0x05, 0xaa]   // tag 0x10 < 0x41
            deliver(Self.chunks(records, size: chunkBytes) + [bad, summary(0x00, count: records.count)])
        case .silence:
            break
        case .stall(let n):
            deliver(Array(Self.chunks(records, size: chunkBytes).prefix(n)))
        case .chunksThenChatter(let n, let forMs):
            let gen = generation
            deliver(Array(Self.chunks(records, size: chunkBytes).prefix(n)), then: { [self] in
                chatter(gen, untilMs: clock.nowMs() + forMs)
            })
        case .notifications(let list):
            deliver(list)
        case .endless:
            endless(generation)
        case .dropAfterChunks(let n):
            deliver(Array(Self.chunks(records, size: chunkBytes).prefix(n)), then: { [self] in dropLink() })
        case .chatter:
            chatter(generation)
        case .slow(let ms):
            deliver(Self.chunks(records, size: chunkBytes) + [summary(0x00, count: records.count)], spacingMs: ms)
        case .padded(let total):
            let chunks = Self.chunks(records, size: chunkBytes)
            let padding = total - chunks.reduce(0) { $0 + $1.count - 2 }
            deliver(chunks + Self.emptyEnvelopeChunks(payloadBytes: padding) + [summary(0x00, count: records.count)])
        }
    }

    /// 64 chunk frames of empty envelopes every millisecond, until the link ends.
    /// Chunks of empty envelopes, 64 a millisecond. It gives up at four times the fetch bound, so that an
    /// engine that does not stop at the bound fails its test rather than reading forever.
    private func endless(_ gen: Int) {
        clock.schedule(afterMs: 1) { [self] in
            guard gen == generation, endlessBytes <= 4 * 16_777_216 else { return }
            let payload: [UInt8] = [0x43] + [UInt8](repeating: 0x00, count: 252)   // 126 empty envelopes
            for _ in 0 ..< 64 {
                continuation?.yield([0x2f, UInt8(payload.count)] + payload)
                endlessBytes += payload.count
            }
            endless(gen)
        }
    }

    /// Chunk frames of empty envelopes (pairs of zero bytes) whose payloads add up to `payloadBytes`.
    static func emptyEnvelopeChunks(payloadBytes: Int) -> [[UInt8]] {
        var n = (payloadBytes + 252) / 253
        if (payloadBytes - n) % 2 != 0 { n += 1 }   // the zeros must pair up into whole envelopes
        var zeros = payloadBytes - n
        var out: [[UInt8]] = []
        for _ in 0 ..< n {
            let m = min(252, zeros)
            zeros -= m
            out.append([0x2f, UInt8(m + 1), 0x43] + [UInt8](repeating: 0, count: m))
        }
        precondition(zeros == 0)
        return out
    }

    /// The chunk frames of a fetch holding `records`: envelopes of bundled records (a delta from the
    /// previous record of the envelope where one fits, else a new envelope), joined and cut into chunks.
    static func chunks(_ records: [Stored], size: Int) -> [[UInt8]] {
        var joined: [UInt8] = []
        var envelope: [UInt8] = []
        var previous: UInt64?
        func close() {
            guard !envelope.isEmpty else { return }
            joined += [UInt8(envelope.count & 0xff), UInt8(envelope.count >> 8)] + envelope
            envelope = []
            previous = nil
        }
        for r in records {
            var value = r.ringMs
            if let p = previous, r.ringMs >= p, r.ringMs - p < 100_000_000, envelope.count < 2000 {
                value = r.ringMs - p
            } else {
                close()
            }
            let ext = leb128(value) + r.body
            envelope += [0x11, r.tag, UInt8(ext.count)] + ext
            previous = r.ringMs
        }
        close()
        var out: [[UInt8]] = []
        var index = 0
        while index < joined.count {
            let piece = Array(joined[index ..< min(index + size, joined.count)])
            out.append([0x2f, UInt8(piece.count + 1), 0x43] + piece)
            index += size
        }
        return out
    }
}
