// The J test build (design v3 J; WP-J). These tests run only in the J configuration:
//   RING_J_TEST=1 swift test --scratch-path .build-jtest
// The live configuration's allowlist is pinned by CodecAllowlistTests in RingCoreTests.
//
// The firmware reply's head (09 12 02 00 00 03 04 03 01 00 01, version 3.4.3) and the battery frame's layout
// (0d 06 <percent> 00 00 01 f0 0f) follow test vectors of open_oura, https://github.com/Th0rgal/open_oura at commit
// e57c43c (crates/oura-protocol/src/device.rs:114 and :124), used here as test data under its licence:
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
@testable import RingCore
import XCTest

final class JCommandSetTests: XCTestCase {
    /// The nine frames of the J set (design v3 J: firmware, serial, hardware id, nonce request, `0c 00` and
    /// the four read-only probes of G3).
    static let jSet: Set<[UInt8]> = [
        fromHex("0803000000"), fromHex("1803080010"), fromHex("1803180010"), fromHex("0c00"), fromHex("2f012b"),
        fromHex("2f022005"), fromHex("2f022002"), fromHex("2f020100"), fromHex("2f020101"),
    ]

    /// Every command the J build can encode, with every value of every parameter. The switch has no default:
    /// a case added to `Command` in the J build does not compile here until it is listed.
    static func everyCommand() -> [Command] {
        let bytes = (0 ... 255).map { UInt8($0) }
        func values(like command: Command) -> [Command] {
            switch command {
            case .firmware, .serial, .hardwareId, .battery, .nonce: return [command]
            case .featureStatus: return bytes.map { .featureStatus(feature: $0) }
            case .capabilities: return bytes.map { .capabilities(page: $0) }
            }
        }
        let one: [Command] = [.firmware, .serial, .hardwareId, .battery, .nonce, .featureStatus(feature: 0), .capabilities(page: 0)]
        return one.flatMap(values(like:))
    }

    static let digest = ZeroDigest()
    static let key = [UInt8](repeating: 0x44, count: 16)

    /// A wizard state in which every condition the live build puts on its conditional rows holds.
    static func readyWizard(_ installState: InstallState) -> WizardState {
        WizardState(serial: "SYNTHETIC0001", part: "reset", keySha256: KeyHash.sha256Hex(key: key, digest: digest),
                    escrowConfirmed: true, offlineCopyConfirmed: true, ownerResetConfirmed: true, peripheralId: "P",
                    hardwareId: nil, firmware: nil, bootloader: nil, api: nil, promptSeen: true, probeClass: "r02",
                    bondProven: true, resetEvidence: "A", installState: installState, installAttempts: 1,
                    installAckInferred: false, authOk: false, verifiedReported: false, reconnectOk: false,
                    bundlingApproved: true)
    }

    static let contexts = [
        SendContext(inPairing: false, wizard: nil),
        SendContext(inPairing: true, wizard: readyWizard(.sent)),
        SendContext(inPairing: true, wizard: readyWizard(.acked)),
        SendContext(inPairing: false, wizard: nil, live: true),
    ]

    private func allowed(_ bytes: [UInt8], _ context: SendContext) -> Bool {
        (try? Allowlist.check(bytes, context: context, digest: Self.digest)) != nil
    }

    /// The table itself, so that a row added to it is caught even before a command could encode it.
    func testTheJTableIsTheNineFrames() {
        XCTAssertEqual(Allowlist.jTest.count, 9)
        XCTAssertEqual(Set(Allowlist.jTest), Self.jSet)
    }

    func testTheEncoderCanProduceOnlyTheJCommandSet() {
        let commands = Self.everyCommand()
        XCTAssertEqual(commands.count, 5 + 256 + 256)
        for context in Self.contexts {
            var passed: Set<[UInt8]> = []
            for command in commands {
                let bytes = command.encoded()
                if allowed(bytes, context) {
                    XCTAssertTrue(Self.jSet.contains(bytes), "\(command) passed the guard")
                    passed.insert(bytes)
                } else {
                    XCTAssertFalse(Self.jSet.contains(bytes), "\(command) is in the J set but was refused")
                }
            }
            XCTAssertEqual(passed, Self.jSet, "every frame of the J set can be sent")
        }
    }

