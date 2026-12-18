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

/// What one call of the facade came to, before its body is read: the answers every screen shares.
public enum DashboardFetch: Equatable, Sendable {
    /// A 200 answer's body, within the cap.
    case body([UInt8])
    case noData, refused, needsUpdate, otherConnection, unreachable, failed
}

extension DashboardAnswer {
    /// Today's page of `fetched`, which must be `day` unless the latest was asked for.
    init(_ fetched: DashboardFetch, day: DashboardDay?) {
        switch fetched {
        case .body(let body):
            guard let page = TodayPage.parse(body), day == nil || day == .latest || page.day == day else { self = .failed; return }
            self = .page(page)
        case .noData: self = .noData
        case .refused: self = .refused
        case .needsUpdate: self = .needsUpdate
        case .otherConnection: self = .otherConnection
        case .unreachable: self = .unreachable
        case .failed: self = .failed
        }
    }
}

/// A metric's catalogue id as the facade takes it, "night.average_hrv": small letters, digits and `_` in two or more
/// parts joined by `.`. Nothing else can be made, so an id the server names can never change the request's URL.
public struct MetricID: Hashable, Sendable {
    public let text: String

    public init?(_ text: String) {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard text.utf8.count <= 64, parts.count >= 2, parts.allSatisfy({ part in
            !part.isEmpty && part.utf8.allSatisfy { (0x61 ... 0x7A).contains($0) || (0x30 ... 0x39).contains($0) || $0 == 0x5F }
        }) else { return nil }
        self.text = text
    }
}

/// The metric screen's 30, 90 or 365 days: the only values the facade takes.
public enum MetricDays: Int, CaseIterable, Hashable, Sendable {
    case thirty = 30, ninety = 90, year = 365

    /// The picker's titles.
    public var title: String { self == .year ? "1 year" : "\(rawValue) days" }
}

/// What the facade is asked for. Every part of the URL comes from a checked value.
public enum DashboardPath: Hashable, Sendable {
    case today(DashboardDay)
    /// The night of a day and one of its sessions (by its index; nil: the main one).
    case night(DashboardDay, session: Int?)
    case metric(MetricID, end: DashboardDay, days: MetricDays)
    case week(end: DashboardDay)
    case metrics

    static let prefix = "/api/app/v1"

    /// The path and its query.
    var target: String {
        switch self {
        case .today(let day): return DashboardClient.todayPath + "?day=" + day.text
        case .night(let day, let session):
            // The server keeps at most 20 sessions a night (app_detail.MAX_SESSIONS).
            return Self.prefix + "/night/" + day.text + (session.map { (0 ..< 20).contains($0) ? "?session=\($0)" : "" } ?? "")
        case .metric(let id, let end, let days): return Self.prefix + "/metric/" + id.text + "?end=" + end.text + "&days=\(days.rawValue)"
        case .week(let end): return Self.prefix + "/week?week_end=" + end.text
        case .metrics: return Self.prefix + "/metrics"
        }
    }

    /// For the log: never a day or an id.
    var name: String {
        switch self {
        case .today: return "today"
        case .night: return "night"
        case .metric: return "metric"
        case .week: return "week"
        case .metrics: return "metrics"
        }
    }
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
    public func today(_ day: DashboardDay) async -> DashboardAnswer { DashboardAnswer(await fetch(.today(day)), day: day) }

    /// One GET of the facade.
    public func fetch(_ path: DashboardPath) async -> DashboardFetch {
        guard let url = address.url(path: path.target) else { return .unreachable }
        let endpoint = path.name
        let request = HTTPRequest(method: "GET", url: url,
                                  headers: ["Authorization": token.authorization, "Accept": "application/json"],
                                  body: nil, timeoutSeconds: ServerClient.callTimeoutSeconds, maxAnswerBytes: Self.maxBytes)
        switch await transport.send(request) {
        case .failure(.tooLarge):
            log.note("dashboard", "\(endpoint): the answer is larger than \(Self.maxBytes) bytes")
            return .failed
        case .failure(let failure):
            log.note("dashboard", "\(endpoint): no answer (\(failure))")
            return .unreachable
        case .success(let response):
            log.note("dashboard", "\(endpoint): status \(response.status), \(response.body.count) bytes")
            return Self.fetched(status: response.status, body: response.body)
        }
    }

    static func answer(status: Int, body: [UInt8]) -> DashboardAnswer { DashboardAnswer(fetched(status: status, body: body), day: nil) }

    static func fetched(status: Int, body: [UInt8]) -> DashboardFetch {
        // The transport stopped reading at the same limit; this holds whatever transport is used.
        guard body.count <= maxBytes else { return .failed }
        if status == 200 { return .body(body) }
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
    /// Any GET of the facade, on the same terms as `today`.
    func fetch(_ path: DashboardPath, token: DashboardToken, over connection: DashboardConnection) async -> DashboardFetch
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
        DashboardAnswer(await fetch(.today(day), token: token, over: connection), day: day)
    }

    public func fetch(_ path: DashboardPath, token: DashboardToken, over connection: DashboardConnection) async -> DashboardFetch {
        let current: ServerCredentials?
        do { current = try credentials.current() } catch { return .unreachable }
        guard let current, DashboardConnection(current) == connection else { return .otherConnection }
        guard let transport = connections.transport(address: current.address, caDER: current.caDER, identity: current.identity)
        else { return .unreachable }
        let answer = await DashboardClient(address: current.address, token: token, transport: transport, log: log).fetch(path)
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
