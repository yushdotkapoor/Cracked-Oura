// Key hashes (design v3 C): SHA-256 over the raw key bytes as 64 lowercase hex characters; the
// fingerprint is its first 16 characters.

public enum KeyHash {
    public static func sha256Hex(key: [UInt8], digest: RingDigest) -> String {
        lowercaseHex(digest.sha256(key))
    }

    public static func fingerprint(key: [UInt8], digest: RingDigest) -> String {
        String(sha256Hex(key: key, digest: digest).prefix(16))
    }
}

func lowercaseHex(_ bytes: [UInt8]) -> String {
    let digits = Array("0123456789abcdef".utf8)
    var out: [UInt8] = []
    out.reserveCapacity(bytes.count * 2)
    for byte in bytes {
        out.append(digits[Int(byte >> 4)])
        out.append(digits[Int(byte & 0x0f)])
    }
    return String(decoding: out, as: UTF8.self)
}