    /// Every row of the live table outside the J set, each in a context where its live condition holds.
    func testEveryLiveOnlyFrameIsRefused() {
        let block = [UInt8](repeating: 0x5a, count: 16)
        let liveOnly: [[UInt8]] = [
            fromHex("2f112d") + block,                                          // authenticate
            fromHex("2410") + Self.key,                                         // install the key
            fromHex("2f03220201"),                                              // daytime heart rate mode
            fromHex("1209") + [UInt8](repeating: 0x33, count: 9),               // set the clock
            fromHex("280100"),                                                  // flush
            fromHex("2f0c4100") + [UInt8](repeating: 0x44, count: 8) + fromHex("0010"),   // fetch
            fromHex("2f020301"),                                                // set bundling on
            fromHex("1a00"),                                                    // factory reset (never in any table)
            fromHex("060720000000010000"), fromHex("060400000000"), fromHex("2f03220203"),   // LIVE-1: ACM, OFF, live HR
            fromHex("2f03260202"), fromHex("2f03260200"),   // LIVE-2: the subscription and its 0
        ]
        for bytes in liveOnly {
            for context in Self.contexts {
                XCTAssertFalse(allowed(bytes, context), "\(bytes) must be refused")
            }
        }
    }

    func testEveryNearMissOfTheJSetIsRefused() {
        var accepted: [[UInt8]] = []
        for frame in Self.jSet {
            var misses = [frame + [0x00], Array(frame.dropLast())]
            for i in frame.indices {
                for b in 0 ... 255 where UInt8(b) != frame[i] {
                    var changed = frame
                    changed[i] = UInt8(b)
                    misses.append(changed)
                }
            }
            for bytes in misses where !Self.jSet.contains(bytes) {
                for context in Self.contexts where allowed(bytes, context) { accepted.append(bytes) }
            }
        }
        XCTAssertEqual(accepted, [])
        for a in 0 ... 255 {
            XCTAssertFalse(allowed([UInt8(a)], Self.contexts[0]))
            for b in 0 ... 255 where [UInt8(a), UInt8(b)] != [0x0c, 0x00] {
                XCTAssertFalse(allowed([UInt8(a), UInt8(b)], Self.contexts[0]))
            }
        }
        XCTAssertFalse(allowed([], Self.contexts[0]))
    }

    /// The guard sits in the J build's sender: a frame outside the J set is never written.
    func testTheSenderWritesNothingOutsideTheJSet() async throws {
        let ring = ScriptedRing(replies: [:])
        try await ring.connect()
        let notes = JTest.Notes()
        let sender = CommandSender(transport: ring, clock: WallClock(), digest: Self.digest, log: notes)
        sender.encode = { _ in fromHex("2410") + Self.key }
        do {
            try await sender.send(.firmware, context: Self.contexts[1])
            XCTFail("the guard let the install frame through")
        } catch GuardError.notAllowed {}
        XCTAssertEqual(ring.writes, [])
        XCTAssertEqual(notes.all, ["ble: guard refused a frame: tag 0x24 length 18"], "the report would say so")
    }
}

final class JTestRunTests: XCTestCase {
    static let serial = "AB1234567890"
    static let mac: [UInt8] = [0xc1, 0xc2, 0xc3, 0xc4, 0xc5, 0xc6]
    static let nonce: [UInt8] = (1 ... 15).map { UInt8(0xa0 + $0) }

    /// The replies of a ring that refuses `0c 00` while it holds a key.
    static func keyedRing() -> [[UInt8]: [[UInt8]]] {
        [
            fromHex("0803000000"): [[0x09, 0x12, 2, 0, 0, 3, 4, 3, 1, 0, 1, 1, 2, 3] + mac],
            fromHex("1803080010"): [[0x19, 0x11, 0x00] + Array(serial.utf8) + [0, 0, 0, 0]],
            fromHex("1803180010"): [[0x19, 0x11, 0x00] + Array("BLB_03".utf8) + [UInt8](repeating: 0, count: 10)],
            fromHex("0c00"): [fromHex("2f022f01")],
            fromHex("2f012b"): [fromHex("2f102c") + nonce],
            fromHex("2f022005"): [fromHex("2f06210501000100")],
            fromHex("2f022002"): [fromHex("2f0421020100")],
            fromHex("2f020100"): [fromHex("2f03020001")],
            // The serial inside another reply is cut too.
            fromHex("2f020101"): [fromHex("2f0f0201") + Array(serial.utf8) + [0x07]],
        ]
    }

