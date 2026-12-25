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
//   ServerClient                 RingCore's `ServerAPI` (the wizard's calls), the batch upload (endpoint 1) and the
//                                owner's sync log (endpoint 8).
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
    /// The address as `cli ring add-device` writes it: `https://` and the rest as given, without a
    /// trailing `/`.
    public let baseURL: String
    /// Lower case; an IPv6 literal without its brackets.
    public let host: String
    /// The explicit port, or 443.
    public let port: Int

    /// What the owner is asked to confirm at import (design v3 B2 step 2).
    public var displayHost: String { port == 443 ? hostForURL : hostForURL + ":" + String(port) }

    public var description: String { "ServerAddress(\(displayHost))" }

    var hostForURL: String { host.contains(":") ? "[" + host + "]" : host }

    /// The URL of a path under the server, built from the checked parts (never from the bundle's text).
    func url(path: String) -> URL? {
        URL(string: "https://" + hostForURL + ":" + String(port) + path)
    }

    /// Accepts exactly what `_base_url` of backend/src/cli.py (main) accepts, and refuses what it refuses:
    /// printable ASCII; a scheme of `https` in any case, then `://`; one trailing `/` dropped; then no
    /// `/ ? # @ \` or space; a host that is a DNS name (labels of 1 to 63 letters, digits and inner `-`, at
    /// most 253 characters), a dotted IPv4 address (Python's `ipaddress` rules: four decimal octets of at
    /// most 255, no leading zeros) or an IPv6 address in brackets (Python's `ipaddress` rules, no zone
    /// id); then nothing, or `:` and a port of 1 to 65535 without leading zeros. Tests compare it with the
    /// Python function itself.
    public static func parse(_ text: String) -> ServerAddress? {
        let bytes = Array(text.utf8)
        guard bytes.allSatisfy({ (0x20 ... 0x7e).contains($0) }),
              let separator = firstIndex(of: Array("://".utf8), in: bytes[...]),
              String(decoding: bytes[..<separator], as: UTF8.self).lowercased() == "https" else { return nil }
        var rest = bytes[(separator + 3)...]
        if rest.last == UInt8(ascii: "/") { rest = rest.dropLast() }
        guard !rest.isEmpty, !rest.contains(where: { Array("/?#@\\ ".utf8).contains($0) }) else { return nil }
        let hostBytes: ArraySlice<UInt8>
        let portPart: ArraySlice<UInt8>
        if rest.first == UInt8(ascii: "[") {
            let inner = rest.dropFirst()
            guard let close = inner.firstIndex(of: UInt8(ascii: "]")) else { return nil }
            hostBytes = inner[..<close]
            portPart = inner[(close + 1)...]
            guard !hostBytes.contains(UInt8(ascii: "%")), IPAddressText.ipv6(hostBytes) != nil else { return nil }
        } else {
            let colon = rest.firstIndex(of: UInt8(ascii: ":")) ?? rest.endIndex
            hostBytes = rest[..<colon]
            portPart = rest[colon...]
            guard isHost(hostBytes) else { return nil }
        }
        var port = 443
        if !portPart.isEmpty {
            let digits = portPart.dropFirst()
            guard portPart.first == UInt8(ascii: ":"), (1 ... 5).contains(digits.count),
                  digits.first != UInt8(ascii: "0"), digits.allSatisfy(isDecimalDigit),
                  let value = Int(String(decoding: digits, as: UTF8.self)), value <= 65535 else { return nil }
            port = value
        }
        return ServerAddress(baseURL: "https://" + String(decoding: rest, as: UTF8.self),
                             host: String(decoding: hostBytes, as: UTF8.self).lowercased(), port: port)
    }

    /// `_host_ok`: a dotted IPv4 address when the host is only digits and dots, else a DNS name.
    static func isHost(_ host: ArraySlice<UInt8>) -> Bool {
        if !host.isEmpty, host.allSatisfy({ isDecimalDigit($0) || $0 == UInt8(ascii: ".") }) {
            return IPAddressText.ipv4(host) != nil
        }
        guard (1 ... 253).contains(host.count) else { return false }
        return host.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false).allSatisfy { label in
            (1 ... 63).contains(label.count) && isAlphanumeric(label.first!) && isAlphanumeric(label.last!)
                && label.allSatisfy { isAlphanumeric($0) || $0 == UInt8(ascii: "-") }
        }
    }

    /// A host as a challenge's protection space gives it: lower case, an IPv6 literal without brackets.
    static func normalisedHost(_ host: String) -> String {
        var text = host.lowercased()
        if text.hasPrefix("["), text.hasSuffix("]"), text.count >= 2 { text = String(text.dropFirst().dropLast()) }
        return text
    }

    /// True when the host of a challenge is this address's host: the same IPv6 address however it is
    /// written, otherwise the same text without regard to case.
    func matchesHost(_ other: String) -> Bool {
        let normalised = Self.normalisedHost(other)
        if let mine = IPAddressText.ipv6(Array(host.utf8)[...]) {
            return IPAddressText.ipv6(Array(normalised.utf8)[...]) == mine
        }
        return normalised == host
    }

    private static func firstIndex(of needle: [UInt8], in haystack: ArraySlice<UInt8>) -> Int? {
        guard haystack.count >= needle.count else { return nil }
        for start in haystack.startIndex ... (haystack.endIndex - needle.count)
        where haystack[start ..< start + needle.count].elementsEqual(needle) {
            return start
        }
        return nil
    }
}

