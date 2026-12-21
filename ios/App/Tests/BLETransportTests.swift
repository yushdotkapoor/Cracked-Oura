// BLETransport's rules with a scripted driver (amendment 3 C3-G4, the notification stream rule;
// amendment 14 G-4, one transport per ring). CoreBluetooth itself is not involved.
//
// The key 4431967d8bacc2659743142b68391d9a and the authentication block 2f112da38a8772d3acb6db5c2b516dd56987c8 are test
// data from open_oura, https://github.com/Th0rgal/open_oura at commit e57c43c (crates/oura-link/src/client.rs:941 and
// :943), used here under its licence:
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

final class BLETransportTests: XCTestCase {
    static let ringId = "0f1e2d3c-4b5a-4978-8695-a4b3c2d1e0f1"
    static let otherRingId = "1a2b3c4d-5e6f-4a7b-8c9d-0e1f2a3b4c5d"

    /// Starts `connect()` and plays the driver's answer once the transport has asked for the connection.
    /// Like every wait in these tests it gives up after `patience` seconds, so a hung connect fails the
    /// test quickly instead of holding the run.
    private func connected(_ transport: BLETransport, _ driver: FakeDriver, as id: String = ringId,
                           file: StaticString = #filePath, line: UInt = #line) async throws {
        let before = driver.starts.count
        let task = Task { try await transport.connect() }
        await waitUntil("the driver to be started", file: file, line: line) { driver.starts.count == before + 1 }
        driver.emit(.ready(peripheralId: id))
        try await awaitedValue(of: task, "connect() to return after ready", file: file, line: line)
    }

    private func collect(_ stream: AsyncStream<[UInt8]>) -> Task<[[UInt8]], Never> {
        Task {
            var all: [[UInt8]] = []
            for await item in stream { all.append(item) }
            return all
        }
    }

    func testProfileConstants() {
        XCTAssertEqual(RingGATT.service, "98ed0001-a541-11e4-b6a0-0002a5d5c51b")
        XCTAssertEqual(RingGATT.writeCharacteristic, "98ed0002-a541-11e4-b6a0-0002a5d5c51b")
        XCTAssertEqual(RingGATT.restoreIdentifier, "org.crackedoura.ring.central")
        // CBCharacteristicProperties: read 0x02, writeWithoutResponse 0x04, write 0x08, notify 0x10, indicate 0x20.
        XCTAssertTrue(RingGATT.isSubscribable(properties: 0x10))
        XCTAssertTrue(RingGATT.isSubscribable(properties: 0x20))
        XCTAssertTrue(RingGATT.isSubscribable(properties: 0x12))
        XCTAssertFalse(RingGATT.isSubscribable(properties: 0x0e))
        XCTAssertFalse(RingGATT.isSubscribable(properties: 0))
        XCTAssertEqual((0 ..< 256).filter { RingGATT.isInsufficientSecurity(attCode: $0) }, [0x05, 0x0f])
    }

    func testConnectWithTheStoredPeripheral() async throws {
        let driver = FakeDriver()
        let transport = BLECentral(driver: driver).transport(peripheralId: Self.ringId)
        XCTAssertEqual(transport.peripheralId, Self.ringId)
        try await connected(transport, driver)
        XCTAssertEqual(driver.starts.count, 1)
        XCTAssertEqual(driver.starts[0].peripheralId, Self.ringId, "one transport per ring: it asks for its own ring")
        XCTAssertFalse(transport.lastAttErrorWasInsufficientSecurity)
    }

    func testConnectByScanLearnsThePeripheral() async throws {
        let driver = FakeDriver()
        let transport = BLECentral(driver: driver).transport(peripheralId: nil)
        XCTAssertNil(transport.peripheralId)
        try await connected(transport, driver)
        XCTAssertNil(driver.starts[0].peripheralId, "no identifier: the driver scans for the service")
        XCTAssertEqual(transport.peripheralId, Self.ringId)
        // The next connection of this transport goes to the ring it found, not to whatever a scan finds.
        await transport.disconnect()
        try await connected(transport, driver)
        XCTAssertEqual(driver.starts[1].peripheralId, Self.ringId)
    }

    func testConnectDoesNotReturnBeforeReady() async throws {
        let driver = FakeDriver()
        let transport = BLECentral(driver: driver).transport(peripheralId: Self.ringId)
        let done = Flag()
        let task = Task {
            try await transport.connect()
            done.set()
        }
        await waitUntil("start") { driver.starts.count == 1 }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(done.isSet)
        driver.emit(.ready(peripheralId: Self.ringId))
        try await awaitedValue(of: task)
        XCTAssertTrue(done.isSet)
    }