    private func runOnce(_ ring: ScriptedRing) async -> JTest.Result {
        await JTest.run(transport: ring, clock: WallClock(), digest: ZeroDigest(), notes: JTest.Notes(),
                        connectTimeoutMs: 2_000, firstReplyMs: 300, quietMs: 50)
    }

    func testARunSendsTheJSetInOrderThenDisconnects() async {
        let ring = ScriptedRing(replies: Self.keyedRing())
        let result = await runOnce(ring)
        XCTAssertEqual(ring.writes, JTest.steps.map { $0.command.encoded() })
        XCTAssertEqual(ring.writes.map(hexOf), ["0803000000", "1803080010", "1803180010", "0c00",
                                                "2f022005", "2f022002", "2f020100", "2f020101", "2f012b"])
        XCTAssertEqual(ring.disconnects, 1)
        XCTAssertEqual(result.serial, Self.serial)
        XCTAssertEqual(result.keyedProbeReply, .refused)
        XCTAssertTrue(result.text.hasSuffix("J3 result: KEYED_PROBE_REPLY = .refused (the ring refused 0c 00 with 2f 02 2f 01)\n"
                                            + "notes: none\n"), result.text)
    }

    func testTheReportShowsNoSerialNonceOrAddress() async {
        let result = await runOnce(ScriptedRing(replies: Self.keyedRing()))
        let text = result.text
        let spaced = { (bytes: [UInt8]) in JTest.hex(bytes) }
        XCTAssertFalse(text.contains(Self.serial), text)
        XCTAssertFalse(text.contains(spaced(Array(Self.serial.utf8))), text)
        XCTAssertFalse(text.contains(spaced(Array(Self.serial.utf8.prefix(4)))), text)
        XCTAssertFalse(text.contains(spaced(Array(Self.nonce.prefix(3)))), text)
        XCTAssertFalse(text.contains(spaced(Array(Self.mac.prefix(2)))), text)
        XCTAssertTrue(text.contains("19 11, status 00, text of 12 bytes shaped AA9999999999, then 4 zero bytes"), text)
        XCTAssertTrue(text.contains("2f 10 2c [15 bytes not shown: the nonce]; J2 wants 15: ok"), text)
        XCTAssertTrue(text.contains("09 12 02 00 00 03 04 03 01 00 01 01 02 03 [6 bytes not shown: the Bluetooth address]"), text)
        XCTAssertTrue(text.contains("firmware 3.4.3"), text)
        XCTAssertTrue(text.contains("text \"BLB_03\""), text)
        XCTAssertTrue(text.contains("2f 0f 02 01 [the serial, not shown] 07"), text)
        // The probes and the keyless probe in full.
        XCTAssertTrue(text.contains("J3 keyless probe: sent 0c 00\n  after "), text)
        XCTAssertTrue(text.contains("ms: 2f 02 2f 01\n"), text)
        XCTAssertTrue(text.contains("ms: 2f 06 21 05 01 00 01 00\n"), text)
    }