/// IPv4 and IPv6 address text as Python's `ipaddress` (3.9.5 and later) reads it, so that the app and
/// the CLI agree on every address.
enum IPAddressText {
    /// `IPv4Address`: exactly four decimal octets of 1 to 3 digits, no leading zero, at most 255.
    static func ipv4(_ text: ArraySlice<UInt8>) -> [UInt8]? {
        let octets = text.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
        guard octets.count == 4 else { return nil }
        var out: [UInt8] = []
        for octet in octets {
            guard (1 ... 3).contains(octet.count), octet.allSatisfy(isDecimalDigit),
                  octet.count == 1 || octet.first != UInt8(ascii: "0"),
                  let value = Int(String(decoding: octet, as: UTF8.self)), value <= 255 else { return nil }
            out.append(UInt8(value))
        }
        return out
    }

    /// `IPv6Address` without a zone id: the 16 bytes, or nil. The steps of CPython's
    /// `_BaseV6._ip_int_from_string`, in its order.
    static func ipv6(_ text: ArraySlice<UInt8>) -> [UInt8]? {
        guard !text.isEmpty, !text.contains(UInt8(ascii: "%")) else { return nil }
        var parts = text.split(separator: UInt8(ascii: ":"), omittingEmptySubsequences: false).map { Array($0) }
        guard parts.count >= 3 else { return nil }
        if parts[parts.count - 1].contains(UInt8(ascii: ".")) {
            guard let v4 = ipv4(parts.removeLast()[...]) else { return nil }
            parts.append(Array(String(Int(v4[0]) << 8 | Int(v4[1]), radix: 16).utf8))
            parts.append(Array(String(Int(v4[2]) << 8 | Int(v4[3]), radix: 16).utf8))
        }
        guard parts.count <= 9 else { return nil }
        var skipIndex: Int?
        for index in 1 ..< max(1, parts.count - 1) where parts[index].isEmpty {
            guard skipIndex == nil else { return nil }
            skipIndex = index
        }
        var high: Int, low: Int, skipped: Int
        if let skipIndex {
            high = skipIndex
            low = parts.count - skipIndex - 1
            if parts[0].isEmpty {
                high -= 1
                guard high == 0 else { return nil }
            }
            if parts[parts.count - 1].isEmpty {
                low -= 1
                guard low == 0 else { return nil }
            }
            skipped = 8 - (high + low)
            guard skipped >= 1 else { return nil }
        } else {
            guard parts.count == 8, !parts[0].isEmpty, !parts[7].isEmpty else { return nil }
            high = 8
            low = 0
            skipped = 0
        }
        var hextets: [Int] = []
        for part in parts[0 ..< high] + Array(repeating: [UInt8(ascii: "0")], count: skipped)
            + parts[(parts.count - low)...] {
            guard (1 ... 4).contains(part.count), part.allSatisfy(isHexDigit),
                  let value = Int(String(decoding: part, as: UTF8.self), radix: 16) else { return nil }
            hextets.append(value)
        }
        guard hextets.count == 8 else { return nil }
        return hextets.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xff)] }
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

