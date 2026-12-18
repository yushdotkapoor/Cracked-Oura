// The uploader against the table of design v3 A3 (with amendment 1 A3-1, amendment 3 C3-A3 and the
// retry-after bound of amendment 16 Z K point 3), over a scripted server and a model of the outbox.

import Foundation
import RingCore
import XCTest
@testable import OuraRing

final class UploaderTests: XCTestCase {
    private var outbox = FakeOutbox()
    private var transport = ScriptedTransport()
    private var clock = ManualClock()
    private var log = RecordingLog()
    private var uploader: Uploader!

    override func setUp() {
        reset()
    }

    private func reset() {
        outbox = FakeOutbox(rings: ["SYNTHETIC0001": false, "SYNTHETIC0002": true])
        transport = ScriptedTransport()
        clock = ManualClock()
        log = RecordingLog()
        uploader = Uploader(outbox: outbox, server: ServerClient(address: testAddress, token: testToken, transport: transport),
                            clock: clock, log: log)
    }

    // MARK: The table

    private struct Row {
        let name: String
        let answer: Result<HTTPResponse, TransportFailure>
        let action: UploadAction
        /// "deleted", "rejected" or "kept".
        let file: String
        var newCount: Int?
    }

    private var rows: [Row] {
        let id = testBatchId(1)
        return [
            Row(name: "200 stored", answer: stored(id, new: 2), action: .done, file: "deleted", newCount: 2),
            Row(name: "200 duplicate", answer: stored(id, new: 0, status: "duplicate"), action: .done, file: "deleted",
                newCount: 0),
            Row(name: "400 bad_container", answer: errorBody(400, "bad_container"), action: .reject(code: "bad_container"),
                file: "rejected"),
            Row(name: "400 bad_header", answer: errorBody(400, "bad_header"), action: .reject(code: "bad_header"),
                file: "rejected"),
            Row(name: "400 bad_record", answer: errorBody(400, "bad_record"), action: .reject(code: "bad_record"),
                file: "rejected"),
            Row(name: "409 batch_conflict", answer: errorBody(409, "batch_conflict"),
                action: .reject(code: "batch_conflict"), file: "rejected"),
            Row(name: "411 length_required", answer: errorBody(411, "length_required"),
                action: .reject(code: "length_required"), file: "rejected"),
            Row(name: "413 too_large", answer: errorBody(413, "too_large"), action: .reject(code: "too_large"),
                file: "rejected"),
            Row(name: "415 bad_media_type", answer: errorBody(415, "bad_media_type"),
                action: .reject(code: "bad_media_type"), file: "rejected"),
            Row(name: "413 from a proxy, no code", answer: plain(413, "<html>413 Request Entity Too Large</html>"),
                action: .reject(code: "413"), file: "rejected"),
            Row(name: "401 no_credentials", answer: errorBody(401, "no_credentials"),
                action: .stopAuth(code: "no_credentials"), file: "kept"),
            Row(name: "401 bad_token", answer: errorBody(401, "bad_token"), action: .stopAuth(code: "bad_token"),
                file: "kept"),
            Row(name: "403 scope", answer: errorBody(403, "scope"), action: .stopAuth(code: "scope"), file: "kept"),
            Row(name: "403 ring_not_authorised", answer: errorBody(403, "ring_not_authorised"),
                action: .pauseUploads(code: "ring_not_authorised"), file: "kept"),
            Row(name: "403 ring_not_registered", answer: errorBody(403, "ring_not_registered"),
                action: .pauseUploads(code: "ring_not_registered"), file: "kept"),
            Row(name: "403 synthetic_serial", answer: errorBody(403, "synthetic_serial"),
                action: .pauseUploads(code: "synthetic_serial"), file: "kept"),
            Row(name: "403 role_mismatch", answer: errorBody(403, "role_mismatch"),
                action: .pauseUploads(code: "role_mismatch"), file: "kept"),
            Row(name: "404 unknown_ring (endpoint 2's)", answer: errorBody(404, "unknown_ring"),
                action: .showBug(code: "unknown_ring"), file: "kept"),
            Row(name: "404 not_found", answer: errorBody(404, "not_found"), action: .showBug(code: "not_found"),
                file: "kept"),
            Row(name: "400 bad_body (endpoints 3-5)", answer: errorBody(400, "bad_body"), action: .showBug(code: "bad_body"),
                file: "kept"),
            Row(name: "409 key_exists", answer: errorBody(409, "key_exists"), action: .showBug(code: "key_exists"),
                file: "kept"),
            Row(name: "409 key_mismatch", answer: errorBody(409, "key_mismatch"), action: .showBug(code: "key_mismatch"),
                file: "kept"),
            Row(name: "409 another_ring_active", answer: errorBody(409, "another_ring_active"),
                action: .showBug(code: "another_ring_active"), file: "kept"),
            Row(name: "429 rate, Retry-After 30", answer: errorBody(429, "rate", retryAfter: "30"),
                action: .retryAfter(seconds: 30), file: "kept"),
            Row(name: "429 byte_budget, Retry-After 100000", answer: errorBody(429, "byte_budget", retryAfter: "100000"),
                action: .retryAfter(seconds: 3600), file: "kept"),
            Row(name: "429 rate, Retry-After past Int.max",
                answer: errorBody(429, "rate", retryAfter: "99999999999999999999999999"),
                action: .retryAfter(seconds: 3600), file: "kept"),
            Row(name: "429 rate, no Retry-After", answer: errorBody(429, "rate"), action: .backoff, file: "kept"),
            Row(name: "429 rate, Retry-After 0 (waits 1 s)", answer: errorBody(429, "rate", retryAfter: "0"),
                action: .retryAfter(seconds: 1), file: "kept"),
            Row(name: "503 busy, Retry-After 1", answer: errorBody(503, "busy", retryAfter: "1"),
                action: .retryAfter(seconds: 1), file: "kept"),
            Row(name: "503 busy, Retry-After 3600", answer: errorBody(503, "busy", retryAfter: "3600"),
                action: .retryAfter(seconds: 3600), file: "kept"),
            Row(name: "503 busy, Retry-After 3601", answer: errorBody(503, "busy", retryAfter: "3601"),
                action: .retryAfter(seconds: 3600), file: "kept"),
            Row(name: "429 rate, Retry-After as a date",
                answer: errorBody(429, "rate", retryAfter: "Wed, 21 Oct 2026 07:28:00 GMT"), action: .backoff, file: "kept"),
            Row(name: "503 busy, Retry-After 30", answer: errorBody(503, "busy", retryAfter: "30"),
                action: .retryAfter(seconds: 30), file: "kept"),
            Row(name: "503 role_not_set", answer: errorBody(503, "role_not_set"), action: .backoff, file: "kept"),
            Row(name: "507 disk_low", answer: errorBody(507, "disk_low"), action: .backoff, file: "kept"),
            Row(name: "500", answer: plain(500, "Internal Server Error"), action: .backoff, file: "kept"),
            Row(name: "502 from nginx", answer: plain(502, "<html>Bad Gateway</html>"), action: .backoff, file: "kept"),
            Row(name: "504", answer: plain(504), action: .backoff, file: "kept"),
            Row(name: "network error", answer: .failure(.network), action: .backoff, file: "kept"),
            Row(name: "timeout", answer: .failure(.timeout), action: .backoff, file: "kept"),
            Row(name: "TLS failure", answer: .failure(.tls), action: .backoff, file: "kept"),
            Row(name: "TLS failure with its numbers",
                answer: .failure(.from(NSError(domain: NSURLErrorDomain, code: -1200, userInfo: ["_kCFStreamErrorCodeKey": -9802]))),
                action: .backoff, file: "kept"),
            Row(name: "closed without a response (444)", answer: .failure(.closedWithoutResponse), action: .backoff,
                file: "kept"),
            // Answers the table does not name: the file is never deleted or moved.
            Row(name: "200 that is not JSON", answer: plain(200, "<html>ok</html>"), action: .showBug(code: "200"),
                file: "kept"),
            Row(name: "200 for another batch", answer: stored(testBatchId(99)), action: .showBug(code: "200"), file: "kept"),
            Row(name: "200 with a negative new", answer: stored(id, new: -1), action: .showBug(code: "200"), file: "kept"),
            Row(name: "200 with an unknown status", answer: stored(id, status: "queued"), action: .showBug(code: "200"),
                file: "kept"),
            Row(name: "200 without server_time_ms",
                answer: json(200, "{\"status\": \"stored\", \"batch_id\": \"\(id)\", \"received\": 2, \"new\": 2}"),
                action: .showBug(code: "200"), file: "kept"),
            Row(name: "302 redirect", answer: plain(302, "", headers: ["Location": "https://elsewhere.test/"]),
                action: .showBug(code: "302"), file: "kept"),
            Row(name: "418", answer: plain(418), action: .showBug(code: "418"), file: "kept"),
            Row(name: "400 from nginx without a client certificate",
                answer: plain(400, "<html>No required SSL certificate was sent</html>"), action: .showBug(code: "400"),
                file: "kept"),
            Row(name: "400 with a code that is not a machine code", answer: errorBody(400, "Bad Container"),
                action: .showBug(code: "400"), file: "kept"),
            Row(name: "401 from a proxy, no code", answer: plain(401), action: .stopAuth(code: "401"), file: "kept"),
        ]
    }

