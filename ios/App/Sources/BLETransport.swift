// BLETransport: RingCore's `RingTransport` over Bluetooth (design v3 G5 "Parts"; amendment 3 C3-G4, the
// notification stream rule; amendment 14 G-4, one transport per ring).
//
// Two layers, so that everything except the CoreBluetooth calls themselves is built and tested without
// a phone:
//
//   BLECentral            the one owner of the driver, and so of the app's one central manager and its
//                         restore identifier. It hands out the transports, one per ring, and lets one of
//                         them hold the link at a time.
//   BLETransport          the transport's rules: one connection at a time, one notification stream per
//                         connection with unbounded buffering, one write at a time, what a lost link does
//                         to whoever is waiting, which ATT errors count as "insufficient security".
//                         No CoreBluetooth. Driven by events from a `BLEDriver`.
//   CoreBluetoothDriver   the thin real driver (iOS only): scan or retrieve,
//                         connect, discover, subscribe, write with response, and turn each delegate
//                         callback into one event. Callbacks hand bytes over and return (G5).
//   PendingCancels        the driver's record of the connections it cancelled itself, so that the late
//                         "disconnected" callback of an old connection is not taken for the new one's.

import Foundation
// The J test build compiles RingCore's sources into its own module (ios/project.yml).
#if !RING_J_TEST
import RingCore
#endif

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
    /// `connect()` while this transport, or another transport of the same central, is connecting or
    /// connected; or `write` while another write waits.
    case busy
    /// The scan found a ring that another transport is already for (amendment 14 G-4).
    case ringHasTransport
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
    /// An ATT error on a notification. A refused subscription comes as `failed(.subscribeFailed)`, a
    /// refused write with `wrote`.
    case attError(code: Int)
    /// One notification or indication, whole.
    case value([UInt8])
    /// The write with response was answered: nil for success, else the error.
    case wrote(BLEError?)
    /// The link is gone.
    case disconnected
    /// Bluetooth reached poweredOn. Not an event of an attempt: the driver reports it with attempt 0, and
    /// the central passes it to `onPoweredOn` (an arming moment of the app, amendment 1 G5-1; WP6d).
    case poweredOn
    /// LIVE-5 review F2: a late answer to the driver's own cancel came while this attempt held the peripheral, and was
    /// not taken as this attempt's end. Logged only, so the phone's sync log shows whether it happens.
    case lateCancelAnswer
}

/// The Bluetooth calls, without any policy. The handler is set once, before any other call. A driver
/// never calls the handler from inside one of its own methods (`BLECentral` calls them under its lock).
public protocol BLEDriver: AnyObject, Sendable {
    func setHandler(_ handler: @escaping @Sendable (_ attempt: UInt64, _ event: BLEEvent) -> Void)
    /// Starts attempt `attempt`: with an identifier, connect to that known peripheral; without, scan for
    /// the ring's service and connect to the first peripheral found. Then discover and subscribe. Ends in
    /// `.ready` or `.failed`; until then it stays pending, as a CoreBluetooth connect does. `afterMs`: iOS starts
    /// a connect to a known peripheral only after this long, also when the app is suspended by then.
    func start(attempt: UInt64, peripheralId: String?, afterMs: UInt64)
    /// Writes with response to the write characteristic. Ends in `.wrote`.
    func write(attempt: UInt64, bytes: [UInt8])
    /// Stops scanning and drops the connection or the pending connect. Safe at any time.
    func cancel()
    /// Makes the central manager if there is none yet, which is what makes iOS ask for the Bluetooth
    /// permission; starts nothing. Safe at any time (ios-app-flow-3: the wizard asks at P5, before the reset).
    func prepare()
}

extension BLEDriver {
    public func prepare() {}
}

/// The wizard tells "Bluetooth off or not allowed" from a ring out of range by this (ios-app-flow-3).
extension BLEError: BluetoothStateError {
    public var bluetoothUnavailable: Bool { self == .bluetoothUnavailable }
}

/// The owner of the driver. There is one per process for CoreBluetooth (`shared`), so one central manager
/// holds the restore identifier, and it is the only way to get a transport, so a ring has one transport
/// (amendment 14 G-4). One transport holds the link at a time; `connect()` on another throws `busy`.
public final class BLECentral: @unchecked Sendable {
    /// A weak reference to a transport. It can only be read through `load(keeping:)`, so that the
    /// transport it yields cannot die while the central's lock is held (see `locked`).
    private struct Weak {
        private weak var object: BLETransport?

