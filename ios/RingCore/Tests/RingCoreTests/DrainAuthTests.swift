// The AUTH, AUTH_NONCE, AUTH_RESULT, PREP, FLUSH and FLUSH_WAIT rows of the drain table (C3-G2), with the
// latch weights of amendment 14 G-2 (silence +3, a lost link +2, success 0, latch at 6 or more).

import XCTest
@testable import RingCore

final class DrainAuthTests: XCTestCase {
    private let latchText = "Ring sync stopped: authentication failed repeatedly. Open the app to see why."

    func testTheSessionsFirstWrites() {
        let w = DrainWorld()
        w.ring.add(1)
        XCTAssertEqual(w.session(), .ok)
        let writes = w.ring.writes
        XCTAssertEqual(writes[0], [0x2f, 0x01, 0x2b])
        let nonce = (0 ..< 15).map { UInt8(1 + $0) }   // the ring's first nonce
        XCTAssertEqual(writes[1], [0x2f, 0x11, 0x2d] + (try! XorCipher().encryptBlock(key: w.ringKey, block: nonce + [0x01])))
        XCTAssertEqual(writes[2], [0x2f, 0x03, 0x22, 0x02, 0x01], "LIVE-1: daytime heart rate automatic, first after AUTH")
        XCTAssertEqual(Array(writes[3].prefix(2)), [0x12, 0x09])
        XCTAssertEqual(writes[4], [0x0c, 0x00])
        XCTAssertEqual(writes[5], [0x28, 0x01, 0x00])
        XCTAssertEqual(Array(writes[6].prefix(3)), [0x2f, 0x0c, 0x41])
        XCTAssertEqual(w.log.count(containing: "drain: daytime heart rate automatic: status 00"), 1, "its reply is noted")
        XCTAssertEqual(w.log.count(containing: "frames ignored"), 0, "and not counted as ignored")
    }

    // MARK: AUTH_NONCE

    func testANonceOfAnotherLengthEndsTheSession() {
        for length in [14, 16, 0] {
            let w = DrainWorld()
            w.ring.nonceMode = .length(length)
            XCTAssertEqual(w.session(), .error(reason: "nonce of another length"), "\(length)")
            XCTAssertEqual(w.ring.writeCalls, 1)
            XCTAssertEqual(w.ringState.authFailStreak, 0, "no authentication was attempted")
        }
    }

    func testNoNonceWithin5Seconds() {
        let w = DrainWorld()
        w.ring.nonceMode = .silence
        XCTAssertEqual(w.session(), .error(reason: "no nonce"))
        XCTAssertEqual(w.now - w.ring.writeTimes[0], 5000)
        XCTAssertEqual(w.ringState.authFailStreak, 0)
    }

    func testLinkLostWaitingForTheNonce() {
        let w = DrainWorld()
        w.ring.dropAfterWrite = 1
        XCTAssertEqual(w.session(), .error(reason: "link lost"))
        XCTAssertEqual(w.ringState.authFailStreak, 0)
    }

    // MARK: AUTH_RESULT

