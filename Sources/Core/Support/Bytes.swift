// SPDX-License-Identifier: GPL-3.0-only
//
// 字节工具：对照 core/Bytes.kt 的全局函数。
// 端口约定：Kotlin 的 ByteArray 在 Swift 里统一用 [UInt8]。
//
import Foundation

/// Kotlin 的 `Byte.u()`：无符号化
@inline(__always) func ub(_ value: UInt8) -> Int { Int(value) }

/// 十六进制字符串 -> 字节。"00ff" -> [0, 255]
func hex(_ string: String) -> [UInt8] {
    let chars = Array(string.utf8)
    precondition(chars.count % 2 == 0, "hex 长度必须是偶数")
    var out = [UInt8]()
    out.reserveCapacity(chars.count / 2)
    var index = 0
    while index < chars.count {
        guard let high = nibble(chars[index]), let low = nibble(chars[index + 1]) else {
            preconditionFailure("hex 里有非法字符：\(string)")
        }
        out.append((high << 4) | low)
        index += 2
    }
    return out
}

@inline(__always) private func nibble(_ c: UInt8) -> UInt8? {
    switch c {
    case 48...57: return c - 48
    case 97...102: return c - 87
    case 65...70: return c - 55
    default: return nil
    }
}

/// 字节 -> 小写十六进制
func hex(_ bytes: [UInt8]) -> String {
    let table: [Character] = Array("0123456789abcdef")
    var out = ""
    out.reserveCapacity(bytes.count * 2)
    for b in bytes {
        out.append(table[Int(b >> 4)])
        out.append(table[Int(b & 15)])
    }
    return out
}

/// 宽容的 base64：允许 URL-safe 字母表、缺失填充。
func decode64(_ string: String) throws -> [UInt8] {
    var normalized = string.replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
    let remainder = normalized.count % 4
    if remainder == 2 {
        normalized += "=="
    } else if remainder == 3 {
        normalized += "="
    } else if remainder != 0 {
        throw CoreError.message("Base64 长度无效")
    }
    guard let data = Data(base64Encoded: normalized, options: [.ignoreUnknownCharacters]) else {
        throw CoreError.message("Base64 解码失败")
    }
    return [UInt8](data)
}

func base64(_ bytes: [UInt8]) -> String {
    Data(bytes).base64EncodedString()
}

/// 不带填充的 URL-safe base64（进程 nonce 用）
func base64URLNoPad(_ bytes: [UInt8]) -> String {
    Data(bytes).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

// MARK: - 字节序

func le32(_ n: Int32) -> [UInt8] {
    let v = UInt32(bitPattern: n)
    return [UInt8(v & 0xff), UInt8((v >> 8) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 24) & 0xff)]
}

func le32(_ n: Int) -> [UInt8] { le32(Int32(truncatingIfNeeded: n)) }

func be32(_ n: Int32) -> [UInt8] {
    let v = UInt32(bitPattern: n)
    return [UInt8((v >> 24) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)]
}

func be32(_ n: Int) -> [UInt8] { be32(Int32(truncatingIfNeeded: n)) }

func le64(_ n: Int64) -> [UInt8] {
    let v = UInt64(bitPattern: n)
    var out = [UInt8](repeating: 0, count: 8)
    for i in 0..<8 { out[i] = UInt8((v >> (8 * UInt64(i))) & 0xff) }
    return out
}

func i32(_ bytes: [UInt8], _ at: Int, little: Bool = false) -> Int32 {
    var v: UInt32 = 0
    for i in 0..<4 {
        let b = UInt32(bytes[at + i])
        if little {
            v |= b << (8 * UInt32(i))
        } else {
            v = (v << 8) | b
        }
    }
    return Int32(bitPattern: v)
}

func u32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
    var v: UInt32 = 0
    for i in 0..<4 { v = (v << 8) | UInt32(bytes[at + i]) }
    return v
}

func i64(_ bytes: [UInt8], _ at: Int, little: Bool = false) -> Int64 {
    var v: UInt64 = 0
    for i in 0..<8 {
        let b = UInt64(bytes[at + i])
        if little {
            v |= b << (8 * UInt64(i))
        } else {
            v = (v << 8) | b
        }
    }
    return Int64(bitPattern: v)
}

// MARK: - 位运算

func rol(_ value: Int32, _ n: Int) -> Int32 {
    let shift = UInt32(n & 31)
    let x = UInt32(bitPattern: value)
    if shift == 0 { return value }
    return Int32(bitPattern: (x << shift) | (x >> (32 - shift)))
}

func ror(_ value: Int32, _ n: Int) -> Int32 {
    let shift = UInt32(n & 31)
    let x = UInt32(bitPattern: value)
    if shift == 0 { return value }
    return Int32(bitPattern: (x >> shift) | (x << (32 - shift)))
}

func rol(_ value: Int64, _ n: Int) -> Int64 {
    let shift = UInt64(n & 63)
    let x = UInt64(bitPattern: value)
    if shift == 0 { return value }
    return Int64(bitPattern: (x << shift) | (x >> (64 - shift)))
}

func ror(_ value: Int64, _ n: Int) -> Int64 {
    let shift = UInt64(n & 63)
    let x = UInt64(bitPattern: value)
    if shift == 0 { return value }
    return Int64(bitPattern: (x >> shift) | (x << (64 - shift)))
}

/// 按 b 的长度循环异或
func xor(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] {
    precondition(!b.isEmpty, "xor 的密钥不能为空")
    return a.enumerated().map { i, byte in byte ^ b[i % b.count] }
}

enum CoreError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let m): return m
        }
    }
}