        init(_ transport: BLETransport? = nil) {
            object = transport
        }

        func load(keeping alive: inout [BLETransport]) -> BLETransport? {
            guard let transport = object else { return nil }
            alive.append(transport)
            return transport
        }
    }

    private let driver: BLEDriver
    private let lock = NSLock()
    // All below is guarded by `lock`. Lock order: a transport's lock, then this one; never the reverse.
    private var lastAttempt: UInt64 = 0
    private var link: (attempt: UInt64, owner: Weak)?
    private var byRing: [String: Weak] = [:]
    private var scanner = Weak()
    private var poweredOn: (@Sendable () -> Void)?

    init(driver: BLEDriver) {
        self.driver = driver
        driver.setHandler { [weak self] attempt, event in self?.route(attempt: attempt, event: event) }
    }

    #if canImport(CoreBluetooth) && os(iOS) && RING_J_TEST
    /// The J test build's central: no state restoration, which iOS allows only with the `bluetooth-central`
    /// background mode that build does not have.
    public static let shared = BLECentral(driver: CoreBluetoothDriver(restoreIdentifier: nil))
    #elseif canImport(CoreBluetooth) && os(iOS)
    /// The central over CoreBluetooth: the only central manager of the app.
    public static let shared = BLECentral(driver: CoreBluetoothDriver())
    #endif

    /// The driver's `prepare()`: iOS asks for the Bluetooth permission now, not at the first connect (the
    /// wizard's P5, ios-app-flow-3).
    public func prepare() {
        lock.withLock { driver.prepare() }
    }

    /// Runs `body` under the lock. A transport that holds the link gives it back in its deinit, which
    /// takes this lock; so no transport may die while it is held. Reading a weak reference makes a strong
    /// one, and if another thread drops the last outside reference meanwhile, the release of that strong
    /// one runs the deinit. Every transport `body` reads is therefore kept in `alive`, which is let go
    /// only here, after the lock has been given up.
    private func locked<T>(_ body: (inout [BLETransport]) throws -> T) rethrows -> T {
        var alive: [BLETransport] = []
        defer { withExtendedLifetime(alive) {} }
        return try lock.withLock { try body(&alive) }
    }

    /// The transport for one ring: the same object for the same identifier (compared without regard to
    /// case) for as long as someone holds it. `peripheralId` is the ring's stored `peripheral_id`; nil only
    /// in the wizard before the ring has been seen, when `connect()` scans for the ring's service. Once
    /// the scan has found the ring, that transport is the ring's transport. `log` is used only when the
    /// transport is made here.
    public func transport(peripheralId: String?, log: Log? = nil) -> BLETransport {
        locked { alive in
            byRing = byRing.filter { $0.value.load(keeping: &alive) != nil }
            guard let peripheralId else {
                if let existing = scanner.load(keeping: &alive) { return existing }
                let made = BLETransport(central: self, peripheralId: nil, log: log)
                scanner = Weak(made)
                return made
            }
            let key = peripheralId.lowercased()
            if let existing = byRing[key]?.load(keeping: &alive) { return existing }
            let made = BLETransport(central: self, peripheralId: peripheralId, log: log)
            byRing[key] = Weak(made)
            return made
        }
    }

    /// Gives the link to `owner` and returns the number of its new attempt, unique in this central and
    /// never 0. Throws `busy` while another transport holds the link.
    func claim(_ owner: BLETransport) throws -> UInt64 {
        try locked { alive in
            if let link, let holder = link.owner.load(keeping: &alive), holder !== owner { throw BLEError.busy }
            // A holder that no longer exists left its attempt behind; the driver's `start` resets it.
            lastAttempt += 1
            link = (lastAttempt, Weak(owner))
            return lastAttempt
        }
    }

    /// Starts the driver for `attempt` unless that attempt is already over.
    func start(attempt: UInt64, peripheralId: String?, afterMs: UInt64) {
        lock.withLock {
            guard link?.attempt == attempt else { return }
            driver.start(attempt: attempt, peripheralId: peripheralId, afterMs: afterMs)
        }
    }

    func write(attempt: UInt64, bytes: [UInt8]) {
        lock.withLock {
            guard link?.attempt == attempt else { return }
            driver.write(attempt: attempt, bytes: bytes)
        }
    }

    /// Ends `attempt` if it still holds the link: the link is free and the driver lets go. Done under one
    /// lock with `start`, so the cancel of an old attempt can never land on a newer one.
    func finish(attempt: UInt64) {
        lock.withLock {
            guard link?.attempt == attempt else { return }
            link = nil
            driver.cancel()
        }
    }

