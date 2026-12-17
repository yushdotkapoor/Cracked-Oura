// The phone's dashboard over the server's read-only facade (native-app plan, WP-DASH-CORE): GET
// /api/app/v1/today (backend/src/api/app_routes.py) with the dashboard token `cod1_` as the Bearer, over the
// pinned transport every other server call uses. Foreground only: DashboardModel is the only caller, and it
// asks nothing while the app is in the background. Never the Uploader, never a second CredentialStore.
//
// Log lines (category `dashboard`) hold statuses and counts only: never the token, the day or a body.

import Foundation
import RingCore

/// A dashboard token, `cod1_` + 8 lowercase hex + `_` + 43 base64url characters (backend/src/ring/devices.py
/// `_parse_token`). As `DeviceToken`, every way of printing it shows a placeholder.
public struct DashboardToken: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable {
    let value: String

    public init?(_ text: String) {
        // The device token's format with another prefix of the same length.
        guard text.hasPrefix("cod1_"), DeviceToken.isWellFormed("cor1_" + text.dropFirst(5)) else { return nil }
        value = text
    }

    public var description: String { "DashboardToken(<redacted>)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    var authorization: String { "Bearer " + value }
}

/// What the facade's `day` parameter may be: `latest`, or a day of the calendar as YYYY-MM-DD. Nothing else can be made, so a
/// day the server names can never change the request's URL.
public struct DashboardDay: Hashable, Sendable {
    public static let latest = DashboardDay(text: "latest")
    public let text: String

    private init(text: String) { self.text = text }

    public init?(_ date: String) {
        let bytes = Array(date.utf8)
        guard bytes.count == 10, bytes.enumerated().allSatisfy({ index, byte in
            index == 4 || index == 7 ? byte == UInt8(ascii: "-") : (0x30 ... 0x39).contains(byte)
        }) else { return nil }
        func number(_ range: Range<Int>) -> Int { bytes[range].reduce(0) { $0 * 10 + Int($1) - 0x30 } }
        let year = number(0 ..< 4), month = number(5 ..< 7)
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let lengths = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard year > 0, (1 ... 12).contains(month), (1 ... lengths[month - 1]).contains(number(8 ..< 10)) else { return nil }
        text = date
    }
}

/// What one call of the facade came to.
public enum DashboardAnswer: Equatable, Sendable {
    case page(TodayPage)
    /// 404 `no_data`: an empty database, or nothing for this day.
    case noData
    /// 401 `bad_token`: the token was revoked or replaced, or the phone's certificate is another one.
    case refused
    /// 404 `not_found` or 403 `scope`, and nothing else: the app and the server do not fit each other.
    case needsUpdate
    /// The credentials are not those the token was opened with: another bundle was imported, or there are none.
    case otherConnection
    /// No HTTP answer, or credentials that cannot be read or used now.
    case unreachable
    /// Any other answer: a server fault, a body over the cap, or a 200 that is not the documented object or is another
    /// day's.
    case failed
}

public struct DashboardClient: Sendable {
    public static let todayPath = "/api/app/v1/today"
    /// The server's target is 40 KB (backend/tests/test_app_today.py).
    public static let maxBytes = 512 * 1024

    let address: ServerAddress
    let token: DashboardToken
    let transport: HTTPTransport
    let log: Log

    public init(address: ServerAddress, token: DashboardToken, transport: HTTPTransport, log: Log) {
        self.address = address
        self.token = token
        self.transport = transport
        self.log = log
    }

    /// `GET /api/app/v1/today?day=latest|YYYY-MM-DD`.
    public func today(_ day: DashboardDay) async -> DashboardAnswer {
        guard let url = address.url(path: Self.todayPath + "?day=" + day.text) else { return .unreachable }
        let request = HTTPRequest(method: "GET", url: url,
                                  headers: ["Authorization": token.authorization, "Accept": "application/json"],
                                  body: nil, timeoutSeconds: ServerClient.callTimeoutSeconds, maxAnswerBytes: Self.maxBytes)
        switch await transport.send(request) {
        case .failure(.tooLarge):
            log.note("dashboard", "today: the answer is larger than \(Self.maxBytes) bytes")
            return .failed
        case .failure(let failure):
            log.note("dashboard", "today: no answer (\(failure))")
            return .unreachable
        case .success(let response):
            log.note("dashboard", "today: status \(response.status), \(response.body.count) bytes")
            let answer = Self.answer(status: response.status, body: response.body)
            if case .page(let page) = answer, day != .latest, page.day != day { return .failed }
            return answer
        }
    }

