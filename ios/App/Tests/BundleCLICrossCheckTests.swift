// A real pairing bundle: `python -m backend.src.cli ring add-device --bundle-out` writes it into a scratch
// data directory (CRACKED_OURA_DATA_DIR and HOME under the temporary directory, made-up certificate and
// p12 bytes), the Swift importer imports it, and the server's own Authorization check
// (backend/src/api/auth.py `_device_from_bearer`) accepts the header the Swift client sends.
//
//     RINGCORE_PYTHON=/path/to/backend/venv/bin/python OURARING_BACKEND_ROOT=/path/to/checkout \
//         swift test --filter BundleCLICrossCheckTests
//
// A second test runs that cli.py's own `_base_url` (and Python's `ipaddress`) and the Swift address
// parser over the same few thousand addresses: they must accept and refuse the same ones, and give the
// same text and the same IPv6 address for those they accept.
//
// OURARING_BACKEND_ROOT is a directory holding backend/src/cli.py (default: this repository). The tests are
// skipped when there is no Python, or when that cli.py has no `ring add-device` (or no `_ipv6_ok`). Python runs with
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

    /// Addresses for the parser comparison: every combination of a few schemes, hosts, ports and
    /// suffixes, and strings drawn at random from the characters that matter.
    static func addressCorpus() -> [String] {
        let label63 = String(repeating: "a", count: 63), label64 = String(repeating: "a", count: 64)
        let name253 = Array(repeating: label63, count: 3).joined(separator: ".") + "." + String(repeating: "b", count: 61)
        let name254 = name253 + "c"
        let schemes = ["https://", "HTTPS://", "hTTpS://", "http://", "https:/", "https//", "", "https:///", " https://",
                       "ftp://", "https:://"]
        let hosts = ["h", "ring.example.test", "Ring.Example.TEST", "a-b.c", "a--b", "-a", "a-", "a_b", "a..b", ".a", "a.",
                     "1.2.3.4", "01.2.3.4", "1.2.3", "1.2.3.4.5", "256.1.1.1", "255.255.255.255", "0.0.0.0", "1.2.3.4a",
                     "123", "1e100", "0x7f.1", "1..2.3", label63, label64, "x." + label63, name253, name254,
                     "[::1]", "[::]", "[1::]", "[::1.2.3.4]", "[::ffff:1.2.3.04]", "[::ffff:1.2.3.4]", "[fe80::1%en0]",
                     "[1:2:3:4:5:6:7:8]", "[1:2:3:4:5:6:7:8:9]", "[1:2:3:4:5:6:7::]", "[::1:2:3:4:5:6:7]",
                     "[1:2:3:4:5:6::7:8]", "[1::2::3]", "[:1::2]", "[1::2:]", "[:1:2:3:4:5:6:7:8]", "[12345::]",
                     "[g::1]", "[FE80::ABCD]", "[0000:0:0:0:0:0:0:1]", "[1:2:3:4:5:6:1.2.3.4]",
                     "[1:2:3:4:5:6:7:1.2.3.4]", "[::1.2.3]", "[]", "[::1", "::1", "[1.2.3.4]", "[::1]x", "[[::1]]",
                     "é", "h%20", "a b", "user@h", "", "h\\x", "a/b"]
        let ports = ["", ":443", ":1", ":0", ":65535", ":65536", ":08443", ":", ":abc", ":+1", ":123456", ":99999", ":1:2",
                     ": 1", ":1 "]
        let suffixes = ["", "/", "//", "/x", "?q", "#f", " ", "\t"]
        var corpus: [String] = []
        for scheme in schemes {
            for host in hosts {
                for port in ports { corpus.append(scheme + host + port) }
            }
        }
        for host in hosts {
            for port in ["", ":27443", ":0"] {
                for suffix in suffixes { corpus.append("https://" + host + port + suffix) }
            }
        }
        // Random strings from the characters that matter.
        let alphabet = Array("hs:/[].:0123456789abcdefABCDEF-_@?#% xé\\")
        var state: UInt64 = 0x2545_f491_4f6c_dd1d
        func next(_ bound: Int) -> Int {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return Int(state % UInt64(bound))
        }
        for _ in 0 ..< 4000 {
            let tail = String((0 ..< (1 + next(24))).map { _ in alphabet[next(alphabet.count)] })
            corpus.append([("https://" + tail), ("https://[" + tail), tail][next(3)])
        }
        return corpus
    }

    func testTheAddressRulesAreTheCLIs() throws {
        guard let python = CrossCheck.python() else {
            throw XCTSkip("set RINGCORE_PYTHON to the backend's Python to run the cross-check")
        }
        let root = Self.backendRoot()
        let cli = root.appendingPathComponent("backend/src/cli.py")
        guard let cliText = try? String(contentsOf: cli, encoding: .utf8), cliText.contains("def _ipv6_ok") else {
            throw XCTSkip("\(cli.path) has no `_ipv6_ok`; set OURARING_BACKEND_ROOT to a checkout of main")
        }
        let scratch = try CrossCheck.scratchDirectory("wp6b-url")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let data = scratch.appendingPathComponent("data"), home = scratch.appendingPathComponent("home")
        // GNUPGHOME beside HOME, not in it: gpg takes <HOME>/.gnupg for its default home, whose agent socket is the
        // real one's.
        let gnupg = scratch.appendingPathComponent("gnupg")
        for directory in [data, home, gnupg] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let corpus = Self.addressCorpus()
        let ipv6 = corpus.compactMap { text -> String? in
            guard let open = text.firstIndex(of: "["), let close = text.firstIndex(of: "]"), open < close else { return nil }
            return String(text[text.index(after: open) ..< close])
        }
        let check = """
        import ipaddress, json, sys
        from backend.src import cli
        given = json.loads(sys.stdin.read())
        def url(text):
            try:
                return cli._base_url(text)
            except cli._BundleError:
                return None
        def v6(text):
            if "%" in text:
                return None
            try:
                return ipaddress.IPv6Address(text).packed.hex()
            except ValueError:
                return None
        print(json.dumps({"urls": [url(t) for t in given["urls"]], "v6": [v6(t) for t in given["v6"]]}))
        """
        let input = try JSONSerialization.data(withJSONObject: ["urls": corpus, "v6": ipv6])
        let result = try CrossCheck.run(python, ["-E", "-s", "-B", "-c", check],
                                        environment: ["CRACKED_OURA_DATA_DIR": data.path, "HOME": home.path,
                                                      "GNUPGHOME": gnupg.path, "PATH": "/usr/bin:/bin", "LANG": "C.UTF-8"],
                                        directory: root, input: [UInt8](input))
        XCTAssertEqual(result.status, 0, result.output)
        let line = try XCTUnwrap(result.output.split(separator: "\n").last)
        let answer = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: [Any]])
        let urls = try XCTUnwrap(answer["urls"]), v6 = try XCTUnwrap(answer["v6"])
        XCTAssertEqual(urls.count, corpus.count)
        var accepted = 0, differences: [String] = []
        for (text, expected) in zip(corpus, urls) {
            let python = expected as? String
            let swift = ServerAddress.parse(text)?.baseURL
            if python != nil { accepted += 1 }
            if python != swift { differences.append("\(text.debugDescription): python \(python ?? "-"), swift \(swift ?? "-")") }
        }
        for (text, expected) in zip(ipv6, v6) {
            let swift = IPAddressText.ipv6(Array(text.utf8)[...]).map { hexString($0) }
            if (expected as? String) != swift {
                differences.append("[\(text)]: python \(expected as? String ?? "-"), swift \(swift ?? "-")")
            }
        }
        XCTAssertEqual(differences.count, 0, differences.prefix(20).joined(separator: "\n"))
        // The comparison means something only if both answers occur often.
        XCTAssertGreaterThan(accepted, 400)
        XCTAssertGreaterThan(corpus.count - accepted, 5000)
        XCTAssertGreaterThan(v6.compactMap { $0 as? String }.count, 100)
    }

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
        let gnupg = scratch.appendingPathComponent("gnupg")   // beside HOME, as above
        for directory in [data, home, inputs, out, gnupg] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let environment = ["CRACKED_OURA_DATA_DIR": data.path, "HOME": home.path, "GNUPGHOME": gnupg.path,
                           "PATH": "/usr/bin:/bin", "LANG": "C.UTF-8"]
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
        for _ in 0 ..< 2 {   // the test call, then the same with the credentials read back from the Keychain
            transport.then(json(200, "{\"contract\": 1, \"role\": \"scratch\", \"server_time_ms\": 5, \"rings\": [], "
                + "\"backup\": {\"last_ok_at_ms\": null}}"))
        }
        let identity = FakeIdentity(certificateDER: madeUpCertificate(notAfter: "270115213000Z", seed: 43))
        let backend = InMemoryKeychain(), identities = FakeIdentityKeychain(), pause = PauseClearer()
        let credentials = CredentialStore(keychain: KeychainStore(backend: backend), accounts: backend, identities: identities,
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
        XCTAssertEqual(transport.requests.count, 2)
        let header = try XCTUnwrap(transport.requests.last?.headers["Authorization"])
        XCTAssertTrue(header == "Bearer " + token, "the header built from the stored token")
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