    /// Records that the scanning transport `transport` is now the transport of ring `peripheralId`.
    /// False if another transport is already for that ring.
    func adopt(_ transport: BLETransport, peripheralId: String) -> Bool {
        locked { alive in
            let key = peripheralId.lowercased()
            if let other = byRing[key]?.load(keeping: &alive), other !== transport { return false }
            byRing[key] = Weak(transport)
            if scanner.load(keeping: &alive) === transport { scanner = Weak() }
            return true
        }
    }

    /// `handler` is called each time Bluetooth reaches poweredOn (WP6d's arming moment).
    public func onPoweredOn(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { poweredOn = handler }
    }

    private func route(attempt: UInt64, event: BLEEvent) {
        if event == .poweredOn {
            lock.withLock { poweredOn }?()
            return
        }
        let owner: BLETransport? = locked { alive in
            guard let link, link.attempt == attempt else { return nil }
            return link.owner.load(keeping: &alive)
        }
        owner?.handle(attempt: attempt, event: event)
    }
}

public final class BLETransport: RingTransport, @unchecked Sendable {
    private enum Phase {
        case idle
        case connecting(CheckedContinuation<Void, Error>?)
        case ready
    }

    private let central: BLECentral
    private let log: Log?
    private let lock = NSLock()
    // All below is guarded by `lock`.
    private var phase: Phase = .idle
    /// The attempt this transport holds the link with; 0 when it holds none.
    private var attempt: UInt64 = 0
    private var knownPeripheralId: String?
    private var stream: AsyncStream<[UInt8]>?
    private var continuation: AsyncStream<[UInt8]>.Continuation?
    private var pendingWrite: CheckedContinuation<Void, Error>?
    // The bond proof's record (see `lastAttErrorWasInsufficientSecurity`).
    /// True once a write or a subscription was refused for security since the record started.
    private var refusedForSecurity = false
    /// True once a write has succeeded on the record's connection: nothing after that is evidence.
    private var recordClosed = false
    /// True once a connection of this transport has become ready since the record was started.
    private var recordHasConnection = false
    /// Why an attempt ended before `connect()` had started waiting for it.
    private var earlyFailure: Error?

    /// Made only by `BLECentral.transport(peripheralId:log:)`, which keeps it to one per ring.
    fileprivate init(central: BLECentral, peripheralId: String?, log: Log?) {
        self.central = central
        self.knownPeripheralId = peripheralId
        self.log = log
    }

    deinit {
        // Nobody can be waiting (a waiter holds the transport); a link still held is given back.
        if attempt != 0 { central.finish(attempt: attempt) }
        continuation?.finish()
    }

    /// The identifier of the peripheral this transport is for: the one given at creation, or the one found
    /// by the scan once `connect()` has returned. The wizard stores it as `peripheral_id`.
    public var peripheralId: String? { lock.withLock { knownPeripheralId } }

    /// What the bond proof records (design v3 G1): "whether the first write or subscription returned"
    /// the ATT error "insufficient authentication" (0x05) or "insufficient encryption" (0x0f) "before it
    /// succeeded".
    ///
    /// True when a write or a subscription was refused with 0x05 or 0x0f within the record. The record
    /// covers the attempts that lead to a connection, and that connection up to its first successful
    /// write; nothing after that write counts. Other ATT errors neither set nor clear it, whatever their
    /// order, and an error on a notification never counts. Failed attempts do not end the record, so a
    /// pairing prompt seen on one attempt is still on record when the next attempt succeeds. The record
    /// starts afresh with the first `connect()` after a connection that was ready.
    public var lastAttErrorWasInsufficientSecurity: Bool { lock.withLock { refusedForSecurity } }

    public func connect() async throws {
        _ = try await connectAttempt()
    }

