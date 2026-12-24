// The guard's allowlist (design v3 G3; amendment 1 G3-1 for the authentication row).
//
// The key of design C's shared vector (4431967d...) and the fetch frames `2f0c41...` and `100900...` are test
// data from open_oura (crates/oura-link/src/client.rs:943 and :961, crates/oura-protocol/src/protocol.rs:438),
// under its licence:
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

@testable import RingCore
import XCTest

final class CodecAllowlistTests: XCTestCase {
    static let digest = TestSHA256()
    static let key = hex("4431967d8bacc2659743142b68391d9a")
    static let keySha256 = "bdf60c75ce75c838145176c02d80c213148a23fbea90f47c30a5404497f16a3f"

    /// A wizard state in which every condition of the install row holds for `key`.
    static func readyWizard() -> WizardState {
        WizardState(serial: "SYNTHETIC0001", part: "reset", keySha256: keySha256, escrowConfirmed: true,
                    offlineCopyConfirmed: true, ownerResetConfirmed: true, peripheralId: "P", hardwareId: nil,
                    firmware: nil, bootloader: nil, api: nil, promptSeen: true, probeClass: "r02", bondProven: true,
                    resetEvidence: "A", installState: .sent, installAttempts: 1, installAckInferred: false,
                    authOk: false, verifiedReported: false, reconnectOk: false, bundlingApproved: true)
    }

    static let sync = SendContext(inPairing: false, wizard: nil)
    static func pairing(_ wizard: WizardState? = readyWizard()) -> SendContext {
        SendContext(inPairing: true, wizard: wizard)
    }

    /// One example of every row of the table, with a context in which its condition holds.
    static func rows() -> [(bytes: [UInt8], context: SendContext)] {
        var acked = readyWizard()
        acked.installState = .acked
        return [
            (hex("0803000000"), sync),
            (hex("1803080010"), sync),
            (hex("1803180010"), sync),
            (hex("0c00"), sync),
            (hex("2f012b"), sync),
            (hex("2f112d") + [UInt8](repeating: 0x5a, count: 16), sync),
            (hex("2f112d") + [UInt8](repeating: 0x5a, count: 16), pairing(acked)),
            (hex("2410") + key, pairing()),
            (hex("2f03220201"), sync),
            (hex("1209") + [UInt8](repeating: 0x33, count: 9), sync),
            (hex("280100"), sync),
            (hex("2f0c4100") + [UInt8](repeating: 0x44, count: 8) + hex("0010"), sync),
            (hex("2f022005"), sync),
            (hex("2f022002"), sync),
            (hex("2f020100"), sync),
            (hex("2f020101"), sync),
            (hex("2f020301"), pairing()),
        ]
    }

    /// The first two bytes of every row.
    static let rowPrefixes: Set<[UInt8]> = Set(rows().map { Array($0.bytes.prefix(2)) })
    static let rowFirstBytes: Set<UInt8> = Set(rows().map { $0.bytes[0] })

    private func allowed(_ bytes: [UInt8], _ context: SendContext) -> Bool {
        do {
            try Allowlist.check(bytes, context: context, digest: Self.digest)
            return true
        } catch GuardError.notAllowed {
            return false
        } catch {
            XCTFail("unexpected error \(error)")
            return false
        }
    }

    private func assertRefused(_ bytes: [UInt8], _ context: SendContext = sync, _ message: String = "",
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(allowed(bytes, context), "\(hexString(bytes)) must be refused \(message)", file: file, line: line)
    }

    func testEveryRowIsAccepted() {
        for row in Self.rows() {
            XCTAssertTrue(allowed(row.bytes, row.context), "\(hexString(row.bytes)) must be allowed")
        }
    }

    func testRowsWithoutAConditionAreAcceptedInTheWizardToo() {
        var wizard = Self.readyWizard()
        wizard.installState = .none
        wizard.bundlingApproved = false
        for row in Self.rows() where !(row.bytes.starts(with: [0x2f, 0x11, 0x2d]) || row.bytes.starts(with: [0x24, 0x10])
                                           || row.bytes == hex("2f020301")) {
            XCTAssertTrue(allowed(row.bytes, Self.pairing(wizard)), hexString(row.bytes))
        }
    }