    func testSuccessResetsTheStreak() {
        let w = DrainWorld()
        w.setRing { $0.authFailStreak = 5 }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.ringState.authFailStreak, 0)
    }

    func testAResultOtherThan00Latches() {
        let w = DrainWorld()
        w.ring.authMode = .result(0x02)
        XCTAssertEqual(w.session(), .latched(reason: "authentication refused (result 02)"))
        XCTAssertEqual(w.state.syncLatch?.reason, "authentication refused (result 02)")
        XCTAssertEqual(w.notifier.kinds, ["sync_latch"])
        XCTAssertEqual(w.ring.writeCalls, 2, "nothing is sent after the refusal")
        let calls = w.ring.totalCalls
        XCTAssertEqual(w.session(), .skipped(.other))
        XCTAssertEqual(w.ring.totalCalls, calls + 1, "skipped: one disconnect and nothing else (ruling S1)")
        XCTAssertEqual(w.ring.events.last, "disconnect")
    }

    func testAWrongKeyLatches() {
        let w = DrainWorld()
        w.ring.key = [UInt8](repeating: 9, count: 16)
        XCTAssertEqual(w.session(), .latched(reason: "authentication refused (result 01)"))
    }

    func testSilenceTwiceLatches() {
        let w = DrainWorld()
        w.ring.authMode = .silence
        XCTAssertEqual(w.session(), .error(reason: "no authentication result"))
        XCTAssertEqual(w.now - w.ring.writeTimes[1], 5000, "5 s after the block")
        XCTAssertEqual(w.ringState.authFailStreak, 3)
        XCTAssertNil(w.state.syncLatch)
        XCTAssertEqual(w.session(), .latched(reason: "authentication failed repeatedly"))
        XCTAssertEqual(w.ringState.authFailStreak, 6)
        XCTAssertEqual(w.state.syncLatch?.reason, "authentication failed repeatedly")
        XCTAssertEqual(w.notifier.kinds, ["sync_latch"])
        XCTAssertEqual(w.notifier.texts, [latchText])
    }

    func testLinkLostTwiceDoesNotLatchAndThreeTimesDoes() {
        let w = DrainWorld()
        w.ring.authMode = .drop
        XCTAssertEqual(w.session(), .error(reason: "link lost"))
        XCTAssertEqual(w.session(), .error(reason: "link lost"))
        XCTAssertEqual(w.ringState.authFailStreak, 4)
        XCTAssertNil(w.state.syncLatch)
        XCTAssertEqual(w.session(), .latched(reason: "authentication failed repeatedly"))
        XCTAssertEqual(w.ringState.authFailStreak, 6)
    }

    func testOneSilenceAndOneLostLinkDoNotLatch() {
        let w = DrainWorld()
        w.ring.authMode = .silence
        w.session()
        w.ring.authMode = .drop
        XCTAssertEqual(w.session(), .error(reason: "link lost"))
        XCTAssertEqual(w.ringState.authFailStreak, 5)
        XCTAssertNil(w.state.syncLatch)
        w.ring.authMode = .ok
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.ringState.authFailStreak, 0)
        w.ring.authMode = .silence
        w.session()
        XCTAssertEqual(w.ringState.authFailStreak, 3, "a success restarts the count")
    }

    func testABlockWriteThatThrowsCountsAsALostLink() {
        let w = DrainWorld()
        w.ring.failWrite = 2
        XCTAssertEqual(w.session(), .error(reason: "link lost"))
        XCTAssertEqual(w.ringState.authFailStreak, 2)
    }

    func testAStreakCommitThatThrowsEndsInError() {
        let w = DrainWorld()
        w.ring.authMode = .silence
        w.setRing { $0.authFailStreak = 3 }
        w.faulty.refuse = { $0.hasSuffix("state.json.tmp") }
        XCTAssertEqual(w.session(), .error(reason: "state commit failed"))
        w.faulty.refuse = nil
        XCTAssertNil(w.state.syncLatch, "nothing later in the row happens")
        XCTAssertEqual(w.notifier.kinds, [])
    }

    // MARK: PREP

    func testPrepSetsTheClockWaitsAndReadsTheBattery() {
        let w = DrainWorld()
        w.ring.add(1)
        XCTAssertEqual(w.session(), .ok)
        let at = w.ring.writeTimes[3]
        XCTAssertEqual(w.ring.writes[3], [0x12, 0x09] + littleEndianBytes(at / 1000, count: 8) + [0x00])
        XCTAssertEqual(w.ring.writeTimes[4] - at, 1000, "wait 1 s after the clock command")
        let header = w.batches()[0].header
        XCTAssertEqual(header["clock_set"] as? [String: Int], ["unix_s": Int(at / 1000), "tz_byte": 0, "at_ms": Int(at)])
        XCTAssertEqual((header["battery"] as? [String: Any])?["percent"] as? Int, 80)
    }

    func testNoBatteryWithin5SecondsIsNull() {
        let w = DrainWorld()
        w.ring.add(1)
        w.ring.batteryMode = .silence
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.ring.writeTimes[5] - w.ring.writeTimes[4], 5000)
        XCTAssertTrue(w.batches().allSatisfy { $0.header["battery"] is NSNull })
    }

    func testARefusalAfterAuthenticationLatches() {
        let w = DrainWorld()
        w.ring.refuseClock = true
        XCTAssertEqual(w.session(), .latched(reason: "the ring refused a command, code 01"))
        XCTAssertEqual(w.notifier.kinds, ["sync_latch"])
        let v = DrainWorld()
        v.ring.batteryMode = .refuse(0x03)
        XCTAssertEqual(v.session(), .latched(reason: "the ring refused a command, code 03"))
        let u = DrainWorld()
        u.ring.flushMode = .refuse(0x01)
        XCTAssertEqual(u.session(), .latched(reason: "the ring refused a command, code 01"))
    }

    /// v3 G3 (ruling m6): `2f 02 2f xx` with xx not 00 latches in every state that reads the ring, the two
    /// AUTH waits included, and nothing more is written. `2f 02 2f 00` ends COLLECT in error (C3-G2) and is
    /// an ignored frame elsewhere.
    func testA2f022fReplyInEveryState() {
        // LIVE-1: the restore is written right after AUTH_RESULT and the clock command right after it, with no wait
        // between: a refusal after the restore is read in the clock's settle, with both written.
        let states = ["AUTH_NONCE", "AUTH_RESULT", "PREP (restore)", "PREP (clock)", "PREP (battery)", "FLUSH", "COLLECT"]
        let clean = DrainWorld()
        clean.ring.add(5)
        XCTAssertEqual(clean.session(), .ok)
        for (index, state) in states.enumerated() {
            let write = index + 1
            for x: UInt8 in [0x01, 0x02, 0x00] {
                let label = "2f 02 2f \(String(format: "%02x", x)) after write \(write), in \(state)"
                let w = DrainWorld()
                w.ring.add(5)
                w.ring.stray = [0x2f, 0x02, 0x2f, x]
                w.ring.strayAfterWrite = write
                let outcome = w.session()
                if x != 0x00 {
                    let reason = "the ring refused a command, code \(String(format: "%02x", x))"
                    XCTAssertEqual(outcome, .latched(reason: reason), label)
                    XCTAssertEqual(w.state.syncLatch?.reason, reason, label)
                    XCTAssertEqual(w.notifier.kinds, ["sync_latch"], label)
                    XCTAssertEqual(w.ring.writes.count, write + (state == "PREP (restore)" ? 1 : 0), "nothing more is written; " + label)
                    XCTAssertEqual(w.ringState.authFailStreak, 0, label)
                } else if state == "COLLECT" {
                    XCTAssertEqual(outcome, .error(reason: "the ring answered 0x2f, code 00"), label)
                    XCTAssertNil(w.state.syncLatch, label)
                } else {
                    XCTAssertEqual(outcome, .ok, label)
                    XCTAssertNil(w.state.syncLatch, label)
                    XCTAssertEqual(w.ring.writes, clean.ring.writes, label)
                    XCTAssertEqual(w.sealedRecords(), clean.sealedRecords(), label)
                    XCTAssertEqual(w.log.count(containing: "drain: 1 frames ignored"), 1, label)
                }
            }
        }
    }

    // MARK: FLUSH, FLUSH_WAIT

    /// Counted, not stored, and logged once at the end of the session with how many a fetch also delivered
    /// (ios-protocol-safety-2, [M 9]) and how many flushes were sent (WP-D2 ruling 3).
    func testFlushFramesAreCountedNotStored() {
        let w = DrainWorld()
        w.ring.add(2)
        w.ring.flushMode = .reply(live: 3)
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.log.count(containing: "flush: 2 sent, 6 released, 0 also fetched"), 1, "two flushes of 3")
        XCTAssertFalse(w.sealedRecords().contains { $0.tag == 0x46 })
        // WP-D2 ruling 3: also when the flush releases nothing, so that the next device run shows it either way.
        let quiet = DrainWorld()
        quiet.ring.add(2)
        quiet.ring.flushMode = .reply(live: 0)
        XCTAssertEqual(quiet.session(), .ok)
        XCTAssertEqual(quiet.log.count(containing: "flush: 2 sent, 0 released, 0 also fetched"), 1)
    }

    /// A released frame is "also fetched" when a fetch of the session delivers a record with its tag and with
    /// the body after its four-byte time (the reference's layout of a frame with tag >= 0x41).
    func testFlushFramesAlsoFetchedAreCounted() {
        let w = DrainWorld()
        w.ring.add(2)
        let first = w.ring.store[0]
        let again = [first.tag, UInt8(4 + first.body.count), 1, 2, 3, 4] + first.body
        let never: [UInt8] = [0x60, 0x06, 1, 2, 3, 4, 0xee, 0xee]
        w.ring.flushMode = .releasing([again, never, again])
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.log.count(containing: "flush: 2 sent, 6 released, 2 also fetched"), 1, "two flushes of 3, one record")
        XCTAssertEqual(w.sealedRecords().filter { $0 == RingRecord(ringMs: first.ringMs, tag: first.tag, ctl: 0x11, body: first.body) }.count, 1)
    }

    /// A released frame shorter than the reference's u32 time has no body to compare: never "also fetched", not
    /// even against a fetched record of its tag with an empty body (WP-D review).
    func testAShortFlushFrameIsNeverAlsoFetched() {
        let w = DrainWorld()
        w.ring.logsClock = { _ in false }
        w.ring.flushMode = .releasing([[0x61, 0x02, 0x01, 0x02]])
        let empty = SimRing.Stored(ringMs: 1000, tag: 0x61, uid: 1, body: [])
        let summary: [UInt8] = [0x2f, 0x0a, 0x42, 1, 0, 100, 0, 0, 0, 0, 0x00, 0x00]
        w.ring.fetchMode = { _, _ in .notifications(SimRing.chunks([empty], size: 240) + [summary]) }
        XCTAssertEqual(w.session(), .ok)
        XCTAssertEqual(w.log.count(containing: "flush: 2 sent, 2 released, 0 also fetched"), 1, "two flushes of 1")
    }

    func testFlushSilenceOf6Seconds() {
        let w = DrainWorld()
        w.ring.flushMode = .silence
        XCTAssertEqual(w.session(), .error(reason: "flush timed out"))
        XCTAssertEqual(w.now - w.ring.writeTimes[5], 6000)
        XCTAssertEqual(w.state.outbox.count, 0, "no final batch")
    }

    /// The 6-second quiet restarts with every frame: frames 4 s apart and then none end FLUSH 6 s after
    /// the last one.
    func testFlushQuietRestartsWithEveryFrame() {
        let w = DrainWorld()
        w.ring.flushMode = .trickle(live: 3, everyMs: 4000)
        XCTAssertEqual(w.session(), .error(reason: "flush timed out"))
        XCTAssertEqual(w.now - w.ring.writeTimes[5], 20 + 8000 + 6000, "the last frame at 8020 ms")
        XCTAssertEqual(w.log.count(containing: "flush: 1 sent, 3 released, 0 also fetched"), 1, "logged at END(error) too")
    }

    func testFlushBoundOf60Seconds() {
        let w = DrainWorld()
        w.ring.flushMode = .chatter
        XCTAssertEqual(w.session(), .error(reason: "flush timed out"))
        XCTAssertEqual(w.now - w.ring.writeTimes[5], 60_000)
    }
}