    func testNothingIsDroppedWhileNobodyReads() async throws {
        let driver = FakeDriver()
        let transport = BLECentral(driver: driver).transport(peripheralId: Self.ringId)
        try await connected(transport, driver)
        // 5,000 notifications arrive before the consumer even asks for the stream.
        let sent = (0 ..< 5000).map { [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8), 0x2f] }
        for bytes in sent { driver.emit(.value(bytes)) }
        let reader = collect(transport.notifications())
        driver.emit(.disconnected)
        let received = try await awaitedValue(of: reader)
        XCTAssertEqual(received.count, 5000)
        XCTAssertEqual(received, sent, "all of them, in order, byte for byte")
    }

    func testNotificationThatArrivesDuringConnectIsKept() async throws {
        let driver = FakeDriver()
        let transport = BLECentral(driver: driver).transport(peripheralId: Self.ringId)
        let task = Task { try await transport.connect() }
        await waitUntil("start") { driver.starts.count == 1 }
        driver.emit(.value([1]))   // subscribed to one characteristic, another still pending
        driver.emit(.ready(peripheralId: Self.ringId))
        try await awaitedValue(of: task)
        driver.emit(.value([2]))
        let reader = collect(transport.notifications())
        await transport.disconnect()
        let received = try await awaitedValue(of: reader)
        XCTAssertEqual(received, [[1], [2]])
    }

    func testStreamFinishesOnlyOnLinkLossOrDisconnect() async throws {
        let driver = FakeDriver()
        let transport = BLECentral(driver: driver).transport(peripheralId: Self.ringId)
        try await connected(transport, driver)
        let finished = Flag()
        let stream = transport.notifications()
        let reader = Task {
            var count = 0
            for await _ in stream { count += 1 }
            finished.set()
            return count
        }
        driver.emit(.value([1]))
        driver.emit(.attError(code: 0x0e))
        driver.emit(.wrote(nil))            // an answer nobody waits for
        driver.emit(.ready(peripheralId: Self.ringId))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(finished.isSet, "the stream is still open")
        driver.emit(.value([2]))
        await transport.disconnect()
        let count = try await awaitedValue(of: reader)
        XCTAssertEqual(count, 2)
        XCTAssertEqual(driver.cancels, 1, "a deliberate disconnect lets go of the link")
    }

    func testOneStreamPerConnection() async throws {
        let driver = FakeDriver()
        let transport = BLECentral(driver: driver).transport(peripheralId: Self.ringId)
        // Before any connection: a stream that is already over.
        let none = try await awaitedValue(of: collect(transport.notifications()))
        XCTAssertEqual(none, [])

        try await connected(transport, driver)
        let first = collect(transport.notifications())
        driver.emit(.value([1]))
        driver.emit(.disconnected)
        let firstItems = try await awaitedValue(of: first)
        XCTAssertEqual(firstItems, [[1]])
        // After the link is lost the old stream stays finished.
        let after = try await awaitedValue(of: collect(transport.notifications()))
        XCTAssertEqual(after, [])

        try await connected(transport, driver)
        let second = collect(transport.notifications())
        driver.emit(.value([2]))
        await transport.disconnect()
        let secondItems = try await awaitedValue(of: second)
        XCTAssertEqual(secondItems, [[2]], "the new connection has its own stream, with nothing of the old one")
    }

    func testEventsOfAnOldConnectionAreIgnored() async throws {
        let driver = FakeDriver()
        let transport = BLECentral(driver: driver).transport(peripheralId: Self.ringId)
        try await connected(transport, driver)
        let old = driver.lastAttempt
        await transport.disconnect()
        try await connected(transport, driver)
        XCTAssertNotEqual(driver.lastAttempt, old)
        let reader = collect(transport.notifications())
        // Late callbacks of the first connection: a notification and its disconnect.
        driver.emit(.value([0xee]), attempt: old)
        driver.emit(.attError(code: 0x0f), attempt: old)
        driver.emit(.disconnected, attempt: old)
        driver.emit(.value([1]))
        // The second connection is still usable.
        let write = Task { try await transport.write([0x0c, 0x00]) }
        await waitUntil("write") { driver.writes.count == 1 }
        driver.emit(.wrote(.writeFailed(att: 0x0f)), attempt: old)
        driver.emit(.wrote(nil))
        try await awaitedValue(of: write)
        XCTAssertFalse(transport.lastAttErrorWasInsufficientSecurity, "the old connection's refusal is not this one's")
        await transport.disconnect()
        let received = try await awaitedValue(of: reader)
        XCTAssertEqual(received, [[1]])
    }

    func testWriteWaitsForTheResponse() async throws {
        let driver = FakeDriver()
        let transport = BLECentral(driver: driver).transport(peripheralId: Self.ringId)
        try await connected(transport, driver)
        let done = Flag()
        let task = Task {
            try await transport.write([0x2f, 0x01, 0x2b])
            done.set()
        }
        await waitUntil("write") { driver.writes.count == 1 }
        XCTAssertEqual(driver.writes[0].bytes, [0x2f, 0x01, 0x2b])
        XCTAssertEqual(driver.writes[0].attempt, driver.lastAttempt)
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(done.isSet, "with response: not done until the ring has answered")
        driver.emit(.wrote(nil))
        try await awaitedValue(of: task)
        // The next write goes out in turn.
        let next = Task { try await transport.write([0x0c, 0x00]) }
        await waitUntil("second write") { driver.writes.count == 2 }
        driver.emit(.wrote(nil))
        try await awaitedValue(of: next)
        XCTAssertEqual(driver.writes.map(\.bytes), [[0x2f, 0x01, 0x2b], [0x0c, 0x00]])
    }

    func testWriteWithoutAConnectionSendsNothing() async {
        let driver = FakeDriver()
        let transport = BLECentral(driver: driver).transport(peripheralId: Self.ringId)
        await assertThrows(BLEError.notConnected) { try await transport.write([0x0c, 0x00]) }
        // Also while still connecting.
        let connecting = Task { try await transport.connect() }
        await waitUntil("start") { driver.starts.count == 1 }
        await assertThrows(BLEError.notConnected) { try await transport.write([0x0c, 0x00]) }
        await transport.disconnect()
        _ = await result(of: connecting)
        // And after the link is gone.
        await assertThrows(BLEError.notConnected) { try await transport.write([0x0c, 0x00]) }
        XCTAssertTrue(driver.writes.isEmpty)
    }

    func testASecondWriteWhileOneWaitsIsRefused() async throws {
        let driver = FakeDriver()
        let transport = BLECentral(driver: driver).transport(peripheralId: Self.ringId)
        try await connected(transport, driver)
        let first = Task { try await transport.write([1]) }
        await waitUntil("write") { driver.writes.count == 1 }
        await assertThrows(BLEError.busy) { try await transport.write([2]) }
        XCTAssertEqual(driver.writes.count, 1)
        driver.emit(.wrote(nil))
        try await awaitedValue(of: first)
    }

    /// Writes on `transport` and plays the ring's answer.
    private func writeAnswered(_ transport: BLETransport, _ driver: FakeDriver, _ answer: BLEError?,
                               file: StaticString = #filePath, line: UInt = #line) async -> Result<Void, Error> {
        let before = driver.writes.count
        let task = Task { try await transport.write([0x08, 0x03, 0x00, 0x00, 0x00]) }
        await waitUntil("write", file: file, line: line) { driver.writes.count == before + 1 }
        driver.emit(.wrote(answer))
        return await result(of: task, "the write's answer", file: file, line: line)
    }

    func testWriteErrorsAndTheSecurityFlag() async throws {
        for code in [0x05, 0x0f] {
            let driver = FakeDriver()
            let transport = BLECentral(driver: driver).transport(peripheralId: Self.ringId)
            try await connected(transport, driver)
            // An error that is not an ATT error says nothing about security either way.
            let plain = await writeAnswered(transport, driver, .writeFailed(att: nil))
            XCTAssertEqual(plain.failure as? BLEError, .writeFailed(att: nil))
            XCTAssertFalse(transport.lastAttErrorWasInsufficientSecurity)
            let refused = await writeAnswered(transport, driver, .writeFailed(att: code))
            XCTAssertEqual(refused.failure as? BLEError, .writeFailed(att: code))
            XCTAssertTrue(transport.lastAttErrorWasInsufficientSecurity, "ATT \(code)")
            // The write then succeeds: that does not erase how the first write was answered ...
            let ok = await writeAnswered(transport, driver, nil)
            XCTAssertNil(ok.failure)
            XCTAssertTrue(transport.lastAttErrorWasInsufficientSecurity)
            // ... and neither does an ATT error of another kind after it.
            let other = await writeAnswered(transport, driver, .writeFailed(att: 0x03))
            XCTAssertEqual(other.failure as? BLEError, .writeFailed(att: 0x03))
            XCTAssertTrue(transport.lastAttErrorWasInsufficientSecurity)
        }
    }

    func testAnySecurityRefusalBeforeTheFirstSuccessfulWriteCounts() async throws {
        // Design v3 G1, as ruled: any write or subscription refused with 0x05 or 0x0f before the first
        // successful write. 0x0e ("unlikely error") stands for any ATT error that is not about security.
        for (codes, expected) in [([0x0f, 0x0e], true), ([0x05, 0x0e, 0x0e], true), ([0x0e, 0x0f], true),
                                  ([0x0e, 0x0e, 0x05], true), ([0x0e, 0x05, 0x0e], true), ([0x0e], false),
                                  ([0x0e, 0x0e], false), ([0x05], true), ([0x0f], true), ([], false)] {
            // Refused writes on a connection, then a write that succeeds.
            let driver = FakeDriver()
            let transport = BLECentral(driver: driver).transport(peripheralId: Self.ringId)
            try await connected(transport, driver)
            for code in codes {
                let refused = await writeAnswered(transport, driver, .writeFailed(att: code))
                XCTAssertEqual(refused.failure as? BLEError, .writeFailed(att: code))
            }
            let ok = await writeAnswered(transport, driver, nil)
            XCTAssertNil(ok.failure)
            XCTAssertEqual(transport.lastAttErrorWasInsufficientSecurity, expected, "\(codes) on the writes")

            // Attempts that fail on a refused subscription, then one that works and writes.
            let retryDriver = FakeDriver()
            let retried = BLECentral(driver: retryDriver).transport(peripheralId: Self.ringId)
            for code in codes {
                let before = retryDriver.starts.count
                let attempt = Task { try await retried.connect() }
                await waitUntil("start") { retryDriver.starts.count == before + 1 }
                retryDriver.emit(.failed(.subscribeFailed(att: code)))
                let outcome = await result(of: attempt)
                XCTAssertEqual(outcome.failure as? BLEError, .subscribeFailed(att: code))
            }
            try await connected(retried, retryDriver)
            _ = await writeAnswered(retried, retryDriver, nil)
            XCTAssertEqual(retried.lastAttErrorWasInsufficientSecurity, expected, "\(codes) on the subscriptions")
        }
    }

    func testARefusalAfterOtherErrorsStillCounts() async throws {
        // 0x0e, then 0x0f, then success: the refusal is on record although it was not the first error.
        let driver = FakeDriver()
        let transport = BLECentral(driver: driver).transport(peripheralId: Self.ringId)
        try await connected(transport, driver)
        _ = await writeAnswered(transport, driver, .writeFailed(att: 0x0e))
        XCTAssertFalse(transport.lastAttErrorWasInsufficientSecurity)
        _ = await writeAnswered(transport, driver, .writeFailed(att: 0x0f))
        XCTAssertTrue(transport.lastAttErrorWasInsufficientSecurity)
        let ok = await writeAnswered(transport, driver, nil)
        XCTAssertNil(ok.failure)
        XCTAssertTrue(transport.lastAttErrorWasInsufficientSecurity)
    }

    func testAnErrorOnANotificationNeverCounts() async throws {
        // A notification's error, of any kind, neither makes the record nor hides a later refusal.
        let driver = FakeDriver()
        let transport = BLECentral(driver: driver).transport(peripheralId: Self.ringId)
        try await connected(transport, driver)
        driver.emit(.attError(code: 0x0e))
        _ = await writeAnswered(transport, driver, .writeFailed(att: 0x0f))
        XCTAssertTrue(transport.lastAttErrorWasInsufficientSecurity)

        // 0x05 and 0x0f on notifications, during the connect and after it, before any write.
        let quiet = FakeDriver()
        let fresh = BLECentral(driver: quiet).transport(peripheralId: Self.ringId)
        let task = Task { try await fresh.connect() }
        await waitUntil("start") { quiet.starts.count == 1 }
        quiet.emit(.attError(code: 0x05))
        quiet.emit(.attError(code: 0x0f))
        quiet.emit(.ready(peripheralId: Self.ringId))
        try await awaitedValue(of: task)
        quiet.emit(.attError(code: 0x0f))
        quiet.emit(.attError(code: 0x05))
        XCTAssertFalse(fresh.lastAttErrorWasInsufficientSecurity)
        let ok = await writeAnswered(fresh, quiet, nil)
        XCTAssertNil(ok.failure)
        XCTAssertFalse(fresh.lastAttErrorWasInsufficientSecurity)
    }

    func testNothingAfterTheFirstSuccessfulWriteIsEvidence() async throws {
        let driver = FakeDriver()
        let transport = BLECentral(driver: driver).transport(peripheralId: Self.ringId)
        try await connected(transport, driver)
        // An answer nobody waited for is not a successful write.
        driver.emit(.wrote(nil))
        let ok = await writeAnswered(transport, driver, nil)
        XCTAssertNil(ok.failure)
        // The first write succeeded without an error: what comes later is not the bond proof's.
        let refused = await writeAnswered(transport, driver, .writeFailed(att: 0x0f))
        XCTAssertEqual(refused.failure as? BLEError, .writeFailed(att: 0x0f))
        driver.emit(.attError(code: 0x05))
        XCTAssertFalse(transport.lastAttErrorWasInsufficientSecurity)
        // The next connection starts a new record, which a refusal does count in.
        await transport.disconnect()
        try await connected(transport, driver)
        _ = await writeAnswered(transport, driver, .writeFailed(att: 0x05))
        XCTAssertTrue(transport.lastAttErrorWasInsufficientSecurity)
    }

    func testAnAnswerNobodyWaitedForDoesNotCloseTheRecord() async throws {
        let driver = FakeDriver()
        let transport = BLECentral(driver: driver).transport(peripheralId: Self.ringId)
        try await connected(transport, driver)
        driver.emit(.wrote(nil))
        _ = await writeAnswered(transport, driver, .writeFailed(att: 0x0f))
        XCTAssertTrue(transport.lastAttErrorWasInsufficientSecurity)
    }

    func testSubscriptionRefusedForSecurityIsRememberedAcrossTheReconnect() async throws {
        let driver = FakeDriver()
        let transport = BLECentral(driver: driver).transport(peripheralId: nil)
        let first = Task { try await transport.connect() }
        await waitUntil("start") { driver.starts.count == 1 }
        driver.emit(.failed(.subscribeFailed(att: 0x0f)))
        let outcome = await result(of: first)
        XCTAssertEqual(outcome.failure as? BLEError, .subscribeFailed(att: 0x0f))
        XCTAssertTrue(transport.lastAttErrorWasInsufficientSecurity)
        XCTAssertEqual(driver.cancels, 1)
        // The owner approves the pairing prompt; the next attempt works, and the record is still there.
        try await connected(transport, driver)
        XCTAssertTrue(transport.lastAttErrorWasInsufficientSecurity)
        // A later ATT error of another kind does not lose the evidence.
        driver.emit(.attError(code: 0x0e))
        XCTAssertTrue(transport.lastAttErrorWasInsufficientSecurity)
        // The record belongs to this connection and the attempts that led to it: the next connection
        // starts a new one.
        await transport.disconnect()
        XCTAssertTrue(transport.lastAttErrorWasInsufficientSecurity)
        try await connected(transport, driver)
        XCTAssertFalse(transport.lastAttErrorWasInsufficientSecurity)
        // A refused write of the new connection is on its record.
        _ = await writeAnswered(transport, driver, .writeFailed(att: 0x05))
        XCTAssertTrue(transport.lastAttErrorWasInsufficientSecurity)
    }

    // MARK: One transport per ring, one central (amendment 14 G-4)

    func testARingHasOneTransport() {
        let central = BLECentral(driver: FakeDriver())
        let first = central.transport(peripheralId: Self.ringId)
        XCTAssertTrue(central.transport(peripheralId: Self.ringId) === first)
        XCTAssertTrue(central.transport(peripheralId: Self.ringId.uppercased()) === first)
        XCTAssertFalse(central.transport(peripheralId: Self.otherRingId) === first)
        // Before a ring has been seen there is one scanning transport, not one per caller.
        let scanner = central.transport(peripheralId: nil)
        XCTAssertTrue(central.transport(peripheralId: nil) === scanner)
        XCTAssertFalse(scanner === first)
    }

    func testOnlyOneTransportHoldsTheLink() async throws {
        let driver = FakeDriver()
        let central = BLECentral(driver: driver)
        let first = central.transport(peripheralId: Self.ringId)
        let second = central.transport(peripheralId: Self.otherRingId)
        try await connected(first, driver)
        await assertThrows(.busy) { try await second.connect() }
        XCTAssertEqual(driver.starts.count, 1, "the driver was not asked for a second connection")
        XCTAssertEqual(driver.cancels, 0, "and the first one was not disturbed")
        // The refused transport is not left half connected.
        await assertThrows(.notConnected) { try await second.write([0x0c]) }
        await first.disconnect()
        try await connected(second, driver, as: Self.otherRingId)
        XCTAssertEqual(driver.starts[1].peripheralId, Self.otherRingId)
        await assertThrows(.busy) { try await first.connect() }
    }

    func testTheScanningTransportBecomesTheRingsTransport() async throws {
        let driver = FakeDriver()
        let central = BLECentral(driver: driver)
        let wizard = central.transport(peripheralId: nil)
        try await connected(wizard, driver)
        // The drain asks for the transport of the stored peripheral_id and gets the wizard's.
        XCTAssertTrue(central.transport(peripheralId: Self.ringId) === wizard)
        // A later wizard run for another ring gets a scanning transport of its own.
        XCTAssertFalse(central.transport(peripheralId: nil) === wizard)
    }

    func testAScanThatFindsARingWithATransportDoesNotMakeASecondOne() async throws {
        let driver = FakeDriver()
        let central = BLECentral(driver: driver)
        let drain = central.transport(peripheralId: Self.ringId)
        let wizard = central.transport(peripheralId: nil)
        let task = Task { try await wizard.connect() }
        await waitUntil("start") { driver.starts.count == 1 }
        driver.emit(.ready(peripheralId: Self.ringId.uppercased()))
        let outcome = await result(of: task)
        XCTAssertEqual(outcome.failure as? BLEError, .ringHasTransport)
        XCTAssertEqual(driver.cancels, 1, "the link the scan made is dropped")
        XCTAssertNil(wizard.peripheralId)
        await assertThrows(.notConnected) { try await wizard.write([0x0c]) }
        XCTAssertTrue(central.transport(peripheralId: Self.ringId) === drain)
        try await connected(drain, driver)
    }

    func testADroppedTransportGivesTheLinkBack() async throws {
        let driver = FakeDriver()
        let central = BLECentral(driver: driver)
        var first: BLETransport? = central.transport(peripheralId: Self.ringId)
        try await connected(first!, driver)
        first = nil
        XCTAssertEqual(driver.cancels, 1)
        let again = central.transport(peripheralId: Self.ringId)
        try await connected(again, driver)
    }

    /// A transport that holds the link gives it back in its deinit, which takes the central's lock. So no
    /// transport may die while that lock is held: a lookup that keeps a transport alive for a moment under
    /// the lock, and whose reference turns out to be the last one, would run that deinit there and wait for
    /// itself for ever. Transports that hold the link are dropped on several threads while other threads
    /// look transports up and try to connect through the same central; everything must come to an end.
    /// Plain threads, not tasks: a deadlock must not take the test's own executor down with it.
    func testDroppingTransportsWhileOthersUseTheCentralDoesNotDeadlock() {
        let central = BLECentral(driver: FakeDriver(answersStart: true))
        // Few rings, so that a lookup is often holding the very transport that is being dropped.
        let rings = [Self.ringId, Self.otherRingId]
        let probe = central.transport(peripheralId: "2b3c4d5e-6f70-4a8b-9cad-1e2f3a4b5c6d")
        let stop = Flag()
        let droppersDone = Counter()
        let othersDone = Counter()
        let connects = Counter()

        /// connect() from a plain thread; gives up after a while so that a deadlock elsewhere cannot hold
        /// this thread for ever.
        @Sendable func connectBlocking(_ transport: BLETransport) -> Bool {
            let done = DispatchSemaphore(value: 0)
            let succeeded = Flag()
            Task {
                if (try? await transport.connect()) != nil { succeeded.set() }
                done.signal()
            }
            return done.wait(timeout: .now() + 5) == .success && succeeded.isSet
        }

        let droppers = 3
        for dropper in 0 ..< droppers {
            Thread {
                for round in 0 ..< 1000 {
                    var transport: BLETransport? = central.transport(peripheralId: rings[(dropper + round) % rings.count])
                    if connectBlocking(transport!) { connects.add() }
                    transport = nil  // perhaps the last reference: the link is given back here
                }
                droppersDone.add()
            }.start()
        }
        let others = 4
        for other in 0 ..< others {
            Thread {
                while !stop.isSet {
                    // Looks the rings up, perhaps while their transports are being dropped.
                    for ring in rings { _ = central.transport(peripheralId: ring) }
                    _ = central.transport(peripheralId: nil)
                    // Asks the central who holds the link, perhaps while the holder is being dropped.
                    if other == 0, connectBlocking(probe) {
                        let done = DispatchSemaphore(value: 0)
                        Task {
                            await probe.disconnect()
                            done.signal()
                        }
                        _ = done.wait(timeout: .now() + 5)
                    }
                }
                othersDone.add()
            }.start()
        }

        let deadline = Date() + 10
        while droppersDone.value < droppers, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        stop.set()
        while othersDone.value < others, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertEqual(droppersDone.value, droppers, "deadlock: a transport died under the central's lock")
        XCTAssertEqual(othersDone.value, others, "deadlock: a transport died under the central's lock")
        XCTAssertGreaterThan(connects.value, 0, "no transport ever held the link: the test tested nothing")
    }

    func testTheCentralStartsNothingForAnAttemptThatIsOver() async throws {
        let driver = FakeDriver()
        let central = BLECentral(driver: driver)
        let transport = central.transport(peripheralId: Self.ringId)
        try await connected(transport, driver)
        let old = driver.lastAttempt
        await transport.disconnect()
        XCTAssertEqual(driver.cancels, 1)
        // A start, a write or a second cancel that lost the race against the end of its attempt.
        central.start(attempt: old, peripheralId: Self.ringId, afterMs: 0)
        central.write(attempt: old, bytes: [0x0c])
        central.finish(attempt: old)
        XCTAssertEqual(driver.starts.count, 1)
        XCTAssertEqual(driver.writes.count, 0)
        XCTAssertEqual(driver.cancels, 1)
        // And the cancel of an old attempt cannot land on a newer one.
        try await connected(transport, driver)
        central.finish(attempt: old)
        XCTAssertEqual(driver.cancels, 1)
        try await written(transport, driver)
    }

    private func written(_ transport: BLETransport, _ driver: FakeDriver) async throws {
        let before = driver.writes.count
        let write = Task { try await transport.write([0x0c, 0x00]) }
        await waitUntil("write") { driver.writes.count == before + 1 }
        driver.emit(.wrote(nil))
        try await awaitedValue(of: write)
    }

    // MARK: Stale events handed straight to the transport (the central drops most; these are the races)

    func testAStaleReadyDoesNotCompleteANewConnect() async throws {
        let driver = FakeDriver()
        let transport = BLECentral(driver: driver).transport(peripheralId: Self.ringId)
        try await connected(transport, driver)
        let old = driver.lastAttempt
        await transport.disconnect()
        let done = Flag()
        let task = Task {
            try await transport.connect()
            done.set()
        }
        await waitUntil("start") { driver.starts.count == 2 }
        transport.handle(attempt: old, event: .ready(peripheralId: Self.ringId))
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(done.isSet, "the ready of the old attempt completed the new connect")
        await assertThrows(.notConnected) { try await transport.write([0x0c]) }
        driver.emit(.ready(peripheralId: Self.ringId))
        try await awaitedValue(of: task)
    }

    func testTheEndOfAnOldAttemptDoesNotEndANewerOne() async throws {
        let driver = FakeDriver()
        let transport = BLECentral(driver: driver).transport(peripheralId: Self.ringId)
        try await connected(transport, driver)
        let old = driver.lastAttempt
        await transport.disconnect()
        // While the next attempt is still connecting: its connect is not failed.
        let task = Task { try await transport.connect() }
        await waitUntil("start") { driver.starts.count == 2 }
        transport.handle(attempt: old, event: .disconnected)
        transport.handle(attempt: old, event: .failed(.connectFailed))
        driver.emit(.ready(peripheralId: Self.ringId))
        try await awaitedValue(of: task, "the new connect, which the old attempt's end must not fail")
        // Once it is ready: the connection, its stream and the link stay.
        let reader = collect(transport.notifications())
        transport.handle(attempt: old, event: .disconnected)
        transport.handle(attempt: old, event: .failed(.profileMismatch))
        XCTAssertEqual(driver.cancels, 1, "only the deliberate disconnect let go of the link")
        driver.emit(.value([1]))
        try await written(transport, driver)
        await transport.disconnect()
        let received = try await awaitedValue(of: reader)
        XCTAssertEqual(received, [[1]])
    }

    func testANotificationOfAnOldAttemptDoesNotReachTheNewStream() async throws {
        let driver = FakeDriver()
        let transport = BLECentral(driver: driver).transport(peripheralId: Self.ringId)
        try await connected(transport, driver)
        let old = driver.lastAttempt
        await transport.disconnect()
        try await connected(transport, driver)
        let reader = collect(transport.notifications())
        transport.handle(attempt: old, event: .value([0xee]))
        driver.emit(.value([1]))
        await transport.disconnect()
        let received = try await awaitedValue(of: reader)
        XCTAssertEqual(received, [[1]])
    }

    func testAnAnswerOfAnOldAttemptDoesNotAnswerTheNewWrite() async throws {
        let driver = FakeDriver()
        let transport = BLECentral(driver: driver).transport(peripheralId: Self.ringId)
        try await connected(transport, driver)
        let old = driver.lastAttempt
        await transport.disconnect()
        try await connected(transport, driver)
        let done = Flag()
        let write = Task {
            try await transport.write([0x0c, 0x00])
            done.set()
        }
        await waitUntil("write") { driver.writes.count == 1 }
        transport.handle(attempt: old, event: .wrote(.writeFailed(att: 0x0e)))
        transport.handle(attempt: old, event: .wrote(nil))
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(done.isSet, "the old attempt's answer was taken for the new write's")
        driver.emit(.wrote(nil))
        try await awaitedValue(of: write, "the write, answered by its own attempt")
    }

    /// Also what makes end() forget the attempt: without that, the ended attempt's late error would count.
    func testALateAttErrorOfAnEndedAttemptLeavesNoRecord() async throws {
        let driver = FakeDriver()
        let transport = BLECentral(driver: driver).transport(peripheralId: Self.ringId)
        try await connected(transport, driver)
        let old = driver.lastAttempt
        await transport.disconnect()
        transport.handle(attempt: old, event: .attError(code: 0x0f))
        transport.handle(attempt: old, event: .wrote(.writeFailed(att: 0x05)))
        transport.handle(attempt: old, event: .failed(.subscribeFailed(att: 0x0f)))
        XCTAssertFalse(transport.lastAttErrorWasInsufficientSecurity)
    }

    // MARK: The driver's record of its own cancels

    func testADisconnectFollowedAtOnceByAConnectWaitsForTheOldCallback() {
        var cancels = PendingCancels(limit: 10)
        // disconnect(): the driver cancels the connected ring. connect() straight after gets the same
        // peripheral back, still linked as far as the system is concerned.
        cancels.cancelled("ring", linkExisted: true, at: 100)
        XCTAssertEqual(cancels.mustWait(for: "ring", nowDisconnected: false, at: 100.1), .until(110),
                       "the new attempt must not take it yet")
        XCTAssertEqual(cancels.mustWait(for: "ring", nowDisconnected: false, at: 101), .until(110),
                       "asking twice changes nothing")
        // The old connection's callback: it is the driver's own, so nothing is reported for it ...
        XCTAssertTrue(cancels.disconnectArrived("ring", at: 101.4))
        // ... and the waiting attempt goes on.
        XCTAssertEqual(cancels.mustWait(for: "ring", nowDisconnected: true, at: 101.5), .no)
        // From here on a disconnect of that ring is a real one.
        XCTAssertFalse(cancels.disconnectArrived("ring", at: 101.6))
        XCTAssertEqual(cancels, PendingCancels(limit: 10))
    }

    /// LIVE-5, the live session's first connect: the app cancels the ring's pending connect (the system then has
    /// the ring as disconnected at once) and connects straight away; the cancel's callback comes after the new
    /// attempt has taken the peripheral. It is the cancel's, not the new attempt failing.
    func testACancelledPendingConnectsLateCallbackIsNotTheNewAttemptFailing() {
        var cancels = PendingCancels(limit: 10)
        cancels.cancelled("ring", linkExisted: true, at: 100)   // it was connecting
        XCTAssertEqual(cancels.mustWait(for: "ring", nowDisconnected: true, at: 100.01), .no, "no wait: the system has it disconnected")
        XCTAssertTrue(cancels.disconnectArrived("ring", at: 100.4), "the late callback: the cancel's, nothing reported")
        XCTAssertFalse(cancels.disconnectArrived("ring", at: 101), "a later one is real")
        XCTAssertEqual(cancels, PendingCancels(limit: 10))
    }

    func testTheOwedCallbackIsTakenOnlyOnce() {
        // disconnect() with no connect() after it: the driver's own callback arrives and nothing asks.
        var cancels = PendingCancels(limit: 10)
        cancels.cancelled("ring", linkExisted: true, at: 100)
        XCTAssertTrue(cancels.disconnectArrived("ring", at: 100.2), "the driver's own callback")
        // The next disconnect of that ring is a real one, to be reported ...
        XCTAssertFalse(cancels.disconnectArrived("ring", at: 100.3), "a second callback is not the driver's own")
        // ... and a new attempt does not wait for a callback that has come.
        XCTAssertEqual(cancels.mustWait(for: "ring", nowDisconnected: false, at: 100.5), .no)
        XCTAssertEqual(cancels, PendingCancels(limit: 10))
    }

    func testACallbackThatNeverComesHoldsTheNextAttemptOnlyUntilTheLimit() {
        // The ring was still connecting or disconnecting when it was cancelled, and the system neither
        // calls back nor reports it as disconnected.
        var cancels = PendingCancels(limit: 2.5)
        cancels.cancelled("ring", linkExisted: true, at: 50)
        XCTAssertEqual(cancels.mustWait(for: "ring", nowDisconnected: false, at: 51), .until(52.5))
        XCTAssertEqual(cancels.mustWait(for: "ring", nowDisconnected: false, at: 52.4), .until(52.5))
        // The driver asks again at the deadline: the attempt goes on, and the record is dropped ...
        XCTAssertEqual(cancels.mustWait(for: "ring", nowDisconnected: false, at: 52.5), .no)
        XCTAssertEqual(cancels, PendingCancels(limit: 2.5))
        // ... so a callback that comes after all is reported, as an event of the new attempt.
        XCTAssertFalse(cancels.disconnectArrived("ring", at: 52.6))
        // An attempt that first asks after the limit has passed does not wait at all.
        cancels.cancelled("ring", linkExisted: true, at: 60)
        XCTAssertEqual(cancels.mustWait(for: "ring", nowDisconnected: false, at: 75), .no)
        XCTAssertEqual(cancels, PendingCancels(limit: 2.5))
        // The bound the driver uses unless it is given another.
        var standard = PendingCancels()
        XCTAssertEqual(standard.limit, PendingCancels.defaultLimit)
        XCTAssertEqual(PendingCancels.defaultLimit, 10)
        standard.cancelled("ring", linkExisted: true, at: 0)
        XCTAssertEqual(standard.mustWait(for: "ring", nowDisconnected: false, at: 9.9), .until(10))
        XCTAssertEqual(standard.mustWait(for: "ring", nowDisconnected: false, at: 10), .no)
    }

    func testPendingCancelsAreKeptPerPeripheralAndCannotHoldAnAttemptForEver() {
        var cancels = PendingCancels()
        // Nothing cancelled: a disconnect is a real one, and nothing waits.
        XCTAssertFalse(cancels.disconnectArrived("ring", at: 1))
        XCTAssertEqual(cancels.mustWait(for: "ring", nowDisconnected: false, at: 1), .no)
        // Cancelling what the system already has as disconnected brings no callback: nothing to wait for.
        cancels.cancelled("ring", linkExisted: false, at: 1)
        XCTAssertEqual(cancels.mustWait(for: "ring", nowDisconnected: false, at: 1), .no)
        XCTAssertFalse(cancels.disconnectArrived("ring", at: 1))
        // Another ring is not held up by this one's cancel.
        cancels.cancelled("ring", linkExisted: true, at: 2)
        XCTAssertEqual(cancels.mustWait(for: "other", nowDisconnected: false, at: 2), .no)
        XCTAssertFalse(cancels.disconnectArrived("other", at: 2))
        // Once the system has the ring as disconnected the attempt goes on before the limit; the record stays
        // until then (LIVE-5), so a disconnect after the limit is taken as real.
        XCTAssertEqual(cancels.mustWait(for: "ring", nowDisconnected: true, at: 3), .no)
        XCTAssertFalse(cancels.disconnectArrived("ring", at: 12), "after the limit: a real one")
        // Bluetooth switched off: no callbacks are owed.
        cancels.cancelled("ring", linkExisted: true, at: 4)
        cancels.cancelled("other", linkExisted: true, at: 4)
        cancels.forgetAll()
        XCTAssertEqual(cancels.mustWait(for: "ring", nowDisconnected: false, at: 4), .no)
        XCTAssertFalse(cancels.disconnectArrived("other", at: 4))
    }

    func testConnectFailures() async throws {
        for error in [BLEError.bluetoothUnavailable, .unknownPeripheral, .connectFailed, .profileMismatch,
                      .subscribeFailed(att: nil)] {
            let driver = FakeDriver()
            let transport = BLECentral(driver: driver).transport(peripheralId: Self.ringId)
            let task = Task { try await transport.connect() }
            await waitUntil("start") { driver.starts.count == 1 }
            driver.emit(.failed(error))
            let outcome = await result(of: task)
            XCTAssertEqual(outcome.failure as? BLEError, error)
            // RingCore's wizard shows its Bluetooth-off text for this one only (ios-app-flow-3).
            XCTAssertEqual((outcome.failure as? BluetoothStateError)?.bluetoothUnavailable, error == .bluetoothUnavailable)
            XCTAssertFalse(transport.lastAttErrorWasInsufficientSecurity)
            // The stream of the failed attempt is over, and the transport can try again.
            let items = try await awaitedValue(of: collect(transport.notifications()))
            XCTAssertEqual(items, [])
            try await connected(transport, driver)
        }
    }

    func testLinkLossFailsWhoeverWaits() async throws {
        let driver = FakeDriver()
        let transport = BLECentral(driver: driver).transport(peripheralId: Self.ringId)
        // While connecting.
        let connecting = Task { try await transport.connect() }
        await waitUntil("start") { driver.starts.count == 1 }
        driver.emit(.disconnected)
        let connectResult = await result(of: connecting)
        XCTAssertEqual(connectResult.failure as? BLEError, .linkLost)
        // While a write waits for its response.
        try await connected(transport, driver)
        let write = Task { try await transport.write([0x28, 0x01, 0x00]) }
        await waitUntil("write") { driver.writes.count == 1 }
        driver.emit(.disconnected)
        let writeResult = await result(of: write)
        XCTAssertEqual(writeResult.failure as? BLEError, .linkLost)
        // A late answer to that write is harmless.
        driver.emit(.wrote(nil))
        await assertThrows(BLEError.notConnected) { try await transport.write([1]) }
    }

    func testDisconnectIsSafeAtAnyTime() async throws {
        let driver = FakeDriver()
        let transport = BLECentral(driver: driver).transport(peripheralId: Self.ringId)
        await transport.disconnect()
        await transport.disconnect()
        XCTAssertEqual(driver.cancels, 0, "never connected: nothing to let go of")
        // During a connect: the connect fails and the driver is told to stop.
        let connecting = Task { try await transport.connect() }
        await waitUntil("start") { driver.starts.count == 1 }
        await transport.disconnect()
        let outcome = await result(of: connecting)
        XCTAssertEqual(outcome.failure as? BLEError, .linkLost)
        XCTAssertEqual(driver.cancels, 1)
        // A late "ready" of the abandoned attempt does not connect anything.
        driver.emit(.ready(peripheralId: Self.ringId))
        await assertThrows(BLEError.notConnected) { try await transport.write([1]) }
        // With a write waiting.
        try await connected(transport, driver)
        let write = Task { try await transport.write([1]) }
        await waitUntil("write") { driver.writes.count == 1 }
        await transport.disconnect()
        let writeResult = await result(of: write)
        XCTAssertEqual(writeResult.failure as? BLEError, .linkLost)
        await transport.disconnect()
        XCTAssertEqual(driver.cancels, 2)
    }

    func testOneConnectionAtATime() async throws {
        let driver = FakeDriver()
        let transport = BLECentral(driver: driver).transport(peripheralId: Self.ringId)
        let connecting = Task { try await transport.connect() }
        await waitUntil("start") { driver.starts.count == 1 }
        await assertThrows(BLEError.busy) { try await transport.connect() }
        driver.emit(.ready(peripheralId: Self.ringId))
        try await awaitedValue(of: connecting)
        await assertThrows(BLEError.busy) { try await transport.connect() }
        XCTAssertEqual(driver.starts.count, 1)
        // The refused calls did not disturb the connection.
        let write = Task { try await transport.write([1]) }
        await waitUntil("write") { driver.writes.count == 1 }
        driver.emit(.wrote(nil))
        try await awaitedValue(of: write)
    }

    func testCancellingTheTaskAbandonsTheConnect() async throws {
        let driver = FakeDriver()
        let transport = BLECentral(driver: driver).transport(peripheralId: Self.ringId)
        let connecting = Task { try await transport.connect() }
        await waitUntil("start") { driver.starts.count == 1 }
        connecting.cancel()
        let outcome = await result(of: connecting)
        XCTAssertTrue(outcome.failure is CancellationError, "\(String(describing: outcome.failure))")
        XCTAssertEqual(driver.cancels, 1)
        // Cancelled before it began: the driver is never started.
        let early = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await transport.connect()
        }
        let earlyResult = await result(of: early)
        XCTAssertTrue(earlyResult.failure is CancellationError, "\(String(describing: earlyResult.failure))")
        XCTAssertEqual(driver.starts.count, 1)
        try await connected(transport, driver)
    }

    func testTheLogSaysNothingAboutBytes() async throws {
        let driver = FakeDriver()
        let sink = RecordingSink()
        let transport = BLECentral(driver: driver).transport(peripheralId: Self.ringId, log: SystemLog(sink: sink))
        try await connected(transport, driver)
        driver.emit(.value(hex("2f112da38a8772d3acb6db5c2b516dd56987c8")))
        let write = Task { try await transport.write(hex("24104431967d8bacc2659743142b68391d9a")) }
        await waitUntil("write") { driver.writes.count == 1 }
        driver.emit(.wrote(.writeFailed(att: 0x0f)))
        _ = await result(of: write)
        await transport.disconnect()
        XCTAssertEqual(sink.lines.map(\.category), ["ble", "ble", "ble"])
        XCTAssertEqual(sink.lines.map(\.message), ["ready", "att error 15", "link ended"])
    }

    /// LIVE-5 review F2 (ii): a late answer to an earlier cancel that comes while a new connect holds the peripheral
    /// is one line in fixed words, so the phone's sync log shows whether it happens; it ends nothing, and the connect
    /// goes on. One reported for an attempt that is over is not logged.
    func testALateCancelAnswerIsLoggedAndEndsNothing() async throws {
        let driver = FakeDriver()
        let sink = RecordingSink()
        let transport = BLECentral(driver: driver).transport(peripheralId: Self.ringId, log: SystemLog(sink: sink))
        let done = Flag()
        let task = Task {
            try await transport.connect()
            done.set()
        }
        await waitUntil("start") { driver.starts.count == 1 }
        driver.emit(.lateCancelAnswer)
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(done.isSet, "it ended nothing")
        driver.emit(.ready(peripheralId: Self.ringId))
        try await awaitedValue(of: task)
        transport.handle(attempt: driver.lastAttempt + 7, event: .lateCancelAnswer)
        XCTAssertEqual(sink.lines.map(\.message), ["a late answer to an earlier cancel: not this connect's end", "ready"])
        await transport.disconnect()
    }

    /// Delta review N1: only "disconnected" can be the answer to the driver's own cancel. "Failed to connect" always
    /// fails the attempt holding the peripheral again: absorbing a real one would leave a connect armed for now pending
    /// with nothing to end it, and drains and live would stall. The driver is iOS only, so its callbacks are read here.
    func testALateDisconnectIsTheCancelsAndAFailedConnectIsNot() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/BLETransport.swift")
        guard let read = try? String(contentsOf: file, encoding: .utf8) else { throw XCTSkip("BLETransport.swift is not readable here") }
        let text = read.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        XCTAssertTrue(text.contains("didFailToConnect failed: CBPeripheral, error: Error?) { guard failed === peripheral else { return } fail(.connectFailed) }"),
                      "a failed connect fails the attempt")
        XCTAssertEqual(text.components(separatedBy: "if ownCancelAnswered(").count - 1, 1, "one callback asks")
        XCTAssertTrue(text.contains("error: Error?) { if ownCancelAnswered(gone) { return } guard gone === peripheral else { return }"))
        XCTAssertTrue(text.contains("guard pendingCancels.disconnectArrived(p.identifier.uuidString, at: Self.now()) else { return false } if active, p === peripheral { emit(.lateCancelAnswer) }"))
        // Bounded as before: an answer after the limit is a real one.
        var cancels = PendingCancels(limit: 10)
        cancels.cancelled("ring", linkExisted: true, at: 100)
        XCTAssertFalse(cancels.disconnectArrived("ring", at: 110), "at the limit: the new attempt's own failure")
    }
}

