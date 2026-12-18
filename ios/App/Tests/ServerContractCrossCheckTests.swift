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
    import base64, json, os, sys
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

    store.clock_ms = lambda: 1800000000000   # the server's time, in every ring object
    sent = json.loads(sys.stdin.read())
    role.write_role("live")
    serial = "MADEUP0007"
    conn = db.connect()
    conn.execute("BEGIN IMMEDIATE")
    store.authorise_ring(conn, serial, store.clock_ms())
    conn.execute("COMMIT")
    conn.close()
    service.escrow_key("0000abcd", serial, sent["escrow"].encode())
    out = {"ring": body(service.get_ring(serial)), "status": body(service.status(False))}
    registration = json.dumps({"hardware_id": "HW5TEST", "firmware": "2.10.4", "bootloader": None, "api": None,
                               "tz": "Europe/Berlin", "utc_offset_s": 3600}).encode()
    out["register"] = body(service.register("0000abcd", serial, registration))
    headers = {name.lower(): value for name, value in sent["batch_headers"].items()}
    service.check_upload_headers(headers)
    out["receipts"] = [body(service.upload("0000abcd", headers, base64.b64decode(sent["batch"]))) for _ in range(2)]
    (Path(data) / keys.FILE_NAME).write_text("{not json")
    out["ring_unknown_key"] = body(service.get_ring(serial))
    out["status_unknown_key"] = body(service.status(False))
    out["errors"] = [error(507, "disk_low"), error(503, "busy", 30), error(429, "rate", 7), error(404, "unknown_ring"),
                     error(403, "ring_not_registered"), error(404, "not_found"), error(401, "bad_token")]
    from backend.src.api import app_routes
    from backend.src.ring import errors
    out["codes"] = sorted({*errors.ERRORS, *errors.UNLISTED_ERRORS, *app_routes.ERRORS})
    print(json.dumps(out))
    """

    func testTheServersAnswersDecode() async throws {
        guard let python = CrossCheck.python() else {
            throw XCTSkip("set RINGCORE_PYTHON to the backend's Python to run the cross-check")
        }
        // The app's own escrow body and upload, as ServerClient sends them.
        let batchId = "00000000-0000-4000-8000-000000000007", transport = ScriptedTransport([plain(204)])
        _ = await ServerClient(address: testAddress, token: testToken, transport: transport).upload(batch: sealedBatch(batchId, serial: "MADEUP0007"))
        let upload = try XCTUnwrap(transport.requests.first)
        let sent: [String: Any] = [
            "escrow": await Self.sent { try await $0.escrowKey(serial: "MADEUP0007", keyHex: Self.key.map { String(format: "%02x", $0) }.joined()) },
            "batch": Data(upload.body ?? []).base64EncodedString(), "batch_headers": upload.headers.filter { $0.key != "Authorization" },
        ]
        let answers = try Self.backend(python, Self.script, input: Array(try JSONSerialization.data(withJSONObject: sent)))
        func text(_ name: String) throws -> String { try XCTUnwrap(answers[name] as? String, name) }
        let client = Self.client

        // The ring as escrowed (A4): the server's fingerprint is the app's for the same key.
        let fingerprint = KeyHash.fingerprint(key: Array(0 ..< 16), digest: CryptoKitDigest())
        let authorised = RingInfo(serial: "MADEUP0007", state: "authorised", cutoverUtcMs: nil, resumeCursorMs: 0,
                                  recordsTotal: 0, keyEscrowed: true, keyFingerprint: fingerprint, keyVerified: false,
                                  confirmedCopies: 1, serverNowMs: 1_800_000_000_000)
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

        // The receipts of that upload, and of the same batch again.
        let receipts = try XCTUnwrap(answers["receipts"] as? [String]).map { UploadReceipt.parse(Array($0.utf8)) }
        XCTAssertEqual(receipts.map { $0?.status }, ["stored", "duplicate"])
        for receipt in receipts {
            XCTAssertEqual(receipt?.batchId, batchId)
            XCTAssertEqual(receipt?.received, goldenRecords.count)
            XCTAssertGreaterThan(receipt?.serverTimeMs ?? 0, 1_700_000_000_000)
        }
        XCTAssertEqual(receipts.first??.new, goldenRecords.count)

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

        // Audit M1: the log and the screen name every code the server has.
        let codes = try XCTUnwrap(answers["codes"] as? [String])
        XCTAssertGreaterThan(codes.count, 30)
        for code in codes { XCTAssertEqual(ServerError.label(code), code) }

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
    now_ms = store.clock_ms()
    store.clock_ms = lambda: now_ms   # every answer carries the server's time (server_now_ms)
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

    /// PKG-7 (rule CLEAN): the server's time, and the clean time the app's first registration reports, an hour before it.
    static let cleanNowMs: UInt64 = 1_800_000_000_000
    static let cleanMs: UInt64 = cleanNowMs - 3_600_000

    /// Two of the app's registrations, their clean times stored or not by the backend's own rule, and the ring after each.
    static let cleanTimeScript = """
    import json, os, sys
    data = os.environ["CRACKED_OURA_DATA_DIR"]
    from backend.src import database
    assert os.path.realpath(str(database.BASE_DIR)) == os.path.realpath(data), "not the scratch directory"
    database.init_db()
    from backend.src.ring import db, keys, role, service, store
    from starlette.responses import JSONResponse

    def body(payload):
        return JSONResponse(payload).body.decode()

    bodies = json.loads(sys.stdin.read())
    store.clock_ms = lambda: \(cleanNowMs)
    role.write_role("live")
    serial = "\(serial)"
    conn = db.connect()
    conn.execute("BEGIN IMMEDIATE")
    store.authorise_ring(conn, serial, \(createdAtMs))
    conn.execute("COMMIT")
    conn.close()
    keys.escrow(serial, bytes(range(16)), "0000abcd")
    out = {}
    for name in ("first", "second"):
        out[name + "_register"] = body(service.register("0000abcd", serial, bodies[name].encode()))
        out[name] = body(service.get_ring(serial))
    out["status"] = body(service.status(False))
    print(json.dumps(out))
    """

    /// PKG-7 (rule CLEAN), end to end: the clean time of the app's registration is stored by the backend, comes back in
    /// the ring object and is adopted 10 min earlier by an entry without one; a later registration does not move it.
    func testTheCleanTimeIsStoredOnceAndAdopted() async throws {
        guard let python = CrossCheck.python() else {
            throw XCTSkip("set RINGCORE_PYTHON to the backend's Python to run the cross-check")
        }
        let phoneNowMs = Self.cleanNowMs + 60_000   // the phone's clock a minute ahead of the server's
        func registration(_ cleanBeforeMs: UInt64) async -> String {
            await Self.sent(json(200, "{}")) {
                _ = try await $0.register(serial: Self.serial, hardwareId: nil, firmware: nil, bootloader: nil, api: nil,
                                          tz: "Europe/Berlin", utcOffsetSeconds: 3600, cleanBeforeMs: cleanBeforeMs,
                                          phoneNowMs: phoneNowMs)
            }
        }
        let bodies = ["first": await registration(Self.cleanMs), "second": await registration(Self.cleanMs + 1_800_000)]
        let answers = try Self.backend(python, Self.cleanTimeScript, input: Array(try JSONSerialization.data(withJSONObject: bodies)))
        var rings: [RingInfo] = []
        for name in ["first", "second"] {
            let answer = try XCTUnwrap(answers[name] as? String, name)
            let ring = try await Self.client(json(200, answer)).ring(serial: Self.serial)
            rings.append(try XCTUnwrap(ring))
            XCTAssertEqual(rings.last?.cleanBeforeMs, Self.cleanMs, name)
            XCTAssertEqual(rings.last?.serverNowMs, Self.cleanNowMs, name)
            let registered = try await Self.client(json(200, try XCTUnwrap(answers[name + "_register"] as? String))).register(
                serial: Self.serial, hardwareId: nil, firmware: nil, bootloader: nil, api: nil, tz: "Europe/Berlin",
                utcOffsetSeconds: 3600, phoneNowMs: phoneNowMs)
            XCTAssertEqual(registered, rings.last, "the registration's answer is the ring's")
        }
        let status = try await Self.client(json(200, try XCTUnwrap(answers["status"] as? String))).status()
        XCTAssertEqual(status.rings, [rings[1]], "the status's ring object is the ring's")

        let root = NSTemporaryDirectory() + "ouraring-clean-" + UUID().uuidString.lowercased()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let files = try DarwinFileStore(root: root + "/Ring")
        let store = StateStore(files: files, directory: files.root, notifier: SilentNotifier())
        try store.update { $0.rings[Self.serial] = FakeOutbox.ring(pending: false) }
        let mono = MonoReading(ms: 50)
        try store.noteCutovers(status.rings, phoneNowMs: phoneNowMs, mono: mono)
        let entry = try XCTUnwrap(try store.read().rings[Self.serial])
        XCTAssertEqual(entry.cleanBeforeMs, Self.cleanMs - 600_000)
        XCTAssertEqual(entry.cleanFrame, PhoneReading(wallMs: phoneNowMs, mono: mono))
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

    /// The facade through the backend's own app, middleware included: the requests DashboardClient makes (their
    /// made-up token replaced by one `create_device` mints here) against a database of three ring nights, then
    /// with the token off the facade, with a wrong certificate and revoked, and first on the empty database.
    /// The minted token is never printed: `shape` gives each of its letters and digits as one of the same class.
    static let facadeScript = """
    import json, os, re, sys
    data = os.environ["CRACKED_OURA_DATA_DIR"]
    from backend.src import database
    assert os.path.realpath(str(database.BASE_DIR)) == os.path.realpath(data), "not the scratch directory"
    database.init_db()
    from fastapi.testclient import TestClient
    from sqlalchemy import text
    from backend.src import insights
    from backend.src.api.main import app
    from backend.src.api.app_routes import app_error
    from backend.src.ring import devices, role

    role.write_role("live")
    asked = json.loads(sys.stdin.read())
    cert, other = "0123456789abcdef" * 2 + "01234567", "f" * 40
    _, device, _, dash = devices.create_device("phone", cert, with_dashboard=True)
    client = TestClient(app)

    def get(target, token=dash, cert=cert):
        r = client.get(target, headers={"Authorization": "Bearer " + token, "X-Client-Fingerprint": cert}, follow_redirects=False)
        return {"status": r.status_code, "body": r.text}

    def ask(name):
        request = asked[name]
        assert request["method"] == "GET"
        scheme, _, token = request["headers"]["Authorization"].partition(" ")
        assert scheme == "Bearer" and devices._parse_token(token, devices.DASHBOARD_PREFIX) == "0123abcd", "the app's token format"
        return get(request["target"])

    out = {"empty": ask("latest")}
    with database.engine.begin() as conn:
        for day, start, end, asleep in (("2026-12-08", "2026-12-07 22:50", "2026-12-08 06:40", 25800),
                                        ("2026-12-09", "2026-12-09 00:16", "2026-12-09 07:01", 23700),
                                        ("2026-12-10", "2026-12-09 23:59", "2026-12-10 07:30", 24000)):
            start, end = start + ":00.000000", end + ":00.000000"
            conn.execute(text(
                "INSERT INTO sleep_session (id, day, type, bedtime_start, bedtime_end, start_time, end_time, "
                "total_sleep_duration, time_in_bed, awake_time, efficiency, latency, average_hrv, average_heart_rate, "
                "lowest_heart_rate) VALUES (:id, :day, 'long_sleep', :s, :e, :s, :e, :asleep, 28200, 2400, 91, 600, 52, 57, 48)"
            ), {"id": "n-" + day, "day": day, "s": start, "e": end, "asleep": asleep})
    insights.invalidate_cache()
    out["latest"] = ask("latest")
    out["day"] = ask("day")
    out["none_that_day"] = ask("none_that_day")
    out["off_the_facade"] = get("/api/ring/v1/status")
    fixed = app_error("not_found")
    out["not_found"] = {"status": fixed.status_code, "body": fixed.body.decode()}
    out["device_token"] = get("/api/app/v1/today", token=device)
    out["wrong_certificate"] = get("/api/app/v1/today", cert=other)
    devices.revoke_device("phone-dash")
    out["revoked"] = ask("latest")
    out["shape"] = re.sub("[0-9]", "0", re.sub("[A-Z]", "A", re.sub("[a-z]", "a", dash[5:])))
    print(json.dumps(out))
    """

    func testTheFacadesAnswersDecode() async throws {
        guard let python = CrossCheck.python() else {
            throw XCTSkip("set RINGCORE_PYTHON to the backend's Python to run the cross-check")
        }
        func client(_ transport: HTTPTransport) -> DashboardClient {
            DashboardClient(address: testAddress, token: testDashboardToken, transport: transport, log: RecordingLog())
        }
        var asked: [String: Any] = [:]
        for (name, day) in [("latest", DashboardDay.latest), ("day", DashboardDay("2026-12-09")!), ("none_that_day", DashboardDay("2020-01-01")!)] {
            let transport = ScriptedTransport([plain(204)])
            _ = await client(transport).today(day)
            let request = try XCTUnwrap(transport.requests.first)
            asked[name] = ["method": request.method, "target": request.url.path + "?" + (request.url.query ?? ""), "headers": request.headers]
        }
        let answers = try Self.backend(python, Self.facadeScript, input: Array(try JSONSerialization.data(withJSONObject: asked)))
        func answer(_ name: String) async throws -> (DashboardAnswer, body: String) {
            let one = try XCTUnwrap(answers[name] as? [String: Any], name)
            let body = try XCTUnwrap(one["body"] as? String)
            return (await client(ScriptedTransport([json(try XCTUnwrap(one["status"] as? Int), body)])).today(.latest), body)
        }
        for (name, expected) in [("empty", DashboardAnswer.noData), ("none_that_day", .noData), ("off_the_facade", .needsUpdate), ("not_found", .needsUpdate),
                                 ("device_token", .needsUpdate), ("wrong_certificate", .refused), ("revoked", .refused)] {
            let (got, body) = try await answer(name)
            XCTAssertEqual(got, expected, "\(name): \(body)")
        }
        let (latest, latestBody) = try await answer("latest"), (day, dayBody) = try await answer("day")
        try DashboardSectionsTests.check(Array(latestBody.utf8), "latest")
        try DashboardSectionsTests.check(Array(dayBody.utf8), "day")
        guard case .page(let last) = latest, case .page(let shown) = day else { return XCTFail("\(latest) \(day)") }
        XCTAssertEqual([last.prevDay?.text, last.day.text, last.nextDay?.text], ["2026-12-09", "2026-12-10", nil])
        XCTAssertEqual([shown.prevDay?.text, shown.day.text, shown.nextDay?.text], ["2026-12-08", "2026-12-09", "2026-12-10"])
        guard case .night(let night)? = shown.sections.first(where: { $0.kind == "night" })?.content else { return XCTFail("no night") }
        XCTAssertEqual(night.items.first { $0.id == "night.bedtime" }?.display, "00:16")
        // A minted token has the form the app accepts (its id's letters are a to f).
        let shape = try XCTUnwrap(answers["shape"] as? String)
        XCTAssertNotNil(DashboardToken("cod1_" + shape), shape)
    }

    /// Amendment 30 §4's answers as dash-token-delivery.md §2.2 gives them.
    static let granted = "{\"contract\": 1, \"token\": \"\(testDashboardTokenText)\"}"
    static let notGranted = "{\"detail\": \"Dashboard access is not granted to this phone now.\", \"code\": \"dashboard_not_granted\"}"

    private func checkGrantAnswers(_ ok: ScriptedTransport.Answer, _ refused: ScriptedTransport.Answer, _ name: String) async {
        let code = DashboardCode(typed: "ABCD-EFGH")!
        guard case .granted(_, testConnection) = await Self.client(ok).grant(code, over: testConnection, log: RecordingLog()) else { return XCTFail(name) }
        guard case .failed(.notGranted) = await Self.client(refused).grant(code, over: testConnection, log: RecordingLog()) else { return XCTFail(name) }
    }

    func testTheGrantAnswersOfTheDesignDecode() async {
        await checkGrantAnswers(json(200, Self.granted), json(409, Self.notGranted), "the design's")
    }

    /// The app's own request against the backend's endpoint: a wrong code, the code of `devices.grant_dashboard` (§2.4)
    /// and the same code again. The minted token and the code stay in Python: the body comes back with each letter
    /// and digit of the token as one of the same class.
    static let grantScript = """
    import json, os, re, sys
    data = os.environ["CRACKED_OURA_DATA_DIR"]
    from backend.src import database
    assert os.path.realpath(str(database.BASE_DIR)) == os.path.realpath(data), "not the scratch directory"
    database.init_db()
    from fastapi.testclient import TestClient
    from backend.src.api.main import app
    from backend.src.ring import devices, role

    asked = json.loads(sys.stdin.read())
    role.write_role("live")
    cert = "0123456789abcdef" * 2 + "01234567"
    _, device = devices.create_device("phone", cert)
    code = devices.grant_dashboard("phone")[0].replace("-", "")
    client = TestClient(app)
    assert re.fullmatch('[{]"code":"[A-HJ-NP-Z2-9]{8}"[}]', asked["body"]), "the app's body"

    def post(code):
        headers = {**asked["headers"], "Authorization": "Bearer " + device, "X-Client-Fingerprint": cert}
        r = client.post(asked["target"], content=asked["body"].replace("ABCDEFGH", code), headers=headers)
        body = re.sub("cod1_[A-Za-z0-9_-]*", lambda m: "cod1_" + re.sub("[0-9]", "0", re.sub("[A-Z]", "A", re.sub("[a-z]", "a", m[0][5:]))), r.text)
        return {"status": r.status_code, "body": body}

    wrong = "22222222" if code != "22222222" else "33333333"
    print(json.dumps({"wrong": post(wrong), "right": post(code), "again": post(code)}))
    """

    /// The backend's own answers decode, and its endpoint takes the app's own request.
    func testTheBackendsGrantAnswersDecode() async throws {
        guard let python = CrossCheck.python() else {
            throw XCTSkip("set RINGCORE_PYTHON to the backend's Python to run the cross-check")
        }
        let transport = ScriptedTransport([plain(204)])
        _ = await ServerClient(address: testAddress, token: testToken, transport: transport).dashboardToken(code: DashboardCode(typed: "ABCD-EFGH")!)
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.method, "POST")
        let asked: [String: Any] = ["target": request.url.path, "headers": request.headers, "body": String(decoding: request.body ?? [], as: UTF8.self)]
        let answers = try Self.backend(python, Self.grantScript, input: Array(try JSONSerialization.data(withJSONObject: asked)))
        func answer(_ name: String) throws -> ScriptedTransport.Answer {
            let one = try XCTUnwrap(answers[name] as? [String: Any], name)
            return json(try XCTUnwrap(one["status"] as? Int), try XCTUnwrap(one["body"] as? String))
        }
        await checkGrantAnswers(try answer("right"), try answer("wrong"), "the backend's")
        await checkGrantAnswers(try answer("right"), try answer("again"), "the backend's, the code used twice")
    }
}
#endif
