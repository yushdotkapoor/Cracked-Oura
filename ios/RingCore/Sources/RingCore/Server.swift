// The server, as RingCore sees it (amendment 3 C3-G4): data types and the protocol the app implements
// (ServerClient, WP6b). The wire forms are those of design v3 A3 and A4.

/// A non-success response, or no response at all (`status` nil).
public struct ServerError: Error, Equatable {
    public var status: Int?
    public var code: String?
    public var retryAfter: Int?

    /// The `code` of the error with no status that the app's server calls throw while no server credentials
    /// are on the phone (as opposed to a server that does not answer).
    public static let noServer = "no_server"

    public init(status: Int?, code: String?, retryAfter: Int?) {
        self.status = status
        self.code = code
        self.retryAfter = retryAfter
    }
}

/// The fields of the ring object (A4) that the app uses; other keys are ignored.
public struct RingInfo: Equatable, Sendable {
    public var serial: String
    /// "authorised", "registered" or "ended".
    public var state: String
    public var cutoverUtcMs: UInt64?
    public var resumeCursorMs: UInt64
    public var recordsTotal: UInt64
    /// Nil while the server cannot read its ring-key file: whether it holds a key is then unknown (the
    /// server's `UNKNOWN_KEY_BLOCK`, m-D6).
    public var keyEscrowed: Bool?
    public var keyFingerprint: String?
    /// Nil when unknown, as `keyEscrowed`.
    public var keyVerified: Bool?
    public var confirmedCopies: Int

    public init(serial: String, state: String, cutoverUtcMs: UInt64?, resumeCursorMs: UInt64, recordsTotal: UInt64,
                keyEscrowed: Bool?, keyFingerprint: String?, keyVerified: Bool?, confirmedCopies: Int) {
        self.serial = serial
        self.state = state
        self.cutoverUtcMs = cutoverUtcMs
        self.resumeCursorMs = resumeCursorMs
        self.recordsTotal = recordsTotal
        self.keyEscrowed = keyEscrowed
        self.keyFingerprint = keyFingerprint
        self.keyVerified = keyVerified
        self.confirmedCopies = confirmedCopies
    }
}

/// `GET /api/ring/v1/status`, the parts the app uses.
public struct ServerStatus: Equatable, Sendable {
    /// "live" or "scratch".
    public var role: String
    public var serverTimeMs: UInt64
    public var rings: [RingInfo]
    public var backupLastOkMs: UInt64?

    public init(role: String, serverTimeMs: UInt64, rings: [RingInfo], backupLastOkMs: UInt64?) {
        self.role = role
        self.serverTimeMs = serverTimeMs
        self.rings = rings
        self.backupLastOkMs = backupLastOkMs
    }
}

/// The wizard's server calls. Each throws `ServerError` for a response other than success.
public protocol ServerAPI: Sendable {
    func status() async throws -> ServerStatus
    /// Nil on 404 `unknown_ring`.
    func ring(serial: String) async throws -> RingInfo?
    func escrowKey(serial: String, keyHex: String) async throws
    func markKeyVerified(serial: String, keySha256: String, offlineCopyConfirmed: Bool) async throws
    /// `tz` is sent as given; the caller passes `ZoneName.sanitised(...)` (amendment 14 G-4).
    func register(serial: String, hardwareId: String?, firmware: String?, bootloader: String?, api: String?,
                  tz: String, utcOffsetSeconds: Int) async throws -> RingInfo
}
