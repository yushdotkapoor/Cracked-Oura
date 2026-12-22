// LIVE-1: gestures from the ring's live accelerometer (~50 Hz, x/y/z only, no gyroscope). Pure: no UIKit, no I/O.
//
// The stream is cut into motions: a motion starts when a sample is 0.15 g off a slow gravity estimate and ends once the
// hand stays put for 240 ms, in whatever pose, which becomes the new rest; or it is cut at 4 s with no gesture (that is
// walking, typing or an arm swing; so is the motion straight after the cut, up to the next 240 ms still). Each motion is
// then, in this order: a taught gesture when its DTW distance to one of the gesture's recordings is within the gesture's
// threshold (the closest one wins), unless the motion is much smaller than they were, or the built-in rules below
// read it as something else than them (GEST-5); two knocks 160-450 ms apart (a double tap, clap or snap, by how much
// moves around and between them); a flick (one hard knock from rest); a wave (at least three swings, over 1.1 s); a twist (over
// and back). A knock jumps from one sample to the next, a swing takes several.
//
// GEST-2: the built-in thresholds come from the owner's labelled recording (ten of each gesture, a minute each of typing,
// walking and resting; the ring on the left hand). A single clap and a single snap are not told apart reliably, so they
// are not offered; most are refused as a flick. A twist is any big turn over and back, in daily movement too. Letters
// drawn in the air need a gyroscope.

import Foundation
import RingCore

public typealias Vec3 = SIMD3<Double>

/// A gesture the owner taught by example: its recordings (normalised, `Gestures.points` long) and the DTW distance up to
/// which a motion matches it.
///
/// GEST-5: `size` (g, `Gestures.size`) of the smallest recording, and the built-in gesture most of them are, if any. The
/// normalised recordings hold neither, so a gesture saved before has no `size` and matches as it did then, by its shape
/// alone, also in place of a built-in gesture.
public struct GestureTemplate: Codable, Equatable, Sendable {
    public var name: String
    public var recordings: [[Vec3]]
    public var threshold: Double
    public var size: Double?
    public var like: String?
}

public struct GestureDetection: Equatable, Sendable {
    public var name: String
    /// For a taught gesture, 0.5 (at its threshold) to 1 (identical); nil for a built-in one.
    public var confidence: Double?
}

public enum Gestures {
    public static let wave = "Wave", flick = "Flick", doubleTap = "Double tap", twist = "Twist"
    public static let doubleClap = "Double clap", doubleSnap = "Double snap"
    public static let builtIn = [wave, flick, doubleTap, twist, doubleClap, doubleSnap]
    /// Recordings a taught gesture takes.
    public static let recordings = 3
    static let points = 32

    /// The RMS of a motion about its mean, in g.
    static func size(_ motion: [Vec3]) -> Double {
        let mean = motion.reduce(Vec3.zero, +) / Double(motion.count)
        return (motion.map { (($0 - mean) * ($0 - mean)).sum() }.reduce(0, +) / Double(motion.count)).squareRoot()
    }

