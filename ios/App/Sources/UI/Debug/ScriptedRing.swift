// WP5c's scripted fakes, as the wizard's tests and the debug app's scripted parts (ScriptedParts.swift) use
// them: the clock, the key store, the ring (a transport) and the server (review item 12: moved here from
// Tests/WizardTestWorld.swift, which uses them through `@testable import`). They came from RingCore's tests
// (not a module the app's tests can import), cut to what is used:
//   SimClock, XorCipher           from RingCore/Tests/RingCoreTests/DrainSim.swift
//   UIRing (WizRing), UIServer    from RingCore/Tests/RingCoreTests/PairingWorld.swift
//   MemoryKeys (MemoryKeyStore)   from RingCore/Tests/RingCoreTests/DrainWorld.swift
// In the tests every task runs on one thread (the SimExecutor's); in the debug app on many, so the ring and
// the server lock what they change, and the clock can also move with the phone's time (`runInRealTime`).
//
// Debug builds only: a release build compiles none of this.
//
// The firmware reply's head (09 12 02 00 00 03 04 03 01 00 01, version 3.4.3) and the battery frame's layout (0d 06
// <percent> 00 00 01 f0 0f) follow test vectors of open_oura, https://github.com/Th0rgal/open_oura at commit e57c43c
// (crates/oura-protocol/src/device.rs:114 and :124), used here as test data under its licence:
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

#if DEBUG
import Foundation
import RingCore

/// Phone time. `sleep` returns early when its task is cancelled. Ring events run on the same timeline.
final class SimClock: RingClock, @unchecked Sendable {
    private let lock = NSLock()
    private var now: UInt64
    private var seq = 0
    private var sleepers: [Int: (at: UInt64, continuation: CheckedContinuation<Void, Never>)] = [:]
    private var cancelledEarly: Set<Int> = []
    private var actions: [(at: UInt64, seq: Int, run: () -> Void)] = []

    init(nowMs: UInt64) { now = nowMs }

    func nowMs() -> UInt64 { lock.withLock { now } }

