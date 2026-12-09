// ServerClient: the app's side of the ring upload contract (design v3 A1, A3, A4, B1; amendment 1 A3-1;
// amendment 3 C3-A3, C3-G4; amendment 14 G-4).
//
// Layers, so that everything except the URLSession and Security calls is built and tested without a phone:
//
//   ServerAddress, DeviceToken   the server's address and the device token, both from a pairing bundle
//                                (BundleImport.swift). The token's descriptions never show it.
//   HTTPRequest, HTTPResponse,   the HTTP exchange as plain values, the one protocol a transport implements
//   HTTPTransport,               (tests use scripted transports), and the factory that makes the pinned one
//   ConnectionFactory            for a set of credentials.
//   TransportFailure             what "no response" was (TLS, a closed connection, a timeout, ...), from the
//                                URL error code; A3's last two rows and the "certificate problem" count need it.
//   RetryAfter                   the Retry-After header, read without overflow, and amendment 16's bound.
//   ServerClient                 RingCore's `ServerAPI` (the wizard's calls) and the batch upload (endpoint 1).
//   PinnedURLSessionTransport    the real transport, only where Security exists: an ephemeral URLSession
//                                whose delegate pins the bundle's CA and answers with the bundle's identity
//                                (TLSDelegate.swift). There is no transport anywhere else, so nothing can
//                                reach the server with the system's trust (Linux's URLSession cannot pin).
//
// Nothing here logs. The token travels only in the Authorization header; bodies are sent from memory.

import Foundation
import RingCore

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

#if canImport(Security)
import Security
#endif

// MARK: - Address and token

/// `https://host[:port]`: the `base_url` of a pairing bundle (design v3 B2), checked by `parse`.
public struct ServerAddress: Equatable, Sendable, CustomStringConvertible {
    /// The bundle's text as given.
    public let baseURL: String
    /// Lower case; an IPv6 literal without its brackets.
    public let host: String
    /// The explicit port, or 443.
    public let port: Int

    public static let maxLength = 2048

    /// What the owner is asked to confirm at import (design v3 B2 step 2).
    public var displayHost: String { port == 443 ? hostForURL : hostForURL + ":" + String(port) }

    public var description: String { "ServerAddress(\(displayHost))" }

    var hostForURL: String { host.contains(":") ? "[" + host + "]" : host }

    /// The URL of a path under the server, built from the checked parts (never from the bundle's text).
    func url(path: String) -> URL? {
        URL(string: "https://" + hostForURL + ":" + String(port) + path)
    }

    /// Accepts exactly `https://` followed by a host and an optional `:port`, and nothing else: no user
    /// name, path (not even `/`), query, fragment, percent sign, space or non-ASCII byte. The host is a DNS
    /// name of letters, digits, `-` and `.` (labels of 1 to 63 characters, not starting or ending with `-`),
    /// or an IPv6 literal in brackets. The port is 1 to 65535. This is narrower than what `cli ring add-device
    /// --url` accepts (it takes any `urlsplit` host); a name outside it, such as one with `_`, is refused.
    public static func parse(_ text: String) -> ServerAddress? {
        let bytes = Array(text.utf8)
        let scheme = Array("https://".utf8)
        guard bytes.count <= maxLength, bytes.allSatisfy({ $0 > 0x20 && $0 < 0x7f }),
              bytes.starts(with: scheme) else { return nil }
        let authority = bytes[scheme.count...]
        let hostBytes: ArraySlice<UInt8>
        var portBytes: ArraySlice<UInt8>?
        if authority.first == UInt8(ascii: "[") {
            guard let close = authority.firstIndex(of: UInt8(ascii: "]")) else { return nil }
            hostBytes = authority[(authority.startIndex + 1) ..< close]
            let rest = authority[(close + 1)...]
            if !rest.isEmpty {
                guard rest.first == UInt8(ascii: ":") else { return nil }
                portBytes = rest.dropFirst()
            }
            guard (2 ... 45).contains(hostBytes.count), hostBytes.contains(UInt8(ascii: ":")),
                  hostBytes.allSatisfy({ isHexDigit($0) || $0 == UInt8(ascii: ":") || $0 == UInt8(ascii: ".") })
            else { return nil }
        } else {
            if let colon = authority.firstIndex(of: UInt8(ascii: ":")) {
                hostBytes = authority[authority.startIndex ..< colon]
                portBytes = authority[(colon + 1)...]
            } else {
                hostBytes = authority
            }
            guard (1 ... 253).contains(hostBytes.count),
                  hostBytes.allSatisfy({ isAlphanumeric($0) || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: ".") })
            else { return nil }
            let labels = hostBytes.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
            guard labels.allSatisfy({
                (1 ... 63).contains($0.count) && $0.first != UInt8(ascii: "-") && $0.last != UInt8(ascii: "-")
            }) else { return nil }
        }
        var port = 443
        if let portBytes {
            guard (1 ... 5).contains(portBytes.count), portBytes.allSatisfy(isDecimalDigit),
                  let value = Int(String(decoding: portBytes, as: UTF8.self)), (1 ... 65535).contains(value)
            else { return nil }
            port = value
        }
        return ServerAddress(baseURL: text, host: String(decoding: hostBytes, as: UTF8.self).lowercased(), port: port)
    }

    /// A host as a challenge's protection space gives it: lower case, an IPv6 literal without brackets.
    static func normalisedHost(_ host: String) -> String {
        var text = host.lowercased()
        if text.hasPrefix("["), text.hasSuffix("]"), text.count >= 2 { text = String(text.dropFirst().dropLast()) }
        return text
    }
}

