// LIVE-1: gestures from the ring's live accelerometer (~50 Hz, x/y/z only, no gyroscope). Pure: no UIKit, no I/O.
//
// The stream is cut into motions: a motion starts when the movement (the sample minus a slow gravity estimate) passes
// 0.15 g and ends after 240 ms below it. Each motion is then, in this order: a taught gesture when its DTW distance to
// one of the gesture's recordings is within the gesture's threshold (the closest one wins); a double tap (two spikes
// over 1 g, 80-450 ms apart); a wave (at least four swings over ±0.3 g on its main axis); a flick (one spike over 1.5 g
// in a short motion). A snap is not told from a tap, and letters drawn in the air need a gyroscope.
//
// shortcut: the built-in thresholds are from the literature, not from a Ring 5; tune them from the owner's first sessions.

import Foundation
import RingCore

public typealias Vec3 = SIMD3<Double>

/// A gesture the owner taught by example: its recordings (normalised, `Gestures.points` long) and the DTW distance up to
/// which a motion matches it.
public struct GestureTemplate: Codable, Equatable, Sendable {
    public var name: String
    public var recordings: [[Vec3]]
    public var threshold: Double
}

public struct GestureDetection: Equatable, Sendable {
    public var name: String
    /// For a taught gesture, 0.5 (at its threshold) to 1 (identical); nil for a built-in one.
    public var confidence: Double?
}

public enum Gestures {
    public static let wave = "Wave", flick = "Flick", doubleTap = "Double tap"
    public static let builtIn = [wave, flick, doubleTap]
    /// Recordings a taught gesture takes.
    public static let recordings = 3
    static let points = 32

    /// Per-axis mean removed (gravity is near constant over one motion), divided by the RMS (a bigger or smaller
    /// version still matches), resampled to `points` (a faster or slower one too).
    static func normalised(_ motion: [Vec3]) -> [Vec3] {
        guard motion.count > 1 else { return [Vec3](repeating: .zero, count: points) }
        let mean = motion.reduce(Vec3.zero, +) / Double(motion.count)
        let centred = motion.map { $0 - mean }
        let rms = (centred.map { ($0 * $0).sum() }.reduce(0, +) / Double(centred.count)).squareRoot()
        let scaled = rms > 1e-9 ? centred.map { $0 / rms } : centred
        return (0 ..< points).map { i in
            let at = Double(i) * Double(scaled.count - 1) / Double(points - 1)
            let low = Int(at), high = min(low + 1, scaled.count - 1), f = at - Double(low)
            return scaled[low] * (1 - f) + scaled[high] * f
        }
    }

    /// Dynamic time warping, Euclidean steps, a band of a quarter of the length; divided by the two lengths' sum.
    static func dtw(_ a: [Vec3], _ b: [Vec3]) -> Double {
        let n = a.count, m = b.count
        guard n > 0, m > 0 else { return .infinity }
        let band = max(abs(n - m), max(n, m) / 4)
        var previous = [Double](repeating: .infinity, count: m + 1)
        previous[0] = 0
        for i in 1 ... n {
            var row = [Double](repeating: .infinity, count: m + 1)
            for j in max(1, i - band) ... min(m, i + band) {
                let d = a[i - 1] - b[j - 1]
                row[j] = (d * d).sum().squareRoot() + min(previous[j], row[j - 1], previous[j - 1])
            }
            previous = row
        }
        return previous[m] / Double(n + m)
    }

    /// A taught gesture from its raw recordings: the threshold is 1.5 times the widest distance between two of them.
    /// shortcut: bounds 0.15...0.6 chosen on synthetic motions; widen if real gestures are missed.
    public static func template(name: String, recordings raw: [[Vec3]]) -> GestureTemplate {
        let recordings = raw.map(normalised)
        var widest = 0.0
        for i in recordings.indices { for j in recordings.indices where j > i { widest = max(widest, dtw(recordings[i], recordings[j])) } }
        return GestureTemplate(name: name, recordings: recordings, threshold: min(max(widest * 1.5, 0.15), 0.6))
    }

