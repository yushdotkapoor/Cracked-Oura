// The envelope algorithm of design v3 G2: chunk frames of one extended fetch, joined and cut into
// length-prefixed envelopes, each holding bundled records with millisecond timestamps.

/// One record as the ring delivered it. Identity is (tag, ringMs, body); `ctl` is kept as delivered.
public struct RingRecord: Equatable, Sendable {
    public var ringMs: UInt64
    public var tag: UInt8
    public var ctl: UInt8
    public var body: [UInt8]

    public init(ringMs: UInt64, tag: UInt8, ctl: UInt8, body: [UInt8]) {
        self.ringMs = ringMs
        self.tag = tag
        self.ctl = ctl
        self.body = body
    }
}

/// The result of one fetch. A damaged fetch is discarded whole (G2 rule 7), so when `damaged` is true
/// `records` is empty.
public struct FetchParse: Sendable {
    public var records: [RingRecord]
    public var damaged: Bool
    /// Records left out of `records`, in delivery order: each was more than 180 days above every ring_ms the
    /// fetch delivered before it, or is a delta from such a record. Such
    /// a jump no longer damages the fetch (critic-far-future-record-cursor-1): one stored on the ring would
    /// otherwise damage every fetch from that cursor for good.
    public var skipped: [RingRecord]
    /// For each record of `skipped`, how many of `records` were delivered before it.
    public var skippedAt: [Int]

    public init(records: [RingRecord], damaged: Bool, skipped: [RingRecord] = [], skippedAt: [Int] = []) {
        self.records = records
        self.damaged = damaged
        self.skipped = skipped
        self.skippedAt = skippedAt
    }
}

/// Joins the chunk frames of one fetch. Make one per fetch, `push` the payload of every chunk frame in
/// arrival order, then call `finish` when the summary arrives.
///
/// `chunkPayload` is the payload of a chunk frame (tag 0x2f), which begins with the sub-tag 0x43; the
/// parser drops that byte and joins what follows (G2 rule 1). A payload that does not begin with 0x43 makes
/// the fetch damaged.
public struct EnvelopeParser {
    /// A varint below this is a delta from the previous record of the same envelope (G2 rule 4).
    static let deltaLimit: UInt64 = 100_000_000
    /// No `ringMs`, and no sum, may reach 2^53 (G2 rule 6).
    static let ringMsLimit: UInt64 = 1 << 53
    /// A record more than 180 days above every ring_ms delivered before it in the same fetch is skipped (G2
    /// rule 6, changed by WP-D from damage to a skip).
    static let maxForwardJumpMs: UInt64 = 15_552_000_000
    static let chunkSubTag: UInt8 = 0x43
    static let minTag: UInt8 = 0x41

    private var lengthBytes: [UInt8] = []      // a partial u16 length prefix
    private var expected: Int?                 // the length of the envelope being filled
    private var envelope: [UInt8] = []
    private var records: [RingRecord] = []
    private var skipped: [RingRecord] = []
    private var skippedAt: [Int] = []
    private var highestMs: UInt64?             // skipped ones included; a max, so only a far-past FIRST record can hide the next envelope
    /// The marker's (tag, ring_ms): records before its record are no reference (WP-D2, drain-6).
    private var referenceFrom: (tag: UInt8, ringMs: UInt64)?
    private var damaged = false
    /// Length prefixes read, empty envelopes included: for the drain's per-fetch log line only [M 5].
    public private(set) var envelopes = 0

    /// `referenceFrom`: the marker of a fetch from it. Records delivered before the marker's record are replays,
    /// dropped anyway; they neither raise the 180-day reference nor are skipped, so that a stored far-future
    /// record before the marker cannot let another far one after it through (audit drain-6).
    public init(referenceFrom: (tag: UInt8, ringMs: UInt64)? = nil) {
        self.referenceFrom = referenceFrom
    }

