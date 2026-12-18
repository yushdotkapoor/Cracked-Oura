// The pairing wizard's test world: a scripted Ring 5 behind a fake transport that answers both the wizard's
// commands and a drain session, a scripted server and owner, and the app's process, which can be killed and
// launched again over the same files, ring and server. Everything runs on the drain tests' SimExecutor and
// SimClock (DrainSim.swift), so a run is deterministic and takes no real time.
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

import Foundation
import XCTest
@testable import RingCore

/// One ordered record of what the ring, the server, the owner and the tagged transports saw.
final class Trace: @unchecked Sendable {
    private let lock = NSLock()
    private var _lines: [String] = []
    var lines: [String] { lock.withLock { _lines } }
    func add(_ line: String) { lock.withLock { _lines.append(line) } }
    func firstIndex(_ line: String) -> Int? { lines.firstIndex(of: line) }
    func firstIndex(prefix: String) -> Int? { lines.firstIndex { $0.hasPrefix(prefix) } }
    func count(prefix: String) -> Int { lines.filter { $0.hasPrefix(prefix) }.count }
}

/// A Ring 5 as the wizard and the drain see it. With `key` nil it is reset. Unauthenticated, a keyed ring
/// refuses everything but the keyless reads and answers the probe as `keyedProbe` says. Everything runs on
/// the test thread, so no field needs a lock.
final class WizRing: RingTransport, @unchecked Sendable {
    struct Gone: Error {}
    enum ProbeAnswer { case status(UInt8), battery, bytes([UInt8]), silence }
    enum InstallMode {
        /// Stores the key and answers `25 01 00`.
        case ack
        /// Stores the key; the acknowledgement is lost.
        case silent
        /// Stores the key, then the link drops before the acknowledgement.
        case dropAfterStoring
        /// The frame never arrives.
        case ignore
        /// The link drops; the frame never arrived.
        case dropWithoutStoring
        /// Answers `25 01 <x>` and stores nothing.
        case status(UInt8)
        /// Answers with these bytes and stores nothing.
        case frame([UInt8])
    }
    enum AuthMode { case normal, result(UInt8), silence, drop }

    var clock: SimClock
    let trace: Trace
    let name: String
    let serial: String
    var hardwareId = "HW5TEST"
    /// The serial the ring reports, when not `serial`.
    var reportedSerial: String?
    /// Nil: reset. Otherwise the key the ring holds.
    var key: [UInt8]?
    var resetProbe = ProbeAnswer.status(0x02)
    var keyedProbe = ProbeAnswer.status(0x01)
    /// The answer to the nth unauthenticated probe (from 1, over the ring's life), instead of the two above.
    var probeAnswer: (Int) -> ProbeAnswer? = { _ in nil }
    /// The nth install frame (from 1).
    var installMode: (Int) -> InstallMode = { _ in .ack }
    /// The nth authentication block (from 1).
    var authMode: (Int) -> AuthMode = { _ in .normal }
    /// The answer to the nth nonce request `2f 01 2b` (from 1), instead of the nonce (or the refusal of a
    /// reset ring).
    var nonceAnswer: (Int) -> ProbeAnswer? = { _ in nil }
    /// The nth connect (from 1) fails, throwing `connectFailure`.
    var connectFails: (Int) -> Bool = { _ in false }
    var connectFailure: Error = Gone()
    /// The nth write (from 1) takes this long before it reaches the ring (a write with response that iOS holds
    /// while the owner reads its pairing prompt).
    var writeHoldMs: (Int) -> UInt64 = { _ in 0 }
    /// The extended fetch is refused with `2f 02 00 41` while bundling is off.
    var refuseFetchWhileBundlingOff = false
    /// The reply to the bundling probe `2f 02 20 05`, when not the default for `bundlingOff`.
    var bundlingReply: [UInt8]?
    /// The ring does not answer the firmware read on the nth connection (from 1).
    var firmwareSilent: (Int) -> Bool = { _ in false }
    /// The answer to `0c 00` after authentication.
    var batteryAfterAuth = ProbeAnswer.battery
    var bundlingOff = true
    /// After authentication, a command for which this gives x is refused with `2f 02 2f x`.
    var refuseAfterAuth: ([UInt8]) -> UInt8? = { _ in nil }
    /// The link drops when the nth fetch (from 1) is written.
    var dropOnFetch: (Int) -> Bool = { _ in false }
    /// The link drops this long after the nth connection (from 1) opens.
    var dropAfterOpen: (Int) -> UInt64? = { _ in nil }
    var latencyMs: UInt64 = 20
    var connectMs: UInt64 = 100
    /// Called after each write is recorded, before the ring answers.
    var onWrite: (([UInt8]) -> Void)?
    /// Whether the wizard's "sent" persist (with `install_sent_before`) was in the store when the first
    /// authentication block was written; nil before it (v3:1602 as amendment 28 §7.6 reads it).
    private(set) var firstBlockSeen: Bool?
    /// Reads the store's `install_sent_before`; set by the world.
    var flagSetNow: () -> Bool = { false }
    /// Amendment 29 §5.8: for each authentication block, the transport's tag that wrote it, and whether on that
    /// link the serial read was answered with this ring's serial, the probe answered "keyed", and the server
    /// had confirmed a key's full hash (`keyCheckedNow`, set by the world).
    private(set) var authWrites: [(tag: String?, serialMatched: Bool, keyedProbe: Bool, keyChecked: Bool)] = []
    var keyCheckedNow: () -> Bool = { false }
    /// The tag of the transport whose write is in flight (set by `Tagged`).
    var writerTag: String?
    private var linkSerialMatched = false
    private var linkKeyedProbe = false
    /// A write for which this is true never returns, and its bytes are neither recorded nor answered.
    var hangBeforeWrite: ([UInt8]) -> Bool = { _ in false }
    private(set) var hungAtWrite = false