    /// The live table, pinned against the J test build (RING_J_TEST has its own table, RingCoreJTests): of
    /// everything the live encoder produces (every command; every value of a one-byte parameter, edge values
    /// of the others), exactly these frames pass, in each context. The switch has no default, so a new
    /// command does not compile here until it is listed.
    func testTheLiveTableIsUnchanged() {
        var acked = Self.readyWizard()
        acked.installState = .acked
        let block = [UInt8](repeating: 0x5a, count: 16)
        let bytes = (0 ... 255).map { UInt8($0) }
        func values(like command: Command) -> [Command] {
            switch command {
            case .firmware, .serial, .hardwareId, .battery, .nonce, .flush, .daytimeHeartRateAuto, .setBundlingOn,
                 .liveMotionStart, .liveOff, .liveHeartRateStart, .liveHeartRateSubscribe, .liveHeartRateUnsubscribe:
                return [command]
            case .featureStatus: return bytes.map { .featureStatus(feature: $0) }
            case .capabilities: return bytes.map { .capabilities(page: $0) }
            case .authenticate:
                return [.authenticate(block: block), .authenticate(block: Array(block.dropLast())), .authenticate(block: block + [0])]
            case .installKey: return [.installKey(Self.key), .installKey(Array(Self.key.dropLast())), .installKey(block)]
            case .setClock: return [.setClock(unixSeconds: 1798761600, tzByte: 0), .setClock(unixSeconds: .max, tzByte: 0xff)]
            case .fetch: return [.fetch(startMs: 0), .fetch(startMs: .max)]
            case .setSensor: return RingSensor.allCases.flatMap { [.setSensor($0, on: true), .setSensor($0, on: false)] }
            }
        }
        let one: [Command] = [.firmware, .serial, .hardwareId, .battery, .nonce, .flush, .daytimeHeartRateAuto, .setBundlingOn,
                              .liveMotionStart, .liveOff, .liveHeartRateStart, .liveHeartRateSubscribe, .liveHeartRateUnsubscribe, .featureStatus(feature: 0), .capabilities(page: 0), .authenticate(block: []), .installKey([]),
                              .setClock(unixSeconds: 0, tzByte: 0), .fetch(startMs: 0), .setSensor(.steps, on: true)]
        let every = one.flatMap(values(like:))
        let always = ["0803000000", "1803080010", "1803180010", "0c00", "2f012b", "2f03220201", "280100", "2f022005",
                      "2f022002", "2f020100", "2f020101", "120980ec366b0000000000", "1209ffffffffffffffffff",
                      "2f0c410000000000000000000010", "2f0c4100ffffffffffffffff0010"]
        let authenticate = "2f112d" + hexString(block)
        let install = "2410" + hexString(Self.key)
        let expected: [(SendContext, Set<String>)] = [
            (Self.sync, Set(always + [authenticate])),
            (Self.pairing(), Set(always + [install, "2f020301"])),
            (Self.pairing(acked), Set(always + [authenticate, install, "2f020301"])),
            (Self.live, Set(always + [authenticate] + Self.liveFrames)),
            (Self.sensors(.read), ["2f02200b", "2f022004", "2f022003"]),
            (Self.sensors(.set(.steps, on: true)), ["2f02200b", "2f03220b01"]),
        ]
        for (context, frames) in expected {
            XCTAssertEqual(Set(every.map { $0.encoded() }.filter { allowed($0, context) }.map(hexString)), frames)
        }
    }

    /// LIVE-1: the only frames the live session added, in its own context only.
    static let liveFrames = ["060720000000010000", "060400000000", "2f03220203", "2f03260202", "2f03260200"]
    static let live = SendContext(inPairing: false, wizard: nil, live: true)

