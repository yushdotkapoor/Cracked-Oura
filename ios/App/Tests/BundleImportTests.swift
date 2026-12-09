// The pairing bundle (design v3 B2): every field of the file, the credentials in the Keychain (with an
// import interrupted at every step), and the import itself over fakes of PKCS#12, the owner's answer and
// the server. SecPKCS12Import and the Keychain identity items need a phone.

import Foundation
import RingCore
import XCTest
@testable import OuraRing

final class BundleImportTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("wp6b-bundle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        if let directory {
            // Give back any permission a test took away, then remove only this test's directory.
            if let enumerator = FileManager.default.enumerator(atPath: directory.path) {
                for case let name as String in enumerator {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o700],
                                                           ofItemAtPath: directory.appendingPathComponent(name).path)
                }
            }
            try FileManager.default.removeItem(at: directory)
        }
    }

    // MARK: The file

    func testTheCLIsBundleIsRead() throws {
        let parts = BundleParts()
        let bundle = try PairingBundleParser.parse(parts.bytes)
        XCTAssertEqual(bundle.name, "phone-1")
        XCTAssertEqual(bundle.address, testAddress)
        XCTAssertEqual(bundle.caDER, parts.caDER)
        XCTAssertEqual(bundle.p12, parts.p12)
        XCTAssertEqual(bundle.token.value, testTokenText)
        // What a bundle shows of itself.
        for shown in ["\(bundle)", String(reflecting: bundle), "\(Mirror(reflecting: bundle).children.count)"] {
            XCTAssertFalse(shown.contains("cor1_"))
            XCTAssertFalse(shown.contains(Data(parts.p12).base64EncodedString().prefix(12)))
        }
        XCTAssertEqual("\(bundle)", "PairingBundle(phone-1, ring.example.test:27443)")
        // Keys in another order, other whitespace, no newline: the same bundle.
        let reordered = "{\"token\":\"\(parts.token)\",\"p12_b64\":\"\(Data(parts.p12).base64EncodedString())\","
            + "\"ca_der_b64\":\"\(Data(parts.caDER).base64EncodedString())\",\r\n\t\"base_url\":"
            + "\"https:\\/\\/ring.example.test:27443\",\"name\":\"phone-1\",\"v\":1}"
        XCTAssertEqual(try PairingBundleParser.parse(Array(reordered.utf8)).caDER, parts.caDER)
    }

    func testEveryKeyIsRequiredOnce() {
        let text = BundleParts().text
        for key in PairingBundleParser.keys {
            let without = removingMember(key, from: text)
            assertRefused(without, .missingKey(key))
        }
        assertRefused(text.replacingOccurrences(of: "{\"v\": 1,", with: "{\"v\": 1, \"v\": 1,"), .duplicateKey)
        assertRefused(text.replacingOccurrences(of: "}\n", with: ", \"token\": \"\(testTokenText)\"}"), .duplicateKey)
        for extra in ["\"x\": 1", "\"V\": 1", "\"token \": \"\"", "\"comment\": \"hello\"", "\"\": 0"] {
            assertRefused(text.replacingOccurrences(of: "{\"v\": 1,", with: "{\(extra), \"v\": 1,"), .unknownKey)
        }
    }

    func testEveryFieldHasItsType() {
        let text = BundleParts().text
        for (from, to, field) in [
            ("\"v\": 1", "\"v\": \"1\"", "v"), ("\"v\": 1", "\"v\": 1.0", "v"), ("\"v\": 1", "\"v\": 1e0", "v"),
            ("\"v\": 1", "\"v\": true", "v"), ("\"v\": 1", "\"v\": null", "v"),
            ("\"v\": 1", "\"v\": 99999999999999999999", "v"),
            ("\"name\": \"phone-1\"", "\"name\": 1", "name"), ("\"name\": \"phone-1\"", "\"name\": null", "name"),
            ("\"base_url\": \"https://ring.example.test:27443\"", "\"base_url\": false", "base_url"),
            ("\"token\": \"\(testTokenText)\"", "\"token\": null", "token"),
        ] {
            assertRefused(text.replacingOccurrences(of: from, with: to), .wrongType(field))
        }
        let caText = Data(BundleParts().caDER).base64EncodedString()
        assertRefused(text.replacingOccurrences(of: "\"\(caText)\"", with: "0"), .wrongType("ca_der_b64"))
    }

    func testTheVersion() {
        let text = BundleParts().text
        for version in ["0", "2", "-1", "10"] {
            assertRefused(text.replacingOccurrences(of: "\"v\": 1", with: "\"v\": \(version)"), .unsupportedVersion)
        }
        assertRefused(text.replacingOccurrences(of: "\"v\": 1", with: "\"v\": 01"), .notJSON)
    }

    func testTheDeviceName() {
        for name in ["a", "0", "phone-1", "abc-def-0123456789", String(repeating: "z", count: 32), "a-"] {
            var parts = BundleParts()
            parts.name = name
            XCTAssertEqual(try PairingBundleParser.parse(parts.bytes).name, name)
        }
        for name in ["", "-a", "A", "Phone", "a_b", "a b", "a.b", String(repeating: "z", count: 33), "\\u00e9",
                     "a\\u0000", "\\n"] {
            var parts = BundleParts()
            parts.name = name
            assertRefused(parts.text, .badName, name)
        }
    }

    func testTheAddress() throws {
        for url in ["http://ring.example.test:27443", "https://ring.example.test/x", "https://ring.example.test:",
                    "https://user@ring.example.test", "https://ring.example.test:0", "https://ring.example.test:65536",
                    "https://ring_example.test", "ftp://ring.example.test", "https://", "", "https://ring.example.test?x",
                    "ring.example.test", "https://ring.example.test:027443"] {
            var parts = BundleParts()
            parts.baseURL = url
            assertRefused(parts.text, .badBaseURL, url)
        }
        // What the CLI accepts, the app accepts (in the form the CLI writes).
        var parts = BundleParts()
        parts.baseURL = "HTTPS://Ring.Example.Test:27443/"
        let address = try PairingBundleParser.parse(parts.bytes).address
        XCTAssertEqual(address.baseURL, "https://Ring.Example.Test:27443")
        XCTAssertEqual(address.host, "ring.example.test")
    }

    func testStrictBase64() {
        let text = BundleParts().text
        let caText = Data(BundleParts().caDER).base64EncodedString()
        func refusedCA(_ replacement: String, file: StaticString = #filePath, line: UInt = #line) {
            assertRefused(text.replacingOccurrences(of: caText, with: replacement), .badBase64("ca_der_b64"),
                          file: file, line: line)
        }
        refusedCA("")
        refusedCA(String(caText.dropLast()))                       // not a multiple of four
        refusedCA("\(caText.prefix(8)) \(caText.dropFirst(8))")      // a space
        refusedCA("\(caText.prefix(8))\\n\(caText.dropFirst(8))")   // an escaped newline
        refusedCA(caText.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_") + "-_-_")
        refusedCA(caText + "====")
        refusedCA("=\(caText.dropFirst())")
        refusedCA("MA=A\(caText.dropFirst(4))")                      // padding inside
        // Padding bits that are not zero: "MB==" would decode to the same byte as "MA==".
        XCTAssertEqual(StrictBase64.decode("MA==", maxBytes: 10), .bytes([0x30]))
        XCTAssertEqual(StrictBase64.decode("MB==", maxBytes: 10), .malformed)
        XCTAssertEqual(StrictBase64.decode("MDA=", maxBytes: 10), .bytes([0x30, 0x30]))
        XCTAssertEqual(StrictBase64.decode("MDB=", maxBytes: 10), .malformed)
        XCTAssertEqual(StrictBase64.decode("MDAw", maxBytes: 10), .bytes([0x30, 0x30, 0x30]))
        XCTAssertEqual(StrictBase64.decode("M===", maxBytes: 10), .malformed)
        // The same as Python's b64encode for every length up to 64 and every byte value.
        for count in 1 ... 64 {
            let bytes = (0 ..< count).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ count) }
            XCTAssertEqual(StrictBase64.decode(Data(bytes).base64EncodedString(), maxBytes: 64), .bytes(bytes))
        }
        XCTAssertEqual(StrictBase64.decode(Data((0 ... 255).map { UInt8($0) }).base64EncodedString(), maxBytes: 256),
                       .bytes((0 ... 255).map { UInt8($0) }))
    }

    func testTheSizeLimits() throws {
        // 1 MiB decoded is the CLI's own limit and is accepted; one byte more is not. A text longer than
        // the longest of 1 MiB is refused before it is decoded.
        var parts = BundleParts()
        parts.p12 = [0x30] + [UInt8](repeating: 0xab, count: PairingBundleParser.maxDecodedBytes - 1)
        XCTAssertEqual(try PairingBundleParser.parse(parts.bytes).p12.count, PairingBundleParser.maxDecodedBytes)
        parts.p12.append(0)
        assertRefused(parts.text, .oversized("p12_b64"))
        var ca = BundleParts()
        ca.caDER = derElement(0x30, [UInt8](repeating: 1, count: PairingBundleParser.maxDecodedBytes))
        assertRefused(ca.text, .oversized("ca_der_b64"))
        XCTAssertEqual(StrictBase64.decode(String(repeating: "A", count: 1_398_108), maxBytes: 1_048_576), .oversized)
        XCTAssertEqual(StrictBase64.decode(String(repeating: "A", count: 1_398_104 + 1), maxBytes: 1_048_576), .oversized)
        // The file itself.
        let huge = [UInt8](repeating: 0x20, count: PairingBundleParser.maxFileBytes + 1)
        XCTAssertThrowsError(try PairingBundleParser.parse(huge)) { XCTAssertEqual($0 as? BundleError, .tooLarge) }
        let url = directory.appendingPathComponent("huge.ouraring")
        try Data(huge).write(to: url)
        XCTAssertThrowsError(try PairingBundleParser.read(fileAt: url)) { XCTAssertEqual($0 as? BundleError, .tooLarge) }
    }

    func testTheDER() {
        var parts = BundleParts()
        parts.caDER = Array("not a certificate".utf8)
        assertRefused(parts.text, .notDER("ca_der_b64"))
        parts.caDER = BundleParts().caDER + BundleParts().caDER
        assertRefused(parts.text, .notDER("ca_der_b64"), "two certificates")
        parts.caDER = Array(BundleParts().caDER.dropLast())
        assertRefused(parts.text, .notDER("ca_der_b64"), "truncated")
        var p12 = BundleParts()
        p12.p12 = [0x31, 0x00]
        assertRefused(p12.text, .notDER("p12_b64"))
    }

    func testTheToken() {
        for token in ["", "cor1_", "cor1_0123abcd_short", "Bearer " + testTokenText, testTokenText + "A",
                      testTokenText.replacingOccurrences(of: "cor1", with: "cor2"), testTokenText.uppercased()] {
            var parts = BundleParts()
            parts.token = token
            assertRefused(parts.text, .badToken)
        }
    }

    func testTextThatIsNotOneFlatObject() {
        let text = BundleParts().text
        let cases: [(String, String)] = [
            ("empty", ""), ("spaces", "   "), ("an array", "[" + text + "]"), ("a byte-order mark", "\u{FEFF}" + text),
            ("trailing bytes", text + "x"), ("two objects", text + text), ("a trailing comma", text.replacingOccurrences(of: "}\n", with: ",}")),
            ("single quotes", text.replacingOccurrences(of: "\"v\"", with: "'v'")),
            ("a comment", "// bundle\n" + text), ("unquoted key", text.replacingOccurrences(of: "\"v\":", with: "v:")),
            ("a nested object", text.replacingOccurrences(of: "\"v\": 1", with: "\"v\": {\"a\": 1}")),
            ("a nested array", text.replacingOccurrences(of: "\"v\": 1", with: "\"v\": [1]")),
            ("NaN", text.replacingOccurrences(of: "\"v\": 1", with: "\"v\": NaN")),
            ("a raw tab in a string", text.replacingOccurrences(of: "phone-1", with: "phone\t1")),
            ("a raw non-ASCII byte", text.replacingOccurrences(of: "phone-1", with: "phöne")),
            ("a lone surrogate", text.replacingOccurrences(of: "phone-1", with: "\\ud800")),
            ("a lone low surrogate", text.replacingOccurrences(of: "phone-1", with: "\\udc00")),
            ("a bad escape", text.replacingOccurrences(of: "phone-1", with: "\\x41")),
            ("a short escape", text.replacingOccurrences(of: "phone-1", with: "\\u00e")),
            ("unterminated", String(text.dropLast(3))),
            ("tru", text.replacingOccurrences(of: "\"v\": 1", with: "\"v\": tru")),
            ("a plus sign", text.replacingOccurrences(of: "\"v\": 1", with: "\"v\": +1")),
            ("a bare minus", text.replacingOccurrences(of: "\"v\": 1", with: "\"v\": -")),
            ("an empty fraction", text.replacingOccurrences(of: "\"v\": 1", with: "\"v\": 1.")),
        ]
        for (name, bytes) in cases {
            assertRefused(bytes, .notJSON, name)
        }
        assertRefused("{}", .missingKey("v"))
        // Invalid UTF-8 (a raw byte over 0x7f) is refused before anything else.
        XCTAssertThrowsError(try PairingBundleParser.parse(Array(text.utf8) + [0xff])) {
            XCTAssertEqual($0 as? BundleError, .notJSON)
        }
    }

    func testOnlyARegularFileIsRead() throws {
        let file = directory.appendingPathComponent("a.ouraring")
        try Data(BundleParts().bytes).write(to: file)
        XCTAssertEqual(try PairingBundleParser.read(fileAt: file), BundleParts().bytes)
        let link = directory.appendingPathComponent("link.ouraring")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try PairingBundleParser.read(fileAt: link)) { XCTAssertEqual($0 as? BundleError, .unreadable) }
        XCTAssertThrowsError(try PairingBundleParser.read(fileAt: directory)) { XCTAssertEqual($0 as? BundleError, .unreadable) }
        XCTAssertThrowsError(try PairingBundleParser.read(fileAt: directory.appendingPathComponent("missing"))) {
            XCTAssertEqual($0 as? BundleError, .unreadable)
        }
    }

    func testErrorsNameFieldsNeverContent() {
        var parts = BundleParts()
        parts.token = testTokenText + "x"
        parts.name = "phone-1"
        do {
            _ = try PairingBundleParser.parse(parts.bytes)
            XCTFail("accepted")
        } catch {
            let shown = "\(error) \(String(reflecting: error))"
            XCTAssertFalse(shown.contains("cor1_"))
            XCTAssertFalse(shown.contains(Data(parts.p12).base64EncodedString().prefix(12)))
        }
    }

    // MARK: The credentials

    private struct Store {
        let backend: FailingKeychain
        let identities: FakeIdentityKeychain
        let store: CredentialStore
    }

    private func makeStore(ids: [String] = []) -> Store {
        let backend = FailingKeychain()
        let identities = FakeIdentityKeychain()
        let store = CredentialStore(keychain: KeychainStore(backend: backend), identities: identities, ids: SequenceIDs(ids),
                                    digest: CryptoKitDigest())
        return Store(backend: backend, identities: identities, store: store)
    }

    private func bundle(_ parts: BundleParts = BundleParts()) -> PairingBundle { try! PairingBundleParser.parse(parts.bytes) }

    private func label(_ identity: FakeIdentity) -> String {
        CredentialStore.identityLabelPrefix + hexString(CryptoKitDigest().sha256(identity.certificateDER))
    }

    private func installAndConfirm(_ s: Store, _ parts: BundleParts = BundleParts(), identity: ClientIdentity,
                                   certificateNotAfterMs: UInt64? = nil) throws {
        try s.store.install(bundle(parts), identity: identity, certificateNotAfterMs: certificateNotAfterMs)
        try s.store.confirmCandidate()
    }

    private func names(_ s: Store) -> Set<String> { Set(s.backend.inner.stored.map { "\($0.service)/\($0.account)" }) }

    private func generationItems(_ n: Int) -> Set<String> {
        let generation = String(format: "00000000-0000-4000-8000-%012x", n)
        return ["server-token/\(generation)", "server-ca/\(generation)", "server-config/current"]
    }

    func testInstallWritesACandidateThatConfirmPutsInForce() throws {
        let s = makeStore()
        XCTAssertNil(try s.store.current())
        XCTAssertNil(try s.store.candidate())
        let identity = FakeIdentity(certificateDER: madeUpCertificate(notAfter: "270115213000Z", seed: 9))
        try s.store.install(bundle(), identity: identity, certificateNotAfterMs: 1_800_048_600_000)
        XCTAssertNil(try s.store.current(), "nothing is in force before the confirm")
        let candidate = try XCTUnwrap(try s.store.candidate())
        XCTAssertEqual(candidate.deviceName, "phone-1")
        XCTAssertEqual(candidate.address, testAddress)
        XCTAssertEqual(candidate.caDER, BundleParts().caDER)
        XCTAssertEqual(candidate.token.value, testTokenText)
        XCTAssertTrue(candidate.identity === identity)
        XCTAssertEqual(candidate.certificateNotAfterMs, 1_800_048_600_000)

        try s.store.confirmCandidate()
        let current = try XCTUnwrap(try s.store.current())
        XCTAssertEqual(current.deviceName, "phone-1")
        XCTAssertEqual(current.token.value, testTokenText)
        XCTAssertTrue(current.identity === identity)
        XCTAssertNil(try s.store.candidate())
        XCTAssertEqual(s.identities.labels, [label(identity)])

        // Exactly three generic passwords, all this-device-only and not synchronised; the token only in
        // its own item; the p12 nowhere.
        XCTAssertEqual(names(s), generationItems(1))
        let items = s.backend.inner.stored
        XCTAssertTrue(items.allSatisfy { $0.accessibility == .afterFirstUnlockThisDeviceOnly && !$0.synchronizable })
        let p12 = BundleParts().p12
        for item in items {
            XCTAssertFalse(bytesContain(item.data, p12.prefix(64)), item.service)
            XCTAssertEqual(bytesContain(item.data, Array(testTokenText.utf8)), item.service == "server-token", item.service)
        }
        XCTAssertThrowsError(try s.store.confirmCandidate(), "nothing left to confirm") {
            XCTAssertEqual($0 as? CredentialError, .incomplete)
        }
    }

    func testADiscardedCandidateLeavesThePreviousCredentialsInForce() throws {
        let s = makeStore()
        let first = FakeIdentity(certificateDER: madeUpCertificate(notAfter: "270115213000Z", seed: 1))
        try installAndConfirm(s, identity: first)
        var parts = BundleParts()
        parts.name = "phone-2"
        try s.store.install(bundle(parts), identity: FakeIdentity(certificateDER: madeUpCertificate(notAfter: "280115213000Z", seed: 2)),
                            certificateNotAfterMs: nil)
        try s.store.discardCandidate()
        XCTAssertEqual(try s.store.current()?.deviceName, "phone-1")
        XCTAssertTrue(try s.store.current()?.identity === first)
        XCTAssertNil(try s.store.candidate())
        XCTAssertEqual(names(s), generationItems(1))
        XCTAssertEqual(s.identities.labels, [label(first)])

        // Discarding a candidate of the same identity keeps the identity in force.
        try s.store.install(bundle(), identity: first, certificateNotAfterMs: nil)
        try s.store.discardCandidate()
        XCTAssertTrue(try s.store.current()?.identity === first)
        XCTAssertEqual(s.identities.labels, [label(first)])
        XCTAssertEqual(names(s), generationItems(1))
    }

    func testANewBundleReplacesTheOldOne() throws {
        let s = makeStore()
        let first = FakeIdentity(certificateDER: madeUpCertificate(notAfter: "270115213000Z", seed: 1))
        let second = FakeIdentity(certificateDER: madeUpCertificate(notAfter: "280115213000Z", seed: 2))
        try installAndConfirm(s, identity: first)
        var parts = BundleParts()
        parts.name = "phone-2"
        parts.baseURL = "https://[fd00::5]:443"
        parts.token = "cor1_89abcdef_" + String(repeating: "B", count: 43)
        try installAndConfirm(s, parts, identity: second, certificateNotAfterMs: 5)
        let current = try XCTUnwrap(try s.store.current())
        XCTAssertEqual(current.deviceName, "phone-2")
        XCTAssertEqual(current.address.host, "fd00::5")
        XCTAssertEqual(current.token.value, parts.token)
        XCTAssertTrue(current.identity === second)
        XCTAssertEqual(s.identities.labels, [label(second)], "the old identity is removed")
        XCTAssertEqual(names(s), generationItems(2))
    }

    func testTheSameBundleTwiceKeepsItsIdentity() throws {
        let s = makeStore()
        let identity = FakeIdentity(certificateDER: madeUpCertificate(notAfter: "270115213000Z", seed: 1))
        try installAndConfirm(s, identity: identity)
        try installAndConfirm(s, identity: identity)
        XCTAssertEqual(s.identities.labels, [label(identity)])
        XCTAssertTrue(try s.store.current()?.identity === identity)
        XCTAssertEqual(names(s), generationItems(2))
    }

    func testAMalformedCurrentRecordDoesNotBlockANewBundle() throws {
        for garbage in ["{}", "not json", "{\"v\": 1, \"generation\": \"../x\"}", ""] {
            let s = makeStore()
            s.backend.inner.plant(KeychainItem(service: "server-config", account: "current", data: Array(garbage.utf8)))
            XCTAssertThrowsError(try s.store.current())
            let identity = FakeIdentity(certificateDER: madeUpCertificate(notAfter: "270115213000Z", seed: 1))
            try installAndConfirm(s, identity: identity)
            XCTAssertEqual(try s.store.current()?.deviceName, "phone-1", garbage)
            XCTAssertEqual(names(s), generationItems(1), garbage)
        }
    }

    /// An install and its confirm, or an install and its discard, stopped at every change they make (a
    /// crash or a Keychain error there). Whatever is in force is always a complete set; nothing replaces
    /// the previous credentials before the confirm; after `finishInterruptedImport` (the next launch)
    /// nothing is left but the set in force.
    func testAnImportStoppedAtEveryStep() throws {
        let old = FakeIdentity(certificateDER: madeUpCertificate(notAfter: "270115213000Z", seed: 1))
        let new = FakeIdentity(certificateDER: madeUpCertificate(notAfter: "280115213000Z", seed: 2))
        var newParts = BundleParts()
        newParts.name = "phone-new"
        var runsToTheEnd = 0, decisionsSeen = 0
        for withPrevious in [false, true] {
            for confirming in [true, false] {
                var step = 1
                while step < 40 {
                    let s = makeStore()
                    if withPrevious { try installAndConfirm(s, identity: old) }
                    let start = s.backend.changeCount
                    s.backend.failAt = start + step
                    var installFailed = false, secondFailed = false
                    do {
                        try s.store.install(bundle(newParts), identity: new, certificateNotAfterMs: nil)
                    } catch {
                        installFailed = true
                    }
                    if !installFailed {
                        do {
                            try confirming ? s.store.confirmCandidate() : s.store.discardCandidate()
                        } catch {
                            secondFailed = true
                        }
                    }
                    let reached = s.backend.changeCount >= s.backend.failAt!
                    s.backend.failAt = nil
                    let context = "previous \(withPrevious), \(confirming ? "confirm" : "discard"), step \(step)"
                    let oldName: String? = withPrevious ? "phone-1" : nil

                    // In force now: a complete set, the old one unless the confirm got as far as writing it.
                    let inForce = try s.store.current()
                    XCTAssertTrue(inForce?.deviceName == oldName || (confirming && inForce?.deviceName == "phone-new"),
                                  context)
                    if let inForce { XCTAssertTrue(inForce.identity === (inForce.deviceName == "phone-1" ? old : new), context) }

                    // The next launch: the confirm completes once it recorded its decision; anything else
                    // is undone.
                    let pending = try s.backend.inner.copy(service: "server-config", account: "pending")
                    let decided = String(decoding: pending ?? [], as: UTF8.self).contains("\"confirmed\":true")
                    if decided { decisionsSeen += 1 }
                    try s.store.finishInterruptedImport()
                    let expected = decided || (confirming && !installFailed && !secondFailed) ? "phone-new" : oldName
                    let after = try s.store.current()
                    XCTAssertEqual(after?.deviceName, expected, context)
                    XCTAssertNil(try s.store.candidate(), context)
                    if let after {
                        let generation = withPrevious && after.deviceName == "phone-1" ? 1 : (withPrevious ? 2 : 1)
                        XCTAssertEqual(names(s), generationItems(generation), context)
                        XCTAssertEqual(s.identities.labels, [label(after.deviceName == "phone-1" ? old : new)], context)
                    } else {
                        XCTAssertEqual(names(s), [], context)
                        XCTAssertEqual(s.identities.labels, [], context)
                    }
                    if !reached {
                        // The failure point is past the last change: both steps ran to the end.
                        XCTAssertFalse(installFailed || secondFailed, context)
                        runsToTheEnd += 1
                        break
                    }
                    step += 1
                }
                XCTAssertLessThan(step, 40, "a bounded number of changes")
            }
        }
        XCTAssertEqual(runsToTheEnd, 4)
        XCTAssertGreaterThan(decisionsSeen, 0, "some runs stopped after the confirm recorded its decision")
    }

    func testAnIdentityTheKeychainRefusesStoresNothing() throws {
        let s = makeStore()
        let old = FakeIdentity(certificateDER: madeUpCertificate(notAfter: "270115213000Z", seed: 1))
        try installAndConfirm(s, identity: old)
        s.identities.failAdd = true
        var parts = BundleParts()
        parts.name = "phone-new"
        XCTAssertThrowsError(try s.store.install(bundle(parts),
                                                 identity: FakeIdentity(certificateDER: madeUpCertificate(notAfter: "280115213000Z", seed: 2)),
                                                 certificateNotAfterMs: nil))
        s.identities.failAdd = false
        XCTAssertEqual(try s.store.current()?.deviceName, "phone-1")
        try s.store.finishInterruptedImport()
        XCTAssertEqual(names(s), generationItems(1))
        XCTAssertEqual(s.identities.labels, [label(old)])
    }

    func testAnIdentityAddedButNotFoundDoesNotReadBack() throws {
        let s = makeStore()
        s.identities.loseAdds = true
        try s.store.install(bundle(), identity: FakeIdentity(certificateDER: [0x30, 0]), certificateNotAfterMs: nil)
        XCTAssertThrowsError(try s.store.candidate()) { XCTAssertEqual($0 as? CredentialError, .incomplete) }
    }

    func testIncompleteOrUnreadableCredentials() throws {
        let s = makeStore()
        let identity = FakeIdentity(certificateDER: madeUpCertificate(notAfter: "270115213000Z", seed: 1))
        try installAndConfirm(s, identity: identity)
        try s.backend.inner.delete(service: "server-token", account: "00000000-0000-4000-8000-000000000001")
        XCTAssertThrowsError(try s.store.current()) { XCTAssertEqual($0 as? CredentialError, .incomplete) }

        let t = makeStore()
        t.backend.inner.plant(KeychainItem(service: "server-config", account: "current", data: Array("{}".utf8)))
        XCTAssertThrowsError(try t.store.current()) { XCTAssertEqual($0 as? CredentialError, .incomplete) }

        let u = makeStore()
        try installAndConfirm(u, identity: identity)
        try u.identities.delete(label: label(identity))
        XCTAssertThrowsError(try u.store.current()) { XCTAssertEqual($0 as? CredentialError, .incomplete) }

        // A Keychain that cannot be read (before the first unlock) is an error, not "no bundle".
        let v = makeStore()
        try installAndConfirm(v, identity: identity)
        v.backend.inner.failWith = .status(-25308)
        XCTAssertThrowsError(try v.store.current()) { XCTAssertEqual($0 as? KeychainError, .status(-25308)) }
    }

    func testAGenerationThatIsNotAUUIDIsRefused() {
        for id in ["", "not-a-uuid", "00000000-0000-4000-8000-00000000000A", "../../x", "00000000000040008000000000000001"] {
            let s = makeStore(ids: [id])
            XCTAssertThrowsError(try s.store.install(bundle(), identity: FakeIdentity(certificateDER: [0x30, 0]),
                                                     certificateNotAfterMs: nil)) {
                XCTAssertEqual($0 as? CredentialError, .badGeneration)
            }
            XCTAssertTrue(s.backend.inner.stored.isEmpty)
        }
    }

    func testCredentialsShowNoSecret() throws {
        let s = makeStore()
        try installAndConfirm(s, identity: FakeIdentity(certificateDER: [0x30, 0]))
        let current = try XCTUnwrap(try s.store.current())
        for shown in ["\(current)", String(reflecting: current), "\(current.token)", String(reflecting: current.token)] {
            XCTAssertFalse(shown.contains("cor1_"), shown)
        }
    }

    func testTheStoredCredentialsWarnThirtyDaysBeforeTheCertificateExpires() {
        let day: UInt64 = 86_400_000
        let identity = FakeIdentity(certificateDER: madeUpCertificate(notAfter: "270115213000Z"))
        let credentials = ServerCredentials(deviceName: "phone", address: testAddress, caDER: BundleParts().caDER,
                                            token: testToken, identity: identity,
                                            certificateNotAfterMs: CertificateValidity.notAfterMs(
                                                certificateDER: identity.certificateDER))
        XCTAssertFalse(credentials.certificateExpiresSoon(nowMs: 1_800_048_600_000 - 31 * day))
        XCTAssertTrue(credentials.certificateExpiresSoon(nowMs: 1_800_048_600_000 - 29 * day))
        XCTAssertEqual("\(credentials)", "ServerCredentials(phone, ring.example.test:27443)")
    }

    // MARK: The import

    private struct Importer {
        let importer: BundleImporter
        let transport: ScriptedTransport
        let confirmer: FakeConfirmer
        let connections: FakeConnections
        let store: Store
        let pause: PauseClearer
        let log: RecordingLog
    }

    private let identity = FakeIdentity(certificateDER: madeUpCertificate(notAfter: "270115213000Z", seed: 3))
    private let statusBody = "{\"contract\": 1, \"role\": \"live\", \"server_time_ms\": 5, \"rings\": [], "
        + "\"backup\": {\"last_ok_at_ms\": null}}"

    private func makeImporter(confirm: Bool = true, pkcs12Failure: PKCS12Error? = nil, noTransport: Bool = false,
                              inbox: [URL] = []) -> Importer {
        let transport = ScriptedTransport()
        let confirmer = FakeConfirmer(confirm)
        let connections = FakeConnections(noTransport ? nil : transport)
        let store = makeStore()
        let pause = PauseClearer()
        let log = RecordingLog()
        let importer = BundleImporter(
            pkcs12: FakePKCS12(passphrase: "correct horse", identity: identity, failure: pkcs12Failure),
            confirmer: confirmer, connections: connections, credentials: store.store, uploads: pause,
            cleaner: BundleFileCleaner(inboxDirectories: inbox), log: log)
        return Importer(importer: importer, transport: transport, confirmer: confirmer, connections: connections,
                        store: store, pause: pause, log: log)
    }

    private func writeBundle(_ parts: BundleParts = BundleParts(), name: String = "phone.ouraring") throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(parts.bytes).write(to: url)
        return url
    }

    func testASuccessfulImport() async throws {
        let inbox = directory.appendingPathComponent("Inbox", isDirectory: true)
        let pickerInbox = directory.appendingPathComponent("org.crackedoura.ring-Inbox", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: pickerInbox, withIntermediateDirectories: false)
        let url = try writeBundle()
        try Data(BundleParts().bytes).write(to: inbox.appendingPathComponent("phone-1.ouraring"))
        try Data(BundleParts().bytes).write(to: pickerInbox.appendingPathComponent("phone-1 2.OURARING"))
        try Data("keep".utf8).write(to: inbox.appendingPathComponent("notes.txt"))
        try FileManager.default.createDirectory(at: inbox.appendingPathComponent("folder.ouraring"),
                                                withIntermediateDirectories: false)
        let outside = directory.appendingPathComponent("outside.ouraring")
        try Data("x".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: inbox.appendingPathComponent("link.ouraring"), withDestinationURL: outside)

        let i = makeImporter(inbox: [inbox, pickerInbox])
        i.transport.then(json(200, statusBody))
        i.transport.then(json(200, statusBody))
        let outcome = await i.importer.importBundle(at: url, passphrase: "correct horse")
        XCTAssertEqual(outcome, .imported(host: "ring.example.test:27443", bundleRemoved: true))

        // The owner was asked about the host; the test call went to it, pinned to the bundle's CA, with
        // the bundle's identity and token; then once more with the same, as read back from the Keychain.
        XCTAssertEqual(i.confirmer.hosts, ["ring.example.test:27443"])
        XCTAssertEqual(i.connections.made.count, 2)
        for made in i.connections.made {
            XCTAssertEqual(made.address, testAddress)
            XCTAssertEqual(made.caDER, BundleParts().caDER)
            XCTAssertEqual(made.certificate, identity.certificateDER)
        }
        XCTAssertEqual(i.transport.requests.count, 2)
        for request in i.transport.requests {
            XCTAssertEqual(request.method, "GET")
            XCTAssertEqual(request.url.absoluteString, "https://ring.example.test:27443/api/ring/v1/status")
            XCTAssertEqual(request.headers["Authorization"], "Bearer " + testTokenText)
        }

        // Stored, the upload pause cleared, the bundle and its inbox copies gone (the rest kept).
        let stored = try XCTUnwrap(try i.store.store.current())
        XCTAssertEqual(stored.token.value, testTokenText)
        XCTAssertTrue(stored.identity === identity)
        XCTAssertEqual(stored.certificateNotAfterMs, 1_800_048_600_000)
        XCTAssertEqual(i.pause.clears, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: pickerInbox.path), [])
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: inbox.path)),
                       ["notes.txt", "folder.ouraring", "link.ouraring"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path), "a link's target is not removed")

        // No file anywhere holds the token or the p12; the log holds no secret, host or name.
        assertNoFileHoldsSecrets()
        let logText = i.log.text
        XCTAssertFalse(logText.isEmpty)
        for secret in ["cor1_", "ring.example.test", "phone-1", "correct horse",
                       Data(BundleParts().p12).base64EncodedString().prefix(12).description] {
            XCTAssertFalse(logText.contains(secret))
        }
    }

    func testAWrongPassphraseStoresNothingAndKeepsTheFile() async throws {
        let url = try writeBundle()
        let i = makeImporter()
        let outcome = await i.importer.importBundle(at: url, passphrase: "wrong")
        XCTAssertEqual(outcome, .wrongPassphrase)
        assertNothingHappened(i, bundleAt: url)
        // The owner retypes it.
        i.transport.then(json(200, statusBody))
        i.transport.then(json(200, statusBody))
        let again = await i.importer.importBundle(at: url, passphrase: "correct horse")
        XCTAssertEqual(again, .imported(host: "ring.example.test:27443", bundleRemoved: true))
    }

    func testOutcomesThatStoreNothing() async throws {
        let url = try writeBundle()
        var i = makeImporter(pkcs12Failure: .notPKCS12)
        let outcome1 = await i.importer.importBundle(at: url, passphrase: "correct horse")
        XCTAssertEqual(outcome1, .unusableIdentity)
        assertNothingHappened(i, bundleAt: url)

        i = makeImporter(pkcs12Failure: .noIdentity)
        let outcome2 = await i.importer.importBundle(at: url, passphrase: "correct horse")
        XCTAssertEqual(outcome2, .unusableIdentity)
        assertNothingHappened(i, bundleAt: url)

        i = makeImporter(confirm: false)
        let outcome3 = await i.importer.importBundle(at: url, passphrase: "correct horse")
        XCTAssertEqual(outcome3, .hostNotConfirmed)
        XCTAssertEqual(i.confirmer.hosts, ["ring.example.test:27443"])
        assertNothingHappened(i, bundleAt: url)

        i = makeImporter(noTransport: true)
        let outcome4 = await i.importer.importBundle(at: url, passphrase: "correct horse")
        XCTAssertEqual(outcome4, .serverUnreachable(.tls))
        assertNothingHappened(i, bundleAt: url)

        for (answer, outcome) in [
            (errorBody(401, "bad_token"), BundleImportOutcome.serverRefused(ServerError(status: 401, code: "bad_token", retryAfter: nil))),
            (errorBody(503, "role_unset"), .serverRefused(ServerError(status: 503, code: "role_unset", retryAfter: nil))),
            (plain(400, "<html>No required SSL certificate was sent</html>"),
             .serverRefused(ServerError(status: 400, code: nil, retryAfter: nil))),
            (json(200, "{\"hello\": 1}"), .serverRefused(ServerError(status: 200, code: "bad_response", retryAfter: nil))),
            (.failure(.tls), .serverUnreachable(.tls)),
            (.failure(.closedWithoutResponse), .serverUnreachable(.closedWithoutResponse)),
            (.failure(.timeout), .serverUnreachable(.timeout)),
        ] as [(Result<HTTPResponse, TransportFailure>, BundleImportOutcome)] {
            i = makeImporter()
            i.transport.then(answer)
            let outcome5 = await i.importer.importBundle(at: url, passphrase: "correct horse")
            XCTAssertEqual(outcome5, outcome)
            XCTAssertEqual(i.transport.requests.count, 1)
            XCTAssertNil(try i.store.store.current())
            XCTAssertTrue(i.store.backend.inner.stored.isEmpty)
            XCTAssertTrue(i.store.identities.labels.isEmpty)
            XCTAssertEqual(i.pause.clears, 0)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        }
    }

    func testAnInvalidBundleIsReportedAndKept() async throws {
        var parts = BundleParts()
        parts.baseURL = "http://ring.example.test"
        let url = try writeBundle(parts)
        let i = makeImporter()
        let outcome6 = await i.importer.importBundle(at: url, passphrase: "correct horse")
        XCTAssertEqual(outcome6, .invalidBundle(.badBaseURL))
        assertNothingHappened(i, bundleAt: url)
        let missing = await i.importer.importBundle(at: directory.appendingPathComponent("missing.ouraring"),
                                                    passphrase: "x")
        XCTAssertEqual(missing, .invalidBundle(.unreadable))
        XCTAssertTrue(i.importer.discard(at: url))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testAKeychainThatRefusesKeepsThePreviousCredentials() async throws {
        let url = try writeBundle()
        let i = makeImporter()
        try installAndConfirm(i.store, identity: FakeIdentity(certificateDER: [0x30, 0]))
        i.store.backend.failAt = i.store.backend.changeCount + 2
        i.transport.then(json(200, statusBody))
        var parts = BundleParts()
        parts.name = "phone-new"
        try FileManager.default.removeItem(at: url)
        let newURL = try writeBundle(parts)
        let outcome7 = await i.importer.importBundle(at: newURL, passphrase: "correct horse")
        XCTAssertEqual(outcome7, .notStored)
        XCTAssertEqual(try i.store.store.current()?.deviceName, "phone-1")
        XCTAssertEqual(i.pause.clears, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: newURL.path))
    }

    /// The previous credentials, in force before each of the next tests.
    private let previousIdentity = FakeIdentity(certificateDER: madeUpCertificate(notAfter: "260615000000Z", seed: 11))

    private func newBundleOverPrevious(_ i: Importer) throws -> URL {
        try installAndConfirm(i.store, identity: previousIdentity)
        var parts = BundleParts()
        parts.name = "phone-new"
        parts.token = "cor1_89abcdef_" + String(repeating: "B", count: 43)
        return try writeBundle(parts, name: "phone-new.ouraring")
    }

    /// After a failure past the store: the previous set in force, nothing else in the Keychain, the
    /// bundle still on disk, the pause not cleared.
    private func assertPreviousIntact(_ i: Importer, bundleAt url: URL, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(try i.store.store.current()?.deviceName, "phone-1", file: file, line: line)
        XCTAssertTrue(try i.store.store.current()?.identity === previousIdentity, file: file, line: line)
        XCTAssertNil(try i.store.store.candidate(), file: file, line: line)
        XCTAssertEqual(names(i.store), generationItems(1), file: file, line: line)
        XCTAssertEqual(i.store.identities.labels, [label(previousIdentity)], file: file, line: line)
        XCTAssertEqual(i.pause.clears, 0, file: file, line: line)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "the bundle is kept", file: file, line: line)
    }

    func testAnIdentityTheKeychainDoesNotGiveBackFailsTheImport() async throws {
        let i = makeImporter()
        let url = try newBundleOverPrevious(i)
        i.store.identities.loseAdds = true
        i.transport.then(json(200, statusBody))
        let outcome = await i.importer.importBundle(at: url, passphrase: "correct horse")
        XCTAssertEqual(outcome, .notStored)
        XCTAssertEqual(i.transport.requests.count, 1, "no call with credentials that do not read back")
        assertPreviousIntact(i, bundleAt: url)
    }

    func testStoredCredentialsThatAreNotTheBundlesFailTheImport() async throws {
        let i = makeImporter()
        let url = try newBundleOverPrevious(i)
        i.store.backend.replaceWritesTo["server-ca"] = madeUpCertificate(notAfter: "360101000000Z", seed: 99)
        i.transport.then(json(200, statusBody))
        let outcome = await i.importer.importBundle(at: url, passphrase: "correct horse")
        i.store.backend.replaceWritesTo = [:]
        XCTAssertEqual(outcome, .notStored)
        assertPreviousIntact(i, bundleAt: url)
    }

    func testTheCallWithTheStoredCredentialsMustPass() async throws {
        for (answer, expected) in [
            (errorBody(401, "bad_token"), BundleImportOutcome.serverRefused(ServerError(status: 401, code: "bad_token", retryAfter: nil))),
            (json(200, "{\"hello\": 1}"), .serverRefused(ServerError(status: 200, code: "bad_response", retryAfter: nil))),
            (.failure(.tls), .serverUnreachable(.tls)),
        ] as [(Result<HTTPResponse, TransportFailure>, BundleImportOutcome)] {
            let i = makeImporter()
            let url = try newBundleOverPrevious(i)
            i.transport.then(json(200, statusBody))
            i.transport.then(answer)
            let outcome = await i.importer.importBundle(at: url, passphrase: "correct horse")
            XCTAssertEqual(outcome, expected)
            XCTAssertEqual(i.transport.requests.count, 2)
            assertPreviousIntact(i, bundleAt: url)
        }
        // With no previous credentials, none stay.
        let i = makeImporter()
        let url = try writeBundle()
        i.transport.then(json(200, statusBody))
        i.transport.then(errorBody(401, "bad_token"))
        let outcome = await i.importer.importBundle(at: url, passphrase: "correct horse")
        XCTAssertEqual(outcome, .serverRefused(ServerError(status: 401, code: "bad_token", retryAfter: nil)))
        assertNothingStored(i, bundleAt: url)
    }

    func testAConfirmTheKeychainRefusesFailsTheImport() async throws {
        let i = makeImporter()
        let url = try newBundleOverPrevious(i)
        var pendingWrites = 0
        i.store.backend.failWhen = { operation, service, account in
            guard service == "server-config", account == "pending", operation == "add" else { return false }
            pendingWrites += 1
            return pendingWrites == 2   // the confirm's write; the install's was the first
        }
        i.transport.then(json(200, statusBody))
        i.transport.then(json(200, statusBody))
        let outcome = await i.importer.importBundle(at: url, passphrase: "correct horse")
        i.store.backend.failWhen = nil
        XCTAssertEqual(pendingWrites, 2)
        XCTAssertEqual(outcome, .notStored)
        assertPreviousIntact(i, bundleAt: url)
    }

    func testAMalformedRecordInForceDoesNotBlockTheImport() async throws {
        let i = makeImporter()
        i.store.backend.inner.plant(KeychainItem(service: "server-config", account: "current", data: Array("{]".utf8)))
        let url = try writeBundle()
        i.transport.then(json(200, statusBody))
        i.transport.then(json(200, statusBody))
        let outcome = await i.importer.importBundle(at: url, passphrase: "correct horse")
        XCTAssertEqual(outcome, .imported(host: "ring.example.test:27443", bundleRemoved: true))
        XCTAssertEqual(try i.store.store.current()?.deviceName, "phone-1")
    }

    func testAPauseThatCannotBeClearedDoesNotUndoTheImport() async throws {
        let url = try writeBundle()
        let i = makeImporter()
        i.pause.fail = true
        i.transport.then(json(200, statusBody))
        i.transport.then(json(200, statusBody))
        let outcome = await i.importer.importBundle(at: url, passphrase: "correct horse")
        XCTAssertEqual(outcome, .imported(host: "ring.example.test:27443", bundleRemoved: true))
        XCTAssertNotNil(try i.store.store.current())
        XCTAssertTrue(i.log.text.contains("upload pause not cleared"))
    }

    func testABundleThatCannotBeRemovedIsSaid() async throws {
        let locked = directory.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: false)
        let url = locked.appendingPathComponent("phone.ouraring")
        try Data(BundleParts().bytes).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }
        if getuid() == 0 { throw XCTSkip("root can remove from a read-only directory") }
        let i = makeImporter()
        i.transport.then(json(200, statusBody))
        i.transport.then(json(200, statusBody))
        let outcome = await i.importer.importBundle(at: url, passphrase: "correct horse")
        XCTAssertEqual(outcome, .imported(host: "ring.example.test:27443", bundleRemoved: false))
        XCTAssertNotNil(try i.store.store.current())
    }

    // MARK: Helpers

    private func assertNothingStored(_ i: Importer, bundleAt url: URL, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(try i.store.store.current(), file: file, line: line)
        XCTAssertNil(try i.store.store.candidate(), file: file, line: line)
        XCTAssertTrue(i.store.backend.inner.stored.isEmpty, file: file, line: line)
        XCTAssertTrue(i.store.identities.labels.isEmpty, file: file, line: line)
        XCTAssertEqual(i.pause.clears, 0, file: file, line: line)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "the bundle is kept", file: file, line: line)
    }

    // MARK: Where a received bundle waits

    private func holding(_ backup: FakeBackupExclusion = FakeBackupExclusion()) -> BundleHolding {
        BundleHolding(directory: directory.appendingPathComponent("Library/Application Support/PairingBundle", isDirectory: true),
                      backup: backup)
    }

    /// A bundle where "Open in" and AirDrop put one: Documents/Inbox.
    private func received(_ parts: BundleParts = BundleParts(), name: String = "phone-1.ouraring") throws -> URL {
        let inbox = directory.appendingPathComponent("Documents/Inbox", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let url = inbox.appendingPathComponent(name)
        try Data(parts.bytes).write(to: url)
        return url
    }

    private func permissions(_ url: URL) -> Int? {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? NSNumber)?.intValue
    }

    func testAReceivedBundleLeavesTheInboxAtOnceAndGoesAfterTheImport() async throws {
        let backup = FakeBackupExclusion()
        let hold = holding(backup)
        let url = try received()
        let taken = try hold.take(url)
        XCTAssertTrue(taken.originalRemoved)
        XCTAssertEqual(taken.url.path, hold.directory.appendingPathComponent("received.ouraring").path)
        XCTAssertEqual(hold.waiting?.path, taken.url.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "nothing is left in the inbox")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path), [])
        XCTAssertEqual(try Data(contentsOf: taken.url), Data(BundleParts().bytes))
        XCTAssertEqual(permissions(hold.directory), 0o700)
        XCTAssertEqual(permissions(taken.url), 0o600)
        // The folder was excluded from backup before the file went in.
        XCTAssertEqual(backup.excluded.map(\.url.path), [hold.directory.path])
        XCTAssertEqual(backup.excluded.first?.contents, [])

        // A failed import leaves it waiting, so the owner can try again; a successful one deletes it.
        let i = makeImporter(inbox: [url.deletingLastPathComponent()])
        let wrong = await i.importer.importBundle(at: taken.url, passphrase: "wrong")
        XCTAssertEqual(wrong, .wrongPassphrase)
        XCTAssertEqual(hold.waiting?.path, taken.url.path)
        i.transport.then(json(200, statusBody))
        i.transport.then(json(200, statusBody))
        let outcome = await i.importer.importBundle(at: taken.url, passphrase: "correct horse")
        XCTAssertEqual(outcome, .imported(host: "ring.example.test:27443", bundleRemoved: true))
        XCTAssertNil(hold.waiting)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: hold.directory.path), [])
        assertNoFileHoldsSecrets()
    }

    func testAHeldBundleTheOwnerGivesUpOnIsDeleted() throws {
        let hold = holding()
        let taken = try hold.take(try received())
        XCTAssertTrue(makeImporter().importer.discard(at: taken.url))
        XCTAssertNil(hold.waiting)
        assertNoFileHoldsSecrets()
    }

    func testAFolderThatCannotBeExcludedFromBackupTakesNothing() throws {
        let backup = FakeBackupExclusion()
        backup.fail = true
        let hold = holding(backup)
        let url = try received()
        XCTAssertThrowsError(try hold.take(url)) { XCTAssertEqual($0 as? BundleHolding.Failure, .notExcluded) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "left where it was")
        XCTAssertNil(hold.waiting)
    }

    func testOnlyABundleFileIsTaken() throws {
        let hold = holding()
        let inbox = try received().deletingLastPathComponent()
        let outside = directory.appendingPathComponent("outside.ouraring")
        try Data(BundleParts().bytes).write(to: outside)
        let link = inbox.appendingPathComponent("link.ouraring")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: outside.path)
        let folder = inbox.appendingPathComponent("folder.ouraring", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let text = inbox.appendingPathComponent("notes.txt")
        try Data(BundleParts().bytes).write(to: text)
        let large = inbox.appendingPathComponent("large.ouraring")
        XCTAssertTrue(FileManager.default.createFile(atPath: large.path, contents: nil))
        let handle = try FileHandle(forWritingTo: large)
        try handle.truncate(atOffset: UInt64(PairingBundleParser.maxFileBytes) + 1)
        try handle.close()
        let missing = inbox.appendingPathComponent("missing.ouraring")

        let refused: [(URL, BundleError)] = [(link, .unreadable), (folder, .unreadable), (text, .unreadable),
                                             (missing, .unreadable), (large, .tooLarge)]
        for (url, error) in refused {
            XCTAssertThrowsError(try hold.take(url), url.lastPathComponent) {
                XCTAssertEqual($0 as? BundleError, error, url.lastPathComponent)
            }
        }
        for url in [link, folder, text, large] {
            XCTAssertNotNil(try? FileManager.default.attributesOfItem(atPath: url.path), "\(url.lastPathComponent) is left alone")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
        XCTAssertNil(hold.waiting)
    }

    func testANewerBundleReplacesTheWaitingOne() throws {
        let hold = holding()
        _ = try hold.take(try received(name: "first.ouraring"))
        var parts = BundleParts()
        parts.name = "phone-2"
        let second = try hold.take(try received(parts, name: "second.ouraring"))
        XCTAssertEqual(try Data(contentsOf: second.url), Data(parts.bytes))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: hold.directory.path), [BundleHolding.fileName])
        // Taking the held file again changes nothing.
        let again = try hold.take(second.url)
        XCTAssertEqual(again.url.path, second.url.path)
        XCTAssertEqual(try Data(contentsOf: second.url), Data(parts.bytes))
    }

    func testOnlyAPlainFolderHoldsABundle() throws {
        let url = try received()
        let elsewhere = directory.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: false)
        let hold = holding()
        try FileManager.default.createDirectory(at: hold.directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: hold.directory.path, withDestinationPath: elsewhere.path)
        XCTAssertThrowsError(try hold.take(url)) { XCTAssertEqual($0 as? BundleHolding.Failure, .folder) }
        try FileManager.default.removeItem(atPath: hold.directory.path)
        XCTAssertTrue(FileManager.default.createFile(atPath: hold.directory.path, contents: Data("x".utf8)))
        XCTAssertThrowsError(try hold.take(url)) { XCTAssertEqual($0 as? BundleHolding.Failure, .folder) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path), [])

        // A folder already there with wider permissions is restricted before it is used.
        try FileManager.default.removeItem(atPath: hold.directory.path)
        try FileManager.default.createDirectory(atPath: hold.directory.path, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o755])
        _ = try hold.take(url)
        XCTAssertEqual(permissions(hold.directory), 0o700)
    }

    /// When the inbox does not let the file go, its bytes are copied and the copy is held.
    func testABundleThatCannotBeMovedIsCopied() throws {
        let hold = holding()
        let url = try received()
        let inbox = url.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: inbox.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: inbox.path) }
        let taken = try hold.take(url)
        XCTAssertFalse(taken.originalRemoved)
        XCTAssertEqual(try Data(contentsOf: taken.url), Data(BundleParts().bytes))
        XCTAssertEqual(permissions(taken.url), 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: hold.directory.path), [BundleHolding.fileName],
                       "no partial file is left")
    }

    private func assertNothingHappened(_ i: Importer, bundleAt url: URL, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(i.transport.requests.isEmpty, file: file, line: line)
        XCTAssertNil(try i.store.store.current(), file: file, line: line)
        XCTAssertTrue(i.store.backend.inner.stored.isEmpty, file: file, line: line)
        XCTAssertTrue(i.store.identities.labels.isEmpty, file: file, line: line)
        XCTAssertEqual(i.pause.clears, 0, file: file, line: line)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "the bundle is kept", file: file, line: line)
        XCTAssertFalse(i.log.text.contains("cor1_"), file: file, line: line)
    }

    /// No file under the test directory holds the token or the p12 bytes (the bundle itself is gone).
    private func assertNoFileHoldsSecrets(file: StaticString = #filePath, line: UInt = #line) {
        let p12 = Array(BundleParts().p12.prefix(64))
        let p12Text = Array(Data(BundleParts().p12).base64EncodedString().prefix(64).utf8)
        let token = Array(testTokenText.utf8)
        guard let enumerator = FileManager.default.enumerator(atPath: directory.path) else { return }
        for case let name as String in enumerator {
            let path = directory.appendingPathComponent(name).path
            guard let data = FileManager.default.contents(atPath: path) else { continue }
            let bytes = [UInt8](data)
            XCTAssertFalse(bytesContain(bytes, token) || bytesContain(bytes, p12) || bytesContain(bytes, p12Text),
                           "a file holds a secret: \(name)", file: file, line: line)
        }
    }

    private func assertRefused(_ text: String, _ expected: BundleError, _ note: String = "",
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try PairingBundleParser.parse(Array(text.utf8)), note, file: file, line: line) {
            XCTAssertEqual($0 as? BundleError, expected, note, file: file, line: line)
        }
    }

    private func removingMember(_ key: String, from text: String) -> String {
        // The CLI's form: `"key": value` members separated by ", ".
        var members = String(text.dropFirst().dropLast(2)).components(separatedBy: ", ")
        members.removeAll { $0.hasPrefix("\"\(key)\":") }
        return "{" + members.joined(separator: ", ") + "}\n"
    }
}
