// BLETransport: RingCore's `RingTransport` over Bluetooth (design v3 G5 "Parts"; amendment 3 C3-G4, the
// notification stream rule; amendment 14 G-4, one transport per ring).
//
// Two layers, so that everything except the CoreBluetooth calls themselves is built and tested without
// a phone:
//
//   BLETransport          the transport's rules: one connection at a time, one notification stream per
//                         connection with unbounded buffering, one write at a time, what a lost link does
//                         to whoever is waiting, which ATT errors count as "insufficient security".
//                         No CoreBluetooth. Driven by events from a `BLEDriver`.
//   CoreBluetoothDriver   the thin real driver (only where CoreBluetooth exists): scan or retrieve,
//                         connect, discover, subscribe, write with response, and turn each delegate
//                         callback into one event. Callbacks hand bytes over and return (G5).

import Foundation
import RingCore

#if canImport(CoreBluetooth)
@preconcurrency import CoreBluetooth
#endif

/// The ring's GATT profile (design v3 G5).
public enum RingGATT {
    public static let service = "98ed0001-a541-11e4-b6a0-0002a5d5c51b"
    /// Written with response.
    public static let writeCharacteristic = "98ed0002-a541-11e4-b6a0-0002a5d5c51b"
    /// The state-restoration identifier of the app's central manager (G5 "Project settings").
    public static let restoreIdentifier = "org.crackedoura.ring.central"

    /// CBCharacteristicProperties: notify 0x10, indicate 0x20. Every characteristic of the service with
    /// either is subscribed to.
    public static func isSubscribable(properties: UInt) -> Bool {
        properties & 0x30 != 0
    }

    /// ATT "insufficient authentication" (0x05) and "insufficient encryption" (0x0f): what CoreBluetooth
    /// reports until the pairing prompt is approved (design v3 G1, the bond proof).
    public static func isInsufficientSecurity(attCode: Int) -> Bool {
        attCode == 0x05 || attCode == 0x0f
    }
}

public enum BLEError: Error, Equatable {
    /// `connect()` while this transport is connecting or connected, or `write` while another write waits.
    case busy
    /// `write` with no connection.
    case notConnected
    /// The link dropped, or `disconnect()` was called, while a connect or a write was waiting.
    case linkLost
    /// Bluetooth is off, not permitted or not supported.
    case bluetoothUnavailable
    /// The stored peripheral identifier is not a UUID or the system no longer knows it.
    case unknownPeripheral
    /// The connection attempt failed.
    case connectFailed
    /// The service, the write characteristic or a notifying characteristic is missing.
    case profileMismatch
    /// Subscribing failed; `att` is the ATT code if there was one.
    case subscribeFailed(att: Int?)
    /// The ring refused the write; `att` is the ATT code if there was one.
    case writeFailed(att: Int?)
}

/// What a driver reports. Every event carries the number of the attempt it belongs to, so that a late
/// event of an old connection cannot disturb a new one.
public enum BLEEvent: Equatable, Sendable {
    /// Connected, discovered and subscribed to every notifying characteristic.
    case ready(peripheralId: String)
    /// The attempt failed before it was ready.
    case failed(BLEError)
    /// An ATT error on a subscription or a notification (a write's error comes with `wrote`).
    case attError(code: Int)
    /// One notification or indication, whole.
    case value([UInt8])
    /// The write with response was answered: nil for success, else the error.
    case wrote(BLEError?)
    /// The link is gone.
    case disconnected
}

/// The Bluetooth calls, without any policy. `events` is set once, before any other call.
public protocol BLEDriver: AnyObject, Sendable {
    func setHandler(_ handler: @escaping @Sendable (_ attempt: UInt64, _ event: BLEEvent) -> Void)
    /// Starts attempt `attempt`: with an identifier, connect to that known peripheral; without, scan for
    /// the ring's service and connect to the first peripheral found. Then discover and subscribe. Ends in
    /// `.ready` or `.failed`; until then it stays pending, as a CoreBluetooth connect does.
    func start(attempt: UInt64, peripheralId: String?)
    /// Writes with response to the write characteristic. Ends in `.wrote`.
    func write(attempt: UInt64, bytes: [UInt8])
    /// Stops scanning and drops the connection or the pending connect. Safe at any time.
    func cancel()
}

public final class BLETransport: RingTransport, @unchecked Sendable {
    private enum Phase {
        case idle
        case connecting(CheckedContinuation<Void, Error>?)
        case ready
    }

    private let driver: BLEDriver
    private let log: Log?
    private let lock = NSLock()
    // All below is guarded by `lock`.
    private var phase: Phase = .idle
    private var attempt: UInt64 = 0
    private var knownPeripheralId: String?
    private var stream: AsyncStream<[UInt8]>?
    private var continuation: AsyncStream<[UInt8]>.Continuation?
    private var pendingWrite: CheckedContinuation<Void, Error>?
    private var insufficientSecurity = false
    /// Why an attempt ended before `connect()` had started waiting for it.
    private var earlyFailure: Error?

