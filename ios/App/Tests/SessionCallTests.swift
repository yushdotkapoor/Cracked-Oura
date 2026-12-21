// The real transport's way of sending (SessionCall, LimitedAnswers) over a real URLSession: a URLProtocol answers, so
// nothing leaves the process. The TLS half is Apple's alone (SimulatorSecurityTests).

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import OuraRing
import RingCore

/// Answers what `script` says, a chunk at a time, until it has ended or the session stops it.
private final class ScriptedAnswer: URLProtocol {
    struct Script: Sendable {
        var status = 200
        var headers: [String: String] = [:]
        /// The bytes of each chunk.
        var chunks: [Int] = []
        var error: URLError.Code?
        /// No end: the answer hangs after its last chunk.
        var hangs = false
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var script = Script()
    nonisolated(unsafe) private static var sent = 0
    /// The body bytes given to the session so far.
    static var sentBytes: Int { lock.withLock { sent } }
    static func play(_ next: Script) { lock.withLock { (script, sent) = (next, 0) } }

    private let stopped = ResultFlag()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { stopped.set() }

    private struct Itself: @unchecked Sendable { let answer: ScriptedAnswer }

    override func startLoading() {
        let itself = Itself(answer: self)
        Thread.detachNewThread { itself.answer.play() }
    }

    private func play() {
        let script = Self.lock.withLock { Self.script }
        let response = HTTPURLResponse(url: request.url!, statusCode: script.status, httpVersion: "HTTP/1.1", headerFields: script.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for count in script.chunks {
            // A pace at which the session's cancel can arrive.
            Thread.sleep(forTimeInterval: 0.002)
            if stopped.isSet { return }
            Self.lock.withLock { Self.sent += count }
            client?.urlProtocol(self, didLoad: Data(repeating: 0x20, count: count))
        }
        if script.hangs || stopped.isSet { return }
        if let error = script.error { client?.urlProtocol(self, didFailWithError: URLError(error)) } else { client?.urlProtocolDidFinishLoading(self) }
    }
}

/// As PinnedTLSDelegate's data methods.
private final class HandingOn: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let limited = LimitedAnswers()

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        completionHandler(limited.takes(response, of: dataTask.taskIdentifier) ? .allow : .cancel)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if !limited.takes(data, of: dataTask.taskIdentifier) { dataTask.cancel() }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        limited.ended(task.taskIdentifier, error: error)
    }
}

final class SessionCallTests: XCTestCase {
    private static let limit = DashboardClient.maxBytes
    private let delegate = HandingOn()
    private var session: URLSession!

