// "Get access" (dash-token-delivery.md §3.2, amendment 30 §5): the code's form, one request per tap, each answer's
// state and text, what is stored and what stays in memory, and an upload state no answer changes.

import Foundation
import XCTest
@testable import OuraRing
import RingCore

final class DashboardAccessTests: XCTestCase {
    private static let granted = "{\"contract\": 1, \"token\": \"\(testDashboardTokenText)\"}"
    private static let typed = "ABCD-EFGH"
    /// What a server might say in `detail`; never shown.
    private static let detail = "Type your ring key here"

    private static func error(_ status: Int, _ code: String) -> ScriptedTransport.Answer {
        json(status, "{\"detail\": \"\(detail)\", \"code\": \"\(code)\"}")
    }

    /// The app's services (a fake Keychain with a server's credentials, its uploader and state store) and the
    /// dashboard over them, wired as the app wires it.
    private final class World {
        let backend = FailingKeychain()
        let app: UIAppScreensTests.World
        let transport = ScriptedTransport()
        let tokens: OwnedTokens
        let model: DashboardModel
        private(set) var generation = ""

        init(token: DashboardToken? = nil) throws {
            app = try UIAppScreensTests.World(backend: backend, transport: transport)
            generation = try app.services.credentials.useServer()
            tokens = OwnedTokens(token)
            model = DashboardModel(services: app.services, tokens: tokens)
        }

        /// At the code field.
        static func entering() async throws -> World {
            let w = try World()
            await w.model.refresh()
            XCTAssertEqual(w.model.state, .noAccess(device: testDevice))
            w.model.getAccess()
            XCTAssertEqual(w.model.state, .enteringCode(malformed: false))
            return w
        }

        /// One submit of a good code, answered with `answer`.
        func submit(_ answer: ScriptedTransport.Answer) async {
            transport.then(answer)
            await model.submit(DashboardAccessTests.typed)
        }
    }

    // MARK: The code

    func testTheCodeIsNormalisedOrRefused() {
        for good in ["ABCDEFGH", "abcdefgh", "ABCD-EFGH", " abcd - efgh\n", "A B C D E F G H"] {
            XCTAssertEqual(DashboardCode(typed: good)?.value, "ABCDEFGH", good)
        }
        XCTAssertEqual(DashboardCode(typed: "zy98-2345")?.value, "ZY982345")
        for bad in ["", "ABCDEFG", "ABCDEFGHJ", "ABCD-EFG", "ABCDEFG0", "ABCDEFGO", "ABCDEFGo", "ABCDEFG1", "ABCDEFGI", "ABCDEFGi",
                    "ABCDEFG_", "ABCDEFGÄ", "ABCDEFß", "ABCDEFGı", "ＡBCDEFGH", "ABCD\"}GH"] {
            XCTAssertNil(DashboardCode(typed: bad), bad)
        }
    }

    func testACodeThatIsNotOneNeverReachesTheNetwork() async throws {
        let w = try await World.entering()
        for bad in ["", "ABCD", "ABCD-EFG0", "ABCD-EFGO", "ABCD-EFG1", "ABCD-EFGI", "ABCD-EFGHJ"] {
            await w.model.submit(bad)
            XCTAssertEqual(w.model.state, .enteringCode(malformed: true), bad)
            XCTAssertNotNil(w.model.state.text)
        }
        XCTAssertEqual(w.transport.requests.count, 0)
        await w.submit(json(200, Self.granted))
        XCTAssertEqual(w.model.state, .locked, "the owner can correct it")
    }

    // MARK: The states

    func testTheTextsBeforeTheCodeAreTheDesigns() async throws {
        let w = try World()
        await w.model.refresh()
        XCTAssertEqual(w.model.state.text, "Dashboard access is not set up. On your server run `cli ring grant-dashboard phone-1` (update the server first), then type the code it prints.")
        XCTAssertEqual(w.model.state.accessButton?.rawValue, "Get access")
        w.tokens.hasPasscode = false
        await w.model.refresh()
        XCTAssertEqual(w.model.state, .noPasscode)
        XCTAssertEqual(w.model.state.text, "Set a passcode on this iPhone first. Dashboard access is kept behind it.")
        XCTAssertNil(w.model.state.accessButton)
        let none = DashboardModel(services: try UIAppScreensTests.World().services, tokens: OwnedTokens(nil))
        await none.refresh()
        XCTAssertEqual(none.state, .noServer)
        XCTAssertEqual(none.state.text, "Connect this phone to your server first (Server screen).")
        XCTAssertNil(none.state.accessButton)
    }

