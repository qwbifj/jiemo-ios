// SPDX-License-Identifier: GPL-3.0-only
//
// 逐行对照 core/AesV3.kt：协议专用的字节变换，**不是标准 AES**。
//
//  - 替换表（box）、行序（order）、列序（con）都按 `timestamp and 3` 选一组；
//  - v5 的替换表来自协议档案（站方会换），老协议的那张留在 VendorConstants 里；
//  - `encrypt` 不是加密整个明文：它先把前 248 位的**若干指定位**揉成一个 32 字节的 key，
//    再用这些 key 位回填到原文的**另一批位**上，最后在头部塞一个字节 key.last()。
//
import Foundation

final class AesV3 {

    private let v5: Bool
    private let word: Int
    private let box: [Int]
    private let con: [Int]
    private let order: [Int]
    private let keys: [[Int]]

    init(_ key: [UInt8], _ timestamp: Int32, v5: Bool = false, sbox: [UInt8]? = nil) {
        self.v5 = v5
        let word = Int(timestamp & 3)
        self.word = word

        // v5 的替换表来自协议档案；老协议的那张在 VendorConstants 里。
        // Kotlin 用 copyOfRange(word*256, (word+1)*256)，越界补 0，这里照做。
        let table = v5 ? (sbox ?? V5Constants.sbox) : VendorConstants.sbox
        var box = [Int](repeating: 0, count: 256)
        for index in 0..<256 {
            let at = word * 256 + index
            box[index] = at < table.count ? Int(table[at]) : 0
        }
        self.box = box

        let conTable: [[Int]] = v5
            ? [[2, 0, 3, 1], [1, 3, 2, 0], [3, 2, 1, 0], [2, 3, 1, 0]]
            : [[1, 0, 2, 3], [2, 0, 3, 1], [0, 1, 3, 2], [1, 0, 2, 3]]
        self.con = conTable[word]

        let orderTable: [[Int]] = v5
            ? [
                [0, 9, 14, 15, 4, 13, 2, 7, 8, 1, 6, 3, 12, 5, 10, 11],
                [0, 9, 14, 11, 4, 13, 2, 3, 8, 1, 6, 15, 12, 5, 10, 7],
                [0, 9, 14, 3, 4, 13, 2, 15, 8, 1, 6, 11, 12, 5, 10, 7],
                [0, 9, 14, 15, 4, 13, 2, 3, 8, 1, 6, 11, 12, 5, 10, 7],
              ]
            : [
                [0, 9, 14, 11, 4, 13, 2, 7, 8, 1, 6, 15, 12, 5, 10, 3],
                [0, 9, 14, 15, 4, 13, 2, 7, 8, 1, 6, 3, 12, 5, 10, 11],
                [0, 9, 14, 7, 4, 13, 2, 11, 8, 1, 6, 3, 12, 5, 10, 15],
                [0, 9, 14, 11, 4, 13, 2, 7, 8, 1, 6, 15, 12, 5, 10, 3],
              ]
        self.order = orderTable[word]

        let initialTable: [Int32] = v5
            ? [Int32(bitPattern: 0xbbb5de72), Int32(bitPattern: 0xd4638d5b),
               Int32(bitPattern: 0x92a5f73b), Int32(bitPattern: 0x89f8a1c9)]
            : [Int32(bitPattern: 0xca025ddc), Int32(bitPattern: 0x823dc546),
               Int32(bitPattern: 0xc9420583), Int32(bitPattern: 0xc298225f)]
        let initial = initialTable[word]

        // (xor(le32(initial) 拼 4 次, key) + ByteArray(32)) → 48 个字节，下面按 Int 展开。
        var expanded = xor(le32(initial) + le32(initial) + le32(initial) + le32(initial), key)
        expanded += [UInt8](repeating: 0, count: 32)
        var words = expanded.map { Int($0) }

        var rounds = 8
        for i in 4..<12 {
            let at = 4 * (i - 1)
            var a = words[at]
            var b = words[at + 1]
            var c = words[at + 2]
            var d = words[at + 3]
            if i & 3 == 0 {
                let t = ((Int(initial) >> (rounds & 24)) ^ box[b]) & 255
                b = box[c]
                c = box[d]
                d = box[a]
                a = t
            }
            rounds += 2
            words[at + 4] = a ^ words[at - 12]
            words[at + 5] = b ^ words[at - 11]
            words[at + 6] = c ^ words[at - 10]
            words[at + 7] = d ^ words[at - 9]
        }
        self.keys = (0..<12).map { Array(words[($0 * 4)..<($0 * 4 + 4)]) }
    }

