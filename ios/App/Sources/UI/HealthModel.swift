// HEALTH-1: the Ring tab's "Apple Health" card. After the owner's tap on Connect the app reads their daily steps and
// workouts and sends them to their own server, then again when it comes to the front, at most every 15 minutes. Platform
// independent and tested on Linux; HealthKitReader.swift is the thin part that asks HealthKit, and HealthCard
// (OuraRingApp.swift) draws this.
//
// It knows neither state.json, the uploader nor the ring's gate, as "Send sync log" does not: nothing here can delay, fail
// or latch a ring sync. What was read is only ever in memory, for one send; the file holds whether the owner connected and
// when the last send was. No line it logs holds a value, a day or how much there was.
//
// iOS never says that reading was refused: Health then returns nothing, as when there is nothing. So an empty answer sends
// nothing (the server's rows stay), and the text says where to look, never that access was refused.

import Foundation
import RingCore

/// A workout as Health holds it.
public struct HealthWorkout: Equatable, Sendable {
    public var id: UUID
    /// `HKWorkoutActivityType`'s raw value.
    public var type: UInt
    public var start: Date
    public var end: Date
    /// Where it was recorded, when Health says.
    public var zone: TimeZone?
    public var kilocalories: Double?
    public var metres: Double?

    public init(id: UUID, type: UInt, start: Date, end: Date, zone: TimeZone? = nil, kilocalories: Double? = nil, metres: Double? = nil) {
        (self.id, self.type, self.start, self.end) = (id, type, start, end)
        (self.zone, self.kilocalories, self.metres) = (zone, kilocalories, metres)
    }
}

public enum HealthReadError: Error {
    /// Health data cannot be read while the phone is locked.
    case locked
    case failed
}

/// HealthKit, as far as this app uses it: step count and workouts, read only.
public protocol HealthReading: Sendable {
    /// False on a device without Health data.
    var isAvailable: Bool { get }
    /// Apple's own sheet, where the owner chooses what may be read. Returns also when they allow nothing.
    func ask() async throws
    /// The steps of each day with any, from `start` (a local midnight) in steps of one calendar day; `from` and `to` bound the day.
    func steps(from start: Date, to end: Date) async throws -> [(from: Date, to: Date, count: Double)]
    /// The workouts that start in the interval.
    func workouts(from start: Date, to end: Date) async throws -> [HealthWorkout]
}

public final class HealthModel: @unchecked Sendable {
    public struct Card: Equatable, Sendable {
        /// What is read, and where it goes.
        public let what: String
        public let lastSent: String?
        /// What came of the last tap or send.
        public let note: String?
        public let isConnected: Bool
        /// A tap or a send is under way: Connect waits.
        public let isBusy: Bool
    }

    static let path = "Health/health.json"
    static let intervalMs: UInt64 = 15 * 60_000
    static let firstDays = 90, laterDays = 14
    /// The server's limits (backend/src/health.py). What it would refuse is left out, or one odd entry in Health would
    /// stop every send.
    static let maxWorkouts = 2000, maxSteps = 1_000_000, maxAmount = 1_000_000, maxSeconds = 172_800

    static let whatText = "Reads your steps and workouts from Apple Health and sends them to your own server. It reads nothing else and writes "
        + "nothing to Health."
    static let whereText = "To see what this app may read, open the Health app, tap your picture, then Apps, then Cracked Oura."
    static let nothingText = "Health returned no steps and no workouts, so nothing was sent. " + whereText
    static let noStepsText = "Health returned workouts but no steps. " + whereText
    static let lockedText = "Health cannot be read while the phone is locked. The app tries again when you open it."
    static let stoppedText = "Stopped. What was sent before stays on your server until you delete it there (docs/setup.md)."
    static let notSavedText = "This could not be saved on the phone, so nothing was changed. Try again."
    static let laterText = " The app tries again when you open it, at most every 15 minutes."

    /// What the file holds. No file: not connected.
    private struct Saved: Codable { var sentMs: UInt64? }

