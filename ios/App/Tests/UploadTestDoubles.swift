// Test doubles for the uploader: a clock, ids, a log, a model of the outbox, and sealed batches.
//
// The two record bodies cf0bb80bdd0c and 3ab8054f1002 come from a real Ring 5 bundle in the tests of open_oura
// (crates/oura-protocol/src/events.rs:1256-1257 and :1273-1274, test parses_real_ring5_ext_bundle_like_legacy),
// used here as test data under its licence:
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
import RingCore
import XCTest
@testable import OuraRing

// MARK: - Clock, ids, log

final class ManualClock: RingClock, @unchecked Sendable {
    private let lock = NSLock()
    private var now: UInt64
    init(_ now: UInt64 = 1_800_000_000_000) { self.now = now }
    func nowMs() -> UInt64 { lock.withLock { now } }
    func advance(ms: UInt64) { lock.withLock { now += ms } }
    func back(ms: UInt64) { lock.withLock { now -= ms } }
    func sleep(ms: UInt64) async {}
}

final class SequenceIDs: IDSource, @unchecked Sendable {
    private let lock = NSLock()
    private var next = 0
    private let fixed: [String]
    init(_ fixed: [String] = []) { self.fixed = fixed }
    func uuid() -> String {
        lock.withLock {
            defer { next += 1 }
            if next < fixed.count { return fixed[next] }
            return String(format: "00000000-0000-4000-8000-%012x", next + 1)
        }
    }
}

final class RecordingLog: Log, @unchecked Sendable {
    private let lock = NSLock()
    private var _lines: [String] = []
    var lines: [String] { lock.withLock { _lines } }
    var text: String { lines.joined(separator: "\n") }
    func note(_ category: String, _ message: String) { lock.withLock { _lines.append("[\(category)] \(message)") } }
}

// MARK: - The outbox (a model of WP5b's StateStore, as far as the uploader sees it)

/// Applies the table of A3 and a1 A3-1 the way StateStore does: `done` removes the entry and the file,
/// `reject` moves the file to rejected/ and counts (three in a row set the upload pause), the pause and
/// stop actions set the upload pause, the others keep the file and move `next_try_ms`.
final class FakeOutbox: UploadOutbox, @unchecked Sendable {
    struct Record: Equatable {
        let batchId: String
        let action: UploadAction
        let newCount: Int?
    }

    private let lock = NSLock()
    private var state: AppState
    private var files: [String: [UInt8]] = [:]
    private var rejectedFiles: [String: [UInt8]] = [:]
    private var _records: [Record] = []
    /// Return every entry from `uploadable`, ignoring pauses, pending registration and `next_try_ms`.
    var ignoreRules = false
    var failRead = false
    var failRecord = false

    init(rings: [String: Bool] = ["SYNTHETIC0001": false]) {
        var ringStates: [String: RingState] = [:]
        for (serial, pending) in rings { ringStates[serial] = FakeOutbox.ring(pending: pending) }
        state = AppState(v: 1, rings: ringStates, outbox: [], tzLog: [], lastTz: nil, rejectionsInARow: 0,
                         syncLatch: nil, uploadPause: nil, drainPause: nil, wizard: nil)
    }

    static func ring(pending: Bool) -> RingState {
        RingState(peripheralId: "p", hardwareId: nil, firmware: nil, bootloader: nil, api: nil, cursorMs: 0,
                  marker: nil, fetchBackMs: 0, ffAtTop: false, clockRecordKnown: false, ownClockMissed: false,
                  replaying: false, unreachableSuspected: false, lastEvidenceMs: 0, lastNewDataMs: 0, lastDrainMs: 0,
                  nextAttemptMs: 0, retryStep: 0, damagedStreak: 0, authFailStreak: 0,
                  registrationPending: pending, verificationPending: false)
    }

    func add(_ batchId: String, serial: String = "SYNTHETIC0001", body: [UInt8], nextTryMs: UInt64 = 0) {
        lock.withLock {
            state.outbox.append(OutboxEntry(batchId: batchId, serial: serial, file: batchId + ".orb", attempts: 0,
                                            nextTryMs: nextTryMs, fetchedAtMs: 0, ownClockRecords: 0, tzAtMs: []))
            files[batchId] = body
        }
    }

    func setUploadPause(_ reason: String?) {
        lock.withLock { state.uploadPause = reason.map { Pause(reason: $0, atMs: 1) } }
    }

    func removeFile(_ batchId: String) { lock.withLock { files[batchId] = nil } }

    var records: [Record] { lock.withLock { _records } }
    var current: AppState { lock.withLock { state } }
    var fileIds: Set<String> { lock.withLock { Set(files.keys) } }
    var rejectedIds: Set<String> { lock.withLock { Set(rejectedFiles.keys) } }
    func file(_ batchId: String) -> [UInt8]? { lock.withLock { files[batchId] } }

