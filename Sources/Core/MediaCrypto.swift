// SPDX-License-Identifier: GPL-3.0-only
//
// 芥末短剧 iOS —— 内容解密
//
// 逐行对照 Android 端的 `MediaCrypto.kt` 移植：
//   · deriveKey   自定义变体生成 16 字节 AES 密钥
//   · decryptUrl  SHA-512 双重摘要 + AES-CBC 解出播放地址
//   · prepare     解析 MP4 索引（stsz/stsc/stco/saiz/saio），得到每个样本的 IV
//   · decrypt     按样本用 AES-CTR 解密
//
import Foundation
import CommonCrypto

enum CryptoError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let m): return m
        }
    }
}

enum MediaCrypto {

    struct Sample {
        let start: Int64
        let end: Int64
        let iv: [UInt8]
        let encryptedOffset: Int64

        init(_ start: Int64, _ end: Int64, _ iv: [UInt8], _ offset: Int64 = 0) {
            self.start = start
            self.end = end
            self.iv = iv
            self.encryptedOffset = offset
        }
    }

    struct Prepared {
        let header: [UInt8]
        let samples: [Sample]
    }

    // MARK: - 密钥

    /// 站方的内容密钥是一段变体 base64，先还原再逐字节变换，最后取 32 个 ASCII 十六进制字符
    static func deriveKey(_ value: String) throws -> [UInt8] {
        let raw = try decode64(value)
        guard raw.count >= 3 else { throw CryptoError.message("内容密钥格式异常") }
        let length = min(raw.count - (Int(raw[0]) ^ Int(raw[1]) ^ Int(raw[2])) + 47, raw.count - 1)
        guard length >= 33 else { throw CryptoError.message("内容密钥长度异常") }

        var work = Array(raw[1..<(1 + length)])
        var a = 85
        var b = 246
        for i in 0..<work.count {
            let old = Int(work[i])
            let previous = (i & 1 != 0) ? a : b
            if i & 1 != 0 { a = old } else { b = old }
            // -21 - popcount(i) + (previous xor old)，截断到 8 位
            work[i] = UInt8(truncatingIfNeeded: -21 - i.nonzeroBitCount + (previous ^ old))
        }
        guard let hexString = String(bytes: work[1..<33], encoding: .ascii) else {
            throw CryptoError.message("内容密钥格式异常")
        }
        let key = try hex(hexString)
        guard key.count == 16 else { throw CryptoError.message("内容密钥长度异常") }
        return key
    }

    /// 播放地址本身也是加密的：SHA-512 双重摘要得出 key/iv，再用 AES-CBC 解
    static func decryptUrl(_ value: String, seed: [UInt8]) throws -> String {
        let raw = try decode64(value)
        guard raw.count >= 20, raw[0] == 0xa8, raw[2] == 1, raw[3] == 0 else {
            throw CryptoError.message("播放地址格式异常")
        }
        let constants = try hex(
            "4dd4c2e6b83162090e52b3c7a6733ba41cb2462b829ab58a196b39db57177524"
            + "f49baf7f08e8d68d26a72e37c1a95a2f1f05a51892aef2949732b62a38aadd58"
        )
        let inner = digest(.sha512, seed)
        let h = digest(.sha512, inner + constants)

        let bodyLength = (raw.count - 4) / 16 * 16
        guard bodyLength > 0 else { throw CryptoError.message("播放地址格式异常") }
        let body = Array(raw[4..<(4 + bodyLength)])
        var bytes = try aes(.cbc, key: Array(h[0..<16]), iv: Array(h[16..<32]), data: body)

        // 去 PKCS7 填充，再去掉尾部零字节
        var end = bytes.count
        if let padding = bytes.last.map({ Int($0) }), padding >= 1, padding <= 16, padding <= end {
            end -= padding
        }
        while end > 0 && bytes[end - 1] == 0 { end -= 1 }
        bytes = Array(bytes[0..<end])
        guard let url = String(bytes: bytes, encoding: .utf8) else {
            throw CryptoError.message("播放地址解码失败")
        }
        return url
    }

    // MARK: - MP4 索引

    private struct Box {
        let start: Int
        let end: Int
        let body: Int
        let type: String
    }