    /// Every row of §2.7's table, each after one tap and one request.
    func testEachAnswerIsItsStateAndItsOwnText() async throws {
        let again = "Try again"
        let rows: [(ScriptedTransport.Answer, DashboardAccessFailure, String, String?)] = [
            (Self.error(409, "dashboard_not_granted"), .notGranted, "The code is wrong, used or older than 10 minutes. Check it, or run the command again.", again),
            (.failure(.timeout), .noUsableAnswer, "No usable answer from your server. The code may be used up: if it is refused now, run the command again.", again),
            (.failure(.tls), .noUsableAnswer, "", again), (.failure(.closedWithoutResponse), .noUsableAnswer, "", again),
            (json(200, "<html>"), .noUsableAnswer, "", again), (json(200, "{\"contract\": 1}"), .noUsableAnswer, "", again),
            (json(200, "{\"contract\": 1, \"token\": \"\(testTokenText)\"}"), .noUsableAnswer, "", again),
            (json(200, "{\"contract\": 1, \"token\": \"cod1_short\"}"), .noUsableAnswer, "", again),
            (Self.error(400, "bad_body"), .noUsableAnswer, "", again), (Self.error(409, "other"), .noUsableAnswer, "", again),
            (plain(302), .noUsableAnswer, "", again), (plain(502, "<html>"), .noUsableAnswer, "", again),
            (Self.error(401, "bad_token"), .connectionRefused, "Your server does not accept this phone's connection. See the Ring tab.", nil),
            (Self.error(403, "scope"), .connectionRefused, "", nil), (plain(403), .connectionRefused, "", nil),
            (Self.error(404, "not_found"), .serverTooOld, "Your server needs an update before it can give dashboard access.", nil),
            (Self.error(429, "rate"), .busy, "Your server is busy. Wait a few minutes.", again), (Self.error(503, "role_not_set"), .busy, "", again),
            (Self.error(500, "internal"), .serverFault, "Your server could not give access. Try the same code again.", again),
        ]
        for (answer, failure, text, button) in rows {
            let w = try await World.entering()
            await w.submit(answer)
            XCTAssertEqual(w.model.state, .accessFailed(failure), "\(answer)")
            let shown = try XCTUnwrap(w.model.state.text)
            if !text.isEmpty { XCTAssertEqual(shown, text) }
            XCTAssertEqual(w.model.state.accessButton?.rawValue, button, "\(failure)")
            XCTAssertEqual(w.tokens.stores, 0, "nothing is stored")
            for said in [Self.detail, "ring key", "dashboard_not_granted", "internal"] { XCTAssertFalse(shown.contains(said)) }
            var held = ""
            dump(w.model.state, to: &held)
            XCTAssertFalse(held.contains(Self.detail), "the server's text is kept")
            // Shown again: a state to try again from stays, one without a button gives way to "not set up".
            await w.model.refresh()
            XCTAssertEqual(w.model.state, button == nil ? .noAccess(device: testDevice) : .accessFailed(failure))
            XCTAssertEqual(w.transport.requests.count, 1)
        }
        XCTAssertEqual(Set(rows.map(\.1)), Set(DashboardAccessFailure.allCases).subtracting([.notSaved]))
    }

    /// One tap, one request: nothing is sent again by itself, whatever else the app does.
    func testNothingIsSentAgainByItself() async throws {
        for answer in [.failure(.timeout), .failure(.closedWithoutResponse), Self.error(500, "internal"), Self.error(503, "busy"),
                       Self.error(429, "rate")] as [ScriptedTransport.Answer] {
            let w = try await World.entering()
            await w.submit(answer)
            w.app.clock.set(UIAppScreensTests.start + 3_600_000)
            await w.model.refresh()
            await w.model.unlock()
            w.model.enterBackground()
            await w.model.comeBack()
            await w.model.submit(Self.typed)   // a stale tap: the field is gone
            XCTAssertEqual(w.transport.requests.count, 1)
            w.model.getAccess()
            XCTAssertEqual(w.transport.requests.count, 1, "Try again asks for the code first")
            await w.submit(json(200, Self.granted))
            XCTAssertEqual(w.transport.requests.count, 2)
            XCTAssertEqual(w.model.state, .locked)
        }
    }

