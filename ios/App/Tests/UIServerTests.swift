// The server screen: a received bundle is held, its passphrase typed, the host confirmed on the screen
// (B2 step 2) and the outcome shown; "Delete" discards it.

import Foundation
import XCTest
@testable import OuraRing
import RingCore

final class UIServerTests: XCTestCase {
    private let statusBody = "{\"contract\": 1, \"role\": \"live\", \"server_time_ms\": 5, \"rings\": [], "
        + "\"backup\": {\"last_ok_at_ms\": null}}"

    final class World: @unchecked Sendable {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory() + "ouraring-server-" + UUID().uuidString.lowercased(),
                         isDirectory: true)
        let transport = ScriptedTransport()
        let log = RecordingLog()
        let hosts = HostQuestion()
        let model: ServerModel
        private(set) var changes = 0
        private let lock = NSLock()

        init() throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let backend = InMemoryKeychain()
            let credentials = CredentialStore(keychain: KeychainStore(backend: backend), accounts: backend,
                                              identities: FakeIdentityKeychain(), ids: SystemIDSource(), digest: CryptoKitDigest())
            let identity = FakeIdentity(certificateDER: madeUpCertificate(notAfter: "270115213000Z", seed: 9))
            let importer = BundleImporter(
                pkcs12: FakePKCS12(passphrase: "correct horse", identity: identity), confirmer: hosts,
                connections: FakeConnections(transport), credentials: credentials, uploads: PauseClearer(),
                cleaner: BundleFileCleaner(inboxDirectories: []), log: log)
            model = ServerModel(importer: importer,
                                holding: BundleHolding(directory: folder.appendingPathComponent("Holding", isDirectory: true),
                                                       backup: FakeBackupExclusion()),
                                hosts: hosts)
            model.onChange { [unowned self] in lock.withLock { changes += 1 } }
        }

        deinit { try? FileManager.default.removeItem(at: folder) }

        func receive() throws {
            let url = folder.appendingPathComponent("phone.ouraring")
            try Data(BundleParts().bytes).write(to: url)
            model.receive(url)
        }
    }

    func testAConfirmedImportIsShownAndTheBundleDeleted() async throws {
        let w = try World()
        XCTAssertFalse(w.model.bundleWaiting)
        try w.receive()
        XCTAssertTrue(w.model.bundleWaiting)
        XCTAssertEqual(w.model.message, "Bundle received. Type its passphrase.")
        w.transport.then(json(200, statusBody))
        w.transport.then(json(200, statusBody))
        let run = Task { await w.model.importBundle(passphrase: "correct horse") }
        await waitUntil("the host is asked") { w.hosts.host != nil }
        XCTAssertEqual(w.hosts.host, "ring.example.test:27443")
        XCTAssertTrue(w.model.isImporting)
        await w.model.importBundle(passphrase: "correct horse")   // a second tap while one runs: nothing
        XCTAssertTrue(w.hosts.answer(true))
        await run.value
        XCTAssertFalse(w.hosts.answer(true), "no question open")
        XCTAssertFalse(w.model.isImporting)
        XCTAssertEqual(w.model.message, "This phone now uses your server at ring.example.test:27443. The bundle file was deleted.")
        XCTAssertFalse(w.model.bundleWaiting)
        XCTAssertGreaterThan(w.changes, 0)
        XCTAssertFalse(w.log.text.contains("correct horse"), "the passphrase is never logged")
    }

    func testADeclinedHostOrAWrongPassphraseKeepsTheBundle() async throws {
        let w = try World()
        try w.receive()
        await w.model.importBundle(passphrase: "wrong")
        XCTAssertEqual(w.model.message, "The passphrase is wrong. Type it again.")
        XCTAssertTrue(w.model.bundleWaiting)

        let run = Task { await w.model.importBundle(passphrase: "correct horse") }
        await waitUntil("the host is asked") { w.hosts.host != nil }
        w.hosts.answer(false)
        await run.value
        XCTAssertEqual(w.model.message, "Not imported: the server was not confirmed. Nothing changed.")
        XCTAssertTrue(w.model.bundleWaiting)

        w.model.discard()
        XCTAssertEqual(w.model.message, "The bundle was deleted.")
        XCTAssertFalse(w.model.bundleWaiting)
        await w.model.importBundle(passphrase: "correct horse")
        XCTAssertEqual(w.model.message, "No bundle is waiting. Open a pairing bundle with this app.")
    }

    func testEveryOutcomeHasItsText() {
        let failure = ServerError(status: 401, code: "bad_token", retryAfter: nil)
        let texts = [
            ServerModel.text(.imported(host: "h", bundleRemoved: false)),
            ServerModel.text(.importedNotFinished(host: "h")),
            ServerModel.text(.alreadyRunning),
            ServerModel.text(.invalidBundle(.notJSON)),
            ServerModel.text(.unusableIdentity),
            ServerModel.text(.serverRefused(failure)),
            ServerModel.text(.serverUnreachable(.tls)),
            ServerModel.text(.notStored),
            ServerModel.text(.identityNotFromCA),
        ]
        XCTAssertEqual(Set(texts).count, texts.count)
        XCTAssertEqual(texts[5], "Not imported: the server refused the test call (401 bad_token). Nothing changed.")
        XCTAssertEqual(texts[6], "Not imported: the server did not answer the test call (tls). Nothing changed.")
        XCTAssertEqual(ServerModel.text(.serverUnreachable(.refusedByThisApp)), "Not imported: the server did not answer the test call (tls, refused by this app). Nothing changed.")
    }
}
