// TLS for the server calls (design v3 G5 "TLS delegate"; B2 import step 4 and the expiry warning).
//
//   Server trust: the bundle's CA is the only anchor (`SecTrustSetAnchorCertificates` plus
//   `SecTrustSetAnchorCertificatesOnly` true), evaluated against the bundle's host name; cancel on failure.
//   Client certificate: answer with the stored identity. Every other challenge is cancelled.
//   `performDefaultHandling` is never used.
//
// Layers:
//
//   AuthChallenge, TLSPolicy    the decision, as a pure function of the challenge and a trust object behind
//                               the `ServerTrustObject` protocol, so that it is tested with a fake trust
//                               evaluation (one that would also accept the system's roots if asked to).
//   DER, CertificateValidity    the leaf certificate's `notAfter`, for the 30-day warning (iOS has no public
//                               API that reads it); ServerCertificateExpiry keeps the server's.
//   SecTrustObject,             the thin real parts, only where Security exists. The delegate answers
//   SecClientIdentity,          challenges at task level only, refuses every redirect, records which tasks
//   PinnedTLSDelegate           it refused a challenge for, and states its Objective-C selectors explicitly.

import Foundation
import RingCore

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

#if canImport(Security)
import Security
#endif

// MARK: - The decision

/// A challenge, reduced to what the policy decides on.
public enum AuthChallenge: Equatable, Sendable {
    case serverTrust(host: String, port: Int)
    case clientCertificate(host: String, port: Int)
    /// Any other method (Basic, Digest, NTLM, Negotiate, default, unknown), or a non-https space.
    case other

    /// The values of `NSURLAuthenticationMethodServerTrust` and `NSURLAuthenticationMethodClientCertificate`.
    /// Were they ever different from Apple's constants, both challenges would read as `.other` and be
    /// cancelled: the failure is closed.
    public static let serverTrustMethod = "NSURLAuthenticationMethodServerTrust"
    public static let clientCertificateMethod = "NSURLAuthenticationMethodClientCertificate"

    /// From a protection space's `authenticationMethod`, `host`, `port` and `protocol`.
    public static func classify(method: String, host: String, port: Int, scheme: String?) -> AuthChallenge {
        guard scheme?.lowercased() == "https" else { return .other }
        switch method {
        case serverTrustMethod: return .serverTrust(host: host, port: port)
        case clientCertificateMethod: return .clientCertificate(host: host, port: port)
        default: return .other
        }
    }
}

public enum ChallengeAnswer: Equatable, Sendable {
    /// `.useCredential` with a credential for the evaluated trust.
    case trustServer
    /// `.useCredential` with the client identity.
    case presentIdentity
    /// `.cancelAuthenticationChallenge`.
    case cancel
}

/// One server trust object, as far as the policy uses it. On Apple platforms each method is one Security
/// call on the challenge's `SecTrust`; each returns false when that call fails.
public protocol ServerTrustObject: AnyObject {
    /// `SecTrustSetPolicies` with `SecPolicyCreateSSL(true, host)`.
    func setSSLPolicy(host: String) -> Bool
    /// `SecTrustSetAnchorCertificates` with exactly these DER certificates.
    func setAnchorCertificates(_ certificates: [[UInt8]]) -> Bool
    /// `SecTrustSetAnchorCertificatesOnly`.
    func setAnchorCertificatesOnly(_ only: Bool) -> Bool
    /// `SecTrustEvaluateWithError`.
    func evaluate() -> Bool
}

/// The rules of G5 for one server: its address and the CA of its bundle.
public struct TLSPolicy: Sendable {
    public let address: ServerAddress
    public let caDER: [UInt8]

    public init(address: ServerAddress, caDER: [UInt8]) {
        self.address = address
        self.caDER = caDER
    }