    func testEveryRowOfTheTable() async {
        let id = testBatchId(1)
        for row in rows {
            reset()
            let body = sealedBatch(id)
            outbox.add(id, body: body)
            transport.then(row.answer)
            let report = await uploader.uploadPass()
            XCTAssertEqual(transport.requests.count, 1, row.name)
            XCTAssertEqual(outbox.records, [FakeOutbox.Record(batchId: id, action: row.action, newCount: row.newCount)],
                           row.name)
            switch row.file {
            case "deleted":
                XCTAssertFalse(outbox.fileIds.contains(id), row.name)
                XCTAssertEqual(report.done, 1, row.name)
                XCTAssertEqual(report.end, .finished, row.name)
            case "rejected":
                XCTAssertFalse(outbox.fileIds.contains(id), row.name)
                XCTAssertTrue(outbox.rejectedIds.contains(id), row.name)
                XCTAssertEqual(report.end, .finished, row.name)
            default:
                XCTAssertEqual(outbox.file(id), body, "\(row.name): the file stays, byte for byte")
                XCTAssertTrue(outbox.rejectedIds.isEmpty, row.name)
                XCTAssertEqual(report.end, .stopped(row.action), row.name)
            }
        }
    }

    /// The only actions that delete or move a file are `done` (a recognised 200 for this batch) and
    /// `reject` (the rows of A3 that say "move to rejected"); every other answer keeps it.
    func testOnlyRecognisedAnswersDeleteOrMove() {
        for row in rows {
            switch row.action {
            case .done: XCTAssertEqual(row.file, "deleted", row.name)
            case .reject: XCTAssertEqual(row.file, "rejected", row.name)
            default: XCTAssertEqual(row.file, "kept", row.name)
            }
        }
    }

    // MARK: Retry-After (amendment 16 Z K point 3)