    private let reader: HealthReading?
    private let files: FileStore
    private let clock: RingClock
    private let zone: @Sendable () -> TimeZone
    private let send: @Sendable ([UInt8]) async -> String?
    private let log: Log
    private let time: @Sendable (UInt64) -> String
    private let lock = NSLock()
    private var busy = false
    private var note: String?
    /// The last read or send that was started, sent or not.
    private var triedMs: UInt64?
    /// Counts Stop taps: a send that was running when the owner stopped neither goes out nor counts.
    private var stops = 0
    private var changed: @Sendable () -> Void = {}

    /// `reader`: nil where there is no HealthKit (the scripted screens). `send` returns what to tell the owner, nil once the
    /// server has it (`sending`).
    init(reader: HealthReading?, files: FileStore, clock: RingClock, log: Log, zone: @escaping @Sendable () -> TimeZone = { .autoupdatingCurrent },
         time: @escaping @Sendable (UInt64) -> String = StatusModel.phoneTime, send: @escaping @Sendable ([UInt8]) async -> String?) {
        (self.reader, self.files, self.clock, self.log) = (reader, files, clock, log)
        (self.zone, self.time, self.send) = (zone, time, send)
    }

    public func onChange(_ body: @escaping @Sendable () -> Void) { lock.withLock { changed = body } }
    private func notify() { lock.withLock { changed }() }

    /// nil: no card.
    public var card: Card? {
        guard let reader, reader.isAvailable else { return nil }
        let saved = saved()
        let (note, busy) = lock.withLock { (self.note, self.busy) }
        return Card(what: Self.whatText,
                    lastSent: saved.map { $0.sentMs.map { "Last sent \(time($0))." } ?? "Nothing sent yet." },
                    note: note, isConnected: saved != nil, isBusy: busy)
    }

    // MARK: The owner's taps, and the front

    /// The one way to connect: Apple's sheet, then the first send. Nothing asks or reads before this tap.
    public func connect() async {
        guard let reader, reader.isAvailable, saved() == nil, begin() else { return }
        do {
            try await reader.ask()
        } catch {
            log.note("upload", "health: the permission sheet failed")
            return end("Apple Health could not be asked. Try again.")
        }
        guard save(Saved()) else { return end(Self.notSavedText) }
        notify()
        end(await sendNow(reader))
    }

    /// Stops at once: a send under way does not go out, or no longer counts.
    public func stop() {
        do {
            // One step: a send that ends between the removal and the count would write the file again.
            try lock.withLock {
                if try files.read(Self.path) != nil { try files.remove(Self.path) }
                stops += 1
                triedMs = nil
                note = Self.stoppedText
            }
        } catch {
            lock.withLock { note = Self.notSavedText }
        }
        notify()
    }

    /// The app came to the front. Returns once done; the caller runs it in a task of its own.
    public func cameToFront() async {
        guard let reader, reader.isAvailable, let saved = saved(), isDue(saved), begin() else { return }
        end(await sendNow(reader))
    }

    private func isDue(_ saved: Saved) -> Bool {
        let now = clock.nowMs()
        // A time after now: the phone's clock was set back.
        return [saved.sentMs, lock.withLock { triedMs }].allSatisfy { last in last.map { now < $0 || now - $0 >= Self.intervalMs } ?? true }
    }

    private func begin() -> Bool {
        let free: Bool = lock.withLock {
            guard !busy else { return false }
            busy = true
            return true
        }
        if free { notify() }
        return free
    }

    private func end(_ text: String?) {
        lock.withLock {
            busy = false
            if note != Self.stoppedText || saved() != nil { note = text }
        }
        notify()
    }

    // MARK: One read and send

    /// What to tell the owner; nil when all went well.
    private func sendNow(_ reader: HealthReading) async -> String? {
        let now = clock.nowMs()
        let stopped = lock.withLock {
            triedMs = now
            return stops
        }
        guard let saved = saved() else { return nil }
        let window = Window(nowMs: now, sentMs: saved.sentMs, zone: zone())
        let body: [UInt8]
        let noSteps: Bool
        do {
            let steps = window.steps(try await reader.steps(from: window.start, to: window.end))
            // A day more on each side: a workout's own zone can put it on another day than the phone's.
            let workouts = window.workouts(try await reader.workouts(from: window.start.addingTimeInterval(-86_400), to: window.end.addingTimeInterval(86_400)))
            guard !steps.isEmpty || !workouts.isEmpty else { return Self.nothingText }
            noSteps = steps.isEmpty
            body = try window.body(steps: steps, workouts: workouts)
        } catch HealthReadError.locked {
            return Self.lockedText
        } catch {
            log.note("upload", "health: the read failed")
            return "Apple Health could not be read." + Self.laterText
        }
        guard lock.withLock({ stops == stopped }) else { return nil }
        if let problem = await send(body) { return problem }
        let kept: Bool = lock.withLock {
            guard stops == stopped else { return true }
            return save(Saved(sentMs: now))
        }
        return !kept ? "Sent, but the time could not be saved on the phone." : noSteps ? Self.noStepsText : nil
    }

