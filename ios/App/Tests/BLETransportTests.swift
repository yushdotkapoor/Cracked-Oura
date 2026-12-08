// BLETransport's rules with a scripted driver (amendment 3 C3-G4, the notification stream rule;
// amendment 14 G-4, one transport per ring). CoreBluetooth itself is not involved.

import Foundation
import RingCore
import XCTest
@testable import OuraRing

final class BLETransportTests: XCTestCase {
    static let ringId = "0f1e2d3c-4b5a-4978-8695-a4b3c2d1e0f1"

    /// Starts `connect()` and plays the driver's answer once the transport has asked for the connection.
    private func connected(_ transport: BLETransport, _ driver: FakeDriver, as id: String = ringId) async throws {
        let before = driver.starts.count
        let task = Task { try await transport.connect() }
        await waitUntil("the driver to be started") { driver.starts.count == before + 1 }
        driver.emit(.ready(peripheralId: id))
        try await task.value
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
        let transport = BLETransport(driver: driver, peripheralId: Self.ringId)
        XCTAssertEqual(transport.peripheralId, Self.ringId)
        try await connected(transport, driver)
        XCTAssertEqual(driver.starts.count, 1)
        XCTAssertEqual(driver.starts[0].peripheralId, Self.ringId, "one transport per ring: it asks for its own ring")
        XCTAssertFalse(transport.lastAttErrorWasInsufficientSecurity)
    }

    func testConnectByScanLearnsThePeripheral() async throws {
        let driver = FakeDriver()
        let transport = BLETransport(driver: driver, peripheralId: nil)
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
        let transport = BLETransport(driver: driver, peripheralId: Self.ringId)
        let done = Flag()
        let task = Task {
            try await transport.connect()
            done.set()
        }
        await waitUntil("start") { driver.starts.count == 1 }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(done.isSet)
        driver.emit(.ready(peripheralId: Self.ringId))
        try await task.value
        XCTAssertTrue(done.isSet)
    }