private func isDecimalDigit(_ byte: UInt8) -> Bool { (0x30 ... 0x39).contains(byte) }
private func isHexDigit(_ byte: UInt8) -> Bool {
    isDecimalDigit(byte) || (0x61 ... 0x66).contains(byte) || (0x41 ... 0x46).contains(byte)
}
private func isAlphanumeric(_ byte: UInt8) -> Bool {
    isDecimalDigit(byte) || (0x61 ... 0x7a).contains(byte) || (0x41 ... 0x5a).contains(byte)
}

/// A device token, `cor1_` + 8 lowercase hex + `_` + 43 base64url characters (design v3 B1). It lives in
/// the Keychain and in the Authorization header and nowhere else; every way of printing it shows a
/// placeholder, so a log line, an assertion message or `dump` cannot reveal it.
public struct DeviceToken: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable {
    let value: String

    public init?(_ text: String) {
        guard Self.isWellFormed(text) else { return nil }
        value = text
    }

    public static func isWellFormed(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        let prefix = Array("cor1_".utf8)
        guard bytes.count == prefix.count + 8 + 1 + 43, bytes.starts(with: prefix) else { return false }
        let id = bytes[5 ..< 13]
        let secret = bytes[14...]
        return id.allSatisfy({ isDecimalDigit($0) || (0x61 ... 0x66).contains($0) })
            && bytes[13] == UInt8(ascii: "_")
            && secret.allSatisfy({ isAlphanumeric($0) || $0 == UInt8(ascii: "_") || $0 == UInt8(ascii: "-") })
    }

    public var description: String { "DeviceToken(<redacted>)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    var authorization: String { "Bearer " + value }
}

// MARK: - HTTP as values

public struct HTTPRequest: Sendable, CustomStringConvertible {
    public var method: String
    public var url: URL
    /// Field names as sent.
    public var headers: [String: String]
    public var body: [UInt8]?
    /// The idle timeout of the request.
    public var timeoutSeconds: Double

    public init(method: String, url: URL, headers: [String: String], body: [UInt8]?, timeoutSeconds: Double) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
        self.timeoutSeconds = timeoutSeconds
    }

    /// Method, path and size only: the headers hold the token.
    public var description: String { "\(method) \(url.path) (\(body?.count ?? 0) bytes)" }

    /// The URLRequest the real transport sends: no cache, no cookies, the body from memory.
    public func urlRequest() -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                                 timeoutInterval: timeoutSeconds)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if let body { request.httpBody = Data(body) }
        return request
    }
}

public struct HTTPResponse: Sendable {
    public var status: Int
    /// Field names in lower case.
    public var headers: [String: String]
    public var body: [UInt8]