    // What the transport saw.
    private(set) var writes: [[UInt8]] = []
    private(set) var connectCalls = 0
    private(set) var disconnectCalls = 0
    private(set) var notificationCalls = 0
    /// `connect()` calls made while a connection was open or being opened.
    private(set) var overlaps = 0
    private(set) var consumersPerConnection: [Int] = []
    private(set) var connected = false
    private(set) var connections = 0
    private(set) var probes = 0
    private(set) var installs = 0
    private(set) var auths = 0
    private(set) var nonceRequests = 0
    private(set) var fetches = 0

    // The ring's data, for the drain.
    private(set) var store: [SimRing.Stored] = []
    private var ms: UInt64 = 5_000
    private var uid: UInt32 = 0
    private var connecting = false
    private var authenticated = false
    private var nonce: [UInt8] = []
    private var nonceCounter: UInt8 = 0
    private var continuation: AsyncStream<[UInt8]>.Continuation?
    private var stream: AsyncStream<[UInt8]>?
    private var generation = 0

    init(clock: SimClock, trace: Trace, name: String = "ring", serial: String) {
        self.clock = clock
        self.trace = trace
        self.name = name
        self.serial = serial
    }

    var totalCalls: Int { connectCalls + disconnectCalls + writes.count + notificationCalls }

    /// Writes `n` records, a second apart.
    func add(_ n: Int, tag: UInt8 = 0x60) {
        for _ in 0 ..< n {
            ms += 1000
            append(tag: tag, prefix: [0xaa])
        }
    }

    private func append(tag: UInt8, prefix: [UInt8]) {
        uid += 1
        store.append(SimRing.Stored(ringMs: ms, tag: tag, uid: uid, body: prefix + littleEndianBytes(UInt64(uid), count: 4)))
    }

    // MARK: RingTransport

    func connect() async throws {
        connectCalls += 1
        if connected || connecting { overlaps += 1 }
        connecting = true
        trace.add("\(name) connect")
        let n = connectCalls
        await after(connectMs)
        connecting = false
        if connectFails(n) {
            trace.add("\(name) connect failed")
            throw connectFailure
        }
        open()
    }

    func disconnect() async {
        disconnectCalls += 1
        trace.add("\(name) disconnect")
        close()
    }

