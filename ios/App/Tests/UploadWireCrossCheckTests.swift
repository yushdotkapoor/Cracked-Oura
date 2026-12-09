// The request bodies the uploader sends (endpoint 1, design v3 A1/A4), captured at the transport, fed to
// the server's own parser backend/src/ring/wire.py through RingCore's Tests/CrossCheck/wire_crosscheck.py.
// It needs the backend's Python environment (pydantic):
//
//     RINGCORE_PYTHON=/path/to/backend/venv/bin/python swift test --filter UploadWireCrossCheckTests
//
// Without RINGCORE_PYTHON it uses <repo>/backend/venv/bin/python when that exists, and is skipped otherwise.
// Python runs with -I -B: isolated, and writing no bytecode next to wire.py.

#if os(Linux) || os(macOS)
import Foundation
import RingCore
import XCTest
@testable import OuraRing

final class UploadWireCrossCheckTests: XCTestCase {
    private func records(_ records: [RingRecord]) -> [[String: Any]] {
        records.map { ["ring_ms": $0.ringMs, "tag": Int($0.tag), "ctl": Int($0.ctl), "flags": 3, "body": hexString($0.body)] }
    }

    func testTheUploadedBodiesParseWithTheServerParser() async throws {
        guard let python = CrossCheck.python() else {
            throw XCTSkip("set RINGCORE_PYTHON to the backend's Python to run the cross-check")
        }
        let wireDir = CrossCheck.repo.appendingPathComponent("backend/src/ring")
        let script = CrossCheck.repo.appendingPathComponent("ios/RingCore/Tests/CrossCheck/wire_crosscheck.py")
        XCTAssertTrue(FileManager.default.fileExists(atPath: wireDir.appendingPathComponent("wire.py").path))

        // Three sealed batches: an ordinary one, a final one with every optional field and extreme records,
        // and a control whose header has a key the server does not know (it must be refused).
        let ordinaryId = testBatchId(1), finalId = testBatchId(2), controlId = testBatchId(3)
        let extremes = [
            RingRecord(ringMs: 0, tag: 0x41, ctl: 0, body: []),
            RingRecord(ringMs: (1 << 53) - 1, tag: 0xff, ctl: 0xff, body: [UInt8](repeating: 0xab, count: 255)),
            RingRecord(ringMs: 1, tag: 0x46, ctl: 0x80, body: [0]),
        ]
        let finalHeader = BatchHeader(
            batchId: finalId,
            ring: .init(serial: "SYNTHETIC0001", hardwareId: "HW5TEST", firmware: "2.10.4", bootloader: "1.0.0", api: "1.2.3"),
            session: .init(id: "00000000-0000-4000-8000-0000000000a1", seq: 1, final: true,
                           cursorStartMs: 1_221_487_672, cursorEndMs: 1_221_517_694, capturedAtMs: 1_798_761_600_123),
            phone: .init(timeMs: 1_798_761_600_456, tz: "America/St_Johns", utcOffsetS: -12600, app: "1.0 (1)",
                         os: "iOS 17.5", model: "iPhone15,2"),
            battery: .init(percent: 95, chargingProgress: 0, chargingRecommended: 0, atMs: 1_798_761_590_000),
            clockSet: .init(unixS: 1_798_761_600, tzByte: 0, atMs: 1_798_761_600_000),
            anchor: .init(ringMs: 1_221_517_694, unixMs: 1_798_761_600_100),
            tzLog: [TzEntry(atMs: 1_798_700_000_000, tz: "Europe/Lisbon", utcOffsetS: 0),
                    TzEntry(atMs: 1_798_750_000_000, tz: "America/St_Johns", utcOffsetS: -12600)])
        let ordinaryBody = sealedBatch(ordinaryId)
        let finalBody = BatchFile.encode(headerJSON: finalHeader.json(), records: extremes)
        var controlHeader = String(decoding: finalHeader.json(), as: UTF8.self)
        controlHeader = controlHeader.replacingOccurrences(of: finalId, with: controlId)
            .replacingOccurrences(of: "\"v\":1}", with: "\"v\":1,\"x\":0}")
        let controlBody = BatchFile.encode(headerJSON: Array(controlHeader.utf8), records: [])

        // The uploader sends them; the scripted server answers as the real one would.
        let outbox = FakeOutbox()
        outbox.add(ordinaryId, body: ordinaryBody)
        outbox.add(finalId, body: finalBody)
        outbox.add(controlId, body: controlBody)
        let transport = ScriptedTransport()
        let bodies = [ordinaryId: ordinaryBody, finalId: finalBody, controlId: controlBody]
        for _ in 0 ..< 3 {
            transport.then { request in
                guard let id = bodies.first(where: { $0.value == request.body })?.key else { return plain(500) }
                return id == controlId ? errorBody(400, "bad_header") : stored(id)
            }
        }
        let uploader = Uploader(outbox: outbox, server: ServerClient(address: testAddress, token: testToken, transport: transport),
                                clock: ManualClock(), log: RecordingLog())
        _ = await uploader.uploadPass()

        let requests = transport.requests
        XCTAssertEqual(requests.count, 3)
        // Each body sent is an outbox file, byte for byte; it is what goes to the parser below.
        var sent: [String: [UInt8]] = [:]
        for request in requests {
            let id = bodies.first(where: { $0.value == request.body })?.key
            XCTAssertNotNil(id, "a body that is not an outbox file")
            if let id, let body = request.body { sent[id] = body }
        }
        XCTAssertEqual(Set(sent.keys), [ordinaryId, finalId, controlId])
        XCTAssertEqual(outbox.records.map(\.action), [.done, .done, .reject(code: "bad_header")])
        for request in requests {
            XCTAssertEqual(request.method, "POST")
            XCTAssertEqual(request.url.path, "/api/ring/v1/batches")
            XCTAssertEqual(request.headers["Content-Type"], "application/vnd.cracked-oura.ring-batch")
            XCTAssertEqual(request.headers["Content-Length"], String(request.body?.count ?? -1))
            XCTAssertNil(request.headers["Content-Encoding"])
        }

        // What was sent, to the server's parser.
        let directory = try CrossCheck.scratchDirectory("wp6b-wire")
        defer { try? FileManager.default.removeItem(at: directory) }
        let manifest: [String: Any] = [
            "uploaded_ordinary": ["records": records(goldenRecords)],
            "uploaded_final": ["records": records(extremes)],
            "uploaded_control_unknown_key": ["reject": "bad_header"],
        ]
        try Data(sent[ordinaryId] ?? []).write(to: directory.appendingPathComponent("uploaded_ordinary.orb"))
        try Data(sent[finalId] ?? []).write(to: directory.appendingPathComponent("uploaded_final.orb"))
        try Data(sent[controlId] ?? []).write(to: directory.appendingPathComponent("uploaded_control_unknown_key.orb"))
        try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
            .write(to: directory.appendingPathComponent("manifest.json"))
        let result = try CrossCheck.run(python, ["-I", "-B", script.path, wireDir.path, directory.path])
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output.trimmingCharacters(in: .whitespacesAndNewlines), "OK 3 bodies")
    }
}
#endif