    /// One transport for one ring (amendment 14 G-4). `peripheralId` is the ring's stored `peripheral_id`;
    /// nil only in the wizard before the ring has been seen, when `connect()` scans for the ring's service.
    public init(driver: BLEDriver, peripheralId: String?, log: Log? = nil) {
        self.driver = driver
        self.knownPeripheralId = peripheralId
        self.log = log
        driver.setHandler { [weak self] attempt, event in self?.handle(attempt: attempt, event: event) }
    }

    #if canImport(CoreBluetooth)
    /// The transport over CoreBluetooth.
    public convenience init(peripheralId: String?, log: Log? = nil) {
        self.init(driver: CoreBluetoothDriver(), peripheralId: peripheralId, log: log)
    }
    #endif

    /// The identifier of the peripheral this transport is for: the one given at creation, or the one found
    /// by the scan once `connect()` has returned. The wizard stores it as `peripheral_id`.
    public var peripheralId: String? { lock.withLock { knownPeripheralId } }

    /// True when the most recent ATT error of this transport was "insufficient authentication" or
    /// "insufficient encryption". It keeps its value across connections, so that a pairing prompt seen on
    /// one attempt is still on record when the next attempt succeeds.
    public var lastAttErrorWasInsufficientSecurity: Bool { lock.withLock { insufficientSecurity } }

    public func connect() async throws {
        let started: (attempt: UInt64, peripheralId: String?) = try lock.withLock {
            guard case .idle = phase else { throw BLEError.busy }
            attempt += 1
            phase = .connecting(nil)
            earlyFailure = nil
            // The stream exists before anything can arrive, so the first notification after the
            // subscription is buffered even if nobody has asked for the stream yet.
            let (stream, continuation) = AsyncStream<[UInt8]>.makeStream(bufferingPolicy: .unbounded)
            self.stream = stream
            self.continuation = continuation
            return (attempt, knownPeripheralId)
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, Error>) in
                // The attempt may already be over: the task was cancelled, or `disconnect()` was called,
                // before this line. The driver has not been started yet, so nothing else can have happened.
                let early: Result<Void, Error>? = lock.withLock {
                    guard attempt == started.attempt, case .connecting = phase else {
                        defer { earlyFailure = nil }
                        return .failure(earlyFailure ?? BLEError.linkLost)
                    }
                    phase = .connecting(waiter)
                    return nil
                }
                if let early {
                    waiter.resume(with: early)
                } else {
                    driver.start(attempt: started.attempt, peripheralId: started.peripheralId)
                }
            }
        } onCancel: {
            self.end(attempt: started.attempt, error: CancellationError())
        }
        log?.note("ble", "ready")
    }

    public func disconnect() async {
        end(attempt: nil, error: BLEError.linkLost)
    }

    public func write(_ bytes: [UInt8]) async throws {
        try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, Error>) in
            let decision: Result<UInt64, BLEError> = lock.withLock {
                guard case .ready = phase else { return .failure(.notConnected) }
                guard pendingWrite == nil else { return .failure(.busy) }
                pendingWrite = waiter
                return .success(attempt)
            }
            switch decision {
            case .failure(let refusal): waiter.resume(throwing: refusal)
            case .success(let current): driver.write(attempt: current, bytes: bytes)
            }
        }
    }

    /// The stream of the current connection (the one `connect()` made). Without a connection it is a
    /// stream that has already finished.
    public func notifications() -> AsyncStream<[UInt8]> {
        if let stream = lock.withLock({ stream }) { return stream }
        return AsyncStream { $0.finish() }
    }

    // MARK: Events

    private func handle(attempt eventAttempt: UInt64, event: BLEEvent) {
        switch event {
        case .ready(let peripheralId):
            let waiter: CheckedContinuation<Void, Error>? = lock.withLock {
                guard eventAttempt == attempt, case .connecting(let waiter) = phase else { return nil }
                phase = .ready
                knownPeripheralId = peripheralId
                return waiter
            }
            waiter?.resume()
        case .failed(let error):
            if case .subscribeFailed(let att?) = error { noteAtt(code: att, attempt: eventAttempt) }
            end(attempt: eventAttempt, error: error)
        case .attError(let code):
            noteAtt(code: code, attempt: eventAttempt)
        case .value(let bytes):
            lock.withLock {
                guard eventAttempt == attempt else { return }
                // Unbounded: never dropped, whatever the consumer is doing.
                _ = continuation?.yield(bytes)
            }
        case .wrote(let error):
            if case .writeFailed(let att?) = error { noteAtt(code: att, attempt: eventAttempt) }
            let waiter: CheckedContinuation<Void, Error>? = lock.withLock {
                guard eventAttempt == attempt else { return nil }
                defer { pendingWrite = nil }
                return pendingWrite
            }
            if let error { waiter?.resume(throwing: error) } else { waiter?.resume() }
        case .disconnected:
            end(attempt: eventAttempt, error: BLEError.linkLost)
        }
    }

    private func noteAtt(code: Int, attempt eventAttempt: UInt64) {
        lock.withLock {
            guard eventAttempt == attempt else { return }
            insufficientSecurity = RingGATT.isInsufficientSecurity(attCode: code)
        }
        log?.note("ble", "att error \(code)")
    }

    /// Ends the current connection or attempt: finishes the stream, fails whoever waits, tells the driver
    /// to let go. With an attempt number it does nothing unless that attempt is still the current one.
    private func end(attempt only: UInt64?, error: Error) {
        let ended: (waiters: [CheckedContinuation<Void, Error>], stream: AsyncStream<[UInt8]>.Continuation?)? =
            lock.withLock {
                if let only, only != attempt { return nil }
                var waiters: [CheckedContinuation<Void, Error>] = []
                switch phase {
                case .idle: return nil
                case .connecting(let waiter):
                    if let waiter { waiters.append(waiter) } else { earlyFailure = error }
                case .ready: break
                }
                if let pendingWrite { waiters.append(pendingWrite) }
                pendingWrite = nil
                phase = .idle
                // A later event of this attempt must find nothing to act on.
                attempt += 1
                let finished = continuation
                continuation = nil
                return (waiters, finished)
            }
        guard let ended else { return }
        driver.cancel()
        ended.stream?.finish()
        for waiter in ended.waiters { waiter.resume(throwing: error) }
        log?.note("ble", "link ended")
    }
}

