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

extension ServerError {
    /// The codes of the server's tables (backend/src/ring/errors.py, backend/src/api/app_routes.py), and the app's own.
    static let knownCodes: Set<String> = [
        "bad_container", "bad_header", "bad_record", "bad_body", "no_credentials", "bad_token", "scope",
        "ring_not_authorised", "ring_not_registered", "synthetic_serial", "role_mismatch", "unknown_ring", "not_found",
        "batch_conflict", "key_exists", "key_mismatch", "another_ring_active", "not_repair_device", "reset_not_allowed",
        "dashboard_not_granted", "length_required", "too_large", "bad_media_type", "rate", "byte_budget", "busy",
        "role_not_set", "disk_low", "internal", "bad_day", "bad_query", "no_data",
        noServer, "bad_argument", "bad_response",
    ]

    /// What a log line or the screen says for a code: the code when the app knows it, a fixed word for any other, which
    /// is whatever the server sent. Decisions use the code itself.
    public static func label(_ code: String) -> String { knownCodes.contains(code) ? code : "unknown code" }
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
    // Amendment 29 §7.1 (consistency:C3-10): every field of the ring object a take-over, a re-pair or a
    // controlled reset reads, nil when the server sends none (a server from before them).
    public var hardwareId: String?
    /// The reset record (WP-RS): when, by which device ("cli" for `mark-reset`), and the repair device.
    public var resetAtMs: UInt64?
    public var resetDevice: String?
    public var repairDevice: String?
    /// The permission to reset (WP-RS): until when, for which device, and the repair device it names.
    public var resetAllowedUntilMs: UInt64?
    public var resetAllowedDevice: String?
    public var resetAllowedToDevice: String?
    /// `key.pending`: a re-pair's new key, escrowed and not yet proven on the ring.
    public var keyPending: PendingKey?
    public var lastUpload: LastUpload?
    /// PKG-7 (rule CLEAN): a time no later than the moment the ring's buffer was last emptied, in the clock of the phone
    /// that reported it; and the server's clock as it answered. Nil from a server from before them.
    public var cleanBeforeMs: UInt64?
    public var serverNowMs: UInt64?

    public struct PendingKey: Equatable, Sendable {
        public var fingerprint: String
        public var device: String?
        public var setAtMs: UInt64?

        public init(fingerprint: String, device: String?, setAtMs: UInt64?) {
            self.fingerprint = fingerprint
            self.device = device
            self.setAtMs = setAtMs
        }
    }

    /// The ring's newest batch on the server (store.py `last_upload`).
    public struct LastUpload: Equatable, Sendable {
        public var atMs: UInt64
        public var device: String?
        public var records: Int?

        public init(atMs: UInt64, device: String?, records: Int?) {
            self.atMs = atMs
            self.device = device
            self.records = records
        }
    }

    public init(serial: String, state: String, cutoverUtcMs: UInt64?, resumeCursorMs: UInt64, recordsTotal: UInt64,
                keyEscrowed: Bool?, keyFingerprint: String?, keyVerified: Bool?, confirmedCopies: Int,
                hardwareId: String? = nil, resetAtMs: UInt64? = nil, resetDevice: String? = nil,
                repairDevice: String? = nil, resetAllowedUntilMs: UInt64? = nil, resetAllowedDevice: String? = nil,
                resetAllowedToDevice: String? = nil, keyPending: PendingKey? = nil, lastUpload: LastUpload? = nil,
                cleanBeforeMs: UInt64? = nil, serverNowMs: UInt64? = nil) {
        self.serial = serial
        self.state = state
        self.cutoverUtcMs = cutoverUtcMs
        self.resumeCursorMs = resumeCursorMs
        self.recordsTotal = recordsTotal
        self.keyEscrowed = keyEscrowed
        self.keyFingerprint = keyFingerprint
        self.keyVerified = keyVerified
        self.confirmedCopies = confirmedCopies
        self.hardwareId = hardwareId
        self.resetAtMs = resetAtMs
        self.resetDevice = resetDevice
        self.repairDevice = repairDevice
        self.resetAllowedUntilMs = resetAllowedUntilMs
        self.resetAllowedDevice = resetAllowedDevice
        self.resetAllowedToDevice = resetAllowedToDevice
        self.keyPending = keyPending
        self.lastUpload = lastUpload
        self.cleanBeforeMs = cleanBeforeMs
        self.serverNowMs = serverNowMs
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
    /// `checkOnly` (amendment 29 §5.6): the server only compares the full hash (204, or 409 `key_mismatch`) and
    /// changes nothing.
    func markKeyVerified(serial: String, keySha256: String, offlineCopyConfirmed: Bool, checkOnly: Bool) async throws
    /// `tz` is sent as given; the caller passes `ZoneName.sanitised(...)` (amendment 14 G-4). `startHintMs`, when
    /// not nil, is sent as `start_hint_ms` (amendment 29 §6.1). `cleanBeforeMs` (PKG-7, rule CLEAN), when not nil, is
    /// sent as `clean_before_ms` with `phoneNowMs`, this phone's clock now, as `phone_now_ms`.
    func register(serial: String, hardwareId: String?, firmware: String?, bootloader: String?, api: String?,
                  tz: String, utcOffsetSeconds: Int, startHintMs: UInt64?, cleanBeforeMs: UInt64?, phoneNowMs: UInt64) async throws -> RingInfo
}