    public init(status: Int, headers: [String: String], body: [UInt8]) {
        self.status = status
        var lowered: [String: String] = [:]
        for (name, value) in headers { lowered[name.lowercased()] = value }
        self.headers = lowered
        self.body = body
    }

    public func header(_ name: String) -> String? { headers[name.lowercased()] }

    /// What a URLSession completion handler delivered, as the transport's result. `challengeRefused` is
    /// true when the TLS delegate cancelled a challenge of this task: that is a TLS failure whatever the
    /// error says (a cancelled challenge surfaces as "cancelled"), and it is never a response.
    public static func from(data: Data?, response: URLResponse?, error: Error?, challengeRefused: Bool)
        -> Result<HTTPResponse, TransportFailure> {
        if challengeRefused { return .failure(.tls) }
        if let error {
            let nsError = error as NSError
            let code = nsError.domain == NSURLErrorDomain ? nsError.code : 0
            return .failure(TransportFailure.classify(urlErrorCode: code))
        }
        guard let http = response as? HTTPURLResponse else { return .failure(.closedWithoutResponse) }
        var headers: [String: String] = [:]
        for (name, value) in http.allHeaderFields {
            if let name = name as? String, let value = value as? String { headers[name] = value }
        }
        return .success(HTTPResponse(status: http.statusCode, headers: headers, body: [UInt8](data ?? Data())))
    }
}

/// Why no HTTP response arrived. Every case is "no answer" to the table of A3 (back off and keep the
/// file); `tls` and `closedWithoutResponse` also count towards "certificate problem" (A3's last row:
/// nginx closes the connection with 444 for a missing or revoked client certificate).
public enum TransportFailure: Error, Equatable, Sendable {
    /// The handshake failed, a certificate was refused, or the TLS delegate refused a challenge.
    case tls
    /// The connection closed with no response.
    case closedWithoutResponse
    case timeout
    /// Offline, no route, the name did not resolve, the connection was refused, the request could not be
    /// built, and every other error.
    case network
    /// The app cancelled the request (the task was cancelled). Not an answer, and not recorded.
    case cancelled

    /// From an `NSURLErrorDomain` code (the values of `URLError.Code`; any other domain gives 0).
    public static func classify(urlErrorCode code: Int) -> TransportFailure {
        switch code {
        case -999: return .cancelled                       // cancelled
        case -1001: return .timeout                        // timedOut
        case -1206 ... -1200: return .tls                  // secureConnectionFailed ... clientCertificateRequired
        case -1005, -1011, -1017: return .closedWithoutResponse   // networkConnectionLost, badServerResponse,
                                                                 // cannotParseResponse
        default: return .network
        }
    }
}

public protocol HTTPTransport: Sendable {
    func send(_ request: HTTPRequest) async -> Result<HTTPResponse, TransportFailure>
}

/// Makes the pinned transport for a set of credentials (`PinnedConnectionFactory` on the phone).
public protocol ConnectionFactory: Sendable {
    func transport(address: ServerAddress, caDER: [UInt8], identity: ClientIdentity) -> HTTPTransport?
}

// MARK: - Retry-After

public enum RetryAfter {
    /// Amendment 16 Z K point 3: "below 1 it waits 1 s, above 3,600 it waits 3,600 s".
    public static let minSeconds = 1
    public static let maxSeconds = 3_600

    /// The header's delta-seconds as an integer, unchanged; a value too large for `Int` is `Int.max`.
    /// Nil when absent or not a plain run of digits (an HTTP date, a sign, a fraction, an empty value):
    /// `uploadAction` then applies the back-off.
    public static func parse(_ header: String?) -> Int? {
        guard let header else { return nil }
        var digits = Array(header.utf8)
        while let first = digits.first, first == 0x20 || first == 0x09 { digits.removeFirst() }
        while let last = digits.last, last == 0x20 || last == 0x09 { digits.removeLast() }
        guard !digits.isEmpty, digits.allSatisfy({ (0x30 ... 0x39).contains($0) }) else { return nil }
        var value = 0
        for digit in digits {
            let (times, overflowTimes) = value.multipliedReportingOverflow(by: 10)
            let (sum, overflowSum) = times.addingReportingOverflow(Int(digit - 0x30))
            if overflowTimes || overflowSum { return Int.max }
            value = sum
        }
        return value
    }