public struct HTTPRequest: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var method: String
    public var url: URL
    /// Field names as sent.
    public var headers: [String: String]
    public var body: [UInt8]?
    /// The idle timeout of the request.
    public var timeoutSeconds: Double
    /// The most the app takes of the answer's body: one that is larger is given up while it arrives
    /// (`TransportFailure.tooLarge`). Nil for the ring's endpoints: no limit.
    public var maxAnswerBytes: Int?

    public init(method: String, url: URL, headers: [String: String], body: [UInt8]?, timeoutSeconds: Double,
                maxAnswerBytes: Int? = nil) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
        self.timeoutSeconds = timeoutSeconds
        self.maxAnswerBytes = maxAnswerBytes
    }

    /// Method, path and size only: the headers hold the token, and a body can hold a ring key.
    public var description: String { "\(method) \(url.path) (\(body?.count ?? 0) bytes)" }
    public var debugDescription: String { description }
    /// What `dump` and debuggers show: no header value, no query, no body byte.
    public var customMirror: Mirror {
        Mirror(self, children: ["method": method, "path": url.path, "headerNames": headers.keys.sorted(),
                                "bodyBytes": body?.count ?? 0, "timeoutSeconds": timeoutSeconds],
               displayStyle: .struct)
    }

    /// The URLRequest the real transport sends: no cache, no cookies, the body from memory. Nil unless the
    /// scheme is https: Info.plist lets every load past ATS (project.yml), so nothing else refuses plain http.
    public func urlRequest() -> URLRequest? {
        guard url.scheme?.lowercased() == "https" else { return nil }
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

    /// What a URLSession completion handler or `LimitedAnswers` delivered, as the transport's result. `challengeRefused` is
    /// true when the TLS delegate cancelled a challenge of this task: that is a TLS failure whatever the
    /// error says (a cancelled challenge surfaces as "cancelled"), and it is never a response.
    public static func from(data: Data?, response: URLResponse?, error: Error?, challengeRefused: Bool)
        -> Result<HTTPResponse, TransportFailure> {
        if challengeRefused { return .failure(.refusedByThisApp) }
        if let failure = error as? TransportFailure { return .failure(failure) }
        if let error { return .failure(.from(error as NSError)) }
        guard let http = response as? HTTPURLResponse else { return .failure(.closedWithoutResponse) }
        var headers: [String: String] = [:]
        for (name, value) in http.allHeaderFields {
            if let name = name as? String, let value = value as? String { headers[name] = value }
        }
        return .success(HTTPResponse(status: http.statusCode, headers: headers, body: [UInt8](data ?? Data())))
    }
}

/// Why no HTTP response arrived, or none the app takes. Each but `tooLarge` is "no answer" to the table of A3 (back off and keep the
/// file); `tls` and `closedWithoutResponse` also count towards "certificate problem" (A3's last row:
/// nginx closes the connection with 444 for a missing or revoked client certificate).
///
/// The numbers are for the owner's eyes only (amendment 31 §7): `==` compares the name alone, so no decision
/// depends on them. Nothing else is taken from the error, whose text and other keys hold the URL and the host.
public struct TransportFailure: Error, Equatable, Sendable, CustomStringConvertible {
    private enum Name: String { case tls, closedWithoutResponse, timeout, network, cancelled, tooLarge }

