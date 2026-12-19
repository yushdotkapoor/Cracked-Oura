// "Send sync log" (UI/SyncLogSender.swift; amendment 31 §6) through the app's own screens and services: the request,
// what each answer says, and that no answer touches the uploads.

import Foundation
import XCTest
@testable import OuraRing
@testable import RingCore

final class SyncLogSenderTests: XCTestCase {
    private let time = "2027-01-15T08:00:00.000Z"
    private static let noServer = "Connect this phone to your server first (Server screen)."

    private final class World: @unchecked Sendable {
        let transport = ScriptedTransport()
        let app: UIAppScreensTests.World
        var sender: SyncLogSender { app.screens.syncLog }
        var log: Log { app.services.parts.log }

        init(server: Bool = true) throws {
            app = try UIAppScreensTests.World(backend: FailingKeychain(), transport: transport, keepsSyncLog: true)
            if server { _ = try app.services.credentials.useServer() }
        }

        func kept() throws -> String { String(decoding: try app.files.read(SyncLogFile.current) ?? [], as: UTF8.self) }

        func tap(_ answer: ScriptedTransport.Answer) async -> String? {
            transport.then(answer)
            await sender.send()
            return sender.said
        }
    }

    func testTheRequest() async throws {
        let w = try World()
        w.log.note("ble", "one")
        w.log.note("drain", "two")
        let said = await w.tap(plain(204))
        XCTAssertEqual(said, "Sent. On your server, `cli ring diag` shows it.")
        let body = "\(time) ble one\n\(time) drain two\n"
        let request = try XCTUnwrap(w.transport.requests.first)
        XCTAssertEqual(w.transport.requests.count, 1)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.url.absoluteString, "https://ring.example.test:27443/api/ring/v1/diagnostics")
        XCTAssertEqual(request.headers, ["Authorization": "Bearer " + testTokenText, "Accept": "application/json",
                                         "Content-Type": "text/plain; charset=utf-8", "Content-Length": String(body.utf8.count)])
        XCTAssertEqual(request.body, Array(body.utf8))
        XCTAssertEqual(request.timeoutSeconds, 60)
        XCTAssertEqual(w.app.log.lines.last, "[upload] sync log: sent, \(body.utf8.count) bytes, 0 lines left out")
        XCTAssertEqual(try w.kept(), body + "\(time) upload sync log: sent, \(body.utf8.count) bytes, 0 lines left out\n", "the phone keeps its file")
    }

    func testNothingIsSentWithoutLinesOrAServer() async throws {
        let empty = try World()
        await empty.sender.send()
        XCTAssertEqual(empty.sender.said, "There is no sync log yet.")
        try empty.app.files.append(SyncLogFile.current, Array("damaged\n\(time) ble ".utf8))
        await empty.sender.send()
        XCTAssertEqual(empty.sender.said, "There is no sync log yet.")
        let none = try World(server: false)
        none.log.note("ble", "one")
        await none.sender.send()
        XCTAssertEqual(none.sender.said, Self.noServer)
        for w in [empty, none] { XCTAssertEqual(w.transport.requests.count, 0) }
        // The scripted screens keep no file.
        let plain = try UIAppScreensTests.World()
        await plain.screens.syncLog.send()
        XCTAssertEqual(plain.screens.syncLog.said, "There is no sync log yet.")
    }

    func testLinesLeftOutAreCounted() async throws {
        let w = try World()
        try w.app.files.append(SyncLogFile.current, Array("damaged\n".utf8))
        w.log.note("ble", "one")
        _ = await w.tap(plain(204))
        XCTAssertEqual(w.transport.requests.first?.body, Array("\(time) ble one\n".utf8))
        XCTAssertEqual(w.app.log.lines.last, "[upload] sync log: sent, 33 bytes, 1 lines left out")
    }

    /// Credentials no connection can be made from, and a Keychain that cannot be read now.
    func testCredentialsThatCannotBeUsedAreNoAnswer() async throws {
        let w = try UIAppScreensTests.World(backend: FailingKeychain(), keepsSyncLog: true)
        _ = try w.services.credentials.useServer()
        w.services.parts.log.note("ble", "one")
        await w.screens.syncLog.send()
        XCTAssertEqual(w.screens.syncLog.said, "No answer from your server (tls).")
        XCTAssertEqual(w.log.lines.last, "[upload] sync log: no answer (tls)")
    }

    /// Trying again cannot help there; a new bundle does.
    func testIncompleteCredentialsAskForANewBundle() async throws {
        let keychain = FailingKeychain(), transport = ScriptedTransport()
        let w = try UIAppScreensTests.World(backend: keychain, transport: transport, keepsSyncLog: true)
        let generation = try w.services.credentials.useServer()
        w.services.parts.log.note("ble", "one")
        try keychain.inner.delete(service: CredentialStore.tokenService, account: generation)
        await w.screens.syncLog.send()
        XCTAssertEqual(w.screens.syncLog.said, "This phone's settings for your server are incomplete. Import a new pairing bundle on the Server screen.")
        XCTAssertEqual(w.log.lines.last, "[upload] sync log: not sent, the server settings are incomplete")
        XCTAssertEqual(transport.requests.count, 0)
        // Before the first unlock the same Keychain is only unreadable.
        keychain.inner.failWith = .status(-25308)
        await w.screens.syncLog.send()
        XCTAssertEqual(w.screens.syncLog.said, "No answer from your server (tls).")
    }

    private static func failure(_ code: Int, stream: Int? = nil) -> ScriptedTransport.Answer {
        HTTPResponse.from(data: nil, response: nil, error: NSError(domain: NSURLErrorDomain, code: code, userInfo: stream.map { ["_kCFStreamErrorCodeKey": $0] } ?? [:]),
                          challengeRefused: false)
    }

    /// Each answer's text and log line. With a batch waiting, none of them changes the state file (pauses, latch,
    /// back-off), the uploader's facts or the credentials, and the phone's log only gains its one line.
    func testEveryAnswerHasItsTextAndChangesNothingElse() async throws {
        let refused = "Your server does not accept this phone's connection.", fault = "Your server could not store the log. Try again later."
        let answers: [(ScriptedTransport.Answer, text: String, line: String)] = [
            (plain(204), "Sent. On your server, `cli ring diag` shows it.", "sent, 33 bytes, 0 lines left out"),
            (errorBody(401, "bad_token"), refused, "refused, status 401"),
            (errorBody(403, "scope"), refused, "refused, status 403"),
            (errorBody(404, "not_found"), "Your server needs an update before it can take the sync log.", "refused, status 404"),
            (errorBody(429, "rate", retryAfter: "600"), "Your server takes no more logs just now. Try again later.", "refused, status 429"),
            (errorBody(429, "byte_budget", retryAfter: "600"), "Your server has taken all the data it accepts today. Try again tomorrow.", "refused, status 429"),
            (errorBody(500, "internal"), fault, "refused, status 500"),
            (errorBody(503, "role_not_set"), fault, "refused, status 503"),
            (errorBody(400, "bad_body"), "Your server did not take the log (400 bad_body).", "refused, status 400"),
            (errorBody(413, "too_large"), "Your server did not take the log (413 too_large).", "refused, status 413"),
            (plain(429), "Your server did not take the log (429).", "refused, status 429"),
            (json(200, "{\"detail\": \"a detail\"}"), "Your server did not take the log (200).", "refused, status 200"),
            (json(502, "{\"detail\": \"a detail\", \"code\": \"Odd text <b>\"}"), "Your server did not take the log (502).", "refused, status 502"),
            (Self.failure(-1200, stream: -9802), "No answer from your server (tls, error -1200, stream -9802).", "no answer (tls, error -1200, stream -9802)"),
            (.failure(.refusedByThisApp), "No answer from your server (tls, refused by this app).", "no answer (tls, refused by this app)"),
            (Self.failure(-1001), "No answer from your server (timeout, error -1001).", "no answer (timeout, error -1001)"),
            (Self.failure(-1005), "No answer from your server (closedWithoutResponse, error -1005).", "no answer (closedWithoutResponse, error -1005)"),
        ]
        for (answer, text, line) in answers {
            let w = try World()
            let services = w.app.services
            try w.app.addRing("RINGB", peripheralId: BackgroundLinksTests.ringB)
            try services.state.update { state in
                state.outbox = [OutboxEntry(batchId: testBatchId(1), serial: "RINGB", file: testBatchId(1) + ".orb", attempts: 0, nextTryMs: 0,
                                            fetchedAtMs: UIAppScreensTests.start, ownClockRecords: 0, tzAtMs: [])]
            }
            w.log.note("ble", "one")
            let before = try XCTUnwrap(try w.app.files.read("state.json"))
            // More than the failures in a row that make a "certificate problem" of uploads; each is the owner's tap.
            for tap in 1 ... 6 {
                let said = await w.tap(answer)
                XCTAssertEqual(said, text)
                XCTAssertFalse(said?.contains("detail") ?? true)
                XCTAssertEqual(w.transport.requests.count, tap, "never sent again by itself")
            }
            XCTAssertTrue(w.app.log.lines.contains("[upload] sync log: " + line), "\(w.app.log.lines)")
            XCTAssertEqual(w.app.log.lines.count, 7, "one line a tap")
            XCTAssertEqual(try w.kept().split(separator: "\n").count, 7)
            XCTAssertEqual(try w.app.files.read("state.json"), before, text)
            XCTAssertNil(services.uploader.lastStop, text)
            XCTAssertEqual(services.uploader.certificateFailuresInARow, 0, text)
            XCTAssertEqual(try services.credentials.current()?.deviceName, testDevice, text)
        }
    }

    /// It is needed most while something is stopped.
    func testItSendsWhileUploadsAndSyncsArePaused() async throws {
        let w = try World()
        w.log.note("ble", "one")
        try w.app.services.state.update { state in
            state.uploadPause = Pause(reason: "ring_not_authorised", atMs: 1)
            state.drainPause = Pause(reason: "any", atMs: 1)
        }
        let said = await w.tap(plain(204))
        XCTAssertEqual(said, "Sent. On your server, `cli ring diag` shows it.")
    }

    func testTwoTapsSendOneRequest() async throws {
        let w = try World()
        let sender = w.sender, transport = w.transport, changes = Counter()
        sender.onChange { changes.add() }
        w.log.note("ble", "one")
        XCTAssertFalse(sender.isSending)
        transport.hold()
        transport.then(plain(204))
        let first = Task { await sender.send() }
        await waitUntil("the request") { transport.waiting == 1 }
        XCTAssertTrue(sender.isSending, "the button is off")
        XCTAssertNil(sender.said)
        let ended = Flag()
        let second = Task {
            await sender.send()
            ended.set()
        }
        await waitUntil("the second tap does nothing") { ended.isSet }
        XCTAssertEqual(transport.requests.count, 1)
        transport.release()
        await second.value
        await first.value
        XCTAssertFalse(sender.isSending)
        XCTAssertNotNil(sender.said)
        sender.dismiss()
        XCTAssertNil(sender.said)
        XCTAssertEqual(changes.value, 3, "sending, the answer, closed")
        let again = await w.tap(errorBody(401, "bad_token"))
        XCTAssertEqual(again, "Your server does not accept this phone's connection.", "a later tap sends again")
        XCTAssertEqual(transport.requests.count, 2)
    }

    /// The button and its alert, which no Linux build can check, by their text.
    func testTheButtonIsWired() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/")
        func source(_ name: String) throws -> String {
            try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let app = try source("UI/OuraRingApp.swift"), delegate = try source("AppDelegate.swift"), scripted = try source("UI/Debug/ScriptedParts.swift")
        for expected in [".modifier(RingMenu(sender: screens.syncLog, open: { navigation.ringPath = [$0] }))",
                         "Button(\"Send sync log\") { Task { await sender.send() } }.disabled(sender.isSending)",
                         "presenting: sender.said) { _ in Button(\"OK\") {} } message: { Text(verbatim: $0) }"] {
            XCTAssertTrue(app.contains(expected), expected)
        }
        // One log for the services and the refresh task, kept in the file; none for the scripted run.
        for expected in ["SystemLog(sink: BothLogSinks(SystemLogSink(), syncLog))", "parts.syncLog = syncLog",
                         "private var log: Log { services?.parts.log ?? SystemLog() }",
                         "log.note(\"background\", \"launch: app \\(version), \\(os), \\(model)\")"] {
            XCTAssertTrue(delegate.contains(expected), expected)
        }
        XCTAssertEqual(delegate.components(separatedBy: "SystemLog(").count, 3, "nothing else there logs past the file")
        XCTAssertFalse(scripted.contains("yncLog"), "the scripted run never writes the file")
    }

    /// Audit m4: a log line is written to the file before `note` returns. When iOS ends the refresh task, the task is
    /// completed first (review A-1; it cancels nothing), then the expiry is logged with the run's length in ms. By the text, as no Linux build has this file; the ring session's expiry is in BackgroundCoordinator.
    func testAnExpiryActsBeforeItLogsAndTheRefreshLineHasItsMs() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/")
        for (file, handler, request, line) in [
            ("AppDelegate.swift", "task.expirationHandler = {", "end.expire()", "log.note(\"background\", \"refresh task: expired after \\(ms) ms\")"),
            ("BackgroundCoordinator.swift", "await runTime { [self] in", "expiredTasks.insert(id)", "log.note(\"background\", running ? \"expiry: "),
        ] {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            let body = try XCTUnwrap(text.range(of: handler).map { text[$0.upperBound...] }, file)
            let asked = try XCTUnwrap(body.range(of: request), file), logged = try XCTUnwrap(body.range(of: line), file)
            XCTAssertLessThan(asked.lowerBound, logged.lowerBound, file)
            XCTAssertFalse(body[..<asked.lowerBound].contains("log.note"), "\(file): nothing is logged before it")
        }
    }
}