final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add() { lock.withLock { count += 1 } }
}

extension Result {
    var failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}

/// `body` must throw `expected`, within the tests' patience.
func assertThrows(_ expected: BLEError, file: StaticString = #filePath, line: UInt = #line,
                  _ body: @escaping @Sendable () async throws -> Void) async {
    switch await result(of: Task { try await body() }, "a call that throws \(expected)", file: file, line: line) {
    case .success:
        XCTFail("expected \(expected)", file: file, line: line)
    case .failure(let error):
        // A call that never returned has already failed the test.
        if !(error is TimedOut) { XCTAssertEqual(error as? BLEError, expected, file: file, line: line) }
    }
}

/// A Bluetooth driver that does nothing by itself: the test plays the ring. With `answersStart` it
/// answers every start by itself, later and on another thread, with `.ready` for the ring it was asked for.
final class FakeDriver: BLEDriver, @unchecked Sendable {
    private let lock = NSLock()
    private let answersStart: Bool
    private let failsStart: BLEError?
    private var handler: (@Sendable (UInt64, BLEEvent) -> Void)?
    private var _starts: [(attempt: UInt64, peripheralId: String?, afterMs: UInt64)] = []
    private var _writes: [(attempt: UInt64, bytes: [UInt8])] = []
    private var _cancels = 0
    private var _prepares = 0