    func write(_ bytes: [UInt8]) async throws {
        let tag = writerTag   // read before any wait: another transport may write meanwhile
        writerTag = nil
        if hangBeforeWrite(bytes) {
            hungAtWrite = true
            await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }   // never resumed: the app is killed here
        }
        let hold = writeHoldMs(writes.count + 1)
        if hold > 0 { await after(hold) }
        if bytes.count == 19, bytes.starts(with: [0x2f, 0x11, 0x2d]) {
            if firstBlockSeen == nil { firstBlockSeen = flagSetNow() }
            authWrites.append((tag, connected && linkSerialMatched, connected && linkKeyedProbe, keyCheckedNow()))
        }
        writes.append(bytes)
        trace.add("\(name) write \(Self.hex(Array(bytes.prefix(3))))")
        onWrite?(bytes)
        guard connected else { throw Gone() }
        respond(bytes)
    }

    func notifications() -> AsyncStream<[UInt8]> {
        notificationCalls += 1
        if !consumersPerConnection.isEmpty { consumersPerConnection[consumersPerConnection.count - 1] += 1 }
        return stream ?? AsyncStream { $0.finish() }
    }

    var lastAttErrorWasInsufficientSecurity: Bool { true }

    /// The link is lost: the stream finishes and answers on the way are dropped.
    func dropLink() {
        guard connected else { return }
        trace.add("\(name) drop")
        close()
    }

    private func open() {
        generation += 1
        connections += 1
        let (stream, continuation) = AsyncStream<[UInt8]>.makeStream()
        self.stream = stream
        self.continuation = continuation
        connected = true
        authenticated = false
        linkSerialMatched = false
        linkKeyedProbe = false
        consumersPerConnection.append(0)
        trace.add("\(name) connected")
        if let ms = dropAfterOpen(connections) {
            let gen = generation
            clock.schedule(afterMs: ms) { [self] in
                guard gen == generation else { return }
                dropLink()
            }
        }
    }

    private func close() {
        connected = false
        authenticated = false
        continuation?.finish()
        continuation = nil
        stream = nil
        generation += 1
    }

    private func after(_ ms: UInt64) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in clock.schedule(afterMs: ms) { c.resume() } }
    }

    private func deliver(_ notifications: [[UInt8]]) {
        let gen = generation
        clock.schedule(afterMs: latencyMs) { [self] in
            guard gen == generation else { return }
            for n in notifications { continuation?.yield(n) }
        }
    }

    private func answer(_ probe: ProbeAnswer) {
        switch probe {
        case .status(let x): deliver([[0x2f, 0x02, 0x2f, x]])
        case .battery: deliver([[0x0d, 0x06, 0x50, 0x00, 0x00, 0x01, 0xf0, 0x0f]])
        case .bytes(let b): deliver([b])
        case .silence: break
        }
    }

    // MARK: The protocol

    private func respond(_ b: [UInt8]) {
        if b == [0x08, 0x03, 0x00, 0x00, 0x00] {
            if !firmwareSilent(connections) {
                deliver([[0x09, 0x12, 2, 0, 0, 3, 4, 3, 1, 0, 1, 1, 2, 3, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66]])
            }
        } else if b == [0x18, 0x03, 0x08, 0x00, 0x10] {
            linkSerialMatched = reportedSerial == nil || reportedSerial == serial
            deliver([Self.productText(reportedSerial ?? serial)])
        } else if b == [0x18, 0x03, 0x18, 0x00, 0x10] {
            deliver([Self.productText(hardwareId)])
        } else if b == [0x0c, 0x00] {
            if authenticated {
                answer(batteryAfterAuth)
            } else {
                probes += 1
                let probe = probeAnswer(probes) ?? (key == nil ? resetProbe : keyedProbe)
                if case .status(let x) = probe, x == 0x01 || x == 0x03 { linkKeyedProbe = true }
                answer(probe)
            }
        } else if b == [0x2f, 0x01, 0x2b] {
            nonceRequests += 1
            if let scripted = nonceAnswer(nonceRequests) {
                answer(scripted)
                return
            }
            guard key != nil else {
                deliver([[0x2f, 0x02, 0x2f, 0x02]])
                return
            }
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
            case .drop: dropLink()
            }
        } else if b.count == 18, b.starts(with: [0x24, 0x10]) {
            installs += 1
            guard key == nil else {
                deliver([[0x25, 0x01, 0x01]])   // a keyed ring refuses
                return
            }
            switch installMode(installs) {
            case .ack:
                key = Array(b[2...])
                deliver([[0x25, 0x01, 0x00]])
            case .silent:
                key = Array(b[2...])
            case .dropAfterStoring:
                key = Array(b[2...])
                dropLink()
            case .ignore:
                break
            case .dropWithoutStoring:
                dropLink()
            case .status(let x):
                deliver([[0x25, 0x01, x]])
            case .frame(let bytes):
                deliver([bytes])
            }
        } else if key != nil && !authenticated {
            deliver([[0x2f, 0x02, 0x2f, 0x01]])   // everything else needs authentication on a keyed ring
        } else if let x = refuseAfterAuth(b) {
            deliver([[0x2f, 0x02, 0x2f, x]])
        } else if b == [0x2f, 0x03, 0x22, 0x02, 0x01] {
            deliver([[0x2f, 0x03, 0x23, 0x02, 0x00]])
        } else if b == [0x2f, 0x02, 0x20, 0x05], let reply = bundlingReply {
            deliver([reply])
        } else if b == [0x2f, 0x02, 0x20, 0x05] {
            deliver([bundlingOff ? [0x2f, 0x06, 0x21, 0x05, 0, 0, 0, 0] : [0x2f, 0x06, 0x21, 0x05, 1, 0, 1, 0]])
        } else if b == [0x2f, 0x02, 0x20, 0x02] {
            deliver([[0x2f, 0x06, 0x21, 0x02, 1, 0, 1, 0]])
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
            append(tag: 0x42, prefix: littleEndianBytes(seconds, count: 4))
        } else if b.count == 14, b.starts(with: [0x2f, 0x0c, 0x41]) {
            fetches += 1
            if refuseFetchWhileBundlingOff && bundlingOff {
                deliver([[0x2f, 0x02, 0x00, 0x41]])
                return
            }
            if dropOnFetch(fetches) {
                dropLink()
                return
            }
            let start = b[4 ..< 12].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            let records = store.filter { $0.ringMs >= start }
            let count = records.count
            let summary: [UInt8] = [0x2f, 0x0a, 0x42, UInt8(count & 0xff), UInt8(count >> 8 & 0xff), 100, 0, 0, 0, 0, 0x00, 0x00]
            deliver(SimRing.chunks(records, size: 240) + [summary])
        }
    }

    static func productText(_ text: String) -> [UInt8] {
        let bytes = [UInt8(0x00)] + Array(text.utf8)
        return [0x19, UInt8(bytes.count)] + bytes
    }

    static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
    }

    /// Index of the first write that starts with `prefix` and has `count` bytes.
    func firstWrite(_ prefix: [UInt8], count: Int) -> Int? {
        writes.firstIndex { $0.count == count && $0.starts(with: prefix) }
    }

    func writes(_ prefix: [UInt8], count: Int) -> Int {
        writes.filter { $0.count == count && $0.starts(with: prefix) }.count
    }
}

/// A transport in front of a WizRing that names its caller in the trace and tells `onCall`.
final class Tagged: RingTransport, @unchecked Sendable {
    let base: WizRing
    let tag: String
    var onCall: ((String, String) -> Void)?
    private(set) var calls = 0

    init(_ base: WizRing, tag: String) {
        self.base = base
        self.tag = tag
    }

    private func note(_ what: String) {
        calls += 1
        base.trace.add("\(tag): \(what)")
        onCall?(tag, what)
    }

    func connect() async throws {
        note("connect")
        try await base.connect()
    }

    func disconnect() async {
        note("disconnect")
        await base.disconnect()
    }

    func write(_ bytes: [UInt8]) async throws {
        note("write")
        base.writerTag = tag
        try await base.write(bytes)
    }

    func notifications() -> AsyncStream<[UInt8]> {
        note("notifications")
        return base.notifications()
    }

    var lastAttErrorWasInsufficientSecurity: Bool { base.lastAttErrorWasInsufficientSecurity }
}

