// The app's `Log` (design v3 G2 "Logging"). Categories ble, drain, upload. Callers log only tags, counts,
// lengths, status codes and durations; never bodies, the key, the nonce, the encrypted block, the token,
// the full serial or decoded values.
//
// As a second line of defence every message is scrubbed before it reaches the system log, and only then
// cut to 500 bytes, so that a cut cannot leave the head of a secret standing. The scrubber looks for the
// structure of raw bytes rather than for particular spellings. It is a net with holes, not a guarantee,
// and the rule above stays with the callers.
//
// Terms. A *group* is a word (a maximal run of ASCII letters and digits) made only of hex digits, or `0x`
// followed by hex digits. Two groups are *linked* when what stands between them has no letter or digit
// and at most three characters other than spaces, tabs, quotes and backslashes (`,` `:` `-` `.` `|` `[`
// `]` `->` ..., and any non-ASCII character; so `", "` and `\", \"` link too). An *escape* is `\xHH` or
// `%HH`. A *base64 run* is a maximal run of `A-Z a-z 0-9 + / - _`, `/` and `+` also as JSON and URLs
// write them (`\/`, `%2F`, `%2B`, either case), with up to two `=` of padding after it (`=` or `%3D`).
//
// Replaced by `<redacted>`:
//   1. 16 or more hex digits in a row, anywhere, even inside a word (8 bytes: a nonce, a block, a hash).
//   2. Linked groups that hold 16 bytes or more in all (the key's size), a group of n hex digits counting
//      as n/2 bytes rounded up, however they are grouped: the key as shown to the owner (`4431 967d ...`),
//      byte by byte with any separator of up to three characters (`44 | 31 | ...`) and with or without a
//      leading zero (`44 1 96 d ...`), `Data`'s descriptions, a decimal byte array, a list of quoted bytes
//      (`["44", "31", ...]`). So any 16 linked groups. A chain with a group of three or four digits is read
//      as 16-bit words, each group counting 2 bytes at least (`68c0:47ef:71a7:e:...`), and one with
//      two groups of five to eight digits and a letter among them as 32-bit words, each group counting 4
//      at least (`47f2a597 2e9cc2 ...`; not decimal counts or durations, `146435 ms`, nor a lone build
//      number, `iOS 18.2 (22C152)`). A date or a time of day linked into the chain counts with its
//      fields and goes with the chain (`44:1:...:8:12:34:56`); a UUID ends the chain.
//      Hex digits glued to letters, as `f"key{k.hex(' ')}"` writes a key, count as well: the hex tail of the
//      word before the chain (`key7f 37 ...`) and the hex head of the word after it (`... 1c f0ms`), each
//      only when the chain is short of 16 bytes without it (so `write 44 31 ...` keeps `write` and
//      `... 1d 9a end` keeps `end`), and neither toward a frame (rule 3). So a word whose head is hex can be
//      taken after 15 bytes (`counts 1 2 ... 5 end`), and two groups of five to eight digits with a letter
//      among them take two numbers with them (`ids 1 2 12345 5678b`).
//   3. Fewer digits, when the linked groups look like a frame: four or more groups of 2 to 8 hex digits,
//      or three or more groups of exactly two (`2f 11 2d`, `[0x2f, 0x11, 0x2d]`, `[47, 17, 45, 99]`).
//   4. Three or more escapes with at most three characters of anything but a line break between one and
//      the next (`\x44\x31\x96`, `%44%31%96`, `D1\x96}\x8b`), together with up to three characters
//      before the first one when they start a word.
//   5. A word of 8 to 15 hex digits with both a digit and a letter among them (a short frame, `2f112d0102`).
//   6. A base64 run that starts a word, judged by its bytes as they stand (`%2F` is a sign, a digit and
//      a capital), when
//      (a) it has a capital and a small letter, and either 16 or more bytes and a digit, a sign (`+ / - _`
//          `\ %`, so URL-safe base64 too) or padding, or 22 or more bytes (16 bytes without padding) and
//          a capital followed by something other than a small letter; so a word like
//          `Strict-Transport-Security` is replaced as well; or
//      (b) 22 of its characters could be the base64 of 16 bytes: the last of them `A` `Q` `g` or `w`, and
//          either they stand nearly alone, with at most three letters or digits glued to them in all, up to
//          the ends of the run or a sign (a word of their own, `/keys/<key>/install`, `key_<key>_v2`, and
//          as a format string glues a key to a word: `key<key>`, `<key>ms`, `x<key>y`; none when they start
//          with a sign), or they end the run or stand before a sign and have `==` after them, a digit among
//          them, three capitals, or a word that ends in `key` (any case) glued before them (`v2key<key>`,
//          `deviceKey<key>`). That is what (a) leaves of a key: no capital, no small letter, or letters
//          that read as camel case. A word of 22 to 25 letters with such a letter in its 22nd to 25th
//          place (`peripheralIsConnecting`, `connectionStateDidChange`), a camel-case word whose last 22
//          letters end so and hold three capitals (`centralManagerIsScanning`), a word of `key` and 22
//          letters that end so (`v2keychainitemsearchpending`) and a path outside a URL whose last 22
//          characters end so and hold a digit (`/api/v2/ring/upload-pending`) are replaced as well.
//      (c) it has 16 or more bytes and starts with `J` and a capital up to `P`, as a frame starting `24`
//          does in base64 (the install frame `24 10 <key>` is 24 characters, `JB` and `A` to `D` first),
//          whatever its letters; so a word like `JPEGQualityIsLowered` is replaced as well. Also from a
//          sign inside a run on (`TX/<frame>`, `SENT/<frame>`, `TX_<frame>`), which keeps what is before.
//   7. The inside of a Python bytes literal (`b'...'` or `b"..."`, also glued to a word as `f"key{k!r}"`
//      writes it: `keyb'...'`) that holds a `\x` escape or 8 or more characters (a literal of 8 bytes has
//      at least 8, so a key of printable bytes goes too): all of it, printable bytes too
//      (`b'\x96\x8b\x14+h9D1'` and `b'5I_?iu+~wgzUANe}'` become `b'<redacted>'`), up to the closing quote
//      or, when there is none, the end of the line. Also such a literal escaped once more, as JSON or a
//      debug description writes it, each backslash doubled and `"` written `\"` (`b'\\x96\\'...'`,
//      `b\"\\x96...\"`): `\\xHH` is its escape. Literals are looked for first, over the whole message, and
//      the other rules work on the stretches between them, so no other rule takes a literal's `b` or quote
//      (`(b'\x96...'`, `2f 11 2d b'...'`). Escapes linked to a literal (as in rule 4, counting from its
//      closing quote or up to its `b`, and with rule 4's lead before them) go with it, however few:
//      `b'\x01'\x02` becomes `b'<redacted>'<redacted>`, and `D1\x02(b'\x01'` becomes
//      `<redacted>(b'<redacted>'`. Quoted text after a word that ends in `b` (`'web' ...`) may be taken.
// Escapes linked to the end of what rules 1 to 6 replace (as in rule 4) are replaced with it, however few;
// and when it ends on a letter or digit inside a base64 run, so is the rest of the run with its padding
// (`bfae6fDf/WXeZqOh/DovYw==`, the base64 of a key, whose head rule 5 takes). So an IP address with a port
// outside a URL (a frame, rule 3) takes a path after it along. Line breaks become spaces. The scrub takes
// time linear in the length of the message.
//
// Kept as they are (a date or time inside a chain of 16 bytes goes with it, rule 2):
//   - a version-4 UUID (8-4-4-4-12 hex digits, `4` as its 13th digit, `8` `9` `a` or `b` as its 17th,
//     either case): the batch and session ids the app makes. A UUID of another version is 16 bytes like
//     any other and is replaced (rule 2);
//   - a date-time `2026-12-08`, optionally with `T` or a space and `18:25`, `18:25:48`, `18:25:48.364`,
//     and `Z` or an offset `+01:00`; and a time of day `18:25:48` (with a fraction or zone as above), when
//     the fields are in range (month 1-12, day 1-31, hour 0-23, minute 0-59, second 0-60).
//   Each only as a word of its own that is not the head of a longer chain: one followed by `:` `-` `.`
//   or `,` and then a letter or digit (`12:34:56:78`) is not kept and is judged by the rules above.
// A URL (a scheme of up to ten letters and `://` at a word start) is judged as any text first. What that
// replaces in its scheme, host and path is then given back, so that an address, a port and the words of a
// path stay (`https://10.20.30.40:8080/api/v2/ring/upload`, `https://[2001:db8::1]:8443/...`), unless it
// holds an escape (`%`), a capital, 16 hex digits in pieces of hex digits alone (a port after `]:` not
// counted) or 22 base64 characters in a row (`-`, `_` and `%2B` too) whose last, in it, is `g` or `w`,
// counted from up to 21 before it: base64 of 16 bytes with no capital, which a `/` parts
// (`/keys/afhtygatrxy/xoqg++05hw/install`), glued to words (`/keys/afhtygatrxy_xoqg--05hwdone/install`) or
// with its head before what was replaced (`/keys/authaowf/c5/55+ea/uhf3z75wdone`, where rule 5 takes
// `c5/...`); or the URL's own judging below replaces some of it too. Then it is replaced, with what the URL's
// judging replaces. So a path of words whose 22 characters end so is replaced as plain text is
// (`https://oura.example.com/api/v2/ring/upload/logs`, `.../upload-pending`): of 200,000 random URLs of one
// to eight common words, 142,426 stay whole, against 144,296 at 1c9617b, 199,999 at 4f78752 and 125,050 at
// bc0ec79.
// The URL's own judging searches for a key across its signs first: rules 1, 2 (16 bytes, not a frame)
// and 4 (`user:79:04:...@`, a host `79.04.61...`, `/79/04/...`), and standard base64 of whole pieces
// between `/` or glued to an escape, 22 characters that could be 16 bytes with a capital among them, or
// 24 that start as a frame (`/keys/xDvK12wAipsKa1/JMxVKbQ==/install`, `[fe80::1%25<key>]`); not inside an
// IPv6 address in `[...]` of fewer than 16 digits (`[2001:db8::1]`, `[2001:db8:1:2:3:4:5:6]`); one of
// more is searched too, as eight full words hold 16 bytes as a key written so does. The rest it judges
// a piece at a time: the scheme and host parted at `:` `/` `.` `[` `]` `@`, the path at `/` (a key that
// is a piece of its own, a host label of 32 hex digits, the user part). The query and fragment are
// judged as any text only (`?key=<key>`), and so is a URL that starts inside what an earlier URL's own
// judging replaced.
//
// Known to pass: linked groups that hold less than 16 bytes, are not a frame and have no 16 hex digits in
// a row (`24 10`, fifteen one-digit numbers); groups separated by letters, or by four or more characters
// other than spaces, tabs, quotes and backslashes (`2f ---> 11`); a lone hex word shorter than 8 digits,
// or of 8 to 15 that is all digits (`1803080010`) or all letters; a lone decimal number of up to 15
// digits; a serial with letters beyond `f` (`SYNTHETIC0001`); a frame whose three two-digit bytes read as
// a time of day (`12:34:56`); outside a bytes literal, two escapes or fewer (`\x24\x10`), and escapes four
// characters or more apart or on separate lines (`\x2fABCD\x11`); a camel-case word
// (`peripheralIdentifierChanged`); base64 that does not start a word or that rule 6 does not take, which
// leaves a 16-byte key in base64 standing only when four or more letters or digits are glued to it in
// all and (a) does not take the run (no digit, sign or padding in it, and letters that read as camel
// case, or no capital or no small letter): glued after it (`<key>wxyz`, `ab<key>cd`), or glued before it
// by a word that does not end in `key` when the key has no digit, `==` or three capitals (`auth<key>`);
// a frame starting `24` in base64 with no small letter, glued to a word of capitals with no sign between
// (`TXJBA...`); a key written as a UUID that reads as version 4, kept as the app's ids are; a key written
// as an IPv6 address, the host of a URL, of fewer than 16 digits with leading zeros dropped
// (`[2001:db8:1:2:3:4:5:6]`), kept as an address is; octal or `\u{}` escapes; and any encoding not listed.
// Measured (a line that passed left the whole key):
//   - on 1,000,000 uniformly random 16-byte keys per form, each in a log line, in standard and in URL-safe
//     base64, each with and without padding: glued as `v2key<key>` or `deviceKey<key>`, none passed; as
//     `auth<key>`, 1 standard and 1 URL-safe without padding, none padded; as `<key>done`, 151 standard
//     and 151 URL-safe without padding, none padded; written as a UUID, half of them in capitals, 15,558
//     passed, as version 4;
//   - on keys of small letters only (the review's script, 2,000 per context over seven contexts): after
//     `auth`, 14,000 of 14,000 lines passed, and with `done` glued after them, 14,000 of 14,000;
//   - in a URL, 2,000 uniformly random keys in each of 28 forms (hex in a row in either case, parted by
//     `:` `.` `-` `/` `,` or a space, with or without leading zeros; 16- and 32-bit words; decimal; `%`
//     escapes; base64 in both alphabets with and without padding; a frame starting `24` in base64 and in
//     hex) in each of 15 places (the user, the password, the host, a host label, the port, the path, the
//     query, the fragment, an IPv6 address in `[...]` as the host): none passed;
//   - on the review's URL matrix (57 ways to write a key, raw and escaped, in 9 places of a URL, 20,000
//     uniformly random keys each: 1,026 cells) and its 72 URL-attack cells: no cell passed more lines than
//     at bc0ec79, and 12 passed fewer;
//   - in `get https://ring.example.org/keys/<key>/install`, 1,000,000 uniformly random keys in standard and
//     URL-safe base64, each with and without padding: none passed (at 4f78752, 5 in standard base64 with
//     and 5 without padding);
//   - on the review of 1c9617b's adversarial cells (6,696: uniformly random keys in 16 spellings and keys
//     with no capital of 26 kinds in up to 9, each in 54 places of a URL, glued to words or to another key
//     among them; 20,000 keys each): no line left more of a key than at bc0ec79 (at 1c9617b, 698,185 lines
//     of 100,000 keys per cell left 8 bytes or more where bc0ec79 left fewer); and its uniformly random keys
//     in 13 of those places, in both alphabets with and without padding (1,000,000 keys in full, and the
//     52,757 with no capital of 6,000,000,000): 150 and 762,894 lines left 8 bytes or more, as at bc0ec79,
//     none of them more of its key than there;
//   - on 400,000 random lines of two to eight URLs, keys in 9 forms and words, glued or parted by signs
//     (953,577 keys), at 1c9617b and again since, with the same counts: none passed; 11 keys left 8 to 10
//     bytes readable, each as many as the same text judged outside a URL (hex parted by spaces without
//     leading zeros, outside any URL); a URL left at most 2 bytes of a key more than the same text outside
//     one (60 keys 2, 241 keys 1). Since 1c9617b a URL replaces more in 8 of those lines and less in none,
//     but not more everywhere: it keeps some text with no run of 22 base64 characters ending in `g` or `w`
//     that 1c9617b replaced (`get https://h/x.%2b/55/ea/xyzxyzxyzxyzwdone/install` stays whole).
// Also known to pass, as the review of round 5 measured them; nothing in the app prints a key so:
//   - a key split into two log arguments of 8 bytes each (`left=MJIbeYUWPS8= right=3HSeNkn0qDg=`): two
//     base64 halves passed in 14,000 of 14,000 lines over seven contexts, two unpadded hex lists of eight
//     bytes left 8 or more bytes in a row in 208 of 14,000 (11 at most);
//   - a key as JSON escapes `\u00e7\u00ee...`: 14,000 of 14,000 lines left all 16 bytes;
//   - 16-bit or 32-bit words so small that their width cannot be told: eight u16 words of 0 to 15
//     (`d:2:0:1:9:d:0:7`) passed in 20,000 of 20,000 lines, four u32 words of 0 to 255 (`64 e ad b0`) in
//     2,528 of 20,000.