    /// Server trust: only for the bundle's host and port, and only when the trust object, with the bundle's
    /// CA as its one and only anchor and the bundle's host as the SSL policy's name, evaluates as trusted.
    /// Client certificate: the identity, only to the bundle's host and port. Everything else: cancel.
    public func answer(_ challenge: AuthChallenge, trust: ServerTrustObject?, hasIdentity: Bool) -> ChallengeAnswer {
        switch challenge {
        case let .serverTrust(host, port):
            guard isServer(host: host, port: port), let trust, !caDER.isEmpty,
                  trust.setSSLPolicy(host: address.host),
                  trust.setAnchorCertificates([caDER]),
                  trust.setAnchorCertificatesOnly(true)
            else { return .cancel }
            return trust.evaluate() ? .trustServer : .cancel
        case let .clientCertificate(host, port):
            return hasIdentity && isServer(host: host, port: port) ? .presentIdentity : .cancel
        case .other:
            return .cancel
        }
    }

    func isServer(host: String, port: Int) -> Bool {
        address.matchesHost(host) && port == address.port
    }
}

/// The client identity of a pairing bundle: on Apple platforms a `SecIdentity` that lives in memory or in
/// the Keychain, never in a file.
public protocol ClientIdentity: AnyObject, Sendable {
    /// The DER of the identity's certificate (for its expiry date).
    var certificateDER: [UInt8] { get }
}

// MARK: - The certificate's expiry

/// Just enough DER to walk a certificate: definite lengths of up to four bytes.
enum DER {
    struct Element {
        let tag: UInt8
        let contentStart: Int
        let end: Int
    }

    static func element(_ bytes: [UInt8], at start: Int, limit: Int) -> Element? {
        guard start + 2 <= limit, limit <= bytes.count else { return nil }
        let tag = bytes[start]
        let first = bytes[start + 1]
        var length = 0
        var contentStart = start + 2
        if first < 0x80 {
            length = Int(first)
        } else {
            let count = Int(first & 0x7f)
            guard (1 ... 4).contains(count), contentStart + count <= limit else { return nil }
            for index in 0 ..< count { length = length << 8 | Int(bytes[contentStart + index]) }
            contentStart += count
        }
        guard length <= limit - contentStart else { return nil }
        return Element(tag: tag, contentStart: contentStart, end: contentStart + length)
    }

    /// True when the bytes are exactly one SEQUENCE with a definite length (a certificate's outer form).
    static func isSingleSequence(_ bytes: [UInt8]) -> Bool {
        guard let outer = element(bytes, at: 0, limit: bytes.count) else { return false }
        return outer.tag == 0x30 && outer.end == bytes.count
    }
}

public enum CertificateValidity {
    /// The design's warning window (B2: "The app warns 30 days before the client certificate expires").
    public static let warningMs: UInt64 = 30 * 86_400_000

    /// `notAfter` of an X.509 certificate in Unix milliseconds, or nil when the bytes are not one.
    public static func notAfterMs(certificateDER bytes: [UInt8]) -> UInt64? {
        guard let certificate = DER.element(bytes, at: 0, limit: bytes.count), certificate.tag == 0x30,
              certificate.end == bytes.count,
              let tbs = DER.element(bytes, at: certificate.contentStart, limit: certificate.end), tbs.tag == 0x30
        else { return nil }
        var cursor = tbs.contentStart
        func next() -> DER.Element? {
            guard let element = DER.element(bytes, at: cursor, limit: tbs.end) else { return nil }
            cursor = element.end
            return element
        }
        var field = next()
        if field?.tag == 0xa0 { field = next() }                   // [0] version
        guard field?.tag == 0x02,                                  // serialNumber
              next()?.tag == 0x30,                                 // signature
              next()?.tag == 0x30,                                 // issuer
              let validity = next(), validity.tag == 0x30,
              let notBefore = DER.element(bytes, at: validity.contentStart, limit: validity.end),
              let notAfter = DER.element(bytes, at: notBefore.end, limit: validity.end),
              notAfter.end == validity.end
        else { return nil }
        return time(Array(bytes[notAfter.contentStart ..< notAfter.end]), tag: notAfter.tag)
    }

