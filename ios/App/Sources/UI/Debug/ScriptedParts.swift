// The parts a debug build runs on when it is started with `-scriptedFakes` (review item 12; ios/project.yml's
// "OuraRing (scripted fakes)" scheme): the app as it is, with the scripted ring and server of
// ScriptedRing.swift. OuraRingApp picks them by `AppPartsChoice` (AppScreens.swift).
//
// They never touch the Keychain (the ring keys and the server credentials are kept in memory), the app's
// state directory (state, outbox and the held bundle go to a new temporary directory), Bluetooth (the
// central's driver is `ScriptedRingDriver`, which plays the scripted ring) or the network (the wizard's and
// the status screen's server is the scripted one, the dashboard's is `ScriptedDashboardServer`, and the
// connection factory makes no connection).
// The ring is RING0001; the scripted server has authorised it.
//
// Debug builds only: a release build compiles none of this, and its app has no choice but the live parts.

#if DEBUG
import Foundation
import RingCore

/// A Bluetooth driver whose one peripheral is a scripted ring: the central, the transports and the
/// background run over it as over CoreBluetooth. `run` starts its work (the app: a task; tests: the
/// simulation), so that no event comes from inside a call of the central's, which holds its lock then.
final class ScriptedRingDriver: BLEDriver, @unchecked Sendable {
    static let peripheralId = "5c21f0e8-3a6b-4d7e-9c1f-0b2a4d6e8f10"

    let ring: UIRing
    private let run: @Sendable (@escaping @Sendable () async -> Void) -> Void
    private let lock = NSLock()
    private var handler: (@Sendable (UInt64, BLEEvent) -> Void)?
    /// The attempt that holds the ring's link; 0 for none. Events of any other are not sent.
    private var attempt: UInt64 = 0

    init(ring: UIRing, run: @escaping @Sendable (@escaping @Sendable () async -> Void) -> Void) {
        self.ring = ring
        self.run = run
    }

    func setHandler(_ handler: @escaping @Sendable (UInt64, BLEEvent) -> Void) { lock.withLock { self.handler = handler } }

    private func send(_ event: BLEEvent, of attempt: UInt64) {
        lock.withLock { self.attempt == attempt ? handler : nil }?(attempt, event)
    }

    func start(attempt: UInt64, peripheralId: String?, afterMs: UInt64) {
        lock.withLock { self.attempt = attempt }
        guard afterMs == 0 else { return }   // the next sync, hours away: stays pending
        run { [self] in
            do {
                try await ring.connect()
            } catch {
                return send(.failed(.linkLost), of: attempt)
            }
            let notifications = ring.notifications()
            send(.ready(peripheralId: peripheralId ?? Self.peripheralId), of: attempt)
            // The bond proof: an unbonded Ring 5 refuses the first subscription (as UIRing reports).
            send(.attError(code: 0x05), of: attempt)
            for await value in notifications { send(.value(value), of: attempt) }
        }
    }

    func write(attempt: UInt64, bytes: [UInt8]) {
        let sent: Bool = (try? ring.send(bytes)) != nil
        run { [self] in send(.wrote(sent ? nil : .linkLost), of: attempt) }
    }

    func cancel() {
        lock.withLock { attempt = 0 }
        ring.drop()
    }
}

/// A Keychain in memory: the ring keys and the server credentials (`KeychainStore`), and its accounts.
final class MemoryKeychain: KeychainBackend, KeychainAccountListing, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: KeychainItem] = [:]

    private func slot(_ service: String, _ account: String) -> String { service + "\u{0}" + account }

    func add(_ item: KeychainItem) throws {
        try lock.withLock {
            guard items[slot(item.service, item.account)] == nil else { throw KeychainError.duplicate }
            items[slot(item.service, item.account)] = item
        }
    }

    func copy(service: String, account: String) throws -> [UInt8]? { lock.withLock { items[slot(service, account)]?.data } }

    func update(_ item: KeychainItem) throws {
        try lock.withLock {
            guard items[slot(item.service, item.account)] != nil else { throw KeychainError.missing }
            items[slot(item.service, item.account)] = item
        }
    }

    func delete(service: String, account: String) throws { _ = lock.withLock { items.removeValue(forKey: slot(service, account)) } }

    func accounts(service: String) throws -> [String] {
        lock.withLock { items.values.filter { $0.service == service }.map(\.account).sorted() }
    }
}