/// The server of v3 A3 and A4 for the wizard's five calls.
final class FakeServer: ServerAPI, @unchecked Sendable {
    private let lock = NSLock()
    private var _clock: SimClock
    let trace: Trace
    private let digest = TestSHA256()

    var role = "live"
    var rings: [String: RingInfo] = [:]
    var backupLastOkMs: UInt64?
    private(set) var keyHex: [String: String] = [:]
    /// Calls of these names throw this error (persistently).
    var failures: [String: ServerError] = [:]
    /// Calls of these names throw a network error (no status).
    var unreachable: Set<String> = []
    /// Calls of these names never return unless their task is cancelled.
    var hang: Set<String> = []
    /// Called with the method name at the start of each call.
    var onCall: ((String) -> Void)?
    private(set) var calls: [String] = []
    private(set) var registrations: [(tz: String, utcOffsetSeconds: Int, hardwareId: String?, firmware: String?, bootloader: String?, api: String?)] = []
    private(set) var verified: [(keySha256: String, offline: Bool)] = []
    /// The hashes `check_only` answered 204 for (amendment 29 §5.6).
    private(set) var checks: [String] = []
    /// The `start_hint_ms` of each registration.
    private(set) var hints: [UInt64?] = []
    /// PKG-7: the `clean_before_ms` and `phone_now_ms` each registration was given.
    private(set) var cleanTimes: [(cleanBeforeMs: UInt64?, phoneNowMs: UInt64)] = []
    /// PKG-7: the server keeps and answers clean times (its `server_now_ms` is the sim's clock); off, it is an older one.
    var knowsCleanTimes = false

    var clock: SimClock {
        get { lock.withLock { _clock } }
        set { lock.withLock { _clock = newValue } }
    }

    init(clock: SimClock, trace: Trace) {
        _clock = clock
        self.trace = trace
    }

    static func ring(_ serial: String, state: String = "authorised") -> RingInfo {
        RingInfo(serial: serial, state: state, cutoverUtcMs: nil, resumeCursorMs: 0, recordsTotal: 0, keyEscrowed: false,
                 keyFingerprint: nil, keyVerified: false, confirmedCopies: 0)
    }

    /// Escrows `key` for `serial` as `PUT key` would.
    func holdKey(_ key: [UInt8], serial: String) {
        keyHex[serial] = lowercaseHex(key)
        rings[serial]?.keyEscrowed = true
        rings[serial]?.keyFingerprint = KeyHash.fingerprint(key: key, digest: digest)
    }

    private func answer(_ ring: RingInfo) -> RingInfo {
        var ring = ring
        if knowsCleanTimes { ring.serverNowMs = clock.nowMs() } else { ring.cleanBeforeMs = nil }
        return ring
    }

    private func enter(_ name: String) async throws {
        calls.append(name)
        trace.add("server \(name)")
        onCall?(name)
        if hang.contains(name) {
            await clock.sleep(ms: 1_000_000_000)
            throw CancellationError()
        }
        if unreachable.contains(name) { throw ServerError(status: nil, code: nil, retryAfter: nil) }
        if let error = failures[name] { throw error }
    }

    func status() async throws -> ServerStatus {
        try await enter("status")
        return ServerStatus(role: role, serverTimeMs: clock.nowMs(), rings: rings.values.sorted { $0.serial < $1.serial }.map(answer),
                            backupLastOkMs: backupLastOkMs)
    }

    func ring(serial: String) async throws -> RingInfo? {
        try await enter("ring")
        return rings[serial].map(answer)
    }

    func escrowKey(serial: String, keyHex hex: String) async throws {
        try await enter("escrowKey")
        guard rings[serial] != nil else { throw ServerError(status: 403, code: "ring_not_authorised", retryAfter: nil) }
        if let held = keyHex[serial], held != hex { throw ServerError(status: 409, code: "key_exists", retryAfter: nil) }
        let bytes = PairingFlow.parseKey(hex)!
        holdKey(bytes, serial: serial)
    }

    func markKeyVerified(serial: String, keySha256: String, offlineCopyConfirmed: Bool, checkOnly: Bool) async throws {
        try await enter(checkOnly ? "checkKey" : "markKeyVerified")
        guard let hex = keyHex[serial], KeyHash.sha256Hex(key: PairingFlow.parseKey(hex)!, digest: digest) == keySha256 else {
            throw ServerError(status: 409, code: "key_mismatch", retryAfter: nil)
        }
        if checkOnly {
            checks.append(keySha256)
            trace.add("server key checked")
            return
        }
        verified.append((keySha256, offlineCopyConfirmed))
        rings[serial]?.keyVerified = true
    }

    func register(serial: String, hardwareId: String?, firmware: String?, bootloader: String?, api: String?,
                  tz: String, utcOffsetSeconds: Int, startHintMs: UInt64?, cleanBeforeMs: UInt64?, phoneNowMs: UInt64) async throws -> RingInfo {
        try await enter("register")
        guard var ring = rings[serial] else { throw ServerError(status: 403, code: "ring_not_authorised", retryAfter: nil) }
        if rings.values.contains(where: { $0.serial != serial && $0.state == "registered" }) {
            throw ServerError(status: 409, code: "another_ring_active", retryAfter: nil)
        }
        registrations.append((tz, utcOffsetSeconds, hardwareId, firmware, bootloader, api))
        hints.append(startHintMs)
        cleanTimes.append((cleanBeforeMs, phoneNowMs))
        if knowsCleanTimes, ring.cleanBeforeMs == nil { ring.cleanBeforeMs = cleanBeforeMs }
        if ring.cutoverUtcMs == nil { ring.cutoverUtcMs = clock.nowMs() }
        ring.state = "registered"
        rings[serial] = ring
        return answer(ring)
    }
}