import RingCore

#if canImport(os)
import os
#else
import Foundation
#endif

public enum LogScrubber {
    public static let placeholder = "<redacted>"
    /// The categories of the design, the wizard's and the background's (gap-g4-6), and the dashboard's, whose
    /// lines hold statuses and counts only (DashboardClient.swift); anything else is filed under `other`.
    public static let categories: Set<String> = ["ble", "drain", "upload", "pairing", "background", "dashboard"]
    /// A longer message is cut: nothing the app may log needs more.
    public static let maxLength = 500

    public static func category(_ category: String) -> String {
        categories.contains(category) ? category : "other"
    }

    /// Replaces what looks like raw bytes, then cuts the result to `maxLength` bytes (in that order, so
    /// the cut cannot leave the head of a secret standing). The rules are in the header of this file.
    public static func scrub(_ message: String) -> String {
        let bytes = Array(message.utf8)
        var out: [UInt8] = []
        var position = 0
        var afterLiteral = false
        // Rule 7 first, over the whole message. The other rules then work on the stretches between the
        // literals, each on its own, so that none can take a literal's `b` or quote into what it
        // replaces or keeps (`(b'\x96...'` would otherwise go to rule 4, `(b'` as its lead).
        for literal in bytesLiterals(bytes) {
            out += scrubbedBetween(Array(bytes[position ..< literal.open]), afterLiteral: afterLiteral,
                                   beforeLiteral: true)
            // The `b` and the quotes stay, so that the line still shows what was there.
            out += bytes[literal.open ..< literal.inside]
            out += Array(placeholder.utf8)
            position = literal.end
            afterLiteral = true
        }
        out += scrubbedBetween(Array(bytes[position...]), afterLiteral: afterLiteral, beforeLiteral: false)
        if out.count > maxLength { out = Array(out.prefix(maxLength)) + Array("...".utf8) }
        return String(decoding: out, as: UTF8.self)
    }

