// The real Security calls that the other tests fake, run on an iPhone simulator (ios/scripts/mac-check.sh
// --sim-test): the Keychain round trip, the import of a PKCS#12 identity as deploy/remote-access/oura-access.sh
// writes it, the identity in the Keychain, the client certificate's chain to the bundle's CA (`isIssued`), and
// server trust pinned to that CA, and an item only the owner opens (never by asking: nobody is there). The simulator's Keychain is its own, never the Mac's. On macOS and Linux this
// file compiles to nothing, as the code it tests does (`#if canImport(Security) && os(iOS)`).
//
// The fixtures are test-only certificates made once with oura-access.sh's recipe: a CA (RSA 3072, name
// constraint ring.example.test), a server certificate (RSA 2048, SAN ring.example.test, serverAuth, 800
// days), a device certificate (RSA 2048, clientAuth, 730 days) in a 3DES/SHA1 PKCS#12, and a second CA.
// They are valid from 2026-12-10; trust is evaluated at 2027-06-01 so that they never expire here.

#if canImport(Security) && os(iOS)
import Foundation
import LocalAuthentication
import Security
import XCTest
@testable import OuraRing

final class SimulatorSecurityTests: XCTestCase {
    // Names of their own: the app's items (ring-key, server-token, …) are never touched.
    private static let service = "simulator-security-tests"
    private static let otherService = "simulator-security-tests.other"
    private static let label = "simulator-security-tests.identity"

    // What an earlier run that crashed left behind would fail the adds below. Best effort: without the
    // Keychain entitlement (-34018) the round trip says so itself, and the trust test needs no Keychain.
    override func setUpWithError() throws {
        try super.setUpWithError()
        for service in [Self.service, Self.otherService] {
            for account in (try? SecItemAccountListing().accounts(service: service)) ?? [] {
                try? SecItemBackend().delete(service: service, account: account)
            }
        }
        try? SecIdentityKeychain().delete(label: Self.label)
        try? SecProtectedKeychain().deleteAll(service: Self.service)
    }

    func testTheKeychainRoundTrip() throws {
        let keychain = SecItemBackend()
        let account = UUID().uuidString
        defer { try? keychain.delete(service: Self.service, account: account) }
        do {
            try keychain.add(KeychainItem(service: Self.service, account: account, data: [1, 2, 3]))
        } catch KeychainError.status(-34018) { // errSecMissingEntitlement
            return XCTFail("the Keychain needs a signed build (on the simulator: signed to run locally)")
        }
        XCTAssertThrowsError(try keychain.add(KeychainItem(service: Self.service, account: account, data: [9]))) {
            XCTAssertEqual($0 as? KeychainError, .duplicate)
        }
        XCTAssertEqual(try keychain.copy(service: Self.service, account: account), [1, 2, 3])
        try keychain.update(KeychainItem(service: Self.service, account: account, data: [4, 5]))
        XCTAssertEqual(try keychain.copy(service: Self.service, account: account), [4, 5])
        XCTAssertEqual(try SecItemAccountListing().accounts(service: Self.service), [account])
        // Never a synchronizable item.
        XCTAssertThrowsError(try keychain.add(KeychainItem(service: Self.service, account: account + "-sync",
                                                           data: [1], synchronizable: true)))
        try keychain.delete(service: Self.service, account: account)
        XCTAssertNil(try keychain.copy(service: Self.service, account: account))
        XCTAssertThrowsError(try keychain.update(KeychainItem(service: Self.service, account: account, data: [1]))) {
            XCTAssertEqual($0 as? KeychainError, .missing)
        }
        try keychain.delete(service: Self.service, account: account) // what is gone: not an error
        XCTAssertEqual(try SecItemAccountListing().accounts(service: Self.service), [])
    }

    /// Deleting the dashboard's tokens leaves the app's other items: the ring key, the server's token, CA and config.
    /// Ordinary items stand for both, so that this needs no passcode on the simulator.
    func testDeletingAServiceLeavesTheOthers() throws {
        let keychain = SecItemBackend()
        defer {
            for service in [Self.service, Self.otherService] { try? keychain.delete(service: service, account: "a") }
        }
        for service in [Self.service, Self.otherService] {
            try keychain.add(KeychainItem(service: service, account: "a", data: [1, 2, 3]))
        }
        try SecProtectedKeychain().deleteAll(service: Self.service)
        XCTAssertNil(try keychain.copy(service: Self.service, account: "a"))
        XCTAssertEqual(try keychain.copy(service: Self.otherService, account: "a"), [1, 2, 3])
    }