    /// `connect()`, returning the number of the attempt it made, so that its maker can end that attempt
    /// only (`disconnect(attempt:)`) and tell whether it still holds the link (`currentAttempt`; WP6d).
    func connectAttempt(afterMs: UInt64 = 0) async throws -> UInt64 {
        let started: (attempt: UInt64, peripheralId: String?) = try lock.withLock {
            guard case .idle = phase else { throw BLEError.busy }
            attempt = try central.claim(self)
            phase = .connecting(nil)
            if recordHasConnection {
                recordHasConnection = false
                refusedForSecurity = false
                recordClosed = false
            }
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
                    central.start(attempt: started.attempt, peripheralId: started.peripheralId, afterMs: afterMs)
                }
            }
        } onCancel: {
            self.end(attempt: started.attempt, error: CancellationError())
        }
        log?.note("ble", "ready")
        return started.attempt
    }

    public func disconnect() async {
        end(attempt: nil, error: BLEError.linkLost)
    }

    /// Ends `attempt` if it is still the current one; a later connection is left alone (WP6d).
    func disconnect(attempt: UInt64) {
        end(attempt: attempt, error: BLEError.linkLost)
    }

    /// The attempt that holds the link now; 0 when none (WP6d).
    var currentAttempt: UInt64 { lock.withLock { attempt } }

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
            case .success(let current): central.write(attempt: current, bytes: bytes)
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

    /// One event of the driver, from `BLECentral`. An event of an attempt that is no longer this
    /// transport's current one does nothing.
    func handle(attempt eventAttempt: UInt64, event: BLEEvent) {
        switch event {
        case .ready(let peripheralId):
            let outcome: (waiter: CheckedContinuation<Void, Error>?, taken: Bool)? = lock.withLock {
                guard eventAttempt == attempt, case .connecting(let waiter) = phase else { return nil }
                if knownPeripheralId == nil {
                    // Found by the scan. If the ring already has its transport, this one must not become
                    // a second one for it.
                    guard central.adopt(self, peripheralId: peripheralId) else { return (nil, true) }
                    knownPeripheralId = peripheralId
                }
                phase = .ready
                recordHasConnection = true
                return (waiter, false)
            }
            if outcome?.taken == true {
                end(attempt: eventAttempt, error: BLEError.ringHasTransport)
            } else {
                outcome?.waiter?.resume()
            }
        case .failed(let error):
            if case .subscribeFailed(let att?) = error { noteAtt(code: att, attempt: eventAttempt, refusal: true) }
            end(attempt: eventAttempt, error: error)
        case .attError(let code):
            noteAtt(code: code, attempt: eventAttempt, refusal: false)
        case .value(let bytes):
            lock.withLock {
                guard eventAttempt == attempt else { return }
                // Unbounded: never dropped, whatever the consumer is doing.
                _ = continuation?.yield(bytes)
            }
        case .wrote(let error):
            if case .writeFailed(let att?) = error { noteAtt(code: att, attempt: eventAttempt, refusal: true) }
            let waiter: CheckedContinuation<Void, Error>? = lock.withLock {
                guard eventAttempt == attempt else { return nil }
                defer { pendingWrite = nil }
                if error == nil, pendingWrite != nil { recordClosed = true }
                return pendingWrite
            }
            if let error { waiter?.resume(throwing: error) } else { waiter?.resume() }
        case .disconnected:
            end(attempt: eventAttempt, error: BLEError.linkLost)
        case .poweredOn:
            break   // the central's, never routed to a transport
        case .lateCancelAnswer:
            if lock.withLock({ eventAttempt == attempt }) { log?.note("ble", "a late answer to an earlier cancel: not this connect's end") }
        }
    }

    /// Logs an ATT error and, for a refused write or subscription (`refusal`) of the current attempt,
    /// puts a security refusal on the record while it is open.
    private func noteAtt(code: Int, attempt eventAttempt: UInt64, refusal: Bool) {
        lock.withLock {
            guard refusal, eventAttempt == attempt, !recordClosed,
                  RingGATT.isInsufficientSecurity(attCode: code) else { return }
            refusedForSecurity = true
        }
        log?.note("ble", "att error \(code)")
    }

    /// Ends the current connection or attempt: finishes the stream, fails whoever waits, tells the driver
    /// to let go. With an attempt number it does nothing unless that attempt is still the current one.
    private func end(attempt only: UInt64?, error: Error) {
        let ended: (waiters: [CheckedContinuation<Void, Error>], stream: AsyncStream<[UInt8]>.Continuation?,
                    attempt: UInt64)? =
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
                let over = attempt
                attempt = 0
                let finished = continuation
                continuation = nil
                return (waiters, finished, over)
            }
        guard let ended else { return }
        central.finish(attempt: ended.attempt)
        ended.stream?.finish()
        for waiter in ended.waiters { waiter.resume(throwing: error) }
        log?.note("ble", "link ended")
    }
}