    /// Per-axis mean removed (gravity is near constant over one motion), divided by the RMS (a bigger or smaller
    /// version still matches), resampled to `points` (a faster or slower one too).
    static func normalised(_ motion: [Vec3]) -> [Vec3] {
        guard motion.count > 1 else { return [Vec3](repeating: .zero, count: points) }
        let mean = motion.reduce(Vec3.zero, +) / Double(motion.count)
        let centred = motion.map { $0 - mean }
        let rms = size(motion)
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
    /// `reads`: the built-in gesture each recording is, if any.
    /// shortcut: bounds 0.15...0.6 chosen on synthetic motions; widen if real gestures are missed.
    public static func template(name: String, recordings raw: [[Vec3]], reads: [String?] = []) -> GestureTemplate {
        let recordings = raw.map(normalised)
        var widest = 0.0
        for i in recordings.indices { for j in recordings.indices where j > i { widest = max(widest, dtw(recordings[i], recordings[j])) } }
        return GestureTemplate(name: name, recordings: recordings, threshold: min(max(widest * 1.5, 0.15), 0.6),
                               size: raw.map(size).min(), like: builtIn.first { name in reads.filter { $0 == name }.count * 2 > raw.count })
    }

    /// A motion under this part of a taught gesture's smallest recording is not it, nor is a recording under this part of
    /// the biggest one.
    static let smallest = 0.5

    /// The closest taught gesture within its threshold, with its confidence. `read`: the built-in gesture the motion is, if
    /// any; only a gesture taught as that one takes it, and one taught as none takes only a motion that is none. The
    /// normalised shape alone cannot tell: a wave would match a taught clap, a clap a taught flick.
    static func match(_ motion: [Vec3], _ templates: [GestureTemplate], read: String?) -> GestureDetection? {
        let query = normalised(motion), size = size(motion)
        var best: (name: String, ratio: Double)?
        for template in templates {
            if let least = template.size, size < least * smallest || read != template.like { continue }
            let distance = template.recordings.map { dtw(query, $0) }.min() ?? .infinity
            let ratio = distance / template.threshold
            if ratio <= 1, ratio < (best?.ratio ?? .infinity) { best = (template.name, ratio) }
        }
        return best.map { GestureDetection(name: $0.name, confidence: 1 - $0.ratio / 2) }
    }

    /// A step (|sample - the one before|) over this part of the motion's peak-to-peak range is a knock, not a swing.
    static let sharp = 0.6
    /// g: the step of each of two knocks, and of a single one.
    static let knockStep = 1.5, hardStep = 6.0
    /// Samples between two knocks (160-450 ms); steps closer than that are one knock.
    static let knockGap = 8 ... 22
    /// The shake (g) of two knocks: over the first two claps, over the second two snaps, else two taps.
    static let clapShake = 13.0, snapShake = 33.5
    /// g: a step this big shortly before a hard knock is a clap's or a snap's, not a flick's, which starts from rest.
    static let windUp = 1.05
    /// g, peak to peak, of a wave's or a twist's swings, and the samples over which three of them are a wave. A sloppy
    /// twist has three too, in at most 46 samples; the owner's waves took 62 or more. A shorter motion with four, or with
    /// three as big as `fullSwing`, is a brisk wave: nothing, never a twist.
    static let swing = 1.5, fullSwing = 2.0, waveLength = 54

    /// A built-in gesture in one motion (in g, gravity included), or nil. `before`: the sample before it.
    static func builtInGesture(_ motion: [Vec3], before: Vec3) -> String? {
        guard !motion.isEmpty else { return nil }
        let steps = zip([before] + motion, motion).map { (($1 - $0) * ($1 - $0)).sum().squareRoot() }
        let mean = motion.reduce(Vec3.zero, +) / Double(motion.count)
        let spread = motion.reduce(Vec3.zero) { $0 + ($1 - mean) * ($1 - mean) }
        let axis = spread.x >= spread.y && spread.x >= spread.z ? 0 : (spread.y >= spread.z ? 1 : 2)
        let main = ([before] + motion).map { $0[axis] }
        guard steps.max()! > sharp * (main.max()! - main.min()!) else {
            let count = swings(main, swing)
            if count >= 3, motion.count > waveLength { return wave }
            return 2 ... 3 ~= count && swings(main, fullSwing) < 3 ? twist : nil
        }
        var knocks: [(at: Int, step: Double)] = []
        for (i, step) in steps.enumerated() where step > knockStep {
            if let last = knocks.last, i - last.at < knockGap.lowerBound {
                if step > last.step { knocks[knocks.count - 1] = (i, step) }
            } else {
                knocks.append((i, step))
            }
        }
        guard let first = knocks.first, let last = knocks.last else { return nil }
        func sum(_ from: Int, _ to: Int) -> Double { from > to ? 0 : steps[max(0, from) ... min(to, steps.count - 1)].reduce(0, +) }
        if knocks.count > 1 {
            guard knockGap.contains(last.at - first.at) else { return nil }
            // How much moves around the knocks and between them: a finger rests between two taps, the hands swing
            // back between two claps, the fingers grind through two snaps.
            let shake = (sum(first.at - 6, last.at + 6) * sum(first.at + 3, last.at - 3)).squareRoot()
            if shake > snapShake { return doubleSnap }
            return knocks.count > 2 ? nil : (shake > clapShake ? doubleClap : doubleTap)
        }
        guard first.step > hardStep else { return nil }
        return steps[max(0, first.at - 9) ..< max(0, first.at - 2)].contains { $0 > windUp } ? nil : flick
    }

    /// How many times `values` goes at least `size` one way, then the other.
    static func swings(_ values: [Double], _ size: Double) -> Int {
        var low = values.first ?? 0, high = low, count = 0, rising: Bool?
        for value in values {
            (low, high) = (min(low, value), max(high, value))
            if rising != true, value - low >= size {
                (rising, high, count) = (true, value, count + 1)
            } else if rising != false, high - value >= size {
                (rising, low, count) = (false, value, count + 1)
            }
        }
        return count
    }
}

/// Feeds samples in, gets gestures out. Teaching: the next `Gestures.recordings` motions of about one size become a
/// template.
public struct MotionRecognizer: Sendable {
    public private(set) var templates: [GestureTemplate]
    /// The gesture being taught, its recordings so far, each with the built-in gesture it is.
    public private(set) var teaching: (name: String, recorded: [(motion: [Vec3], read: String?)])?
    /// The rest pose in g (a test reads it).
    private(set) var gravity: Vec3?
    private var motion: [Vec3] = []
    private var dynamic: [Vec3] = []
    private var quiet = 0
    /// Where the hand last moved to: within `start` of it, it is held still, in whatever pose.
    private var held = Vec3.zero
    /// The sample before the motion, and the last sample.
    private var before = Vec3.zero, last = Vec3.zero
    /// A motion was capped and no full quiet run has come since: what follows is the same activity.
    private var afterCap = false
    /// Still samples in a row outside a motion: `quietSamples` of them are a full quiet run, which clears `afterCap`.
    private var stillRun = 0
    /// GEST-0: the session's evidence (`Stats.line`); LiveModel starts each Motion session with a new recognizer.
    public var stats = Stats()

