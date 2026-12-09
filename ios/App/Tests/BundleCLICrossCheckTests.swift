// A real pairing bundle: `python -m backend.src.cli ring add-device --bundle-out` writes it into a scratch
// data directory (CRACKED_OURA_DATA_DIR and HOME under the temporary directory, made-up certificate and
// p12 bytes), the Swift importer imports it, and the server's own Authorization check
// (backend/src/api/auth.py `_device_from_bearer`) accepts the header the Swift client sends.
//
//     RINGCORE_PYTHON=/path/to/backend/venv/bin/python OURARING_BACKEND_ROOT=/path/to/checkout \
//         swift test --filter BundleCLICrossCheckTests
//
// OURARING_BACKEND_ROOT is a directory holding backend/src/cli.py (default: this repository). The test is
// skipped when there is no Python, or when that cli.py has no `ring add-device`. Python runs with
// -E -s -B (no PYTHON* variables, no user site, no bytecode written). Nothing it prints is shown when it
// could hold the token, and the scratch directory is removed.

#if os(Linux) || os(macOS)
import Foundation
import RingCore
import XCTest
@testable import OuraRing

final class BundleCLICrossCheckTests: XCTestCase {
    static func backendRoot() -> URL {
        if let configured = ProcessInfo.processInfo.environment["OURARING_BACKEND_ROOT"], !configured.isEmpty {
            return URL(fileURLWithPath: configured, isDirectory: true)
        }
        return CrossCheck.repo
    }

    /// The output, unless it could hold a token.
    private func shown(_ output: String) -> String { output.contains("cor1_") ? "<output withheld>" : output }