    private static func box(_ data: [UInt8], at: Int, limit: Int? = nil) -> Box? {
        let limit = limit ?? data.count
        guard at >= 0, at + 8 <= limit else { return nil }
        var size = u32(data, at)
        var header = 8
        if size == 1 {
            guard at + 16 <= limit else { return nil }
            size = i64(data, at + 8)
            header = 16
        }
        if size == 0 { size = Int64(limit - at) }
        guard size >= Int64(header), size <= Int64(limit - at) else { return nil }
        let type = String(bytes: data[(at + 4)..<(at + 8)], encoding: .ascii) ?? ""
        return Box(start: at, end: at + Int(size), body: at + header, type: type)
    }

    private static func find(_ data: [UInt8], _ type: String, _ start: Int, _ limit: Int) -> Box? {
        guard let first = type.utf8.first else { return nil }
        guard limit - 8 >= start else { return nil }
        for at in start...(limit - 8) {
            if data[at + 4] == first {
                if let b = box(data, at: at, limit: limit), b.type == type { return b }
            }
        }
        return nil
    }

    /// 视频索引必须紧跟在 ftyp 后面，返回它的结束位置
    static func headerEnd(_ first: [UInt8], total: Int64) throws -> Int {
        guard first.count >= 16,
              String(bytes: first[4..<8], encoding: .ascii) == "ftyp" else {
            throw CryptoError.message("不支持的视频容器")
        }
        let ftyp = u32(first, 0)
        guard ftyp >= 8, ftyp + 8 <= Int64(first.count),
              String(bytes: first[Int(ftyp) + 4..<Int(ftyp) + 8], encoding: .ascii) == "moov" else {
            throw CryptoError.message("视频索引不在文件开头")
        }
        let size = u32(first, Int(ftyp))
        let end = ftyp + size
        guard size >= 8, end <= total, end <= 8 * 1024 * 1024 else {
            throw CryptoError.message("视频索引大小异常")
        }
        return Int(end)
    }