/// The connections a driver cancelled itself and whose "disconnected" callback has not arrived yet.
///
/// CoreBluetooth answers `cancelPeripheralConnection` later, with `didDisconnectPeripheral`, and hands out
/// the same peripheral object for the same ring every time. Without this record a disconnect followed at
/// once by a connect goes wrong: the old connection's callback arrives after the new attempt has taken
/// the same peripheral, and looks like the new attempt failing. With it the driver (1) does not start on
/// a peripheral until the callback of its own cancel has arrived, and (2) knows that callback for what it
/// is and reports nothing for it.
///
/// The wait is bounded: a callback that has not come `limit` seconds after the cancel is taken as lost,
/// the record is dropped and the attempt goes on. Should the callback come after all, it is then taken
/// for the new attempt's, which fails with an error a caller retries; nothing waits for ever. Times are
/// seconds of a monotonic clock, given by the caller.
public struct PendingCancels: Equatable, Sendable {
    /// What a new attempt does about `peripheral`.
    public enum Wait: Equatable, Sendable {
        /// Go on: no callback is owed, or the one owed is overdue.
        case no
        /// Wait for the callback, and ask again at the given time if it has not come by then.
        case until(TimeInterval)
    }

    /// The bound when the driver is not given another. The design sets none; this is a choice that a
    /// measurement on the phone may change. A cancel is normally answered within a second; ten leave room
    /// for a link whose teardown waits for the supervision timeout.
    public static let defaultLimit: TimeInterval = 10

    public let limit: TimeInterval
    /// The peripherals whose callback is owed, with the time of the cancel.
    private var waiting: [String: TimeInterval] = [:]

    public init(limit: TimeInterval = PendingCancels.defaultLimit) {
        self.limit = limit
    }

    /// The driver cancelled the connection (or pending connect) to `peripheral` at `now`. `linkExisted`
    /// is false when the system already had it as disconnected: then no callback will come and nothing is
    /// recorded.
    public mutating func cancelled(_ peripheral: String, linkExisted: Bool, at now: TimeInterval) {
        if linkExisted { waiting[peripheral] = now }
    }

    /// Whether a new attempt must wait, at `now`, before it connects to `peripheral`. `nowDisconnected`
    /// is what the system says at this moment: the attempt then goes on at once. A callback still owed
    /// `limit` seconds after the cancel is given up on.
    ///
    /// LIVE-5: a peripheral the system already has as disconnected may still owe the callback of our cancel
    /// (a cancelled pending connect is disconnected at once, its callback comes later). The record is kept
    /// until `limit`, so that a callback that comes after the new attempt has taken the peripheral is known as
    /// the cancel's and not reported as that attempt failing: the live session's first connect failed so.
    public mutating func mustWait(for peripheral: String, nowDisconnected: Bool, at now: TimeInterval) -> Wait {
        guard let since = waiting[peripheral] else { return .no }
        let deadline = since + limit
        if now >= deadline {
            waiting[peripheral] = nil
            return .no
        }
        return nowDisconnected ? .no : .until(deadline)
    }

    /// A "disconnected" callback arrived for `peripheral` at `now`. True if it answers the driver's own
    /// cancel, made less than `limit` seconds before: the driver then reports nothing and lets a waiting
    /// attempt go on. An older record is dropped, and the callback is a real one.
    public mutating func disconnectArrived(_ peripheral: String, at now: TimeInterval) -> Bool {
        guard let since = waiting.removeValue(forKey: peripheral) else { return false }
        return now < since + limit
    }

    /// Bluetooth went away: the system drops every link and owes no callbacks.
    public mutating func forgetAll() {
        waiting = [:]
    }
}

