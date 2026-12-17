// A server's error `code` is its own text: the app acts on it, and prints only the codes it knows (audit M1). An unknown
// one, which could carry anything that looks like a code, is named by a fixed word in the log and on the screen.

import Foundation
import XCTest
@testable import OuraRing
@testable import RingCore

final class ServerCodeTests: XCTestCase {
    /// Passes as a code (ErrorBody.code), and no scrubbing rule takes it out.
    private static let unknown = "1234567890"
    private static let statuses = [400, 401, 403, 404, 409, 411, 413, 415, 418, 429, 500, 503, 507]

    func testAnUnknownCodeReachesNeitherTheLogFileNorTheBodySent() async throws {
        let scratch = URL(fileURLWithPath: NSTemporaryDirectory() + "ouraring-server-code-" + UUID().uuidString.lowercased())
        defer { try? FileManager.default.removeItem(at: scratch) }
        let files = try DarwinFileStore(root: scratch.path)
        let file = SyncLogFile(files: files, clock: SteppedClock(UIAppScreensTests.start)), log = SystemLog(sink: file)
        let transport = ScriptedTransport()
        XCTAssertEqual(ErrorBody.code(Array("{\"code\": \"\(Self.unknown)\"}".utf8)), Self.unknown)
        for status in Self.statuses {
            let outbox = FakeOutbox()
            outbox.add(testBatchId(1), body: sealedBatch(testBatchId(1)))
            transport.then(errorBody(status, Self.unknown))
            _ = await Uploader(outbox: outbox, server: ServerClient(address: testAddress, token: testToken, transport: transport),
                               clock: ManualClock(), log: log).uploadPass()
            XCTAssertNotEqual(try outbox.read().uploadPause?.reason, Self.unknown, "\(status)")
            let bundle = scratch.appendingPathComponent("phone.ouraring")
            try Data(BundleParts().bytes).write(to: bundle)
            transport.then(errorBody(status, Self.unknown))
            let importer = BundleImporter(
                pkcs12: FakePKCS12(passphrase: "correct horse", identity: FakeIdentity(certificateDER: madeUpCertificate(notAfter: "270115213000Z", seed: 9))),
                confirmer: FakeConfirmer(true), connections: FakeConnections(transport), credentials: dashboardCredentials(), uploads: PauseClearer(),
                cleaner: BundleFileCleaner(inboxDirectories: []), log: log)
            let outcome = await importer.importBundle(at: bundle, passphrase: "correct horse")
            guard case .serverRefused(let error) = outcome else { return XCTFail("\(outcome)") }
            XCTAssertEqual(error.code, Self.unknown, "the app still has it to decide on")
            XCTAssertFalse(ServerModel.text(outcome).contains(Self.unknown), "\(status)")
            log.note("pairing", "registration failed (\(PairingFlow.describeServer(error)))")
        }
        let kept = String(decoding: try XCTUnwrap(try files.read(SyncLogFile.current)), as: UTF8.self)
        XCTAssertEqual(kept.split(separator: "\n").count, 3 * Self.statuses.count, kept)
        XCTAssertFalse(kept.contains(Self.unknown), kept)
        XCTAssertFalse(String(decoding: file.outgoing().body, as: UTF8.self).contains(Self.unknown))
        for line in ["upload 418 unknown code in 0 ms: bug unknown code", "upload 401 unknown code in 0 ms: stop unknown code",
                     "upload bundle test call before the store: 418 unknown code", "pairing registration failed (418 unknown code)"] {
            XCTAssertTrue(kept.contains(line), "\(line)\n\(kept)")
        }
    }

    func testNoScreenShowsAnUnknownCode() throws {
        for status in Self.statuses {
            let error = ServerError(status: status, code: Self.unknown, retryAfter: nil)
            var state = try FakeOutbox().read()
            if case .stopAuth(let code) = uploadAction(status: status, code: Self.unknown, retryAfter: nil) {
                state.uploadPause = Pause(reason: code, atMs: 1)
            }
            let status = StatusLines.lines(state: state, rejected: 0, server: .refused(error),
                                           extras: StatusExtras(lastStop: ServerAnswer(status: status, code: Self.unknown)), nowMs: 2) { String($0) }
            for text in status.map(\.text) + [SyncLogSender.text(status: error.status!, code: error.code), PairingFlow.serverText(error)] {
                XCTAssertFalse(text.contains(Self.unknown), text)
            }
        }
        XCTAssertEqual(SyncLogSender.text(status: 418, code: Self.unknown), "Your server did not take the log (418 unknown code).")
    }
}