/// The owner, answering from a script. By default every confirmation is yes, the second pairing prompt is
/// "no", and the key is typed back exactly as shown.
final class ScriptedOwner: OwnerPrompt, @unchecked Sendable {
    private let lock = NSLock()
    let trace: Trace
    private var _shown: [PairingStep] = []
    private var _asked: [String] = []
    private var _messages: [PairingStep: String] = [:]
    private var _pages: [(step: PairingStep, message: String)] = []
    private var groups: [String] = []
    /// Answers by question name, used before the defaults; the first of a list is used and removed.
    var script: [String: [OwnerAnswer]] = [:]
    /// The text typed for `enterExistingKey`.
    var existingKey: String?
    /// `show` of this step never returns: the app is killed there.
    var freezeAt: PairingStep?
    private(set) var frozen: PairingStep?
    /// Called at each page, before it returns.
    var onShow: ((PairingStep) -> Void)?
    /// Whether the stored wizard's `install_sent_before` is true now (A28 §3 test 4).
    var flagNow: () -> Bool = { false }
    private var _pagesWhileFlag: [String] = []
    /// The text of every page shown while the flag was true.
    var pagesWhileFlag: [String] { lock.withLock { _pagesWhileFlag } }
    /// Each answer takes this long, on `clock` (the interleaving test).
    var thinkMs: (() -> UInt64)?
    /// The page of this step stays open this long, on `clock`, before `show` returns.
    var holdMs: [PairingStep: UInt64] = [:]
    var clock: SimClock?

    init(trace: Trace) { self.trace = trace }

    var shown: [PairingStep] { lock.withLock { _shown } }
    /// Every page in order, with its text.
    var pages: [(step: PairingStep, message: String)] { lock.withLock { _pages } }
    /// The groups of the last `showKey`.
    var lastGroups: [String] { lock.withLock { groups } }
    var asked: [String] { lock.withLock { _asked } }
    private var _bundlingAsks: [Bool] = []
    /// The `fetchRefused` of each `approveBundling`.
    var bundlingAsks: [Bool] { lock.withLock { _bundlingAsks } }
    func message(_ step: PairingStep) -> String? { lock.withLock { _messages[step] } }

    func show(step: PairingStep, message: String) async {
        lock.withLock {
            _shown.append(step)
            _messages[step] = message
            _pages.append((step, message))
        }
        if flagNow() { lock.withLock { _pagesWhileFlag.append(message) } }
        // The page shown while enterPairing() waits (a17 G-5 rule 8, a22 item 5) is traced by name.
        trace.add(step == .syncWait ? "show waiting" : "show \(step.rawValue)")
        onShow?(step)
        if freezeAt == step {
            frozen = step
            await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }   // never resumed
        }
        if let ms = holdMs[step], let clock { await clock.sleep(ms: ms) }
    }

    func ask(_ question: OwnerQuestion) async -> OwnerAnswer {
        let name = Self.name(question)
        lock.withLock { _asked.append(name) }
        trace.add("ask \(name)")
        if case .showKey(let shown) = question { lock.withLock { groups = shown } }
        if case .approveBundling(let refused) = question { lock.withLock { _bundlingAsks.append(refused) } }
        if let thinkMs, let clock { await clock.sleep(ms: thinkMs()) }
        if var answers = script[name], !answers.isEmpty {
            let first = answers.removeFirst()
            script[name] = answers
            return first
        }
        switch question {
        case .pairingPromptSeenAgain: return .no
        case .enterKey: return .text(lastGroups.joined(separator: " "))
        case .enterExistingKey: return existingKey.map { .text($0) } ?? .cancelled
        default: return .yes
        }
    }

    static func name(_ question: OwnerQuestion) -> String {
        switch question {
        case .confirmReset: return "confirmReset"
        case .pairingPromptSeen: return "pairingPromptSeen"
        case .pairingPromptSeenAgain: return "pairingPromptSeenAgain"
        case .showKey: return "showKey"
        case .enterKey: return "enterKey"
        case .enterExistingKey: return "enterExistingKey"
        case .approveBundling: return "approveBundling"
        case .confirmOuraAppCutOff: return "confirmOuraAppCutOff"
        case .confirmForgotten: return "confirmForgotten"
        }
    }
}

/// The app around one wizard: state, keys, server, owner, ring, gate, drain engine and `PairingFlow`. A
/// "process" (store, gate, engine, flow and the Sim) can be killed and launched again; files, Keychain,
/// server, ring and owner survive.
final class PairingWorld: @unchecked Sendable {   // every task runs on the test thread
    static let start: UInt64 = 1_800_000_000_000
    let serial = "RING0001"
    /// The identifier the app records at R5 or RA5 (a test may change it: a new bond's identifier).
    var peripheralId = "PERIPHERAL-1"
    /// `run`, `start` and `crash` run a take-over (amendment 29 §5), and the oracle is part adopt's (§5.8).
    var takeOver = false
    /// Given to the flow of each launch: set before `relaunch()` (or `crash`) for the next process's flow.
    var keyedProbeReply: KeyedProbeReply
    private(set) var sim: Sim
    /// The phone's clocks, as the wizard and its engine read them (the sim's, until a test steps or reboots the phone).
    let phone: PhoneClock
    let trace = Trace()
    let files = MemoryFileStore()
    let notifier = RecordingNotifier()
    let log = RecordingLog()
    let keys = MemoryKeyStore()
    let zone = SimZone()
    let ids = CountingIDs()
    let sink = RecordingSink()
    let server: FakeServer
    let owner: ScriptedOwner
    let ring: WizRing
    /// The transport the wizard is given, and the one its drain engine (R16) is given.
    private(set) var wizardTransport: Tagged
    private(set) var engineTransport: Tagged
    private(set) var gate = SessionGate()
    private(set) var store: StateStore
    private(set) var engine: DrainEngine
    private(set) var flow: PairingFlow
    /// When true the app records the scanned peripheral in the wizard state at R5, as WP6c must.
    var appRecordsPeripheral = true
    private(set) var launches = 1