    /// The handshake failed, a certificate was refused, or the TLS delegate refused a challenge. Without a number:
    /// no connection could be made from the credentials.
    public static let tls = TransportFailure(.tls)
    /// The connection closed with no response.
    public static let closedWithoutResponse = TransportFailure(.closedWithoutResponse)
    public static let timeout = TransportFailure(.timeout)
    /// Offline, no route, the name did not resolve, the connection was refused, the request could not be
    /// built, and every other error.
    public static let network = TransportFailure(.network)
    /// The app cancelled the request (the task was cancelled). Not an answer, and not recorded.
    public static let cancelled = TransportFailure(.cancelled)
    /// The server answered with more than the request's `maxAnswerBytes`, and the app stopped reading. Never for the
    /// ring's endpoints, which set no limit.
    static let tooLarge = TransportFailure(.tooLarge)
    /// `tls`: the app's own check cancelled the connection (TLSDelegate.swift).
    static let refusedByThisApp = TransportFailure(.tls, refused: true)

    private let name: Name
    private var refused = false
    /// The `NSURLErrorDomain` code.
    private var error: Int?
    /// The stream's own code below it. Its list is not known (61: connection refused; -9802: TLS).
    private var stream: Int?

    private init(_ name: Name, refused: Bool = false) { (self.name, self.refused) = (name, refused) }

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

    /// Only integers leave `error` here.
    static func from(_ error: NSError) -> TransportFailure {
        let code = error.domain == NSURLErrorDomain ? error.code : nil
        var failure = classify(urlErrorCode: code ?? 0)
        failure.error = code
        failure.stream = error.userInfo["_kCFStreamErrorCodeKey"] as? Int
        return failure
    }

    public static func == (a: TransportFailure, b: TransportFailure) -> Bool { a.name == b.name }

    /// `tls, error -1200, stream -9802`
    public var description: String {
        name.rawValue + (refused ? ", refused by this app" : "") + (error.map { ", error \($0)" } ?? "") + (stream.map { ", stream \($0)" } ?? "")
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
    /// `uploadAction` then applies the back-off. A present value, 0 included, is a wait (see `action`).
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

    /// A3's action for an answer, with a present `Retry-After` clamped to 1 to 3,600 s before
    /// `uploadAction` sees it and the wait clamped again after: 0 waits 1 s and is never a back-off,
    /// whether or not `uploadAction` passes 0 through.
    public static func action(status: Int?, code: String?, retryAfter: Int?) -> UploadAction {
        clamped(uploadAction(status: status, code: code, retryAfter: retryAfter.map(clamp)))
    }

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
    /// gives nil. It is still the server's text: the app decides on it, and prints `ServerError.label` of it.
    static func code(_ body: [UInt8]) -> String? {
        struct Wire: Decodable { let code: String? }
        guard let code = (try? JSONDecoder().decode(Wire.self, from: Data(body)))?.code,
              (1 ... 64).contains(code.utf8.count),
              code.utf8.allSatisfy({ isDecimalDigit($0) || (0x61 ... 0x7a).contains($0) || $0 == UInt8(ascii: "_") })
        else { return nil }
        return code
    }
}

/// `escrowed` and `verified` are null while the server cannot read its ring-key file (its
/// `UNKNOWN_KEY_BLOCK`, m-D6): unknown, not a malformed answer.
private struct KeyWire: Decodable {
    /// Amendment 29 §7.1: a re-pair's escrowed key, not yet proven on the ring.
    struct Pending: Decodable {
        let fingerprint: String
        let device: String?
        let set_at_ms: UInt64?
    }
    let escrowed: Bool?
    let fingerprint: String?
    let verified: Bool?
    let confirmed_copies: Int
    let pending: Pending?
}

/// The fields of amendment 29 §7.1 and PKG-7's two are optional: a server from before them sends none.
private struct RingWire: Decodable {
    struct LastUpload: Decodable {
        let at_ms: UInt64
        let device: String?
        let records: Int?
    }
    let serial: String
    let state: String
    let cutover_utc_ms: UInt64?
    let resume_cursor_ms: UInt64
    let records_total: UInt64
    let key: KeyWire
    let hardware_id: String?
    let reset_at_ms: UInt64?
    let reset_device: String?
    let repair_device: String?
    let reset_allowed_until_ms: UInt64?
    let reset_allowed_device: String?
    let reset_allowed_to_device: String?
    let last_upload: LastUpload?
    let clean_before_ms: UInt64?
    let server_now_ms: UInt64?

