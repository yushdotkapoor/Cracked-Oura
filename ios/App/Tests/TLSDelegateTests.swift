// The TLS rules of design v3 G5: the server is trusted only through the bundle's CA, for the bundle's host
// and port; the client certificate goes only to that server; every other challenge is cancelled. The trust
// evaluation is a fake (`FakeTrust`) that, like Security, also trusts the system's roots unless the anchors
// are set "only". The real delegate, `SecTrustObject` and `SecClientIdentity` need a phone.
//
// Also the certificate's expiry (B2: the warning 30 days before the client certificate expires).

import Foundation
import RingCore
import XCTest
@testable import OuraRing

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class TLSDelegateTests: XCTestCase {
    private let bundleCA = madeUpCertificate(notAfter: "360101000000Z", seed: 1)
    private let publicCA = madeUpCertificate(notAfter: "360101000000Z", seed: 2)
    private var policy: TLSPolicy { TLSPolicy(address: testAddress, caDER: bundleCA) }

    // MARK: Server trust

    func testTheBundlesServerIsTrustedThroughTheBundlesCAOnly() {
        let trust = FakeTrust(chainRoot: bundleCA, certificateHosts: ["ring.example.test"])
        XCTAssertEqual(policy.answer(.serverTrust(host: "ring.example.test", port: 27443), trust: trust, hasIdentity: true),
                       .trustServer)
        XCTAssertEqual(trust.calls, [.policy("ring.example.test"), .anchors([bundleCA]), .anchorsOnly(true), .evaluate])
    }

    func testACertificateFromAnotherCAIsRefusedEvenWhenTheSystemTrustsIt() {
        // The server presents a certificate for the right name from a public CA that the system trusts.
        let trust = FakeTrust(chainRoot: publicCA, certificateHosts: ["ring.example.test"], systemRoots: [publicCA])
        XCTAssertEqual(policy.answer(.serverTrust(host: "ring.example.test", port: 27443), trust: trust, hasIdentity: true),
                       .cancel)
        // Control: the same evaluation with the anchors added to the system's roots would have passed, so
        // the refusal above comes from "anchors only", not from the fake.
        let control = FakeTrust(chainRoot: publicCA, certificateHosts: ["ring.example.test"], systemRoots: [publicCA])
        XCTAssertTrue(control.setSSLPolicy(host: "ring.example.test"))
        XCTAssertTrue(control.setAnchorCertificates([bundleCA]))
        XCTAssertTrue(control.evaluate())
    }

    func testTheBundlesCAForAnotherNameIsRefused() {
        let trust = FakeTrust(chainRoot: bundleCA, certificateHosts: ["other.example.test"])
        XCTAssertEqual(policy.answer(.serverTrust(host: "ring.example.test", port: 27443), trust: trust, hasIdentity: true),
                       .cancel)
        XCTAssertEqual(trust.calls.first, .policy("ring.example.test"), "the name checked is the bundle's")
    }

    func testAChallengeFromAnotherHostOrPortIsNotEvaluated() {
        for (host, port) in [("other.example.test", 27443), ("ring.example.test", 443), ("ring.example.test", 27444),
                             ("ring.example.test.", 27443), ("", 27443), ("10.0.0.5", 27443)] {
            let trust = FakeTrust(chainRoot: bundleCA, certificateHosts: [host])
            XCTAssertEqual(policy.answer(.serverTrust(host: host, port: port), trust: trust, hasIdentity: true), .cancel,
                           "\(host):\(port)")
            XCTAssertTrue(trust.calls.isEmpty, "\(host):\(port)")
        }
    }

    func testTheHostIsComparedWithoutCase() {
        let trust = FakeTrust(chainRoot: bundleCA, certificateHosts: ["ring.example.test"])
        XCTAssertEqual(policy.answer(.serverTrust(host: "RING.Example.Test", port: 27443), trust: trust, hasIdentity: false),
                       .trustServer)
        XCTAssertEqual(trust.calls.first, .policy("ring.example.test"))
    }

    func testAnIPv6Server() {
        let address = ServerAddress.parse("https://[fd00::5]:27443")!
        let policy = TLSPolicy(address: address, caDER: bundleCA)
        // Equal by value, whatever the text: case, brackets, zeros written out or compressed elsewhere.
        for host in ["fd00::5", "[fd00::5]", "FD00::5", "fd00:0:0:0:0:0:0:5", "[fd00:0000::0:0005]", "fd00:0::0:5"] {
            let trust = FakeTrust(chainRoot: bundleCA, certificateHosts: ["fd00::5"])
            XCTAssertEqual(policy.answer(.serverTrust(host: host, port: 27443), trust: trust, hasIdentity: false),
                           .trustServer, host)
            XCTAssertEqual(policy.answer(.clientCertificate(host: host, port: 27443), trust: nil, hasIdentity: true),
                           .presentIdentity, host)
        }
        let trust = FakeTrust(chainRoot: bundleCA, certificateHosts: ["fd00::5"])
        XCTAssertEqual(policy.answer(.serverTrust(host: "fd00::6", port: 27443), trust: trust, hasIdentity: false), .cancel)
    }

    func testNoTrustObjectOrAFailedSettingIsACancel() {
        XCTAssertEqual(policy.answer(.serverTrust(host: "ring.example.test", port: 27443), trust: nil, hasIdentity: true),
                       .cancel)
        let trust = FakeTrust(chainRoot: bundleCA, certificateHosts: ["ring.example.test"])
        trust.failSetting = true
        XCTAssertEqual(policy.answer(.serverTrust(host: "ring.example.test", port: 27443), trust: trust, hasIdentity: true),
                       .cancel)
        XCTAssertFalse(trust.calls.contains(.evaluate), "nothing is evaluated after a failed setting")
    }

    func testAnEmptyCAIsNeverAnAnchor() {
        let policy = TLSPolicy(address: testAddress, caDER: [])
        let trust = FakeTrust(chainRoot: [], certificateHosts: ["ring.example.test"])
        XCTAssertEqual(policy.answer(.serverTrust(host: "ring.example.test", port: 27443), trust: trust, hasIdentity: true),
                       .cancel)
        XCTAssertTrue(trust.calls.isEmpty)
    }

    // MARK: Client certificate and other challenges

    func testTheIdentityGoesOnlyToTheBundlesServer() {
        XCTAssertEqual(policy.answer(.clientCertificate(host: "ring.example.test", port: 27443), trust: nil, hasIdentity: true),
                       .presentIdentity)
        XCTAssertEqual(policy.answer(.clientCertificate(host: "Ring.Example.Test", port: 27443), trust: nil, hasIdentity: true),
                       .presentIdentity)
        XCTAssertEqual(policy.answer(.clientCertificate(host: "ring.example.test", port: 27443), trust: nil, hasIdentity: false),
                       .cancel)
        XCTAssertEqual(policy.answer(.clientCertificate(host: "other.example.test", port: 27443), trust: nil, hasIdentity: true),
                       .cancel)
        XCTAssertEqual(policy.answer(.clientCertificate(host: "ring.example.test", port: 443), trust: nil, hasIdentity: true),
                       .cancel)
        let trust = FakeTrust(chainRoot: bundleCA, certificateHosts: ["ring.example.test"])
        XCTAssertEqual(policy.answer(.other, trust: trust, hasIdentity: true), .cancel)
        XCTAssertTrue(trust.calls.isEmpty)
    }

    func testChallengeClassification() {
        let server = AuthChallenge.serverTrustMethod, client = AuthChallenge.clientCertificateMethod
        XCTAssertEqual(AuthChallenge.classify(method: server, host: "h", port: 1, scheme: "https"), .serverTrust(host: "h", port: 1))
        XCTAssertEqual(AuthChallenge.classify(method: server, host: "h", port: 1, scheme: "HTTPS"), .serverTrust(host: "h", port: 1))
        XCTAssertEqual(AuthChallenge.classify(method: client, host: "h", port: 2, scheme: "https"),
                       .clientCertificate(host: "h", port: 2))
        for scheme in ["http", "ftp", "", nil] as [String?] {
            XCTAssertEqual(AuthChallenge.classify(method: server, host: "h", port: 1, scheme: scheme), .other)
            XCTAssertEqual(AuthChallenge.classify(method: client, host: "h", port: 1, scheme: scheme), .other)
        }
        for method in ["NSURLAuthenticationMethodDefault", "NSURLAuthenticationMethodHTTPBasic",
                       "NSURLAuthenticationMethodHTTPDigest", "NSURLAuthenticationMethodHTMLForm",
                       "NSURLAuthenticationMethodNTLM", "NSURLAuthenticationMethodNegotiate", "", "servertrust"] {
            XCTAssertEqual(AuthChallenge.classify(method: method, host: "h", port: 1, scheme: "https"), .other, method)
        }
        #if canImport(Security)
        XCTAssertEqual(AuthChallenge.serverTrustMethod, NSURLAuthenticationMethodServerTrust)
        XCTAssertEqual(AuthChallenge.clientCertificateMethod, NSURLAuthenticationMethodClientCertificate)
        #endif
    }

    // MARK: The certificate's expiry

    func testNotAfterOfMadeUpCertificates() {
        XCTAssertEqual(CertificateValidity.notAfterMs(certificateDER: madeUpCertificate(notAfter: "491231235959Z")),
                       2_524_607_999_000)
        XCTAssertEqual(CertificateValidity.notAfterMs(certificateDER: madeUpCertificate(notAfter: "700101000000Z")), 0)
        XCTAssertEqual(CertificateValidity.notAfterMs(certificateDER: madeUpCertificate(notAfter: "270115213000Z")),
                       1_800_048_600_000)
        XCTAssertEqual(CertificateValidity.notAfterMs(
            certificateDER: madeUpCertificate(notAfter: "20500101000000Z", notAfterUTC: false)), 2_524_608_000_000)
        XCTAssertEqual(CertificateValidity.notAfterMs(
            certificateDER: madeUpCertificate(notAfter: "21060207062816Z", notAfterUTC: false)), 4_294_967_296_000)
        XCTAssertEqual(CertificateValidity.notAfterMs(
            certificateDER: madeUpCertificate(notBefore: "20260101000000Z", notAfter: "99991231235959Z",
                                              notAfterUTC: false)), 253_402_300_799_000)
        // A version 1 certificate has no [0] version field; a long subject needs a long-form length.
        XCTAssertEqual(CertificateValidity.notAfterMs(certificateDER: madeUpCertificate(notAfter: "491231235959Z",
                                                                                      withVersion: false)),
                       2_524_607_999_000)
        XCTAssertEqual(CertificateValidity.notAfterMs(certificateDER: madeUpCertificate(notAfter: "491231235959Z",
                                                                                      subjectPadding: 70_000)),
                       2_524_607_999_000)
    }

    func testCalendarEdges() {
        func at(_ text: String) -> UInt64? { CertificateValidity.time(Array(text.utf8), tag: 0x18) }
        XCTAssertEqual(at("20240229120000Z"), 1_709_208_000_000)
        XCTAssertEqual(at("20000229000000Z"), 951_782_400_000)
        XCTAssertNil(at("20230229000000Z"))
        XCTAssertNil(at("21000229000000Z"))
        XCTAssertNil(at("20240431000000Z"))
        XCTAssertNil(at("20241301000000Z"))
        XCTAssertNil(at("20240001000000Z"))
        XCTAssertNil(at("20240100000000Z"))
        XCTAssertNil(at("20240101240000Z"))
        XCTAssertNil(at("20240101006000Z"))
        XCTAssertNil(at("20240101000060Z"), "no leap second")
        XCTAssertNil(at("19691231235959Z"), "before 1970")
        XCTAssertNil(at("20240101000000"), "no Z")
        XCTAssertNil(at("20240101000000+0100"), "an offset")
        XCTAssertNil(at("20240101000000.5Z"), "a fraction")
        XCTAssertNil(at("2024010100000Z"))
        XCTAssertNil(at("2024-1-01000000Z"))
        XCTAssertNil(at(""))
        XCTAssertNil(CertificateValidity.time(Array("500101000000Z".utf8), tag: 0x17), "UTCTime 50 is 1950")
        XCTAssertEqual(CertificateValidity.time(Array("491231235959Z".utf8), tag: 0x17), 2_524_607_999_000)
        XCTAssertNil(CertificateValidity.time(Array("20240101000000Z".utf8), tag: 0x17), "the wrong length for its tag")
        XCTAssertNil(CertificateValidity.time(Array("240101000000Z".utf8), tag: 0x18))
        XCTAssertNil(CertificateValidity.time(Array("240101000000Z".utf8), tag: 0x13), "not a time tag")
    }

    func testTimesAgreeWithFoundationsCalendar() {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.calendar = Calendar(identifier: .gregorian)
        var state: UInt64 = 0x9e37_79b9_7f4a_7c15
        func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state >> 11
        }
        for _ in 0 ..< 500 {
            let seconds = next() % 253_402_300_800
            let date = Date(timeIntervalSince1970: TimeInterval(seconds))
            formatter.dateFormat = "yyyyMMddHHmmss'Z'"
            XCTAssertEqual(CertificateValidity.time(Array(formatter.string(from: date).utf8), tag: 0x18), seconds * 1000)
            if seconds < 2_524_608_000 {
                formatter.dateFormat = "yyMMddHHmmss'Z'"
                XCTAssertEqual(CertificateValidity.time(Array(formatter.string(from: date).utf8), tag: 0x17), seconds * 1000)
            }
        }
    }

    func testBytesThatAreNotACertificate() {
        let good = madeUpCertificate(notAfter: "491231235959Z")
        XCTAssertNotNil(CertificateValidity.notAfterMs(certificateDER: good))
        var cases: [(String, [UInt8])] = [
            ("empty", []),
            ("one byte", [0x30]),
            ("truncated", Array(good.dropLast())),
            ("a trailing byte", good + [0]),
            ("not a sequence", [0x31] + good.dropFirst()),
            ("an indefinite length", [0x30, 0x80] + good.dropFirst(2)),
            ("a length of five bytes", [0x30, 0x85, 0, 0, 0, 0, 1, 0]),
            ("a length beyond the bytes", [0x30, 0x84, 0x7f, 0xff, 0xff, 0xff, 0x30]),
            ("an empty sequence", [0x30, 0x00]),
            ("a sequence of an empty sequence", [0x30, 0x02, 0x30, 0x00]),
            ("a PEM text", Array("-----BEGIN CERTIFICATE-----".utf8)),
        ]
        // The validity with one time only, and with three.
        let one = derElement(0x17, Array("260101000000Z".utf8))
        cases.append(("validity of one time", certificateWithValidity(derElement(0x30, one))))
        cases.append(("validity of three times", certificateWithValidity(derElement(0x30, one + one + one))))
        cases.append(("validity that is a set", certificateWithValidity(derElement(0x31, one + one))))
        cases.append(("notAfter of another type", certificateWithValidity(derElement(0x30, one
            + derElement(0x13, Array("491231235959Z".utf8))))))
        for (name, bytes) in cases {
            XCTAssertNil(CertificateValidity.notAfterMs(certificateDER: bytes), name)
        }
        XCTAssertTrue(DER.isSingleSequence(good))
        XCTAssertFalse(DER.isSingleSequence(good + good))
        XCTAssertFalse(DER.isSingleSequence(Array(good.dropLast())))
        XCTAssertFalse(DER.isSingleSequence([0x02, 0x01, 0x00]))
    }

    private func certificateWithValidity(_ validity: [UInt8]) -> [UInt8] {
        let tbs = derElement(0xa0, derElement(0x02, [2])) + derElement(0x02, [1]) + derElement(0x30, [0x05, 0x00])
            + derElement(0x30, []) + validity + derElement(0x30, [])
        return derElement(0x30, derElement(0x30, tbs) + derElement(0x30, [0x05, 0x00]) + derElement(0x03, [0]))
    }

    func testTheThirtyDayWarning() {
        let now: UInt64 = 1_800_000_000_000
        let day: UInt64 = 86_400_000
        XCTAssertFalse(CertificateValidity.expiresSoon(notAfterMs: nil, nowMs: now))
        XCTAssertFalse(CertificateValidity.expiresSoon(notAfterMs: now + 31 * day, nowMs: now))
        XCTAssertFalse(CertificateValidity.expiresSoon(notAfterMs: now + 30 * day + 1, nowMs: now))
        XCTAssertTrue(CertificateValidity.expiresSoon(notAfterMs: now + 30 * day, nowMs: now))
        XCTAssertTrue(CertificateValidity.expiresSoon(notAfterMs: now + 1, nowMs: now))
        XCTAssertTrue(CertificateValidity.expiresSoon(notAfterMs: now, nowMs: now))
        XCTAssertTrue(CertificateValidity.expiresSoon(notAfterMs: 0, nowMs: now), "expired")
        XCTAssertFalse(CertificateValidity.expiresSoon(notAfterMs: .max, nowMs: now))
    }

    // MARK: Real certificates (openssl, where it exists)

    #if os(Linux) || os(macOS)
    /// Certificates written by openssl, with a UTCTime and with a GeneralizedTime notAfter, against what
    /// openssl itself prints as their end date. Skipped where there is no openssl. The throwaway key and
    /// certificate live in a temporary directory that is removed; nothing is printed.
    func testNotAfterAgreesWithOpenSSL() throws {
        guard let openssl = CrossCheck.executable("openssl") else { throw XCTSkip("no openssl on PATH") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("wp6b-tls-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "MMM d HH:mm:ss yyyy 'GMT'"
        for (days, tag) in [(400, UInt8(0x17)), (30_000, UInt8(0x18))] {
            let key = directory.appendingPathComponent("key-\(days).pem").path
            let certificate = directory.appendingPathComponent("cert-\(days).der").path
            let made = try CrossCheck.run(openssl, ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", key,
                                              "-out", certificate, "-outform", "DER", "-days", String(days),
                                              "-subj", "/CN=made-up-test"])
            XCTAssertEqual(made.status, 0, "openssl req failed")
            let printed = try CrossCheck.run(openssl, ["x509", "-inform", "DER", "-in", certificate, "-noout", "-enddate"])
            XCTAssertEqual(printed.status, 0)
            let text = printed.output.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "notAfter=", with: "")
                .split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
            let expected = try XCTUnwrap(formatter.date(from: text), text)
            let der = try [UInt8](Data(contentsOf: URL(fileURLWithPath: certificate)))
            XCTAssertEqual(CertificateValidity.notAfterMs(certificateDER: der),
                           UInt64(expected.timeIntervalSince1970) * 1000, "days \(days)")
            XCTAssertTrue(DER.isSingleSequence(der))
            // The time form openssl chose is the one this case is for.
            XCTAssertTrue(der.contains(tag))
        }
    }
    #endif
}