// iOS only: on macOS only `swift test` builds this, and a central manager there asks the owner for Bluetooth.
#if canImport(CoreBluetooth) && os(iOS)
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
    private var afterMs: UInt64 = 0
    private var peripheral: CBPeripheral?
    private var restored: [CBPeripheral] = []
    private var writeCharacteristic: CBCharacteristic?
    private var awaitingSubscription: Set<CBUUID> = []
    private var announcedReady = false
    private var pendingCancels: PendingCancels

    /// `restoreIdentifier` nil turns state restoration off (unit tests on the Mac, the J test build).
    /// `cancelLimit` bounds the wait for the callback of the driver's own cancel (`PendingCancels`).
    /// Not public: the app's one driver is the one inside `BLECentral.shared`.
    init(restoreIdentifier: String? = RingGATT.restoreIdentifier,
         cancelLimit: TimeInterval = PendingCancels.defaultLimit) {
        self.restoreIdentifier = restoreIdentifier
        self.pendingCancels = PendingCancels(limit: cancelLimit)
        super.init()
    }

    /// Seconds of a monotonic clock, for `PendingCancels`.
    private static func now() -> TimeInterval {
        TimeInterval(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
    }

    public func setHandler(_ handler: @escaping @Sendable (UInt64, BLEEvent) -> Void) {
        queue.async { self.handler = handler }
    }

    public func start(attempt: UInt64, peripheralId: String?, afterMs: UInt64) {
        queue.async {
            self.reset()
            self.attempt = attempt
            self.wantedId = peripheralId
            self.afterMs = afterMs
            self.active = true
            self.makeCentral()
            self.proceed()
        }
    }

    public func prepare() {
        queue.async { self.makeCentral() }
    }

    /// On `queue`.
    private func makeCentral() {
        guard central == nil else { return }
        var options: [String: Any] = [:]
        if let identifier = restoreIdentifier {
            options[CBCentralManagerOptionRestoreIdentifierKey] = identifier
        }
        // Creating the manager is what makes iOS ask for the Bluetooth permission.
        central = CBCentralManager(delegate: self, queue: queue, options: options)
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
            if let peripheral {
                pendingCancels.cancelled(peripheral.identifier.uuidString,
                                         linkExisted: peripheral.state != .disconnected, at: Self.now())
                central.cancelPeripheralConnection(peripheral)
            }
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
        let now = Self.now()
        switch pendingCancels.mustWait(for: found.identifier.uuidString,
                                       nowDisconnected: found.state == .disconnected, at: now) {
        case .no:
            break
        case .until(let deadline):
            // Our own cancel of this peripheral is still on its way; `peripheral` stays nil until it has
            // come. `didDisconnectPeripheral` calls `proceed()` again when it comes; if it has not come by
            // the deadline, `recheck` does, and the attempt goes on without it.
            let waiting = attempt
            queue.asyncAfter(deadline: .now() + max(deadline - now, 0)) { [weak self] in
                self?.recheck(attempt: waiting)
            }
            return
        }
        if central?.isScanning == true { central?.stopScan() }
        peripheral = found
        found.delegate = self
        if found.state == .connected {
            found.discoverServices([serviceUUID])
        } else {
            // Stays pending until the ring is in range; CoreBluetooth has no timeout of its own.
            // Whole seconds. iOS has the request, so a suspended app still gets the connection. Measured so far only by
            // others, with 30 s; 3 hours is to be checked on the phone (docs/dev/ring-device-tests.md, J5).
            let seconds = Int((afterMs + 999) / 1000)
            central?.connect(found, options: seconds > 0 ? [CBConnectPeripheralOptionStartDelayKey: NSNumber(value: seconds)] : nil)
        }
    }

    /// Whether a "disconnected" callback for `p` answers the driver's own cancel (`PendingCancels`): then it is not an
    /// event of the current attempt, also when that attempt has taken the peripheral already (LIVE-5), and is logged
    /// then (`lateCancelAnswer`). Bound: one callback per cancel, within the cancel's 10 s limit; were it the attempt's own
    /// disconnect after all, the attempt's connect timeout (30 s for live) or its next write's reply timeout ends it.
    /// An attempt that waited for it goes on now (a scan is started again so that the ring is reported again).
    /// "Failed to connect" is never taken for a cancel's answer (delta review N1): a real failure absorbed would leave a
    /// connect armed for now pending with nothing to end it, stalling drains and live, where taking a cancel's answer
    /// for a failure costs one live retry after 2 s.
    private func ownCancelAnswered(_ p: CBPeripheral) -> Bool {
        guard pendingCancels.disconnectArrived(p.identifier.uuidString, at: Self.now()) else { return false }
        if active, p === peripheral { emit(.lateCancelAnswer) }
        if active, peripheral == nil {
            if central?.isScanning == true { central?.stopScan() }
            proceed()
        }
        return true
    }

    /// An attempt that waited for the callback of an earlier cancel, once that callback is overdue.
    private func recheck(attempt waiting: UInt64) {
        guard attempt == waiting, active, peripheral == nil else { return }
        // As when the callback comes: a scan is started again so that the ring is reported again.
        if central?.isScanning == true { central?.stopScan() }
        proceed()
    }

    private func attCode(_ error: Error?) -> Int? {
        guard let error = error as NSError?, error.domain == CBATTErrorDomain else { return nil }
        return error.code
    }

    // MARK: CBCentralManagerDelegate

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn { handler?(0, .poweredOn) }
        if central.state != .poweredOn { pendingCancels.forgetAll() }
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
        // `connect` stops the scan once it takes the peripheral.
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
        if ownCancelAnswered(gone) { return }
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