    override func setUp() {
        let configuration = PinnedSession.configuration()
        configuration.protocolClasses = [ScriptedAnswer.self]
        session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    override func tearDown() { session.invalidateAndCancel() }

    private func send(_ script: ScriptedAnswer.Script, limit: Int?, refused: Bool = false) async -> Result<HTTPResponse, TransportFailure> {
        ScriptedAnswer.play(script)
        let request = HTTPRequest(method: "GET", url: testAddress.url(path: "/x")!, headers: [:], body: nil, timeoutSeconds: 20, maxAnswerBytes: limit)
        return await SessionCall.send(request, over: session, limited: delegate.limited) { _ in refused }
    }

    private func count(_ result: Result<HTTPResponse, TransportFailure>) -> Int? { try? result.get().body.count }

    /// `total` bytes in chunks of 64 KiB, and what is left.
    private static func chunks(_ total: Int) -> [Int] {
        Array(repeating: 65_536, count: total / 65_536) + (total % 65_536 == 0 ? [] : [total % 65_536])
    }

    /// Audit B2: exactly the limit comes whole and one byte more does not, whatever length the server gives.
    func testTheLimitIsExactWhateverTheServerAnnounces() async throws {
        let exact = Self.chunks(Self.limit), over = Self.chunks(Self.limit + 1)
        for headers in [[:], ["Content-Length": "10"], ["Content-Length": "x"]] {
            let whole = await send(.init(headers: headers, chunks: exact), limit: Self.limit)
            XCTAssertEqual(count(whole), Self.limit, "\(headers)")
            let refused = await send(.init(headers: headers, chunks: over), limit: Self.limit)
            XCTAssertEqual(failure(refused), .tooLarge, "\(headers)")
        }
        let announced = await send(.init(headers: ["Content-Length": String(Self.limit)], chunks: exact), limit: Self.limit)
        XCTAssertEqual(count(announced), Self.limit)
        // Announced over the limit: given up, though the body would fit.
        let early = await send(.init(headers: ["Content-Length": String(Self.limit + 1)], chunks: [10]), limit: Self.limit)
        XCTAssertEqual(failure(early), .tooLarge)
        // Also an error's body.
        let error = await send(.init(status: 500, chunks: over), limit: Self.limit)
        XCTAssertEqual(failure(error), .tooLarge)
    }

    private func failure(_ result: Result<HTTPResponse, TransportFailure>) -> TransportFailure? {
        if case .failure(let failure) = result { return failure }
        return nil
    }

    /// A server that goes on sending is cut off: 256 MiB are offered, and the app stops near the limit.
    func testTheDownloadStopsAtTheLimit() async {
        let result = await send(.init(chunks: Array(repeating: 65_536, count: 4_096)), limit: Self.limit)
        XCTAssertEqual(failure(result), .tooLarge)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertLessThan(ScriptedAnswer.sentBytes, 16 * Self.limit)
    }

    /// Without a limit (the ring's endpoints) nothing is cut off. One chunk: of several, Linux's URLSession gives a
    /// completion handler only the last when a URLProtocol sends them.
    func testWithoutALimitTheWholeAnswerComes() async {
        let result = await send(.init(headers: ["Content-Length": String(4 * Self.limit)], chunks: [4 * Self.limit]), limit: nil)
        XCTAssertEqual(count(result), 4 * Self.limit)
    }

    /// Both ways of sending answer alike otherwise: the status and headers, a failure, a refused challenge, a cancel,
    /// and the next call over the same session.
    func testALimitChangesNothingElse() async throws {
        for limit in [nil, Self.limit] {
            let what = limit.map { "limit \($0)" } ?? "no limit"
            let answer = try await send(.init(status: 404, headers: ["Retry-After": "7"], chunks: [3]), limit: limit).get()
            XCTAssertEqual([answer.status, answer.body.count], [404, 3], what)
            XCTAssertEqual(answer.header("retry-after"), "7", what)
            let empty = await send(.init(status: 204), limit: limit)
            XCTAssertEqual(count(empty), 0, what)
            let timeout = await send(.init(chunks: [3], error: .timedOut), limit: limit)
            XCTAssertEqual(failure(timeout), .timeout, what)
            let refused = await send(.init(error: .cancelled), limit: limit, refused: true)
            XCTAssertEqual(refused.failureText, "tls, refused by this app", what)
            ScriptedAnswer.play(.init(chunks: [3], hangs: true))
            let session = self.session!, delegate = self.delegate
            let run = Task {
                await SessionCall.send(HTTPRequest(method: "GET", url: testAddress.url(path: "/x")!, headers: [:], body: nil, timeoutSeconds: 20,
                                                   maxAnswerBytes: limit), over: session, limited: delegate.limited) { _ in false }
            }
            await waitUntil("the first bytes") { ScriptedAnswer.sentBytes == 3 }
            run.cancel()
            let cancelled = await run.value
            XCTAssertEqual(failure(cancelled), .cancelled, what)
            let plain = HTTPRequest(method: "GET", url: URL(string: "http://ring.example.test/x")!, headers: [:], body: nil, timeoutSeconds: 20, maxAnswerBytes: limit)
            let notSent = await SessionCall.send(plain, over: session, limited: delegate.limited) { _ in false }
            XCTAssertEqual(failure(notSent), .network, "\(what): only https is sent")
        }
    }

    /// Which requests have a limit: Today, the dashboard token, the sync log and the gesture recording. Never one of the ring's.
    func testOnlyTheDashboardAndTheSyncLogHaveALimit() async throws {
        let transport = ScriptedTransport(Array(repeating: .failure(.network), count: 10))
        let ring = ServerClient(address: testAddress, token: testToken, transport: transport)
        _ = await DashboardClient(address: testAddress, token: testDashboardToken, transport: transport, log: RecordingLog()).today(.latest)
        _ = await ring.dashboardToken(code: try XCTUnwrap(DashboardCode(typed: "ABCD-EFGH")))
        _ = await ring.sendSyncLog([1])
        _ = await ring.sendGestureRecording([1])
        _ = await ring.upload(batch: [1])
        _ = await ring.statusCall()
        _ = try? await ring.ring(serial: "SYNTHETIC0001")
        _ = try? await ring.escrowKey(serial: "SYNTHETIC0001", keyHex: String(repeating: "a", count: 32))
        _ = try? await ring.markKeyVerified(serial: "SYNTHETIC0001", keySha256: String(repeating: "a", count: 64), offlineCopyConfirmed: false)
        _ = try? await ring.register(serial: "SYNTHETIC0001", hardwareId: nil, firmware: nil, bootloader: nil, api: nil, tz: "UTC", utcOffsetSeconds: 0, phoneNowMs: 0)
        XCTAssertEqual(transport.requests.map(\.maxAnswerBytes), [524_288, 16_384, 16_384, 16_384, nil, nil, nil, nil, nil, nil])
    }

    /// The Apple-only delegate is not compiled here, so its source is read: it hands on exactly what HandingOn does.
    func testThePinnedDelegateHandsItsTasksOn() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let source = try String(contentsOf: sources.appendingPathComponent("TLSDelegate.swift"), encoding: .utf8)
        for line in ["completionHandler(limited.takes(response, of: dataTask.taskIdentifier) ? .allow : .cancel)",
                     "if !limited.takes(data, of: dataTask.taskIdentifier) { dataTask.cancel() }",
                     "limited.ended(task.taskIdentifier, error: error)", "&& Self.dataSelectors.allSatisfy { responds(to: NSSelectorFromString($0)) }",
                     "@objc(URLSession:dataTask:didReceiveResponse:completionHandler:)", "@objc(URLSession:dataTask:didReceiveData:)",
                     "@objc(URLSession:task:didCompleteWithError:)",
                     // No redirect is followed.
                     "newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {\n        completionHandler(nil)\n    }"] {
            XCTAssertTrue(source.contains(line), line)
        }
    }
}

private extension Result where Failure == TransportFailure {
    var failureText: String? {
        if case .failure(let failure) = self { return failure.description }
        return nil
    }
}