    private func block(_ value: [UInt8]) -> [UInt8] {
        var rows: [[Int]] = (0..<4).map { i in (0..<4).map { j in Int(value[i * 4 + j]) } }

        func addCon(_ offset: Int) {
            for i in 0..<4 {
                for j in 0..<4 {
                    rows[i][j] = rows[i][j] ^ keys[offset + i][con[j]]
                }
            }
        }

        addCon(0)
        for round in 1...2 {
            for i in 0..<4 {
                for j in 0..<4 { rows[i][j] = box[rows[i][j]] }
            }
            let before = (0..<4).map { rows[$0] }
            for i in 0..<4 { rows[i] = before[con[i]] }
            let flat = rows.flatMap { $0 }
            for i in 0..<16 { rows[i / 4][i % 4] = flat[order[i]] }
            if round == 1 {
                for i in 0..<4 {
                    let old = rows[i]
                    rows[i] = (0..<4).map { old[con[$0]] }
                }
                func xt(_ x: Int) -> Int {
                    ((x << 1) ^ ((x & 128) != 0 ? 0x1b : 0)) & 255
                }
                for i in 0..<4 {
                    let t = rows[0][i] ^ rows[1][i] ^ rows[2][i] ^ rows[3][i]
                    let u = rows[0][i]
                    rows[0][i] = rows[0][i] ^ t ^ xt(rows[0][i] ^ rows[1][i])
                    rows[1][i] = rows[1][i] ^ t ^ xt(rows[1][i] ^ rows[2][i])
                    rows[2][i] = rows[2][i] ^ t ^ xt(rows[2][i] ^ rows[3][i])
                    rows[3][i] = rows[3][i] ^ t ^ xt(rows[3][i] ^ u)
                }
            }
            addCon(round * 4)
        }
        for i in 0..<4 {
            for j in 0..<4 { rows[i][j] = rows[i][j] ^ keys[4 + i][j] }
        }
        return rows.flatMap { $0 }.map { UInt8(truncatingIfNeeded: $0) }
    }

    func encrypt(_ source: [UInt8], _ iv: [UInt8]) -> [UInt8] {
        precondition(source.count >= 248, "AesV3 的输入至少要 248 字节")
        var plaintext = [UInt8](repeating: 0, count: 32)
        let wire = v5 ? [6, 5, 3, 4, 2, 7, 1, 0] : [5, 6, 2, 4, 3, 1, 0, 7]
        let compact = v5 ? [1, 7, 3, 6, 2, 0, 4, 5] : [1, 6, 0, 7, 2, 4, 5, 3]
        for i in 0..<31 {
            for j in 0..<8 {
                let bit = UInt8(((Int(source[i * 8 + j]) >> wire[j]) & 1) << compact[j])
                plaintext[i] = plaintext[i] | bit
            }
        }
        plaintext[31] = 1
        let first = block(xor(Array(plaintext[0..<16]), iv))
        let key = first + block(xor(Array(plaintext[16..<32]), first))
        var out = source
        for i in 0..<31 {
            for j in 0..<8 {
                let at = i * 8 + j
                let mask = UInt8(truncatingIfNeeded: ~(1 << wire[j]))
                let bit = UInt8(((Int(key[i]) >> compact[j]) & 1) << wire[j])
                out[at] = (out[at] & mask) | bit
            }
        }
        return [key[key.count - 1]] + out
    }
}