    /// The wait for an outbox entry's `next_try_ms`: 1 to 3,600 seconds.
    public static func clamp(_ seconds: Int) -> Int { min(max(seconds, minSeconds), maxSeconds) }

    /// The action with its wait clamped; every other action unchanged.
    public static func clamped(_ action: UploadAction) -> UploadAction {
        if case .retryAfter(let seconds) = action { return .retryAfter(seconds: clamp(seconds)) }
        return action
    }
}

// MARK: - Responses

/// A 200 of endpoint 1 (design v3 A3), the parts the app checks.
public struct UploadReceipt: Equatable, Sendable {
    /// "stored" or "duplicate".
    public var status: String
    public var batchId: String
    public var received: Int
    public var new: Int
    public var serverTimeMs: UInt64

    public init(status: String, batchId: String, received: Int, new: Int, serverTimeMs: UInt64) {
        self.status = status
        self.batchId = batchId
        self.received = received
        self.new = new
        self.serverTimeMs = serverTimeMs
    }

    /// Nil unless the body is the success object with a known status and counts that are not negative.
    static func parse(_ body: [UInt8]) -> UploadReceipt? {
        struct Wire: Decodable {
            let status: String
            let batch_id: String
            let received: Int
            let new: Int
            let server_time_ms: UInt64
        }
        guard let wire = try? JSONDecoder().decode(Wire.self, from: Data(body)),
              wire.status == "stored" || wire.status == "duplicate", wire.received >= 0, wire.new >= 0
        else { return nil }
        return UploadReceipt(status: wire.status, batchId: wire.batch_id, received: wire.received, new: wire.new,
                             serverTimeMs: wire.server_time_ms)
    }
}

/// The answer to one batch upload, as the uploader needs it for `uploadAction` (C3-A3).
public enum UploadOutcome: Equatable, Sendable {
    /// An HTTP response. `code` is the error body's code (nil when there is none, or on a 200);
    /// `retryAfter` the parsed `Retry-After` header; `receipt` the parsed success body of a 200 (nil
    /// when it is not one).
    case answered(status: Int, code: String?, retryAfter: Int?, receipt: UploadReceipt?)
    case noAnswer(TransportFailure)
}

enum ErrorBody {
    /// The `code` of `{"detail": ..., "code": ...}` (design v3 A3), when it is a plain machine code: 1 to
    /// 64 characters of `a-z`, `0-9` and `_`. Anything else (no JSON, no code, odd text from a proxy)
    /// gives nil, so that what reaches a pause reason, the screen or a log is never arbitrary text.
    static func code(_ body: [UInt8]) -> String? {
        struct Wire: Decodable { let code: String? }
        guard let code = (try? JSONDecoder().decode(Wire.self, from: Data(body)))?.code,
              (1 ... 64).contains(code.utf8.count),
              code.utf8.allSatisfy({ isDecimalDigit($0) || (0x61 ... 0x7a).contains($0) || $0 == UInt8(ascii: "_") })
        else { return nil }
        return code
    }
}

private struct KeyWire: Decodable {
    let escrowed: Bool
    let fingerprint: String?
    let verified: Bool
    let confirmed_copies: Int
}

private struct RingWire: Decodable {
    let serial: String
    let state: String
    let cutover_utc_ms: UInt64?
    let resume_cursor_ms: UInt64
    let records_total: UInt64
    let key: KeyWire

    var info: RingInfo {
        RingInfo(serial: serial, state: state, cutoverUtcMs: cutover_utc_ms, resumeCursorMs: resume_cursor_ms,
                 recordsTotal: records_total, keyEscrowed: key.escrowed, keyFingerprint: key.fingerprint,
                 keyVerified: key.verified, confirmedCopies: key.confirmed_copies)
    }
}

private struct StatusWire: Decodable {
    struct Backup: Decodable { let last_ok_at_ms: UInt64? }
    let contract: Int
    let role: String
    let server_time_ms: UInt64
    let rings: [RingWire]
    let backup: Backup
}

