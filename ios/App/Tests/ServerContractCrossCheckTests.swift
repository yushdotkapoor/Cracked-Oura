// The server's real answers through the app's decoders (contract-4): the backend, run in a scratch data
// directory, makes the bodies of `GET status`, `GET rings/{serial}` and `PUT rings/{serial}` (as
// backend/src/api/ring_routes.py serialises them: starlette's JSONResponse), also while ring_keys.json cannot
// be read (its UNKNOWN_KEY_BLOCK, m-D6), and the error answers of backend/src/ring/errors.py `ring_error`
// with their Retry-After. ServerClient reads each from a scripted transport.
//
//     RINGCORE_PYTHON=/path/to/backend/venv/bin/python swift test --filter ServerContractCrossCheckTests
//
// Without RINGCORE_PYTHON it uses <repo>/backend/venv/bin/python when that exists, and is skipped otherwise.
// The backend is this checkout's (the process runs in <repo>). Python runs with -E -s -B, with
// CRACKED_OURA_DATA_DIR and HOME in a new temporary directory, which the script checks before it writes; the
// key is made up and the directory is removed.

#if os(Linux) || os(macOS)
import Foundation
import RingCore
import XCTest
@testable import OuraRing

final class ServerContractCrossCheckTests: XCTestCase {
    static let script = """
    import json, os
    from pathlib import Path
    data = os.environ["CRACKED_OURA_DATA_DIR"]
    from backend.src import database
    assert os.path.realpath(str(database.BASE_DIR)) == os.path.realpath(data), "not the scratch directory"
    database.init_db()
    from backend.src.ring import db, keys, role, service, store
    from backend.src.ring.errors import ring_error
    from starlette.responses import JSONResponse

    def body(payload):
        return JSONResponse(payload).body.decode()

    def error(status, code, retry_after=None):
        r = ring_error(status, code, retry_after)
        return {"status": r.status_code, "code": code, "body": r.body.decode(), "retry_after": r.headers.get("retry-after")}

    role.write_role("live")
    serial = "MADEUP0007"
    conn = db.connect()
    conn.execute("BEGIN IMMEDIATE")
    store.authorise_ring(conn, serial, store.clock_ms())
    conn.execute("COMMIT")
    conn.close()
    keys.escrow(serial, bytes(range(16)), "0000abcd")
    out = {"ring": body(service.get_ring(serial)), "status": body(service.status(False))}
    registration = json.dumps({"hardware_id": "HW5TEST", "firmware": "2.10.4", "bootloader": None, "api": None,
                               "tz": "Europe/Berlin", "utc_offset_s": 3600}).encode()
    out["register"] = body(service.register("0000abcd", serial, registration))
    (Path(data) / keys.FILE_NAME).write_text("{not json")
    out["ring_unknown_key"] = body(service.get_ring(serial))
    out["status_unknown_key"] = body(service.status(False))
    out["errors"] = [error(507, "disk_low"), error(503, "busy", 30), error(429, "rate", 7), error(404, "unknown_ring"),
                     error(403, "ring_not_registered"), error(404, "not_found"), error(401, "bad_token")]
    print(json.dumps(out))
    """