    func testRetryAfterIsPassedThroughAndTheWaitIsClamped() {
        XCTAssertEqual(RetryAfter.clamp(0), 1)
        XCTAssertEqual(RetryAfter.clamp(30), 30)
        XCTAssertEqual(RetryAfter.clamp(100_000), 3_600)
        XCTAssertEqual(RetryAfter.clamp(1), 1)
        XCTAssertEqual(RetryAfter.clamp(3_600), 3_600)
        XCTAssertEqual(RetryAfter.clamp(3_601), 3_600)
        XCTAssertEqual(RetryAfter.clamp(Int.max), 3_600)
        XCTAssertEqual(RetryAfter.clamp(-1), 1)
        XCTAssertEqual(RetryAfter.clamp(Int.min), 1)
        XCTAssertEqual(RetryAfter.clamped(.retryAfter(seconds: 0)), .retryAfter(seconds: 1))
        XCTAssertEqual(RetryAfter.clamped(.retryAfter(seconds: Int.max)), .retryAfter(seconds: 3_600))
        XCTAssertEqual(RetryAfter.clamped(.backoff), .backoff)
        XCTAssertEqual(RetryAfter.clamped(.reject(code: "x")), .reject(code: "x"))
        // uploadAction itself passes a positive value through unchanged.
        XCTAssertEqual(uploadAction(status: 429, code: "rate", retryAfter: 100_000), .retryAfter(seconds: 100_000))
        // The uploader clamps before and after it: 0 waits 1 s and is never a back-off.
        XCTAssertEqual(RetryAfter.action(status: 429, code: "rate", retryAfter: 0), .retryAfter(seconds: 1))
        XCTAssertEqual(RetryAfter.action(status: 503, code: "busy", retryAfter: 0), .retryAfter(seconds: 1))
        XCTAssertEqual(RetryAfter.action(status: 429, code: "rate", retryAfter: Int.max), .retryAfter(seconds: 3_600))
        XCTAssertEqual(RetryAfter.action(status: 429, code: "rate", retryAfter: nil), .backoff)
        XCTAssertEqual(RetryAfter.action(status: 400, code: "bad_record", retryAfter: 0), .reject(code: "bad_record"))
    }

    func testRetryAfterHeaderParsing() {
        XCTAssertEqual(RetryAfter.parse("30"), 30)
        XCTAssertEqual(RetryAfter.parse(" 30\t"), 30)
        XCTAssertEqual(RetryAfter.parse("0"), 0)
        XCTAssertEqual(RetryAfter.parse("100000"), 100_000)
        XCTAssertEqual(RetryAfter.parse("9223372036854775807"), Int.max)
        XCTAssertEqual(RetryAfter.parse("9223372036854775808"), Int.max)
        XCTAssertEqual(RetryAfter.parse(String(repeating: "9", count: 5_000)), Int.max)
        for bad in [nil, "", " ", "-5", "+5", "3.5", "1e3", "abc", "30s", "Wed, 21 Oct 2026 07:28:00 GMT", "٣٠"] {
            XCTAssertNil(RetryAfter.parse(bad), String(describing: bad))
        }
    }

    func testTheRecordedWaitIsTheClampedOne() async {
        let id = testBatchId(1)
        outbox.add(id, body: sealedBatch(id))
        transport.then(errorBody(429, "byte_budget", retryAfter: "100000"))
        let report = await uploader.uploadPass()
        XCTAssertEqual(report.retryAtMs, clock.nowMs() + 3_600_000)
        XCTAssertEqual(outbox.current.outbox.first?.nextTryMs, clock.nowMs() + 3_600_000)
    }

    /// A Retry-After applies to the server, not one entry: no other batch goes to it before it has passed.
    func testARetryAfterHoldsTheWholeServer() async {
        outbox.add(testBatchId(1), body: sealedBatch(testBatchId(1)))
        transport.then(errorBody(429, "byte_budget", retryAfter: "100000"))
        let until = clock.nowMs() + 3_600_000
        let first = await uploader.uploadPass()
        XCTAssertEqual(first.end, .stopped(.retryAfter(seconds: 3_600)))
        XCTAssertEqual(uploader.heldUntilMs, until, "the clamped wait, not 100000 s")

        // A batch sealed later is uploadable by its own next_try_ms, but the server is held.
        outbox.add(testBatchId(2), body: sealedBatch(testBatchId(2)))
        clock.advance(ms: 60_000)
        let held = await uploader.uploadPass()
        XCTAssertEqual(held, UploadPassReport(sent: 0, done: 0, end: .held(untilMs: until), retryAtMs: nil))
        clock.advance(ms: 3_600_000 - 60_000 - 1)
        let stillHeld = await uploader.uploadPass()
        XCTAssertEqual(stillHeld.end, .held(untilMs: until))
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(outbox.records.count, 1, "a held pass records nothing")
        XCTAssertEqual(uploader.lastStop, ServerAnswer(status: 429, code: "byte_budget"), "still shown while held")

        clock.advance(ms: 1)
        XCTAssertNil(uploader.heldUntilMs)
        transport.then(stored(testBatchId(1)))
        transport.then(stored(testBatchId(2)))
        let after = await uploader.uploadPass()
        XCTAssertEqual(after.done, 2)
        XCTAssertEqual(after.end, .finished)
    }