    /// The serial's reply outside the serial read's own window, before or after the hardware id's (the review's
    /// cases a, b and c): either could be the serial, so none is taken. No text of either is shown; the page
    /// shows no serial, and J1 fails, so the owner runs again.
    func testAProductInfoReplyOutsideTheSerialWindowFailsClosed() async {
        let serialReply = Self.keyedRing()[fromHex("1803080010")]!
        let hwidReply = Self.keyedRing()[fromHex("1803180010")]!
        let cases: [(name: String, hwidWindow: [[UInt8]], j3Window: [[UInt8]])] = [
            ("a: serial, then hwid, in the hwid window", serialReply + hwidReply, [fromHex("2f022f01")]),
            ("b: hwid, then serial, in the hwid window", hwidReply + serialReply, [fromHex("2f022f01")]),
            ("c: hwid, then serial in J3's window", hwidReply, serialReply + [fromHex("2f022f01")]),
        ]
        for c in cases {
            var replies = Self.keyedRing()
            replies[fromHex("1803080010")] = nil
            replies[fromHex("1803180010")] = c.hwidWindow
            replies[fromHex("0c00")] = c.j3Window
            let result = await runOnce(ScriptedRing(replies: replies))
            XCTAssertNil(result.serial, c.name)
            assertNoSerial(result.text)
            XCTAssertFalse(result.text.contains("BLB_03"), "\(c.name): the hardware id's text is not shown either")
            XCTAssertTrue(result.text.contains("J1 serial: sent 18 03 08 00 10\n  no reply\n"), c.name)
            let unshown = result.text.components(separatedBy: "[not shown: no serial was recognised, so no product-info text is]")
            XCTAssertEqual(unshown.count - 1, 2, "\(c.name): both product-info replies by their shape only")
            XCTAssertTrue(result.text.contains("2f 0f 02 01 [12 printable bytes shaped AA9999999999] 07"), c.name)
        }
    }

    /// One product-info reply alone outside the serial's window could be either: no serial is taken, and no
    /// text that could be it is shown anywhere.
    func testWithNoSerialRecognisedTheReportFailsClosed() async {
        var replies = Self.keyedRing()
        replies[fromHex("1803180010")] = replies[fromHex("1803080010")]!
        replies[fromHex("1803080010")] = nil
        let result = await runOnce(ScriptedRing(replies: replies))
        XCTAssertNil(result.serial)
        assertNoSerial(result.text)
        XCTAssertTrue(result.text.contains("19 11, status 00, text of 12 bytes shaped AA9999999999, then 4 zero bytes"
                                           + " [not shown: no serial was recognised, so no product-info text is]"), result.text)
        XCTAssertTrue(result.text.contains("2f 0f 02 01 [12 printable bytes shaped AA9999999999] 07"), result.text)
        XCTAssertTrue(result.text.contains("ms: 2f 06 21 05 01 00 01 00\n"), "short runs stay in hex")
    }

    private func assertNoSerial(_ text: String, line: UInt = #line) {
        let serial = Array(Self.serial.utf8)
        XCTAssertFalse(text.contains(Self.serial), text, line: line)
        XCTAssertFalse(text.contains(JTest.hex(serial)), text, line: line)
        XCTAssertFalse(text.contains(JTest.hex(Array(serial.prefix(4)))), text, line: line)
    }

    func testABatteryReplyGivesBattery() async {
        var replies = Self.keyedRing()
        replies[fromHex("0c00")] = [[0x0d, 0x06, 0x50, 0x00, 0x00, 0x01, 0xf0, 0x0f]]
        let result = await runOnce(ScriptedRing(replies: replies))
        XCTAssertEqual(result.keyedProbeReply, .battery)
        XCTAssertTrue(result.text.contains("0d 06 50 00 00 01 f0 0f"), result.text)
    }

    func testNoReplyOrAnUnknownReplyGivesUnknown() async {
        var replies = Self.keyedRing()
        replies[fromHex("0c00")] = nil
        var result = await runOnce(ScriptedRing(replies: replies))
        XCTAssertEqual(result.keyedProbeReply, .unknown)
        XCTAssertTrue(result.text.contains("J3 keyless probe: sent 0c 00\n  no reply\n"), result.text)
        XCTAssertTrue(result.text.contains("(no reply to 0c 00)\n"), result.text)
        replies[fromHex("0c00")] = [fromHex("2f022f02")]
        result = await runOnce(ScriptedRing(replies: replies))
        XCTAssertEqual(result.keyedProbeReply, .unknown)
        // A 0x2f reply to another command is not the probe's (the wizard's R6 rule).
        replies[fromHex("0c00")] = [fromHex("2f0421050000"), fromHex("2f022f03")]
        result = await runOnce(ScriptedRing(replies: replies))
        XCTAssertEqual(result.keyedProbeReply, .refused)
    }

    func testANonceOfAnotherLengthIsFlagged() async {
        var replies = Self.keyedRing()
        replies[fromHex("2f012b")] = [fromHex("2f0f2c") + Array(Self.nonce.prefix(14))]
        let result = await runOnce(ScriptedRing(replies: replies))
        XCTAssertTrue(result.text.contains("2f 0f 2c [14 bytes not shown: the nonce]; J2 wants 15: NOT 15"), result.text)
    }