/// The client identities, in memory.
final class MemoryIdentities: IdentityKeychain, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: ClientIdentity] = [:]

    func add(_ identity: ClientIdentity, label: String) throws { lock.withLock { items[label] = identity } }
    func identity(label: String) throws -> ClientIdentity? { lock.withLock { items[label] } }
    func delete(label: String) throws { _ = lock.withLock { items.removeValue(forKey: label) } }
    func allLabels() throws -> [String] { lock.withLock { Array(items.keys) } }
}

/// No connection is ever made: every server call fails as one with no answer.
struct NoConnections: ConnectionFactory {
    func transport(address: ServerAddress, caDER: [UInt8], identity: ClientIdentity) -> HTTPTransport? { nil }
}

/// Notifications are only logged.
struct LoggedNotifier: Notifier {
    let log: Log
    func notify(kind: String, text: String) { log.note("background", "notification: \(kind)") }
}

/// A temporary folder is not backed up anyway.
struct NoBackupExclusion: BackupExcluding {
    func excludeFromBackup(_ directory: URL) throws {}
}

// MARK: - The dashboard

/// The facade with three made-up days: a whole page a day, with every kind of section and one kind the app does
/// not know. Its answers are JSON read through the real clients; any token is accepted.
struct ScriptedDashboardServer: DashboardServer, HTTPTransport {
    static let days = ["2026-12-08", "2026-12-09", "2026-12-10"]

    /// The one code that is granted, every time; any other is refused.
    static let code = "ABCD-EFGH"
    static let token = DashboardToken("cod1_00000000_" + String(repeating: "A", count: 43))!

    let log: Log
    /// The kinds of section it sends, and the verdict after them, which a page needs; nil for all.
    var kinds: Set<String>?
    /// Off: no request is answered.
    var network = ScriptedNetwork()
    var hasServer = true
    static let connection = DashboardConnection(device: "iphone", address: ServerAddress.parse("https://scripted.example")!,
                                                caDER: [], certificateDER: [])
    private var address: ServerAddress { Self.connection.address }
    func connection() throws -> DashboardConnection? { hasServer ? Self.connection : nil }

    func access(_ code: DashboardCode) async -> DashboardGrant {
        await ServerClient(address: address, token: DeviceToken("cor1_00000000_" + String(repeating: "A", count: 43))!, transport: self)
            .grant(code, over: Self.connection, log: log)
    }

    func today(_ day: DashboardDay, token: DashboardToken, over connection: DashboardConnection) async -> DashboardAnswer {
        await DashboardClient(address: address, token: token, transport: self, log: log).today(day)
    }

    /// The Sleep and Trends tabs and the metric screens: the captured bodies of ScriptedDetailBodies, whatever the day.
    func fetch(_ path: DashboardPath, token: DashboardToken, over connection: DashboardConnection) async -> DashboardFetch {
        await DashboardClient(address: address, token: token, transport: self, log: log).fetch(path)
    }

