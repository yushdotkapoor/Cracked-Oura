// The dashboard's facade call: the token's format and its redaction, the exact request, the size cap, what each
// answer means, and the credentials read at each call.

import Foundation
import XCTest
@testable import OuraRing
import RingCore

/// A made-up dashboard token in the right form; never a real one.
let testDashboardTokenText = "cod1_0123abcd_" + String(repeating: "B", count: 21) + "-_" + String(repeating: "y", count: 20)
let testDashboardToken = DashboardToken(testDashboardTokenText)!

/// A contract 1 page of `day` with one section.
func dashboardPage(_ day: String, prev: String? = nil, next: String? = nil, fallback: String = "A section.") -> String {
    func quoted(_ text: String?) -> String { text.map { "\"\($0)\"" } ?? "null" }
    return "{\"contract\": 1, \"day\": \"\(day)\", \"prev_day\": \(quoted(prev)), \"next_day\": \(quoted(next)), "
        + "\"sections\": [{\"kind\": \"verdict\", \"fallback\": \"\(fallback)\"}]}"
}

/// A credential store over a fake Keychain, with no server yet.
func dashboardCredentials(_ backend: FailingKeychain = FailingKeychain()) -> CredentialStore {
    CredentialStore(keychain: KeychainStore(backend: backend), accounts: backend, identities: FakeIdentityKeychain(),
                    ids: SystemIDSource(), digest: CryptoKitDigest())
}

extension CredentialStore {
    /// Puts a made-up server's credentials in force; returns their generation.
    func useServer(_ bundle: BundleParts = BundleParts(), seed: UInt8 = 9) throws -> String {
        let identity = FakeIdentity(certificateDER: madeUpCertificate(notAfter: "270115213000Z", seed: seed))
        let generation = try install(try PairingBundleParser.parse(bundle.bytes), identity: identity, certificateNotAfterMs: nil)
        _ = try confirmCandidate(generation: generation)
        return generation
    }
}

final class DashboardClientTests: XCTestCase {
    private let log = RecordingLog()

    private func client(_ transport: HTTPTransport) -> DashboardClient {
        DashboardClient(address: testAddress, token: testDashboardToken, transport: transport, log: log)
    }

    func testTheTokenFormatIsTheServers() {
        let id = "0123abcd", secret = String(repeating: "Zz9-_", count: 8) + "abc"
        XCTAssertEqual(secret.count, 43)
        XCTAssertNotNil(DashboardToken("cod1_\(id)_\(secret)"))
        for bad in ["", "cod1_", "cor1_\(id)_\(secret)", "COD1_\(id)_\(secret)", "cod2_\(id)_\(secret)", "cod1_\(id)_\(secret)a",
                    "cod1_\(id)_\(secret.dropLast())", "cod1_0123ABCD_\(secret)", "cod1_0123abcg_\(secret)", "cod1_\(id)-\(secret)",
                    "cod1_\(id)_\(secret.dropLast())=", "cod1_\(id)_\(secret.dropLast())\n", " cod1_\(id)_\(secret.dropLast())",
                    "cod1_\(id)_\(secret.dropLast(2))é", testTokenText] {
            XCTAssertNil(DashboardToken(bad), "accepted a text of \(bad.count) characters")
        }
    }

    func testNoWayOfPrintingShowsTheToken() async {
        let token = testDashboardToken
        var dumped = ""
        dump(token, to: &dumped)
        dump(client(ScriptedTransport()), to: &dumped)
        dump(["key": Optional(token)], to: &dumped)
        let transport = ScriptedTransport([json(401, "{\"code\": \"bad_token\"}"), .failure(.tls), json(200, "no"), json(500, "")])
        for _ in 0 ..< 4 { _ = await client(transport).today(.latest) }
        dump(transport.requests, to: &dumped)
        let texts = ["\(token)", String(describing: token), String(reflecting: token), "\([token])", "\(client(transport))",
                     "\(transport.requests)", dumped, log.text]
        for text in texts {
            XCTAssertFalse(text.contains("0123abcd") || text.contains("BBBB") || text.contains("yyyy"), "the token is shown")
        }
        XCTAssertEqual("\(token)", "DashboardToken(<redacted>)")
    }