    /// A stretch between literals. One that follows a literal starts at its end: the closing quote, or the
    /// line break or nothing when there was none. Escapes linked to a literal (as in rule 4: at most three
    /// characters but no line break between, counted from the closing quote or up to the `b`) are
    /// replaced with it, however few they are; the rest goes to `scrubbedStretch`.
    private static func scrubbedBetween(_ bytes: [UInt8], afterLiteral: Bool, beforeLiteral: Bool) -> [UInt8] {
        var head: [UInt8] = []
        var start = 0
        if afterLiteral, let quote = bytes.first, !isLineBreak(quote), let first = nextEscape(bytes, from: 1) {
            var end = first.end
            while let next = nextEscape(bytes, from: end) { end = next.end }
            head = Array(bytes[0 ..< first.start]) + Array(placeholder.utf8)
            start = end
        }
        var stop = bytes.count
        var tail: [UInt8] = []
        if beforeLiteral, let last = previousEscape(bytes, before: bytes.count, notBefore: start) {
            var first = last
            while let earlier = previousEscape(bytes, before: first.start, notBefore: start) { first = earlier }
            stop = first.start
            // Rule 4's lead: up to three characters before the first escape when they start a word, with
            // no space, tab or line break among them (`D1\x96(b'...'`, where `D1` are bytes too).
            for lead in max(start, first.start - 3) ..< first.start where startsWord(bytes, lead)
                && !bytes[lead ..< first.start].contains(where: { $0 == 0x20 || $0 == 0x09 || isLineBreak($0) }) {
                stop = lead
                break
            }
            tail = Array(placeholder.utf8) + Array(bytes[last.end...])
        }
        return head + scrubbedStretch(Array(bytes[start ..< stop])) + tail
    }

