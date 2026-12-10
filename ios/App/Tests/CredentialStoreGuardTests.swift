// CredentialStore's guards against Keychain records that disagree with each other, which only a fault or a crash
// between two writes leaves (final audit gap-g4-4). Each test plants such records and checks that nothing in force
// is lost or replaced.

import Foundation
import RingCore
import XCTest
@testable import OuraRing

final class CredentialStoreGuardTests: XCTestCase {
    private struct Parts {
        let backend: FailingKeychain
        let store: CredentialStore
        let label: String
    }

    private static let identity = FakeIdentity(certificateDER: madeUpCertificate(notAfter: "270115213000Z", seed: 9))
    private static let config = CredentialStore.configService

    private func madeStore() -> Parts {
        let backend = FailingKeychain()
        let store = CredentialStore(keychain: KeychainStore(backend: backend), accounts: backend,
                                    identities: FakeIdentityKeychain(), ids: SequenceIDs(), digest: CryptoKitDigest())
        return Parts(backend: backend, store: store, label: store.identityLabel(Self.identity))
    }

    private func installed(_ p: Parts, deviceName: String) throws -> String {
        var bundleParts = BundleParts()
        bundleParts.name = deviceName
        let bundle = try PairingBundleParser.parse(bundleParts.bytes)
        return try p.store.install(bundle, identity: Self.identity, certificateNotAfterMs: nil)
    }

    /// Writes a record straight into the Keychain, past the store.
    private func plant(_ p: Parts, _ account: String, _ data: [UInt8]) throws {
        try KeychainStore(backend: p.backend.inner).write(service: Self.config, account: account, data: data)
    }

    private func stored(_ p: Parts, _ account: String) throws -> [UInt8]? {
        try p.backend.inner.copy(service: Self.config, account: account)
    }

    private func storedConfig(_ p: Parts, _ account: String) throws -> CredentialStore.Config {
        try JSONDecoder().decode(CredentialStore.Config.self, from: Data(try XCTUnwrap(try stored(p, account))))
    }

    /// The pending record of `generation`, unconfirmed as `install` writes it or confirmed as `confirmCandidate` does.
    private func pending(_ p: Parts, _ generation: String, confirmed: Bool, replaces: CredentialStore.Config? = nil)
        -> CredentialStore.Pending {
        let open = CredentialStore.Pending(v: 1, generation: generation, identity_label: p.label, confirmed: false,
                                           replaces_generation: nil, replaces_identity_label: nil, bundle_sha256: nil)
        return confirmed ? open.deciding(replaces: replaces) : open
    }

    /// The candidate record names the pending import's generation but another identity: confirm refuses it.
    func testConfirmRefusesACandidateOfAnotherIdentity() throws {
        let p = madeStore()
        let generation = try installed(p, deviceName: "phone-1")
        let candidate = try storedConfig(p, CredentialStore.candidateAccount)
        let otherLabel = CredentialStore.identityLabelPrefix + String(repeating: "0", count: 64)
        let other = CredentialStore.Config(v: 1, generation: generation, identity_label: otherLabel,
                                           name: candidate.name, base_url: candidate.base_url, cert_not_after_ms: nil)
        try plant(p, CredentialStore.candidateAccount, other.json)
        XCTAssertThrowsError(try p.store.confirmCandidate(generation: generation)) {
            XCTAssertEqual($0 as? CredentialError, .notThisImport)
        }
        XCTAssertNil(try stored(p, CredentialStore.currentAccount), "nothing was put in force")
    }

    /// Once the decision is recorded the candidate is in force: discarding it then does nothing.
    func testDiscardLeavesAConfirmedImportInForce() throws {
        let p = madeStore()
        let first = try installed(p, deviceName: "phone-1")
        XCTAssertEqual(try p.store.confirmCandidate(generation: first), .complete)
        let second = try installed(p, deviceName: "phone-2")
        // The decision is written, then putting the candidate in force fails, as a crash there would leave it.
        p.backend.failWhen = { operation, service, account in
            operation != "delete" && service == Self.config && account == CredentialStore.currentAccount
        }
        XCTAssertEqual(try p.store.confirmCandidate(generation: second), .inForceNotFinished)
        p.backend.failWhen = nil
        try p.store.discardCandidate(generation: second)
        XCTAssertEqual(try p.store.current()?.deviceName, "phone-2")
        XCTAssertEqual(try p.store.finishInterruptedImport(), .completed(bundleSha256: nil))
        XCTAssertEqual(try p.store.current()?.deviceName, "phone-2")
    }

    /// A confirmed import whose candidate record is of another generation is not completed: the set in force stays.
    func testCompletionRefusesACandidateOfAnotherGeneration() throws {
        let p = madeStore()
        let first = try installed(p, deviceName: "phone-1")
        XCTAssertEqual(try p.store.confirmCandidate(generation: first), .complete)
        let inForce = try XCTUnwrap(try stored(p, CredentialStore.currentAccount))
        let replaced = try storedConfig(p, CredentialStore.currentAccount)
        let second = try installed(p, deviceName: "phone-2")
        let candidate = try storedConfig(p, CredentialStore.candidateAccount)
        let otherGeneration = CredentialStore.Config(v: 1, generation: "00000000-0000-4000-8000-000000000009",
                                                     identity_label: candidate.identity_label, name: candidate.name,
                                                     base_url: candidate.base_url, cert_not_after_ms: nil)
        try plant(p, CredentialStore.candidateAccount, otherGeneration.json)
        try plant(p, CredentialStore.pendingAccount, pending(p, second, confirmed: true, replaces: replaced).json)
        XCTAssertThrowsError(try p.store.finishInterruptedImport()) {
            XCTAssertEqual($0 as? CredentialError, .incomplete)
        }
        XCTAssertEqual(try stored(p, CredentialStore.currentAccount), inForce)
    }

    /// An unconfirmed pending record that names the generation in force is undone without removing that generation.
    func testUndoingAnImportOfTheGenerationInForceKeepsIt() throws {
        let p = madeStore()
        let first = try installed(p, deviceName: "phone-1")
        XCTAssertEqual(try p.store.confirmCandidate(generation: first), .complete)
        try plant(p, CredentialStore.pendingAccount, pending(p, first, confirmed: false).json)
        XCTAssertEqual(try p.store.finishInterruptedImport(), .discarded)
        let current = try XCTUnwrap(try p.store.current())
        XCTAssertEqual(current.deviceName, "phone-1")
        XCTAssertEqual(current.token.value, testTokenText)
    }
}