    /// LIVE-1, LIVE-2: the unconditional table is the one before LIVE-1, unchanged; the live table holds exactly the five
    /// frames, allowed in a live session's context and refused in a sync and in the wizard (audit A, nit 9).
    func testLiveAddedExactlyFiveFrames() {
        let before = ["0803000000", "1803080010", "1803180010", "0c00", "2f012b", "2f03220201", "280100", "2f022005",
                      "2f022002", "2f020100", "2f020101"]
        XCTAssertEqual(Allowlist.unconditional.map(hexString), before)
        XCTAssertEqual(Allowlist.liveOnly.map(hexString), Self.liveFrames)
        var acked = Self.readyWizard()
        acked.installState = .acked
        for frame in Self.liveFrames {
            XCTAssertTrue(allowed(hex(frame), Self.live), frame)
            assertRefused(hex(frame))
            assertRefused(hex(frame), Self.pairing())
            assertRefused(hex(frame), Self.pairing(acked))
            assertRefused(hex(frame), SendContext(inPairing: true, wizard: acked, live: true))   // the wizard wins
        }
        XCTAssertEqual(Command.liveMotionStart.encoded(), hex("060720000000010000"))
        XCTAssertEqual(Command.liveOff.encoded(), hex("060400000000"))
        XCTAssertEqual(Command.liveHeartRateStart.encoded(), hex("2f03220203"))
        XCTAssertEqual(Command.liveHeartRateSubscribe.encoded(), hex("2f03260202"))
        XCTAssertEqual(Command.liveHeartRateUnsubscribe.encoded(), hex("2f03260200"))
        // LIVE-2: no other `2f 03 26 ..` passes anywhere (open_oura also calls 2f 03 26 a generic parameter write), nor
        // another length.
        var acked2 = Self.readyWizard()
        acked2.installState = .acked
        for a in 0 ... 255 {
            for b in 0 ... 255 where !(a == 0x02 && (b == 0x02 || b == 0x00)) {
                let frame: [UInt8] = [0x2f, 0x03, 0x26, UInt8(a), UInt8(b)]
                for context in [Self.sync, Self.pairing(), Self.pairing(acked2), Self.live] where allowed(frame, context) {
                    XCTFail("\(hexString(frame)) passed")
                }
            }
        }
        for near in ["2f032602", "2f0326020200", "2f0426020200", "2f02260202", "2f03270202"] {
            for context in [Self.sync, Self.pairing(), Self.live] { assertRefused(hex(near), context) }
        }
        // Near misses: another mask (ON_DEMAND 0x200, TWO_HERTZ 0x400, ACM with them), another duration, another
        // delay, another mode, a shorter OFF; and nothing with tag 0x03 (RData).
        for near in ["060700020000010000", "060700040000010000", "060720020000010000", "060720000000020000",
                     "060720000000000000", "060720000000010001", "06072000000001000000", "0604000000", "0604010000",
                     "2f03220202", "2f03220200", "2f03220303", "0301", "030100"] {
            assertRefused(hex(near))
            assertRefused(hex(near), Self.pairing())
            assertRefused(hex(near), Self.live)
        }
    }

    static func sensors(_ access: SensorAccess, inPairing: Bool = false, wizard: WizardState? = nil, live: Bool = false) -> SendContext {
        SendContext(inPairing: inPairing, wizard: wizard, live: live, sensors: access)
    }

    /// METRICS-1: the nine frames, literally, each only in the context that names its sensor (and value); every other
    /// `2f 03 22 xx yy` and `2f 02 20 xx` is refused in every context but where it was allowed before.
    func testTheSensorsAddedExactlyNineFrames() {
        let frames: [(RingSensor, read: String, on: String, off: String)] = [
            (.steps, "2f02200b", "2f03220b01", "2f03220b00"),
            (.bloodOxygen, "2f022004", "2f03220401", "2f03220400"),
            (.workoutHeartRate, "2f022003", "2f03220301", "2f03220300"),
        ]
        XCTAssertEqual(frames.map(\.0), RingSensor.allCases)
        var expected: [(name: String, context: SendContext, frames: Set<String>)] = [
            ("read", Self.sensors(.read), Set(frames.map(\.read))),
        ]
        for (sensor, read, on, off) in frames {
            XCTAssertEqual(hexString(Command.featureStatus(feature: sensor.id).encoded()), read)
            XCTAssertEqual(hexString(Command.setSensor(sensor, on: true).encoded()), on)
            XCTAssertEqual(hexString(Command.setSensor(sensor, on: false).encoded()), off)
            expected.append(("\(sensor) on", Self.sensors(.set(sensor, on: true)), [read, on]))
            expected.append(("\(sensor) off", Self.sensors(.set(sensor, on: false)), [read, off]))
        }
        var acked = Self.readyWizard()
        acked.installState = .acked
        let before: Set<String> = ["2f022005", "2f022002", "2f03220201"]
        expected += [("sync", Self.sync, before), ("live", Self.live, before.union(["2f03220203"])),
                     ("wizard", Self.pairing(), before), ("wizard, acked", Self.pairing(acked), before)]
        // A sensor access joined to the wizard or a live session allows nothing.
        for access in [SensorAccess.read, .set(.steps, on: true)] {
            expected += [("in pairing", Self.sensors(access, inPairing: true), []),
                         ("with a wizard", Self.sensors(access, wizard: acked), []), ("live", Self.sensors(access, live: true), [])]
        }
        var every: [[UInt8]] = Self.rows().map(\.bytes) + Self.liveFrames.map(hex)
        for id in UInt8.min ... .max {
            every.append([0x2f, 0x02, 0x20, id])
            for value in UInt8.min ... .max { every.append([0x2f, 0x03, 0x22, id, value]) }
        }
        for (name, context, frames) in expected {
            let passed = Set(every.filter { allowed($0, context) }.map(hexString))
            let ours = context.sensors == nil ? passed.filter { $0.hasPrefix("2f0220") || $0.hasPrefix("2f0322") } : passed
            XCTAssertEqual(ours, frames, name)
            for frame in frames {   // another length
                assertRefused(hex(frame) + [0x00], context)
                assertRefused(Array(hex(frame).dropLast()), context)
            }
        }
    }