    /// The app's executor hop given to every `PairingFlow` of this world (T rule 10).
    let onAppExecutor: PairingFlow.AppExecutorHop

    /// `keyedProbeReply`: `.refused` (the shipped value) unless a test needs another (`.unknown` or `.battery`
    /// stops every pairing before R1, WP-O review); the world gives it to every flow explicitly.
    init(keyedProbeReply: KeyedProbeReply = .refused, onAppExecutor: @escaping PairingFlow.AppExecutorHop = { $0() }) {
        PairingFlow.processEnded()   // each world is a new process: a run an earlier test left frozen is gone
        self.onAppExecutor = onAppExecutor   // T G-5 rule 10: the app executor hop
        self.keyedProbeReply = keyedProbeReply
        sim = Sim(nowMs: Self.start)
        phone = PhoneClock(sim.clock)
        server = FakeServer(clock: sim.clock, trace: trace)
        server.rings[serial] = FakeServer.ring(serial)
        server.backupLastOkMs = Self.start - 3_600_000
        owner = ScriptedOwner(trace: trace)
        ring = WizRing(clock: sim.clock, trace: trace, serial: serial)
        ring.add(20)
        wizardTransport = Tagged(ring, tag: "wizard")
        engineTransport = Tagged(ring, tag: "r16")
        let store = StateStore(files: files, directory: "/app", notifier: notifier)
        self.store = store
        engine = Self.makeEngine(transport: engineTransport, clock: phone, store: store, gate: gate, zone: zone, ids: ids, keys: keys,
                                 sink: sink, notifier: notifier, log: log)
        flow = PairingFlow(transport: wizardTransport, cipher: XorCipher(), digest: TestSHA256(), clock: phone, zone: zone,
                           server: server, keys: keys, owner: owner, state: store, drain: engine, notifier: notifier,
                           log: log, gate: gate, keyedProbeReply: keyedProbeReply, onAppExecutor: onAppExecutor)
        owner.clock = sim.clock
        owner.onShow = { [unowned self] step in
            if step == .r5 || step == .ra5, appRecordsPeripheral {
                try! store.update { $0.wizard?.peripheralId = self.peripheralId }
            }
        }
        ring.flagSetNow = { [unowned self] in self.wizard?.installSentBefore == true }
        ring.keyCheckedNow = { [unowned self] in !self.server.checks.isEmpty }
        owner.flagNow = ring.flagSetNow
    }

    private static func makeEngine(transport: RingTransport, clock: RingClock, store: StateStore, gate: SessionGate, zone: SimZone,
                                   ids: CountingIDs, keys: MemoryKeyStore, sink: RecordingSink, notifier: RecordingNotifier,
                                   log: RecordingLog) -> DrainEngine {
        DrainEngine(DrainDependencies(
            transport: transport, cipher: XorCipher(), digest: TestSHA256(), clock: clock, zone: zone, ids: ids,
            state: store, keys: keys, sink: sink, notifier: notifier, log: log,
            appInfo: (app: "1.0 (1)", os: "iOS 17.5", model: "iPhone15,2"), gate: gate))
    }

    /// One of the app's background engines (WP6d) for `ring`, on its own transport tagged `tag`, sharing this
    /// process's state, keys and gate.
    func backgroundEngine(_ ring: WizRing, tag: String) -> (engine: DrainEngine, transport: Tagged) {
        let transport = Tagged(ring, tag: tag)
        return (Self.makeEngine(transport: transport, clock: phone, store: store, gate: gate, zone: zone, ids: ids, keys: keys,
                                sink: sink, notifier: notifier, log: log), transport)
    }

    /// Another ring, paired before this wizard: its own WizRing (`name` in the trace) holding its key, the key in
    /// the Keychain and its entry in the state.
    func addPairedRing(serial: String, name: String) -> WizRing {
        let other = WizRing(clock: sim.clock, trace: trace, name: name, serial: serial)
        let key: [UInt8] = Array(0x30 ..< 0x40)
        other.key = key
        other.add(20)
        try! keys.store(key: key, serial: serial)
        try! store.update { $0.rings[serial] = newRingState(peripheralId: "PERIPHERAL-\(name)", lastEvidenceMs: self.now) }
        return other
    }

    var now: UInt64 { sim.clock.nowMs() }
    /// T G-5 rule 6: the serial whose connection the wizard holds.
    var pairingSerial: String? { gate.pairingSerial }
    var state: AppState { try! store.read() }
    var wizard: WizardState? { state.wizard }
    var key: [UInt8]? { try? keys.key(serial: serial) }