    private func saved() -> Saved? {
        (try? files.read(Self.path)).flatMap { $0 }.flatMap { try? JSONDecoder().decode(Saved.self, from: Data($0)) }
    }

    private func save(_ saved: Saved) -> Bool {
        do {
            try files.writeDurably(Self.path, Array(try JSONEncoder().encode(saved)))
            return true
        } catch {
            return false
        }
    }

    // MARK: The window

    /// The calendar days one send covers, the phone's today last. A send replaces them on the server.
    struct Window {
        let calendar: Calendar
        /// The first day's midnight, and the midnight after the last.
        let start: Date, end: Date
        let first: String, last: String

        init(nowMs: UInt64, sentMs: UInt64?, zone: TimeZone) {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            self.calendar = calendar
            let today = calendar.startOfDay(for: Date(timeIntervalSince1970: Double(nowMs) / 1000))
            var days = HealthModel.firstDays
            if let sentMs {
                // The days since the last send too, so that a long pause leaves no gap.
                let sent = calendar.startOfDay(for: Date(timeIntervalSince1970: Double(sentMs) / 1000))
                let since = calendar.dateComponents([.day], from: sent, to: today).day ?? 0
                days = min(HealthModel.firstDays, HealthModel.laterDays + max(0, since))
            }
            start = calendar.date(byAdding: .day, value: 1 - days, to: today) ?? today
            end = calendar.date(byAdding: .day, value: 1, to: today) ?? today
            first = Self.day(start, calendar)
            last = Self.day(today, calendar)
        }

        static func day(_ date: Date, _ calendar: Calendar) -> String {
            let c = calendar.dateComponents([.year, .month, .day], from: date)
            return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
        }

        struct Steps: Encodable, Equatable { var day: String, count: Int }

        struct Workout: Encodable, Equatable {
            var id: String, type: String, start: String, seconds: Int, kcal: Int?, m: Int?
        }

        private struct Body: Encodable {
            var v = 1
            let first: String, last: String
            let steps: [Steps]?, workouts: [Workout]
        }

        func steps(_ found: [(from: Date, to: Date, count: Double)]) -> [Steps] {
            var days: [String: Int] = [:]
            for item in found where item.count.isFinite && item.count >= 0 {
                // By its middle: the day a clock change falls on has 23 or 25 hours.
                let day = Self.day(Date(timeIntervalSince1970: (item.from.timeIntervalSince1970 + item.to.timeIntervalSince1970) / 2), calendar)
                guard first <= day, day <= last else { continue }
                days[day] = min(HealthModel.maxSteps, (days[day] ?? 0) + Int(min(item.count, Double(HealthModel.maxSteps)).rounded()))
            }
            return days.keys.sorted().map { Steps(day: $0, count: days[$0] ?? 0) }
        }

        /// The newest ones, at their own local time.
        func workouts(_ found: [HealthWorkout]) -> [Workout] {
            var ids = Set<UUID>()
            let kept = found.sorted { $0.start < $1.start }.compactMap { item -> Workout? in
                let length = item.end.timeIntervalSince(item.start).rounded()
                guard length >= 1, length <= Double(HealthModel.maxSeconds), ids.insert(item.id).inserted else { return nil }
                var local = calendar
                if let zone = item.zone { local.timeZone = zone }
                let day = Self.day(item.start, local)
                guard first <= day, day <= last else { return nil }
                let c = local.dateComponents([.hour, .minute, .second], from: item.start)
                return Workout(id: item.id.uuidString.lowercased(), type: HealthModel.typeName(item.type),
                               start: day + String(format: "T%02d:%02d:%02d", c.hour ?? 0, c.minute ?? 0, c.second ?? 0),
                               seconds: Int(length), kcal: Self.amount(item.kilocalories), m: Self.amount(item.metres))
            }
            return Array(kept.suffix(HealthModel.maxWorkouts))
        }

