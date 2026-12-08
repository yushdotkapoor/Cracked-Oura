// The application authentication block (design v3 G "Replies used below"; WP6a's AESCipher supplies the
// cipher). The ring sends a 15-byte nonce; the block is the AES-128 encryption under the 16-byte key of
// the nonce padded to one block with PKCS#7, which for 15 bytes is a single 0x01.

public enum AuthError: Error, Equatable {
    /// The nonce is not exactly 15 bytes ("any other length is an error").
    case nonceLength
    /// The key is not exactly 16 bytes.
    case keyLength
    /// The cipher returned something other than one 16-byte block.
    case blockLength
}

public enum Auth {
    public static func block(nonce: [UInt8], key: [UInt8], cipher: BlockCipher) throws -> [UInt8] {
        guard nonce.count == 15 else { throw AuthError.nonceLength }
        guard key.count == 16 else { throw AuthError.keyLength }
        let output = try cipher.encryptBlock(key: key, block: nonce + [0x01])
        guard output.count == 16 else { throw AuthError.blockLength }
        return output
    }
}