    /// A hold more than the longest Retry-After ahead (the clock moved back a day after the 429) has
    /// expired, as m-D8 treats `next_attempt_ms`; it does not hold the server for a day and an hour.
    func testAHoldTheClockMovedFarAheadHasExpired() async {
        outbox.add(testBatchId(1), body: sealedBatch(testBatchId(1)))
        transport.then(errorBody(429, "rate", retryAfter: "3600"))
        let first = await uploader.uploadPass()
        XCTAssertEqual(first.end, .stopped(.retryAfter(seconds: 3_600)))
        XCTAssertNotNil(uploader.heldUntilMs)

        // Batch 1's own next_try_ms is the outbox's to judge (OutboxStoreTests); batch 2 shows the server.
        clock.back(ms: 24 * 3_600_000)
        XCTAssertNil(uploader.heldUntilMs)
        outbox.add(testBatchId(2), body: sealedBatch(testBatchId(2)))
        transport.then(stored(testBatchId(2)))
        let after = await uploader.uploadPass()
        XCTAssertEqual(after.done, 1)
        XCTAssertEqual(after.end, .finished)
    }

    func testOnlyARetryAfterHoldsTheServer() async {
        for (n, answer) in [(1, errorBody(429, "rate")), (2, errorBody(503, "busy")), (3, errorBody(507, "disk_low")),
                            (4, errorBody(429, "rate", retryAfter: "Wed, 21 Oct 2026 07:28:00 GMT")),
                            (5, Result<HTTPResponse, TransportFailure>.failure(.timeout))] {
            reset()
            outbox.add(testBatchId(1), body: sealedBatch(testBatchId(1)))
            outbox.add(testBatchId(2), body: sealedBatch(testBatchId(2)))
            transport.then(answer)
            let first = await uploader.uploadPass()
            XCTAssertEqual(first.end, .stopped(.backoff), "\(n)")
            XCTAssertNil(uploader.heldUntilMs, "\(n)")
            transport.then(stored(testBatchId(2)))
            let second = await uploader.uploadPass()
            XCTAssertEqual(second.done, 1, "\(n): a back-off waits for that entry only")
        }
    }

    // MARK: The answer that stopped a pass

    /// 507 `disk_low` comes back with its code, so the screen can say the server's disk is low.
    func testDiskLowComesBackWithItsCode() async {
        outbox.add(testBatchId(1), body: sealedBatch(testBatchId(1)))
        transport.then(errorBody(507, "disk_low"))
        let report = await uploader.uploadPass()
        XCTAssertEqual(report.end, .stopped(.backoff))
        XCTAssertEqual(report.stopAnswer, ServerAnswer(status: 507, code: "disk_low"))
        XCTAssertEqual(uploader.lastStop, ServerAnswer(status: 507, code: "disk_low"))

        // A pass that sends nothing leaves it (here: the only uploadable entry has no file); a pass that
        // ends without such an answer clears it.
        outbox.add(testBatchId(2), body: sealedBatch(testBatchId(2)))
        outbox.removeFile(testBatchId(2))
        let early = await uploader.uploadPass()
        XCTAssertEqual(early.sent, 0)
        XCTAssertEqual(early.end, .finished)
        XCTAssertEqual(uploader.lastStop?.code, "disk_low")
        clock.advance(ms: 60_000)
        transport.then(stored(testBatchId(1)))
        let later = await uploader.uploadPass()
        XCTAssertEqual(later.end, .finished)
        XCTAssertNil(later.stopAnswer)
        XCTAssertNil(uploader.lastStop)
    }

    func testEveryAnswerThatStopsAPassIsKept() async {
        for row in rows where row.file == "kept" {
            reset()
            outbox.add(testBatchId(1), body: sealedBatch(testBatchId(1)))
            transport.then(row.answer)
            let report = await uploader.uploadPass()
            XCTAssertEqual(uploader.lastStop, report.stopAnswer, row.name)
            switch row.answer {
            case .success(let response):
                XCTAssertEqual(report.stopAnswer?.status, response.status, row.name)
                let codes: [String: String?] = ["503 role_not_set": "role_not_set", "429 rate, no Retry-After": "rate",
                             "401 bad_token": "bad_token", "403 ring_not_registered": "ring_not_registered",
                             "500": nil, "502 from nginx": nil]
                if let code = codes[row.name] { XCTAssertEqual(report.stopAnswer?.code, code, row.name) }
            case .failure:
                XCTAssertNil(report.stopAnswer, "\(row.name): no answer, nothing to show but the failure")
            }
        }
    }

    // MARK: The server of a pass

    func testTheServerIsAskedForAtTheStartOfEveryPass() async {
        let servers = SwitchingServers()
        uploader = Uploader(outbox: outbox, servers: servers, clock: clock, log: log)
        let empty = await uploader.uploadPass()
        XCTAssertEqual(empty.end, .finished)
        XCTAssertEqual(servers.asked, 0, "nothing to send, nothing to ask")

        outbox.add(testBatchId(1), body: sealedBatch(testBatchId(1)))
        let none = await uploader.uploadPass()
        XCTAssertEqual(none.end, .noServer)
        servers.fail = true
        let unreadable = await uploader.uploadPass()
        XCTAssertEqual(unreadable.end, .noServer)
        XCTAssertTrue(outbox.records.isEmpty)
        servers.fail = false

        let a = ScriptedTransport(), b = ScriptedTransport()
        servers.current = uploadServer("a", a)
        a.then(errorBody(503, "busy", retryAfter: "30"))
        let first = await uploader.uploadPass()
        XCTAssertEqual(first.end, .stopped(.retryAfter(seconds: 30)))

        // Another server (a new bundle was imported): the hold was the old server's.
        servers.current = uploadServer("b", b)
        outbox.add(testBatchId(2), body: sealedBatch(testBatchId(2)))
        b.then(stored(testBatchId(2)))
        let second = await uploader.uploadPass()
        XCTAssertEqual(second.done, 1)
        XCTAssertEqual(b.requests.map(\.body), [sealedBatch(testBatchId(2))])

        // Back to the first server within its 30 s: held.
        servers.current = uploadServer("a", a)
        outbox.add(testBatchId(3), body: sealedBatch(testBatchId(3)))
        let back = await uploader.uploadPass()
        XCTAssertEqual(back.end, .held(untilMs: clock.nowMs() + 30_000))
        XCTAssertEqual(a.requests.count, 1)
        XCTAssertEqual(servers.asked, 5)
    }

