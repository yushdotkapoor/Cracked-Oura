// The summary that ends an extended fetch (design v3 G2): a 0x2f frame whose payload is
// `42 | n u16 | progress u8 | bytes_left u32 | buffer u8 | result u8`, all little-endian.

public struct FetchSummary: Equatable, Sendable {
    /// The ring's record count. Logged against the parsed count; a mismatch has no effect [M 9].
    public var count: UInt16
    public var progress: UInt8
    public var bytesLeft: UInt32
    public var buffer: UInt8
    /// 00 success; ff the ring refused the start (G2).
    public var result: UInt8

    public init(count: UInt16, progress: UInt8, bytesLeft: UInt32, buffer: UInt8, result: UInt8) {
        self.count = count
        self.progress = progress
        self.bytesLeft = bytesLeft
        self.buffer = buffer
        self.result = result
    }

    /// The summary in `frame`, or nil when the frame is not one: tag 0x2f, payload[0] == 0x42 and a
    /// payload of at least 10 bytes.
    public static func parse(_ frame: Frame) -> FetchSummary? {
        let p = frame.payload
        guard frame.tag == 0x2f, p.count >= 10, p[0] == 0x42 else { return nil }
        return FetchSummary(
            count: UInt16(p[1]) | UInt16(p[2]) << 8,
            progress: p[3],
            bytesLeft: UInt32(p[4]) | UInt32(p[5]) << 8 | UInt32(p[6]) << 16 | UInt32(p[7]) << 24,
            buffer: p[8],
            result: p[9])
    }
}