    func testNothingIsDroppedWhileNobodyReads() async throws {
        let driver = FakeDriver()
        let transport = BLETransport(driver: driver, peripheralId: Self.ringId)
        try await connected(transport, driver)
        // 5,000 notifications arrive before the consumer even asks for the stream.
        let sent = (0 ..< 5000).map { [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8), 0x2f] }
        for bytes in sent { driver.emit(.value(bytes)) }
        let reader = collect(transport.notifications())
        driver.emit(.disconnected)
        let received = await reader.value
        XCTAssertEqual(received.count, 5000)
        XCTAssertEqual(received, sent, "all of them, in order, byte for byte")
    }

    func testNotificationThatArrivesDuringConnectIsKept() async throws {
        let driver = FakeDriver()
        let transport = BLETransport(driver: driver, peripheralId: Self.ringId)
        let task = Task { try await transport.connect() }
        await waitUntil("start") { driver.starts.count == 1 }
        driver.emit(.value([1]))   // subscribed to one characteristic, another still pending
        driver.emit(.ready(peripheralId: Self.ringId))
        try await task.value
        driver.emit(.value([2]))
        let reader = collect(transport.notifications())
        await transport.disconnect()
        let received = await reader.value
        XCTAssertEqual(received, [[1], [2]])
    }

    func testStreamFinishesOnlyOnLinkLossOrDisconnect() async throws {
        let driver = FakeDriver()
        let transport = BLETransport(driver: driver, peripheralId: Self.ringId)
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
        let count = await reader.value
        XCTAssertEqual(count, 2)
        XCTAssertEqual(driver.cancels, 1, "a deliberate disconnect lets go of the link")
    }

    func testOneStreamPerConnection() async throws {
        let driver = FakeDriver()
        let transport = BLETransport(driver: driver, peripheralId: Self.ringId)
        // Before any connection: a stream that is already over.
        let none = await collect(transport.notifications()).value
        XCTAssertEqual(none, [])

        try await connected(transport, driver)
        let first = collect(transport.notifications())
        driver.emit(.value([1]))
        driver.emit(.disconnected)
        let firstItems = await first.value
        XCTAssertEqual(firstItems, [[1]])
        // After the link is lost the old stream stays finished.
        let after = await collect(transport.notifications()).value
        XCTAssertEqual(after, [])

        try await connected(transport, driver)
        let second = collect(transport.notifications())
        driver.emit(.value([2]))
        await transport.disconnect()
        let secondItems = await second.value
        XCTAssertEqual(secondItems, [[2]], "the new connection has its own stream, with nothing of the old one")
    }

    func testEventsOfAnOldConnectionAreIgnored() async throws {
        let driver = FakeDriver()
        let transport = BLETransport(driver: driver, peripheralId: Self.ringId)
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
        driver.emit(.wrote(.writeFailed(att: nil)), attempt: old)
        driver.emit(.wrote(nil))
        try await write.value
        XCTAssertFalse(transport.lastAttErrorWasInsufficientSecurity)
        await transport.disconnect()
        let received = await reader.value
        XCTAssertEqual(received, [[1]])
    }

    func testWriteWaitsForTheResponse() async throws {
        let driver = FakeDriver()
        let transport = BLETransport(driver: driver, peripheralId: Self.ringId)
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
        try await task.value
        // The next write goes out in turn.
        let next = Task { try await transport.write([0x0c, 0x00]) }
        await waitUntil("second write") { driver.writes.count == 2 }
        driver.emit(.wrote(nil))
        try await next.value
        XCTAssertEqual(driver.writes.map(\.bytes), [[0x2f, 0x01, 0x2b], [0x0c, 0x00]])
    }

    func testWriteWithoutAConnectionSendsNothing() async {
        let driver = FakeDriver()
        let transport = BLETransport(driver: driver, peripheralId: Self.ringId)
        await assertThrows(BLEError.notConnected) { try await transport.write([0x0c, 0x00]) }
        // Also while still connecting.
        let connecting = Task { try await transport.connect() }
        await waitUntil("start") { driver.starts.count == 1 }
        await assertThrows(BLEError.notConnected) { try await transport.write([0x0c, 0x00]) }
        await transport.disconnect()
        _ = await connecting.result
        // And after the link is gone.
        await assertThrows(BLEError.notConnected) { try await transport.write([0x0c, 0x00]) }
        XCTAssertTrue(driver.writes.isEmpty)
    }

    func testASecondWriteWhileOneWaitsIsRefused() async throws {
        let driver = FakeDriver()
        let transport = BLETransport(driver: driver, peripheralId: Self.ringId)
        try await connected(transport, driver)
        let first = Task { try await transport.write([1]) }
        await waitUntil("write") { driver.writes.count == 1 }
        await assertThrows(BLEError.busy) { try await transport.write([2]) }
        XCTAssertEqual(driver.writes.count, 1)
        driver.emit(.wrote(nil))
        try await first.value
    }

    func testWriteErrorsAndTheSecurityFlag() async throws {
        let driver = FakeDriver()
        let transport = BLETransport(driver: driver, peripheralId: Self.ringId)
        try await connected(transport, driver)

        func writeAnswered(_ answer: BLEError?) async -> Result<Void, Error> {
            let before = driver.writes.count
            let task = Task { try await transport.write([0x08, 0x03, 0x00, 0x00, 0x00]) }
            await waitUntil("write") { driver.writes.count == before + 1 }
            driver.emit(.wrote(answer))
            return await task.result
        }

        for code in [0x05, 0x0f] {
            let result = await writeAnswered(.writeFailed(att: code))
            XCTAssertEqual(result.failure as? BLEError, .writeFailed(att: code))
            XCTAssertTrue(transport.lastAttErrorWasInsufficientSecurity, "ATT \(code)")
            // A success afterwards does not erase what the last error was.
            let ok = await writeAnswered(nil)
            XCTAssertNil(ok.failure)
            XCTAssertTrue(transport.lastAttErrorWasInsufficientSecurity)
            // Another kind of ATT error does.
            let other = await writeAnswered(.writeFailed(att: 0x03))
            XCTAssertEqual(other.failure as? BLEError, .writeFailed(att: 0x03))
            XCTAssertFalse(transport.lastAttErrorWasInsufficientSecurity)
        }
        // An error that is not an ATT error says nothing about security either way.
        _ = await writeAnswered(.writeFailed(att: 0x0f))
        let plain = await writeAnswered(.writeFailed(att: nil))
        XCTAssertEqual(plain.failure as? BLEError, .writeFailed(att: nil))
        XCTAssertTrue(transport.lastAttErrorWasInsufficientSecurity)
    }

    func testSubscriptionRefusedForSecurityIsRememberedAcrossTheReconnect() async throws {
        let driver = FakeDriver()
        let transport = BLETransport(driver: driver, peripheralId: nil)
        let first = Task { try await transport.connect() }
        await waitUntil("start") { driver.starts.count == 1 }
        driver.emit(.failed(.subscribeFailed(att: 0x0f)))
        let result = await first.result
        XCTAssertEqual(result.failure as? BLEError, .subscribeFailed(att: 0x0f))
        XCTAssertTrue(transport.lastAttErrorWasInsufficientSecurity)
        XCTAssertEqual(driver.cancels, 1)
        // The owner approves the pairing prompt; the next attempt works, and the record is still there.
        try await connected(transport, driver)
        XCTAssertTrue(transport.lastAttErrorWasInsufficientSecurity)
        // An ATT error on a notification counts as well.
        driver.emit(.attError(code: 0x0e))
        XCTAssertFalse(transport.lastAttErrorWasInsufficientSecurity)
        driver.emit(.attError(code: 0x05))
        XCTAssertTrue(transport.lastAttErrorWasInsufficientSecurity)
    }

    func testConnectFailures() async throws {
        for error in [BLEError.bluetoothUnavailable, .unknownPeripheral, .connectFailed, .profileMismatch,
                      .subscribeFailed(att: nil)] {
            let driver = FakeDriver()
            let transport = BLETransport(driver: driver, peripheralId: Self.ringId)
            let task = Task { try await transport.connect() }
            await waitUntil("start") { driver.starts.count == 1 }
            driver.emit(.failed(error))
            let result = await task.result
            XCTAssertEqual(result.failure as? BLEError, error)
            XCTAssertFalse(transport.lastAttErrorWasInsufficientSecurity)
            // The stream of the failed attempt is over, and the transport can try again.
            let items = await collect(transport.notifications()).value
            XCTAssertEqual(items, [])
            try await connected(transport, driver)
        }
    }

    func testLinkLossFailsWhoeverWaits() async throws {
        let driver = FakeDriver()
        let transport = BLETransport(driver: driver, peripheralId: Self.ringId)
        // While connecting.
        let connecting = Task { try await transport.connect() }
        await waitUntil("start") { driver.starts.count == 1 }
        driver.emit(.disconnected)
        let connectResult = await connecting.result
        XCTAssertEqual(connectResult.failure as? BLEError, .linkLost)
        // While a write waits for its response.
        try await connected(transport, driver)
        let write = Task { try await transport.write([0x28, 0x01, 0x00]) }
        await waitUntil("write") { driver.writes.count == 1 }
        driver.emit(.disconnected)
        let writeResult = await write.result
        XCTAssertEqual(writeResult.failure as? BLEError, .linkLost)
        // A late answer to that write is harmless.
        driver.emit(.wrote(nil))
        await assertThrows(BLEError.notConnected) { try await transport.write([1]) }
    }

    func testDisconnectIsSafeAtAnyTime() async throws {
        let driver = FakeDriver()
        let transport = BLETransport(driver: driver, peripheralId: Self.ringId)
        await transport.disconnect()
        await transport.disconnect()
        XCTAssertEqual(driver.cancels, 0, "never connected: nothing to let go of")
        // During a connect: the connect fails and the driver is told to stop.
        let connecting = Task { try await transport.connect() }
        await waitUntil("start") { driver.starts.count == 1 }
        await transport.disconnect()
        let result = await connecting.result
        XCTAssertEqual(result.failure as? BLEError, .linkLost)
        XCTAssertEqual(driver.cancels, 1)
        // A late "ready" of the abandoned attempt does not connect anything.
        driver.emit(.ready(peripheralId: Self.ringId))
        await assertThrows(BLEError.notConnected) { try await transport.write([1]) }
        // With a write waiting.
        try await connected(transport, driver)
        let write = Task { try await transport.write([1]) }
        await waitUntil("write") { driver.writes.count == 1 }
        await transport.disconnect()
        let writeResult = await write.result
        XCTAssertEqual(writeResult.failure as? BLEError, .linkLost)
        await transport.disconnect()
        XCTAssertEqual(driver.cancels, 2)
    }

    func testOneConnectionAtATime() async throws {
        let driver = FakeDriver()
        let transport = BLETransport(driver: driver, peripheralId: Self.ringId)
        let connecting = Task { try await transport.connect() }
        await waitUntil("start") { driver.starts.count == 1 }
        await assertThrows(BLEError.busy) { try await transport.connect() }
        driver.emit(.ready(peripheralId: Self.ringId))
        try await connecting.value
        await assertThrows(BLEError.busy) { try await transport.connect() }
        XCTAssertEqual(driver.starts.count, 1)
        // The refused calls did not disturb the connection.
        let write = Task { try await transport.write([1]) }
        await waitUntil("write") { driver.writes.count == 1 }
        driver.emit(.wrote(nil))
        try await write.value
    }

    func testCancellingTheTaskAbandonsTheConnect() async throws {
        let driver = FakeDriver()
        let transport = BLETransport(driver: driver, peripheralId: Self.ringId)
        let connecting = Task { try await transport.connect() }
        await waitUntil("start") { driver.starts.count == 1 }
        connecting.cancel()
        let result = await connecting.result
        XCTAssertTrue(result.failure is CancellationError, "\(String(describing: result.failure))")
        XCTAssertEqual(driver.cancels, 1)
        // Cancelled before it began: the driver is never started.
        let early = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await transport.connect()
        }
        let earlyResult = await early.result
        XCTAssertTrue(earlyResult.failure is CancellationError, "\(String(describing: earlyResult.failure))")
        XCTAssertEqual(driver.starts.count, 1)
        try await connected(transport, driver)
    }

    func testTheLogSaysNothingAboutBytes() async throws {
        let driver = FakeDriver()
        let sink = RecordingSink()
        let transport = BLETransport(driver: driver, peripheralId: Self.ringId, log: SystemLog(sink: sink))
        try await connected(transport, driver)
        driver.emit(.value(hex("2f112da38a8772d3acb6db5c2b516dd56987c8")))
        let write = Task { try await transport.write(hex("24104431967d8bacc2659743142b68391d9a")) }
        await waitUntil("write") { driver.writes.count == 1 }
        driver.emit(.wrote(.writeFailed(att: 0x0f)))
        _ = await write.result
        await transport.disconnect()
        XCTAssertEqual(sink.lines.map(\.category), ["ble", "ble", "ble"])
        XCTAssertEqual(sink.lines.map(\.message), ["ready", "att error 15", "link ended"])
    }
}

