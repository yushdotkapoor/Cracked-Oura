// AESCipher: one AES-128 block encryption, no padding, no chaining (design v3 G5 "Parts").
//
// On Apple platforms the block is encrypted by CommonCrypto (AES-128-ECB, no padding, one block), as the
// design names. Where CommonCrypto does not exist (the Linux server, where the logic is built and
// tested) the same block is encrypted by `SoftwareAES128`, a plain FIPS-197 implementation. Both are
// checked against the same vectors; on the Mac the tests also compare them with each other.

import RingCore

#if canImport(CommonCrypto)
import CommonCrypto
#endif

public enum AESCipherError: Error, Equatable {
    /// The key is not exactly 16 bytes.
    case keyLength
    /// The input is not exactly one 16-byte block.
    case blockLength
    /// CommonCrypto reported a status other than success, or wrote something other than 16 bytes.
    case system(Int32)
}

public struct AESCipher: BlockCipher {
    public init() {}

    public func encryptBlock(key: [UInt8], block: [UInt8]) throws -> [UInt8] {
        guard key.count == 16 else { throw AESCipherError.keyLength }
        guard block.count == 16 else { throw AESCipherError.blockLength }
        #if canImport(CommonCrypto)
        return try Self.commonCryptoEncrypt(key: key, block: block)
        #else
        return SoftwareAES128.encryptBlock(key: key, block: block)
        #endif
    }

    #if canImport(CommonCrypto)
    static func commonCryptoEncrypt(key: [UInt8], block: [UInt8]) throws -> [UInt8] {
        // ECB without kCCOptionPKCS7Padding: exactly one block in, one block out.
        var output = [UInt8](repeating: 0, count: 16 + kCCBlockSizeAES128)
        var moved = 0
        let capacity = output.count
        let status = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                             key, key.count, nil, block, block.count, &output, capacity, &moved)
        guard status == kCCSuccess, moved == 16 else { throw AESCipherError.system(Int32(status)) }
        return Array(output[0 ..< 16])
    }
    #endif
}

/// AES-128 encryption of one block as FIPS-197 writes it. The S-box is computed, not typed in.
/// It is not constant-time; the app on the phone uses CommonCrypto.
enum SoftwareAES128 {
    static let sbox: [UInt8] = {
        // The multiplicative inverse in GF(2^8) followed by the affine transformation (FIPS-197 5.1.1).
        var box = [UInt8](repeating: 0, count: 256)
        var p: UInt8 = 1
        var q: UInt8 = 1
        repeat {
            // p runs through every non-zero element (multiply by 3); q is its inverse (divide by 3).
            p = p ^ (p << 1) ^ ((p & 0x80) != 0 ? 0x1b : 0)
            q ^= q << 1
            q ^= q << 2
            q ^= q << 4
            if (q & 0x80) != 0 { q ^= 0x09 }
            let x = q ^ rotl(q, 1) ^ rotl(q, 2) ^ rotl(q, 3) ^ rotl(q, 4)
            box[Int(p)] = x ^ 0x63
        } while p != 1
        box[0] = 0x63
        return box
    }()

    private static func rotl(_ value: UInt8, _ count: UInt8) -> UInt8 {
        (value << count) | (value >> (8 - count))
    }

    private static func xtime(_ value: UInt8) -> UInt8 {
        (value << 1) ^ ((value & 0x80) != 0 ? 0x1b : 0)
    }

    /// The eleven round keys, 16 bytes each.
    static func expandKey(_ key: [UInt8]) -> [[UInt8]] {
        precondition(key.count == 16)
        var words = key
        var rcon: UInt8 = 1
        for index in stride(from: 16, to: 176, by: 4) {
            var temp = Array(words[(index - 4) ..< index])
            if index % 16 == 0 {
                temp = [sbox[Int(temp[1])] ^ rcon, sbox[Int(temp[2])], sbox[Int(temp[3])], sbox[Int(temp[0])]]
                rcon = xtime(rcon)
            }
            for offset in 0 ..< 4 { words.append(words[index - 16 + offset] ^ temp[offset]) }
        }
        return stride(from: 0, to: 176, by: 16).map { Array(words[$0 ..< $0 + 16]) }
    }

    static func encryptBlock(key: [UInt8], block: [UInt8]) -> [UInt8] {
        precondition(key.count == 16 && block.count == 16)
        let roundKeys = expandKey(key)
        // The state is column-major: byte i is row i % 4 of column i / 4, the order of the input.
        var state = zip(block, roundKeys[0]).map { $0 ^ $1 }
        for round in 1 ... 10 {
            // SubBytes and ShiftRows: row r moves left by r columns.
            var next = [UInt8](repeating: 0, count: 16)
            for column in 0 ..< 4 {
                for row in 0 ..< 4 {
                    next[column * 4 + row] = sbox[Int(state[((column + row) % 4) * 4 + row])]
                }
            }
            if round != 10 {
                // MixColumns.
                for column in 0 ..< 4 {
                    let a = Array(next[column * 4 ..< column * 4 + 4])
                    let all = a[0] ^ a[1] ^ a[2] ^ a[3]
                    for row in 0 ..< 4 {
                        next[column * 4 + row] = a[row] ^ all ^ xtime(a[row] ^ a[(row + 1) % 4])
                    }
                }
            }
            state = zip(next, roundKeys[round]).map { $0 ^ $1 }
        }
        return state
    }
}