    /// 解析样本表；key 为 nil 表示不加密，原样返回
    static func prepare(_ data: [UInt8], key: [UInt8]?) throws -> Prepared {
        guard let key else { return Prepared(header: data, samples: []) }
        _ = key

        guard let moov = box(data, at: Int(u32(data, 0))) else {
            throw CryptoError.message("视频索引不完整")
        }
        guard moov.type == "moov" else { throw CryptoError.message("视频索引不完整") }

        var samples: [Sample] = []
        var header = data
        var cursor = moov.body

        while cursor < moov.end {
            guard let track = box(data, at: cursor, limit: moov.end) else {
                throw CryptoError.message("视频轨道格式异常")
            }
            cursor = track.end
            if track.type != "trak" { continue }

            guard let stbl = find(data, "stbl", track.body, track.end) else { continue }
            guard let saiz = find(data, "saiz", stbl.body, stbl.end) else { continue }
            guard let saio = find(data, "saio", stbl.body, stbl.end) else {
                throw CryptoError.message("视频加密索引缺失")
            }
            guard let stsz = find(data, "stsz", stbl.body, stbl.end) else {
                throw CryptoError.message("样本索引缺失")
            }
            guard let stsc = find(data, "stsc", stbl.body, stbl.end) else {
                throw CryptoError.message("块索引缺失")
            }
            guard let chunks = find(data, "stco", stbl.body, stbl.end)
                    ?? find(data, "co64", stbl.body, stbl.end) else {
                throw CryptoError.message("块偏移缺失")
            }

            func count(_ at: Int, _ limit: Int) throws -> Int {
                guard at + 4 <= limit else { throw CryptoError.message("索引越界") }
                let v = u32(data, at)
                guard v <= 200_000 else { throw CryptoError.message("索引数量过大") }
                return Int(v)
            }

            let n = try count(stsz.body + 8, stsz.end)
            let defaultSize = u32(data, stsz.body + 4)
            if defaultSize == 0, Int64(stsz.body + 12) + Int64(n) * 4 > Int64(stsz.end) {
                throw CryptoError.message("样本索引截断")
            }
            let sizes: [Int64] = (0..<n).map { i in
                defaultSize > 0 ? defaultSize : u32(data, stsz.body + 12 + i * 4)
            }

            let chunkCount = try count(chunks.body + 4, chunks.end)
            let width = chunks.type == "co64" ? 8 : 4
            if Int64(chunks.body + 8) + Int64(chunkCount) * Int64(width) > Int64(chunks.end) {
                throw CryptoError.message("块偏移截断")
            }
            let offsets: [Int64] = (0..<chunkCount).map { i in
                let at = chunks.body + 8 + i * width
                return width == 8 ? i64(data, at) : u32(data, at)
            }

            let entryCount = try count(stsc.body + 4, stsc.end)
            if Int64(stsc.body + 8) + Int64(entryCount) * 12 > Int64(stsc.end) || entryCount == 0 {
                throw CryptoError.message("块索引截断")
            }
            let entries: [(Int64, Int64)] = (0..<entryCount).map { i in
                (u32(data, stsc.body + 8 + i * 12), u32(data, stsc.body + 12 + i * 12))
            }

            // 辅助信息可能带 8 字节的 type/parameter
            let saizFlags = Int32(bitPattern: UInt32(truncatingIfNeeded: u32(data, saiz.body)))
            let sizeBase = saiz.body + 4 + ((saizFlags & 1 != 0) ? 8 : 0)
            guard sizeBase + 5 <= saiz.end else { throw CryptoError.message("辅助索引截断") }
            let auxDefault = Int(data[sizeBase])
            let auxCount = try count(sizeBase + 1, saiz.end)
            if auxCount != n || (auxDefault == 0 && sizeBase + 5 + n > saiz.end) {
                throw CryptoError.message("辅助索引数量不一致")
            }
            let auxSizes: [Int] = (0..<n).map { i in
                auxDefault > 0 ? auxDefault : Int(data[sizeBase + 5 + i])
            }

            let saioFlags = Int32(bitPattern: UInt32(truncatingIfNeeded: u32(data, saio.body)))
            let offsetBase = saio.body + 4 + ((saioFlags & 1 != 0) ? 8 : 0)
            let offsetWidth = Int(data[saio.body]) == 1 ? 8 : 4
            if try count(offsetBase, saio.end) != 1 || offsetBase + 4 + offsetWidth > saio.end {
                throw CryptoError.message("不支持的辅助索引布局")
            }
            var aux: Int64 = offsetWidth == 8 ? i64(data, offsetBase + 4) : u32(data, offsetBase + 4)
            let auxEnd = aux + auxSizes.reduce(Int64(0)) { $0 + Int64($1) }
            if aux < 0 || auxEnd > Int64(data.count) {
                throw CryptoError.message("辅助数据超出索引范围")
            }

            var sampleIndex = 0
            var entry = 0
            for chunk in offsets.indices {
                while entry + 1 < entries.count, entries[entry + 1].0 <= Int64(chunk + 1) {
                    entry += 1
                }
                let perChunk = entries[entry].1
                if perChunk > Int64(n - sampleIndex) || entries[entry].0 > Int64(chunk + 1) {
                    throw CryptoError.message("样本与块数量不一致")
                }
                var position = offsets[chunk]
                for _ in 0..<Int(perChunk) {
                    let length = sizes[sampleIndex]
                    let auxSize = auxSizes[sampleIndex]
                    if position < 0 || length <= 0 || position > Int64.max - length || auxSize < 8 {
                        throw CryptoError.message("样本索引异常")
                    }
                    let auxAt = Int(aux)
                    let iv = Array(data[auxAt..<(auxAt + 8)]) + [UInt8](repeating: 0, count: 8)

                    if auxSize == 8 {
                        samples.append(Sample(position, position + length, iv))
                    } else {
                        if auxSize < 10 { throw CryptoError.message("不支持的加密样本格式") }
                        let subs = Int(data[auxAt + 8]) << 8 | Int(data[auxAt + 9])
                        if auxSize != 10 + subs * 6 { throw CryptoError.message("加密子样本索引异常") }
                        var offset = position
                        var encrypted: Int64 = 0
                        for sub in 0..<subs {
                            let at = auxAt + 10 + sub * 6
                            let clear = Int64(Int(data[at]) << 8 | Int(data[at + 1]))
                            let size = u32(data, at + 2)
                            offset += clear
                            if offset + size > position + length {
                                throw CryptoError.message("加密子样本越界")
                            }
                            if size > 0 {
                                samples.append(Sample(offset, offset + size, iv, encrypted))
                            }
                            encrypted += size
                            offset += size
                        }
                        if offset != position + length {
                            throw CryptoError.message("加密子样本长度异常")
                        }
                    }
                    position += length
                    aux += Int64(auxSize)
                    sampleIndex += 1
                }
            }
            if sampleIndex != n { throw CryptoError.message("视频样本不完整") }

            // 还原原始编码格式（AVC / HEVC），并抹掉 sinf 标记
            var at = stbl.body
            while at + 8 <= stbl.end {
                guard let sinf = find(data, "sinf", at, stbl.end) else { break }
                guard let frma = find(data, "frma", sinf.body, sinf.end) else {
                    throw CryptoError.message("原始编码格式缺失")
                }
                guard frma.body + 4 <= frma.end else {
                    throw CryptoError.message("原始编码格式无效")
                }
                let original = Array(data[frma.body..<(frma.body + 4)])
                var entryAt = sinf.start - 1
                while entryAt >= stbl.body {
                    let type = String(bytes: data[entryAt..<(entryAt + 4)], encoding: .ascii)
                    if type == "encv" || type == "enca" {
                        header.replaceSubrange(entryAt..<(entryAt + 4), with: original)
                        break
                    }
                    entryAt -= 1
                }
                header.replaceSubrange((sinf.start + 4)..<(sinf.start + 8), with: Array("free".utf8))
                for i in sinf.body..<sinf.end { header[i] = 0 }
                at = sinf.end
            }
        }

        if samples.isEmpty { throw CryptoError.message("视频加密索引不可用") }
        let sorted = samples.sorted { $0.start < $1.start }
        for i in 0..<(sorted.count - 1) where sorted[i].end > sorted[i + 1].start {
            throw CryptoError.message("视频样本重叠")
        }
        return Prepared(header: header, samples: sorted)
    }