    func testEveryCommandEncodingIsAcceptedWhereItIsUsed() {
        var acked = Self.readyWizard()
        acked.installState = .acked
        let block = [UInt8](repeating: 0x5a, count: 16)
        let syncCommands: [Command] = [
            .firmware, .serial, .hardwareId, .battery, .nonce, .flush, .daytimeHeartRateAuto,
            .authenticate(block: block), .setClock(unixSeconds: 1798761600, tzByte: 0), .fetch(startMs: 1221517694),
            .featureStatus(feature: 5), .featureStatus(feature: 2), .capabilities(page: 0), .capabilities(page: 1),
        ]
        for command in syncCommands {
            XCTAssertTrue(allowed(command.encoded(), Self.sync), "\(command)")
        }
        XCTAssertTrue(allowed(Command.authenticate(block: block).encoded(), Self.pairing(acked)))
        XCTAssertTrue(allowed(Command.installKey(Self.key).encoded(), Self.pairing()))
        XCTAssertTrue(allowed(Command.setBundlingOn.encoded(), Self.pairing()))
        // Encodable but not allowed: other features and pages, a short block or key.
        assertRefused(Command.featureStatus(feature: 4).encoded())
        assertRefused(Command.capabilities(page: 2).encoded())
        assertRefused(Command.authenticate(block: [UInt8](repeating: 0, count: 15)).encoded())
        assertRefused(Command.installKey([UInt8](repeating: 0, count: 17)).encoded(), Self.pairing())
        assertRefused(Command.setBundlingOn.encoded())
        assertRefused(Command.installKey(Self.key).encoded())
    }

    func testEveryOneAndTwoByteFrameIsRefusedExceptTheProbe() {
        var accepted: [String] = []
        for a in 0 ... 255 {
            for context in [Self.sync, Self.pairing()] {
                if allowed([UInt8(a)], context) { accepted.append(hexString([UInt8(a)])) }
                for b in 0 ... 255 where allowed([UInt8(a), UInt8(b)], context) {
                    accepted.append(hexString([UInt8(a), UInt8(b)]))
                }
            }
        }
        XCTAssertEqual(accepted, ["0c00", "0c00"])
        assertRefused([])
    }

    /// A frame whose first byte, or first two bytes, begin no row is refused at every row's length and
    /// with every row's remaining bytes.
    func testEveryOneAndTwoBytePrefixNotInTheTableIsRefused() {
        let rows = Self.rows()
        var accepted: [String] = []
        var checked = 0
        for a in 0 ... 255 {
            let first = UInt8(a)
            if !Self.rowFirstBytes.contains(first) {
                for row in rows {
                    let bytes = [first] + row.bytes.dropFirst()
                    checked += 1
                    if allowed(bytes, row.context) { accepted.append(hexString(bytes)) }
                }
            }
            for b in 0 ... 255 where !Self.rowPrefixes.contains([first, UInt8(b)]) {
                for row in rows {
                    let bytes = [first, UInt8(b)] + row.bytes.dropFirst(2)
                    checked += 1
                    if allowed(bytes, row.context) { accepted.append(hexString(bytes)) }
                }
            }
        }
        XCTAssertEqual(accepted, [])
        XCTAssertEqual(Self.rowPrefixes.count, 11)
        XCTAssertEqual(checked, (256 - Self.rowFirstBytes.count) * rows.count + (65536 - 11) * rows.count)
    }

