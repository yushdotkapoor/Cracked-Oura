// GEST-2: replays an exported gesture recording (docs/setup.md 7.8) through the recogniser and prints what each step
// gave. Runs only with GESTURE_RECORDING naming the file; the recording is personal data and is never in the repository.

import Foundation
import RingCore
import XCTest
@testable import OuraRing

final class GestureReplayTests: XCTestCase {
    private struct Export: Decodable { let recordings: [Recording] }
    private struct Recording: Decodable { let received_at_ms: Int; let steps: [GestureStep] }

    func testReplay() throws {
        guard let path = ProcessInfo.processInfo.environment["GESTURE_RECORDING"] else {
            throw XCTSkip("GESTURE_RECORDING names no recording")
        }
        let export = try JSONDecoder().decode(Export.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let newestLast = export.recordings.sorted { $0.received_at_ms < $1.received_at_ms }.flatMap(\.steps)
        for label in GestureLabel.allCases {
            guard let step = newestLast.last(where: { $0.label == label }) else { continue }
            var recognizer = MotionRecognizer(), trigger = GestureTrigger()
            var perCue = [[String]](repeating: [], count: step.cues.count), stray: [String] = [], alone = 0
            for (i, s) in step.samples.enumerated() {
                var found: String?
                if case .detected(let d)? = recognizer.add(AcmSample(x: s[0], y: s[1], z: s[2])) { found = d.name }
                if trigger.step(moving: recognizer.moving, detected: found) != nil { alone += 1 }
                guard let found else { continue }
                if let cue = step.cues.lastIndex(where: { $0 <= i }) { perCue[cue].append(found) } else { stray.append("\(found) at \(i)") }
            }
            print("GEST-2 \(label.rawValue): cues \(perCue.map { $0.joined(separator: "+") }); outside cues \(stray); alone \(alone); \(recognizer.stats.line())")
        }
    }
}