    /// True when the expiry is known and less than 30 days away, or past.
    public static func expiresSoon(notAfterMs: UInt64?, nowMs: UInt64) -> Bool {
        guard let notAfterMs else { return false }
        return notAfterMs <= nowMs || notAfterMs - nowMs <= warningMs
    }

    /// UTCTime `YYMMDDHHMMSSZ` (years 1950 to 2049) or GeneralizedTime `YYYYMMDDHHMMSSZ`, the two forms
    /// RFC 5280 allows in a certificate.
    static func time(_ text: [UInt8], tag: UInt8) -> UInt64? {
        let digitCount: Int
        switch tag {
        case 0x17: digitCount = 12
        case 0x18: digitCount = 14
        default: return nil
        }
        guard text.count == digitCount + 1, text.last == UInt8(ascii: "Z"),
              text.dropLast().allSatisfy({ (0x30 ... 0x39).contains($0) }) else { return nil }
        let digits = text.dropLast().map { Int($0 - 0x30) }
        func number(_ from: Int, _ count: Int) -> Int { digits[from ..< from + count].reduce(0) { $0 * 10 + $1 } }
        var year: Int
        var at = 0
        if tag == 0x17 {
            year = number(0, 2)
            year += year < 50 ? 2000 : 1900
            at = 2
        } else {
            year = number(0, 4)
            at = 4
        }
        let month = number(at, 2), day = number(at + 2, 2)
        let hour = number(at + 4, 2), minute = number(at + 6, 2), second = number(at + 8, 2)
        guard year >= 1970, (1 ... 12).contains(month), (1 ... daysIn(month: month, year: year)).contains(day),
              hour < 24, minute < 60, second < 60 else { return nil }
        let days = daysFromCivil(year: year, month: month, day: day)
        return UInt64(((days * 24 + hour) * 60 + minute) * 60 + second) * 1000
    }

    static func daysIn(month: Int, year: Int) -> Int {
        switch month {
        case 2: return year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) ? 29 : 28
        case 4, 6, 9, 11: return 30
        default: return 31
        }
    }

    /// Days since 1970-01-01 (H. Hinnant's `days_from_civil`).
    static func daysFromCivil(year: Int, month: Int, day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yearOfEra = y - era * 400
        let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }
}

/// The `notAfter` of the server's certificate at the last connection whose server trust passed (app-sync-3):
/// once it has expired the trust fails, so it is read while it still passes, for the 30-day warning. In memory:
/// after a launch it is known again at the first call that reaches the server.
public final class ServerCertificateExpiry: @unchecked Sendable {
    public static let shared = ServerCertificateExpiry()
    private let lock = NSLock()
    private var ms: UInt64?

    public var notAfterMs: UInt64? { lock.withLock { ms } }

    /// The leaf certificate of a trust that passed; bytes that are not a certificate change nothing.
    public func record(leafDER: [UInt8]) {
        guard let notAfter = CertificateValidity.notAfterMs(certificateDER: leafDER) else { return }
        lock.withLock { ms = notAfter }
    }
}

// MARK: - The real parts (Apple platforms only)

#if canImport(Security)
/// A `SecIdentity` and its certificate. In memory after `SecPKCS12Import`, or read back from the Keychain.
public final class SecClientIdentity: ClientIdentity, @unchecked Sendable {
    public let identity: SecIdentity
    public let certificateDER: [UInt8]

    public init?(identity: SecIdentity) {
        var certificate: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate else { return nil }
        self.identity = identity
        self.certificateDER = [UInt8](SecCertificateCopyData(certificate) as Data)
    }
}

/// The challenge's `SecTrust`, one Security call per method.
final class SecTrustObject: ServerTrustObject {
    private let trust: SecTrust

    init(_ trust: SecTrust) { self.trust = trust }

    func setSSLPolicy(host: String) -> Bool {
        SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString)) == errSecSuccess
    }

    func setAnchorCertificates(_ certificates: [[UInt8]]) -> Bool {
        let made = certificates.compactMap { SecCertificateCreateWithData(nil, Data($0) as CFData) }
        guard made.count == certificates.count, !made.isEmpty else { return false }
        return SecTrustSetAnchorCertificates(trust, made as CFArray) == errSecSuccess
    }

    func setAnchorCertificatesOnly(_ only: Bool) -> Bool {
        SecTrustSetAnchorCertificatesOnly(trust, only) == errSecSuccess
    }

    func evaluate() -> Bool {
        var error: CFError?
        return SecTrustEvaluateWithError(trust, &error)
    }
}