    func testTheRequestIsTheFacadesExactPath() async throws {
        let transport = ScriptedTransport([json(200, dashboardPage("2026-12-10")), json(200, dashboardPage("2026-12-09"))])
        let page = await client(transport).today(.latest)
        guard case .page(let shown) = page else { return XCTFail("\(page)") }
        XCTAssertEqual(shown.day.text, "2026-12-10")
        _ = await client(transport).today(try XCTUnwrap(DashboardDay("2026-12-09")))
        XCTAssertEqual(transport.requests.map(\.url.absoluteString),
                       ["https://ring.example.test:27443/api/app/v1/today?day=latest", "https://ring.example.test:27443/api/app/v1/today?day=2026-12-09"])
        for request in transport.requests {
            XCTAssertEqual(request.method, "GET")
            XCTAssertNil(request.body)
            XCTAssertEqual(request.headers, ["Authorization": "Bearer " + testDashboardTokenText, "Accept": "application/json"])
        }
        for bad in ["", "latest", "2026-12-9", "2026-12-091", "2026/12/09", "2026-12-0a", "2026-12-0&", "2026-00-10", "2026-13-01", "2026-12-00", "2026-12-32",
                    "2026-11-31", "2026-02-29", "2100-02-29", "0000-01-01", "２０２６-12-09", "../../../x"] {
            XCTAssertNil(DashboardDay(bad), bad)
        }
        for good in ["2028-02-29", "2000-02-29", "2026-01-31", "2026-12-31"] { XCTAssertEqual(DashboardDay(good)?.text, good) }
    }

    func testAnAnswerOver512KiBIsRefused() async {
        let page = dashboardPage("2026-12-10")
        func padded(_ count: Int) -> String { page + String(repeating: " ", count: count - page.utf8.count) }
        let transport = ScriptedTransport([json(200, padded(524_288)), json(200, padded(524_289))])
        let atTheCap = await client(transport).today(.latest)
        guard case .page = atTheCap else { return XCTFail("exactly 512 KiB is accepted") }
        let over = await client(transport).today(.latest)
        XCTAssertEqual(over, .failed)
        // Given up by the transport: the server was reached, and the log says why no page came.
        let givenUp = await client(ScriptedTransport([.failure(.tooLarge)])).today(.latest)
        XCTAssertEqual(givenUp, .failed)
        XCTAssertEqual(log.lines.last, "[dashboard] today: the answer is larger than 524288 bytes")
        let error = "{\"code\": \"no_data\"}"
        XCTAssertEqual(DashboardClient.answer(status: 404, body: Array((error + String(repeating: " ", count: 524_289 - error.utf8.count)).utf8)), .failed)
    }

    /// Audit m2: a page of another day than the one asked for is not that day's.
    func testAPageOfAnotherDayIsNotShown() async throws {
        let transport = ScriptedTransport(["2026-12-09", "2026-12-10", "2026-12-10"].map { json(200, dashboardPage($0)) })
        let asked = try XCTUnwrap(DashboardDay("2026-12-09"))
        guard case .page = await client(transport).today(asked) else { return XCTFail("the day asked for") }
        let other = await client(transport).today(asked)
        XCTAssertEqual(other, .failed)
        guard case .page = await client(transport).today(.latest) else { return XCTFail("the server says which day is the latest") }
    }

    func testWhatEachAnswerMeans() async {
        func body(_ code: String) -> String { "{\"detail\": \"fixed\", \"code\": \"\(code)\"}" }
        let cases: [(Int, String, DashboardAnswer)] = [
            (404, body("no_data"), .noData), (404, body("not_found"), .needsUpdate), (403, body("scope"), .needsUpdate),
            (401, body("bad_token"), .refused),
            // Nothing else means an update or a revoked token.
            (404, "<html>", .failed), (404, body("scope"), .failed), (404, "", .failed), (403, body("csrf"), .failed), (403, "", .failed),
            (401, "", .failed), (401, body("no_credentials"), .failed), (400, body("bad_day"), .failed), (500, body("internal"), .failed),
            (502, "<html>", .failed), (503, body("no_data"), .failed), (307, "", .failed), (204, "", .failed),
            (200, "", .failed), (200, "<html>", .failed), (200, "{}", .failed), (200, body("no_data"), .failed),
            (200, dashboardPage("2026-12-10").replacingOccurrences(of: "\"contract\": 1", with: "\"contract\": 2"), .failed),
            (200, dashboardPage("yesterday"), .failed),
        ]
        for (status, text, expected) in cases {
            let answer = await client(ScriptedTransport([json(status, text)])).today(.latest)
            XCTAssertEqual(answer, expected, "\(status) \(text)")
        }
        for failure in [TransportFailure.tls, .closedWithoutResponse, .timeout, .network, .cancelled] {
            let answer = await client(ScriptedTransport([.failure(failure)])).today(.latest)
            XCTAssertEqual(answer, .unreachable, "\(failure)")
        }
    }

    func testTheLogHoldsStatusesAndCountsOnly() async {
        let transport = ScriptedTransport([json(200, dashboardPage("2026-12-10")), json(404, "{\"code\": \"no_data\"}"), .failure(.timeout)])
        for _ in 0 ..< 3 { _ = await client(transport).today(DashboardDay("2026-12-10")!) }
        XCTAssertEqual(log.lines, ["[dashboard] today: status 200, \(dashboardPage("2026-12-10").utf8.count) bytes",
                                   "[dashboard] today: status 404, 19 bytes", "[dashboard] today: no answer (timeout)"])
    }