#if canImport(CoreBluetooth)
/// The real driver. Everything runs on one serial queue, which is also the central manager's queue.
/// This type compiles only with Apple's SDK and has never run anywhere else; it holds no policy.
public final class CoreBluetoothDriver: NSObject, BLEDriver, CBCentralManagerDelegate, CBPeripheralDelegate,
    @unchecked Sendable {
    private let queue = DispatchQueue(label: "org.crackedoura.ring.ble")
    private let serviceUUID = CBUUID(string: RingGATT.service)
    private let writeUUID = CBUUID(string: RingGATT.writeCharacteristic)
    private let restoreIdentifier: String?
    // All below is touched only on `queue`.
    private var central: CBCentralManager?
    private var handler: (@Sendable (UInt64, BLEEvent) -> Void)?
    private var attempt: UInt64 = 0
    private var active = false
    private var wantedId: String?
    private var peripheral: CBPeripheral?
    private var restored: [CBPeripheral] = []
    private var writeCharacteristic: CBCharacteristic?
    private var awaitingSubscription: Set<CBUUID> = []
    private var announcedReady = false

    /// `restoreIdentifier` nil turns state restoration off (unit tests on the Mac, the J test build).
    public init(restoreIdentifier: String? = RingGATT.restoreIdentifier) {
        self.restoreIdentifier = restoreIdentifier
        super.init()
    }

    public func setHandler(_ handler: @escaping @Sendable (UInt64, BLEEvent) -> Void) {
        queue.async { self.handler = handler }
    }

    public func start(attempt: UInt64, peripheralId: String?) {
        queue.async {
            self.reset()
            self.attempt = attempt
            self.wantedId = peripheralId
            self.active = true
            if self.central == nil {
                var options: [String: Any] = [:]
                if let identifier = self.restoreIdentifier {
                    options[CBCentralManagerOptionRestoreIdentifierKey] = identifier
                }
                // Creating the manager is what makes iOS ask for the Bluetooth permission.
                self.central = CBCentralManager(delegate: self, queue: self.queue, options: options)
            }
            self.proceed()
        }
    }

    public func write(attempt: UInt64, bytes: [UInt8]) {
        queue.async {
            guard attempt == self.attempt, let peripheral = self.peripheral,
                  let characteristic = self.writeCharacteristic else {
                self.handler?(attempt, .wrote(.notConnected))
                return
            }
            peripheral.writeValue(Data(bytes), for: characteristic, type: .withResponse)
        }
    }

    public func cancel() {
        queue.async { self.reset() }
    }

    private func emit(_ event: BLEEvent) {
        handler?(attempt, event)
    }

    private func fail(_ error: BLEError) {
        let attempt = self.attempt
        reset()
        handler?(attempt, .failed(error))
    }

    private func reset() {
        active = false
        announcedReady = false
        awaitingSubscription = []
        writeCharacteristic = nil
        if let central, central.state == .poweredOn {
            if central.isScanning { central.stopScan() }
            if let peripheral { central.cancelPeripheralConnection(peripheral) }
        }
        peripheral?.delegate = nil
        peripheral = nil
    }

    /// Called when an attempt starts and whenever the Bluetooth state changes.
    private func proceed() {
        guard active, peripheral == nil, let central else { return }
        switch central.state {
        case .poweredOn:
            break
        case .unknown, .resetting:
            return  // centralManagerDidUpdateState will call again
        default:
            fail(.bluetoothUnavailable)
            return
        }
        if let wantedId {
            guard let uuid = UUID(uuidString: wantedId) else {
                fail(.unknownPeripheral)
                return
            }
            let known = restored.first { $0.identifier == uuid }
                ?? central.retrievePeripherals(withIdentifiers: [uuid]).first
            guard let known else {
                fail(.unknownPeripheral)
                return
            }
            connect(known)
        } else {
            // A reset ring advertises no name; the service is what identifies it (design v3 G1, R5).
            central.scanForPeripherals(withServices: [serviceUUID], options: nil)
        }
    }

    private func connect(_ found: CBPeripheral) {
        peripheral = found
        found.delegate = self
        if found.state == .connected {
            found.discoverServices([serviceUUID])
        } else {
            // Stays pending until the ring is in range; CoreBluetooth has no timeout of its own.
            central?.connect(found, options: nil)
        }
    }

    private func attCode(_ error: Error?) -> Int? {
        guard let error = error as NSError?, error.domain == CBATTErrorDomain else { return nil }
        return error.code
    }

    // MARK: CBCentralManagerDelegate

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state != .poweredOn, peripheral != nil, active {
            // Bluetooth went away under a connection or a pending connect.
            let wasReady = announcedReady
            let attempt = self.attempt
            reset()
            handler?(attempt, wasReady ? .disconnected : .failed(.bluetoothUnavailable))
            return
        }
        proceed()
    }

    public func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        // Kept so that a connect asked for after a relaunch finds the peripheral the system held for us.
        restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
    }

    public func centralManager(_ central: CBCentralManager, didDiscover found: CBPeripheral,
                               advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard active, peripheral == nil else { return }
        central.stopScan()
        connect(found)
    }

    public func centralManager(_ central: CBCentralManager, didConnect connected: CBPeripheral) {
        guard connected === peripheral else { return }
        connected.discoverServices([serviceUUID])
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect failed: CBPeripheral, error: Error?) {
        guard failed === peripheral else { return }
        fail(.connectFailed)
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral gone: CBPeripheral,
                               error: Error?) {
        guard gone === peripheral else { return }
        let wasReady = announcedReady
        let attempt = self.attempt
        reset()
        handler?(attempt, wasReady ? .disconnected : .failed(.connectFailed))
    }

    // MARK: CBPeripheralDelegate

    public func peripheral(_ source: CBPeripheral, didDiscoverServices error: Error?) {
        guard source === peripheral else { return }
        guard error == nil, let service = source.services?.first(where: { $0.uuid == serviceUUID }) else {
            fail(.profileMismatch)
            return
        }
        source.discoverCharacteristics(nil, for: service)
    }

    public func peripheral(_ source: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard source === peripheral, service.uuid == serviceUUID else { return }
        let characteristics = service.characteristics ?? []
        let notifying = characteristics.filter { RingGATT.isSubscribable(properties: $0.properties.rawValue) }
        guard error == nil, let write = characteristics.first(where: { $0.uuid == writeUUID }), !notifying.isEmpty else {
            fail(.profileMismatch)
            return
        }
        writeCharacteristic = write
        awaitingSubscription = Set(notifying.map(\.uuid))
        for characteristic in notifying { source.setNotifyValue(true, for: characteristic) }
    }

    public func peripheral(_ source: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                           error: Error?) {
        guard source === peripheral, !announcedReady else { return }
        if let error {
            fail(.subscribeFailed(att: attCode(error)))
            return
        }
        awaitingSubscription.remove(characteristic.uuid)
        if awaitingSubscription.isEmpty {
            announcedReady = true
            emit(.ready(peripheralId: source.identifier.uuidString.lowercased()))
        }
    }

    public func peripheral(_ source: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard source === peripheral else { return }
        if let error {
            if let code = attCode(error) { emit(.attError(code: code)) }
            return
        }
        guard let value = characteristic.value else { return }
        emit(.value([UInt8](value)))
    }

    public func peripheral(_ source: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard source === peripheral, characteristic.uuid == writeUUID else { return }
        emit(.wrote(error.map { .writeFailed(att: attCode($0)) }))
    }
}
#endif