/// The session delegate of `PinnedURLSessionTransport`. It implements the task-level challenge method
/// only, so that every challenge (server trust included) arrives with its task, and it does not implement
/// the session-level one. The selectors are written out, so that a signature that differs between SDKs
/// cannot silently leave a method unconnected; `isWired` checks them at run time.
///
/// The data methods only hand on the answers with a size limit: for a task with a completion handler URLSession does
/// not call them.
public final class PinnedTLSDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let challengeSelector = "URLSession:task:didReceiveChallenge:completionHandler:"
    static let redirectSelector = "URLSession:task:willPerformHTTPRedirection:newRequest:completionHandler:"
    static let dataSelectors = ["URLSession:dataTask:didReceiveResponse:completionHandler:", "URLSession:dataTask:didReceiveData:",
                                "URLSession:task:didCompleteWithError:"]
    static let sessionChallengeSelector = "URLSession:didReceiveChallenge:completionHandler:"

    let limited = LimitedAnswers()
    private let policy: TLSPolicy
    private let identity: SecClientIdentity?
    private let lock = NSLock()
    private var refusedTasks: Set<Int> = []

    init(policy: TLSPolicy, identity: SecClientIdentity?) {
        self.policy = policy
        self.identity = identity
    }

    var isWired: Bool {
        responds(to: NSSelectorFromString(Self.challengeSelector))
            && responds(to: NSSelectorFromString(Self.redirectSelector))
            && Self.dataSelectors.allSatisfy { responds(to: NSSelectorFromString($0)) }
            && !responds(to: NSSelectorFromString(Self.sessionChallengeSelector))
    }

    /// True once, when a challenge of this task was cancelled.
    func takeRefusal(taskIdentifier: Int) -> Bool {
        lock.withLock { refusedTasks.remove(taskIdentifier) != nil }
    }

    @objc(URLSession:task:didReceiveChallenge:completionHandler:)
    public func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                           completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        let kind = AuthChallenge.classify(method: space.authenticationMethod, host: space.host, port: space.port,
                                          scheme: space.protocol)
        let serverTrust = space.serverTrust
        switch policy.answer(kind, trust: serverTrust.map { SecTrustObject($0) }, hasIdentity: identity != nil) {
        case .trustServer:
            if let serverTrust {
                if let leaf = (SecTrustCopyCertificateChain(serverTrust) as? [SecCertificate])?.first {
                    ServerCertificateExpiry.shared.record(leafDER: [UInt8](SecCertificateCopyData(leaf) as Data))
                }
                completionHandler(.useCredential, URLCredential(trust: serverTrust))
                return
            }
        case .presentIdentity:
            if let identity {
                completionHandler(.useCredential,
                                  URLCredential(identity: identity.identity, certificates: nil, persistence: .none))
                return
            }
        case .cancel:
            break
        }
        lock.withLock { _ = refusedTasks.insert(task.taskIdentifier) }
        completionHandler(.cancelAuthenticationChallenge, nil)
    }

    /// No redirect is followed: the token is never sent anywhere but the bundle's server.
    @objc(URLSession:task:willPerformHTTPRedirection:newRequest:completionHandler:)
    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    @objc(URLSession:dataTask:didReceiveResponse:completionHandler:)
    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                           completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        completionHandler(limited.takes(response, of: dataTask.taskIdentifier) ? .allow : .cancel)
    }

    @objc(URLSession:dataTask:didReceiveData:)
    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if !limited.takes(data, of: dataTask.taskIdentifier) { dataTask.cancel() }
    }

    @objc(URLSession:task:didCompleteWithError:)
    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        limited.ended(task.taskIdentifier, error: error)
    }
}
#endif