    /// `failsStart`: every attempt fails with it at once, its delay not waited for.
    init(answersStart: Bool = false, failsStart: BLEError? = nil) {
        self.answersStart = answersStart
        self.failsStart = failsStart
    }

    var starts: [(attempt: UInt64, peripheralId: String?, afterMs: UInt64)] { lock.withLock { _starts } }
    var writes: [(attempt: UInt64, bytes: [UInt8])] { lock.withLock { _writes } }
    var cancels: Int { lock.withLock { _cancels } }
    var prepares: Int { lock.withLock { _prepares } }
    var lastAttempt: UInt64 { lock.withLock { _starts.last?.attempt ?? 0 } }

    func setHandler(_ handler: @escaping @Sendable (UInt64, BLEEvent) -> Void) {
        lock.withLock { self.handler = handler }
    }

    func start(attempt: UInt64, peripheralId: String?, afterMs: UInt64) {
        let handler: (@Sendable (UInt64, BLEEvent) -> Void)? = lock.withLock {
            _starts.append((attempt, peripheralId, afterMs))
            return failsStart != nil || (answersStart && afterMs == 0) ? self.handler : nil
        }
        // Never from inside this method: the central calls it under its lock.
        if let handler {
            let ring = peripheralId ?? BLETransportTests.ringId
            let answer = failsStart.map { BLEEvent.failed($0) } ?? .ready(peripheralId: ring)
            DispatchQueue.global().async { handler(attempt, answer) }
        }
    }

    func write(attempt: UInt64, bytes: [UInt8]) { lock.withLock { _writes.append((attempt, bytes)) } }
    func cancel() { lock.withLock { _cancels += 1 } }
    func prepare() { lock.withLock { _prepares += 1 } }

    /// Delivers an event as the real driver would, for the given attempt (default: the latest started).
    func emit(_ event: BLEEvent, attempt: UInt64? = nil) {
        let (handler, number) = lock.withLock { (self.handler, attempt ?? _starts.last?.attempt ?? 0) }
        handler?(number, event)
    }
}