    func testNearMissesWrongLength() {
        for row in Self.rows() {
            assertRefused(row.bytes + [0x00], row.context, "with one byte added")
            assertRefused(Array(row.bytes.dropLast()), row.context, "with one byte removed")
        }
        // The length byte changed to match a longer frame.
        assertRefused(hex("2f022005") + [0x00])
        assertRefused(hex("2f0c4100") + [UInt8](repeating: 0, count: 8) + hex("001000"))
    }

    func testNearMissesOfTheFetch() {
        let start = [UInt8](repeating: 0x44, count: 8)
        assertRefused(hex("2f0c4100") + start + hex("0020"), Self.sync, "(8192 events)")   // the `00 20` maximum
        assertRefused(hex("2f0c4100") + start + hex("ffff"))
        assertRefused(hex("2f0c4100") + start + hex("1000"))
        assertRefused(hex("2f0c4101") + start + hex("0010"), Self.sync, "(buffer 1)")
        assertRefused(hex("2f0c4200") + start + hex("0010"))
        assertRefused(hex("10090000000008ffffffff"), Self.sync, "(the legacy fetch)")
    }

    func testNearMissesOfFixedFrames() {
        assertRefused(hex("2f03220401"), Self.sync, "(SpO2)")
        assertRefused(hex("2f03220401"), Self.pairing())
        assertRefused(hex("2f03220202"))
        assertRefused(hex("2f03220200"))
        assertRefused(hex("2f03260202"))
        assertRefused(hex("2f022003"))
        assertRefused(hex("2f020102"))
        assertRefused(hex("2f020300"))
        assertRefused(hex("2f020302"), Self.pairing())
        assertRefused(hex("0803000001"))
        assertRefused(hex("1803280009"), Self.sync, "(product code read)")
        assertRefused(hex("1803140010"), Self.sync, "(event subscription)")
        assertRefused(hex("160102"), Self.sync, "(deep sleep)")
        assertRefused(hex("1c0100"))
        assertRefused(hex("0c01"))
        assertRefused(hex("2f012c"))
        assertRefused(hex("280101"))
        assertRefused(hex("2f112e") + [UInt8](repeating: 0, count: 16))
        assertRefused(hex("2410") + [UInt8](repeating: 0, count: 15) + [0, 0], Self.pairing())
    }

    func testInstallRefusedWithoutEachWizardConditionInTurn() {
        let frame = hex("2410") + Self.key
        XCTAssertTrue(allowed(frame, Self.pairing()))
        let breakers: [(String, (inout WizardState) -> Void)] = [
            ("escrow_confirmed", { $0.escrowConfirmed = false }),
            ("offline_copy_confirmed", { $0.offlineCopyConfirmed = false }),
            ("bond_proven", { $0.bondProven = false }),
            ("reset_evidence nil", { $0.resetEvidence = nil }),
            ("reset_evidence C", { $0.resetEvidence = "C" }),
            ("reset_evidence empty", { $0.resetEvidence = "" }),
            ("install_attempts 3", { $0.installAttempts = 3 }),
            ("install_attempts -1", { $0.installAttempts = -1 }),
            ("key_sha256 nil", { $0.keySha256 = nil }),
            ("key_sha256 of another key", { $0.keySha256 = String(repeating: "0", count: 64) }),
            ("key_sha256 upper case", { $0.keySha256 = Self.keySha256.uppercased() }),
            ("key_sha256 fingerprint only", { $0.keySha256 = String(Self.keySha256.prefix(16)) }),
        ]
        for (name, breakIt) in breakers {
            var wizard = Self.readyWizard()
            breakIt(&wizard)
            assertRefused(frame, Self.pairing(wizard), "without \(name)")
        }
        // Not from PairingFlow, or with no wizard state.
        assertRefused(frame, SendContext(inPairing: false, wizard: Self.readyWizard()), "outside PairingFlow")
        assertRefused(frame, Self.pairing(nil), "with no wizard state")
        assertRefused(frame, Self.sync, "in a sync")
        // A different key than the one hashed.
        assertRefused(hex("2410") + [UInt8](repeating: 0x11, count: 16), Self.pairing())
    }