    static let start = 0.15, quietSamples = 12, shortest = 3, longest = 200

    public init(templates: [GestureTemplate] = []) {
        self.templates = templates
    }

    public mutating func teach(_ name: String) { teaching = (name, []) }
    public mutating func cancelTeaching() { teaching = nil }
    public mutating func forget(_ name: String) { templates.removeAll { $0.name == name } }
    /// In a motion (GestureTrigger's calm before and after). Not while it has only stayed put, a little off the estimate.
    var moving: Bool { motion.count > quiet }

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
        if self.gravity == nil { last = g }
        defer { last = g }
        let moving = ((g - gravity) * (g - gravity)).sum().squareRoot() > Self.start
        // A low-pass on every sample (~1 s time constant at 49 Hz), not only while still: a held new pose becomes the
        // rest within ~3 s.
        self.gravity = gravity + (g - gravity) * 0.02
        if motion.isEmpty, !moving {
            stats.still.append(Int((g * g).sum().squareRoot() * 1000 + 0.5))
            stillRun += 1
            if stillRun >= Self.quietSamples { afterCap = false }   // a cap that ended with the hand still
            return nil
        }
        if motion.isEmpty {
            stats.started += 1
            (held, before) = (g, last)
            stillRun = 0
        }
        motion.append(g)
        dynamic.append(g - gravity)
        // Still is staying put, not being near the estimate: that takes seconds to reach a new pose.
        if ((g - held) * (g - held)).sum().squareRoot() > Self.start { (held, quiet) = (g, 0) } else { quiet += 1 }
        if quiet < Self.quietSamples {
            // Too long for one gesture: continuous activity (walking, an arm swing), no gesture. The next motion starts
            // afresh; the gravity estimate stays the low-pass, a short quiet tail is no held pose.
            if motion.count >= Self.longest {
                (motion, dynamic, quiet, afterCap) = ([], [], 0, true)
                stats.capped += 1
            }
            return nil
        }
        let done = Array(motion.dropLast(quiet)), doneDynamic = Array(dynamic.dropLast(quiet))
        self.gravity = motion.suffix(quiet).reduce(Vec3.zero, +) / Double(quiet)   // the pose held is the rest
        (motion, dynamic, quiet) = ([], [], 0)
        stats.ended += 1
        if let peak = doneDynamic.map({ ($0 * $0).sum().squareRoot() }).max() { stats.peaks.append(peak) }   // none: it stayed put
        if afterCap {   // the tail of capped activity (the owner stopping walking): no gesture, no recording
            afterCap = false
            return nil
        }
        let output = finish(done)
        if case .detected(let found)? = output { stats.detections[found.confidence == nil ? found.name : Stats.taught, default: 0] += 1 }
        return output
    }