    var info: RingInfo {
        RingInfo(serial: serial, state: state, cutoverUtcMs: cutover_utc_ms, resumeCursorMs: resume_cursor_ms,
                 recordsTotal: records_total, keyEscrowed: key.escrowed, keyFingerprint: key.fingerprint,
                 keyVerified: key.verified, confirmedCopies: key.confirmed_copies, hardwareId: hardware_id,
                 resetAtMs: reset_at_ms, resetDevice: reset_device, repairDevice: repair_device,
                 resetAllowedUntilMs: reset_allowed_until_ms, resetAllowedDevice: reset_allowed_device,
                 resetAllowedToDevice: reset_allowed_to_device,
                 keyPending: key.pending.map { RingInfo.PendingKey(fingerprint: $0.fingerprint, device: $0.device, setAtMs: $0.set_at_ms) },
                 lastUpload: last_upload.map { RingInfo.LastUpload(atMs: $0.at_ms, device: $0.device, records: $0.records) },
                 // A clean time after the server's own clock is none: the server never stores one.
                 cleanBeforeMs: clean_before_ms.flatMap { $0 <= server_now_ms ?? 0 ? $0 : nil }, serverNowMs: server_now_ms)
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

    /// For the answers that hold a token or nothing (the dashboard token, the sync log), and their errors.
    static let smallAnswerBytes = 16 * 1024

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
        await call("GET", "/status", body: nil, expect: 200) { body in
            guard let wire = try? JSONDecoder().decode(StatusWire.self, from: Data(body)), wire.contract == 1
            else { return nil }
            return ServerStatus(role: wire.role, serverTimeMs: wire.server_time_ms, rings: wire.rings.map(\.info),
                                backupLastOkMs: wire.backup.last_ok_at_ms)
        }
    }

    public func ring(serial: String) async throws -> RingInfo? {
        guard Self.isSerial(serial) else { throw Self.refusedLocally }
        let result: ServerCallResult<RingInfo> = await call("GET", "/rings/" + serial, body: nil, expect: 200) {
            Self.ringInfo($0)
        }
        if case .refused(let error) = result, error.status == 404, error.code == "unknown_ring" { return nil }
        return try result.get()
    }

    public func escrowKey(serial: String, keyHex: String) async throws {
        guard Self.isSerial(serial), Self.isLowerHex(keyHex, count: 32) else { throw Self.refusedLocally }
        let body = JSONBody.object([("key_hex", .string(keyHex))])
        try await call("PUT", "/rings/" + serial + "/key", body: body, expect: 204) { _ in () }.get()
    }

    /// `check_only` is sent only when true (amendment 29 §5.6): a server from before it refuses unknown keys
    /// (`_exact_keys`), and the body of a report stays as it was.
    public func markKeyVerified(serial: String, keySha256: String, offlineCopyConfirmed: Bool, checkOnly: Bool = false) async throws {
        guard Self.isSerial(serial), Self.isLowerHex(keySha256, count: 64) else { throw Self.refusedLocally }
        var members: [(String, JSONBody.Value)] = [("key_sha256", .string(keySha256)),
                                                   ("offline_copy_confirmed", .bool(offlineCopyConfirmed))]
        if checkOnly { members.append(("check_only", .bool(true))) }
        let body = JSONBody.object(members)
        try await call("PUT", "/rings/" + serial + "/key/verified", body: body, expect: 204) { _ in () }.get()
    }