    struct Failure: Error {}

    func read() throws -> AppState {
        try lock.withLock {
            if failRead { throw Failure() }
            return state
        }
    }

    func uploadable(nowMs: UInt64) throws -> [OutboxEntry] {
        try lock.withLock {
            if failRead { throw Failure() }
            if ignoreRules { return state.outbox }
            if state.uploadPause != nil { return [] }
            return state.outbox.filter {
                $0.nextTryMs <= nowMs && state.rings[$0.serial]?.registrationPending != true
            }
        }
    }

    func batchBody(_ entry: OutboxEntry) throws -> [UInt8]? { lock.withLock { files[entry.batchId] } }

    func recordUploadResult(batchId: String, action: UploadAction, newCount: Int?, nowMs: UInt64) throws -> AppState {
        try lock.withLock {
            if failRecord { throw Failure() }
            _records.append(Record(batchId: batchId, action: action, newCount: newCount))
            guard let index = state.outbox.firstIndex(where: { $0.batchId == batchId }) else { return state }
            switch action {
            case .done:
                state.outbox.remove(at: index)
                files[batchId] = nil
                state.rejectionsInARow = 0
            case .reject(let code):
                state.outbox.remove(at: index)
                rejectedFiles[batchId] = files.removeValue(forKey: batchId)
                state.rejectionsInARow += 1
                if state.rejectionsInARow >= 3 { state.uploadPause = Pause(reason: code, atMs: nowMs) }
            case .pauseUploads(let code), .stopAuth(let code):
                state.uploadPause = Pause(reason: code, atMs: nowMs)
            case .retryAfter(let seconds):
                state.outbox[index].attempts += 1
                state.outbox[index].nextTryMs = nowMs + UInt64(seconds) * 1000
            case .backoff, .showBug:
                state.outbox[index].attempts += 1
                state.outbox[index].nextTryMs = nowMs + 60_000
            }
            return state
        }
    }
}

// MARK: - The server of a pass

/// Gives whatever server the test has set, or none, or fails; counts how often it was asked.
final class SwitchingServers: UploadServerSource, @unchecked Sendable {
    private let lock = NSLock()
    private var _current: UploadServer?
    private var _fail = false
    private var _asked = 0

    var current: UploadServer? {
        get { lock.withLock { _current } }
        set { lock.withLock { _current = newValue } }
    }

    var fail: Bool {
        get { lock.withLock { _fail } }
        set { lock.withLock { _fail = newValue } }
    }

    var asked: Int { lock.withLock { _asked } }

    struct Failure: Error {}

    func server() throws -> UploadServer? {
        try lock.withLock {
            _asked += 1
            if _fail { throw Failure() }
            return _current
        }
    }
}

func uploadServer(_ id: String, _ transport: HTTPTransport) -> UploadServer {
    UploadServer(id: id, uploader: ServerClient(address: testAddress, token: testToken, transport: transport))
}

// MARK: - Batches

/// A body sealed as WP5b seals it: a complete header (amendment 1 A2-1) and the golden vector's records.
func sealedBatch(_ batchId: String, serial: String = "SYNTHETIC0001", final: Bool = false) -> [UInt8] {
    let header = BatchHeader(
        batchId: batchId,
        ring: .init(serial: serial, hardwareId: "HW5TEST", firmware: "2.10.4", bootloader: nil, api: "1.2.3"),
        session: .init(id: "00000000-0000-4000-8000-0000000000a1", seq: 0, final: final,
                       cursorStartMs: 1_221_433_268, cursorEndMs: 1_221_487_672, capturedAtMs: 1_798_761_600_123),
        phone: .init(timeMs: 1_798_761_600_456, tz: "Europe/Lisbon", utcOffsetS: 0, app: "1.0 (1)", os: "iOS 17.5",
                     model: "iPhone15,2"),
        battery: .init(percent: 95, chargingProgress: 0, chargingRecommended: 0, atMs: 1_798_761_590_000),
        clockSet: nil, anchor: nil,
        tzLog: [TzEntry(atMs: 1_798_700_000_000, tz: "Europe/Lisbon", utcOffsetS: 0)])
    return BatchFile.encode(headerJSON: header.json(), records: goldenRecords)
}

let goldenRecords = [
    RingRecord(ringMs: 1_221_465_175, tag: 0x46, ctl: 0x11, body: hex("cf0bb80bdd0c")),
    RingRecord(ringMs: 1_221_487_672, tag: 0x47, ctl: 0xd7, body: hex("3ab8054f1002")),
]