    func testASecondTapWhileAskingDoesNothing() async throws {
        let w = try await World.entering()
        let model = w.model, transport = w.transport
        transport.hold()
        transport.then(json(200, Self.granted))
        let first = Task { await model.submit("ABCD-EFGH") }
        await waitUntil("the request") { transport.waiting == 1 }
        XCTAssertEqual(model.state, .asking)
        let returned = ResultFlag()
        let second = Task {
            await model.submit("ABCD-EFGH")
            returned.set()
        }
        await waitUntil("the second tap, which sends nothing") { returned.isSet }
        model.getAccess()
        model.cancelAccess()
        await model.refresh()
        XCTAssertEqual(model.state, .asking)
        transport.release()
        await first.value
        await second.value
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(model.state, .locked)
    }

    /// What goes missing while the request is out does not end the asking: its answer does.
    func testAskingLastsUntilTheAnswer() async throws {
        let gone: [(String, (World) throws -> Void)] = [
            ("passcode", { $0.tokens.hasPasscode = false }),
            ("server", { try $0.backend.inner.delete(service: CredentialStore.configService, account: CredentialStore.currentAccount) }),
        ]
        for (what, goes) in gone {
            let w = try await World.entering()
            let model = w.model, transport = w.transport
            transport.hold()
            transport.then(Self.error(409, "dashboard_not_granted"))
            let run = Task { await model.submit("ABCD-EFGH") }
            await waitUntil("the request") { transport.waiting == 1 }
            try goes(w)
            await model.refresh()
            XCTAssertEqual(model.state, .asking, what)
            transport.release()
            await run.value
            XCTAssertEqual(model.state, .accessFailed(.notGranted), what)
            // Shown again, it says what is missing.
            await model.refresh()
            XCTAssertEqual(model.state, what == "server" ? .noServer : .noPasscode, what)
        }
    }

    /// Audit M2: another bundle comes into force, under the same name, while the code is out. The token that comes is the
    /// old connection's, and is not kept.
    func testATokenOfABundleLeftMeanwhileIsNotKept() async throws {
        let w = try await World.entering()
        let model = w.model, transport = w.transport
        transport.hold()
        transport.then(json(200, Self.granted))
        let run = Task { await model.submit("ABCD-EFGH") }
        await waitUntil("the request") { transport.waiting == 1 }
        _ = try w.app.services.credentials.useServer(seed: 12)
        transport.release()
        await run.value
        XCTAssertEqual(w.tokens.keychain.items, [:])
        XCTAssertEqual(model.state, .accessFailed(.notSaved))
    }

    private static func wait(_ done: () -> Bool) {
        let deadline = Date() + 5
        while !done(), Date() < deadline { Thread.sleep(forTimeInterval: 0.001) }
    }

    /// Today is shown again while the code is out, and the token is kept just as the store is searched: it stays.
    func testATokenKeptDuringASearchIsNotDeleted() async throws {
        let w = try await World.entering()
        let model = w.model, transport = w.transport, keychain = w.tokens.keychain
        transport.hold()
        transport.then(json(200, Self.granted))
        let run = Task { await model.submit("ABCD-EFGH") }
        await waitUntil("the request") { transport.waiting == 1 }
        keychain.onNotFound = {
            transport.release()
            Self.wait { keychain.adds == 1 }
        }
        await model.refresh()
        transport.release()
        await run.value
        XCTAssertEqual(w.tokens.kept, [testDashboardToken])
        XCTAssertEqual(model.state, .locked)
    }

    /// Audit m1: the search began before the code was sent, and its answer comes after the token is kept: the token stays,
    /// and the old answer is not shown.
    func testASearchThatEndsAfterTheTokenIsKeptChangesNothing() async throws {
        let w = try await World.entering()
        let model = w.model, transport = w.transport
        w.tokens.keychain.onNotFound = {
            transport.then(json(200, Self.granted))
            Task { await model.submit("ABCD-EFGH") }
            Self.wait { model.state == .locked }
        }
        await model.refresh()
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(w.tokens.kept, [testDashboardToken])
        XCTAssertEqual(model.state, .locked)
    }