    /// `tz` is sent as given (amendment 14 G-4: the caller sanitises it). `start_hint_ms` only when set
    /// (amendment 29 §6.1: the phone never sends null). PKG-7: `clean_before_ms` only when set, and `phone_now_ms` with
    /// it, since the server reads the two together; a server from before them ignores both.
    public func register(serial: String, hardwareId: String?, firmware: String?, bootloader: String?, api: String?,
                         tz: String, utcOffsetSeconds: Int, startHintMs: UInt64? = nil,
                         cleanBeforeMs: UInt64? = nil, phoneNowMs: UInt64) async throws -> RingInfo {
        guard Self.isSerial(serial), [startHintMs, cleanBeforeMs, phoneNowMs].allSatisfy({ $0 ?? 0 <= UInt64(Int.max) }) else {
            throw Self.refusedLocally
        }
        func text(_ value: String?) -> JSONBody.Value { value.map { .string($0) } ?? .null }
        var members: [(String, JSONBody.Value)] = [
            ("hardware_id", text(hardwareId)), ("firmware", text(firmware)), ("bootloader", text(bootloader)),
            ("api", text(api)), ("tz", .string(tz)), ("utc_offset_s", .int(utcOffsetSeconds)),
        ]
        if let startHintMs { members.append(("start_hint_ms", .int(Int(startHintMs)))) }
        if let cleanBeforeMs {
            members += [("clean_before_ms", .int(Int(cleanBeforeMs))), ("phone_now_ms", .int(Int(phoneNowMs)))]
        }
        let body = JSONBody.object(members)
        return try await call("PUT", "/rings/" + serial, body: body, expect: 200) { Self.ringInfo($0) }.get()
    }

    // MARK: The dashboard token

    /// `POST /dashboard-token` (amendment 30 §4): uses the owner's one-time code up for a dashboard token. Not part
    /// of `ServerAPI`: only the dashboard asks, on the owner's tap. It must not be sent again by itself, its answer
    /// changes nothing about the uploads, and the body of its 200 is a credential: read here, never logged.
    public func dashboardToken(code: DashboardCode) async -> ServerCallResult<DashboardToken> {
        let body = JSONBody.object([("code", .string(code.value))])
        return await call("POST", "/dashboard-token", body: body, expect: 200, maxAnswerBytes: Self.smallAnswerBytes) { body in
            struct Wire: Decodable {
                let contract: Int
                let token: String
            }
            guard let wire = try? JSONDecoder().decode(Wire.self, from: Data(body)), wire.contract == 1 else { return nil }
            return DashboardToken(wire.token)
        }
    }

    // MARK: Endpoint 8

    /// `POST /diagnostics` (amendment 31 §4): replaces this phone's sync log on the server. Not part of `ServerAPI`:
    /// only the owner's tap sends it, and its answer changes nothing about the uploads.
    public func sendSyncLog(_ body: [UInt8]) async -> ServerCallResult<Void> {
        await call("POST", "/diagnostics", body: body, type: "text/plain; charset=utf-8", expect: 204,
                   timeoutSeconds: Self.uploadTimeoutSeconds, maxAnswerBytes: Self.smallAnswerBytes) { _ in () }
    }

    // MARK: Endpoint 9

    /// `POST /gesture-recordings` (GEST-1): only the owner's tap sends it, and its answer changes nothing about the uploads.
    public func sendGestureRecording(_ body: [UInt8]) async -> ServerCallResult<Void> {
        await call("POST", "/gesture-recordings", body: body, expect: 204,
                   timeoutSeconds: Self.uploadTimeoutSeconds, maxAnswerBytes: Self.smallAnswerBytes) { _ in () }
    }

    // MARK: Endpoint 10

