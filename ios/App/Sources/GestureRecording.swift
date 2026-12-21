// GEST-1: the labelled motion recording the gestures are tuned on: its steps, its file on the phone and the body the
// server takes (backend/src/ring/recordings.py checks the same form). Pure but for the FileStore. Raw samples, their
// labels, gap and cue positions only: no heart rate, no ring serial, no name, no time of day.

import Foundation
import RingCore

/// What a step records: ten of one gesture, each on a cue, or a minute of ordinary movement that is none.
public enum GestureLabel: String, Codable, CaseIterable, Sendable {
    case wave, flick, doubleTap = "double_tap", twist, clap, doubleClap = "double_clap", snap, doubleSnap = "double_snap"
    case typing, walking, resting

    public var isGesture: Bool { ![.typing, .walking, .resting].contains(self) }

    public var title: String {
        switch self {
        case .wave: return "Wave"
        case .flick: return "Flick"
        case .doubleTap: return "Double tap"
        case .twist: return "Twist"
        case .clap: return "Clap"
        case .doubleClap: return "Double clap"
        case .snap: return "Snap"
        case .doubleSnap: return "Double snap"
        case .typing: return "Typing"
        case .walking: return "Walking"
        case .resting: return "Resting"
        }
    }

    /// What to do, on each cue for a gesture and throughout for a movement.
    public var prompt: String {
        switch self {
        case .wave: return "Wave your ring hand from side to side."
        case .flick: return "Flick your ring hand once, quickly."
        case .doubleTap: return "Tap a table twice with the ring finger."
        case .twist: return "Twist your wrist and back, as if turning a key."
        case .clap: return "Clap once."
        case .doubleClap: return "Clap twice, quickly."
        case .snap: return "Snap the fingers of your ring hand once."
        case .doubleSnap: return "Snap the fingers of your ring hand twice, quickly."
        case .typing: return "Type on a computer, or scroll and tap on this screen, as you usually would."
        case .walking: return "Walk around at your usual pace."
        case .resting: return "Sit and rest your ring hand."
        }
    }

    /// Where the phone goes: the cue's buzz must not reach the ring, and a walk must keep the link and the screen.
    public var phonePlace: String {
        switch self {
        case .wave, .flick, .twist, .snap, .doubleSnap, .resting:
            return "Keep the phone out of your ring hand: hold it in the other hand, or lay it where you can see it."
        case .doubleTap: return "Hold the phone in your other hand, not on the table you tap."
        case .clap, .doubleClap: return "You need both hands: lay the phone down where you can see it, not on your lap."
        case .typing: return "Use the phone or a keyboard as you normally do, with this screen open. The phone does not buzz."
        case .walking: return "Carry the phone in your other hand with the screen on. Don't lock it or put it in a pocket."
        }
    }

    /// The samples of a complete step, and the positions of its cues. Paced by the stream itself (~49 samples a second),
    /// so a cue's position is exact and a stream that stalls gives no cue.
    static let second = 49
    static let cues = 10
    static let lead = 3 * second, spacing = 4 * second
    var length: Int { isGesture ? Self.lead + Self.cues * Self.spacing : 60 * Self.second }
    var cuePositions: [Int] { isGesture ? (0 ..< Self.cues).map { Self.lead + $0 * Self.spacing } : [] }
}

/// One complete step. The server refuses any other field.
public struct GestureStep: Codable, Equatable, Sendable {
    public var label: GestureLabel
    /// Samples a second, as they arrived over the step.
    public var rate: Double
    /// Raw counts [x, y, z], about 1000 per g.
    public var samples: [[Int16]]
    /// The positions in `samples` of the first sample after a jump of the ring's sequence number.
    public var gaps: [Int]
    public var cues: [Int]

    enum CodingKeys: String, CodingKey { case label, rate = "rate_hz", samples, gaps, cues }
}

/// The finished steps on the phone, beside the taught gestures and protected as they are (DarwinFileStore), until they
/// are sent or deleted. The file is the request's body.
struct GestureRecordingStore: Sendable {
    static let directory = "Gestures"
    static let path = "Gestures/recording.json"
    static let temporary = "Gestures/recording.json.tmp"
    let files: FileStore

    private struct Wire: Codable {
        var v = 1
        var steps: [GestureStep]
    }

    /// Sorted keys: the same steps always give the same bytes, so the server keeps a repeated send once.
    static func body(_ steps: [GestureStep]) throws -> [UInt8] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return Array(try encoder.encode(Wire(steps: steps)))
    }

    /// Throws when the file cannot be read now. One that does not decode is of no use to anyone: it is deleted.
    func load() throws -> [GestureStep] {
        guard let bytes = try files.read(Self.path) else { return [] }
        if let wire = try? JSONDecoder().decode(Wire.self, from: Data(bytes)), wire.v == 1 { return wire.steps }
        try delete()
        return []
    }

    /// By a temporary file, so that a crash while a step is saved keeps the steps before it.
    func save(_ steps: [GestureStep]) throws {
        try files.writeDurably(Self.temporary, try Self.body(steps))
        try files.rename(Self.temporary, Self.path)
        try files.syncDirectory(Self.directory)
    }

    func delete() throws {
        try files.remove(Self.temporary)
        try files.remove(Self.path)
        try files.syncDirectory(Self.directory)
    }
}