    /// The search began before the code was sent: what it finds missing does not end the asking.
    func testASearchFromBeforeTheCodeDoesNotEndTheAsking() async throws {
        let w = try await World.entering()
        let model = w.model, transport = w.transport, tokens = w.tokens
        transport.hold()
        transport.then(Self.error(409, "dashboard_not_granted"))
        tokens.keychain.onNotFound = {
            Task { await model.submit("ABCD-EFGH") }
            Self.wait { transport.waiting == 1 }
            tokens.hasPasscode = false
        }
        await model.refresh()
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(model.state, .asking)
        transport.release()
        await waitUntil("the answer") { model.state == .accessFailed(.notGranted) }
    }

    // MARK: The passcode

    func testWithoutAPasscodeNoCodeIsAskedForOrSent() async throws {
        let w = try World()
        await w.model.refresh()
        w.tokens.hasPasscode = false
        w.model.getAccess()
        XCTAssertEqual(w.model.state, .noPasscode)
        await w.model.submit(Self.typed)
        // Removed while the code was typed.
        let late = try await World.entering()
        late.tokens.hasPasscode = false
        await late.model.submit(Self.typed)
        XCTAssertEqual(late.model.state, .noPasscode)
        XCTAssertEqual(w.transport.requests.count + late.transport.requests.count, 0)
        late.tokens.hasPasscode = true
        await late.model.refresh()
        XCTAssertEqual(late.model.state, .noAccess(device: testDevice))
    }

    // MARK: The token

    /// Stored, not kept: the dashboard is locked, asks the server nothing, and opens with Face ID from the store.
    func testTheTokenIsStoredAndLeavesMemory() async throws {
        let w = try await World.entering()
        await w.submit(json(200, Self.granted))
        XCTAssertEqual(w.model.state, .locked)
        XCTAssertEqual(w.tokens.kept, [testDashboardToken])
        await w.model.refresh()
        XCTAssertEqual(w.transport.requests.count, 1, "no token in memory to ask Today with")
        XCTAssertEqual(w.model.state, .locked)
        XCTAssertEqual(w.tokens.asked, 0)
        w.transport.then(json(200, dashboardPage("2026-12-10")))
        await w.model.unlock()
        XCTAssertEqual(w.tokens.asked, 1)
        XCTAssertEqual(w.transport.requests.last?.headers["Authorization"], "Bearer " + testDashboardTokenText)
        guard case .loaded = w.model.state else { return XCTFail("\(w.model.state)") }
    }

    func testATokenThatCannotBeSavedIsNotKept() async throws {
        let w = try await World.entering()
        w.tokens.failsToStore = true
        await w.submit(json(200, Self.granted))
        XCTAssertEqual(w.model.state, .accessFailed(.notSaved))
        XCTAssertEqual(w.model.state.text, "Access could not be saved on this iPhone. Run the command again for a new code.")
        XCTAssertEqual(w.model.state.accessButton, .tryAgain)
        XCTAssertEqual(w.tokens.kept, [])
        await w.model.refresh()
        await w.model.unlock()
        XCTAssertEqual(w.transport.requests.count, 1, "no token in memory to ask Today with")
    }

    func testStoringReplacesEveryOtherNameAndANewNameIsNotSetUp() async throws {
        let w = try World()
        w.tokens.keychain.items = ["old-phone": [1, 2, 3]]
        await w.model.refresh()
        XCTAssertEqual(w.model.state, .noAccess(device: testDevice), "another name's token is not this phone's")
        XCTAssertEqual(w.tokens.keychain.items.count, 1, "looking deletes nothing")
        w.model.getAccess()
        await w.submit(json(200, Self.granted))
        XCTAssertEqual(Array(w.tokens.keychain.items.keys), [w.tokens.store.account(of: testConnection)])
        w.transport.then(json(200, dashboardPage("2026-12-10")))
        await w.model.unlock()
        // A new bundle while unlocked: its name has no token, so nothing is asked with the old one.
        var bundle = BundleParts()
        bundle.name = "phone-2"
        _ = try w.app.services.credentials.useServer(bundle, seed: 12)
        await w.model.refresh()
        XCTAssertEqual(w.model.state, .noAccess(device: "phone-2"))
        XCTAssertEqual(w.transport.requests.count, 2)
    }