// MARK: - JSON bodies of endpoints 3 to 5

enum JSONBody {
    enum Value {
        case string(String), int(Int), bool(Bool), null
    }

    /// One object, keys in ascending byte order, no whitespace; strings escaped as JSON requires.
    static func object(_ members: [(String, Value)]) -> [UInt8] {
        var out: [UInt8] = [UInt8(ascii: "{")]
        for (index, member) in members.sorted(by: { Array($0.0.utf8).lexicographicallyPrecedes(Array($1.0.utf8)) })
            .enumerated() {
            if index > 0 { out.append(UInt8(ascii: ",")) }
            out += quoted(member.0)
            out.append(UInt8(ascii: ":"))
            switch member.1 {
            case .string(let text): out += quoted(text)
            case .int(let number): out += Array(String(number).utf8)
            case .bool(let flag): out += Array((flag ? "true" : "false").utf8)
            case .null: out += Array("null".utf8)
            }
        }
        out.append(UInt8(ascii: "}"))
        return out
    }

    static func quoted(_ text: String) -> [UInt8] {
        let hexDigits = Array("0123456789abcdef".utf8)
        var out: [UInt8] = [UInt8(ascii: "\"")]
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x22: out += [0x5c, 0x22]
            case 0x5c: out += [0x5c, 0x5c]
            case 0 ..< 0x20:
                out += Array("\\u00".utf8) + [hexDigits[Int(scalar.value >> 4)], hexDigits[Int(scalar.value & 0xf)]]
            default: out += Array(String(scalar).utf8)
            }
        }
        out.append(UInt8(ascii: "\""))
        return out
    }
}

// MARK: - The client

/// The result of one wizard or import call, with the reason when it did not succeed.
public enum ServerCallResult<Value: Sendable>: Sendable {
    case ok(Value)
    /// An HTTP response other than the expected one, or the expected one with a body that is not the
    /// documented object (`code` "bad_response").
    case refused(ServerError)
    case noAnswer(TransportFailure)

    func get() throws -> Value {
        switch self {
        case .ok(let value): return value
        case .refused(let error): throw error
        case .noAnswer: throw ServerError(status: nil, code: nil, retryAfter: nil)
        }
    }
}

/// RingCore's `ServerAPI` and the batch upload, over an `HTTPTransport`. Every request carries the token
/// in the Authorization header and nowhere else, and never an `X-Client-Fingerprint` (nginx sets that).
public struct ServerClient: ServerAPI {
    public static let pathPrefix = "/api/ring/v1"
    public static let batchMediaType = "application/vnd.cracked-oura.ring-batch"
    /// Code of a `ServerError` for a call refused before anything was sent (a bad serial or key hash).
    public static let badArgument = "bad_argument"
    /// Code of a `ServerError` for an expected status whose body is not the documented object.
    public static let badResponse = "bad_response"

    public static let uploadTimeoutSeconds = 60.0
    public static let callTimeoutSeconds = 20.0

    public let address: ServerAddress
    let token: DeviceToken
    let transport: HTTPTransport

    public init(address: ServerAddress, token: DeviceToken, transport: HTTPTransport) {
        self.address = address
        self.token = token
        self.transport = transport
    }

    // MARK: Endpoint 1

    /// `POST /batches` with the batch file's bytes exactly (design v3 A1). Never throws: every way it can
    /// end is an `UploadOutcome` for `uploadAction`.
    public func upload(batch body: [UInt8]) async -> UploadOutcome {
        guard let url = address.url(path: Self.pathPrefix + "/batches") else { return .noAnswer(.network) }
        let request = HTTPRequest(method: "POST", url: url, headers: [
            "Authorization": token.authorization,
            "Content-Type": Self.batchMediaType,
            "Content-Length": String(body.count),
            "Accept": "application/json",
        ], body: body, timeoutSeconds: Self.uploadTimeoutSeconds)
        switch await transport.send(request) {
        case .failure(let failure):
            return .noAnswer(failure)
        case .success(let response):
            let ok = response.status == 200
            return .answered(status: response.status, code: ok ? nil : ErrorBody.code(response.body),
                             retryAfter: RetryAfter.parse(response.header("Retry-After")),
                             receipt: ok ? UploadReceipt.parse(response.body) : nil)
        }
    }