    func sleep(ms: UInt64) async {
        let id: Int = lock.withLock {
            seq += 1
            return seq
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let cancelled: Bool = lock.withLock {
                    if cancelledEarly.remove(id) != nil { return true }
                    let (at, overflow) = now.addingReportingOverflow(ms)
                    sleepers[id] = (overflow ? .max : at, continuation)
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

    func schedule(afterMs: UInt64, _ run: @escaping () -> Void) {
        lock.withLock {
            seq += 1
            actions.append((now + afterMs, seq, run))
        }
    }

    /// Moves to the earliest sleeper or event and fires it, unless it is later than `limit`. False when
    /// nothing is pending by then.
    func advance(upTo limit: UInt64 = .max) -> Bool {
        enum Due {
            case sleeper(CheckedContinuation<Void, Never>)
            case action(() -> Void)
        }
        let due: Due? = lock.withLock {
            let sleeper = sleepers.min { ($0.value.at, $0.key) < ($1.value.at, $1.key) }
            let index = actions.indices.min { (actions[$0].at, actions[$0].seq) < (actions[$1].at, actions[$1].seq) }
            if let i = index, sleeper.map({ (actions[i].at, actions[i].seq) < ($0.value.at, $0.key) }) ?? true {
                guard actions[i].at <= limit else { return nil }
                let action = actions.remove(at: i)
                now = max(now, action.at)
                return .action(action.run)
            }
            guard let s = sleeper, s.value.at <= limit else { return nil }
            sleepers[s.key] = nil
            now = max(now, s.value.at)
            return .sleeper(s.value.continuation)
        }
        switch due {
        case .sleeper(let continuation)?: continuation.resume()
        case .action(let run)?: run()
        case nil: return false
        }
        return true
    }

    func monotonic() -> MonoReading? { MonoReading(ms: nowMs()) }

    /// Moves time on with nothing firing (the owner looking at a page).
    func pass(_ ms: UInt64) { lock.withLock { now += ms } }

    var sleeping: Int { lock.withLock { sleepers.count } }

    /// The debug app's clock: from now on it moves with the phone's time, firing what falls due every
    /// `everyMs`, until the task is cancelled.
    func runInRealTime(everyMs: UInt64 = 10) -> Task<Void, Never> {
        let wall = SystemClock(), from = wall.nowMs(), start = nowMs()
        return Task.detached { [self] in
            while !Task.isCancelled {
                let target = start + (max(wall.nowMs(), from) - from)
                while advance(upTo: target) {}
                lock.withLock { now = max(now, target) }
                try? await Task.sleep(nanoseconds: everyMs * 1_000_000)
            }
        }
    }
}

/// An AES stand-in: the ring and the phone must only agree. Key XOR block.
struct XorCipher: BlockCipher {
    func encryptBlock(key: [UInt8], block: [UInt8]) throws -> [UInt8] { zip(key, block).map { $0 ^ $1 } }
}

final class MemoryKeys: KeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var keys: [String: [UInt8]] = [:]
    private var next: UInt8 = 0x40

    func key(serial: String) throws -> [UInt8]? { lock.withLock { keys[serial] } }
    func store(key: [UInt8], serial: String) throws { lock.withLock { keys[serial] = key } }
    func randomKey() throws -> [UInt8] {
        lock.withLock {
            next &+= 1
            return (0 ..< 16).map { next &+ UInt8($0) }
        }
    }
}

// MARK: - The ring (PairingWorld.swift's WizRing, cut)

/// A Ring 5 as the wizard and the drain see it. With `key` nil it is reset. Unauthenticated, a keyed ring
/// refuses everything but the keyless reads. Its answers come on `clock`. The settings (`authMode` and the
/// others) are set before a run.
final class UIRing: RingTransport, @unchecked Sendable {
    struct Gone: Error {}
    struct Stored {
        let ringMs: UInt64
        let tag: UInt8
        let body: [UInt8]
    }

    enum ProbeAnswer { case status(UInt8), battery, silence }
    enum InstallMode { case ack, silent, status(UInt8) }
    enum AuthMode { case normal, result(UInt8), silence }

    let clock: SimClock
    let serial: String
    var key: [UInt8]?
    var resetProbe = ProbeAnswer.status(0x02)
    var keyedProbe = ProbeAnswer.status(0x01)
    var installMode: (Int) -> InstallMode = { _ in .ack }
    var authMode: (Int) -> AuthMode = { _ in .normal }
    var nonceAnswer: (Int) -> ProbeAnswer? = { _ in nil }
    var connectFails: (Int) -> Bool = { _ in false }
    var refuseAfterAuth: ([UInt8]) -> UInt8? = { _ in nil }
    var bundlingOff = true
    let latencyMs: UInt64 = 20
    let connectMs: UInt64 = 100

    /// Guards what a connection changes (all below, `key` and `bundlingOff`).
    private let lock = NSLock()
    private(set) var writes: [[UInt8]] = []
    private(set) var connectCalls = 0
    private(set) var disconnectCalls = 0
    private(set) var connected = false
    private(set) var installs = 0
    private(set) var auths = 0
    private(set) var nonceRequests = 0

    private var store: [Stored] = []
    private var ms: UInt64 = 5_000
    private var authenticated = false
    private var nonce: [UInt8] = []
    /// METRICS-1: the sensors' modes by id.
    private var sensorModes: [UInt8: UInt8] = [0x0b: 0, 0x04: 0, 0x03: 0]
    private var nonceCounter: UInt8 = 0
    private var continuation: AsyncStream<[UInt8]>.Continuation?
    private var stream: AsyncStream<[UInt8]>?
    private var generation = 0

    init(clock: SimClock, serial: String) {
        self.clock = clock
        self.serial = serial
        for _ in 0 ..< 5 {
            ms += 1000
            store.append(Stored(ringMs: ms, tag: 0x60, body: [0xaa, 1, 2, 3, 4]))
        }
    }

    var totalCalls: Int { lock.withLock { connectCalls + disconnectCalls + writes.count } }

    /// Every record the ring holds, oldest first.
    var stored: [Stored] { lock.withLock { store } }

    /// `count` new records, one second apart.
    func addRecords(_ count: Int) {
        lock.withLock {
            for n in 0 ..< count {
                ms += 1000
                store.append(Stored(ringMs: ms, tag: 0x60, body: [0xaa, UInt8(truncatingIfNeeded: store.count), UInt8(n), 3, 4]))
            }
        }
    }

    func connect() async throws {
        let (n, started): (Int, Int) = lock.withLock {
            connectCalls += 1
            return (connectCalls, generation)
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in clock.schedule(afterMs: connectMs) { c.resume() } }
        if connectFails(n) { throw Gone() }
        try lock.withLock {
            // A drop while it was pending (the driver's cancel) ended it: it stays ended (review item 17).
            guard generation == started else { throw Gone() }
            generation += 1
            let (stream, continuation) = AsyncStream<[UInt8]>.makeStream()
            self.stream = stream
            self.continuation = continuation
            connected = true
            authenticated = false
        }
    }

    func disconnect() async { drop() }

    /// `disconnect()`, at once (the scripted Bluetooth driver's cancel).
    func drop() {
        lock.withLock {
            disconnectCalls += 1
            connected = false
            authenticated = false
            continuation?.finish()
            continuation = nil
            stream = nil
            generation += 1
        }
    }

    func write(_ bytes: [UInt8]) async throws { try send(bytes) }

    /// `write`, at once: its answers come later, on the clock.
    func send(_ bytes: [UInt8]) throws {
        try lock.withLock {
            writes.append(bytes)
            guard connected else { throw Gone() }
            respond(bytes)
        }
    }

    func notifications() -> AsyncStream<[UInt8]> { lock.withLock { stream } ?? AsyncStream { $0.finish() } }

    var lastAttErrorWasInsufficientSecurity: Bool { true }

    /// Under the lock.
    private func deliver(_ notifications: [[UInt8]], afterMs: UInt64? = nil) {
        let gen = generation
        clock.schedule(afterMs: afterMs ?? latencyMs) { [self] in
            lock.withLock {
                guard gen == generation else { return }
                for n in notifications { continuation?.yield(n) }
            }
        }
    }

    private func answer(_ probe: ProbeAnswer) {
        switch probe {
        case .status(let x): deliver([[0x2f, 0x02, 0x2f, x]])
        case .battery: deliver([[0x0d, 0x06, 0x50, 0x00, 0x00, 0x01, 0xf0, 0x0f]])
        case .silence: break
        }
    }

    /// Under the lock.
    private func respond(_ b: [UInt8]) {
        if b == [0x08, 0x03, 0x00, 0x00, 0x00] {
            deliver([[0x09, 0x12, 2, 0, 0, 3, 4, 3, 1, 0, 1, 1, 2, 3, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66]])
        } else if b == [0x18, 0x03, 0x08, 0x00, 0x10] {
            deliver([Self.productText(serial)])
        } else if b == [0x18, 0x03, 0x18, 0x00, 0x10] {
            deliver([Self.productText("HW5TEST")])
        } else if b == [0x0c, 0x00] {
            answer(authenticated ? .battery : key == nil ? resetProbe : keyedProbe)
        } else if b == [0x2f, 0x01, 0x2b] {
            nonceRequests += 1
            if let scripted = nonceAnswer(nonceRequests) { return answer(scripted) }
            guard key != nil else { return deliver([[0x2f, 0x02, 0x2f, 0x02]]) }
            nonceCounter &+= 1
            nonce = (0 ..< 15).map { nonceCounter &+ UInt8($0) }
            deliver([[0x2f, 0x10, 0x2c] + nonce])
        } else if b.count == 19, b.starts(with: [0x2f, 0x11, 0x2d]) {
            auths += 1
            switch authMode(auths) {
            case .normal:
                let ok = key.map { k in (try? XorCipher().encryptBlock(key: k, block: nonce + [0x01])) == Array(b[3...]) } ?? false
                if ok { authenticated = true }
                deliver([[0x2f, 0x02, 0x2e, ok ? 0x00 : 0x01]])
            case .result(let x): deliver([[0x2f, 0x02, 0x2e, x]])
            case .silence: break
            }
        } else if b.count == 18, b.starts(with: [0x24, 0x10]) {
            installs += 1
            guard key == nil else { return deliver([[0x25, 0x01, 0x01]]) }
            switch installMode(installs) {
            case .ack:
                key = Array(b[2...])
                deliver([[0x25, 0x01, 0x00]])
            case .silent:
                key = Array(b[2...])
            case .status(let x):
                deliver([[0x25, 0x01, x]])
            }
        } else if key != nil && !authenticated {
            deliver([[0x2f, 0x02, 0x2f, 0x01]])
        } else if let x = refuseAfterAuth(b) {
            deliver([[0x2f, 0x02, 0x2f, x]])
        } else if b == [0x2f, 0x03, 0x22, 0x02, 0x01] {
            deliver([[0x2f, 0x03, 0x23, 0x02, 0x00]])
        } else if b == [0x2f, 0x02, 0x20, 0x05] {
            deliver([bundlingOff ? [0x2f, 0x06, 0x21, 0x05, 0, 0, 0, 0] : [0x2f, 0x06, 0x21, 0x05, 1, 0, 1, 0]])
        } else if b == [0x2f, 0x02, 0x20, 0x02] {
            deliver([[0x2f, 0x06, 0x21, 0x02, 1, 0, 1, 0]])
        } else if b.count == 4, b.starts(with: [0x2f, 0x02, 0x20]), let mode = sensorModes[b[3]] {   // METRICS-1: at once, as DrainSim's
            deliver([[0x2f, 0x06, 0x21, b[3], mode, 0, 0, 0]], afterMs: 0)
        } else if b.count == 5, b.starts(with: [0x2f, 0x03, 0x22]), sensorModes[b[3]] != nil {
            sensorModes[b[3]] = b[4]
            deliver([[0x2f, 0x03, 0x23, b[3], 0x00]])
        } else if b == [0x2f, 0x02, 0x01, 0x00] || b == [0x2f, 0x02, 0x01, 0x01] {
            deliver([[0x2f, 0x04, 0x02, b[3], 0x01, 0x01]])
        } else if b == [0x2f, 0x02, 0x03, 0x01] {
            bundlingOff = false
            deliver([[0x2f, 0x02, 0x04, 0x01]])
        } else if b == [0x28, 0x01, 0x00] {
            deliver([[0x29, 0x01, 0x00]])
        } else if b.count == 11, b[0] == 0x12 {
            let seconds = b[2 ..< 10].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            ms += 10
            store.append(Stored(ringMs: ms, tag: 0x42, body: (0 ..< 4).map { UInt8(truncatingIfNeeded: seconds >> (8 * UInt64($0))) }))
        } else if b.count == 14, b.starts(with: [0x2f, 0x0c, 0x41]) {
            let start = b[4 ..< 12].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            let records = store.filter { $0.ringMs >= start }
            let count = records.count
            let summary: [UInt8] = [0x2f, 0x0a, 0x42, UInt8(count & 0xff), UInt8(count >> 8 & 0xff), 100, 0, 0, 0, 0, 0x00, 0x00]
            deliver(Self.chunks(records) + [summary])
        }
    }

    static func productText(_ text: String) -> [UInt8] {
        let bytes = [UInt8(0x00)] + Array(text.utf8)
        return [0x19, UInt8(bytes.count)] + bytes
    }

    /// The records as envelopes in fetch chunks (DrainSim's `SimRing.chunks`).
    static func chunks(_ records: [Stored]) -> [[UInt8]] {
        func leb128(_ value: UInt64) -> [UInt8] {
            var v = value, out: [UInt8] = []
            repeat {
                let byte = UInt8(v & 0x7f)
                v >>= 7
                out.append(v == 0 ? byte : byte | 0x80)
            } while v != 0
            return out
        }
        var joined: [UInt8] = [], envelope: [UInt8] = []
        var previous: UInt64?
        func close() {
            guard !envelope.isEmpty else { return }
            joined += [UInt8(envelope.count & 0xff), UInt8(envelope.count >> 8)] + envelope
            envelope = []
            previous = nil
        }
        for r in records {
            var value = r.ringMs
            if let p = previous, r.ringMs >= p, r.ringMs - p < 100_000_000, envelope.count < 2000 { value = r.ringMs - p } else { close() }
            let ext = leb128(value) + r.body
            envelope += [0x11, r.tag, UInt8(ext.count)] + ext
            previous = r.ringMs
        }
        close()
        return stride(from: 0, to: joined.count, by: 240).map { index in
            let piece = Array(joined[index ..< min(index + 240, joined.count)])
            return [0x2f, UInt8(piece.count + 1), 0x43] + piece
        }
    }
}

// MARK: - The server (PairingWorld.swift's FakeServer, cut)

final class UIServer: ServerAPI, @unchecked Sendable {
    private let lock = NSLock()
    let clock: RingClock
    let digest = CryptoKitDigest()
    var role = "live"
    var backupLastOkMs: UInt64?
    var unreachable: Set<String> = []
    /// Calls that answer with this error, by name.
    var failures: [String: ServerError] = [:]
    /// Calls that take this long on the clock before they answer, by name.
    var delayMs: [String: UInt64] = [:]
    // Guarded by `lock`: what the calls change.
    private var _rings: [String: RingInfo] = [:]
    private var keyHex: [String: String] = [:]

    init(clock: RingClock) { self.clock = clock }

    var rings: [String: RingInfo] {
        get { lock.withLock { _rings } }
        set { lock.withLock { _rings = newValue } }
    }

    func holdKey(_ key: [UInt8], serial: String) {
        let hex = key.map { String(format: "%02x", $0) }.joined(), fingerprint = KeyHash.fingerprint(key: key, digest: digest)
        lock.withLock {
            keyHex[serial] = hex
            _rings[serial]?.keyEscrowed = true
            _rings[serial]?.keyFingerprint = fingerprint
        }
    }

    private func enter(_ name: String) async throws {
        if let ms = delayMs[name] { await clock.sleep(ms: ms) }
        if unreachable.contains(name) { throw ServerError(status: nil, code: nil, retryAfter: nil) }
        if let error = failures[name] { throw error }
    }

    func status() async throws -> ServerStatus {
        try await enter("status")
        return ServerStatus(role: role, serverTimeMs: clock.nowMs(), rings: rings.values.sorted { $0.serial < $1.serial },
                            backupLastOkMs: backupLastOkMs)
    }

    func ring(serial: String) async throws -> RingInfo? {
        try await enter("ring")
        return rings[serial]
    }

    func escrowKey(serial: String, keyHex hex: String) async throws {
        try await enter("escrowKey")
        if let held = lock.withLock({ keyHex[serial] }), held != hex { throw ServerError(status: 409, code: "key_exists", retryAfter: nil) }
        let digits = Array(hex)   // RingCore sends 32 hex digits
        holdKey(stride(from: 0, to: digits.count - 1, by: 2).compactMap { UInt8(String(digits[$0 ... $0 + 1]), radix: 16) },
                serial: serial)
    }

    /// `checkOnly` (amendment 29 §5.6) compares the full hash and changes nothing.
    func markKeyVerified(serial: String, keySha256: String, offlineCopyConfirmed: Bool, checkOnly: Bool) async throws {
        try await enter(checkOnly ? "checkKey" : "markKeyVerified")
        if checkOnly {
            let held = lock.withLock { keyHex[serial] }.map { hex in
                KeyHash.sha256Hex(key: stride(from: 0, to: hex.count - 1, by: 2).compactMap {
                    UInt8(String(Array(hex)[$0 ... $0 + 1]), radix: 16)
                }, digest: digest)
            }
            guard held == keySha256 else { throw ServerError(status: 409, code: "key_mismatch", retryAfter: nil) }
            return
        }
        lock.withLock { _rings[serial]?.keyVerified = true }
    }

    func register(serial: String, hardwareId: String?, firmware: String?, bootloader: String?, api: String?,
                  tz: String, utcOffsetSeconds: Int, startHintMs: UInt64?, cleanBeforeMs: UInt64?, phoneNowMs: UInt64) async throws -> RingInfo {
        try await enter("register")
        return try lock.withLock {
            guard var ring = _rings[serial] else { throw ServerError(status: 403, code: "ring_not_authorised", retryAfter: nil) }
            ring.state = "registered"
            _rings[serial] = ring
            return ring
        }
    }
}
#endif