final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

extension Result {
    var failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}

func assertThrows(_ expected: BLEError, file: StaticString = #filePath, line: UInt = #line,
                  _ body: () async throws -> Void) async {
    do {
        try await body()
        XCTFail("expected \(expected)", file: file, line: line)
    } catch {
        XCTAssertEqual(error as? BLEError, expected, file: file, line: line)
    }
}

/// A Bluetooth driver that does nothing by itself: the test plays the ring.
final class FakeDriver: BLEDriver, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (UInt64, BLEEvent) -> Void)?
    private var _starts: [(attempt: UInt64, peripheralId: String?)] = []
    private var _writes: [(attempt: UInt64, bytes: [UInt8])] = []
    private var _cancels = 0

    var starts: [(attempt: UInt64, peripheralId: String?)] { lock.withLock { _starts } }
    var writes: [(attempt: UInt64, bytes: [UInt8])] { lock.withLock { _writes } }
    var cancels: Int { lock.withLock { _cancels } }
    var lastAttempt: UInt64 { lock.withLock { _starts.last?.attempt ?? 0 } }

    func setHandler(_ handler: @escaping @Sendable (UInt64, BLEEvent) -> Void) {
        lock.withLock { self.handler = handler }
    }

    func start(attempt: UInt64, peripheralId: String?) { lock.withLock { _starts.append((attempt, peripheralId)) } }
    func write(attempt: UInt64, bytes: [UInt8]) { lock.withLock { _writes.append((attempt, bytes)) } }
    func cancel() { lock.withLock { _cancels += 1 } }

    /// Delivers an event as the real driver would, for the given attempt (default: the latest started).
    func emit(_ event: BLEEvent, attempt: UInt64? = nil) {
        let (handler, number) = lock.withLock { (self.handler, attempt ?? _starts.last?.attempt ?? 0) }
        handler?(number, event)
    }
}