    // MARK: ServerAPI (endpoints 2 to 6)

    public func status() async throws -> ServerStatus { try await statusCall().get() }

    /// `GET /status`; the bundle import's test call (design v3 B2 step 4).
    public func statusCall() async -> ServerCallResult<ServerStatus> {
        await call("GET", "/status", json: nil, expect: 200) { body in
            guard let wire = try? JSONDecoder().decode(StatusWire.self, from: Data(body)), wire.contract == 1
            else { return nil }
            return ServerStatus(role: wire.role, serverTimeMs: wire.server_time_ms, rings: wire.rings.map(\.info),
                                backupLastOkMs: wire.backup.last_ok_at_ms)
        }
    }

    public func ring(serial: String) async throws -> RingInfo? {
        guard Self.isSerial(serial) else { throw Self.refusedLocally }
        let result: ServerCallResult<RingInfo> = await call("GET", "/rings/" + serial, json: nil, expect: 200) {
            Self.ringInfo($0)
        }
        if case .refused(let error) = result, error.status == 404, error.code == "unknown_ring" { return nil }
        return try result.get()
    }

    public func escrowKey(serial: String, keyHex: String) async throws {
        guard Self.isSerial(serial), Self.isLowerHex(keyHex, count: 32) else { throw Self.refusedLocally }
        let body = JSONBody.object([("key_hex", .string(keyHex))])
        try await call("PUT", "/rings/" + serial + "/key", json: body, expect: 204) { _ in () }.get()
    }

    public func markKeyVerified(serial: String, keySha256: String, offlineCopyConfirmed: Bool) async throws {
        guard Self.isSerial(serial), Self.isLowerHex(keySha256, count: 64) else { throw Self.refusedLocally }
        let body = JSONBody.object([("key_sha256", .string(keySha256)),
                                    ("offline_copy_confirmed", .bool(offlineCopyConfirmed))])
        try await call("PUT", "/rings/" + serial + "/key/verified", json: body, expect: 204) { _ in () }.get()
    }

    /// `tz` is sent as given (amendment 14 G-4: the caller sanitises it).
    public func register(serial: String, hardwareId: String?, firmware: String?, bootloader: String?, api: String?,
                         tz: String, utcOffsetSeconds: Int) async throws -> RingInfo {
        guard Self.isSerial(serial) else { throw Self.refusedLocally }
        func text(_ value: String?) -> JSONBody.Value { value.map { .string($0) } ?? .null }
        let body = JSONBody.object([
            ("hardware_id", text(hardwareId)), ("firmware", text(firmware)), ("bootloader", text(bootloader)),
            ("api", text(api)), ("tz", .string(tz)), ("utc_offset_s", .int(utcOffsetSeconds)),
        ])
        return try await call("PUT", "/rings/" + serial, json: body, expect: 200) { Self.ringInfo($0) }.get()
    }

    // MARK: Plumbing

    static let refusedLocally = ServerError(status: nil, code: badArgument, retryAfter: nil)

    /// `^[A-Za-z0-9]{1,32}$` (design v3 A1), so that a serial can never change the path.
    static func isSerial(_ serial: String) -> Bool {
        (1 ... 32).contains(serial.utf8.count) && serial.utf8.allSatisfy(isAlphanumeric)
    }

    static func isLowerHex(_ text: String, count: Int) -> Bool {
        text.utf8.count == count && text.utf8.allSatisfy({ isDecimalDigit($0) || (0x61 ... 0x66).contains($0) })
    }

    static func ringInfo(_ body: [UInt8]) -> RingInfo? {
        (try? JSONDecoder().decode(RingWire.self, from: Data(body)))?.info
    }