    /// 容器里声明的时长（毫秒）；用来识别"预览片段"而不是正片
    static func mediaDurationMs(_ data: [UInt8]) -> Int64? {
        guard data.count >= 16 else { return nil }
        guard let moov = box(data, at: Int(u32(data, 0))), moov.type == "moov" else { return nil }
        guard let mvhd = find(data, "mvhd", moov.body, moov.end) else { return nil }
        let version = data[mvhd.body]
        let timescale: Int64
        let duration: Int64
        if version == 0 {
            guard mvhd.body + 20 <= mvhd.end else { return nil }
            timescale = u32(data, mvhd.body + 12)
            duration = u32(data, mvhd.body + 16)
        } else {
            guard mvhd.body + 32 <= mvhd.end else { return nil }
            timescale = u32(data, mvhd.body + 20)
            duration = i64(data, mvhd.body + 24)
        }
        guard timescale > 0, duration > 0 else { return nil }
        return duration * 1000 / timescale
    }

    // MARK: - 解密

    static func decrypt(_ data: [UInt8], start: Int64, key: [UInt8]?, prepared: Prepared) throws -> [UInt8] {
        guard start >= 0 else { throw CryptoError.message("读取位置非法") }
        var result = data
        let end = start + Int64(data.count)

        // 头部原样覆盖（那里本来就沒加密）
        if start < Int64(prepared.header.count) {
            let to = Int(min(end, Int64(prepared.header.count)))
            let from = Int(start)
            for i in from..<to { result[i - from] = prepared.header[i] }
        }
        guard let key else { return result }

        // 二分找到第一个与请求区间重叠的样本
        var low = 0
        var high = prepared.samples.count
        while low < high {
            let middle = (low + high) / 2
            if prepared.samples[middle].end <= start { low = middle + 1 } else { high = middle }
        }

        for i in low..<prepared.samples.count {
            let sample = prepared.samples[i]
            if sample.start >= end { break }
            let begin = max(start, sample.start)
            let stop = min(end, sample.end)
            if begin >= stop { continue }

            let relative = begin - sample.start + sample.encryptedOffset
            let skip = Int(relative % 16)
            let iv = ctrIV(sample.iv, relative / 16)

            // CTR 是流式的，前面补 skip 个 0 就能对齐到正确位置
            let slice = Array(result[Int(begin - start)..<Int(stop - start)])
            let input = [UInt8](repeating: 0, count: skip) + slice
            let decrypted = try aes(.ctr, key: key, iv: iv, data: input)
            for i in 0..<slice.count {
                result[Int(begin - start) + i] = decrypted[skip + i]
            }
        }
        return result
    }

    /// 128 位大端计数：iv + blockIndex，只取低 128 位
    private static func ctrIV(_ iv: [UInt8], _ blockIndex: Int64) -> [UInt8] {
        var out = iv
        var carry = UInt64(bitPattern: blockIndex)
        var i = 15
        while i >= 0 && carry > 0 {
            let sum = UInt64(out[i]) + (carry & 0xFF)
            out[i] = UInt8(sum & 0xFF)
            carry = (carry >> 8) + (sum >> 8)
            i -= 1
        }
        return out
    }

    // MARK: - 基础工具

    static func u32(_ d: [UInt8], _ at: Int) -> Int64 {
        guard at >= 0, at + 4 <= d.count else { return 0 }
        return (Int64(d[at]) << 24) | (Int64(d[at + 1]) << 16) | (Int64(d[at + 2]) << 8) | Int64(d[at + 3])
    }