    /// Rules 1 to 6 and the kept forms over a stretch that holds no bytes literal, as over any text; then
    /// what they replace in a URL's scheme, host and path is given back unless it holds an escape (`%`),
    /// could hold 8 bytes of a key (`mayHoldKey`) or the URL's own judging (`urlRedactions`) replaces some
    /// of it too. So an address and the words of a path stay.
    private static func scrubbedStretch(_ bytes: [UInt8]) -> [UInt8] {
        let whole = redactions(bytes)
        var ranges: [Range<Int>] = []
        var next = 0  // the first of `whole` not yet judged
        var index = 0
        while index < bytes.count {
            guard let url = url(bytes, at: index) else {
                index += 1
                continue
            }
            while next < whole.count, whole[next].lowerBound < index {
                ranges.append(whole[next])
                next += 1
            }
            let found = urlRedactions(bytes, index ..< url.path, host: url.host)
            var met = 0  // the first of `found` that ends after the range judged
            while next < whole.count, whole[next].lowerBound < url.path {
                let range = whole[next]
                while met < found.count, found[met].upperBound <= range.lowerBound { met += 1 }
                if range.upperBound > url.path || bytes[range].contains(0x25) || mayHoldKey(bytes, range)
                    || (met < found.count && found[met].overlaps(range)) {
                    ranges.append(range)
                }
                next += 1
            }
            ranges += found
            // On past what it found: a URL that starts inside a key already found is judged as any text, so
            // that the rest of a long chain of groups (`a://b a://b ...`) is not scanned again for each URL.
            index = found.reduce(max(index + 1, url.path)) { max($0, $1.upperBound) }
        }
        ranges += whole[next...]
        // Ranges that overlap are replaced as one.
        var out: [UInt8] = []
        var position = 0
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if range.lowerBound < position {
                position = max(position, range.upperBound)
                continue
            }
            out += bytes[position ..< range.lowerBound].map { isLineBreak($0) ? 0x20 : $0 }
            out += Array(placeholder.utf8)
            position = range.upperBound
        }
        return out + bytes[position...].map { isLineBreak($0) ? 0x20 : $0 }
    }

    /// Whether a range that a URL would give back could hold 8 bytes of a key: a capital (base64 glued to a
    /// word, `x://bYa5Dvc01MAq/XW6vwlIXxQ`), 16 hex digits in its pieces of hex digits alone
    /// (`10.20.30.40:8080` holds 12; a port after `]:` does not count), or 22 base64 characters in a row
    /// whose last, in the range, is `g` or `w`: base64 of 16 bytes with no capital, which a `/` parts into
    /// pieces too short for the URL's own judging (`/keys/afhtygatrxy/xoqg++05hw/`), glued to words
    /// (`<key>done`), or whose head stands before the range (`authaowf/c5/...`, where rule 5 takes `c5/...`).
    private static func mayHoldKey(_ bytes: [UInt8], _ range: Range<Int>) -> Bool {
        if bytes[range].contains(where: isUpper) { return true }
        // From up to 21 characters before the range, of three bytes each at most (`%2B`).
        var position = max(0, range.lowerBound - 63), run = 0
        while position < range.upperBound {
            guard let next = base64CharacterEnd(bytes, at: position) else {
                (position, run) = (position + 1, 0)
                continue
            }
            (position, run) = (next, run + 1)
            if run >= 22, position > range.lowerBound, bytes[position - 1] == 0x67 || bytes[position - 1] == 0x77 {
                return true
            }
        }
        func isWord(_ byte: UInt8) -> Bool { isDigit(byte) || isLower(byte) }
        var digits = 0, start = range.lowerBound
        while start < range.upperBound {
            guard isWord(bytes[start]) else { start += 1; continue }
            var end = start
            while end < range.upperBound, isWord(bytes[end]) { end += 1 }
            let port = start >= 2 && bytes[start - 2] == 0x5d && bytes[start - 1] == 0x3a
            if !port, bytes[start ..< end].allSatisfy(isHex) { digits += end - start }
            start = end
        }
        return digits >= 16
    }

    /// Rules 1 to 6 and the kept forms, left to right: what they replace.
    private static func redactions(_ bytes: [UInt8]) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var index = 0
        var weakRunEnd = 0  // see `base64End`
        while index < bytes.count {
            if let end = readableEnd(bytes, from: index) {
                index = end
            } else if let end = redactedEnd(bytes, from: index, weakRunEnd: &weakRunEnd) {
                ranges.append(index ..< extended(bytes, end))
                index = ranges[ranges.count - 1].upperBound
            } else {
                index += 1
            }
        }
        return ranges
    }

    /// What a URL's own judging replaces in `span` (its scheme, host and path). Keys first, so that one
    /// across its signs is taken (`user:79:04:...@`, a host `79.04.61...`, `/79/04/...`, base64 holding a
    /// `/`; `keyEnd`), but not inside an IPv6 address in `[...]` of fewer than 16 digits (`ipv6End`); the
    /// rest a piece at a time (`pieceRedactions`).
    private static func urlRedactions(_ bytes: [UInt8], _ span: Range<Int>, host: Int) -> [Range<Int>] {
        var found: [Range<Int>] = []
        var piece = span.lowerBound, position = span.lowerBound
        var slash = position  // the first `/` from a key's end on, or the end of the text when the span has none
        while position < span.upperBound {
            if position < host, bytes[position] == 0x5b, let close = ipv6End(bytes, from: position + 1, before: host) {
                position = close
            } else if let kept = readableEnd(bytes, from: position) {
                position = kept
            } else if let end = keyEnd(bytes, from: position) {
                found += pieceRedactions(bytes, piece ..< position, host: host)
                // Not past a `/`: the words of the path after a key are not the URL's to replace. Nor read past
                // it, so that each piece of a long run is not read to the run's end (`/0123456789abcdef+/...`).
                if slash < end {
                    slash = bytes[min(end, span.upperBound) ..< span.upperBound].firstIndex(of: 0x2f) ?? bytes.count
                }
                let stop = extended(bytes, end, before: slash)
                found.append(position ..< (bytes[end ..< stop].firstIndex(of: 0x2f) ?? stop))
                position = found[found.count - 1].upperBound
                piece = position
            } else {
                position += 1
            }
        }
        return found + pieceRedactions(bytes, piece ..< max(piece, span.upperBound), host: host)
    }

    /// Part of a URL with no key across its signs, a piece at a time, each judged on its own: an address
    /// (`10.20.30.40:8080`, `[2001:db8::1]`) and the words of a path are no bytes, and a key there is a piece
    /// of its own (`/keys/<key>/install`). `:` `/` `.` `[` `]` `@` part the scheme and host, `/` the path.
    private static func pieceRedactions(_ bytes: [UInt8], _ range: Range<Int>, host: Int) -> [Range<Int>] {
        var found: [Range<Int>] = []
        var piece = range.lowerBound
        for position in range.lowerBound ... range.upperBound {
            let parts: [UInt8] = position < host ? [0x3a, 0x2f, 0x2e, 0x5b, 0x5d, 0x40] : [0x2f]
            guard position == range.upperBound || parts.contains(bytes[position]) else { continue }
            for range in redactions(Array(bytes[piece ..< position])) {
                found.append(range.lowerBound + piece ..< range.upperBound + piece)
            }
            piece = position + 1
        }
        return found
    }

    /// The end of what is replaced, with the escapes linked to it, however few (`... 6708=%22\x3c\x42`,
    /// whose `22` ended a chain of groups). An end on a letter or digit inside a base64 run takes the rest of
    /// the run: in `bfae6fDf/WXeZqOh/DovYw==` rule 5 takes the head, and the tail alone is too short for
    /// rule 6. No further than `limit` (a URL's next `/`).
    private static func extended(_ bytes: [UInt8], _ end: Int, before limit: Int = .max) -> Int {
        var end = end
        while end < limit {
            if let next = nextEscape(bytes, from: end) {
                end = next.end
            } else if isWordByte(bytes[end - 1]), base64CharacterEnd(bytes, at: end) != nil {
                end = padding(bytes, from: base64BodyEnd(bytes, from: end, before: limit)).end
            } else {
                return end
            }
        }
        return limit
    }

    // MARK: Bytes

    private static func isDigit(_ byte: UInt8) -> Bool { (0x30 ... 0x39).contains(byte) }
    private static func isUpper(_ byte: UInt8) -> Bool { (0x41 ... 0x5a).contains(byte) }
    private static func isLower(_ byte: UInt8) -> Bool { (0x61 ... 0x7a).contains(byte) }
    private static func isLineBreak(_ byte: UInt8) -> Bool { byte == 0x0a || byte == 0x0d }

    private static func isHex(_ byte: UInt8) -> Bool {
        isDigit(byte) || (0x61 ... 0x66).contains(byte) || (0x41 ... 0x46).contains(byte)
    }

    private static func isWordByte(_ byte: UInt8) -> Bool {
        isDigit(byte) || isUpper(byte) || isLower(byte)
    }

    private static func isBase64Byte(_ byte: UInt8) -> Bool {
        isWordByte(byte) || byte == 0x2b || byte == 0x2f || byte == 0x2d || byte == 0x5f
    }

    /// True for the first byte of a UTF-8 character, false for a continuation byte.
    private static func startsCharacter(_ byte: UInt8) -> Bool { byte & 0xc0 != 0x80 }

    private static func startsWord(_ bytes: [UInt8], _ start: Int) -> Bool {
        start == 0 || !isWordByte(bytes[start - 1])
    }

    /// Whether an escape (`%25`, `\x25`) ends at `start`.
    private static func afterEscape(_ bytes: [UInt8], _ start: Int) -> Bool {
        previousEscape(bytes, before: start, notBefore: max(0, start - 4))?.end == start
    }

    private static func endsWord(_ bytes: [UInt8], _ end: Int) -> Bool {
        end >= bytes.count || !isWordByte(bytes[end])
    }

    /// The end of a kept item: the end of a word, and not the head of a longer chain (`12:34:56:78`,
    /// `2026-12-08-44`), whose next field would follow a `:` `-` `.` or `,`.
    private static func endsItem(_ bytes: [UInt8], _ end: Int) -> Bool {
        guard endsWord(bytes, end) else { return false }
        guard end + 1 < bytes.count, [0x3a, 0x2d, 0x2e, 0x2c].contains(bytes[end]) else { return true }
        return !isWordByte(bytes[end + 1])
    }

    private static func hexRunEnd(_ bytes: [UInt8], from start: Int) -> Int {
        var end = start
        while end < bytes.count, isHex(bytes[end]) { end += 1 }
        return end
    }

    /// The end of `count` decimal digits at `start` and their value, or nil.
    private static func number(_ bytes: [UInt8], at start: Int, digits count: Int) -> (end: Int, value: Int)? {
        guard start + count <= bytes.count else { return nil }
        var value = 0
        for byte in bytes[start ..< start + count] {
            guard isDigit(byte) else { return nil }
            value = value * 10 + Int(byte - 0x30)
        }
        return (start + count, value)
    }

    // MARK: Kept as they are

    /// The end of a version-4 UUID or a date-time that is a word of its own at `start`, or nil.
    private static func readableEnd(_ bytes: [UInt8], from start: Int) -> Int? {
        guard startsWord(bytes, start) else { return nil }
        return uuidEnd(bytes, from: start) ?? dateTimeEnd(bytes, from: start)
    }

    private static func uuidEnd(_ bytes: [UInt8], from start: Int) -> Int? {
        guard start + 36 <= bytes.count else { return nil }
        for offset in 0 ..< 36 {
            let byte = bytes[start + offset]
            if [8, 13, 18, 23].contains(offset) {
                guard byte == 0x2d else { return nil }
            } else {
                guard isHex(byte) else { return nil }
            }
        }
        // Version 4, RFC 4122 variant: what SystemIDSource makes.
        guard bytes[start + 14] == 0x34, [0x38, 0x39, 0x61, 0x62, 0x41, 0x42].contains(bytes[start + 19]) else {
            return nil
        }
        let end = start + 36
        return endsItem(bytes, end) ? end : nil
    }

    /// `YYYY-MM-DD`, optionally with `T` or a space and a time; or a time with seconds on its own.
    private static func dateTimeEnd(_ bytes: [UInt8], from start: Int) -> Int? {
        if let year = number(bytes, at: start, digits: 4), year.end < bytes.count, bytes[year.end] == 0x2d,
           let month = number(bytes, at: year.end + 1, digits: 2), (1 ... 12).contains(month.value),
           month.end < bytes.count, bytes[month.end] == 0x2d,
           let day = number(bytes, at: month.end + 1, digits: 2), (1 ... 31).contains(day.value) {
            if day.end < bytes.count, bytes[day.end] == 0x54 || bytes[day.end] == 0x20,
               let time = timeEnd(bytes, from: day.end + 1, needsSeconds: false), endsItem(bytes, time) {
                return time
            }
            return endsItem(bytes, day.end) ? day.end : nil
        }
        guard let time = timeEnd(bytes, from: start, needsSeconds: true), endsItem(bytes, time) else { return nil }
        return time
    }

    /// `HH:MM`, then `:SS`, a fraction of 1 to 9 digits after `.` or `,`, and `Z` or an offset `+HH`,
    /// `+HH:MM` or `-HHMM`.
    private static func timeEnd(_ bytes: [UInt8], from start: Int, needsSeconds: Bool) -> Int? {
        guard let hour = number(bytes, at: start, digits: 2), hour.value <= 23,
              hour.end < bytes.count, bytes[hour.end] == 0x3a,
              let minute = number(bytes, at: hour.end + 1, digits: 2), minute.value <= 59 else { return nil }
        var end = minute.end
        if end < bytes.count, bytes[end] == 0x3a, let second = number(bytes, at: end + 1, digits: 2),
           second.value <= 60 {
            end = second.end
            if end + 1 < bytes.count, bytes[end] == 0x2e || bytes[end] == 0x2c, isDigit(bytes[end + 1]) {
                var fraction = end + 1
                while fraction < bytes.count, fraction - end <= 9, isDigit(bytes[fraction]) { fraction += 1 }
                end = fraction
            }
        } else if needsSeconds {
            return nil
        }
        if end < bytes.count, bytes[end] == 0x5a {
            end += 1
        } else if end < bytes.count, bytes[end] == 0x2b || bytes[end] == 0x2d,
                  let zoneHour = number(bytes, at: end + 1, digits: 2), zoneHour.value <= 23 {
            let colon = zoneHour.end < bytes.count && bytes[zoneHour.end] == 0x3a ? 1 : 0
            if let zoneMinute = number(bytes, at: zoneHour.end + colon, digits: 2), zoneMinute.value <= 59 {
                end = zoneMinute.end
            } else {
                end = zoneHour.end
            }
        }
        return end
    }

    /// A URL at `start`: a scheme of up to ten letters and `://`, then its host (with a port, and whatever
    /// else stands before the first `/`, `?` or `#`) and its path up to `?`, `#` or a character that a URL
    /// does not hold. Returns where the host and the path end, or nil.
    private static func url(_ bytes: [UInt8], at start: Int) -> (host: Int, path: Int)? {
        guard startsWord(bytes, start) else { return nil }
        var end = start
        while end < bytes.count, end - start < 10, isUpper(bytes[end]) || isLower(bytes[end]) { end += 1 }
        guard end > start, end + 2 < bytes.count, bytes[end] == 0x3a, bytes[end + 1] == 0x2f, bytes[end + 2] == 0x2f
        else { return nil }
        // Space, a quote, `<` `>` `\` `^` `` ` `` `{` `|` `}`, a control or non-ASCII byte: no URL holds one.
        func endsURL(_ byte: UInt8) -> Bool {
            byte <= 0x20 || byte >= 0x7f || [0x22, 0x27, 0x3c, 0x3e, 0x5c, 0x5e, 0x60, 0x7b, 0x7c, 0x7d].contains(byte)
        }
        var host = end + 3
        while host < bytes.count, !endsURL(bytes[host]), ![0x2f, 0x3f, 0x23].contains(bytes[host]) { host += 1 }
        var path = host
        while path < bytes.count, !endsURL(bytes[path]), ![0x3f, 0x23].contains(bytes[path]) { path += 1 }
        return (host, path)
    }

    // MARK: Replaced

    /// The end of what is to be replaced from `start` on, or nil.
    private static func redactedEnd(_ bytes: [UInt8], from start: Int, weakRunEnd: inout Int) -> Int? {
        // Rule 1: a long unbroken run of hex digits, wherever it starts.
        let runEnd = hexRunEnd(bytes, from: start)
        if runEnd - start >= 16 { return runEnd }
        // Rule 4.
        if let end = escapesEnd(bytes, from: start) { return end }
        // Everything else only at the start of a word, so that ordinary words and numbers pass; but the hex
        // tail of a word glued to letters may head linked groups (`key7f 37 b9 ...`, rules 2 and 3).
        guard startsWord(bytes, start) else {
            return isHex(bytes[start]) && !isHex(bytes[start - 1]) ? groupsEnd(bytes, from: start) : nil
        }
        if let end = groupsEnd(bytes, from: start) ?? shortHexEnd(bytes, from: start, runEnd: runEnd) { return end }
        return base64End(bytes, from: start, weakRunEnd: &weakRunEnd)
    }

    /// `redactedEnd` for a key across the signs of a URL: rules 1, 2 (16 bytes, not a frame) and 4, and
    /// standard base64 that holds a `/` (`slashedEnd`). Rules 3, 5 and 6 would also take an address
    /// (`10.20.30.40:8080`) or the words of a path (`/api/v2/ring/upload-pending`); they judge a URL a piece
    /// at a time.
    private static func keyEnd(_ bytes: [UInt8], from start: Int) -> Int? {
        let runEnd = hexRunEnd(bytes, from: start)
        if runEnd - start >= 16 { return runEnd }
        if let end = escapesEnd(bytes, from: start) { return end }
        guard startsWord(bytes, start) || afterEscape(bytes, start) || (isHex(bytes[start]) && !isHex(bytes[start - 1]))
        else { return nil }
        if let end = groupsEnd(bytes, from: start, frames: false) { return end }
        guard var end = slashedEnd(bytes, from: start) else { return nil }
        // A key or a frame may start inside these 22 or 24 characters and run on past them
        // (`8443/keys/JBBdGhrL2BOw/R1cD...`): the later starts are tried as well.
        var inner = start + 1
        while inner < end {
            if let later = slashedEnd(bytes, from: inner), later > end { end = later }
            inner += 1
        }
        return end
    }

    /// Whole pieces of a URL between `/` that make 22 characters that could be 16 bytes (as rule 6(b)), with a
    /// capital among them, so not the words of a path (`v2/ring/upload-pending`); or 24 that start as a
    /// frame starting `24` does (as 6(c)). A key in standard base64 (`/keys/xDvK12wAipsKa1/JMxVKbQ==/install`),
    /// also glued to an escape (an IPv6 zone, `[fe80::1%25<key>]`).
    private static func slashedEnd(_ bytes: [UInt8], from start: Int) -> Int? {
        guard afterEscape(bytes, start)
            || startsWord(bytes, start) && (start == 0 || !isBase64Byte(bytes[start - 1]) || bytes[start - 1] == 0x2f)
        else { return nil }
        // Whole pieces: they end the run or stand before a `/` (or its escape).
        func endsPiece(_ end: Int) -> Bool {
            guard let next = base64CharacterEnd(bytes, at: end) else { return true }
            return next - end > 1 || bytes[end] == 0x2f
        }
        var end = start, count = 0, upper = false
        while count < 24, let next = base64CharacterEnd(bytes, at: end) {
            let byte = bytes[next - 1]
            upper = upper || isUpper(byte)
            count += 1
            end = next
            if count == 22, upper, [0x41, 0x51, 0x67, 0x77].contains(byte), endsPiece(end) {
                return padding(bytes, from: end).end
            }
        }
        // A frame starting `24` (as 6(c)): 18 bytes, `J` and a capital up to `P` first.
        guard count == 24, bytes[start] == 0x4a, (0x41 ... 0x50).contains(bytes[start + 1]), endsPiece(end) else {
            return nil
        }
        return padding(bytes, from: end).end
    }

    /// The `]` that closes an IPv6 address from `start` (after its `[`): three to nine groups of up to four
    /// hex digits parted by `:`, the last maybe an IPv4 address; or nil. Only one of fewer than 16 digits in
    /// all (`[2001:db8:1:2:3:4:5:6]`): eight full words hold 16 bytes, as a key written so does
    /// (`[7904:6175:...:ccf4]`), and one shortened by `::` holds too few for `keyEnd` to take.
    private static func ipv6End(_ bytes: [UInt8], from start: Int, before limit: Int) -> Int? {
        var end = start, groups = 1, digits = 0, total = 0, dotted = false
        while end < limit, bytes[end] != 0x5d {
            if bytes[end] == 0x3a, !dotted {
                groups += 1
                digits = 0
            } else if bytes[end] == 0x2e {
                dotted = true
            } else if isHex(bytes[end]), dotted || digits < 4 {
                digits += 1
                total += 1
            } else {
                return nil
            }
            end += 1
        }
        return end < limit && total < 16 && (3 ... 9).contains(groups) ? end : nil
    }

    /// The number of hex digits of the group that starts at `start` (without a `0x`), its end, and whether
    /// letters are glued after it. A group is a word of hex digits, or such digits glued to letters beyond
    /// `f`, as `f"key{k.hex(' ')}"` writes a key: the tail of a word (`key7f`) or its head (`f0ms`).
    private static func group(_ bytes: [UInt8], at start: Int) -> (digits: Int, end: Int, glued: Bool)? {
        guard start < bytes.count, startsWord(bytes, start) || !isHex(bytes[start - 1]) else { return nil }
        var first = start
        if start + 2 < bytes.count, bytes[start] == 0x30, bytes[start + 1] == 0x78 || bytes[start + 1] == 0x58 {
            first = start + 2
        }
        let end = hexRunEnd(bytes, from: first)
        guard end > first else { return nil }
        return (end - first, end, !endsWord(bytes, end))
    }

    /// Rules 2 and 3 (rule 2 alone without `frames`): linked groups from `start` on.
    private static func groupsEnd(_ bytes: [UInt8], from start: Int, frames: Bool = true) -> Int? {
        var held = 0  // bytes, a group of n digits counting n/2 rounded up
        // The same with each group counting 2 bytes at least, or 4: a group of three or four digits shows that
        // the chain is in 16-bit words, two of five to eight digits with a letter among them that it is in
        // 32-bit words, and a shorter group is then a word without its leading zeros (`68c0:47ef:71a7:e:...`,
        // `47f2a597 2e9cc2 ...`).
        var heldAs16 = 0, heldAs32 = 0
        var in16 = false
        var long = 0, lettered = false  // groups of five to eight digits, and a letter among them
        var lastEnd: Int?
        // Rule 3 looks at the groups of 2 to 8 digits at the head of the run.
        var frameGroups = 0
        var frameAllTwo = true
        var frameEnd: Int?
        var inFrame = true
        // What the first link holds, and how the groups after it read: a chain that starts in the hex tail
        // of a word glued to letters (`key7f 37 ...`) counts that tail only when it needs it (below).
        var first: (held: Int, as16: Int, as32: Int)?
        var in16Later = false
        var longLater = 0, letteredLater = false
        var full: Bool { held >= 16 || (in16 && heldAs16 >= 16) || (long >= 2 && lettered && heldAs32 >= 16) }
        var cursor = start
        while true {
            let linkEnd: Int
            var gluedAfter = false
            // (At `start` only in the hex tail of a word: the scrub keeps a date or time that starts a word
            // before it looks for groups.)
            if let kept = dateTimeEnd(bytes, from: cursor) {
                // A date or a time of day linked into the chain counts with its fields, so that it cannot
                // cut a key short (`44:1:...:8:12:34:56`); it is kept unless the chain makes 16 bytes.
                // It ends a frame.
                let fields = heldBytes(bytes, from: cursor, to: kept)
                held += fields
                heldAs16 += fields
                heldAs32 += fields
                inFrame = false
                linkEnd = kept
            } else if let found = group(bytes, at: cursor),
                      // Letters glued after it (`... 1c f0ms`) end the chain, and it counts only when the chain
                      // is short of 16 bytes without it, so that a word after a key stays (`... 1d 9a end`).
                      !found.glued || !full {
                let count = (found.digits + 1) / 2
                held += count
                heldAs16 += max(2, count)
                heldAs32 += max(4, count)
                if (3 ... 4).contains(found.digits) {
                    in16 = true
                    if cursor != start { in16Later = true }
                } else if (5 ... 8).contains(found.digits) {
                    // Decimal counts and durations (`146435 ms`) have no letter; a build number
                    // (`iOS 18.2 (22C152)`) stands alone.
                    let letter = bytes[found.end - found.digits ..< found.end].contains(where: { !isDigit($0) })
                    long += 1
                    lettered = lettered || letter
                    if cursor != start {
                        longLater += 1
                        letteredLater = letteredLater || letter
                    }
                }
                // Glued to letters, a group counts toward 16 bytes only, not toward a frame.
                if inFrame, !found.glued, (2 ... 8).contains(found.digits) {
                    frameGroups += 1
                    if found.digits != 2 { frameAllTwo = false }
                    frameEnd = found.end
                } else {
                    inFrame = false
                }
                linkEnd = found.end
                gluedAfter = found.glued
            } else {
                break
            }
            lastEnd = linkEnd
            if first == nil { first = (held, heldAs16, heldAs32) }
            if gluedAfter { break }
            // The separator: no letter or digit, and at most three characters that are not a space, a tab,
            // a quote or a backslash (`"44", "31"`, `\"44\", \"31\"`, `2f -> 11`). The link before it ends
            // a word, so the separator is never empty.
            var next = linkEnd
            var characters = 0
            while next < bytes.count, !isWordByte(bytes[next]) {
                if startsCharacter(bytes[next]), ![0x20, 0x09, 0x22, 0x27, 0x5c].contains(bytes[next]) {
                    characters += 1
                }
                if characters > 3 { break }
                next += 1
            }
            // A UUID ends the chain: it is 16 bytes on its own, and the app's ids are kept.
            guard characters <= 3, next < bytes.count, uuidEnd(bytes, from: next) == nil else { break }
            cursor = next
        }
        if !startsWord(bytes, start) {
            // From the hex tail of a word, only toward 16 bytes, and only when the chain makes them with the tail
            // and not without it; otherwise the scrub takes the chain from its next group on and keeps the word
            // whole (`write 44 31 ...`, `id 6f1c2a34-...`).
            guard full, let first else { return nil }
            let fullWithout = held - first.held >= 16 || (in16Later && heldAs16 - first.as16 >= 16)
                || (longLater >= 2 && letteredLater && heldAs32 - first.as32 >= 16)
            return fullWithout ? nil : lastEnd
        }
        if full, let lastEnd { return lastEnd }
        if frames, frameGroups >= 4 || (frameGroups >= 3 && frameAllTwo) { return frameEnd }
        return nil
    }

    /// The bytes that `bytes[start ..< end]` holds by rule 2's count, each run of hex digits a group.
    private static func heldBytes(_ bytes: [UInt8], from start: Int, to end: Int) -> Int {
        var held = 0
        var index = start
        while index < end {
            let runEnd = min(hexRunEnd(bytes, from: index), end)
            if runEnd > index {
                held += (runEnd - index + 1) / 2
                index = runEnd
            } else {
                index += 1
            }
        }
        return held
    }

    /// The end of one escape (`\xHH`, `%HH`) at `start`, or nil.
    private static func escapeEnd(_ bytes: [UInt8], at start: Int) -> Int? {
        if start + 3 < bytes.count, bytes[start] == 0x5c, bytes[start + 1] == 0x78 || bytes[start + 1] == 0x58,
           isHex(bytes[start + 2]), isHex(bytes[start + 3]) {
            return start + 4
        }
        if start + 2 < bytes.count, bytes[start] == 0x25, isHex(bytes[start + 1]), isHex(bytes[start + 2]) {
            return start + 3
        }
        return nil
    }

    /// The first escape within three bytes of `from` (no line break between), as (start, end).
    private static func nextEscape(_ bytes: [UInt8], from: Int) -> (start: Int, end: Int)? {
        var position = from
        while position < bytes.count, position - from <= 3 {
            if let end = escapeEnd(bytes, at: position) { return (position, end) }
            if isLineBreak(bytes[position]) { return nil }
            position += 1
        }
        return nil
    }

    /// The escape that ends at most three bytes before `position`, with no line break between, and starts
    /// at `floor` or later, as (start, end); or nil. `nextEscape` the other way round.
    private static func previousEscape(_ bytes: [UInt8], before position: Int, notBefore floor: Int)
        -> (start: Int, end: Int)? {
        var end = position
        while end > floor, position - end <= 3 {
            for length in [4, 3] where end - length >= floor && escapeEnd(bytes, at: end - length) == end {
                return (end - length, end)
            }
            if isLineBreak(bytes[end - 1]) { return nil }
            end -= 1
        }
        return nil
    }

    /// Rule 4: three or more escapes, from `start` (an escape, or a word of up to three characters
    /// before one) to the end of the last.
    private static func escapesEnd(_ bytes: [UInt8], from start: Int) -> Int? {
        guard let first = nextEscape(bytes, from: start) else { return nil }
        if first.start > start {
            // The printable bytes of a Python-style string before its first escape.
            guard startsWord(bytes, start),
                  !bytes[start ..< first.start].contains(where: { $0 == 0x20 || $0 == 0x09 }) else { return nil }
        }
        var count = 1
        var end = first.end
        while let next = nextEscape(bytes, from: end) {
            count += 1
            end = next.end
        }
        return count >= 3 ? end : nil
    }

    /// Rule 7's literals, left to right: where each `b` is, where its inside starts and where it ends.
    /// The search goes on after the end of each literal. A literal's inside ends at the first unescaped
    /// quote of its kind, and the quote of a later opener of that kind is one, so the insides scanned for
    /// one kind (`'`, `"`, `\"`) never overlap: each byte is scanned at most three times, and the search is
    /// linear.
    private static func bytesLiterals(_ bytes: [UInt8]) -> [(open: Int, inside: Int, end: Int)] {
        var found: [(open: Int, inside: Int, end: Int)] = []
        var index = 0
        while index < bytes.count {
            if let literal = bytesLiteral(bytes, at: index) {
                found.append((index, literal.inside, literal.end))
                index = literal.end
            } else {
                index += 1
            }
        }
        return found
    }

    /// Rule 7: a Python bytes literal at `start` whose inside holds a `\x` escape or 8 or more characters,
    /// as where its inside starts and where it ends (at the closing quote, a line break or the end of the
    /// message).
    private static func bytesLiteral(_ bytes: [UInt8], at start: Int) -> (inside: Int, end: Int)? {
        guard start + 1 < bytes.count, bytes[start] == 0x62 || bytes[start] == 0x42 else { return nil }
        // `b'` or `b"`, or `b\"` as JSON writes the second (its inside escaped once more, closed by `\"`).
        let escapedQuote = start + 2 < bytes.count && bytes[start + 1] == 0x5c && bytes[start + 2] == 0x22
        let quote = escapedQuote ? 0x22 : bytes[start + 1]
        guard quote == 0x27 || quote == 0x22 else { return nil }
        var end = escapedQuote ? start + 3 : start + 2
        var escaped = false
        var doubled = false  // a `\\xHH` came first: the inside is escaped once more, each backslash doubled
        var backslashes = 0  // right before `end`
        while end < bytes.count, !isLineBreak(bytes[end]) {
            let byte = bytes[end]
            // The quote closes unless the backslashes before it escape it: an odd number, or, when escaped
            // once more or before the first escape shows which, two more than a multiple of four (`\\'`).
            // `\\x` is a backslash and an `x`, but `\\xHH` is an escape escaped once more.
            if byte == quote, escapedQuote ? backslashes % 2 == 1 : backslashes % (escaped && !doubled ? 2 : 4) == 0 {
                if escapedQuote { end -= 1 }
                break
            }
            if byte == 0x5c {
                backslashes += 1
            } else {
                if byte == 0x78 || byte == 0x58 {
                    if backslashes % 2 == 1 {
                        escaped = true
                    } else if backslashes % 4 == 2, end + 2 < bytes.count, isHex(bytes[end + 1]), isHex(bytes[end + 2]) {
                        if !escaped { doubled = true }
                        escaped = true
                    }
                }
                backslashes = 0
            }
            end += 1
        }
        let inside = escapedQuote ? start + 3 : start + 2
        return escaped || end - inside >= 8 ? (inside, end) : nil
    }

    /// Rule 5: 8 to 15 hex digits as a word of their own, with a digit and a letter among them.
    private static func shortHexEnd(_ bytes: [UInt8], from start: Int, runEnd: Int) -> Int? {
        guard runEnd - start >= 8, endsWord(bytes, runEnd) else { return nil }
        let run = bytes[start ..< runEnd]
        return run.contains(where: isDigit) && !run.allSatisfy(isDigit) ? runEnd : nil
    }

    /// Rule 6, its bytes as they stand (`\/` and `%2F` are signs, `%2F` holds a digit and a capital).
    /// `weakRunEnd` is where the last run that failed the rule ended, or where a tail of it that (c) takes
    /// starts. A word start before it lies inside that run, and its run is a tail of that run with the same
    /// end; a tail fails as well, as every condition but (c) only gets harder for it: for (a) fewer bytes,
    /// no kind of byte the run lacked, the same padding and no capital followed by anything new; for (b)
    /// some of the run's 22 characters with the same verdict, as a tail starts after a sign. (A word start
    /// inside a `%2F` reads it as `2F`; such a tail is skipped too.) So it is not scanned again: without
    /// this each word start in a long run (`Gh-Gh-...`) scanned the rest of the run, and 40 KB took minutes.
    private static func base64End(_ bytes: [UInt8], from start: Int, weakRunEnd: inout Int) -> Int? {
        guard start >= weakRunEnd else { return nil }
        let bodyEnd = base64BodyEnd(bytes, from: start)
        let run = bytes[start ..< bodyEnd]
        let (end, pads) = padding(bytes, from: bodyEnd)
        // (c) A frame starting `24`, whatever its letters.
        if frameStart(bytes, at: start, bodyEnd: bodyEnd) { return end }
        if run.count >= 16, run.contains(where: isUpper), run.contains(where: isLower) {
            if pads > 0 || run.contains(where: { !isUpper($0) && !isLower($0) }) { return end }
            // No digit, sign or padding: a camel-case word has a small letter after each capital.
            if run.count >= 22, zip(run, run.dropFirst()).contains(where: { isUpper($0.0) && !isLower($0.1) }) {
                return end
            }
        }
        // What that leaves of a key (no capital, no small letter, or letters that read as camel case): any 22
        // characters that could be 16 bytes in base64 (their last is one of the four that end those) and end
        // the run or stand before a sign (`/keys/<key>/install`). Each is looked at once, so this is linear.
        var starts = [start]  // where each character starts, then the end of the run
        while let last = starts.last, last < bodyEnd, let next = base64CharacterEnd(bytes, at: last) {
            starts.append(next)
        }
        for index in starts.indices.dropFirst(22) {
            let from = starts[index - 22], to = starts[index]
            guard [0x41, 0x51, 0x67, 0x77].contains(bytes[to - 1]) else { continue }
            // The letters and digits glued to them, after them and before them (none when they start with a
            // sign), up to the ends of the run or a sign; four of each at most are counted.
            var after = index
            while after < starts.count - 1, after - index < 4, isWordByte(bytes[starts[after]]) { after += 1 }
            var before = index - 22
            while before > 0, index - 22 - before < 4, isWordByte(bytes[from]), isWordByte(bytes[starts[before - 1]]) {
                before -= 1
            }
            // Nearly a word or a part between signs of its own: at most three glued to them in all, as a format
            // string glues a key to a word (`key<key>`, `<key>ms`, `x<key>y`).
            if after - index + index - 22 - before <= 3 { return end }
            let key = bytes[from ..< to]
            if after == index,
               (to == bodyEnd && pads == 2) || key.contains(where: isDigit) || key.filter(isUpper).count >= 3
                // After a word that ends in `key`, as `f"v2key{k}"` writes it.
                || (from - start >= 3 && bytes[from - 3 ..< from].map { $0 | 0x20 } == Array("key".utf8)) {
                return end
            }
        }
        // (c) may hold for a tail of the run after a sign (`TX/<frame>`, `SENT/<frame>`): the scrub judges the
        // run again from the first such tail on.
        let frame = starts.dropFirst().dropLast().first(where: { frameStart(bytes, at: $0, bodyEnd: bodyEnd) })
        weakRunEnd = frame ?? bodyEnd
        return nil
    }

    /// Rule 6(c)'s start: `J` and a capital up to `P` at a word start, with 16 bytes or more of the run.
    private static func frameStart(_ bytes: [UInt8], at start: Int, bodyEnd: Int) -> Bool {
        bodyEnd - start >= 16 && startsWord(bytes, start) && bytes[start] == 0x4a
            && (0x41 ... 0x50).contains(bytes[start + 1])
    }

    /// The end of the base64 characters from `start` on, up to `limit`. A kept item after a `-` or `_`
    /// (`batch-<uuid>`) is not taken into the run.
    private static func base64BodyEnd(_ bytes: [UInt8], from start: Int, before limit: Int = .max) -> Int {
        var end = start
        while end < limit, let next = base64CharacterEnd(bytes, at: end),
              end == start || readableEnd(bytes, from: end) == nil {
            end = next
        }
        return end
    }

    /// The end of one base64 character at `start`: a base64 byte, or `/` or `+` as JSON (`\/`) or a URL
    /// (`%2F`, `%2B`, either case) writes it; or nil.
    private static func base64CharacterEnd(_ bytes: [UInt8], at start: Int) -> Int? {
        guard start < bytes.count else { return nil }
        if isBase64Byte(bytes[start]) { return start + 1 }
        if bytes[start] == 0x5c, start + 1 < bytes.count, bytes[start + 1] == 0x2f { return start + 2 }
        if start + 2 < bytes.count, bytes[start] == 0x25, bytes[start + 1] == 0x32,
           [0x42, 0x62, 0x46, 0x66].contains(bytes[start + 2]) {
            return start + 3
        }
        return nil
    }

    /// The end of up to two `=` of padding at `start`, each as it is or as a URL writes it (`%3D`), and
    /// how many there are.
    private static func padding(_ bytes: [UInt8], from start: Int) -> (end: Int, count: Int) {
        var end = start
        var count = 0
        while count < 2 {
            if end < bytes.count, bytes[end] == 0x3d {
                end += 1
            } else if end + 2 < bytes.count, bytes[end] == 0x25, bytes[end + 1] == 0x33,
                      bytes[end + 2] == 0x44 || bytes[end + 2] == 0x64 {
                end += 3
            } else {
                break
            }
            count += 1
        }
        return (end, count)
    }
}