    /// The credentials in force at each call make the connection, as for the other foreground calls.
    func testTheCredentialsAreReadAtEachCall() async throws {
        let backend = FailingKeychain()
        let credentials = dashboardCredentials(backend)
        let transport = ScriptedTransport()
        let connections = FakeConnections(transport)
        let server = CurrentDashboardServer(credentials: credentials, connections: connections, log: log)
        XCTAssertNil(try server.connection())
        var last: DashboardConnection?
        var generation = ""
        for (index, host) in ["one.example.test", "two.example.test"].enumerated() {
            var parts = BundleParts()
            parts.baseURL = "https://\(host):27443"
            generation = try credentials.useServer(parts, seed: UInt8(20 + index))
            if let last {   // the token was opened under the bundle before
                let left = await server.today(.latest, token: testDashboardToken, over: last)
                XCTAssertEqual(left, .otherConnection)
                XCTAssertEqual(transport.requests.count, index, "nothing is sent to the new host")
            }
            transport.then(json(404, "{\"code\": \"no_data\"}"))
            let connection = try XCTUnwrap(try server.connection())
            last = connection
            let answer = await server.today(.latest, token: testDashboardToken, over: connection)
            XCTAssertEqual(answer, .noData)
            XCTAssertEqual(transport.requests.last?.url.host, host)
            XCTAssertEqual(connections.made.last?.address.host, host)
            XCTAssertEqual(connections.made.last?.caDER, parts.caDER, "pinned to the bundle's CA")
            XCTAssertEqual(connections.made.last?.certificate, madeUpCertificate(notAfter: "270115213000Z", seed: UInt8(20 + index)))
        }
        let connection = try XCTUnwrap(last)
        XCTAssertEqual(connection.device, "phone-1")
        XCTAssertEqual(transport.requests.last?.headers["Authorization"], "Bearer " + testDashboardTokenText, "never the device token")
        let unusable = CurrentDashboardServer(credentials: credentials, connections: FakeConnections(nil), log: log)
        let noTransport = await unusable.today(.latest, token: testDashboardToken, over: connection)
        XCTAssertEqual(noTransport, .unreachable)
        // Credentials that cannot be read now are a server that cannot be reached, not a phone without one.
        try backend.inner.delete(service: CredentialStore.caService, account: generation)
        XCTAssertThrowsError(try credentials.current())
        XCTAssertThrowsError(try server.connection())
        let unreadable = await server.today(.latest, token: testDashboardToken, over: connection)
        XCTAssertEqual(unreadable, .unreachable)
        XCTAssertEqual(transport.requests.count, 2)
    }

    /// The same for "Get access" (dash-token-delivery.md §2.7 step 3): each request goes with the credentials of its
    /// moment, and credentials that cannot be read are not a phone without a server.
    func testGetAccessReadsTheCredentialsAtEachCall() async throws {
        let backend = FailingKeychain()
        let credentials = dashboardCredentials(backend)
        let transport = ScriptedTransport()
        let connections = FakeConnections(transport)
        let server = CurrentDashboardServer(credentials: credentials, connections: connections, log: log)
        let code = try XCTUnwrap(DashboardCode(typed: "ABCD-EFGH"))
        guard case .noServer = await server.access(code) else { return XCTFail("no credentials") }
        var generation = ""
        for index in 1 ... 2 {
            var parts = BundleParts()
            parts.name = "phone-\(index)"
            parts.baseURL = "https://host\(index).example.test:27443"
            parts.token = "cor1_0000000\(index)_" + String(repeating: "D", count: 43)
            generation = try credentials.useServer(parts, seed: UInt8(20 + index))
            transport.then(json(200, "{\"contract\": 1, \"token\": \"\(testDashboardTokenText)\"}"))
            guard case .granted(testDashboardToken, let connection) = await server.access(code) else { return XCTFail("bundle \(index)") }
            XCTAssertEqual(connection, try server.connection())
            XCTAssertEqual(connection.device, parts.name)
            XCTAssertEqual(transport.requests.last?.url.host, "host\(index).example.test")
            XCTAssertEqual(transport.requests.last?.headers["Authorization"], "Bearer " + parts.token)
            XCTAssertEqual(connections.made.last?.certificate, madeUpCertificate(notAfter: "270115213000Z", seed: UInt8(20 + index)))
        }
        try backend.inner.delete(service: CredentialStore.caService, account: generation)
        XCTAssertThrowsError(try credentials.current())
        guard case .failed(.noUsableAnswer) = await server.access(code) else { return XCTFail("unreadable credentials") }
        XCTAssertEqual(transport.requests.count, 2)
    }
}