    /// The app is killed and launched again: the link drops, memory (gate, flow, engine) is gone, the files,
    /// Keychain, server, ring and owner remain. The old process's tasks are never run again.
    func relaunch() {
        PairingFlow.processEnded()   // the killed process's run never ends; the new process's slot is free
        ring.dropLink()
        sim = Sim(nowMs: sim.clock.nowMs())
        phone.base = sim.clock
        phone.relaunchApp()
        ring.clock = sim.clock
        server.clock = sim.clock
        owner.clock = sim.clock
        owner.freezeAt = nil
        launches += 1
        gate = SessionGate()
        wizardTransport = Tagged(ring, tag: "wizard")
        engineTransport = Tagged(ring, tag: "r16")
        store = StateStore(files: files, directory: "/app", notifier: notifier)
        engine = Self.makeEngine(transport: engineTransport, clock: phone, store: store, gate: gate, zone: zone, ids: ids, keys: keys,
                                 sink: sink, notifier: notifier, log: log)
        flow = PairingFlow(transport: wizardTransport, cipher: XorCipher(), digest: TestSHA256(), clock: phone, zone: zone,
                           server: server, keys: keys, owner: owner, state: store, drain: engine, notifier: notifier,
                           log: log, gate: gate, keyedProbeReply: keyedProbeReply, onAppExecutor: onAppExecutor)
    }

    /// Runs `flow.run` to its end and checks what must hold after every run.
    @discardableResult
    func run(file: StaticString = #filePath, line: UInt = #line) -> PairingOutcome {
        let flow = self.flow, serial = self.serial, takeOver = self.takeOver
        guard let outcome = sim.run({ await flow.run(serial: serial, takeOver: takeOver) }) else {
            XCTFail("run never ended", file: file, line: line)
            return .stopped(at: .p1, reason: "deadlock")
        }
        checkAfterRun(file: file, line: line)
        if case .stopped(_, let reason) = outcome, wizard?.installSentBefore == true {
            XCTAssertFalse(Self.advisesAReset(reason), "A28 §3.2: a stop advises a reset while the flag is true: \(reason)",
                           file: file, line: line)
        }
        return outcome
    }

    /// The cancel's stop once our key may be on the ring (wizard-2's warning ends it).
    static let interruptedWarned = PairingFlow.interruptedText + " " + PairingFlow.noForgetText
    /// R9's stop once every install of the wizard was refused outright (audit wizard-1): the key is not on the
    /// ring, so no Forget warning (the review).
    static let everyInstallRefusedStop = PairingFlow.everyInstallRefusedText

    /// A28 §3 test 4: a text that is neither §3.2's text (either form) nor R12's failure text (v3:1000), and
    /// holds one of the phrases §3.2 forbids while `install_sent_before` is true. wizard-2's `noForgetText` and
    /// R17's list forbid Forget This Device too, so they are no advice; wizard-1's stop is the PA's exception.
    static func advisesAReset(_ text: String) -> Bool {
        if [PairingFlow.flagText, PairingFlow.flagLatchedText, PairingFlow.reconnectFailureText,
            PairingFlow.r17Text, PairingFlow.everyInstallRefusedText].contains(where: text.contains) { return false }
        let text = text.replacingOccurrences(of: PairingFlow.noForgetText, with: "")
        return ["reset the ring in the Oura app", "set the ring up again", "set up again with the Oura app", "Forget This Device",
                "forget the ring", "Nothing has been changed"].contains(where: text.contains)
    }

    /// Runs `flow.run` until the owner sees `step` (where the app is then killed), then launches again.
    func crash(at step: PairingStep, file: StaticString = #filePath, line: UInt = #line) {
        owner.freezeAt = step
        crash(when: { self.owner.frozen == step }, file: file, line: line)
        owner.freezeAt = nil
    }

    /// Runs `flow.run` until `condition` holds after the ready tasks ran, then kills and launches the app.
    func crash(when condition: @escaping () -> Bool, file: StaticString = #filePath, line: UInt = #line) {
        let ended = start()
        if !advance(until: { condition() || ended.value != nil }) {
            XCTFail("the crash point was never reached", file: file, line: line)
        } else if !condition(), let outcome = ended.value {
            XCTFail("the run ended (\(outcome)) before the crash point", file: file, line: line)
        }
        relaunch()
    }

    /// Starts `flow.run` without waiting for it; `advance(until:)` drives it.
    func start() -> ResultBox<PairingOutcome> {
        let flow = self.flow, serial = self.serial, takeOver = self.takeOver
        let box = ResultBox<PairingOutcome>()
        sim.spawn { box.set(await flow.run(serial: serial, takeOver: takeOver)) }
        return box
    }

    /// Runs ready tasks and moves the clock until `condition` holds. False when nothing is left to run first.
    @discardableResult
    func advance(until condition: () -> Bool, maxSteps: Int = 2_000_000) -> Bool {
        var steps = 0
        while true {
            sim.executor.runUntilIdle()
            if condition() { return true }
            guard steps < maxSteps, sim.clock.advance() else { return false }
            steps += 1
        }
    }

    /// Runs everything left (sleepers and ring events too) until nothing is pending.
    func settle(maxSteps: Int = 2_000_000) {
        _ = advance(until: { false }, maxSteps: maxSteps)
    }

    /// Starts `body` on the simulation from inside a running task (a page, a transport call): it is queued and
    /// runs when the current job yields.
    func detach(_ body: @escaping @Sendable () async -> Void) {
        sim.executor.start { await body() }
    }