/// Where scrubbed lines go. The app uses the system log; tests use a recorder.
public protocol LogSink: Sendable {
    func write(category: String, message: String)
}

/// `Log` for RingCore and the app: scrubs, then writes to the sink. Not called `OSLog`, which is a class of
/// the `os` module this file imports.
public struct SystemLog: Log {
    public static let subsystem = "org.crackedoura.ring"
    private let sink: LogSink

    public init() { self.sink = SystemLogSink() }

    public init(sink: LogSink) { self.sink = sink }

    public func note(_ category: String, _ message: String) {
        sink.write(category: LogScrubber.category(category), message: LogScrubber.scrub(message))
    }
}

/// The same lines to two sinks: the system log and the file the owner can send (SyncLogFile.swift).
public struct BothLogSinks: LogSink {
    private let first: LogSink, second: LogSink

    public init(_ first: LogSink, _ second: LogSink) { (self.first, self.second) = (first, second) }

    public func write(category: String, message: String) {
        first.write(category: category, message: message)
        second.write(category: category, message: message)
    }
}

/// The unified system log on Apple platforms; standard error elsewhere.
public struct SystemLogSink: LogSink {
    public init() {}

    public func write(category: String, message: String) {
        #if canImport(os)
        // The message is already scrubbed and holds no personal data by the rule above, so it is public:
        // a private message would show as "<private>" in a sysdiagnose and be useless for [M] measurements.
        Logger(subsystem: SystemLog.subsystem, category: category).notice("\(message, privacy: .public)")
        #else
        FileHandle.standardError.write(Data("[\(category)] \(message)\n".utf8))
        #endif
    }
}
