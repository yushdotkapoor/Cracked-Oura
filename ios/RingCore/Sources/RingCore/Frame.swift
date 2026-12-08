// Frames: the `[tag][len][payload]` unit of every write to the ring and every notification from it
// (design v3 G2, "Frames").

/// One frame: a tag byte, a length byte and `payload.count` bytes.
public struct Frame: Equatable, Sendable {
    public let tag: UInt8
    public let payload: [UInt8]

    public init(tag: UInt8, payload: [UInt8]) {
        self.tag = tag
        self.payload = payload
    }

    /// The wire bytes `[tag, len, payload...]`. A frame's length is one byte, so the payload must be at
    /// most 255 bytes; every frame RingCore builds is far shorter, and a longer one is a programming error.
    public func encoded() -> [UInt8] {
        precondition(payload.count <= 255, "a frame payload is at most 255 bytes")
        return [tag, UInt8(payload.count)] + payload
    }
}

public enum FrameError: Error {
    /// Bytes at the end of a notification do not form a whole frame.
    case leftoverBytes
}

/// Splits one notification into frames.
///
/// Strict (`lenient: false`): the notification must be a sequence of whole frames; any trailing bytes
/// that do not form a whole frame throw `FrameError.leftoverBytes`. The caller treats that as a damaged
/// fetch when the notification belongs to one.
///
/// Lenient (`lenient: true`, only for single replies that are not 0x2f frames, such as the product-info
/// read): a first frame whose declared length exceeds the bytes present takes the bytes present ("rings
/// occasionally pad frames"), and bytes after a complete frame are ignored. Whole frames before any
/// trailing bytes are all returned. Leniency never applies to a notification whose first byte is 0x2f or
/// that holds a 0x2f frame, even a partial one: such a notification is always parsed strictly.
public enum FrameParser {
    public static func parse(_ notification: [UInt8], lenient: Bool) throws -> [Frame] {
        var frames: [Frame] = []
        var index = 0
        let count = notification.count
        while index < count {
            let tag = notification[index]
            let remaining = count - index
            if remaining >= 2 {
                let length = Int(notification[index + 1])
                if remaining - 2 >= length {
                    let start = index + 2
                    frames.append(Frame(tag: tag, payload: Array(notification[start ..< start + length])))
                    index = start + length
                    continue
                }
            }
            // Bytes from `index` to the end do not form a whole frame.
            guard lenient, tag != 0x2f, !frames.contains(where: { $0.tag == 0x2f }) else {
                throw FrameError.leftoverBytes
            }
            if frames.isEmpty {
                // The first frame is short: it takes the bytes present. A lone byte holds no length.
                guard remaining >= 2 else { throw FrameError.leftoverBytes }
                return [Frame(tag: tag, payload: Array(notification[(index + 2)...]))]
            }
            return frames  // bytes after a complete frame are ignored
        }
        return frames
    }
}