    /// Each server keeps its own Retry-After: a hold on one does not end when another is held.
    func testEachServerKeepsItsOwnHold() async {
        let servers = SwitchingServers()
        uploader = Uploader(outbox: outbox, servers: servers, clock: clock, log: log)
        let a = ScriptedTransport(), b = ScriptedTransport()
        let start = clock.nowMs()
        outbox.add(testBatchId(1), body: sealedBatch(testBatchId(1)))
        servers.current = uploadServer("a", a)
        a.then(errorBody(503, "busy", retryAfter: "300"))
        _ = await uploader.uploadPass()

        outbox.add(testBatchId(2), body: sealedBatch(testBatchId(2)))
        servers.current = uploadServer("b", b)
        b.then(errorBody(503, "busy", retryAfter: "60"))
        _ = await uploader.uploadPass()

        outbox.add(testBatchId(3), body: sealedBatch(testBatchId(3)))
        servers.current = uploadServer("a", a)
        let backToA = await uploader.uploadPass()
        XCTAssertEqual(backToA.end, .held(untilMs: start + 300_000), "a's hold outlives b's")
        clock.advance(ms: 120_000)
        servers.current = uploadServer("b", b)
        b.then(stored(testBatchId(2)))
        b.then(stored(testBatchId(3)))
        let bAgain = await uploader.uploadPass()
        XCTAssertEqual(bAgain.done, 2, "b's own hold is over")
        XCTAssertEqual(bAgain.end, .finished)
        servers.current = uploadServer("a", a)
        outbox.add(testBatchId(4), body: sealedBatch(testBatchId(4)))
        let aStill = await uploader.uploadPass()
        XCTAssertEqual(aStill.end, .held(untilMs: start + 300_000))
        XCTAssertEqual(a.requests.count, 1)
    }

    /// The real source names each server by its address: a hold on the old server does not hold the
    /// server of a newly imported bundle.
    func testANewBundlesServerIsNotHeldByTheOldOne() async throws {
        let backend = InMemoryKeychain()
        let credentials = CredentialStore(keychain: KeychainStore(backend: backend), accounts: backend,
                                          identities: FakeIdentityKeychain(), ids: SequenceIDs(), digest: CryptoKitDigest())
        uploader = Uploader(outbox: outbox,
                            servers: CurrentCredentialsServer(credentials: credentials, connections: FakeConnections(transport)),
                            clock: clock, log: log)
        func put(_ baseURL: String, seed: UInt8) throws {
            var parts = BundleParts()
            parts.baseURL = baseURL
            let generation = try credentials.install(
                try PairingBundleParser.parse(parts.bytes),
                identity: FakeIdentity(certificateDER: madeUpCertificate(notAfter: "300101000000Z", seed: seed)),
                certificateNotAfterMs: nil)
            XCTAssertEqual(try credentials.confirmCandidate(generation: generation), .complete)
        }
        try put("https://one.example.test:27443", seed: 1)
        outbox.add(testBatchId(1), body: sealedBatch(testBatchId(1)))
        transport.then(errorBody(503, "busy", retryAfter: "600"))
        let held = await uploader.uploadPass()
        XCTAssertEqual(held.end, .stopped(.retryAfter(seconds: 600)))

        outbox.add(testBatchId(2), body: sealedBatch(testBatchId(2)))
        let stillHeld = await uploader.uploadPass()
        XCTAssertEqual(stillHeld.end, .held(untilMs: clock.nowMs() + 600_000))

        try put("https://two.example.test:27443", seed: 2)
        transport.then(stored(testBatchId(2)))
        let moved = await uploader.uploadPass()
        XCTAssertEqual(moved.done, 1)
        XCTAssertEqual(transport.requests.last?.url.host, "two.example.test")
    }

    func testANewServerStartsTheCertificateCountAfresh() async {
        let servers = SwitchingServers()
        uploader = Uploader(outbox: outbox, servers: servers, clock: clock, log: log)
        outbox.add(testBatchId(1), body: sealedBatch(testBatchId(1)))
        let old = ScriptedTransport(), new = ScriptedTransport()
        servers.current = uploadServer("old", old)
        for _ in 1 ... Uploader.certificateProblemAfter {
            old.then(.failure(.tls))
            _ = await uploader.uploadPass()
            clock.advance(ms: 60_000)
        }
        XCTAssertTrue(uploader.certificateProblem)
        servers.current = uploadServer("new", new)
        new.then(.failure(.tls))
        _ = await uploader.uploadPass()
        XCTAssertEqual(uploader.certificateFailuresInARow, 1)
        XCTAssertFalse(uploader.certificateProblem)
    }