    /// Second line of defence (Project Agent ruling on the WP5a review): the install frame is refused when
    /// `install_state` is "refused", in every context, even with every other condition of the row met; every
    /// other install state leaves the row as it was.
    func testInstallRefusedAfterARefusalInEveryContext() {
        let frame = hex("2410") + Self.key
        for state in [InstallState.none, .sent, .acked, .refused, .unknown] {
            for attempts in 0 ... 2 {
                for evidence in ["A", "B"] {
                    var wizard = Self.readyWizard()
                    wizard.installState = state
                    wizard.installAttempts = attempts
                    wizard.resetEvidence = evidence
                    let label = "\(state), attempts \(attempts), evidence \(evidence)"
                    XCTAssertEqual(allowed(frame, Self.pairing(wizard)), state != .refused, "from PairingFlow, \(label)")
                    // The other contexts refuse the install whatever the state, so also when refused.
                    assertRefused(frame, SendContext(inPairing: false, wizard: wizard), "wizard without inPairing, \(label)")
                }
            }
        }
        assertRefused(frame, Self.sync, "in a sync")
        assertRefused(frame, Self.pairing(nil), "in the wizard with no wizard state")
        // The refusal does not leak into the other rows: the probe and the read-only frames stay allowed
        // with a refused wizard, and the authentication frame stays refused there (G3-1).
        var refused = Self.readyWizard()
        refused.installState = .refused
        XCTAssertTrue(allowed(hex("0c00"), Self.pairing(refused)))
        XCTAssertTrue(allowed(hex("0803000000"), Self.pairing(refused)))
        assertRefused(hex("2f112d") + [UInt8](repeating: 0x5a, count: 16), Self.pairing(refused), "authenticate after a refusal")
    }

    func testInstallAcceptedForEveryAllowedAttemptAndEvidence() {
        for attempts in 0 ... 2 {
            for evidence in ["A", "B"] {
                var wizard = Self.readyWizard()
                wizard.installAttempts = attempts
                wizard.resetEvidence = evidence
                XCTAssertTrue(allowed(hex("2410") + Self.key, Self.pairing(wizard)), "\(attempts) \(evidence)")
            }
        }
    }

    /// The row of amendment 1 G3-1 for each install_state.
    func testAuthenticationRowForEachInstallState() {
        let frame = hex("2f112d") + [UInt8](repeating: 0x5a, count: 16)
        for state in [InstallState.none, .sent, .acked, .refused, .unknown] {
            var wizard = Self.readyWizard()
            wizard.installState = state
            XCTAssertEqual(allowed(frame, Self.pairing(wizard)), state == .acked, "in the wizard, \(state)")
            XCTAssertEqual(allowed(frame, SendContext(inPairing: false, wizard: wizard)), state == .acked,
                           "wizard state without inPairing, \(state)")
        }
        XCTAssertTrue(allowed(frame, Self.sync), "in a sync: always")
        assertRefused(frame, Self.pairing(nil), "in the wizard with no wizard state")
    }

    func testBundlingOnlyFromPairingFlowWhenApproved() {
        let frame = hex("2f020301")
        XCTAssertTrue(allowed(frame, Self.pairing()))
        var wizard = Self.readyWizard()
        wizard.bundlingApproved = false
        assertRefused(frame, Self.pairing(wizard), "without bundling_approved")
        assertRefused(frame, SendContext(inPairing: false, wizard: Self.readyWizard()), "outside PairingFlow")
        assertRefused(frame, Self.pairing(nil), "with no wizard state")
        assertRefused(frame, Self.sync, "in a sync")
    }

    /// Amendment 29 §5.9 test 11 (§9.1): in part "adopt", `24 10 <key>` and `2f 02 03 01` are refused in every
    /// state, and `2f 11 2d` is allowed only with `escrow_confirmed` and `probe_class` "keyed", whatever the
    /// install state.
    func testTheTakeOverRows() {
        let auth = hex("2f112d") + [UInt8](repeating: 0x5a, count: 16)
        for state in [InstallState.none, .sent, .acked, .refused, .unknown] {
            for escrow in [false, true] {
                for probe in [nil, "keyed", "r02", "battery", "other"] {
                    for approved in [false, true] {
                        var wizard = Self.readyWizard()
                        wizard.part = "adopt"
                        wizard.installState = state
                        wizard.escrowConfirmed = escrow
                        wizard.probeClass = probe
                        wizard.bundlingApproved = approved
                        let name = "\(state) \(escrow) \(probe ?? "nil") \(approved)"
                        assertRefused(hex("2410") + Self.key, Self.pairing(wizard), "install: \(name)")
                        assertRefused(hex("2f020301"), Self.pairing(wizard), "bundling: \(name)")
                        XCTAssertEqual(allowed(auth, Self.pairing(wizard)), escrow && probe == "keyed", "auth: \(name)")
                    }
                }
            }
        }
    }
}