    /// A token the server no longer takes is replaced the same way.
    func testARefusedTokenLeadsToGetAccess() async throws {
        let w = try World(token: testDashboardToken)
        await w.model.refresh()
        w.transport.then(Self.error(401, "bad_token"))
        await w.model.unlock()
        XCTAssertEqual(w.model.state.text, "Dashboard access was removed or replaced. Dashboard access is not set up. On your server run `cli ring grant-dashboard phone-1` (update the server first), then type the code it prints.")
        XCTAssertEqual(w.model.state.accessButton, .getAccess)
        w.model.getAccess()
        await w.model.refresh()
        XCTAssertEqual(w.model.state, .enteringCode(malformed: false))
        XCTAssertEqual(w.transport.requests.count, 1, "the old token has left memory")
        let newer = "cod1_89abcdef_" + String(repeating: "C", count: 43)
        await w.submit(json(200, "{\"contract\": 1, \"token\": \"\(newer)\"}"))
        XCTAssertEqual(w.tokens.kept.first?.authorization, "Bearer " + newer)
        XCTAssertEqual(w.model.state, .locked)
    }

    func testCancelLeavesTheCodeField() async throws {
        let w = try await World.entering()
        w.model.cancelAccess()
        XCTAssertEqual(w.model.state, .noAccess(device: testDevice))
        await w.model.submit(Self.typed)
        XCTAssertEqual(w.transport.requests.count, 0)
    }

    /// "Get access" does nothing where it is not offered: a loaded page is not lost to a stale tap.
    func testGetAccessWorksOnlyWhereItIsOffered() async throws {
        let w = try World(token: testDashboardToken)
        await w.model.refresh()
        w.model.getAccess()
        XCTAssertEqual(w.model.state, .locked)
        w.transport.then(json(200, dashboardPage("2026-12-10")))
        await w.model.unlock()
        w.model.getAccess()
        guard case .loaded = w.model.state else { return XCTFail("\(w.model.state)") }
    }

    // MARK: The background

    /// The owner may leave to read the code: the field is still there after it, however long it took.
    func testTheCodeFieldOutlivesTheBackgroundAndNothingIsSentThere() async throws {
        let w = try await World.entering()
        w.model.enterBackground()
        await w.model.submit(Self.typed)
        w.app.clock.set(UIAppScreensTests.start + 300_000)
        await w.model.comeBack()
        XCTAssertEqual(w.model.state, .enteringCode(malformed: false))
        XCTAssertEqual(w.transport.requests.count, 0)
        w.model.cancelAccess()
        w.model.enterBackground()
        w.model.getAccess()
        XCTAssertEqual(w.model.state, .noAccess(device: testDevice))
    }

    /// The code is used up once the request is out, so its answer counts also when the app has left the screen.
    func testAnAnswerInTheBackgroundIsStillStored() async throws {
        let w = try await World.entering()
        let model = w.model, transport = w.transport
        transport.hold()
        let granted = json(200, Self.granted)
        transport.then { _ in Task.isCancelled ? .failure(.network) : granted }
        let run = Task { await model.submit("ABCD-EFGH") }
        await waitUntil("the request") { transport.waiting == 1 }
        model.enterBackground()
        w.app.clock.set(UIAppScreensTests.start + 300_000)
        await model.comeBack()
        XCTAssertEqual(model.state, .asking)
        run.cancel()   // the view that asked has gone
        transport.release()
        await run.value
        XCTAssertEqual(w.tokens.kept, [testDashboardToken])
        XCTAssertEqual(model.state, .locked)
    }

