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
// CRACKED_OURA_DATA_DIR, HOME and GNUPGHOME in a new temporary directory (GNUPGHOME beside HOME, not in it),
// which the script checks before it writes; the key is made up and the directory is removed.
//
// Amendment 29 (WP-R5, WP-R6): the bodies ServerClient sends for `check_only` and the start hint go to the
// backend as they are, and the ring object's new fields come back through the decoder. The answers to
// `check_only`, the reset record and `key.pending` are WP-RS's.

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
        let answers = try Self.backend(python, Self.script)
        func text(_ name: String) throws -> String { try XCTUnwrap(answers[name] as? String, name) }
        let client = Self.client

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
            tz: "Europe/Berlin", utcOffsetSeconds: 3600, phoneNowMs: 5)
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

    /// Runs `script` on the backend in a new scratch directory, with `input` on its stdin, and returns the JSON
    /// object of its last line.
    static func backend(_ python: String, _ script: String, input: [UInt8]? = nil) throws -> [String: Any] {
        let scratch = try CrossCheck.scratchDirectory("wpa1-contract")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let data = scratch.appendingPathComponent("data"), home = scratch.appendingPathComponent("home")
        let gnupg = scratch.appendingPathComponent("gnupg")
        for directory in [data, home, gnupg] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let result = try CrossCheck.run(python, ["-E", "-s", "-B", "-c", script],
                                        environment: ["CRACKED_OURA_DATA_DIR": data.path, "HOME": home.path,
                                                      "GNUPGHOME": gnupg.path, "PATH": "/usr/bin:/bin", "LANG": "C.UTF-8"],
                                        directory: CrossCheck.repo, input: input)
        XCTAssertEqual(result.status, 0, result.output)
        let line = try XCTUnwrap(result.output.split(separator: "\n").last { $0.hasPrefix("{") }, result.output)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
    }

    static func client(_ answer: ScriptedTransport.Answer) -> ServerClient {
        let transport = ScriptedTransport()
        transport.then(answer)
        return ServerClient(address: testAddress, token: testToken, transport: transport)
    }

    /// The body ServerClient sends for `call`, answered with `answer`.
    static func sent(_ answer: ScriptedTransport.Answer = plain(204), _ call: (ServerClient) async throws -> Void) async -> String {
        let transport = ScriptedTransport()
        transport.then(answer)
        try? await call(ServerClient(address: testAddress, token: testToken, transport: transport))
        return String(decoding: transport.requests.last?.body ?? [], as: UTF8.self)
    }

    static let serial = "MADEUP0008"
    static let key = Array(UInt8(0) ..< 16)
    static let pendingKey = Array(UInt8(16) ..< 32)
    /// The app's start hint, and the ring's `created_at_ms` a day before it: the hint lies inside the window.
    static let hintMs: UInt64 = 1_700_000_000_000
    static let createdAtMs: UInt64 = hintMs - 86_400_000

    /// Amendment 29: a ring authorised before the app's start hint and registered with the app's body, an
    /// upload batch written straight into the database (`last_upload`), the app's `check_only` bodies for the
    /// right and a wrong hash, the app's verification and a `check_only` after it, and WP-RS's reset record and
    /// a pending key written straight into the database and ring_keys.json as §7.1 names them, then a
    /// `check_only` with the pending key's hash and the status (audit 1 D-3).
    static let takeOverScript = """
    import json, os, sys
    from pathlib import Path
    data = os.environ["CRACKED_OURA_DATA_DIR"]
    from backend.src import database
    assert os.path.realpath(str(database.BASE_DIR)) == os.path.realpath(data), "not the scratch directory"
    database.init_db()
    from backend.src.ring import db, keys, role, service, store
    from backend.src.ring.errors import RingError
    from starlette.responses import JSONResponse

    def body(payload):
        return JSONResponse(payload).body.decode()

    def answer(call):
        try:
            call()
            return {"status": 204}
        except RingError as e:
            return {"status": e.status, "code": e.code}

    def write(sql, *args):
        conn = db.connect()
        conn.execute("BEGIN IMMEDIATE")
        conn.execute(sql, args)
        conn.execute("COMMIT")
        conn.close()

    bodies = json.loads(sys.stdin.read())
    role.write_role("live")
    serial = "\(serial)"
    conn = db.connect()
    conn.execute("BEGIN IMMEDIATE")
    store.authorise_ring(conn, serial, \(createdAtMs))
    conn.execute("COMMIT")
    conn.close()
    keys.escrow(serial, bytes(range(16)), "0000abcd")
    assert "reset_at_ms" in service.get_ring(serial), "the backend has no reset record (WP-RS)"
    out = {}
    out["register"] = body(service.register("0000abcd", serial, bodies["register"].encode()))
    write("INSERT INTO ring_upload_batch (batch_id, device_id, ring_id, session_id, session_seq, final, captured_at_ms, "
          "received_at_ms, record_count, new_count, max_ring_ms, body_sha256, cursor_start_ms, cursor_end_ms, header) "
          "SELECT 'b-1', '0000abcd', id, 's-1', 0, 1, 1, 1800000000000, 42, 42, NULL, ?, 0, 0, '{}' "
          "FROM ring_device WHERE serial = ?", "0" * 64, serial)
    out["ring_uploaded"] = body(service.get_ring(serial))
    out["check_ok"] = answer(lambda: service.mark_key_verified("0000abcd", serial, bodies["check_ok"].encode()))
    out["check_bad"] = answer(lambda: service.mark_key_verified("0000abcd", serial, bodies["check_bad"].encode()))
    out["ring_checked"] = body(service.get_ring(serial))
    path = Path(data) / keys.FILE_NAME
    out["verify"] = answer(lambda: service.mark_key_verified("0000abcd", serial, bodies["verify"].encode()))
    before = (body(service.get_ring(serial)), path.read_text())
    out["check_verified"] = answer(lambda: service.mark_key_verified("0000abcd", serial, bodies["check_ok"].encode()))
    out["check_verified_changed_nothing"] = (body(service.get_ring(serial)), path.read_text()) == before
    write("UPDATE ring_device SET reset_at_ms = 1800000000001, reset_device_id = '0000abcd', "
          "repair_device_id = '0000abcd', reset_allowed_until_ms = 1800000000002, reset_allowed_device_id = '0000abcd', "
          "reset_allowed_to_device_id = '0000abcd' WHERE serial = ?", serial)
    stored = json.loads(path.read_text())
    stored["rings"][serial]["pending"] = {"key_hex": bytes(range(16, 32)).hex(), "set_at": keys._iso_from_ms(1800000000003),
                                          "device_id": "0000abcd"}
    path.write_text(json.dumps(stored))
    out["ring_reset"] = body(service.get_ring(serial))
    out["check_pending"] = answer(lambda: service.mark_key_verified("0000abcd", serial, bodies["check_bad"].encode()))
    out["status_reset"] = body(service.status(False))
    print(json.dumps(out))
    """

    /// The app's bodies for the take-over's calls, as ServerClient sends them.
    static func takeOverBodies() async throws -> [UInt8] {
        let digest = CryptoKitDigest()
        let right = KeyHash.sha256Hex(key: key, digest: digest), wrong = KeyHash.sha256Hex(key: pendingKey, digest: digest)
        let bodies: [String: String] = [
            "check_ok": await sent { try await $0.markKeyVerified(serial: serial, keySha256: right, offlineCopyConfirmed: false, checkOnly: true) },
            "check_bad": await sent { try await $0.markKeyVerified(serial: serial, keySha256: wrong, offlineCopyConfirmed: false, checkOnly: true) },
            "verify": await sent { try await $0.markKeyVerified(serial: serial, keySha256: right, offlineCopyConfirmed: false, checkOnly: false) },
            "register": await sent(json(200, "{}")) {
                _ = try await $0.register(serial: serial, hardwareId: "HW5TEST", firmware: "2.10.4", bootloader: nil, api: nil,
                                          tz: "Europe/Berlin", utcOffsetSeconds: 3600, startHintMs: hintMs,
                                          cleanBeforeMs: hintMs, phoneNowMs: hintMs)
            },
        ]
        XCTAssertTrue(bodies["check_ok"]!.contains("\"check_only\":true"), bodies["check_ok"]!)
        XCTAssertTrue(bodies["register"]!.contains("\"start_hint_ms\":1700000000000"), bodies["register"]!)
        // PKG-7: a backend from before these two accepts the body all the same (testTheTakeOverRegistrationAndRingFieldsDecode).
        XCTAssertTrue(bodies["register"]!.contains("\"clean_before_ms\":1700000000000"), bodies["register"]!)
        XCTAssertTrue(bodies["register"]!.contains("\"phone_now_ms\":1700000000000"), bodies["register"]!)
        return Array(try JSONSerialization.data(withJSONObject: bodies))
    }

    /// WP-R5/R6 against the backend as it is: the registration body with the start hint is accepted, and the
    /// ring object's `hardware_id` and `last_upload` decode.
    func testTheTakeOverRegistrationAndRingFieldsDecode() async throws {
        guard let python = CrossCheck.python() else {
            throw XCTSkip("set RINGCORE_PYTHON to the backend's Python to run the cross-check")
        }
        let answers = try Self.backend(python, Self.takeOverScript, input: try await Self.takeOverBodies())
        func text(_ name: String) throws -> String { try XCTUnwrap(answers[name] as? String, name) }
        let registered = try await Self.client(json(200, try text("register"))).register(
            serial: Self.serial, hardwareId: "HW5TEST", firmware: "2.10.4", bootloader: nil, api: nil, tz: "Europe/Berlin",
            utcOffsetSeconds: 3600, startHintMs: 1_700_000_000_000, phoneNowMs: 1_700_000_000_000)
        XCTAssertEqual(registered.state, "registered")
        XCTAssertEqual(registered.hardwareId, "HW5TEST")
        XCTAssertEqual(registered.cutoverUtcMs, Self.hintMs, "a hint above created_at_ms is the start")
        XCTAssertNil(registered.lastUpload)
        let uploaded = try await Self.client(json(200, try text("ring_uploaded"))).ring(serial: Self.serial)
        XCTAssertEqual(uploaded?.lastUpload, RingInfo.LastUpload(atMs: 1_800_000_000_000, device: "0000abcd", records: 42))
        XCTAssertEqual(uploaded?.hardwareId, "HW5TEST")
        XCTAssertNil(uploaded?.keyPending)
    }

    /// WP-RS's answers (amendment 29 §5.6, §7.1): `check_only` answers 204 for the full hash, also once the key
    /// is verified, and 409 `key_mismatch` otherwise, also for the pending key's hash, and changes nothing; the
    /// reset record and `key.pending` decode, in the ring object and in the status (audit 1 D-3).
    func testTheWPRSAnswersDecode() async throws {
        guard let python = CrossCheck.python() else {
            throw XCTSkip("set RINGCORE_PYTHON to the backend's Python to run the cross-check")
        }
        let answers = try Self.backend(python, Self.takeOverScript, input: try await Self.takeOverBodies())
        func text(_ name: String) throws -> String { try XCTUnwrap(answers[name] as? String, name) }
        let ok = try XCTUnwrap(answers["check_ok"] as? [String: Any])
        let bad = try XCTUnwrap(answers["check_bad"] as? [String: Any])
        XCTAssertEqual(ok["status"] as? Int, 204)
        XCTAssertEqual(bad["status"] as? Int, 409)
        XCTAssertEqual(bad["code"] as? String, "key_mismatch")
        let checked = try await Self.client(json(200, try text("ring_checked"))).ring(serial: Self.serial)
        XCTAssertEqual(checked?.keyVerified, false, "check_only changes nothing")
        XCTAssertEqual((answers["verify"] as? [String: Any])?["status"] as? Int, 204)
        XCTAssertEqual((answers["check_verified"] as? [String: Any])?["status"] as? Int, 204)
        XCTAssertEqual(answers["check_verified_changed_nothing"] as? Bool, true, "check_only of a verified key changes nothing")
        let pending = try XCTUnwrap(answers["check_pending"] as? [String: Any])
        XCTAssertEqual(pending["status"] as? Int, 409)
        XCTAssertEqual(pending["code"] as? String, "key_mismatch")
        let resetRing = try await Self.client(json(200, try text("ring_reset"))).ring(serial: Self.serial)
        let reset = try XCTUnwrap(resetRing)
        XCTAssertEqual(reset.resetAtMs, 1_800_000_000_001)
        XCTAssertEqual(reset.resetDevice, "0000abcd")
        XCTAssertEqual(reset.repairDevice, "0000abcd")
        XCTAssertEqual(reset.resetAllowedUntilMs, 1_800_000_000_002)
        XCTAssertEqual(reset.resetAllowedDevice, "0000abcd")
        XCTAssertEqual(reset.resetAllowedToDevice, "0000abcd")
        XCTAssertEqual(reset.keyPending, RingInfo.PendingKey(fingerprint: KeyHash.fingerprint(key: Self.pendingKey, digest: CryptoKitDigest()),
                                                            device: "0000abcd", setAtMs: 1_800_000_000_003))
        let status = try await Self.client(json(200, try text("status_reset"))).status()
        XCTAssertEqual(status.rings.first { $0.serial == Self.serial }, reset, "the status's ring object is the ring's")
    }
}
#endif