    private mutating func finish(_ done: [Vec3]) -> Output? {
        let read = Gestures.builtInGesture(done, before: before)
        let shaped = done.count >= Self.shortest   // a shape needs a few samples; a tap or a flick may be one
        if var t = teaching {
            guard shaped else { return nil }
            t.recorded.append((done, read))
            // The hand's small moves between the gestures are none of them.
            let least = t.recorded.map { Gestures.size($0.motion) }.max()! * Gestures.smallest
            t.recorded.removeAll { Gestures.size($0.motion) < least }
            guard t.recorded.count >= Gestures.recordings else {
                teaching = t
                return .recorded(t.recorded.count)
            }
            teaching = nil
            let template = Gestures.template(name: t.name, recordings: t.recorded.map(\.motion), reads: t.recorded.map(\.read))
            templates.removeAll { $0.name == t.name }
            templates.append(template)
            return .taught(template)
        }
        if shaped, let taught = Gestures.match(done, templates, read: read) { return .detected(taught) }
        guard let name = read, !templates.contains(where: { $0.name == name }) else { return nil }   // taught before it was built in
        return .detected(GestureDetection(name: name, confidence: nil))
    }
}

extension MotionRecognizer {
    /// GEST-0: what a Motion session's segmentation saw, for the sync log: the accelerometer's scale and whether
    /// motions end and pass the built-in thresholds. Counts and g only, no sample; taught gestures as one count, so
    /// a name the owner typed stays off the log.
    public struct Stats: Equatable, Sendable {
        static let taught = "taught"
        /// |raw| in counts of each sample outside a motion: their median is the counts per g.
        var still: [Int] = []
        var started = 0, ended = 0, capped = 0
        /// The peak dynamic |a| in g of each motion that ended (not capped).
        var peaks: [Double] = []
        var detections: [String: Int] = [:]
        /// GEST-3: Shortcuts opened (LiveModel); the count only, never a name.
        var actionsRun = 0

        public init() {}

        /// "motion gestures: still median 1003 counts; motions 5 started, 4 ended, 1 capped; ended peak g p50 0.84
        /// max 2.31; Wave 2, Flick 0, Double tap 1, Twist 0, Double clap 0, Double snap 0, taught 0; actions run 1"
        public func line() -> String {
            func median<T: Comparable>(_ values: [T]) -> T? { values.isEmpty ? nil : values.sorted()[values.count / 2] }
            let scale = median(still).map { "\($0) counts" } ?? "none"
            let peak = median(peaks).map { String(format: "p50 %.2f max %.2f", $0, peaks.max()!) } ?? "none"
            let seen = (Gestures.builtIn + [Self.taught]).map { "\($0) \(detections[$0, default: 0])" }.joined(separator: ", ")
            return "motion gestures: still median \(scale); motions \(started) started, \(ended) ended, \(capped) capped"
                + "; ended peak g \(peak); \(seen); actions run \(actionsRun)"
        }
    }
}