    func testTheServersAnswersDecode() async throws {
        guard let python = CrossCheck.python() else {
            throw XCTSkip("set RINGCORE_PYTHON to the backend's Python to run the cross-check")
        }
        let scratch = try CrossCheck.scratchDirectory("wpa1-contract")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let data = scratch.appendingPathComponent("data"), home = scratch.appendingPathComponent("home")
        for directory in [data, home] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let result = try CrossCheck.run(python, ["-E", "-s", "-B", "-c", Self.script],
                                        environment: ["CRACKED_OURA_DATA_DIR": data.path, "HOME": home.path,
                                                      "GNUPGHOME": home.appendingPathComponent(".gnupg").path,
                                                      "PATH": "/usr/bin:/bin", "LANG": "C.UTF-8"],
                                        directory: CrossCheck.repo)
        XCTAssertEqual(result.status, 0, result.output)
        let line = try XCTUnwrap(result.output.split(separator: "\n").last { $0.hasPrefix("{") }, result.output)
        let answers = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        func text(_ name: String) throws -> String { try XCTUnwrap(answers[name] as? String, name) }
        func client(_ answer: ScriptedTransport.Answer) -> ServerClient {
            let transport = ScriptedTransport()
            transport.then(answer)
            return ServerClient(address: testAddress, token: testToken, transport: transport)
        }

        // The ring as escrowed (A4): the server's fingerprint is the app's for the same key.
        let fingerprint = KeyHash.fingerprint(key: Array(0 ..< 16), digest: CryptoKitDigest())
        let authorised = RingInfo(serial: "MADEUP0007", state: "authorised", cutoverUtcMs: nil, resumeCursorMs: 0,
                                  recordsTotal: 0, keyEscrowed: true, keyFingerprint: fingerprint, keyVerified: false,
                                  confirmedCopies: 1)
        let ring = try await client(json(200, try text("ring"))).ring(serial: "MADEUP0007")
        XCTAssertEqual(ring, authorised)
        let status = try await client(json(200, try text("status"))).status()
        XCTAssertEqual(status.role, "live")
        XCTAssertNil(status.backupLastOkMs)
        XCTAssertEqual(status.rings, [authorised])

        let registered = try await client(json(200, try text("register"))).register(
            serial: "MADEUP0007", hardwareId: "HW5TEST", firmware: "2.10.4", bootloader: nil, api: nil,
            tz: "Europe/Berlin", utcOffsetSeconds: 3600)
        XCTAssertEqual(registered.state, "registered")
        XCTAssertNotNil(registered.cutoverUtcMs)
        XCTAssertEqual(registered.keyEscrowed, true)

        // m-D6: ring_keys.json unreadable. The flags are unknown; status, ring and register still decode.
        let unknownRing = try await client(json(200, try text("ring_unknown_key"))).ring(serial: "MADEUP0007")
        let unknownStatus = try await client(json(200, try text("status_unknown_key"))).status()
        for info in [unknownRing, unknownStatus.rings.first] {
            let info = try XCTUnwrap(info)
            XCTAssertEqual(info.state, "registered")
            XCTAssertNil(info.keyEscrowed)
            XCTAssertNil(info.keyVerified)
            XCTAssertNil(info.keyFingerprint)
            XCTAssertEqual(info.confirmedCopies, 0)
        }

        // The error answers: their code and Retry-After as the uploader reads them, then A3's action.
        let errors = try XCTUnwrap(answers["errors"] as? [[String: Any]])
        XCTAssertEqual(errors.count, 7)
        var actions: [String: UploadAction] = [:]
        for error in errors {
            let status = try XCTUnwrap(error["status"] as? Int), code = try XCTUnwrap(error["code"] as? String)
            let retryAfter = error["retry_after"] as? String
            let outcome = await client(json(status, try XCTUnwrap(error["body"] as? String),
                                            headers: retryAfter.map { ["Retry-After": $0] } ?? [:])).upload(batch: [0])
            guard case let .answered(answeredStatus, answeredCode, answeredRetry, receipt) = outcome else {
                XCTFail("\(status) \(code): \(outcome)")
                continue
            }
            XCTAssertEqual(answeredStatus, status)
            XCTAssertEqual(answeredCode, code)
            XCTAssertEqual(answeredRetry, retryAfter.flatMap { Int($0) })
            XCTAssertNil(receipt)
            actions[code] = RetryAfter.action(status: status, code: answeredCode, retryAfter: answeredRetry)
        }
        XCTAssertEqual(actions, ["disk_low": .backoff, "busy": .retryAfter(seconds: 30), "rate": .retryAfter(seconds: 7),
                                 "unknown_ring": .showBug(code: "unknown_ring"),
                                 "ring_not_registered": .pauseUploads(code: "ring_not_registered"),
                                 "not_found": .showBug(code: "not_found"), "bad_token": .stopAuth(code: "bad_token")])
        // A 404 `unknown_ring` of `GET rings/{serial}` is "not authorised here" (nil), as the wizard needs.
        let unknown = errors.first { $0["code"] as? String == "unknown_ring" }!
        let none = try await client(json(404, unknown["body"] as! String)).ring(serial: "MADEUP0007")
        XCTAssertNil(none)
    }
}
#endif