    func testAFailedConnectSendsNothing() async {
        let ring = ScriptedRing(replies: Self.keyedRing())
        ring.connectFails = true
        let result = await runOnce(ring)
        XCTAssertEqual(ring.writes, [])
        XCTAssertEqual(result.keyedProbeReply, .unknown)
        XCTAssertNil(result.serial)
        XCTAssertTrue(result.text.contains("connect: failed"), result.text)
    }

    func testALostLinkEndsTheRun() async {
        let ring = ScriptedRing(replies: Self.keyedRing())
        ring.dropAfterWrite = fromHex("0c00")
        let result = await runOnce(ring)
        XCTAssertEqual(ring.writes.count, 4)
        XCTAssertTrue(result.text.contains("ms: 2f 02 2f 01\n  the link was lost\ndisconnected"), result.text)
        XCTAssertEqual(result.keyedProbeReply, .refused, "the reply came before the link was lost")
    }

    /// The nonce request is last, so a keyed ring that ends the link after it costs no other test.
    func testALinkEndedAfterTheNonceRequestCostsNoOtherTest() async {
        let ring = ScriptedRing(replies: Self.keyedRing())
        ring.dropAfterWrite = fromHex("2f012b")
        let result = await runOnce(ring)
        XCTAssertEqual(ring.writes.count, JTest.steps.count)
        XCTAssertFalse(result.text.contains("no reply"), result.text)
        XCTAssertTrue(result.text.contains("J2 wants 15: ok\n  the link was lost\ndisconnected"), result.text)
        XCTAssertEqual(result.serial, Self.serial)
    }
}

// MARK: Test doubles

/// A ring that answers each frame written with the notifications scripted for it.
final class ScriptedRing: RingTransport, @unchecked Sendable {
    struct Gone: Error {}

    private let lock = NSLock()
    private let replies: [[UInt8]: [[UInt8]]]
    private var stream: AsyncStream<[UInt8]>?
    private var continuation: AsyncStream<[UInt8]>.Continuation?
    private var _writes: [[UInt8]] = []
    private var _disconnects = 0
    var connectFails = false
    /// After this frame is written the link drops.
    var dropAfterWrite: [UInt8]?

    init(replies: [[UInt8]: [[UInt8]]]) {
        self.replies = replies
    }

    var writes: [[UInt8]] { lock.withLock { _writes } }
    var disconnects: Int { lock.withLock { _disconnects } }

    func connect() async throws {
        if connectFails { throw Gone() }
        let (stream, continuation) = AsyncStream<[UInt8]>.makeStream()
        lock.withLock {
            self.stream = stream
            self.continuation = continuation
        }
    }

    func disconnect() async {
        lock.withLock {
            _disconnects += 1
            continuation?.finish()
            continuation = nil
        }
    }

    func write(_ bytes: [UInt8]) async throws {
        let open: AsyncStream<[UInt8]>.Continuation? = lock.withLock {
            _writes.append(bytes)
            return continuation
        }
        guard let open else { throw Gone() }
        for notification in replies[bytes] ?? [] { open.yield(notification) }
        if bytes == dropAfterWrite { open.finish() }
    }

    func notifications() -> AsyncStream<[UInt8]> {
        lock.withLock { stream } ?? AsyncStream { $0.finish() }
    }

    var lastAttErrorWasInsufficientSecurity: Bool { false }
}

/// Phone time as it passes.
struct WallClock: RingClock {
    func nowMs() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000_000 }
    func sleep(ms: UInt64) async { try? await Task.sleep(nanoseconds: ms * 1_000_000) }
}

/// The J build's guard never hashes; the live table's install row would.
struct ZeroDigest: RingDigest {
    func sha256(_ data: [UInt8]) -> [UInt8] { [UInt8](repeating: 0, count: 32) }
}

func fromHex(_ text: String) -> [UInt8] {
    let digits = Array(text.utf8)
    return stride(from: 0, to: digits.count, by: 2).map { UInt8(String(decoding: digits[$0 ..< $0 + 2], as: UTF8.self), radix: 16)! }
}

func hexOf(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