    /// What holds after every run of the wizard.
    func checkAfterRun(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(ring.overlaps, 0, "a connect while a connection was open", file: file, line: line)
        XCTAssertTrue(ring.consumersPerConnection.allSatisfy { $0 <= 1 }, "more than one reader of a stream", file: file, line: line)
        XCTAssertFalse(ring.connected, "the wizard left the ring connected", file: file, line: line)
        XCTAssertFalse(gate.pairingActive, "the gate is still set after run", file: file, line: line)
        XCTAssertEqual(sim.clock.sleeping, 0, "a task still sleeps after run", file: file, line: line)
        assertNoKeyFrameBeforeInstall(file: file, line: line)
        XCTAssertEqual(owner.pagesWhileFlag.filter(Self.advisesAReset), [], "A28 §3.2: a page advises a reset while the flag is true",
                       file: file, line: line)
    }

    /// No frame derived from the key (the authentication block) is written before the first install frame.
    /// In a take-over (amendment 29 §5.8, rule RA-0): no install or bundling frame at all, and each of the
    /// wizard's authentication blocks follows, on its link, the serial match and a "keyed" probe, and the
    /// server's confirmation of the key's full hash.
    func assertNoKeyFrameBeforeInstall(file: StaticString = #filePath, line: UInt = #line) {
        if takeOver {
            XCTAssertFalse(ring.writes.contains { $0.first == 0x24 || $0.starts(with: [0x2f, 0x02, 0x03]) },
                           "an install or bundling frame in a take-over", file: file, line: line)
            for block in ring.authWrites where block.tag == "wizard" {
                XCTAssertTrue(block.serialMatched && block.keyedProbe && block.keyChecked,
                              "an authentication block before RA-0's three checks: \(block)", file: file, line: line)
            }
            return
        }
        // v3:1602 as amendment 28 §7.6 reads it: no frame derived from the key before the install frame or its
        // "sent" persist (which sets install_sent_before).
        guard let auth = ring.firstWrite([0x2f, 0x11, 0x2d], count: 19), ring.firstBlockSeen != true else { return }
        let install = ring.firstWrite([0x24, 0x10], count: 18)
        XCTAssertNotNil(install, "an authentication block with no install or \"sent\" persist before it", file: file, line: line)
        if let install { XCTAssertLessThan(install, auth, "an authentication block before the install", file: file, line: line) }
    }

    /// The steps the owner saw since the `from`-th page.
    func shown(from: Int = 0) -> [PairingStep] { Array(owner.shown.dropFirst(from)) }

    /// Sets the wizard as a test needs it.
    func setWizard(_ change: (inout WizardState) -> Void) {
        try! store.update { s in
            var w = s.wizard!
            change(&w)
            s.wizard = w
        }
    }

    /// Writes of the ring after the `from`-th, as hex prefixes.
    func writes(from: Int = 0) -> [[UInt8]] { Array(ring.writes.dropFirst(from)) }

    /// The install frames written so far.
    var installFrames: [[UInt8]] { ring.writes.filter { $0.count == 18 && $0.starts(with: Frames.installPrefix) } }

    /// The wizard and the ring's authentication count when the owner first sees `step` from now on.
    func firstSight(of step: PairingStep) -> Box<(wizard: WizardState?, auths: Int)?> {
        let box = Box<(wizard: WizardState?, auths: Int)?>(nil)
        let base = owner.onShow
        owner.onShow = { [unowned self] shown in
            base?(shown)
            if shown == step, box.value == nil { box.value = (self.wizard, self.ring.auths) }
        }
        return box
    }

    /// Runs until the first install frame has been written (the wizard then waits for its reply), and kills
    /// the app there.
    func killAfterTheInstallFrame(file: StaticString = #filePath, line: UInt = #line) {
        crash(when: { [unowned self] in self.ring.installs == 1 }, file: file, line: line)
        XCTAssertEqual(wizard?.installState, .sent, file: file, line: line)
    }

    /// Runs until the wizard writes its first install frame and kills the app between the "sent" persist and
    /// the frame: the frame is never written.
    func killBeforeTheInstallFrame(file: StaticString = #filePath, line: UInt = #line) {
        ring.hangBeforeWrite = { $0.count == 18 && $0.starts(with: Frames.installPrefix) }
        crash(when: { [unowned self] in self.ring.hungAtWrite }, file: file, line: line)
        ring.hangBeforeWrite = { _ in false }
        XCTAssertEqual(installFrames.count, 0, "no install frame was written", file: file, line: line)
        XCTAssertEqual(ring.installs, 0, "the ring never saw the frame", file: file, line: line)
    }
}

/// The frames the wizard writes, by name.
enum Frames {
    static let probe: [UInt8] = [0x0c, 0x00]
    static let installPrefix: [UInt8] = [0x24, 0x10]
    static let authPrefix: [UInt8] = [0x2f, 0x11, 0x2d]
    static let nonce: [UInt8] = [0x2f, 0x01, 0x2b]
    static let bundlingOn: [UInt8] = [0x2f, 0x02, 0x03, 0x01]
    static let daytimeHR: [UInt8] = [0x2f, 0x03, 0x22, 0x02, 0x01]
}

extension Array where Element == [UInt8] {
    var installs: Int { filter { $0.count == 18 && $0.starts(with: Frames.installPrefix) }.count }
    var auths: Int { filter { $0.count == 19 && $0.starts(with: Frames.authPrefix) }.count }
}

/// A value shared by the test thread's tasks (every task runs on that thread).
final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}