    static func answer(status: Int, body: [UInt8]) -> DashboardAnswer {
        // The transport stopped reading at the same limit; this holds whatever transport is used.
        guard body.count <= maxBytes else { return .failed }
        if status == 200 { return TodayPage.parse(body).map { .page($0) } ?? .failed }
        switch (status, ErrorBody.code(body)) {
        case (404, "no_data"): return .noData
        case (401, "bad_token"): return .refused
        case (404, "not_found"), (403, "scope"): return .needsUpdate
        default: return .failed
        }
    }
}

/// What the dashboard token may be sent to: the server and the certificates of the credentials in force when the
/// token was opened, and this phone's name there. Nothing in it is secret.
public struct DashboardConnection: Equatable, Sendable {
    public let device: String
    let address: ServerAddress
    let caDER: [UInt8]
    let certificateDER: [UInt8]
}

extension DashboardConnection {
    init(_ credentials: ServerCredentials) {
        self.init(device: credentials.deviceName, address: credentials.address, caDER: credentials.caDER,
                  certificateDER: credentials.identity.certificateDER)
    }
}

/// The facade as DashboardModel asks it (the debug build's scripted one: `ScriptedDashboardServer`).
public protocol DashboardServer: Sendable {
    /// The connection in force; nil without a server. Throws when the credentials cannot be read now.
    func connection() throws -> DashboardConnection?
    /// Sends `token` over `connection` only: when another one is in force, before the call or after it, the answer
    /// is `otherConnection`.
    func today(_ day: DashboardDay, token: DashboardToken, over connection: DashboardConnection) async -> DashboardAnswer
    /// Asks for a dashboard token with the owner's code: one request, never repeated.
    func access(_ code: DashboardCode) async -> DashboardGrant
}

/// The facade with the credentials in force at each call (as `CurrentServerAPI`): made from the app's one
/// `services.credentials` and `services.parts.connections`.
public struct CurrentDashboardServer: DashboardServer {
    let credentials: CredentialStore
    let connections: ConnectionFactory
    let log: Log

    public init(credentials: CredentialStore, connections: ConnectionFactory, log: Log) {
        self.credentials = credentials
        self.connections = connections
        self.log = log
    }

    public func connection() throws -> DashboardConnection? { try credentials.current().map { DashboardConnection($0) } }

    public func today(_ day: DashboardDay, token: DashboardToken, over connection: DashboardConnection) async -> DashboardAnswer {
        let current: ServerCredentials?
        do { current = try credentials.current() } catch { return .unreachable }
        guard let current, DashboardConnection(current) == connection else { return .otherConnection }
        guard let transport = connections.transport(address: current.address, caDER: current.caDER, identity: current.identity)
        else { return .unreachable }
        let answer = await DashboardClient(address: current.address, token: token, transport: transport, log: log).today(day)
        do { if try self.connection() != connection { return .otherConnection } } catch {}   // unreadable is no change
        return answer
    }

    public func access(_ code: DashboardCode) async -> DashboardGrant {
        let current: ServerCredentials?
        do { current = try credentials.current() } catch { return .failed(.noUsableAnswer) }
        guard let current else { return .noServer }
        guard let client = current.client(connections: connections) else { return .failed(.noUsableAnswer) }
        return await client.grant(code, over: DashboardConnection(current), log: log)
    }
}

extension ServerClient {
    /// `dashboardToken(code:)` as the dashboard reads it. Logs the status only.
    func grant(_ code: DashboardCode, over connection: DashboardConnection, log: Log) async -> DashboardGrant {
        switch await dashboardToken(code: code) {
        case .ok(let token):
            log.note("dashboard", "access: a token came")
            return .granted(token, connection)
        case .refused(let error):
            log.note("dashboard", "access: refused, status \(error.status.map(String.init) ?? "-")")
            return .failed(.of(error))
        case .noAnswer(let failure):
            log.note("dashboard", "access: no answer (\(failure))")
            return .failed(.noUsableAnswer)
        }
    }
}
