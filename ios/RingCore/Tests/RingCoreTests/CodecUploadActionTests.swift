// uploadAction for every row of design v3 A3 (with amendment 1 A3-1 and amendment 3 C3-A3).

import RingCore
import XCTest

final class CodecUploadActionTests: XCTestCase {
    private func action(_ status: Int?, _ code: String?, _ retryAfter: Int? = nil) -> UploadAction {
        uploadAction(status: status, code: code, retryAfter: retryAfter)
    }

    func testRow200() {
        XCTAssertEqual(action(200, nil), .done)
    }

    func testRow400ContainerHeaderRecord() {
        for code in ["bad_container", "bad_header", "bad_record"] {
            XCTAssertEqual(action(400, code), .reject(code: code))
        }
    }

    func testRow400BadBodyIsNotAnUploadAnswer() {
        XCTAssertEqual(action(400, "bad_body"), .showBug(code: "bad_body"))
    }

    func testRows401And403Scope() {
        XCTAssertEqual(action(401, "no_credentials"), .stopAuth(code: "no_credentials"))
        XCTAssertEqual(action(401, "bad_token"), .stopAuth(code: "bad_token"))
        XCTAssertEqual(action(403, "scope"), .stopAuth(code: "scope"))
    }

    func testRow403RingCodesPauseUploads() {
        for code in ["ring_not_authorised", "ring_not_registered", "synthetic_serial", "role_mismatch"] {
            XCTAssertEqual(action(403, code), .pauseUploads(code: code))
        }
    }

    func testRows404() {
        XCTAssertEqual(action(404, "unknown_ring"), .showBug(code: "unknown_ring"))
        XCTAssertEqual(action(404, "not_found"), .showBug(code: "not_found"))
    }

    func testRows409() {
        XCTAssertEqual(action(409, "batch_conflict"), .reject(code: "batch_conflict"))
        for code in ["key_exists", "key_mismatch", "another_ring_active"] {
            XCTAssertEqual(action(409, code), .showBug(code: code), code)
        }
    }

    /// 411, 413 and 415 are "same as 400", with the code passed through, or the status as text when a
    /// proxy answered without one (C3-A3).
    func testRows411413415() {
        XCTAssertEqual(action(411, "length_required"), .reject(code: "length_required"))
        XCTAssertEqual(action(413, "too_large"), .reject(code: "too_large"))
        XCTAssertEqual(action(415, "bad_media_type"), .reject(code: "bad_media_type"))
        XCTAssertEqual(action(411, nil), .reject(code: "411"))
        XCTAssertEqual(action(413, nil), .reject(code: "413"))
        XCTAssertEqual(action(415, nil), .reject(code: "415"))
    }

    func testRow429() {
        XCTAssertEqual(action(429, "rate", 120), .retryAfter(seconds: 120))
        XCTAssertEqual(action(429, "byte_budget", 3600), .retryAfter(seconds: 3600))
        XCTAssertEqual(action(429, "rate", nil), .backoff)
        // Amendment 18 K: passed through unchanged, 0 and negative values included; StateStore clamps it.
        XCTAssertEqual(action(429, "rate", 0), .retryAfter(seconds: 0))
        XCTAssertEqual(action(429, "rate", -5), .retryAfter(seconds: -5))
        XCTAssertEqual(action(429, "rate", 100_000), .retryAfter(seconds: 100_000))
        XCTAssertEqual(action(429, "rate", Int.max), .retryAfter(seconds: Int.max))
    }

    func testRow503() {
        XCTAssertEqual(action(503, "busy", 30), .retryAfter(seconds: 30))
        XCTAssertEqual(action(503, "role_not_set", nil), .backoff)
        XCTAssertEqual(action(503, "role_not_set", 10), .retryAfter(seconds: 10))
        XCTAssertEqual(action(503, nil, nil), .backoff)
    }

    func testRow507AndServerErrors() {
        XCTAssertEqual(action(507, "disk_low"), .backoff)
        for status in [500, 502, 504] {
            XCTAssertEqual(action(status, nil), .backoff, "\(status)")
        }
    }

    func testNoResponseBacksOff() {
        // Network error, timeout, TLS failure, connection closed with no response (nginx 444).
        XCTAssertEqual(action(nil, nil), .backoff)
        XCTAssertEqual(action(nil, "anything", 30), .backoff)
    }

    /// Answers outside the table never move or delete a file. A code the app does not know is the server's own text: the
    /// action, whose code is shown and logged, names it by a fixed word.
    func testAnswersOutsideTheTable() {
        XCTAssertEqual(action(401, nil), .stopAuth(code: "401"))
        XCTAssertEqual(action(401, "other"), .stopAuth(code: "unknown code"))
        XCTAssertEqual(action(400, nil), .showBug(code: "400"))
        XCTAssertEqual(action(400, "other"), .showBug(code: "unknown code"))
        XCTAssertEqual(action(403, nil), .showBug(code: "403"))
        XCTAssertEqual(action(409, nil), .showBug(code: "409"))
        XCTAssertEqual(action(201, nil), .showBug(code: "201"))
        XCTAssertEqual(action(204, nil), .showBug(code: "204"))
        XCTAssertEqual(action(302, nil), .showBug(code: "302"))
        XCTAssertEqual(action(418, "teapot"), .showBug(code: "unknown code"))
        XCTAssertEqual(action(501, nil), .backoff)
        XCTAssertEqual(action(599, nil), .backoff)
    }
}