    static func i64(_ d: [UInt8], _ at: Int) -> Int64 {
        guard at >= 0, at + 8 <= d.count else { return 0 }
        var v: Int64 = 0
        for i in 0..<8 { v = (v << 8) | Int64(d[at + i]) }
        return v
    }

    static func hex(_ s: String) throws -> [UInt8] {
        guard s.count % 2 == 0 else { throw CryptoError.message("十六进制长度异常") }
        var out = [UInt8]()
        out.reserveCapacity(s.count / 2)
        var idx = s.startIndex
        while idx < s.endIndex {
            let next = s.index(idx, offsetBy: 2)
            guard let byte = UInt8(s[idx..<next], radix: 16) else {
                throw CryptoError.message("十六进制内容异常")
            }
            out.append(byte)
            idx = next
        }
        return out
    }

    /// 容忍缺省 padding 和 URL-safe 字母表
    static func decode64(_ s: String) throws -> [UInt8] {
        var normalized = s.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        switch normalized.count % 4 {
        case 0: break
        case 2: normalized += "=="
        case 3: normalized += "="
        default: throw CryptoError.message("Base64 长度无效")
        }
        guard let data = Data(base64Encoded: normalized) else {
            throw CryptoError.message("Base64 解码失败")
        }
        return [UInt8](data)
    }

    enum Digest { case sha512 }

    static func digest(_ kind: Digest, _ value: [UInt8]) -> [UInt8] {
        switch kind {
        case .sha512:
            var hash = [UInt8](repeating: 0, count: Int(CC_SHA512_DIGEST_LENGTH))
            value.withUnsafeBufferPointer { buf in
                _ = CC_SHA512(buf.baseAddress, CC_LONG(buf.count), &hash)
            }
            return hash
        }
    }

    enum AESMode { case cbc, ctr }

    static func aes(_ mode: AESMode, key: [UInt8], iv: [UInt8], data: [UInt8]) throws -> [UInt8] {
        guard !data.isEmpty else { return [] }
        var out = [UInt8](repeating: 0, count: data.count + kCCBlockSizeAES128)
        var moved = 0
        let op = CCOperation(kCCDecrypt)
        let algorithm = CCAlgorithm(kCCAlgorithmAES)
        let options = mode == .cbc ? CCOptions(0) : CCOptions(kCCOptionECBMode)

        let status: CCCryptorStatus
        if mode == .cbc {
            status = key.withUnsafeBufferPointer { kb in
                iv.withUnsafeBufferPointer { ib in
                    data.withUnsafeBufferPointer { db in
                        out.withUnsafeMutableBufferPointer { ob in
                            CCCrypt(op, algorithm, options,
                                    kb.baseAddress, kb.count,
                                    ib.baseAddress,
                                    db.baseAddress, db.count,
                                    ob.baseAddress, ob.count, &moved)
                        }
                    }
                }
            }
        } else {
            // CTR 只能用 CCCryptorCreateWithMode
            var cryptor: CCCryptorRef?
            let createStatus = key.withUnsafeBufferPointer { kb in
                iv.withUnsafeBufferPointer { ib in
                    CCCryptorCreateWithMode(op, CCMode(kCCModeCTR), algorithm, CCPadding(ccNoPadding),
                                            ib.baseAddress, kb.baseAddress, kb.count,
                                            nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &cryptor)
                }
            }
            guard createStatus == kCCSuccess, let cryptor else {
                throw CryptoError.message("AES-CTR 初始化失败")
            }
            defer { CCCryptorRelease(cryptor) }
            var updateStatus: CCCryptorStatus = kCCSuccess
            data.withUnsafeBufferPointer { db in
                out.withUnsafeMutableBufferPointer { ob in
                    updateStatus = CCCryptorUpdate(cryptor,
                                                   db.baseAddress, db.count,
                                                   ob.baseAddress, ob.count, &moved)
                }
            }
            guard updateStatus == kCCSuccess else {
                throw CryptoError.message("AES-CTR 解密失败")
            }
            var finalMoved = 0
            CCCryptorFinal(cryptor, out.withUnsafeMutableBufferPointer { $0.baseAddress }, out.count, &finalMoved)
            moved += finalMoved
            out = Array(out[0..<moved])
            return out
        }

        guard status == kCCSuccess else { throw CryptoError.message("AES-CBC 解密失败") }
        return Array(out[0..<moved])
    }
}