    /// The closest taught gesture within its threshold, with its confidence.
    static func match(_ motion: [Vec3], _ templates: [GestureTemplate]) -> GestureDetection? {
        let query = normalised(motion)
        var best: (name: String, ratio: Double)?
        for template in templates {
            let distance = template.recordings.map { dtw(query, $0) }.min() ?? .infinity
            let ratio = distance / template.threshold
            if ratio <= 1, ratio < (best?.ratio ?? .infinity) { best = (template.name, ratio) }
        }
        return best.map { GestureDetection(name: $0.name, confidence: 1 - $0.ratio / 2) }
    }

    /// A built-in gesture in one motion (in g, gravity included), or nil.
    static func builtInGesture(_ motion: [Vec3], dynamic: [Vec3]) -> String? {
        let magnitude = dynamic.map { ($0 * $0).sum().squareRoot() }
        var spikes: [(at: Int, peak: Double)] = []
        for (i, value) in magnitude.enumerated() where value > 1.0 {
            if let last = spikes.last, i - last.at < 4 {   // the same spike (80 ms at 50 Hz)
                if value > last.peak { spikes[spikes.count - 1] = (i, value) }
            } else {
                spikes.append((i, value))
            }
        }
        if spikes.count == 2, (4 ... 22).contains(spikes[1].at - spikes[0].at) { return doubleTap }
        let mean = motion.reduce(Vec3.zero, +) / Double(max(motion.count, 1))
        let centred = motion.map { $0 - mean }
        let spread = centred.reduce(Vec3.zero) { $0 + $1 * $1 }
        let axis = spread.x >= spread.y && spread.x >= spread.z ? 0 : (spread.y >= spread.z ? 1 : 2)
        var swings = 0, side = 0
        for value in centred.map({ $0[axis] }) {
            let now = value > 0.3 ? 1 : (value < -0.3 ? -1 : 0)
            if now != 0, now != side {
                if side != 0 { swings += 1 }
                side = now
            }
        }
        if swings >= 4 { return wave }
        if spikes.count == 1, spikes[0].peak > 1.5, motion.count <= 30 { return flick }
        return nil
    }
}

/// Feeds samples in, gets gestures out. Teaching: the next `Gestures.recordings` motions become a template.
public struct MotionRecognizer: Sendable {
    public private(set) var templates: [GestureTemplate]
    /// The gesture being taught and its recordings so far.
    public private(set) var teaching: (name: String, recorded: [[Vec3]])?
    private var gravity: Vec3?
    private var motion: [Vec3] = []
    private var dynamic: [Vec3] = []
    private var quiet = 0

    static let start = 0.15, quietSamples = 12, shortest = 3, longest = 200

    public init(templates: [GestureTemplate] = []) {
        self.templates = templates
    }

    public mutating func teach(_ name: String) { teaching = (name, []) }
    public mutating func cancelTeaching() { teaching = nil }
    public mutating func forget(_ name: String) { templates.removeAll { $0.name == name } }

    public enum Output: Equatable, Sendable {
        case detected(GestureDetection)
        /// A motion was recorded for the gesture being taught: how many it has now.
        case recorded(Int)
        /// The gesture being taught is complete and in `templates`.
        case taught(GestureTemplate)
    }