    /// The real source: the credentials in force, read from the Keychain at the start of every pass.
    func testTheCredentialsInForceAreReadEveryPass() async throws {
        let backend = InMemoryKeychain()
        let credentials = CredentialStore(keychain: KeychainStore(backend: backend), accounts: backend,
                                          identities: FakeIdentityKeychain(), ids: SequenceIDs(), digest: CryptoKitDigest())
        let connections = FakeConnections(transport)
        uploader = Uploader(outbox: outbox, servers: CurrentCredentialsServer(credentials: credentials, connections: connections),
                            clock: clock, log: log)
        outbox.add(testBatchId(1), body: sealedBatch(testBatchId(1)))

        let before = await uploader.uploadPass()
        XCTAssertEqual(before.end, .noServer)
        XCTAssertTrue(connections.made.isEmpty)

        func put(_ baseURL: String, seed: UInt8) throws {
            var parts = BundleParts()
            parts.baseURL = baseURL
            let generation = try credentials.install(
                try PairingBundleParser.parse(parts.bytes),
                identity: FakeIdentity(certificateDER: madeUpCertificate(notAfter: "300101000000Z", seed: seed)),
                certificateNotAfterMs: nil)
            XCTAssertEqual(try credentials.confirmCandidate(generation: generation), .complete)
        }
        try put("https://one.example.test:27443", seed: 1)
        transport.then(stored(testBatchId(1)))
        _ = await uploader.uploadPass()
        try put("https://two.example.test:27443", seed: 2)
        outbox.add(testBatchId(2), body: sealedBatch(testBatchId(2)))
        transport.then(stored(testBatchId(2)))
        _ = await uploader.uploadPass()

        XCTAssertEqual(connections.made.map(\.address.displayHost), ["one.example.test:27443", "two.example.test:27443"])
        XCTAssertEqual(transport.requests.map { $0.url.host ?? "" }, ["one.example.test", "two.example.test"])
        XCTAssertEqual(outbox.records.map(\.action), [.done, .done])
    }

    func testCredentialsWithoutATransportSendNothing() async throws {
        let backend = InMemoryKeychain()
        let credentials = CredentialStore(keychain: KeychainStore(backend: backend), accounts: backend,
                                          identities: FakeIdentityKeychain(), ids: SequenceIDs(), digest: CryptoKitDigest())
        let generation = try credentials.install(
            try PairingBundleParser.parse(BundleParts().bytes),
            identity: FakeIdentity(certificateDER: madeUpCertificate(notAfter: "300101000000Z", seed: 1)),
            certificateNotAfterMs: nil)
        XCTAssertEqual(try credentials.confirmCandidate(generation: generation), .complete)
        uploader = Uploader(outbox: outbox,
                            servers: CurrentCredentialsServer(credentials: credentials, connections: FakeConnections(nil)),
                            clock: clock, log: log)
        outbox.add(testBatchId(1), body: sealedBatch(testBatchId(1)))
        let report = await uploader.uploadPass()
        XCTAssertEqual(report.end, .noServer)
        XCTAssertTrue(outbox.records.isEmpty)
    }

    // MARK: Idempotency

    /// The server stores the batch but the answer is lost: the file stays, and the next attempt sends the
    /// same bytes with the same batch id; the server's "duplicate" 200 then removes it.
    func testReuploadAfterALostResponseIsByteIdentical() async {
        let id = testBatchId(7)
        let body = sealedBatch(id)
        outbox.add(id, body: body)
        transport.then(.failure(.closedWithoutResponse))
        let first = await uploader.uploadPass()
        XCTAssertEqual(first.end, .stopped(.backoff))
        XCTAssertEqual(outbox.file(id), body)

        // Not before its next try.
        let early = await uploader.uploadPass()
        XCTAssertEqual(early.sent, 0)
        clock.advance(ms: 60_000)
        transport.then(stored(id, new: 0, status: "duplicate"))
        let second = await uploader.uploadPass()
        XCTAssertEqual(second.done, 1)
        XCTAssertEqual(transport.requests.count, 2)
        XCTAssertEqual(transport.requests[0].body, body)
        XCTAssertEqual(transport.requests[1].body, body)
        XCTAssertEqual(transport.requests[0].headers, transport.requests[1].headers)
        XCTAssertFalse(outbox.fileIds.contains(id))
        XCTAssertEqual(outbox.records.map(\.action), [.backoff, .done])
        XCTAssertEqual(outbox.records.last?.newCount, 0)
    }

    // MARK: What is sent, and what is not