    /// The dashboard token's kind of item: found without asking, and not readable where nobody may be asked. A simulator
    /// may have no passcode, without which there is no such item, or hand it over without asking; the phone's checks
    /// are docs/dev/dashboard-lock-checks.md.
    func testAnItemOfTheOwnerIsNotReadWithoutAsking() throws {
        let keychain = SecProtectedKeychain()
        defer { try? keychain.deleteAll(service: Self.service) }
        XCTAssertFalse(try keychain.contains(service: Self.service, account: "a"))
        do {
            try keychain.add(service: Self.service, account: "a", data: [1, 2, 3])
        } catch KeychainError.status(let status) where status == errSecAuthFailed || status == errSecNotAvailable {
            throw XCTSkip("this simulator keeps no item that needs a passcode (status \(status))")
        }
        XCTAssertTrue(try keychain.contains(service: Self.service, account: "a"))
        XCTAssertFalse(try keychain.contains(service: Self.service, account: "b"))
        let silent = LAContext()
        silent.interactionNotAllowed = true
        var handedOver = false
        do {
            let data = try keychain.read(service: Self.service, account: "a", context: silent)
            handedOver = Self.onSimulator && data == [1, 2, 3]
            XCTAssertTrue(handedOver, "the read was not refused: \(String(describing: data))")
        } catch {
            XCTAssertEqual(error as? KeychainError, .status(errSecInteractionNotAllowed))
        }
        XCTAssertThrowsError(try keychain.add(service: Self.service, account: "a", data: [4])) {
            XCTAssertEqual($0 as? KeychainError, .duplicate)
        }
        try keychain.add(service: Self.service, account: "b", data: [5])
        try keychain.deleteAll(service: Self.service)
        for account in ["a", "b"] { XCTAssertFalse(try keychain.contains(service: Self.service, account: account)) }
        try keychain.deleteAll(service: Self.service) // none left: not an error
        // Last, and only with no failure above: a skip must not hide one.
        if handedOver, (testRun?.totalFailureCount ?? 0) == 0 {
            throw XCTSkip("the simulator handed over a protected item without asking; check 2 on the iPhone decides")
        }
    }