        private static func amount(_ value: Double?) -> Int? {
            guard let value, value.isFinite, value >= 0, value <= Double(HealthModel.maxAmount) else { return nil }
            return Int(value.rounded())
        }

        /// No steps at all is left out, never sent as "none": it can mean that they may not be read. With steps, no workouts
        /// is sent as none, so that a deleted last one goes.
        func body(steps: [Steps], workouts: [Workout]) throws -> [UInt8] {
            Array(try JSONEncoder().encode(Body(first: first, last: last, steps: steps.isEmpty ? nil : steps, workouts: workouts)))
        }
    }

    // MARK: The server

    /// Sends one body to the server in force. nil: it has it.
    static func sending(credentials: CredentialStore, connections: ConnectionFactory, log: Log) -> @Sendable ([UInt8]) async -> String? {
        { body in
            let client: ServerClient?
            do {
                guard let current = try credentials.current() else { return "Connect this phone to your server first (Server screen)." }
                client = current.client(connections: connections)
            } catch CredentialError.incomplete {
                return "This phone's settings for your server are incomplete. Import a new pairing bundle on the Server screen."
            } catch {
                client = nil   // a Keychain that cannot be read now
            }
            switch await client?.sendHealth(body) ?? .noAnswer(.tls) {
            case .ok:
                log.note("upload", "health: sent")
                return nil
            case .refused(let error):
                let status = error.status ?? 0
                log.note("upload", "health: refused, status \(status)")
                return text(status: status, code: error.code)
            case .noAnswer(let failure):
                log.note("upload", "health: no answer (\(failure))")
                return "No answer from your server (\(failure))." + laterText
            }
        }
    }

    static func text(status: Int, code: String?) -> String {
        switch (status, code) {
        case (401, _), (403, _): return "Your server does not accept this phone's connection."
        case (404, _): return "Your server needs an update before it can take Apple Health's data."
        case (429, "byte_budget"): return "Your server has taken all the data it accepts today." + laterText
        case (429, _), (500, _), (503, _), (507, _): return "Your server could not take this just now." + laterText
        default: return "Your server did not take this (\(status)\(code.map { " " + ServerError.label($0) } ?? ""))."
        }
    }

    // MARK: The types

    /// The server's name of an `HKWorkoutActivityType`: what the case is called, as words.
    static func typeName(_ raw: UInt) -> String { typeNames[raw] ?? "workout" }

    /// HKWorkoutActivityType's raw values. 3000 is "other".
    private static let typeNames: [UInt: String] = {
        let first = """
            american_football archery australian_football badminton baseball basketball bowling boxing climbing cricket
            cross_training curling cycling dance dance_inspired_training elliptical equestrian_sports fencing fishing
            functional_strength_training golf gymnastics handball hiking hockey hunting lacrosse martial_arts mind_and_body
            mixed_metabolic_cardio_training paddle_sports play preparation_and_recovery racquetball rowing rugby running
            sailing skating_sports snow_sports soccer softball squash stair_climbing surfing_sports swimming table_tennis
            tennis track_and_field traditional_strength_training volleyball walking water_fitness water_polo water_sports
            wrestling yoga barre core_training cross_country_skiing downhill_skiing flexibility
            high_intensity_interval_training jump_rope kickboxing pilates snowboarding stairs step_training
            wheelchair_walk_pace wheelchair_run_pace tai_chi mixed_cardio hand_cycling disc_sports fitness_gaming
            cardio_dance social_dance pickleball cooldown
            """.split(whereSeparator: \.isWhitespace)
        var names = Dictionary(uniqueKeysWithValues: first.enumerated().map { (UInt($0.offset + 1), String($0.element)) })
        names[82] = "swim_bike_run"
        names[83] = "transition"
        names[84] = "underwater_diving"
        return names
    }()
}