    func testABundleFromTheCLIImports() async throws {
        guard let python = CrossCheck.python() else {
            throw XCTSkip("set RINGCORE_PYTHON to the backend's Python to run the cross-check")
        }
        let root = Self.backendRoot()
        let cli = root.appendingPathComponent("backend/src/cli.py")
        guard let cliText = try? String(contentsOf: cli, encoding: .utf8), cliText.contains("\"add-device\"") else {
            throw XCTSkip("\(cli.path) has no `ring add-device`; set OURARING_BACKEND_ROOT to a checkout that has")
        }

        let scratch = try CrossCheck.scratchDirectory("wp6b-cli")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let data = scratch.appendingPathComponent("data"), home = scratch.appendingPathComponent("home")
        let inputs = scratch.appendingPathComponent("inputs"), out = scratch.appendingPathComponent("out")
        for directory in [data, home, inputs, out] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let environment = ["CRACKED_OURA_DATA_DIR": data.path, "HOME": home.path, "PATH": "/usr/bin:/bin",
                           "LANG": "C.UTF-8"]
        func cliRun(_ arguments: [String], input: [UInt8]? = nil) throws -> (status: Int32, output: String) {
            try CrossCheck.run(python, ["-E", "-s", "-B"] + arguments, environment: environment, directory: root, input: input)
        }

        // Made-up inputs: a certificate-shaped CA in PEM form and p12 bytes that start as DER.
        let caDER = madeUpCertificate(notAfter: "360101000000Z", seed: 42)
        let base64 = Data(caDER).base64EncodedString()
        let lines = stride(from: 0, to: base64.count, by: 64).map { start -> String in
            let from = base64.index(base64.startIndex, offsetBy: start)
            return String(base64[from ..< (base64.index(from, offsetBy: 64, limitedBy: base64.endIndex) ?? base64.endIndex)])
        }
        let pem = "-----BEGIN CERTIFICATE-----\n" + lines.joined(separator: "\n") + "\n-----END CERTIFICATE-----\n"
        let p12: [UInt8] = [0x30, 0x82, 0x02, 0x00] + pattern(512)
        try Data(pem.utf8).write(to: inputs.appendingPathComponent("ca.crt"))
        try Data(p12).write(to: inputs.appendingPathComponent("phone.p12"))
        let bundleURL = out.appendingPathComponent("phone-7.ouraring")

        let role = try cliRun(["-m", "backend.src.cli", "ring", "init-role", "scratch"])
        XCTAssertEqual(role.status, 0, shown(role.output))
        let added = try cliRun(["-m", "backend.src.cli", "ring", "add-device", "phone-7",
                                "--bundle-out", bundleURL.path, "--p12", inputs.appendingPathComponent("phone.p12").path,
                                "--ca", inputs.appendingPathComponent("ca.crt").path,
                                "--url", "https://Ring.Example.Test:27443"])
        XCTAssertEqual(added.status, 0, shown(added.output))
        XCTAssertFalse(added.output.contains("cor1_"), "the CLI does not show the token")

        // The file as the CLI wrote it.
        let attributes = try FileManager.default.attributesOfItem(atPath: bundleURL.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let bundle = try PairingBundleParser.parse(try PairingBundleParser.read(fileAt: bundleURL))
        XCTAssertEqual(bundle.name, "phone-7")
        XCTAssertEqual(bundle.address.baseURL, "https://Ring.Example.Test:27443")
        XCTAssertEqual(bundle.address.host, "ring.example.test")
        XCTAssertEqual(bundle.address.port, 27443)
        XCTAssertEqual(bundle.caDER, caDER)
        XCTAssertEqual(bundle.p12, p12)
        let token = bundle.token.value

        // The import, over fakes of PKCS#12, the owner and the TLS session.
        let transport = ScriptedTransport()
        transport.then(json(200, "{\"contract\": 1, \"role\": \"scratch\", \"server_time_ms\": 5, \"rings\": [], "
            + "\"backup\": {\"last_ok_at_ms\": null}}"))
        let identity = FakeIdentity(certificateDER: madeUpCertificate(notAfter: "270115213000Z", seed: 43))
        let backend = InMemoryKeychain(), identities = FakeIdentityKeychain(), pause = PauseClearer()
        let credentials = CredentialStore(keychain: KeychainStore(backend: backend), identities: identities,
                                          ids: SequenceIDs(), digest: CryptoKitDigest())
        let importer = BundleImporter(pkcs12: FakePKCS12(passphrase: "made-up", identity: identity),
                                      confirmer: FakeConfirmer(true), connections: FakeConnections(transport),
                                      credentials: credentials, uploads: pause,
                                      cleaner: BundleFileCleaner(inboxDirectories: []), log: RecordingLog())
        let outcome = await importer.importBundle(at: bundleURL, passphrase: "made-up")
        XCTAssertEqual(outcome, .imported(host: "ring.example.test:27443", bundleRemoved: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: bundleURL.path))
        let stored = try XCTUnwrap(try credentials.current())
        XCTAssertTrue(stored.token.value == token, "the stored token is the bundle's")
        XCTAssertEqual(stored.caDER, caDER)
        XCTAssertEqual(pause.clears, 1)

        // The server accepts the Authorization header the Swift client sent, for this device; and refuses
        // the same header with one character of the token changed (so the check cannot pass vacuously).
        let header = try XCTUnwrap(transport.requests.first?.headers["Authorization"])
        XCTAssertTrue(header == "Bearer " + token)
        let check = """
        import sys
        from starlette.datastructures import Headers
        from backend.src.api import auth
        value = sys.stdin.read()
        print("ACCEPTED" if auth._device_from_bearer(Headers({"authorization": value})) else "REFUSED")
        """
        let accepted = try cliRun(["-c", check], input: Array(header.utf8))
        XCTAssertEqual(accepted.status, 0, shown(accepted.output))
        XCTAssertEqual(accepted.output.split(separator: "\n").last, "ACCEPTED", shown(accepted.output))
        let last = header.last == "A" ? "B" : "A"
        let altered = try cliRun(["-c", check], input: Array((String(header.dropLast()) + last).utf8))
        XCTAssertEqual(altered.output.split(separator: "\n").last, "REFUSED", shown(altered.output))

        // The device the CLI lists is the one the bundle names.
        let listed = try cliRun(["-m", "backend.src.cli", "ring", "list-devices"])
        XCTAssertEqual(listed.status, 0, shown(listed.output))
        XCTAssertTrue(listed.output.contains("phone-7"), shown(listed.output))
        XCTAssertFalse(listed.output.contains("cor1_"))
    }
}
#endif
