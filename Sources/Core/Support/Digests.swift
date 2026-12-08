// SPDX-License-Identifier: GPL-3.0-only
//
// 摘要函数：MD5 / SHA1 / SHA256 / SHA512 走 CommonCrypto，SM3 用纯 Swift 实现
// （CommonCrypto 没有 SM3，Android 端用的是 BouncyCastle）。
//
import Foundation
import CommonCrypto

func md5(_ value: [UInt8]) -> [UInt8] {
    var out = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
    out.withUnsafeMutableBytes { buffer in
        _ = CC_MD5(value, CC_LONG(value.count), buffer.baseAddress)
    }
    return out
}

func sha1(_ value: [UInt8]) -> [UInt8] {
    var out = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
    out.withUnsafeMutableBytes { buffer in
        _ = CC_SHA1(value, CC_LONG(value.count), buffer.baseAddress)
    }
    return out
}

func sha256(_ value: [UInt8]) -> [UInt8] {
    var out = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
    out.withUnsafeMutableBytes { buffer in
        _ = CC_SHA256(value, CC_LONG(value.count), buffer.baseAddress)
    }
    return out
}

func sha512(_ value: [UInt8]) -> [UInt8] {
    var out = [UInt8](repeating: 0, count: Int(CC_SHA512_DIGEST_LENGTH))
    out.withUnsafeMutableBytes { buffer in
        _ = CC_SHA512(value, CC_LONG(value.count), buffer.baseAddress)
    }
    return out
}

/// 按名字取摘要（对照 Kotlin 的 digest("MD5", ...)）
func digest(_ algorithm: String, _ value: [UInt8]) -> [UInt8] {
    switch algorithm.uppercased() {
    case "MD5": return md5(value)
    case "SHA-1", "SHA1": return sha1(value)
    case "SHA-256", "SHA256": return sha256(value)
    case "SHA-512", "SHA512": return sha512(value)
    case "SM3": return sm3(value)
    default: preconditionFailure("不支持的摘要算法：\(algorithm)")
    }
}

// MARK: - SM3

private let sm3IV: [UInt32] = [
    0x7380166f, 0x4914b2b9, 0x172442d7, 0xda8a0600,
    0xa96f30bc, 0x163138aa, 0xe38dee4d, 0xb0fb0e4e,
]

@inline(__always) private func sm3Rotl(_ x: UInt32, _ n: Int) -> UInt32 {
    let s = UInt32(n & 31)
    return s == 0 ? x : ((x << s) | (x >> (32 - s)))
}

@inline(__always) private func sm3P0(_ x: UInt32) -> UInt32 { x ^ sm3Rotl(x, 9) ^ sm3Rotl(x, 17) }
@inline(__always) private func sm3P1(_ x: UInt32) -> UInt32 { x ^ sm3Rotl(x, 15) ^ sm3Rotl(x, 23) }

@inline(__always) private func sm3FF(_ j: Int, _ x: UInt32, _ y: UInt32, _ z: UInt32) -> UInt32 {
    j < 16 ? (x ^ y ^ z) : ((x & y) | (x & z) | (y & z))
}

@inline(__always) private func sm3GG(_ j: Int, _ x: UInt32, _ y: UInt32, _ z: UInt32) -> UInt32 {
    j < 16 ? (x ^ y ^ z) : ((x & y) | (~x & z))
}

func sm3(_ message: [UInt8]) -> [UInt8] {
    var data = message
    let bitLength = UInt64(message.count) * 8
    data.append(0x80)
    while data.count % 64 != 56 { data.append(0) }
    for i in stride(from: 56, through: 0, by: -8) {
        data.append(UInt8((bitLength >> UInt64(i)) & 0xff))
    }

    var v = sm3IV
    var w = [UInt32](repeating: 0, count: 68)
    var w1 = [UInt32](repeating: 0, count: 64)

    var offset = 0
    while offset < data.count {
        for j in 0..<16 {
            var word: UInt32 = 0
            for k in 0..<4 { word = (word << 8) | UInt32(data[offset + j * 4 + k]) }
            w[j] = word
        }
        for j in 16..<68 {
            w[j] = sm3P1(w[j - 16] ^ w[j - 9] ^ sm3Rotl(w[j - 3], 15)) ^ sm3Rotl(w[j - 13], 7) ^ w[j - 6]
        }
        for j in 0..<64 { w1[j] = w[j] ^ w[j + 4] }

        var a = v[0], b = v[1], c = v[2], d = v[3]
        var e = v[4], f = v[5], g = v[6], h = v[7]

        for j in 0..<64 {
            let tj: UInt32 = j < 16 ? 0x79cc4519 : 0x7a879d8a
            let ss1 = sm3Rotl((sm3Rotl(a, 12) &+ e &+ sm3Rotl(tj, j % 32)), 7)
            let ss2 = ss1 ^ sm3Rotl(a, 12)
            let tt1 = sm3FF(j, a, b, c) &+ d &+ ss2 &+ w1[j]
            let tt2 = sm3GG(j, e, f, g) &+ h &+ ss1 &+ w[j]
            d = c
            c = sm3Rotl(b, 9)
            b = a
            a = tt1
            h = g
            g = sm3Rotl(f, 19)
            f = e
            e = sm3P0(tt2)
        }

        v[0] ^= a; v[1] ^= b; v[2] ^= c; v[3] ^= d
        v[4] ^= e; v[5] ^= f; v[6] ^= g; v[7] ^= h
        offset += 64
    }

    var out = [UInt8]()
    out.reserveCapacity(32)
    for word in v {
        out.append(UInt8((word >> 24) & 0xff))
        out.append(UInt8((word >> 16) & 0xff))
        out.append(UInt8((word >> 8) & 0xff))
        out.append(UInt8(word & 0xff))
    }
    return out
}
