// ServerClient: the requests of endpoints 1 to 6 and the reading of their answers (design v3 A1, A3,
// A4, B1, C), the server address and token rules, and the mapping of URL errors. The real transport
// (URLSession with the TLS delegate) needs a phone; everything above it is here.
//
// The key of design C's shared vector (4431967d...) is test data from open_oura
// (crates/oura-link/src/client.rs:943), under its licence:
//
//   MIT License
//
//   Copyright (c) 2026 Thomas Marchand
//
//   Permission is hereby granted, free of charge, to any person obtaining a copy
//   of this software and associated documentation files (the "Software"), to deal
//   in the Software without restriction, including without limitation the rights
//   to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//   copies of the Software, and to permit persons to whom the Software is
//   furnished to do so, subject to the following conditions:
//
//   The above copyright notice and this permission notice shall be included in all
//   copies or substantial portions of the Software.
//
//   THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//   IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//   FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//   AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//   LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//   OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//   SOFTWARE.

import Foundation
import RingCore
import XCTest
@testable import OuraRing

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

#if canImport(Security)
import Security   // tls_protocol_version_t
#endif

final class ServerClientTests: XCTestCase {
    private var transport = ScriptedTransport()
    private var client: ServerClient!

    override func setUp() {
        transport = ScriptedTransport()
        client = ServerClient(address: testAddress, token: testToken, transport: transport)
    }

