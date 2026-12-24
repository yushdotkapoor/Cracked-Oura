// The injected protocols (design v3 G4 as replaced by amendment 3 C3-G4, with amendment 14 G-4).
// RingCore declares them; the app implements all of them (WP6a to WP6d). Nothing here touches the system.

import Foundation

/// One Bluetooth link to one ring. The app creates one transport per ring, constructed with that ring's
/// stored `peripheral_id`, so `connect()` takes no argument (amendment 14 G-4).
public protocol RingTransport: AnyObject, Sendable {
    /// Connects, discovers, subscribes; returns when ready.
    func connect() async throws
    /// Deliberate; safe to call when not connected.
    func disconnect() async
    func write(_ bytes: [UInt8]) async throws
    /// One stream per connection, created by `connect()`. Exactly one consumer. Unbounded buffering, so no
    /// notification is dropped while the consumer is busy. It finishes only when the link is lost or
    /// `disconnect()` is called. RingCore reads it from one task for the whole session and never cancels
    /// that task before END.
    func notifications() -> AsyncStream<[UInt8]>
    /// Read by the bond proof.
    var lastAttErrorWasInsufficientSecurity: Bool { get }
}

/// An error a transport's `connect()` throws that can say Bluetooth is off, or that this app may not use it
/// (ios-app-flow-3): the wizard then asks the owner to fix that in iOS Settings, not to move the ring.
public protocol BluetoothStateError: Error {
    var bluetoothUnavailable: Bool { get }
}

/// A key store's error for a stored key that is not 16 bytes (the app's `KeychainError.keyLength`). Such an
/// item is no key: P1 restores over it and the drain latches as for a missing key (WP-P ruling E).
public protocol KeyStoreError: Error {
    var wrongKeyLength: Bool { get }
}

/// One AES-128 block encryption (the app's AESCipher, WP6a).
public protocol BlockCipher: Sendable {
    func encryptBlock(key: [UInt8], block: [UInt8]) throws -> [UInt8]
}

/// SHA-256. Named so that it clashes with neither CryptoKit's `Digest` nor anything in the standard library.
public protocol RingDigest: Sendable {
    func sha256(_ data: [UInt8]) -> [UInt8]
}

/// Phone time. Named so that it does not clash with the standard library's `Clock`.
public protocol RingClock: Sendable {
    func nowMs() -> UInt64
    func sleep(ms: UInt64) async
    /// PKG-7 (S11): a clock no one can set, read with `nowMs()`; nil when the platform gives none.
    func monotonic() -> MonoReading?
}

extension RingClock {
    public func monotonic() -> MonoReading? { nil }
}

/// PKG-7: the phone's wall clock and monotonic clock read at one moment. Only `wallMs` is stored (the ruling of
/// 2026-12-17): `mono` holds for this process only, so state.json never carries it and a decoded reading has none;
/// StateStore puts it back from memory while the process that read it runs.
public struct PhoneReading: Codable, Equatable, Sendable {
    public var wallMs: UInt64
    public var mono: MonoReading?
    public init(wallMs: UInt64, mono: MonoReading?) {
        self.wallMs = wallMs
        self.mono = mono
    }
    enum CodingKeys: String, CodingKey { case wallMs = "wall_ms" }
    public init(from decoder: Decoder) throws {
        wallMs = try decoder.container(keyedBy: CodingKeys.self).decode(UInt64.self, forKey: .wallMs)
        mono = nil
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(wallMs, forKey: .wallMs)
    }
}

/// PKG-7 (S11): the phone's monotonic clock (counting through sleep, restarting with the phone), for this process only.
/// iOS tells an app no id of the phone's boot, so readings of two launches cannot be compared: never `Codable`, never stored.
public struct MonoReading: Equatable, Sendable {
    private static let thisProcess = UUID()

    public let ms: UInt64
    /// Internal: tests compare it; the App never sees it.
    let process: UUID

    /// Only for a value read from the clock now, never a saved one.
    public init(ms: UInt64) { self.init(ms: ms, process: Self.thisProcess) }

    /// For tests: a reading of another process.
    init(ms: UInt64, process: UUID) { (self.ms, self.process) = (ms, process) }

    /// The time from `earlier` to this reading, which no clock setting changes; nil when the two cannot be compared.
    public func elapsedMs(since earlier: MonoReading) -> UInt64? {
        process == earlier.process && ms >= earlier.ms ? ms - earlier.ms : nil
    }
}

public protocol TimeZoneProvider: Sendable {
    func current() -> (name: String, utcOffsetSeconds: Int)
}

public protocol IDSource: Sendable {
    /// A new UUIDv4 as lowercase text.
    func uuid() -> String
}

public protocol FileStore: Sendable {
    func read(_ path: String) throws -> [UInt8]?
    func writeDurably(_ path: String, _ data: [UInt8]) throws
    func rename(_ from: String, _ to: String) throws
    func remove(_ path: String) throws
    func list(_ directory: String) throws -> [String]
    func syncDirectory(_ directory: String) throws
    func size(_ path: String) throws -> Int
}

public protocol Log: Sendable {
    func note(_ category: String, _ message: String)
}

/// A local notification. The kinds are `upload_pause`, `drain_pause` and `sync_latch` (amendment 14 G-4), and
/// `battery_low` (METRICS-1).
public protocol Notifier: Sendable {
    func notify(kind: String, text: String)
}

/// The uploader, told when a batch file has been sealed.
public protocol BatchSink: Sendable {
    func sealed(batchId: String)
}

public protocol KeyStore: Sendable {
    func key(serial: String) throws -> [UInt8]?
    func store(key: [UInt8], serial: String) throws
    func randomKey() throws -> [UInt8]
}

public enum OwnerQuestion: Sendable {
    case confirmReset, pairingPromptSeen, pairingPromptSeenAgain
    case showKey(groups: [String]), enterKey, enterExistingKey(fingerprint: String)
    /// `fetchRefused`: asked because R16's extended fetch was refused (`2f 02 00 41`), not for the probe's "off".
    case approveBundling(fetchRefused: Bool)
    case confirmOuraAppCutOff, confirmForgotten
}

public enum OwnerAnswer: Sendable {
    case yes, no, text(String), cancelled
}

public enum PairingStep: String, Sendable {
    case p1, p2, p3, p4, p5
    case r1, r2, r3, r4, r5, r6, r7, r8, r9, r10, r11, r12, r13, r14, r15, r16, r17
    /// Take over a ring that holds our key (amendment 29 §5.3), the wizard's part "adopt".
    case ra1, ra2, ra3, ra4, ra5, ra6, ra7, ra8, ra9
    /// The waiting page while `SessionGate.enterPairing()` waits for a session (amendment 22 item 5). Never
    /// persisted; the app tells the page by this step, never by its text.
    case syncWait
}

public protocol OwnerPrompt: Sendable {
    func ask(_ question: OwnerQuestion) async -> OwnerAnswer
    func show(step: PairingStep, message: String) async
}