    private static var onSimulator: Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        return false
        #endif
    }

    func testThePKCS12ImportAndTheIdentityKeychain() throws {
        let p12 = try Fixture.bytes(Fixture.deviceP12)
        XCTAssertThrowsError(try SecPKCS12Importer().importIdentity(p12: p12, passphrase: "not-it")) {
            XCTAssertEqual($0 as? PKCS12Error, .wrongPassphrase)
        }
        XCTAssertThrowsError(try SecPKCS12Importer().importIdentity(p12: try Fixture.bytes(Fixture.device),
                                                                    passphrase: Fixture.passphrase))
        let identity = try SecPKCS12Importer().importIdentity(p12: p12, passphrase: Fixture.passphrase)
        XCTAssertEqual(identity.certificateDER, try Fixture.bytes(Fixture.device))

        let keychain = SecIdentityKeychain()
        defer { try? keychain.delete(label: Self.label) }
        try keychain.add(identity, label: Self.label)
        try keychain.add(identity, label: Self.label) // the same again: fine
        XCTAssertTrue(try keychain.allLabels().contains(Self.label))
        XCTAssertEqual(try keychain.identity(label: Self.label)?.certificateDER, try Fixture.bytes(Fixture.device))
        try keychain.delete(label: Self.label)
        XCTAssertNil(try keychain.identity(label: Self.label))
        try keychain.delete(label: Self.label)
    }

    /// ios-app-security-3 on real Security (WP-P review, finding 3): the device certificate as oura-access.sh
    /// issues it (CN device-<name>, no SAN) chains to its CA, whose name constraint permits only the server's
    /// DNS name. If this fails, every genuine bundle is refused at import (`identityNotFromCA`).
    func testTheDeviceCertificateIsIssuedByTheBundlesCA() throws {
        let p12 = try Fixture.bytes(Fixture.deviceP12)
        let identity = try SecPKCS12Importer().importIdentity(p12: p12, passphrase: Fixture.passphrase)
        XCTAssertTrue(SecPKCS12Importer.chains(identity.certificateDER, toCA: try Fixture.bytes(Fixture.ca),
                                               at: Fixture.verifyDate))
    }

    /// A device certificate of another CA, and one that has expired, are refused.
    func testAnotherCAOrAnExpiredDeviceCertificateIsRefused() throws {
        let device = try Fixture.bytes(Fixture.device)
        XCTAssertFalse(SecPKCS12Importer.chains(device, toCA: try Fixture.bytes(Fixture.otherCA), at: Fixture.verifyDate))
        // 2029-01-01: the device certificate ended on 2028-12-09; the CA runs to 2036.
        XCTAssertFalse(SecPKCS12Importer.chains(device, toCA: try Fixture.bytes(Fixture.ca),
                                                at: Date(timeIntervalSince1970: 1_861_920_000)))
        XCTAssertFalse(SecPKCS12Importer.chains(Array("not a certificate".utf8), toCA: try Fixture.bytes(Fixture.ca),
                                                at: Fixture.verifyDate))
    }

    func testServerTrustIsPinnedToTheBundlesCA() throws {
        let server = try XCTUnwrap(SecCertificateCreateWithData(nil, Data(try Fixture.bytes(Fixture.server)) as CFData))
        func answer(ca: String, address: ServerAddress = testAddress) throws -> ChallengeAnswer {
            var made: SecTrust?
            XCTAssertEqual(SecTrustCreateWithCertificates(server, SecPolicyCreateBasicX509(), &made), errSecSuccess)
            let trust = try XCTUnwrap(made)
            XCTAssertEqual(SecTrustSetVerifyDate(trust, Fixture.verifyDate as CFDate), errSecSuccess)
            let policy = TLSPolicy(address: address, caDER: try Fixture.bytes(ca))
            return policy.answer(.serverTrust(host: address.host, port: address.port), trust: SecTrustObject(trust),
                                 hasIdentity: true)
        }
        XCTAssertEqual(try answer(ca: Fixture.ca), .trustServer)
        XCTAssertEqual(try answer(ca: Fixture.otherCA), .cancel)
        // The certificate does not name this host.
        let other = try XCTUnwrap(ServerAddress.parse("https://other.example.test:27443"))
        XCTAssertEqual(try answer(ca: Fixture.ca, address: other), .cancel)
        // The delegate's methods are reachable, so URLSession never falls back to the system's roots.
        let pinned = TLSPolicy(address: testAddress, caDER: try Fixture.bytes(Fixture.ca))
        XCTAssertTrue(PinnedTLSDelegate(policy: pinned, identity: nil).isWired, "a selector is not there: no connection at all, uploads included")
        XCTAssertNotNil(PinnedURLSessionTransport(policy: pinned, identity: nil))
    }
}

private enum Fixture {
    static let passphrase = "simulator-test"
    static let verifyDate = Date(timeIntervalSince1970: 1_811_808_000) // 2027-06-01

    static func bytes(_ base64: String) throws -> [UInt8] {
        [UInt8](try XCTUnwrap(Data(base64Encoded: base64, options: .ignoreUnknownCharacters)))
    }