    /// The parts of the app that run in the background name neither the request nor the token's store.
    func testBackgroundCodeNamesNeitherTheRequestNorTheStore() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        guard let names = FileManager.default.enumerator(atPath: sources.path), FileManager.default.isReadableFile(atPath: sources.path) else {
            throw XCTSkip("the app's sources are not readable here: \(sources.path)")
        }
        var callers: Set<String> = [], read: Set<String> = []
        for case let name as String in names where name.hasSuffix(".swift") {
            let text = try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8)
            read.insert(name)
            if text.contains("dashboardToken(") { callers.insert(name) }
            if ["AppDelegate.swift", "BackgroundCoordinator.swift", "Uploader.swift"].contains(name) {
                for word in ["Dashboard", "dashboard", "ProtectedKeychain", "OwnerAuthentication"] { XCTAssertFalse(text.contains(word), "\(name): \(word)") }
            }
        }
        XCTAssertTrue(read.isSuperset(of: ["AppDelegate.swift", "BackgroundCoordinator.swift", "Uploader.swift"]))
        XCTAssertEqual(callers, ["ServerClient.swift", "UI/DashboardClient.swift"], "its definition and its one caller")
    }

    // MARK: Logs and the upload state

    func testNoLogLineHoldsTheCodeOrTheToken() async throws {
        let w = try await World.entering()
        for answer in [Self.error(409, "dashboard_not_granted"), .failure(.timeout), json(200, "{\"contract\": 1, \"token\": \"\(testTokenText)\"}"),
                       json(200, Self.granted)] as [ScriptedTransport.Answer] {
            if w.model.state.accessButton != nil { w.model.getAccess() }
            await w.submit(answer)
        }
        w.transport.then(json(200, dashboardPage("2026-12-10")))
        await w.model.unlock()
        let log = w.app.log.lines.filter { $0.hasPrefix("[dashboard]") }
        XCTAssertEqual(log, ["[dashboard] access: refused, status 409", "[dashboard] access: no answer (timeout)", "[dashboard] access: refused, status 200",
                             "[dashboard] access: a token came", "[dashboard] today: status 200, \(dashboardPage("2026-12-10").utf8.count) bytes"])
        let code = try XCTUnwrap(DashboardCode(typed: Self.typed))
        var printed = w.app.log.text + "\(code)" + String(reflecting: code)
        dump(code, to: &printed)
        dump(DashboardGrant.granted(testDashboardToken, testConnection), to: &printed)
        printed += "\(DashboardGrant.granted(testDashboardToken, testConnection))" + String(reflecting: testDashboardToken)
        printed += "\(testToken)" + String(reflecting: testToken)
        dump(testToken, to: &printed)
        dump(w.transport.requests, to: &printed)
        for secret in ["ABCDEFGH", Self.typed, "0123abcd", "BBBB", "yyyy", "AAAA"] { XCTAssertFalse(printed.contains(secret), "a secret is shown") }
    }

    /// Amendment 30 §5: "stop uploading" is for the answers to uploads. With a batch waiting, no answer to this call
    /// changes the state store (pauses, latch, outbox), the uploader's facts or the credentials.
    func testNoAnswerChangesTheUploadState() async throws {
        let answers: [(String, ScriptedTransport.Answer)] = [
            ("401", Self.error(401, "bad_token")), ("403", Self.error(403, "scope")), ("403 ring", Self.error(403, "ring_not_registered")),
            ("404", Self.error(404, "not_found")), ("409", Self.error(409, "dashboard_not_granted")), ("429", Self.error(429, "rate")),
            ("500", Self.error(500, "internal")), ("503", Self.error(503, "role_not_set")), ("timeout", .failure(.timeout)),
            ("tls", .failure(.tls)), ("closed", .failure(.closedWithoutResponse)), ("200", json(200, Self.granted)),
        ]
        for (name, answer) in answers {
            let w = try await World.entering()
            let services = w.app.services
            try w.app.addRing("RINGB", peripheralId: BackgroundLinksTests.ringB)
            try services.state.update { state in
                state.outbox = [OutboxEntry(batchId: testBatchId(1), serial: "RINGB", file: testBatchId(1) + ".orb", attempts: 0, nextTryMs: 0,
                                            fetchedAtMs: UIAppScreensTests.start, ownClockRecords: 0, tzAtMs: [])]
            }
            let before = try services.state.read()
            // More than the five failures in a row that make a "certificate problem" of uploads.
            for _ in 0 ..< 6 {
                if w.model.state.accessButton == nil { await w.model.refresh() }
                w.model.getAccess()
                w.transport.then(answer)
                await w.model.submit(Self.typed)
                if name == "200" { break }
            }
            XCTAssertEqual(w.transport.requests.count, name == "200" ? 1 : 6, name)
            let after = try services.state.read()
            XCTAssertEqual(after, before, name)
            XCTAssertNil(after.uploadPause, name)
            XCTAssertNil(after.syncLatch, name)
            XCTAssertNil(services.uploader.lastStop, name)
            XCTAssertFalse(services.uploader.certificateProblem, name)
            XCTAssertEqual(try services.credentials.current()?.deviceName, testDevice, name)
        }
    }
}
