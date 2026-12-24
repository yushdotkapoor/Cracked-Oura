// METRICS-1: the Ring tab's "Sensors" card: steps, blood oxygen and workout heart rate as the ring last reported them,
// and the owner's buttons to switch each. Platform independent and tested on Linux; SensorsCard (OuraRingApp.swift)
// draws `rows`.
//
// The state shown is only ever what the ring said (state.json, from a sync's reads or a switch's read-back), never what was
// asked for. `tap` is the app's one way to switch a sensor: it sends one switch, and nothing repeats it.

import Foundation
import RingCore

public final class SensorsModel: @unchecked Sendable {
    public struct Row: Equatable, Sendable {
        public let sensor: RingSensor
        public let title: String
        /// "On, reported Dec 24, 2026 at 8:00 AM."
        public let state: String
        /// The buttons: the other state, or both while the ring's is not known. True: "Turn on".
        public let offers: [Bool]
        /// The switch under way, or what came of the last one.
        public let note: String?
    }

    static let costText = "Turning one on may use more ring battery. Oura says blood oxygen can cost up to two days per charge on a Ring 4. "
        + "Nobody has published a figure for your Ring 5."
    static let askingText = "Asking the ring…"

    private let state: StateStore
    private let time: @Sendable (UInt64) -> String
    private let change: @Sendable (RingSensor, Bool) async -> SensorSwitch
    private let lock = NSLock()
    private var asking: RingSensor?
    /// With the time of the state it was written beside: dropped once the ring reported again.
    private var notes: [RingSensor: (atMs: UInt64?, text: String)] = [:]
    private var changed: @Sendable () -> Void = {}

    /// `change` is `AppServices.switchSensor`.
    public init(state: StateStore, change: @escaping @Sendable (RingSensor, Bool) async -> SensorSwitch,
                time: @escaping @Sendable (UInt64) -> String = StatusModel.phoneTime) {
        self.state = state
        self.change = change
        self.time = time
    }

    public func onChange(_ body: @escaping @Sendable () -> Void) { lock.withLock { changed = body } }

    private func notify() { lock.withLock { changed }() }

    /// The paired ring's, the one `AppServices.switchSensor` switches: the first by serial.
    private func ring() -> RingState? {
        (try? state.read()).flatMap { state in state.rings.keys.sorted().first.flatMap { state.rings[$0] } }
    }

    /// True while a sensor is being switched: every button waits.
    public var isAsking: Bool { lock.withLock { asking != nil } }

    /// A row for each sensor; none while no ring is paired.
    public var rows: [Row] {
        guard let ring = ring() else { return [] }
        let (asking, notes) = lock.withLock { (self.asking, self.notes) }
        return RingSensor.allCases.map { sensor in
            let said = ring.sensors?[sensor.rawValue] ?? SensorState()
            let note = notes[sensor].flatMap { $0.atMs == said.atMs ? $0.text : nil }
            return Row(sensor: sensor, title: Self.title(sensor), state: Self.text(said, time: time),
                       offers: said.mode == 0 ? [true] : said.mode == 1 ? [false] : [true, false],
                       note: asking == sensor ? Self.askingText : note)
        }
    }

    /// The owner's tap. Nothing while another switch is under way. Returns once the ring was asked and the state read
    /// back, or could not be.
    public func tap(_ sensor: RingSensor, on: Bool) async {
        let free: Bool = lock.withLock {
            guard asking == nil else { return false }
            asking = sensor
            notes[sensor] = nil
            return true
        }
        guard free else { return }
        notify()
        let did = await change(sensor, on)
        let atMs = ring()?.sensors?[sensor.rawValue]?.atMs
        lock.withLock {
            asking = nil
            notes[sensor] = (atMs, Self.outcome(did))
        }
        notify()
    }

    static func title(_ sensor: RingSensor) -> String {
        switch sensor {
        case .steps: return "Steps"
        case .bloodOxygen: return "Blood oxygen"
        case .workoutHeartRate: return "Workout heart rate"
        }
    }

    static let notSupportedText = "The ring says it does not support this."

    static func text(_ said: SensorState, time: (UInt64) -> String) -> String {
        let notSupported = said.ack == "1" && said.mode != 1
        guard let mode = said.mode, let atMs = said.atMs else { return notSupported ? "Not supported by this ring." : "Not read yet." }
        let word = mode == 0 ? "Off" : mode == 1 ? "On" : "Unknown: the ring reported a mode this app does not know"
        return "\(word), reported \(time(atMs))." + (notSupported ? " " + notSupportedText : "")
    }

    /// What came of a tap: the read-back first, then why it is not what was asked for.
    static func outcome(_ did: SensorSwitch) -> String {
        guard did.sent else { return notSent(did.end) + " Nothing was changed." }
        if did.readBack?.mode == (did.on ? 1 : 0) { return "Done: the ring reports it is \(did.on ? "on" : "off")." }
        let why: String?
        switch did.ack {
        case .status(0)?: why = nil
        case .status(1)?: why = notSupportedText
        case .status(2)?: why = "The ring says this is not available now."
        case .status(3)?: why = "The ring says it is not on your finger. Put it on, then try again."
        case .status(5)?: why = "The ring says its battery is too low. Charge it, then try again."
        case .status?, .refused?: why = "The ring refused, for a reason this app does not know."
        case SensorAck.none?, nil: why = did.readBack == .lost ? nil : "The ring did not answer."
        }
        if did.readBack?.mode != nil { return why ?? "The ring accepted this, but did not change." }
        let unread = did.readBack == .lost ? "The link to the ring was lost before the app could check the change."
            : "The ring did not say whether it changed."
        return (why.map { $0 + " " } ?? "") + unread + " The next sync reads it again."
    }

    private static func notSent(_ end: LiveEnd) -> String {
        switch end {
        case .busy, .sync, .wizard: return "A sync or ring setup is using the ring. Try again when it is done."
        case .latched: return "Ring sync is stopped. Clear the stop on this page first."
        case .noRing: return "This ring's key is not on this phone."
        case .connectFailed, .linkLost: return "The ring could not be reached. Put it near this phone, then try again."
        case .stopped: return "The app was left before the ring was asked."
        case .authFailed, .refused: return "The ring did not accept this phone."
        default: return "The app could not ask the ring."
        }
    }
}