    public mutating func push(chunkPayload: [UInt8]) {
        guard !damaged else { return }
        guard chunkPayload.first == Self.chunkSubTag else {
            damaged = true
            return
        }
        var index = 1
        let count = chunkPayload.count
        while index < count && !damaged {
            if expected == nil {
                lengthBytes.append(chunkPayload[index])
                index += 1
                if lengthBytes.count == 2 {
                    envelopes += 1
                    let length = Int(lengthBytes[0]) | Int(lengthBytes[1]) << 8
                    lengthBytes.removeAll()
                    envelope.removeAll(keepingCapacity: true)
                    if length > 0 { expected = length }   // L = 0 is an empty envelope
                }
                continue
            }
            let need = expected! - envelope.count
            let take = min(need, count - index)
            envelope.append(contentsOf: chunkPayload[index ..< index + take])
            index += take
            if envelope.count == expected! {
                parseEnvelope()
                expected = nil
                envelope.removeAll(keepingCapacity: true)
            }
        }
    }

    /// Ends the fetch. A partial length prefix or a partial envelope left in the joiner makes it damaged.
    public mutating func finish() -> FetchParse {
        if !lengthBytes.isEmpty || expected != nil { damaged = true }
        return damaged ? FetchParse(records: [], damaged: true) : FetchParse(records: records, damaged: false, skipped: skipped, skippedAt: skippedAt)
    }

    /// Records follow each other as `ctl | tag | ext_len | ext bytes`; the ext bytes are a LEB128 varint of
    /// at most 10 bytes, then the body. Parsing ends when fewer than 3 bytes remain (rule 5).
    private mutating func parseEnvelope() {
        var index = 0
        var previousInEnvelope: UInt64?
        var previousSkipped = false
        while envelope.count - index >= 3 {
            let ctl = envelope[index]
            let tag = envelope[index + 1]
            let extLength = Int(envelope[index + 2])
            let extStart = index + 3
            let extEnd = extStart + extLength
            guard tag >= Self.minTag, extEnd <= envelope.count,
                  let (value, used) = Self.varint(envelope[extStart ..< extEnd])
            else {
                damaged = true
                return
            }
            var ringMs = value
            var skip = false
            if let previous = previousInEnvelope, value < Self.deltaLimit {
                ringMs = previous + value   // far below 2^64: below 2^53 plus 10^8 for each record before it
                skip = previousSkipped   // a delta from a skipped record shares its corrupt base
                // Past 2^53 is damage, unless it continues a skipped chain: a stored base near 2^53 would
                // damage every fetch while it stays in the buffer (round 3 item 12).
                guard ringMs < Self.ringMsLimit || skip else {
                    damaged = true
                    return
                }
            }
            // The first record of a fetch is checked against nothing: a fetch with no marker starts at 0 today.
            // WP-R requirement: a fetch with no marker that starts above 0 seeds `highestMs` with its start; never
            // with start 0, or a re-read from 0 skips the first record of every ring counting past 180 days.
            if let marker = referenceFrom, tag == marker.tag, ringMs == marker.ringMs { referenceFrom = nil }
            let reference = referenceFrom == nil
            if reference, let highest = highestMs, ringMs > highest, ringMs - highest > Self.maxForwardJumpMs { skip = true }
            let record = RingRecord(ringMs: ringMs, tag: tag, ctl: ctl, body: Array(envelope[(extStart + used) ..< extEnd]))
            if skip {
                skipped.append(record)
                skippedAt.append(records.count)
            } else {
                records.append(record)
            }
            if reference { highestMs = max(highestMs ?? 0, ringMs) }
            previousInEnvelope = ringMs
            previousSkipped = skip
            index = extEnd
        }
    }

    /// A LEB128 varint at the start of `bytes`: its value and the number of bytes it used. Nil when it does
    /// not end within `bytes` or within 10 bytes, or when its value is 2^53 or more.
    static func varint(_ bytes: ArraySlice<UInt8>) -> (UInt64, Int)? {
        var value: UInt64 = 0
        var used = 0
        for byte in bytes.prefix(10) {
            let shift = 7 * used
            let bits = UInt64(byte & 0x7f)
            used += 1
            if bits != 0 {
                // Bits at or above position 53 would make the value 2^53 or more.
                guard shift < 53, bits >> UInt64(53 - shift) == 0 else { return nil }
                value |= bits << UInt64(shift)
            }
            if byte & 0x80 == 0 { return (value, used) }
        }
        return nil
    }
}