    private func call<Value: Sendable>(_ method: String, _ path: String, json: [UInt8]?, expect: Int,
                                       parse: ([UInt8]) -> Value?) async -> ServerCallResult<Value> {
        guard let url = address.url(path: Self.pathPrefix + path) else { return .noAnswer(.network) }
        var headers = ["Authorization": token.authorization, "Accept": "application/json"]
        if let json {
            headers["Content-Type"] = "application/json"
            headers["Content-Length"] = String(json.count)
        }
        let request = HTTPRequest(method: method, url: url, headers: headers, body: json,
                                  timeoutSeconds: Self.callTimeoutSeconds)
        switch await transport.send(request) {
        case .failure(let failure):
            return .noAnswer(failure)
        case .success(let response):
            let retryAfter = RetryAfter.parse(response.header("Retry-After"))
            guard response.status == expect else {
                return .refused(ServerError(status: response.status, code: ErrorBody.code(response.body),
                                            retryAfter: retryAfter))
            }
            guard let value = parse(response.body) else {
                return .refused(ServerError(status: response.status, code: Self.badResponse, retryAfter: nil))
            }
            return .ok(value)
        }
    }
}

// MARK: - The real transport (Apple platforms only)

/// The ephemeral session of every server call (design v3 G1: "an ephemeral in-memory URLSession"; G5):
/// no cache, no cookies, no credential storage, no extra headers.
public enum PinnedSession {
    public static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.httpAdditionalHeaders = nil
        configuration.timeoutIntervalForRequest = ServerClient.callTimeoutSeconds
        configuration.timeoutIntervalForResource = 300
        #if canImport(Security)
        configuration.waitsForConnectivity = false
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        #endif
        return configuration
    }
}

#if canImport(Security)
/// Sends over an ephemeral URLSession whose delegate is `PinnedTLSDelegate`. Construction fails (nil)
/// unless the delegate's challenge and redirect methods are reachable by their Objective-C selectors: if
/// they were not, URLSession would handle server trust by default, that is with the system's roots.
public final class PinnedURLSessionTransport: HTTPTransport, @unchecked Sendable {
    private let session: URLSession
    private let delegate: PinnedTLSDelegate

    public init?(policy: TLSPolicy, identity: SecClientIdentity?) {
        let delegate = PinnedTLSDelegate(policy: policy, identity: identity)
        guard delegate.isWired else { return nil }
        self.delegate = delegate
        self.session = URLSession(configuration: PinnedSession.configuration(), delegate: delegate, delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    public func send(_ request: HTTPRequest) async -> Result<HTTPResponse, TransportFailure> {
        let urlRequest = request.urlRequest()
        let holder = TaskHolder()
        let delegate = self.delegate
        let session = self.session
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Result<HTTPResponse, TransportFailure>, Never>) in
                let task = session.dataTask(with: urlRequest) { data, response, error in
                    let refused = delegate.takeRefusal(taskIdentifier: holder.identifier)
                    continuation.resume(returning: HTTPResponse.from(data: data, response: response, error: error,
                                                                     challengeRefused: refused))
                }
                holder.start(task)
            }
        } onCancel: {
            holder.cancel()
        }
    }
}

/// The data task of one `send`, so that a cancelled Swift task cancels it, also before it started.
private final class TaskHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false

    var identifier: Int { lock.withLock { task?.taskIdentifier ?? -1 } }

    /// Resumes the task, and cancels it at once when the Swift task was already cancelled (a cancelled
    /// data task still calls its completion handler, so the continuation is always resumed).
    func start(_ task: URLSessionDataTask) {
        let cancelNow: Bool = lock.withLock {
            self.task = task
            return cancelled
        }
        task.resume()
        if cancelNow { task.cancel() }
    }

    func cancel() {
        let task: URLSessionDataTask? = lock.withLock {
            cancelled = true
            return self.task
        }
        task?.cancel()
    }
}

/// Builds the transport of a set of credentials: pinned to their CA, answering with their identity.
public struct PinnedConnectionFactory: ConnectionFactory {
    public init() {}

    public func transport(address: ServerAddress, caDER: [UInt8], identity: ClientIdentity) -> HTTPTransport? {
        guard let identity = identity as? SecClientIdentity else { return nil }
        return PinnedURLSessionTransport(policy: TLSPolicy(address: address, caDER: caDER), identity: identity)
    }
}
#endif