/// GEST-3: which detections may run their gesture's Shortcut: one on its own, so that a gesture inside other movement
/// does not fire. Fed every sample of a Motion session (a new one per session, and per return to the front); counts
/// samples (~49 Hz), so the time is the ring's streaming time, not the time the session took to connect.
///
/// The motion began after `calmBefore` samples (0.7 s) with no motion, and no motion begins within `calmAfter` samples
/// (0.3 s, after the 240 ms of stillness that end it). Two hard knocks over ~245 ms apart with the hand still between
/// them are two Flicks, the first followed and the second preceded by the other: neither runs up to 0.53 s apart. Less
/// calm would let a slow double run as a Flick; more loses gestures (on the owner's recording 1 s and 0.5 s passed 3 of
/// 10 Double taps, these 7) and stopped nothing in typing, walking or resting that these let through.
///
/// GEST-2: no longer 3 s of settling first. A motion's end sets the rest pose, so a new session knows it after the calm;
/// on the owner's recording one begun 0.6 s before a gesture saw the same as one begun long before.
///
/// shortcut: a short walk after a pause can still give an isolated Wave; map Wave only if that is acceptable, or
/// raise the calm from the owner's sessions.
struct GestureTrigger: Sendable {
    static let calmBefore = 35, calmAfter = 15
    /// Samples in a row outside a motion, and how many came before the motion now running or last ended.
    private var idle = 0, idleBefore = 0
    private var pending: String?
    /// The calm before is there: a gesture now counts (or the motion now running, if it is one).
    var ready: Bool { (idle > 0 ? idle : idleBefore) >= Self.calmBefore }

    /// One sample's step: `moving` the recognizer is in a motion after it, `detected` the gesture it gave. Returns a
    /// gesture once it has stood alone for `calmAfter` samples.
    mutating func step(moving: Bool, detected: String?) -> String? {
        if moving {
            if idle > 0 { idleBefore = idle }
            (idle, pending) = (0, nil)
            return nil
        }
        idle += 1
        if let detected { pending = idleBefore >= Self.calmBefore ? detected : nil }
        guard let found = pending, idle >= Self.calmAfter else { return nil }
        pending = nil
        return found
    }
}

/// GEST-3: the Shortcut the owner gave each gesture, by the gesture's name, and the "Run Shortcuts" switch (off until
/// turned on). Beside the taught gestures on the phone; never uploaded or logged: the names are the owner's.
public struct GestureActions: Codable, Equatable, Sendable {
    public var run = false
    public var shortcuts: [String: String] = [:]

    public init(run: Bool = false, shortcuts: [String: String] = [:]) { (self.run, self.shortcuts) = (run, shortcuts) }

    /// Shortcuts' x-callback URL to run `shortcut`, back to this app when it is done. Every character outside RFC 3986's
    /// unreserved set is percent-encoded (UTF-8): "&", "?", "#", "+" and "=" in a name cannot end it or add a parameter.
    public static func url(running shortcut: String) -> URL? {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let name = shortcut.addingPercentEncoding(withAllowedCharacters: unreserved),
              let back = (returnScheme + "://").addingPercentEncoding(withAllowedCharacters: unreserved) else { return nil }
        return URL(string: "shortcuts://x-callback-url/run-shortcut?name=\(name)&x-success=\(back)")
    }

    /// ios/project.yml's CFBundleURLTypes. Opening it only brings the app to the front (AppScreens.open).
    public static let returnScheme = "crackedoura"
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

    static let actionsPath = "Gestures/actions.json"

    /// GEST-3: the gestures' Shortcuts. A file that cannot be read is none, with the switch off: nothing runs.
    /// shortcut: the next save replaces an unreadable file (the owner types the names again); keep it aside as the
    /// templates are if that ever happens.
    public func loadActions() -> GestureActions {
        guard let bytes = try? files.read(Self.actionsPath) else { return GestureActions() }
        return (try? JSONDecoder().decode(GestureActions.self, from: Data(bytes))) ?? GestureActions()
    }

    public func saveActions(_ actions: GestureActions) throws {
        try files.writeDurably(Self.actionsPath, Array(try JSONEncoder().encode(actions)))
    }
}