    /// One sample, in raw counts (about 1000 per g).
    public mutating func add(_ sample: AcmSample) -> Output? {
        let g = Vec3(Double(sample.x), Double(sample.y), Double(sample.z)) / 1000
        let gravity = self.gravity ?? g
        let moving = ((g - gravity) * (g - gravity)).sum().squareRoot() > Self.start
        // Followed only while still (~1 s time constant at 50 Hz), so a motion does not drag it along.
        if !moving { self.gravity = gravity + (g - gravity) * 0.02 }
        if motion.isEmpty, !moving { return nil }
        motion.append(g)
        dynamic.append(g - gravity)
        quiet = moving ? 0 : quiet + 1
        if motion.count >= Self.longest {   // too long for a gesture: the hand turned, gravity moved
            (motion, dynamic, quiet, self.gravity) = ([], [], 0, g)
            return nil
        }
        guard quiet >= Self.quietSamples else { return nil }
        let done = Array(motion.dropLast(quiet)), doneDynamic = Array(dynamic.dropLast(quiet))
        (motion, dynamic, quiet) = ([], [], 0)
        return finish(done, doneDynamic)
    }

    private mutating func finish(_ done: [Vec3], _ doneDynamic: [Vec3]) -> Output? {
        let shaped = done.count >= Self.shortest   // a shape needs a few samples; a tap or a flick may be one
        if var t = teaching {
            guard shaped else { return nil }
            t.recorded.append(done)
            guard t.recorded.count >= Gestures.recordings else {
                teaching = t
                return .recorded(t.recorded.count)
            }
            teaching = nil
            let template = Gestures.template(name: t.name, recordings: t.recorded)
            templates.removeAll { $0.name == t.name }
            templates.append(template)
            return .taught(template)
        }
        if shaped, let taught = Gestures.match(done, templates) { return .detected(taught) }
        return Gestures.builtInGesture(done, dynamic: doneDynamic).map { .detected(GestureDetection(name: $0, confidence: nil)) }
    }
}

/// The taught gestures on the phone (the app's own storage, never uploaded).
public struct GestureStore: Sendable {
    static let directory = "Gestures"
    static let path = "Gestures/templates.json"
    /// Where a file that cannot be decoded is moved before anything is saved over it: the first free
    /// `templates.unreadable-N.json`, so an earlier one is never overwritten (audit 5ac69fe3, N6).
    static func unreadableName(_ n: Int) -> String { "templates.unreadable-\(n).json" }
    let files: FileStore

    public init(files: FileStore) { self.files = files }

    public struct Loaded: Equatable, Sendable {
        public var templates: [GestureTemplate]
        /// What to tell the owner, when the file could not be read.
        public var problem: String?
        /// False when saving would overwrite gestures that could not be read: nothing is saved in this run.
        public var canSave: Bool
    }

    /// The saved gestures. A file that does not decode is moved aside first, so the next save cannot lose it; a file
    /// that cannot be read (or moved) blocks saving for this run.
    public func load() -> Loaded {
        let bytes: [UInt8]?
        do {
            bytes = try files.read(Self.path)
        } catch {
            return Loaded(templates: [], problem: "Your taught gestures could not be read just now. New ones are not saved until the app is opened again.", canSave: false)
        }
        guard let bytes else { return Loaded(templates: [], problem: nil, canSave: true) }
        if let templates = try? JSONDecoder().decode([GestureTemplate].self, from: Data(bytes)) {
            return Loaded(templates: templates, problem: nil, canSave: true)
        }
        do {
            let taken = Set(try files.list(Self.directory))
            let name = (1...).lazy.map(Self.unreadableName).first { !taken.contains($0) }!
            try files.rename(Self.path, Self.directory + "/" + name)
        } catch {
            return Loaded(templates: [], problem: "Your taught gestures could not be read. New ones are not saved, so the old file is not overwritten.", canSave: false)
        }
        do {
            try files.syncDirectory(Self.directory)   // the move is durable before a save can replace the file
        } catch {
            return Loaded(templates: [], problem: "Your taught gestures could not be read. Their file was moved aside and kept; new ones are not saved until the app is opened again.", canSave: false)
        }
        return Loaded(templates: [], problem: "Your taught gestures could not be read. Their file is kept aside on this phone; teach them again.", canSave: true)
    }

    public func save(_ templates: [GestureTemplate]) throws {
        try files.writeDurably(Self.path, Array(try JSONEncoder().encode(templates)))
    }
}