    func send(_ request: HTTPRequest) async -> Result<HTTPResponse, TransportFailure> {
        guard network.isOn else { return .failure(.timeout) }
        if request.method == "POST" {
            return .success(request.body == Array(#"{"code":"ABCDEFGH"}"#.utf8)
                ? HTTPResponse(status: 200, headers: [:], body: Array("{\"contract\": 1, \"token\": \"\(Self.token.value)\"}".utf8))
                : HTTPResponse(status: 409, headers: [:], body: Array(#"{"detail": "scripted", "code": "dashboard_not_granted"}"#.utf8)))
        }
        let detail = [("/api/app/v1/night/", ScriptedDetailBodies.night), ("/api/app/v1/week", ScriptedDetailBodies.week),
                      ("/api/app/v1/metrics", ScriptedDetailBodies.metrics), ("/api/app/v1/metric/", ScriptedDetailBodies.metric)]
        if let text = detail.first(where: { request.url.path.hasPrefix($0.0) })?.1 {
            return .success(HTTPResponse(status: 200, headers: [:], body: Array(text.utf8)))
        }
        let query = request.url.query ?? ""
        let index = query == "day=latest" ? Self.days.count - 1 : Self.days.firstIndex { query == "day=" + $0 }
        guard let index else {
            return .success(HTTPResponse(status: 404, headers: [:],
                                         body: Array(#"{"detail": "No data for this day.", "code": "no_data"}"#.utf8)))
        }
        return .success(HTTPResponse(status: 200, headers: [:], body: body(index)))
    }

    private func body(_ index: Int) -> [UInt8] {
        let all = Array(Self.page(index).utf8)
        guard let kinds, var page = try? JSONSerialization.jsonObject(with: Data(all)) as? [String: Any] else { return all }
        let sections = page["sections"] as? [[String: Any]] ?? []
        page["sections"] = sections.filter { kinds.contains($0["kind"] as? String ?? "") } + sections.filter { $0["kind"] as? String == "verdict" }
        return (try? JSONSerialization.data(withJSONObject: page)).map(Array.init) ?? all
    }

    /// The shapes of backend/src/app_view.py (UIScriptedPartsTests compares the keys with its captured page).
    static func page(_ index: Int) -> String {
        func day(_ i: Int) -> String { days.indices.contains(i) ? "\"\(days[i])\"" : "null" }
        func spark(_ usual: Int, _ spread: Int) -> String {
            let v = (0 ..< 30).map { $0 == 11 ? "null" : String(usual + ($0 * 7 + index * 3) % (2 * spread + 1) - spread) }
            func flat(_ bound: Int) -> String { Array(repeating: String(bound), count: 30).joined(separator: ", ") }
            return """
            {"start": "2026-11-\(index == 0 ? "09" : String(9 + index))", "end": \(day(index)),
             "v": [\(v.joined(separator: ", "))], "low": [\(flat(usual - spread / 2))], "high": [\(flat(usual + spread / 2))]}
            """
        }
        func tile(_ id: String, _ label: String, _ value: Int, _ unit: String, _ place: String, good: String, spread: Int) -> String {
            let usual = value - 4
            return """
            {"id": "\(id)", "source": "\(id)", "label": "\(label)", "display": "\(value) \(unit)", "value": \(value),
             "unit": "\(unit)", "value_kind": "number", "vs_usual": "\(place)",
             "sentence": "\(value) \(unit), against your usual \(usual) \(unit).", "diff": "4 \(unit) above your usual \(usual) \(unit)",
             "baseline": \(usual), "low": \(usual - spread / 2), "high": \(usual + spread / 2),
             "usual": "\(usual - spread / 2)–\(usual + spread / 2) \(unit)", "good": \(good), "note": null, "spark": \(spark(usual, spread))}
            """
        }
        func score(_ kind: String, _ label: String, _ value: Int, _ place: String) -> String {
            """
            {"kind": "\(kind)", "id": "\(kind).score", "label": "\(label)", "value": \(value), "display": "\(value)",
             "baseline": 80.0, "low": 76.0, "high": 85.0, "vs_usual": "\(place)", "good": null, "value_kind": "number"}
            """
        }
        let verdict = "Sleep is above your usual; readiness and activity are in their usual range."
        return """
        {"contract": 1, "day": \(day(index)), "prev_day": \(day(index - 1)), "next_day": \(day(index + 1)),
         "freshness": {"server_time_ms": null, "last_upload_at_ms": null, "last_record_local": "2026-12-10T07:05:00",
                       "data_last_day": "2026-12-10", "text": "Data up to Thu, Dec 10, 07:05"},
         "sections": [
          {"kind": "verdict", "fallback": "\(verdict)", "sentence": "\(verdict)",
           "scores": [\(score("sleep", "Sleep", 86 + index, "above")), \(score("readiness", "Readiness", 81 + index, "within")),
                      \(score("activity", "Activity", 78 + index, "within"))],
           "resilience": {"level": "solid", "label": "Solid"}},
          {"kind": "night", "fallback": "Last night: 22:50 to 06:40, 7h 10m asleep.", "bedtime_start": "2026-12-09T22:50:00",
           "bedtime_end": "2026-12-10T06:40:00", "stages": {"deep_s": 5400, "rem_s": 5700, "light_s": 14700, "awake_s": 2400},
           "items": [
            {"id": "night.total_sleep", "label": "Asleep", "display": "7h 10m", "value": 25800, "unit": "s", "value_kind": "duration"},
            {"id": "night.efficiency", "label": "Efficiency", "display": "91%", "value": 91, "unit": "%", "value_kind": "number"},
            {"id": "night.bedtime", "label": "Bedtime", "display": "22:50", "value": 22.8333, "unit": "h", "value_kind": "time_of_day"},
            {"id": "night.wake_time", "label": "Wake time", "display": "06:40", "value": 6.6667, "unit": "h", "value_kind": "time_of_day"}]},
          {"kind": "tiles", "fallback": "HRV \(58 + index) ms; Resting HR \(50 + index) bpm",
           "items": [\(tile("night.average_hrv", "HRV", 58 + index, "ms", "above", good: "null", spread: 6)),
                     \(tile("night.lowest_heart_rate", "Resting HR", 50 + index, "bpm", "well-above", good: "false", spread: 3)),
                     \(tile("night.efficiency", "Efficiency", 88 + index, "%", "within", good: "null", spread: 4)),
                     \(tile("night.average_breath", "Breathing rate", 15, "/min", "below", good: "true", spread: 2))]},
          {"kind": "alerts", "fallback": "Great recovery: HRV stayed above your usual. Stood out: Sleep efficiency 91% (usual 84%).",
           "event": {"kind": "great_recovery", "title": "Great recovery", "start": \(day(index)), "end": \(day(index)), "days": 1,
                     "summary": "HRV stayed above your usual.", "note": null},
           "items": [{"id": "night.efficiency", "label": "Sleep efficiency", "display": "91%", "value": 91.0, "unit": "%",
                      "value_kind": "number", "baseline": 84.0, "usual": "usual 84%", "z": 2.7, "direction": "up", "good": true,
                      "reasons": ["great recovery"]}]},
          {"kind": "week", "fallback": "A steady week.", "week_start": "2026-12-04", "week_end": "2026-12-10",
           "headline": "A steady week.", "sentences": ["You slept 7 h 08 min a night on average, in line with your usual."]},
          {"kind": "tags", "fallback": "Tags: Caffeine", "night_tags": [],
           "tags": [{"label": "Caffeine", "code": "tag_generic_caffeine", "time": "14:00"}]},
          {"kind": "workouts", "fallback": "Workouts: Cycling",
           "items": [{"label": "Cycling", "intensity": "hard", "start_time": "2026-12-10T17:30:00", "end_time": "2026-12-10T18:35:00",
                      "time": "17:30", "minutes": 65.0, "calories": 780.0, "distance_m": 9100.0,
                      "display": "Hard · 1h 5m · 780 kcal · 9.1 km", "value_kind": "duration"}]},
          {"kind": "from_a_newer_server", "fallback": "A section this app does not know yet."}]}
        """
    }
}

/// Whether the scripted dashboard answers.
final class ScriptedNetwork: @unchecked Sendable {
    private let lock = NSLock()
    private var on = true
    var isOn: Bool { lock.withLock { on } }
    func turnOff() { lock.withLock { on = false } }
}

/// A dashboard token's store in memory. The owner is never asked: they pass, or with `refuses` never do.
final class MemoryDashboardTokens: DashboardTokenStore, @unchecked Sendable {
    struct Refused: Error {}

    private let lock = NSLock()
    private var kept: (token: DashboardToken, connection: DashboardConnection)?
    private let refuses: Bool

    init() { refuses = false }
    init(_ token: DashboardToken, for connection: DashboardConnection, refuses: Bool = false) {
        kept = (token, connection)
        self.refuses = refuses
    }

    private func token(for connection: DashboardConnection) -> DashboardToken? {
        lock.withLock {
            if kept?.connection != connection { kept = nil }
            return kept?.token
        }
    }

    func canStore() -> Bool { true }
    func hasToken(for connection: DashboardConnection) throws -> Bool { token(for: connection) != nil }
    func read(for connection: DashboardConnection) async throws -> DashboardToken? {
        if refuses { throw Refused() }
        return token(for: connection)
    }
    func store(_ token: DashboardToken, for connection: DashboardConnection, while isInForce: () -> Bool) throws {
        lock.withLock { if isInForce() { kept = (token, connection) } }
    }
    func deleteOthers(than connection: DashboardConnection) throws { _ = self.token(for: connection) }
}

/// The scripted parts, and the scripted server and bundle folder the screens use with them.
struct ScriptedFakes: Sendable {
    static let argument = "-scriptedFakes"
    static let serial = "RING0001"

    let parts: AppServices.Parts
    let ring: UIRing
    let server: UIServer
    let holding: BundleHolding
    /// Today over the scripted facade, with a token on the phone: locked at first, and any unlock succeeds. Some
    /// screenshots start otherwise (`ScriptedScreen`).
    let dashboard: DashboardModel
    let network = ScriptedNetwork()
    /// The screenshot this run plays to, if any.
    let screen: ScriptedScreen?
    /// The temporary directory everything is kept in.
    let root: String

    /// `root` must be a new directory; `clock` is the parts' clock (the app moves it with the phone's time);
    /// `run` starts the scripted driver's work (the app: a task).
    init(root: String, clock: SimClock, log: Log, screen: ScriptedScreen? = nil,
         run: @escaping @Sendable (@escaping @Sendable () async -> Void) -> Void) throws {
        self.root = root
        self.screen = screen
        let files = try DarwinFileStore(root: root + "/Ring")
        let keychain = MemoryKeychain()
        ring = UIRing(clock: clock, serial: Self.serial)
        server = UIServer(clock: clock)
        server.rings[Self.serial] = RingInfo(serial: Self.serial, state: "authorised", cutoverUtcMs: nil, resumeCursorMs: 0,
                                             recordsTotal: 0, keyEscrowed: false, keyFingerprint: nil, keyVerified: false,
                                             confirmedCopies: 0)
        server.backupLastOkMs = clock.nowMs()
        holding = BundleHolding(directory: URL(fileURLWithPath: root + "/PairingBundle", isDirectory: true),
                                backup: NoBackupExclusion())
        let tokens = screen == .noAccess || screen == .code ? MemoryDashboardTokens()
            : MemoryDashboardTokens(ScriptedDashboardServer.token, for: ScriptedDashboardServer.connection, refuses: screen == .locked)
        dashboard = DashboardModel(server: ScriptedDashboardServer(log: log, kinds: screen?.kinds, network: network, hasServer: screen != .noServer),
                                   tokens: tokens, clock: clock)
        var parts = AppServices.Parts(
            files: files, directory: files.root, keychain: KeychainStore(backend: keychain), accounts: keychain,
            identities: MemoryIdentities(), connections: NoConnections(), cipher: XorCipher(), digest: CryptoKitDigest(),
            clock: clock, zone: SystemTimeZone(), ids: SystemIDSource(), notifier: LoggedNotifier(log: log), log: log,
            appInfo: (app: "scripted", os: "scripted", model: "scripted"),
            central: BLECentral(driver: ScriptedRingDriver(ring: ring, run: run)), runTime: { _ in {} })
        parts.keyedProbeReply = .refused   // the scripted ring's reply to a keyed probe (as J3 would measure it)
        self.parts = parts
    }

    /// The screens over `services`, which must have been made from these parts: the app has one AppServices,
    /// and with `-scriptedFakes` it is this one.
    func screens(services: AppServices, pkcs12: PKCS12Importing) -> AppScreens {
        precondition(services.parts.central === parts.central, "-scriptedFakes: the app's services were made from other parts")
        return AppScreens(services: services, dashboard: dashboard, pkcs12: pkcs12, holding: holding, cleaner: BundleFileCleaner(inboxDirectories: []),
                          server: server)
    }
}
#endif