    func testTheRequestOfEndpointOne() async throws {
        let id = testBatchId(3)
        let body = sealedBatch(id)
        outbox.add(id, body: body)
        transport.then(stored(id))
        _ = await uploader.uploadPass()
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.url.absoluteString, "https://ring.example.test:27443/api/ring/v1/batches")
        XCTAssertEqual(request.headers, [
            "Authorization": "Bearer " + testTokenText,
            "Content-Type": "application/vnd.cracked-oura.ring-batch",
            "Content-Length": String(body.count),
            "Accept": "application/json",
        ])
        XCTAssertEqual(request.body, body)
        XCTAssertNil(request.url.query)
        XCTAssertFalse(request.url.absoluteString.contains(testTokenText))
    }

    func testNoRequestForARingWithRegistrationPending() async {
        outbox.add(testBatchId(1), serial: "SYNTHETIC0002", body: sealedBatch(testBatchId(1), serial: "SYNTHETIC0002"))
        let report = await uploader.uploadPass()
        XCTAssertEqual(report.sent, 0)
        // Even when the outbox's own rule were broken, the uploader sends nothing for that ring.
        outbox.ignoreRules = true
        let again = await uploader.uploadPass()
        XCTAssertEqual(again.sent, 0)
        XCTAssertTrue(transport.requests.isEmpty)
        XCTAssertTrue(outbox.records.isEmpty)
        XCTAssertEqual(outbox.fileIds, [testBatchId(1)])
    }

    func testARegisteredRingIsSentWhileAnotherIsPending() async {
        outbox.add(testBatchId(1), serial: "SYNTHETIC0002", body: sealedBatch(testBatchId(1), serial: "SYNTHETIC0002"))
        outbox.add(testBatchId(2), body: sealedBatch(testBatchId(2)))
        outbox.ignoreRules = true
        transport.then(stored(testBatchId(2)))
        let report = await uploader.uploadPass()
        XCTAssertEqual(report.done, 1)
        XCTAssertEqual(transport.requests.map(\.body), [sealedBatch(testBatchId(2))])
        XCTAssertEqual(outbox.fileIds, [testBatchId(1)])
    }

    func testNoRequestWhileTheUploadPauseIsSet() async {
        outbox.add(testBatchId(1), body: sealedBatch(testBatchId(1)))
        outbox.setUploadPause("bad_token")
        outbox.ignoreRules = true
        let report = await uploader.uploadPass()
        XCTAssertEqual(report.end, .paused)
        XCTAssertTrue(transport.requests.isEmpty)
        XCTAssertTrue(outbox.records.isEmpty)
    }

    func testOnlyWhatUploadableReturnsIsSent() async {
        outbox.add(testBatchId(1), body: sealedBatch(testBatchId(1)), nextTryMs: clock.nowMs() + 1)
        outbox.add(testBatchId(2), body: sealedBatch(testBatchId(2)))
        transport.then(stored(testBatchId(2)))
        _ = await uploader.uploadPass()
        XCTAssertEqual(transport.requests.map(\.body), [sealedBatch(testBatchId(2))])
    }

    // MARK: The pass

    func testAPassContinuesAfterDoneAndRejectAndStopsOnAnythingElse() async {
        for n in 1 ... 4 { outbox.add(testBatchId(n), body: sealedBatch(testBatchId(n))) }
        transport.then(stored(testBatchId(1)))
        transport.then(errorBody(400, "bad_record"))
        transport.then(errorBody(503, "busy", retryAfter: "30"))
        let report = await uploader.uploadPass()
        XCTAssertEqual(report.sent, 3)
        XCTAssertEqual(report.done, 1)
        XCTAssertEqual(report.end, .stopped(.retryAfter(seconds: 30)))
        XCTAssertEqual(report.retryAtMs, clock.nowMs() + 30_000)
        XCTAssertEqual(outbox.records.map(\.batchId), [testBatchId(1), testBatchId(2), testBatchId(3)])
        XCTAssertEqual(outbox.fileIds, [testBatchId(3), testBatchId(4)])
        XCTAssertEqual(outbox.rejectedIds, [testBatchId(2)])
    }

    func testThreeRejectionsSetThePauseAndEndThePass() async {
        for n in 1 ... 5 { outbox.add(testBatchId(n), body: sealedBatch(testBatchId(n))) }
        for _ in 1 ... 3 { transport.then(errorBody(400, "bad_header")) }
        let report = await uploader.uploadPass()
        XCTAssertEqual(report.sent, 3)
        XCTAssertEqual(report.end, .paused)
        XCTAssertEqual(outbox.current.uploadPause?.reason, "bad_header")
        XCTAssertEqual(outbox.fileIds, [testBatchId(4), testBatchId(5)])
    }

    func testAMissingFileIsNeitherSentNorRecorded() async {
        outbox.add(testBatchId(1), body: sealedBatch(testBatchId(1)))
        outbox.removeFile(testBatchId(1))
        outbox.add(testBatchId(2), body: sealedBatch(testBatchId(2)))
        transport.then(stored(testBatchId(2)))
        let report = await uploader.uploadPass()
        XCTAssertEqual(report.sent, 1)
        XCTAssertEqual(outbox.records.map(\.batchId), [testBatchId(2)])
        XCTAssertEqual(outbox.current.outbox.map(\.batchId), [testBatchId(1)], "the launch rule deals with it")
    }

    func testARequestTheAppCancelledIsNotRecorded() async {
        outbox.add(testBatchId(1), body: sealedBatch(testBatchId(1)))
        transport.then(.failure(.cancelled))
        let report = await uploader.uploadPass()
        XCTAssertEqual(report.end, .cancelled)
        XCTAssertTrue(outbox.records.isEmpty)
        XCTAssertEqual(outbox.current.outbox.first?.nextTryMs, 0)
    }

    func testStateErrorsSendNothingMore() async {
        outbox.add(testBatchId(1), body: sealedBatch(testBatchId(1)))
        outbox.add(testBatchId(2), body: sealedBatch(testBatchId(2)))
        outbox.failRead = true
        let unread = await uploader.uploadPass()
        XCTAssertEqual(unread.end, .stateError)
        XCTAssertTrue(transport.requests.isEmpty)
        outbox.failRead = false
        outbox.failRecord = true
        transport.then(stored(testBatchId(1)))
        let unwritten = await uploader.uploadPass()
        XCTAssertEqual(unwritten.end, .stateError)
        XCTAssertEqual(transport.requests.count, 1, "the second batch is not sent")
        XCTAssertEqual(outbox.fileIds, [testBatchId(1), testBatchId(2)])
    }

    // MARK: Certificate problem

    func testCertificateProblemAfterFiveTLSFailuresInARow() async {
        let id = testBatchId(1)
        outbox.add(id, body: sealedBatch(id))
        // With the numbers a real error has, which change no decision (amendment 31 §7).
        let failures: [TransportFailure] = [.refusedByThisApp, .closedWithoutResponse, .network,
                                            .from(NSError(domain: NSURLErrorDomain, code: -1200, userInfo: ["_kCFStreamErrorCodeKey": -9802])),
                                            .from(NSError(domain: NSURLErrorDomain, code: -1001)), .tls]
        for (index, failure) in failures.enumerated() {
            transport.then(.failure(failure))
            _ = await uploader.uploadPass()
            clock.advance(ms: 60_000)
            XCTAssertFalse(uploader.certificateProblem, "after \(index + 1)")
        }
        XCTAssertEqual(uploader.certificateFailuresInARow, 4, "network errors and timeouts neither count nor reset")
        transport.then(.failure(.closedWithoutResponse))
        _ = await uploader.uploadPass()
        XCTAssertTrue(uploader.certificateProblem)
        clock.advance(ms: 60_000)
        transport.then(plain(500))
        _ = await uploader.uploadPass()
        XCTAssertFalse(uploader.certificateProblem, "any HTTP response clears it")
        XCTAssertEqual(uploader.certificateFailuresInARow, 0)
    }

    // MARK: One pass at a time

    func testPassesNeverOverlapAndASealDuringAPassRunsOneMore() async {
        outbox.add(testBatchId(1), body: sealedBatch(testBatchId(1)))
        transport.hold()
        transport.then(stored(testBatchId(1)))
        let first = uploader.kick()
        let transport = self.transport
        await waitUntil("the first request") { transport.waiting == 1 }
        // Two batches sealed while the request waits: one more pass, not two.
        outbox.add(testBatchId(2), body: sealedBatch(testBatchId(2)))
        let second = uploader.kick()
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(uploader.kick(), second, "joins the pass that is waiting, and returns it (app-sync-4)")
        outbox.add(testBatchId(3), body: sealedBatch(testBatchId(3)))
        transport.then(stored(testBatchId(2)))
        transport.then(stored(testBatchId(3)))
        transport.release()
        await first.value
        await second.value
        XCTAssertEqual(transport.maxInFlight, 1)
        XCTAssertEqual(transport.requests.count, 3)
        XCTAssertTrue(outbox.fileIds.isEmpty)
        XCTAssertEqual(outbox.records.map(\.action), [.done, .done, .done])
    }

    func testSealedStartsAPass() async {
        outbox.add(testBatchId(1), body: sealedBatch(testBatchId(1)))
        transport.then(stored(testBatchId(1)))
        uploader.sealed(batchId: testBatchId(1))
        let outbox = self.outbox
        await waitUntil("the upload") { outbox.fileIds.isEmpty }
    }

    // MARK: Logging

    func testTheLogHoldsNoTokenBodyIdOrSerial() async {
        let ids = (1 ... 4).map(testBatchId)
        for id in ids { outbox.add(id, body: sealedBatch(id)) }
        transport.then(stored(ids[0]))
        transport.then(errorBody(400, "bad_record"))
        transport.then(plain(200, "<html>" + testTokenText + "</html>"))
        _ = await uploader.uploadPass()
        clock.advance(ms: 60_000)
        transport.then(.failure(.tls))
        _ = await uploader.uploadPass()
        let text = log.text
        XCTAssertFalse(text.isEmpty)
        for secret in [testTokenText, "cor1_", "SYNTHETIC0001", hexString(sealedBatch(ids[0])).prefix(40).description]
            + ids {
            XCTAssertFalse(text.contains(secret), "the log holds \(secret.prefix(8))...")
        }
        XCTAssertTrue(text.contains("200 stored new 2"))
        XCTAssertTrue(text.contains("400 bad_record"))
        XCTAssertTrue(text.contains("no answer (tls)"))
        XCTAssertTrue(log.lines.allSatisfy { $0.hasPrefix("[upload] ") })
    }

    func testTheTokenNeverPrints() {
        XCTAssertEqual(String(describing: testToken), "DeviceToken(<redacted>)")
        XCTAssertEqual(String(reflecting: testToken), "DeviceToken(<redacted>)")
        var dumped = ""
        dump(testToken, to: &dumped)
        XCTAssertFalse(dumped.contains(testTokenText))
        let request = HTTPRequest(method: "POST", url: URL(string: "https://h.test/x")!,
                                  headers: ["Authorization": "Bearer " + testTokenText], body: [1, 2], timeoutSeconds: 1)
        XCTAssertEqual(String(describing: request), "POST /x (2 bytes)")
    }

    /// `dump`, `String(reflecting:)` and a Mirror show neither the Authorization header nor the body
    /// (endpoint 3's body is the ring key).
    func testARequestNeverShowsItsTokenOrBody() async throws {
        let keyHex = String(repeating: "5a", count: 16)
        let client = ServerClient(address: testAddress, token: testToken, transport: transport)
        transport.then(plain(204))
        try await client.escrowKey(serial: "SYNTHETIC0001", keyHex: keyHex)
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertTrue(bytesContain(request.body ?? [], Array(keyHex.utf8)), "the key is in the body")

        var dumped = ""
        dump(request, to: &dumped)
        var dumpedClient = ""
        dump(client, to: &dumpedClient)
        let shown = [dumped, dumpedClient, String(reflecting: request), String(describing: request),
                     String(describing: Mirror(reflecting: request).children.map { "\($0.label ?? ""): \($0.value)" })]
        for text in shown {
            XCTAssertFalse(text.contains(testTokenText), text)
            XCTAssertFalse(text.contains("Bearer"), text)
            XCTAssertFalse(text.contains(keyHex), text)
            XCTAssertFalse(text.contains("key_hex"), text)
        }
        // No byte of the body either: a dumped byte array would be one line per byte.
        for child in Mirror(reflecting: request).children {
            XCTAssertFalse(child.value is [UInt8] || child.value is Data, child.label ?? "")
        }
        XCTAssertLessThan(dumped.split(separator: "\n").count, 12, dumped)
        XCTAssertTrue(dumped.contains("Authorization"), "header names are shown: \(dumped)")
        XCTAssertTrue(dumped.contains("/api/ring/v1/rings/SYNTHETIC0001/key"), dumped)
    }
}