    /// `POST /health` (HEALTH-1): a window of Apple Health's steps and workouts. Its answer changes nothing about the uploads.
    func sendHealth(_ body: [UInt8]) async -> ServerCallResult<Void> {
        await call("POST", "/health", body: body, expect: 204,
                   timeoutSeconds: Self.uploadTimeoutSeconds, maxAnswerBytes: Self.smallAnswerBytes) { _ in () }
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

    private func call<Value: Sendable>(_ method: String, _ path: String, body: [UInt8]?, type: String = "application/json",
                                       expect: Int, timeoutSeconds: Double = Self.callTimeoutSeconds, maxAnswerBytes: Int? = nil,
                                       parse: ([UInt8]) -> Value?) async -> ServerCallResult<Value> {
        guard let url = address.url(path: Self.pathPrefix + path) else { return .noAnswer(.network) }
        var headers = ["Authorization": token.authorization, "Accept": "application/json"]
        if let body {
            headers["Content-Type"] = type
            headers["Content-Length"] = String(body.count)
        }
        let request = HTTPRequest(method: method, url: url, headers: headers, body: body, timeoutSeconds: timeoutSeconds,
                                  maxAnswerBytes: maxAnswerBytes)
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

// MARK: - One request over a URLSession

/// The answers with a size limit that are arriving, by task. The session's delegate hands on what it hears of each;
/// a task without a limit ends in its completion handler and is not known here.
final class LimitedAnswers: @unchecked Sendable {
    /// As a data task's completion handler.
    typealias Done = @Sendable (Data?, URLResponse?, Error?) -> Void

    private struct Answer {
        let limit: Int
        let done: Done
        var response: URLResponse?
        var body = Data()
        var isTooLarge = false
    }

    private let lock = NSLock()
    private var arriving: [Int: Answer] = [:]

    /// Before the task is resumed.
    func expect(_ task: Int, limit: Int, done: @escaping Done) { lock.withLock { arriving[task] = Answer(limit: limit, done: done) } }

    /// False when the server announces more than the limit: the task must be cancelled. A missing length says nothing,
    /// and a false one is found out as the body arrives.
    func takes(_ response: URLResponse, of task: Int) -> Bool {
        lock.withLock {
            guard var answer = arriving[task] else { return true }
            answer.response = response
            if response.expectedContentLength > Int64(answer.limit) { answer.isTooLarge = true }
            arriving[task] = answer
            return !answer.isTooLarge
        }
    }

    /// False when the body would pass the limit with this chunk, which is not kept: the task must be cancelled.
    func takes(_ chunk: Data, of task: Int) -> Bool {
        lock.withLock {
            guard let room = arriving[task].map({ $0.isTooLarge ? -1 : $0.limit - $0.body.count }) else { return true }
            guard chunk.count <= room else {
                arriving[task]?.isTooLarge = true
                arriving[task]?.body = Data()
                return false
            }
            arriving[task]?.body.append(chunk)
            return true
        }
    }

    /// The task has ended, also by the cancel above.
    func ended(_ task: Int, error: Error?) {
        guard let answer = lock.withLock({ arriving.removeValue(forKey: task) }) else { return }
        answer.done(answer.body, answer.response, answer.isTooLarge ? TransportFailure.tooLarge : error)
    }
}

/// How `PinnedURLSessionTransport` sends one request: apart from it, so that the Linux tests run it too.
enum SessionCall {
    /// `limited`: what the session's delegate hands its tasks' answers to. `takeRefusal`: whether the delegate refused
    /// a challenge of the task.
    static func send(_ request: HTTPRequest, over session: URLSession, limited: LimitedAnswers,
                     takeRefusal: @escaping @Sendable (Int) -> Bool) async -> Result<HTTPResponse, TransportFailure> {
        guard let urlRequest = request.urlRequest() else { return .failure(.network) }   // not https: not sent
        let holder = TaskHolder()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Result<HTTPResponse, TransportFailure>, Never>) in
                let done: LimitedAnswers.Done = { data, response, error in
                    let refused = takeRefusal(holder.identifier)
                    continuation.resume(returning: HTTPResponse.from(data: data, response: response, error: error,
                                                                     challengeRefused: refused))
                }
                guard let limit = request.maxAnswerBytes else {
                    return holder.start(session.dataTask(with: urlRequest, completionHandler: done))
                }
                let task = session.dataTask(with: urlRequest)
                limited.expect(task.taskIdentifier, limit: limit, done: done)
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
        // TLS 1.3, the only version nginx allows (deploy/remote-access/nginx-site.conf.template); with ATS off
        // (project.yml) it stands in for ATS's floor: forward secrecy and AEAD ciphers only.
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv13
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
        await SessionCall.send(request, over: session, limited: delegate.limited) { [delegate] in delegate.takeRefusal(taskIdentifier: $0) }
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