    // CN "Cracked Oura test CA (ca)"
    static let ca = """
        MIIEYzCCAsugAwIBAgIUfCoy0c04gw85Rynsgm3tP78AsNYwDQYJKoZIhvcNAQELBQAwJDEiMCAGA1UEAwwZQ3JhY2tlZCBP
        dXJhIHRlc3QgQ0EgKGNhKTAeFw0yNjEyMTAwNzI1MzRaFw0zNjEyMDcwNzI1MzRaMCQxIjAgBgNVBAMMGUNyYWNrZWQgT3Vy
        YSB0ZXN0IENBIChjYSkwggGiMA0GCSqGSIb3DQEBAQUAA4IBjwAwggGKAoIBgQDC1X3VO42cUww5dW1Igx0bAQQ8SM8OkFdy
        2yAiQpIZJcs/MNyIjx9M4yMTmHsgnzXyQlJQijv/IptI1NvAJlD+hQjB/rFqdOEf41D1/l4eM24rrTbvZwkFqcno5+RRS+Q0
        qntmXE+wdzk4u0z9Wms7SAb/hgawVB+BEbyrkrwK4COT+itFxsav1N8f/aNwWP36+5cwtGMOubl6EMeOo7DIXyamSmZcJ2Sg
        hPUw010Ge8G5F+Xd8WfajOvEekA/T9Jq52dj+6rPerSpk1Bsvy3a4yYlhgPW9gaJ2frBTjMgsgAs2UvQvt+VzLdTklcX3eCW
        1CUDeAgHomX9gsyD5typQanMMFBGE0Emn+rjj/8qpgslTN5wjSLOxCxSbSu+yr2epxHIRygRSAfql7HputvsqzfrvMLun9HB
        RfCwc+YdfBO3jn/2iYg/jcB9yk3zm76a+Z1DykXsLPcO1Nzc2g/XS3/Ze6lwSLhGhypAUMxPkiL4DB0QOaHQ3d8VdSui2d8C
        AwEAAaOBjDCBiTAfBgNVHSMEGDAWgBQskqNQ8VTGYHD3NbHnaMpxmS59+TASBgNVHRMBAf8ECDAGAQH/AgEAMA4GA1UdDwEB
        /wQEAwIBBjAjBgNVHR4BAf8EGTAXoBUwE4IRcmluZy5leGFtcGxlLnRlc3QwHQYDVR0OBBYEFCySo1DxVMZgcPc1sedoynGZ
        Ln35MA0GCSqGSIb3DQEBCwUAA4IBgQCjz/x+MfpIrhCJTQvglOy6vCLuQCu312riwv88EmCfGzlAwzrvZuTpqvlqinE+qLLJ
        6w0OdkUwvQiEfDq3KWrcwEVhki/P2ohX4wzQ/8F3p2lhN9F55Wr9H0v6LH/bUaOaGyWGbTW5m6/GSyptdcz7eVlT7BscoUiM
        6RMJyGe5x+8gp5pWW0rCqFloj/fZieXQIn5sV3JO7ilOekYhss5TndpmnwMd8AJA1sZFmXCJqxB1Uvsn5JKhRUKYauXztfLX
        l2O72doPNw1jGyaEXaFY94JdrKa5RQ6fT/XtMZMhrMAUGnmm1hSnXIWWihqPasLXrIiG9p7GXDKe4JuL5u2BdZnUCV61rcwl
        GqS590gpf1khyeA7KST8U/HDAVZ93+1vxa7qWFyYMOEMpNkN7hjzVYNmzW9x0NMF9jc2GjvFbkpXPLm5H4vVONN30y2PcrlY
        xrFfRDjcfnyMjWDyX+FAmRXHorSJn4+3zZrDuh7711NiUudBO0B3gpEQAHphhe8=
        """
    // CN "Cracked Oura test CA (other)": the same constraint, another key
    static let otherCA = """
        MIIEaTCCAtGgAwIBAgIUU2hP0OzFazGaXwDh6srp0bTJtaYwDQYJKoZIhvcNAQELBQAwJzElMCMGA1UEAwwcQ3JhY2tlZCBP
        dXJhIHRlc3QgQ0EgKG90aGVyKTAeFw0yNjEyMTAwNzI1MzRaFw0zNjEyMDcwNzI1MzRaMCcxJTAjBgNVBAMMHENyYWNrZWQg
        T3VyYSB0ZXN0IENBIChvdGhlcikwggGiMA0GCSqGSIb3DQEBAQUAA4IBjwAwggGKAoIBgQDMux7bRD+BVA6KagfvEzPC6r3m
        vvEuIyQ7IzWBor+p28Sxftc+ywKojvgv/saMPC4l2OzNAest3M+2FJ+OmcgS0M/aRUEnv61kTamaQYyMxp/m660Px4U6XxXP
        PWxkbXy689U95xSqKHBJuibM34FEyMKTOVOFo157XaQn6tUyp+qQuI94W6p2FakVTFgpaoV5hgO0HnxVpAJQ+sZdT4Zm1YMp
        aR6EdBidka8O1lwGklTAcULmJbh3/axbWF8GUKhq5voj9S9KmZxgqN3+nN6JL2xifWCj3Zpblm5vk+g9H/mtVQa04RVMeSwm
        MOLJZb+UetpgD4m8bskuuZanMRVMss9pec8PkqahfqInWnsso7YTB6bMHeJDkssc4xNOfQnGlYRbekrLkLPGCOu8nk5U4abB
        lBYr8kN4cY233tF7gTSBfWdoqALPTeNz/01T23o6zxvQfdCzjms1T3B9rs+OEQwRvoWWk/Ig7FRofSudVc2jBPOLRFbGs1si
        V2oIrbMCAwEAAaOBjDCBiTAfBgNVHSMEGDAWgBRYp1rQOO3LQEtEZMUVLY0LXtldszASBgNVHRMBAf8ECDAGAQH/AgEAMA4G
        A1UdDwEB/wQEAwIBBjAjBgNVHR4BAf8EGTAXoBUwE4IRcmluZy5leGFtcGxlLnRlc3QwHQYDVR0OBBYEFFinWtA47ctAS0Rk
        xRUtjQte2V2zMA0GCSqGSIb3DQEBCwUAA4IBgQCaIlD3hDznX1FQq7fi/PerS8loB6QaNCBp469ELRV53J/2BbhR0pn/pHhg
        pgZ4eCHszJbfBwVhF24S7uayoWmzlENILiXyAbXIuzNErq3k+TpLc0Z8hWsTbAQSXGby2bJR+jnsvFOuduuKMPcBvb1WHbJB
        FAbQ/JTcxVuJDBI1ZbuiXEEZkfvjVrooDFXaRSq3g3IATU5QWHXyePJecs9MXVely/48dau9wvTDR7ZYA3qCuARk046dOYjj
        /876Hj5rTChOZRSy9ww3+4OXVBtoNwsdHizZPiWglLZhqfZGM364GqcjIxGTOP6A163WfjuuBliijy6z66FkRmsKOEcppTKT
        Jl4p3W6rLLG2Yzm4gzv/IkXS9i+mYxYk+PCjb3a9116HW16xUjdHfDpW1OBZNRT6vktctXCjShhGgTERi2mudOkepOSwBuGM
        xz33wbQsOOAEGCl3ytWD+/2fou+Uh5967//FKzJmF2rcjx3OM+CJRUvhCwCyesbYFKc4t5I=
        """
    // CN and SAN ring.example.test, from ca
    static let server = """
        MIID4zCCAkugAwIBAgIUDfMjCYcTq3zadBTa5l7zz8rYZewwDQYJKoZIhvcNAQELBQAwJDEiMCAGA1UEAwwZQ3JhY2tlZCBP
        dXJhIHRlc3QgQ0EgKGNhKTAeFw0yNjEyMTAwNzI1MzRaFw0yOTAyMTcwNzI1MzRaMBwxGjAYBgNVBAMMEXJpbmcuZXhhbXBs
        ZS50ZXN0MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEA29aX06EkUCDohIEFgU8eLMVPPDSqNrOsdTi5Y9Kmt6rK
        AsWnlZB51vh0sunxjB5LP/UYhhH4pquKyvbO56fm3wc3yBcdiKyrLIRO4gicrhB8LsIhc99A7SBqnc02X6bVswZUQhgQr2JE
        Drus4Et3kushjj4tayikwnSuFbEojsjmlBcvvuUILItHYfkAFnD/p4i+/UXlHUzoBGQz+QufVgQxyJB46/A9zU3GpfbuYp0i
        TEOMf+HJBPeGlpbKCmvdHercMf+A2Q77q2oA8Vh7EDQ9z8MWdix0nezKnrIhQaQ38FuOLdeny2aB6ecXkwnCREJENZK2XDEN
        ceUmrFo6jQIDAQABo4GUMIGRMAwGA1UdEwEB/wQCMAAwDgYDVR0PAQH/BAQDAgWgMBMGA1UdJQQMMAoGCCsGAQUFBwMBMBwG
        A1UdEQQVMBOCEXJpbmcuZXhhbXBsZS50ZXN0MB0GA1UdDgQWBBR402ToO068/yA7Z0uL7qD4Ey8T2jAfBgNVHSMEGDAWgBQs
        kqNQ8VTGYHD3NbHnaMpxmS59+TANBgkqhkiG9w0BAQsFAAOCAYEAt3DN5Oe9Y3d0d3bwKOeqEbHSRm66ulhjP3rUud79xTWB
        uV4IhmgeNkxrwreU4BULjvBOgGEie8SDfxL9jlihSmCO/yp2ISw+raqemiMmHoue1QSNppYkNb4upKrfAxuYPp1gm1cI8+qY
        YGiUeACdOgNqbpauZNrMJBg5mdXVyV9Dr9GLahGpPRTM98IcvUQpI4GytntGeF4Xe9D8WDALG8PBsG+tZ4YwSG4rkxHzvOqV
        sxaPn88d8Vp/IReJ21up/VDOXU+IRHD3N/z5d+sxljNt/fP3obD1i4hH05NJ7WC5oYhhhqfsKmVpNnW32nyawqVfNgi/hDjy
        cPilIBUKS3VFXKzg9co97QDYccG6YmF+EYYgYTKM4036H+cN7JPrciSJ7sL6+X6fCJFU27GUlP2GRlHVTyP0byAoTVhJpjPP
        +CFsajk12EaUSMamPFTK9Cite1CmnRpk20QEB7oSvGnFz7e0LIGrNInDh3u+yW8wejZ5CQIglepRmSvk0yh4
        """
    // CN device-simtest, from ca: the certificate inside deviceP12
    static let device = """
        MIIDwDCCAiigAwIBAgIUDfMjCYcTq3zadBTa5l7zz8rYZe0wDQYJKoZIhvcNAQELBQAwJDEiMCAGA1UEAwwZQ3JhY2tlZCBP
        dXJhIHRlc3QgQ0EgKGNhKTAeFw0yNjEyMTAwNzI1MzRaFw0yODEyMDkwNzI1MzRaMBkxFzAVBgNVBAMMDmRldmljZS1zaW10
        ZXN0MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEArEdXRDMEyhbHqpZ9BLM5XJRRJKyAeyIue1s/QGSXUgPwIU32
        gbvn0YnMNtr4bN6NMEOCV7vxvg/GHo4ozoXNgqf0WUDx2ch6eWkErdZVJcFlBEHXEZlNyfmXN19jnymkvSzRFE2DUXQysIvR
        NDs1CQOD2tkJuUqg1/Gj1+s16hW4YqdZWh5wOtOVUX6wI8ZAxPtZdbPEepVsmaPb7BCOyQ5nn6n8TcOyk1UI59QhgYbRR2Hb
        /LK3Saqse/pFh0Myoyeng5RzK6JLCbDuS/SnJGdc+44cwX3km6sOMby4b9XGYvVi+R8olnuk140BodYvQfJhHTwM/Dcg7qci
        KTQG4wIDAQABo3UwczAMBgNVHRMBAf8EAjAAMA4GA1UdDwEB/wQEAwIFoDATBgNVHSUEDDAKBggrBgEFBQcDAjAdBgNVHQ4E
        FgQUN7uCdtl7/e7VJnn2PrW9GZEhY+gwHwYDVR0jBBgwFoAULJKjUPFUxmBw9zWx52jKcZkuffkwDQYJKoZIhvcNAQELBQAD
        ggGBAC5XJu6inAQO6ah2weTvfCpNeonnLPWFT0Iow9Pu1XMAhWKwUE/aEAGJlrYbK0m9ImP78rzkBdP52BRJ//ghFKANIpGN
        ZDBeFWWIr5hgXBD2xPCliC+By4tQcehEkk6ahaAy0Bmm2WfAU9HNmk2SMkmg0yjD8ASFXlOC7LLXQdDLpE3CUM++JbLlHjOJ
        QCDoYXKKUHNMx697Ne4f71INqYCBLImfz+uOKF5bbFewXJY/imMHbS1gAkQX2I0e/DjJlNmPFq+3p7SyUtdCnfwoVl+VXvwr
        AxWRmFf30lokQdFgVNyAZbDiHTnilYiI4kAcFlbmwEjGdEEeBmU6XLapXatAQZ8vB/zjW4R9semrwf4xZgx6iSxlSmV3I2mA
        i+mbwHH5KCi93ZFHbiUMBATaS7qwlb+RCvfwV0OW2Jir10rDzhUL5MtAwhtGQXtwLb6+Hhpmnv5m7kJhrImqvY86V2e8EsUD
        uAgSrV/UL//1HOMZk2E1oInFKIVIVkPvAxjw9w==
        """
    // device's certificate and key, passphrase "simulator-test", friendly name "Cracked Oura (simtest)"
    static let deviceP12 = """
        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
        XUGbkX/IPvbJzIEJBAgb0OlSiReOtgICCAA=
        """
}
#endif