    /// Amendment 30 §4: the dashboard token for the owner's one-time code.
    func testTheDashboardTokenRequestAndItsAnswers() async throws {
        let code = try XCTUnwrap(DashboardCode(typed: "abcd-efgh"))
        transport.then(json(200, "{\"contract\": 1, \"token\": \"\(testDashboardTokenText)\", \"later\": 1}"))
        guard case .ok(let token) = await client.dashboardToken(code: code) else { return XCTFail("a 200 with a token") }
        XCTAssertEqual(token, testDashboardToken)
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.url.absoluteString, "https://ring.example.test:27443/api/ring/v1/dashboard-token", "no code in the URL")
        XCTAssertEqual(request.body, Array("{\"code\":\"ABCDEFGH\"}".utf8))
        XCTAssertEqual(request.headers, ["Authorization": "Bearer " + testTokenText, "Accept": "application/json",
                                         "Content-Type": "application/json", "Content-Length": "19"])
        // A 200 without a dashboard token is not an answer.
        for body in ["", "{}", "{\"contract\": 1}", "{\"contract\": 1, \"token\": null}", "{\"contract\": 1, \"token\": \"\(testTokenText)\"}",
                     "{\"contract\": 1, \"token\": \"\(testDashboardTokenText)x\"}", "{\"contract\": 2, \"token\": \"\(testDashboardTokenText)\"}",
                     "{\"token\": \"\(testDashboardTokenText)\"}"] {
            transport.then(json(200, body))
            guard case .refused(let error) = await client.dashboardToken(code: code) else { return XCTFail("accepted a body of \(body.count)") }
            XCTAssertEqual(error, ServerError(status: 200, code: ServerClient.badResponse, retryAfter: nil))
        }
    }

    static let ringObject = """
    {"serial": "SYNTHETIC0001", "hardware_id": "HW5TEST", "firmware": "2.10.4", "state": "registered",
     "registered_at_ms": 1800000000000, "cutover_at": "2027-01-15T21:30:00", "cutover_utc_ms": 1800000000000,
     "end_at": null, "end_utc_ms": null, "battery": {"percent": 80, "at_ms": 1800000000000},
     "records_total": 1234, "resume_cursor_ms": 1221433268,
     "last_upload": null, "last_record_local": null, "records_24h": 0, "volume_warning": false,
     "decode": {"version": 1, "pending": false},
     "key": {"escrowed": true, "fingerprint": "bdf60c75ce75c838", "verified": false,
             "offline_copy_confirmed": true, "confirmed_copies": 1, "warning": "one copy"},
     "some_future_key": [1, 2, 3]}
    """

    static let ringInfo = RingInfo(serial: "SYNTHETIC0001", state: "registered", cutoverUtcMs: 1_800_000_000_000,
                                   resumeCursorMs: 1_221_433_268, recordsTotal: 1234, keyEscrowed: true,
                                   keyFingerprint: "bdf60c75ce75c838", keyVerified: false, confirmedCopies: 1,
                                   hardwareId: "HW5TEST")

    private func assertAuthorised(_ request: HTTPRequest, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(request.headers["Authorization"], "Bearer " + testTokenText, file: file, line: line)
        XCTAssertNil(request.headers.keys.first { $0.lowercased() == "x-client-fingerprint" }, file: file, line: line)
        XCTAssertEqual(request.url.host, "ring.example.test", file: file, line: line)
        XCTAssertEqual(request.url.port, 27443, file: file, line: line)
        XCTAssertEqual(request.url.scheme, "https", file: file, line: line)
        XCTAssertFalse(request.url.absoluteString.contains("cor1_"), file: file, line: line)
        XCTAssertFalse(String(decoding: request.body ?? [], as: UTF8.self).contains("cor1_"), file: file, line: line)
    }

    // MARK: GET status

    func testStatus() async throws {
        transport.then(json(200, """
        {"contract": 1, "role": "live", "server_time_ms": 1800000000123,
         "rings": [\(Self.ringObject)], "backup": {"last_ok_at_ms": 1799999000000}, "unknown": true}
        """))
        let status = try await client.status()
        XCTAssertEqual(status, ServerStatus(role: "live", serverTimeMs: 1_800_000_000_123, rings: [Self.ringInfo],
                                            backupLastOkMs: 1_799_999_000_000))
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.url.path, "/api/ring/v1/status")
        XCTAssertNil(request.body)
        assertAuthorised(request)
    }

    /// m-D6: the server's actual answers while ring_keys.json cannot be read (its `UNKNOWN_KEY_BLOCK`, bytes as
    /// backend/src/api/ring_routes.py sends them, generated with the backend in a scratch directory): the key's
    /// flags are null, which is "unknown", not a bad answer. ServerContractCrossCheckTests makes them afresh.
    static let unknownKeyStatus = #"{"contract":1,"role":"live","server_time_ms":1796887574617,"rings":[{"serial":"MADEUP0007","hardware_id":"HW5TEST","firmware":"2.10.4","state":"registered","registered_at_ms":1796887574575,"cutover_at":"2026-12-10T08:26:14","cutover_utc_ms":1796887574575,"cutover_clamped_from_ms":null,"end_at":null,"end_utc_ms":null,"battery":null,"records_total":0,"resume_cursor_ms":0,"last_upload":null,"last_new_records_received_ms":null,"last_record_local":null,"records_24h":0,"volume_warning":false,"export_rows_after_cutover":0,"decode":{"version":0,"pending":false,"last_ok_at_ms":null,"last_error":null,"undated_records":0,"outside_interval_records":0,"approx_dated_records":0,"ambiguous_records":0,"collided_rows":0,"failed_records":0,"failed_chunks":[],"undated_windows":0,"far_windows":0},"key":{"escrowed":null,"fingerprint":null,"verified":null,"offline_copy_confirmed":null,"confirmed_copies":0,"warning":"The ring-key file cannot be read, so the key's copies are unknown. Check ring_keys.json in the data folder; uploads still work."}}],"backup":{"last_ok_at_ms":null},"import_retry":{"count":0,"oldest_age_s":null,"retryable_sha256":null,"retryable_age_s":null}}"#
    static let unknownKeyRing = #"{"serial":"MADEUP0007","hardware_id":"HW5TEST","firmware":"2.10.4","state":"registered","registered_at_ms":1796887574575,"cutover_at":"2026-12-10T08:26:14","cutover_utc_ms":1796887574575,"cutover_clamped_from_ms":null,"end_at":null,"end_utc_ms":null,"battery":null,"records_total":0,"resume_cursor_ms":0,"last_upload":null,"last_new_records_received_ms":null,"last_record_local":null,"records_24h":0,"volume_warning":false,"export_rows_after_cutover":0,"decode":{"version":0,"pending":false,"last_ok_at_ms":null,"last_error":null,"undated_records":0,"outside_interval_records":0,"approx_dated_records":0,"ambiguous_records":0,"collided_rows":0,"failed_records":0,"failed_chunks":[],"undated_windows":0,"far_windows":0},"key":{"escrowed":null,"fingerprint":null,"verified":null,"offline_copy_confirmed":null,"confirmed_copies":0,"warning":"The ring-key file cannot be read, so the key's copies are unknown. Check ring_keys.json in the data folder; uploads still work."}}"#

    func testTheServersUnknownKeyBlockDecodes() async throws {
        let unknown = RingInfo(serial: "MADEUP0007", state: "registered", cutoverUtcMs: 1_796_887_574_575, resumeCursorMs: 0,
                               recordsTotal: 0, keyEscrowed: nil, keyFingerprint: nil, keyVerified: nil, confirmedCopies: 0,
                               hardwareId: "HW5TEST")
        transport.then(json(200, Self.unknownKeyStatus))
        let status = try await client.status()
        XCTAssertEqual(status, ServerStatus(role: "live", serverTimeMs: 1_796_887_574_617, rings: [unknown], backupLastOkMs: nil))
        transport.then(json(200, Self.unknownKeyRing))
        let ring = try await client.ring(serial: "MADEUP0007")
        XCTAssertEqual(ring, unknown)
    }

    func testStatusWithNoBackupAndNoRings() async throws {
        transport.then(json(200, "{\"contract\": 1, \"role\": \"scratch\", \"server_time_ms\": 5, \"rings\": [], "
            + "\"backup\": {\"last_ok_at_ms\": null}}"))
        let status = try await client.status()
        XCTAssertEqual(status, ServerStatus(role: "scratch", serverTimeMs: 5, rings: [], backupLastOkMs: nil))
    }

    func testStatusThatIsNotTheDocumentedObject() async {
        for body in [
            "{\"contract\": 2, \"role\": \"live\", \"server_time_ms\": 5, \"rings\": [], \"backup\": {}}",
            "{\"role\": \"live\", \"server_time_ms\": 5, \"rings\": [], \"backup\": {}}",
            "{\"contract\": 1, \"role\": \"live\", \"server_time_ms\": 5, \"rings\": []}",
            "{\"contract\": 1, \"role\": \"live\", \"server_time_ms\": -5, \"rings\": [], \"backup\": {}}",
            "<html>hello</html>",
            "",
        ] {
            transport.then(json(200, body))
            let result = await client.statusCall()
            guard case .refused(let error) = result else { return XCTFail("accepted: \(body)") }
            XCTAssertEqual(error, ServerError(status: 200, code: "bad_response", retryAfter: nil))
        }
    }

    func testStatusErrors() async {
        transport.then(errorBody(401, "bad_token"))
        await assertThrows(ServerError(status: 401, code: "bad_token", retryAfter: nil)) { _ = try await self.client.status() }
        transport.then(errorBody(503, "busy", retryAfter: "30"))
        await assertThrows(ServerError(status: 503, code: "busy", retryAfter: 30)) { _ = try await self.client.status() }
        transport.then(plain(400, "<html>No required SSL certificate was sent</html>"))
        await assertThrows(ServerError(status: 400, code: nil, retryAfter: nil)) { _ = try await self.client.status() }
        transport.then(.failure(.tls))
        await assertThrows(ServerError(status: nil, code: nil, retryAfter: nil)) { _ = try await self.client.status() }
        transport.then(.failure(.closedWithoutResponse))
        guard case .noAnswer(.closedWithoutResponse) = await client.statusCall() else { return XCTFail() }
    }

    // MARK: GET rings/{serial}

    func testRing() async throws {
        transport.then(json(200, Self.ringObject))
        let ring = try await client.ring(serial: "SYNTHETIC0001")
        XCTAssertEqual(ring, Self.ringInfo)
        XCTAssertEqual(transport.requests.first?.url.path, "/api/ring/v1/rings/SYNTHETIC0001")
        XCTAssertEqual(transport.requests.first?.method, "GET")
        assertAuthorised(transport.requests[0])
    }

    func testRingUnknownIsNilAndOther404sThrow() async throws {
        transport.then(errorBody(404, "unknown_ring"))
        let unknown = try await client.ring(serial: "SYNTHETIC0009")
        XCTAssertNil(unknown)
        transport.then(errorBody(404, "not_found"))
        await assertThrows(ServerError(status: 404, code: "not_found", retryAfter: nil)) {
            _ = try await self.client.ring(serial: "SYNTHETIC0009")
        }
        transport.then(plain(404))
        await assertThrows(ServerError(status: 404, code: nil, retryAfter: nil)) {
            _ = try await self.client.ring(serial: "SYNTHETIC0009")
        }
    }

    func testRingObjectThatIsNotTheDocumentedOne() async {
        let withoutKey = Self.ringObject.replacingOccurrences(of: "\"key\":", with: "\"keys\":")
        let boolAsNumber = Self.ringObject.replacingOccurrences(of: "\"escrowed\": true", with: "\"escrowed\": 1")
        let stateMissing = Self.ringObject.replacingOccurrences(of: "\"state\": \"registered\",", with: "")
        for body in [withoutKey, boolAsNumber, stateMissing, "[]"] {
            transport.then(json(200, body))
            await assertThrows(ServerError(status: 200, code: "bad_response", retryAfter: nil)) {
                _ = try await self.client.ring(serial: "SYNTHETIC0001")
            }
        }
    }

    func testABadSerialSendsNothing() async {
        for serial in ["", "ABC/DEF", "../status", "a b", "SYNTHETIC0001?x=1", String(repeating: "A", count: 33), "ÄBC",
                       "abc%2f"] {
            await assertThrows(ServerError(status: nil, code: "bad_argument", retryAfter: nil)) {
                _ = try await self.client.ring(serial: serial)
            }
            await assertThrows(ServerError(status: nil, code: "bad_argument", retryAfter: nil)) {
                try await self.client.escrowKey(serial: serial, keyHex: String(repeating: "a", count: 32))
            }
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    // MARK: PUT key, key/verified

    func testEscrowKey() async throws {
        transport.then(plain(204))
        try await client.escrowKey(serial: "SYNTHETIC0001", keyHex: "4431967d8bacc2659743142b68391d9a")
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.method, "PUT")
        XCTAssertEqual(request.url.path, "/api/ring/v1/rings/SYNTHETIC0001/key")
        XCTAssertEqual(request.body, Array("{\"key_hex\":\"4431967d8bacc2659743142b68391d9a\"}".utf8))
        XCTAssertEqual(request.headers["Content-Type"], "application/json")
        XCTAssertEqual(request.headers["Content-Length"], String(request.body?.count ?? -1))
        XCTAssertEqual(request.headers["Authorization"], "Bearer " + testTokenText)
    }

    func testEscrowNeedsExactly204() async {
        transport.then(plain(200))
        await assertThrows(ServerError(status: 200, code: nil, retryAfter: nil)) {
            try await self.client.escrowKey(serial: "SYNTHETIC0001", keyHex: "4431967d8bacc2659743142b68391d9a")
        }
        transport.then(errorBody(409, "key_exists"))
        await assertThrows(ServerError(status: 409, code: "key_exists", retryAfter: nil)) {
            try await self.client.escrowKey(serial: "SYNTHETIC0001", keyHex: "4431967d8bacc2659743142b68391d9a")
        }
    }

    func testABadKeyOrHashSendsNothing() async {
        for key in ["", "4431967D8BACC2659743142B68391D9A", String(repeating: "a", count: 31),
                    String(repeating: "a", count: 33), String(repeating: "g", count: 32)] {
            await assertThrows(ServerError(status: nil, code: "bad_argument", retryAfter: nil)) {
                try await self.client.escrowKey(serial: "SYNTHETIC0001", keyHex: key)
            }
        }
        for hash in ["", String(repeating: "a", count: 63), String(repeating: "A", count: 64)] {
            await assertThrows(ServerError(status: nil, code: "bad_argument", retryAfter: nil)) {
                try await self.client.markKeyVerified(serial: "SYNTHETIC0001", keySha256: hash, offlineCopyConfirmed: true)
            }
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testMarkKeyVerified() async throws {
        let hash = "bdf60c75ce75c838145176c02d80c213148a23fbea90f47c30a5404497f16a3f"
        transport.then(plain(204))
        transport.then(errorBody(409, "key_mismatch"))
        try await client.markKeyVerified(serial: "SYNTHETIC0001", keySha256: hash, offlineCopyConfirmed: true)
        await assertThrows(ServerError(status: 409, code: "key_mismatch", retryAfter: nil)) {
            try await self.client.markKeyVerified(serial: "SYNTHETIC0001", keySha256: hash, offlineCopyConfirmed: false)
        }
        XCTAssertEqual(transport.requests.map(\.url.path), ["/api/ring/v1/rings/SYNTHETIC0001/key/verified",
                                                            "/api/ring/v1/rings/SYNTHETIC0001/key/verified"])
        XCTAssertEqual(transport.requests[0].body,
                       Array("{\"key_sha256\":\"\(hash)\",\"offline_copy_confirmed\":true}".utf8))
        XCTAssertEqual(transport.requests[1].body,
                       Array("{\"key_sha256\":\"\(hash)\",\"offline_copy_confirmed\":false}".utf8))
        XCTAssertEqual(transport.requests[0].method, "PUT")
    }

    /// Amendment 29 §6.2: `check_only` is sent only when true, so the old server (which takes exactly two
    /// keys) still reads every other call.
    func testCheckOnlyIsSentOnlyWhenTrue() async throws {
        let hash = "bdf60c75ce75c838145176c02d80c213148a23fbea90f47c30a5404497f16a3f"
        transport.then(plain(204))
        transport.then(plain(204))
        try await client.markKeyVerified(serial: "SYNTHETIC0001", keySha256: hash, offlineCopyConfirmed: false, checkOnly: true)
        try await client.markKeyVerified(serial: "SYNTHETIC0001", keySha256: hash, offlineCopyConfirmed: false, checkOnly: false)
        XCTAssertEqual(transport.requests.map { String(decoding: $0.body ?? [], as: UTF8.self) }, [
            "{\"check_only\":true,\"key_sha256\":\"\(hash)\",\"offline_copy_confirmed\":false}",
            "{\"key_sha256\":\"\(hash)\",\"offline_copy_confirmed\":false}",
        ])
    }

    // MARK: PUT rings/{serial}

    func testRegister() async throws {
        transport.then(json(200, Self.ringObject))
        let ring = try await client.register(serial: "SYNTHETIC0001", hardwareId: "HW\"5\\\u{1}", firmware: "2.10.4",
                                             bootloader: nil, api: "1.2.3", tz: "America/St_Johns",
                                             utcOffsetSeconds: -12600, phoneNowMs: 5)
        XCTAssertEqual(ring, Self.ringInfo)
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.method, "PUT")
        XCTAssertEqual(request.url.path, "/api/ring/v1/rings/SYNTHETIC0001")
        XCTAssertEqual(String(decoding: request.body ?? [], as: UTF8.self),
                       "{\"api\":\"1.2.3\",\"bootloader\":null,\"firmware\":\"2.10.4\",\"hardware_id\":\"HW\\\"5\\\\\\u0001\","
                       + "\"tz\":\"America/St_Johns\",\"utc_offset_s\":-12600}")
        // The body is JSON the server can read back to the same values.
        let decoded = try JSONSerialization.jsonObject(with: Data(request.body ?? [])) as? [String: Any]
        XCTAssertEqual(decoded?["hardware_id"] as? String, "HW\"5\\\u{1}")
        XCTAssertTrue(decoded?["bootloader"] is NSNull)
        XCTAssertEqual((decoded?["utc_offset_s"] as? NSNumber)?.intValue, -12600)
        XCTAssertLessThan(request.body?.count ?? 0, 4096)
    }

    /// Amendment 29 §6.2: `start_hint_ms` is sent only when the phone noted a cutover.
    func testRegisterSendsTheHintOnlyWhenSet() async throws {
        transport.then(json(200, Self.ringObject))
        transport.then(json(200, Self.ringObject))
        _ = try await client.register(serial: "SYNTHETIC0001", hardwareId: nil, firmware: nil, bootloader: nil, api: nil,
                                      tz: "UTC", utcOffsetSeconds: 0, startHintMs: 1_700_000_000_000, phoneNowMs: 5)
        _ = try await client.register(serial: "SYNTHETIC0001", hardwareId: nil, firmware: nil, bootloader: nil, api: nil,
                                      tz: "UTC", utcOffsetSeconds: 0, startHintMs: nil, phoneNowMs: 5)
        XCTAssertEqual(transport.requests.map { String(decoding: $0.body ?? [], as: UTF8.self) }, [
            "{\"api\":null,\"bootloader\":null,\"firmware\":null,\"hardware_id\":null,"
                + "\"start_hint_ms\":1700000000000,\"tz\":\"UTC\",\"utc_offset_s\":0}",
            "{\"api\":null,\"bootloader\":null,\"firmware\":null,\"hardware_id\":null,\"tz\":\"UTC\",\"utc_offset_s\":0}",
        ])
    }

    /// PKG-7: `clean_before_ms` and `phone_now_ms` go together, only when a clean time is reported; a value the wire
    /// cannot hold is refused before anything is sent.
    func testRegisterSendsTheCleanTimeWithThePhonesClock() async throws {
        transport.then(json(200, Self.ringObject))
        func register(_ clean: UInt64?, _ now: UInt64) async throws {
            _ = try await client.register(serial: "SYNTHETIC0001", hardwareId: nil, firmware: nil, bootloader: nil, api: nil,
                                          tz: "UTC", utcOffsetSeconds: 0, cleanBeforeMs: clean, phoneNowMs: now)
        }
        try await register(1_799_999_000_000, 1_800_000_000_000)
        XCTAssertEqual(transport.requests.map { String(decoding: $0.body ?? [], as: UTF8.self) }, [
            "{\"api\":null,\"bootloader\":null,\"clean_before_ms\":1799999000000,\"firmware\":null,\"hardware_id\":null,"
                + "\"phone_now_ms\":1800000000000,\"tz\":\"UTC\",\"utc_offset_s\":0}",
        ])
        await assertThrows(ServerClient.refusedLocally) { try await register(UInt64.max, 5) }
        await assertThrows(ServerClient.refusedLocally) { try await register(nil, UInt64.max) }
        XCTAssertEqual(transport.requests.count, 1)
    }

    /// PKG-7: the two keys decode; a server from before them sends neither (testRing); a clean time after the server's own
    /// clock, or without one, is none.
    func testTheCleanTimeDecodes() async throws {
        func ring(_ keys: String) async throws -> RingInfo? {
            transport.then(json(200, Self.ringObject.replacingOccurrences(of: "\"some_future_key\"", with: keys + "\"some_future_key\"")))
            return try await client.ring(serial: "SYNTHETIC0001")
        }
        var expected = Self.ringInfo
        expected.cleanBeforeMs = 1_799_999_000_000
        expected.serverNowMs = 1_800_000_000_000
        let both = try await ring("\"clean_before_ms\": 1799999000000, \"server_now_ms\": 1800000000000, ")
        XCTAssertEqual(both, expected)
        expected.cleanBeforeMs = nil
        let none = try await ring("\"clean_before_ms\": null, \"server_now_ms\": 1800000000000, ")
        XCTAssertEqual(none, expected)
        let late = try await ring("\"clean_before_ms\": 1800000000001, \"server_now_ms\": 1800000000000, ")
        XCTAssertEqual(late, expected)
        let huge = try await ring("\"clean_before_ms\": 18446744073709551615, \"server_now_ms\": 1800000000000, ")
        XCTAssertEqual(huge, expected)
        let alone = try await ring("\"clean_before_ms\": 1799999000000, ")
        XCTAssertEqual(alone, Self.ringInfo)
    }

    /// Amendment 29 §7.1: every new field of the ring object decodes; absent ones are nil (testRing).
    func testTheTakeOverFieldsDecode() async throws {
        let object = Self.ringObject
            .replacingOccurrences(of: "\"last_upload\": null", with: "\"last_upload\": {\"at_ms\": 1800000000004, "
                + "\"device\": \"old phone\", \"records\": 42}, \"reset_at_ms\": 1800000000001, "
                + "\"reset_device\": \"phone a\", \"repair_device\": \"phone b\", \"reset_allowed_until_ms\": 1800000000002, "
                + "\"reset_allowed_device\": \"phone c\", \"reset_allowed_to_device\": \"phone d\"")
            .replacingOccurrences(of: "\"warning\": \"one copy\"", with: "\"warning\": \"one copy\", \"pending\": "
                + "{\"fingerprint\": \"0123456789abcdef\", \"device\": \"phone e\", \"set_at_ms\": 1800000000003}")
        XCTAssertNotEqual(object, Self.ringObject)
        transport.then(json(200, object))
        var expected = Self.ringInfo
        expected.resetAtMs = 1_800_000_000_001
        expected.resetDevice = "phone a"
        expected.repairDevice = "phone b"
        expected.resetAllowedUntilMs = 1_800_000_000_002
        expected.resetAllowedDevice = "phone c"
        expected.resetAllowedToDevice = "phone d"
        expected.keyPending = RingInfo.PendingKey(fingerprint: "0123456789abcdef", device: "phone e", setAtMs: 1_800_000_000_003)
        expected.lastUpload = RingInfo.LastUpload(atMs: 1_800_000_000_004, device: "old phone", records: 42)
        let ring = try await client.ring(serial: "SYNTHETIC0001")
        XCTAssertEqual(ring, expected)
    }

    func testRegisterRefused() async {
        transport.then(errorBody(409, "another_ring_active"))
        await assertThrows(ServerError(status: 409, code: "another_ring_active", retryAfter: nil)) {
            _ = try await self.client.register(serial: "SYNTHETIC0001", hardwareId: nil, firmware: nil, bootloader: nil,
                                               api: nil, tz: "UTC", utcOffsetSeconds: 0, phoneNowMs: 5)
        }
    }

    // MARK: Pieces

    func testJSONBodyEscapesWhatJSONRequires() throws {
        let text = "a\"b\\c/d\n\t\u{0}\u{1f}\u{7f}é😀"
        let body = JSONBody.object([("z", .string(text)), ("a", .int(-1)), ("m", .bool(false)), ("n", .null)])
        XCTAssertTrue(String(decoding: body, as: UTF8.self).hasPrefix("{\"a\":-1,\"m\":false,\"n\":null,\"z\":"))
        let decoded = try JSONSerialization.jsonObject(with: Data(body)) as? [String: Any]
        XCTAssertEqual(decoded?["z"] as? String, text)
    }

    func testErrorCodesAreMachineCodesOnly() {
        XCTAssertEqual(ErrorBody.code(Array("{\"detail\": \"x\", \"code\": \"bad_token\"}".utf8)), "bad_token")
        XCTAssertEqual(ErrorBody.code(Array("{\"code\": \"rate\"}".utf8)), "rate")
        for body in ["", "<html>", "{}", "{\"code\": 5}", "{\"code\": null}", "{\"code\": \"\"}", "{\"code\": \"Bad\"}",
                     "{\"code\": \"bad token\"}", "{\"code\": \"bad\\ntoken\"}",
                     "{\"code\": \"\(String(repeating: "a", count: 65))\"}", "[\"code\"]"] {
            XCTAssertNil(ErrorBody.code(Array(body.utf8)), body)
        }
        XCTAssertEqual(ErrorBody.code(Array("{\"code\": \"\(String(repeating: "a", count: 64))\"}".utf8)),
                       String(repeating: "a", count: 64))
    }

    func testUploadReceipt() {
        let id = testBatchId(1)
        guard case .success(let ok) = stored(id, new: 3) else { return XCTFail() }
        XCTAssertEqual(UploadReceipt.parse(ok.body),
                       UploadReceipt(status: "stored", batchId: id, received: 2, new: 3, serverTimeMs: 1_800_000_000_000))
        for status in ["queued", "STORED", ""] {
            guard case .success(let bad) = stored(id, status: status) else { return XCTFail() }
            XCTAssertNil(UploadReceipt.parse(bad.body), status)
        }
        XCTAssertNil(UploadReceipt.parse(Array("{\"status\": \"stored\"}".utf8)))
    }

    func testUploadOutcome() async {
        let id = testBatchId(1)
        transport.then(stored(id))
        transport.then(errorBody(429, "rate", retryAfter: "17"))
        transport.then(.failure(.timeout))
        let ok = await client.upload(batch: [1, 2, 3])
        let limited = await client.upload(batch: [1, 2, 3])
        let lost = await client.upload(batch: [1, 2, 3])
        XCTAssertEqual(ok, .answered(status: 200, code: nil, retryAfter: nil,
                                     receipt: UploadReceipt(status: "stored", batchId: id, received: 2, new: 2,
                                                            serverTimeMs: 1_800_000_000_000)))
        XCTAssertEqual(limited, .answered(status: 429, code: "rate", retryAfter: 17, receipt: nil))
        XCTAssertEqual(lost, .noAnswer(.timeout))
    }

    // MARK: The server address

    /// The rules of main's backend/src/cli.py `_base_url` (BundleCLICrossCheckTests compares the two over
    /// thousands of addresses; these are the cases worth reading).
    func testServerAddressesThatAreAccepted() {
        let cases: [(String, String, String, Int, String)] = [
            ("https://ring.example.test:27443", "https://ring.example.test:27443", "ring.example.test", 27443,
             "ring.example.test:27443"),
            ("https://Ring.Example.TEST", "https://Ring.Example.TEST", "ring.example.test", 443, "ring.example.test"),
            ("HTTPS://h/", "https://h", "h", 443, "h"),
            ("hTTps://h:8443/", "https://h:8443", "h", 8443, "h:8443"),
            ("https://10.0.0.5:8443", "https://10.0.0.5:8443", "10.0.0.5", 8443, "10.0.0.5:8443"),
            ("https://0.0.0.0", "https://0.0.0.0", "0.0.0.0", 443, "0.0.0.0"),
            ("https://1.2.3.4a", "https://1.2.3.4a", "1.2.3.4a", 443, "1.2.3.4a"),
            ("https://[::1]:8443", "https://[::1]:8443", "::1", 8443, "[::1]:8443"),
            ("https://[FE80::1]", "https://[FE80::1]", "fe80::1", 443, "[fe80::1]"),
            ("https://[::ffff:1.2.3.4]", "https://[::ffff:1.2.3.4]", "::ffff:1.2.3.4", 443, "[::ffff:1.2.3.4]"),
            ("https://a-b.c:1", "https://a-b.c:1", "a-b.c", 1, "a-b.c:1"),
            ("https://h:65535", "https://h:65535", "h", 65535, "h:65535"),
        ]
        for (text, baseURL, host, port, display) in cases {
            let address = ServerAddress.parse(text)
            XCTAssertEqual(address?.baseURL, baseURL, text)
            XCTAssertEqual(address?.host, host, text)
            XCTAssertEqual(address?.port, port, text)
            XCTAssertEqual(address?.displayHost, display, text)
        }
        XCTAssertEqual(ServerAddress.parse("https://[::1]:8443")?.url(path: "/api/ring/v1/status")?.absoluteString,
                       "https://[::1]:8443/api/ring/v1/status")
        XCTAssertEqual(ServerAddress.parse("https://Ring.Example.TEST")?.url(path: "/x")?.absoluteString,
                       "https://ring.example.test:443/x")
        let name253 = Array(repeating: String(repeating: "a", count: 63), count: 3).joined(separator: ".") + "."
            + String(repeating: "b", count: 61)
        XCTAssertNotNil(ServerAddress.parse("https://" + name253))
        XCTAssertNil(ServerAddress.parse("https://" + name253 + "c"))
    }

    func testServerAddressesThatAreRefused() {
        let label64 = String(repeating: "a", count: 64)
        for text in ["", "http://h", "https://", "https:/h", "https//h", "ftp://h", "https:://h", " https://h",
                     "https://h//", "https://h/path", "https://user@h", "https://user:pw@h", "https://h?x=1", "https://h#f",
                     "https://h:0", "https://h:08443", "https://h:65536", "https://h:123456", "https://h:", "https://h:abc",
                     "https://h:+1", "https://h:-1", "https://-h", "https://h-", "https://a..b", "https://.h",
                     "https://h.", "https://h_x", "https://h%20", "https://h ", "https://h\n", "https://hé",
                     "https://01.2.3.4", "https://1.2.3", "https://256.1.1.1", "https://123",
                     "https://[::1", "https://[::1]x", "https://[zz::1]", "https://[]", "https://[1.2.3.4]",
                     "https://[fe80::1%en0]", "https://[1::2::3]", "https://[::ffff:1.2.3.04]", "https://::1",
                     "https://\(label64).test", "https://h:8443:1", "https://h\\x",
                     "https://" + String(repeating: "a.", count: 1100) + "a"] {
            XCTAssertNil(ServerAddress.parse(text), text)
        }
    }

    func testIPv6AddressesAreComparedByValue() {
        let address = ServerAddress.parse("https://[fe80::1]:27443")!
        for same in ["fe80::1", "[fe80::1]", "FE80::1", "fe80:0:0:0:0:0:0:1", "fe80::0001"] {
            XCTAssertTrue(address.matchesHost(same), same)
        }
        for other in ["fe80::2", "ring.example.test", "", "[fe80::1", "fe80::1%en0"] {
            XCTAssertFalse(address.matchesHost(other), other)
        }
        XCTAssertTrue(testAddress.matchesHost("RING.example.test"))
        XCTAssertFalse(testAddress.matchesHost("ring.example.test."))
        XCTAssertEqual(IPAddressText.ipv6(Array("::ffff:1.2.3.4".utf8)[...]),
                       [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 1, 2, 3, 4])
    }

    func testTokenForm() {
        XCTAssertTrue(DeviceToken.isWellFormed(testTokenText))
        let secret = String(repeating: "a", count: 43)
        for bad in ["", "cor1_", "cor2_0123abcd_" + secret, "cor1_0123ABCD_" + secret, "cor1_0123abc_" + secret,
                    "cor1_0123abcd-" + secret, "cor1_0123abcd_" + String(secret.dropLast()), "cor1_0123abcd_" + secret + "a",
                    "cor1_0123abcd_" + String(secret.dropLast()) + "=", "cor1_0123abcd_" + String(secret.dropLast()) + "+",
                    " cor1_0123abcd_" + secret, "Bearer cor1_0123abcd_" + secret] {
            XCTAssertNil(DeviceToken(bad), bad.prefix(12).description)
        }
    }

    // MARK: URL errors and URLSession pieces

    func testTransportFailureFromURLErrorCodes() {
        let table: [(Int, TransportFailure)] = [
            (-999, .cancelled), (-1001, .timeout),
            (-1200, .tls), (-1201, .tls), (-1202, .tls), (-1203, .tls), (-1204, .tls), (-1205, .tls), (-1206, .tls),
            (-1005, .closedWithoutResponse), (-1011, .closedWithoutResponse), (-1017, .closedWithoutResponse),
            (-1009, .network), (-1003, .network), (-1004, .network), (-1020, .network), (-1199, .network),
            (-1207, .network), (0, .network), (42, .network),
        ]
        for (code, failure) in table {
            XCTAssertEqual(TransportFailure.classify(urlErrorCode: code), failure, String(code))
        }
    }

    func testResponseFromACompletionHandler() throws {
        let url = URL(string: "https://ring.example.test:27443/api/ring/v1/batches")!
        func failure(_ code: Int, domain: String = NSURLErrorDomain, refused: Bool = false) -> TransportFailure? {
            if case .failure(let failure) = HTTPResponse.from(data: nil, response: nil,
                                                               error: NSError(domain: domain, code: code),
                                                               challengeRefused: refused) {
                return failure
            }
            return nil
        }
        XCTAssertEqual(failure(-999), .cancelled)
        XCTAssertEqual(failure(-999, refused: true), .tls, "a refused challenge surfaces as cancelled")
        XCTAssertEqual(failure(-1005), .closedWithoutResponse)
        XCTAssertEqual(failure(-1202), .tls)
        XCTAssertEqual(failure(-1202, domain: "OtherDomain"), .network)
        guard case .failure(.closedWithoutResponse) = HTTPResponse.from(data: nil, response: nil, error: nil,
                                                                        challengeRefused: false) else { return XCTFail() }
        let http = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 429, httpVersion: "HTTP/1.1",
                                                 headerFields: ["Retry-After": "30", "Content-Type": "application/json"]))
        guard case .success(let response) = HTTPResponse.from(data: Data("{}".utf8), response: http, error: nil,
                                                              challengeRefused: false) else { return XCTFail() }
        XCTAssertEqual(response.status, 429)
        XCTAssertEqual(response.header("retry-after"), "30")
        XCTAssertEqual(response.header("RETRY-AFTER"), "30")
        XCTAssertEqual(response.body, Array("{}".utf8))
        guard case .failure(.tls) = HTTPResponse.from(data: Data(), response: http, error: nil, challengeRefused: true)
        else { return XCTFail("a response after a refused challenge is not taken") }
    }

    /// Amendment 31 §7: the numbers are shown, and nothing else of the error is.
    func testTheFailuresText() {
        func failure(_ code: Int, _ info: [String: Any] = [:], domain: String = NSURLErrorDomain, refused: Bool = false) -> TransportFailure {
            let all = info.merging([NSLocalizedDescriptionKey: "Could not reach ring.example.test", NSURLErrorFailingURLStringErrorKey: "https://ring.example.test:27443/api",
                                    "NSErrorPeerAddressKey": "192.0.2.7", "_kCFStreamErrorDomainKey": 3]) { a, _ in a }
            guard case .failure(let failure) = HTTPResponse.from(data: nil, response: nil, error: NSError(domain: domain, code: code, userInfo: all),
                                                                 challengeRefused: refused) else { return .cancelled }
            return failure
        }
        let stream = "_kCFStreamErrorCodeKey"
        for (made, text) in [
            (failure(-1200, [stream: -9802]), "tls, error -1200, stream -9802"), (failure(-999, refused: true), "tls, refused by this app"),
            (.tls, "tls"), (failure(-1001), "timeout, error -1001"), (failure(-1005, [stream: 54]), "closedWithoutResponse, error -1005, stream 54"),
            (failure(-1004, [stream: NSNumber(value: 61)]), "network, error -1004, stream 61"), (failure(-999), "cancelled, error -999"),
            (failure(-1200, [stream: "ring.example.test"]), "tls, error -1200"), (failure(7, domain: "ring.example.test"), "network"),
        ] {
            for shown in ["\(made)", String(describing: made), String(reflecting: made)] { XCTAssertEqual(shown, text) }
            var dumped = ""
            dump(made, to: &dumped)
            for part in ["example", "192.0.2", "https", "reach"] { XCTAssertFalse(dumped.contains(part), dumped) }
        }
        XCTAssertEqual(failure(-1200, [stream: -9802]), .tls, "the numbers decide nothing")
        XCTAssertEqual(failure(-1200), .refusedByThisApp)
        XCTAssertNotEqual(failure(-1001), failure(-1004))
    }

    func testTheURLRequestSent() throws {
        let request = HTTPRequest(method: "POST", url: URL(string: "https://h.test:1/api/ring/v1/batches")!,
                                  headers: ["Authorization": "Bearer x", "Content-Type": ServerClient.batchMediaType],
                                  body: [1, 2, 3], timeoutSeconds: 60)
        let urlRequest = try XCTUnwrap(request.urlRequest())
        XCTAssertEqual(urlRequest.httpMethod, "POST")
        XCTAssertEqual(urlRequest.url, request.url)
        XCTAssertEqual(urlRequest.value(forHTTPHeaderField: "Authorization"), "Bearer x")
        XCTAssertEqual(urlRequest.value(forHTTPHeaderField: "Content-Type"), "application/vnd.cracked-oura.ring-batch")
        XCTAssertEqual(urlRequest.httpBody, Data([1, 2, 3]))
        XCTAssertEqual(urlRequest.cachePolicy, .reloadIgnoringLocalAndRemoteCacheData)
        XCTAssertEqual(urlRequest.timeoutInterval, 60)
        XCTAssertFalse(urlRequest.httpShouldHandleCookies)
        XCTAssertNil(urlRequest.value(forHTTPHeaderField: "Content-Encoding"))
    }

    /// ATS lets every load through (project.yml), so the transport's only URLRequest, and with it its data task,
    /// exists for https alone, in any case of the scheme.
    func testNoURLRequestButHTTPS() {
        func request(_ url: String) -> URLRequest? {
            HTTPRequest(method: "GET", url: URL(string: url)!, headers: ["Authorization": "Bearer x"], body: nil,
                        timeoutSeconds: 20).urlRequest()
        }
        XCTAssertNotNil(request("HTTPS://h.test:1/api/ring/v1/status"))
        for url in ["http://h.test:1/api/ring/v1/status", "HTTP://h.test/", "ws://h.test/", "ftp://h.test/",
                    "file:///tmp/x", "h.test/api"] {
            XCTAssertNil(request(url), url)
        }
    }

    func testTheSessionConfiguration() {
        let configuration = PinnedSession.configuration()
        XCTAssertNil(configuration.urlCache)
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertNil(configuration.urlCredentialStorage)
        XCTAssertFalse(configuration.httpShouldSetCookies)
        XCTAssertEqual(configuration.httpCookieAcceptPolicy, .never)
        XCTAssertEqual(configuration.requestCachePolicy, .reloadIgnoringLocalAndRemoteCacheData)
        XCTAssertNil(configuration.httpAdditionalHeaders)
        #if canImport(Security)
        XCTAssertEqual(configuration.tlsMinimumSupportedProtocolVersion, .TLSv13, "ATS is off: this is the floor")
        #endif
    }

    // MARK: Helper

    private func assertThrows(_ expected: ServerError, file: StaticString = #filePath, line: UInt = #line,
                              _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("did not throw", file: file, line: line)
        } catch let error as ServerError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("threw \(error)", file: file, line: line)
        }
    }
}
