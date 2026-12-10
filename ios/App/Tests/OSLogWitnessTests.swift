// Two rules of the log's scrubbing (OSLog.swift) that no other test held: each test is the witness line that
// tells the rule from its mutant (final audit scrubber-2 and gap-g4-3).
//
// Not pinned, as they differ only on text that holds no key (gap-g4-3): D12 (an IPv6 host searched for a key
// from 17 digits, not 16), D13 (no `%` guard on what a URL gives back) and D14 (no piece judging in a URL).
// On canonical keys, in base64, hex or escapes and with no capital, none of them changes a line (300,000
// lines; D12 also 200,000 URLs with an IPv6 host of 16 or 17 digits). D13 and D14 change only lines whose
// base64 no encoder writes for 16 bytes: 22 characters whose last is not `A` `Q` `g` or `w`, or 23 and one
// `=` (`v2keyymqckmsi%2fq6yqsbkd5oknqdone`), as lowercasing a key's base64 gives.

import XCTest
@testable import OuraRing

final class OSLogWitnessTests: XCTestCase {
    /// N12: what the URL's own judging replaces for a key ends at the first `/` after it, also when the key
    /// runs on past the path into the query; the words after that `/` stay.
    func testAKeyFoundInAURLIsReplacedOnlyUpToTheNextSlash() {
        XCTAssertEqual(LogScrubber.scrub("get https://h/%2B01-02-03-04-05-06-07-08?a/install ok"),
                       "get https:<redacted>/install ok")
    }

    /// M2: a range a URL would give back is judged with up to 63 bytes before it (21 characters of 3 bytes),
    /// so 22 base64 characters with no capital whose head stands 22 bytes before the range are replaced.
    func testAURLGivesBackNoBase64RunWhoseHeadStandsFarBeforeIt() {
        XCTAssertEqual(
            LogScrubber.scrub("get https://h.example/keys/rstu%2b%2brstu%2b%2brstu%2b/55+ea/gzzzz status=200"),
            "get https://h.example/keys/rstu%2b%2brstu%2b%2brstu%<redacted> status=200")
    }
}
