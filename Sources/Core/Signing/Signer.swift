// SPDX-License-Identifier: GPL-3.0-only
//
// 逐行对照 core/Signer.kt（Kotlin 的 Int 是 32 位回绕，这里一律 Int32/UInt32 + &+ &- &*）。
// 只发 hash branch 0 一支：签名前先微调 _rticket 找到那一支。
//
// 语义红线（改这个文件前先读一遍）：
//  1. 所有 32 位运算都按 32 位截断，Swift 的 Int 会溢出崩掉；
//  2. encodeValue 必须与 Java 的 URLEncoder.encode(v, "UTF-8") 逐字节一致
//     （字母数字与 . - * _ 不转义，空格 → %20，~ 不转义，其余按 UTF-8 字节转大写 %XX）；
//  3. 随机数的取用顺序不能变：envLaunch → envPid → 明文 rand → nonce → 包头 rand。
//
import Foundation

final class Signer {

    struct Request {
        let url: String
        let headers: [String: String]
        let body: [UInt8]?

        init(url: String, headers: [String: String], body: [UInt8]?) {
            self.url = url
            self.headers = headers
            self.body = body
        }
    }

    private let clock: () -> Int64
    /// 官方 App 的 medusa 明文内嵌「进程 nonce」（每次冷启动随机生成一次）。
    private let processNonce: String
    /// v5（04.10.03）协议：只有 branch 12 一支，另配专用 sbox 与许可证号。
    private let mobileV5: Bool
    private let random: () -> Double
    private let processStarted: Int64

    init(clock: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
         processNonce: String? = nil,
         mobileV5: Bool = false,
         random: @escaping () -> Double = { Double.random(in: 0..<1) }) {
        self.clock = clock
        self.mobileV5 = mobileV5
        self.random = random
        if let processNonce {
            self.processNonce = processNonce
        } else {
            // 18 字节随机 → base64url 无填充 = 24 个字符（secDeviceToken 再补成 25 位、首位 A）。
            var bytes = [UInt8](repeating: 0, count: 18)
            for index in 0..<18 { bytes[index] = UInt8.random(in: 0...255) }
            self.processNonce = base64URLNoPad(bytes)
        }
        self.processStarted = clock()
    }

    // MARK: - 基础

    /// `(random() * 4294967296.0).toLong().toInt()`
    private func rand() -> Int32 {
        let scaled = random() * 4294967296.0
        // Kotlin 的 Double.toLong() 会饱和、NaN 变 0；Swift 的 Int64(Double) 会崩，
        // 所以先把 Kotlin 的三条边界写死。
        if !scaled.isFinite { return 0 }
        if scaled >= 9223372036854775808.0 { return -1 }
        if scaled <= -9223372036854775808.0 { return 0 }
        return Int32(truncatingIfNeeded: Int64(scaled))
    }

    /// Kotlin 的 `Double.toInt()`：截断取整，超出 Int 范围饱和（不崩）。
    private func saturatingInt(_ value: Double) -> Int {
        if !value.isFinite { return 0 }
        if value >= 2147483648.0 { return Int(Int32.max) }
        if value <= -2147483649.0 { return Int(Int32.min) }
        return Int(value)
    }

    /// `v.toLong() and 0xffffffffL`
    private func unsigned(_ value: Int32) -> Int64 { Int64(value) & 0xffffffff }

    private func getIv(_ initial: Int32, _ data: [UInt8]) -> Int32 {
        var value = initial
        for i in 0..<data.count {
            let bits = UInt32(bitPattern: value)
            let byte = UInt32(bitPattern: Int32(data[i]))
            if i & 1 == 0 {
                value = Int32(bitPattern: (bits >> 4) ^ bits ^ (bits << 6) ^ byte)
            } else {
                value = ~Int32(bitPattern: (bits >> 7) ^ bits ^ (byte | (bits << 12)))
            }
        }
        return value
    }

    private func iv(_ query: [UInt8], _ body: [UInt8], _ ts: Int32) -> Int32 {
        getIv(getIv(getIv(0x20230928, query), body), le32(ts))
    }

    func branch(_ query: String, _ body: [UInt8]?, _ ts: Int) -> Int {
        let ts32 = Int32(truncatingIfNeeded: ts)
        let bodyDigest = body.map { md5($0) } ?? [UInt8](repeating: 0, count: 16)
        let raw = iv(sm3(Array(query.utf8)), bodyDigest, ts32) & 15
        // v5 只剩 branch 12 一支：把它映射成 0，好让「挑 ticket」的逻辑照旧工作。
        if mobileV5 { return raw == 12 ? 0 : 1 }
        return Int(raw % 3)
    }

    private func sumMd5(_ data: [UInt8]) -> Int32 {
        var check: Int32 = 0x20220420
        for i in 0..<12 {
            let bits = UInt32(bitPattern: check)
            let temp = Int32(bitPattern: (bits >> (i & 1 == 0 ? 3 : 5)) ^ bits)
            if i & 1 == 0 {
                check = Int32(data[i]) ^ Int32(bitPattern: bits << 7)
            } else {
                check = ~(Int32(data[i]) | Int32(bitPattern: bits << 11))
            }
            check = check ^ temp
        }
        return (check | 4) ^ 0x1000000
    }

    func hashF13(_ query: [UInt8], _ body: [UInt8], _ ts: Int) -> [UInt8] {
        let ts32 = Int32(truncatingIfNeeded: ts)
        let branchValue = iv(query, body, ts32) & 15
        let index = Int(branchValue) / 3
        let supported = mobileV5 ? (branchValue == 12) : (branchValue % 3 == 0)
        precondition(supported, "Unsupported hash branch")
        let ivV1: Int32 = mobileV5
            ? Int32(bitPattern: 0x9d4a97c2)
            : Signer.hashBranches[index]
        let count = ivV1 &+ ts32
        var tt = [Int32](repeating: 0, count: 64)
        for i in 0..<64 {
            tt[i] = ror(VendorConstants.hashTable[i], Int((count &+ 1) & 255))
        }
        let shift = Int((count &+ 2) & 7)
        let pad: [UInt8] = [0xfa, 0x45, 0x61, 0xd7].map { value in
            UInt8(truncatingIfNeeded: (Int(value) | (Int(value) << 8)) >> shift)
        }
        let data = query + body + le32(ts32) + pad + hex("00000000000001a0")

        // di 是动态增长的 MutableList：先放 data/4 个 32 位字，再追加 112 个。
        var di = stride(from: 0, to: data.count, by: 4).map { i32(data, $0) }
        for i in 0..<112 {
            let x = di[i + 1]
            let y = di[i + 14]
            let termX = rol(x, 14) ^ rol(x, 25) ^ Int32(bitPattern: UInt32(bitPattern: x) >> 3)
            let termY = rol(y, 13) ^ rol(y, 15) ^ Int32(bitPattern: UInt32(bitPattern: y) >> 10)
            di.append(di[i] &+ di[i + 9] &+ termX &+ termY)
        }

        let initial = Signer.initialWords.map { ror($0, Int(count)) }
        let chosen = mobileV5 ? Signer.chosenV5 : Signer.chosenBranches[index]
        var d = initial
        for i in 0..<Int(chosen[0]) {
            let base = ivV1 &+ Int32(i)
            let n1 = ((d[chosen[3]] ^ d[chosen[4]]) & d[chosen[1]]) ^ d[chosen[3]]
            let n2 = rol(d[chosen[1]], 26) ^ rol(d[chosen[1]], 21) ^ rol(d[chosen[1]], 7)
            let n4 = di[Int(base & 127)] &+ n1 &+ n2 &+ tt[Int(base & 63)] &+ d[chosen[5]]
            let n5 = rol(d[chosen[2]], 30) ^ rol(d[chosen[2]], 19) ^ rol(d[chosen[2]], 10)
            let n6 = (d[chosen[2]] & d[chosen[6]]) | ((d[chosen[2]] | d[chosen[6]]) & d[chosen[7]])
            let old = d[chosen[9]]
            // Kotlin 的 d.add(0, d.removeAt(7))
            let moved = d.remove(at: 7)
            d.insert(moved, at: 0)
            d[chosen[10]] = n5 &+ n6 &+ n4
            d[chosen[8]] = old &+ n4
        }

        var ret = [UInt8]()
        ret.reserveCapacity(32)
        for i in 0..<8 { ret += be32(d[i] &+ initial[i]) }
        let folded = xor(Array(ret[0..<16]), Array(ret[16..<32]))
        let check = mobileV5 ? (sumMd5(folded) | 0x20) : sumMd5(folded)
        return folded + le32(check)
    }

    func gorgon(_ query: String, _ body: [UInt8]?, _ ts: Int, _ random: Int) -> String {
        let ts32 = Int32(truncatingIfNeeded: ts)
        var input = Array(md5(Array(query.utf8))[0..<4])
        if let body {
            input += Array(md5(body)[0..<4])
        } else {
            input += [UInt8](repeating: 0, count: 4)
        }
        input += [UInt8](repeating: 0, count: 4)
        input += le32(67503104)
        input += be32(ts32)

        let key: [Int] = [0x4a, 0x40, 0x16, (random >> 8) & 255, 0x47, 0x6c, 1, random & 255]
        var s = (0..<256).map { $0 }
        var j = 0
        for i in 0...255 {
            j = (j + s[i] + key[i % 8]) & 255
            s[i] = s[j]
        }
        j = 0
        var out = [UInt8](repeating: 0, count: input.count)
        for n in 0..<input.count {
            let i = n + 1
            j += s[i]
            let y = s[j & 255]
            s[i] = y
            out[n] = input[n] ^ UInt8(truncatingIfNeeded: s[(y + y) & 255])
        }
        for i in 0..<out.count {
            let value = ((Int(out[i]) >> 4) | (Int(out[i]) << 4)) & 255
            // 注意：out[i] 是原地改的，所以 i == count-1 时读到的 out[0] 已经是新值。
            let next = Int(out[i + 1 < out.count ? i + 1 : 0])
            // Integer.reverse(x) ushr 24：必须走无符号右移，rev8 >= 128 时算术右移会带进符号位。
            let reversed = Int(UInt32(bitPattern: Signer.reverseBits32(Int32((next ^ value) & 255))) >> 24)
            out[i] = UInt8(truncatingIfNeeded: ~(reversed ^ 20))
        }
        var head = hex("8404")
        head += [UInt8(truncatingIfNeeded: random),
                 UInt8(truncatingIfNeeded: random >> 8),
                 0x40,
                 1]
        return hex(head + out)
    }

    private func deviceProto(_ deviceId: String) -> [UInt8] {
        proto([
            f(1, 1, "sint"), f(2, 2, "sint"), f(3, "8662"), f(4, deviceId),
            f(5, "Ai6svO3PyrwDOUSmO6ZcResxu"), f(6, "!noperm!"),
            f(7, -888888, "sint"), f(8, -888888, "sint"), f(9, 3, "sint"), f(10, -888888, "sint"),
            f(11, "!notset!"), f(12, "Asia/Shanghai,8"), f(13, "zh_CN"),
            f(14, 4, "sint"),
            f(16, 255.24993896484375, "float"),
            f(17, 35.58599090576172, "float"),
            f(18, 3.467449188232422, "float"),
            f(19, 3.467449188232422, "float"),
            f(20, 255.1754913330078, "float"),
            f(21, 42.17544174194336, "float"),
            f(22, "16"),
            f(23, 41, "sint"), f(24, 36, "sint"),
            f(25, 1728388016635, "sint"), f(26, 1728388016635, "sint"),
            f(27, 1728388016635, "sint"), f(28, 1728388016637, "sint"),
            f(29, -1, "sint"),
            f(30, "25053RT47C"), f(31, "Redmi"),
            f(32, "25053RT47C"), f(33, "25053RT47C"),
            f(34, "Xiaomi"), f(35, "Redmi"), f(36, "Redmi"),
            f(38, 31, "sint"),
        ])
    }

    private func xmxor(_ data: [UInt8], _ key: [UInt8]) -> [UInt8] {
        var encoded = [Int](repeating: 0, count: data.count)
        for i in 0..<data.count {
            let at = (i * 4) & 28
            let d0 = Int(key[at])
            let d1 = Int(key[at + 1])
            let v = Int(data[i])
            var d2 = (((v << 4) | (v >> 4)) & 255) + d0
            d2 = (~d2) ^ d1
            d2 = (((d2 & 255) << 3) | ((d2 & 255) >> 5)) & 255
            d2 = (d2 + d1) & 255
            d2 = (d2 ^ d0) & 255
            encoded[data.count - i - 1] = (~d2) & 255
        }
        let last = encoded[encoded.count - 1] ^ encoded[encoded.count - 2]
        let first = encoded[0]
        encoded[0] = ((~last) + first) & 255
        encoded[1] = ((encoded[0] ^ encoded[encoded.count - 1] ^ 254) + encoded[1]) & 255
        encoded[2] = (encoded[2]
            + ((last - first)
                ^ (((encoded[1] << 3) | (encoded[1] >> 5)) & 255)
                ^ 2)) & 255
        for i in 0..<(encoded.count - 4) {
            let temp = (((encoded[i + 2] << 3) | (encoded[i + 2] >> 5)) & 255)
                ^ encoded[i + 1] ^ (i + 3)
            encoded[i + 3] = ((~temp) + encoded[i + 3]) & 255
        }
        encoded[encoded.count - 1] = encoded[encoded.count - 1] ^ encoded[encoded.count - 2]
        encoded[0] = ((encoded[0] ^ encoded[1]) + encoded[1...].reduce(0, +)) & 255
        return encoded.map { UInt8(truncatingIfNeeded: $0) }
    }

    /// 签名里带的设备身份。
    ///
    /// 身份不是装饰：写死的那对 iid / device_id 已被服务器静默封锁（HTTP 200 + 0 字节），
    /// 所以缺失或为空时在这里停住，而不是签一个注定被静默丢掉的请求。
    private func identityValue(_ device: [String: String], _ key: String) -> String {
        let value = (device[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty {
            preconditionFailure("设备身份缺失：\(key) 为空，服务器会静默封锁（HTTP 200 空响应）")
        }
        return value
    }

    // MARK: - medusa

    func medusa(
        _ url: String,
        _ body: [UInt8]?,
        _ ts: Int,
        device: [String: String] = VendorConstants.device,
        profile: PlaybackProfile = PlaybackProfiles.active
    ) -> String {
        let ts32 = Int32(truncatingIfNeeded: ts)
        if mobileV5 { return medusaV5(url, body, ts32, device, profile) }

        let deviceId = identityValue(device, "device_id")
        let version = identityValue(device, "version_name")
        let bodyMd5 = body.map { md5($0) } ?? [UInt8](repeating: 0, count: 16)
        let query = Array(substringAfterQuestionMark(url).utf8)
        let querySm3 = sm3(query)
        let queryBodyTs = hashF13(querySm3, bodyMd5, Int(ts32))

        let nested = proto([
            f(1, 111, "sint"), f(2, 10, "sint"), f(3, 694367, "sint"), f(5, 586952199, "sint"),
        ])
        let messageRand = unsigned(rand())
        let envLaunch = saturatingInt(random() * 21) + 100
        let envPid = saturatingInt(random() * 2000) + 10001
        let env = proto([
            f(1, Int64(envLaunch), "sint"),
            f(2, 146331399, "sint"),
            f(3, 146331396, "sint"),
            f(5, 7, "sint"),
            f(6, "v04.06.04.03-bugfix"),
            f(7, Int64(envPid), "sint"),
            f(12, deviceProto(deviceId)),
            f(13, proto([f(1, clock() / 1000, "sint"), f(2, -2, "sint"), f(4, 200, "sint")])),
            f(14, version),
        ])
        let queryHash = sm3(query + bodyMd5 + Array("none".utf8))
        let message = proto([
            f(1, hex("f7e85ffad7d7dc3bd62ac87057cf6118")),
            f(2, 3, "sint"),
            f(3, messageRand, "sint"),
            f(4, "8662"),
            f(5, deviceId),
            f(6, "1588093228"),
            f(7, version),
            f(8, "v04.06.04-ml-android"),
            f(9, 67503104, "sint"),
            f(10, hex("4001000000000000")),
            f(12, Int64(ts32), "sint"),
            f(13, queryBodyTs),
            f(14, Array(querySm3[0..<6])),
            f(15, nested),
            f(16, "AXYQOS6n2m60x1fVZHIrH3iol"),
            f(17, Int64(ts32), "sint"),
            f(19, queryHash),
            f(20, "none"),
            f(21, 312, "sint"),
            f(23, env),
            f(24, #"{"cmr":16777216,"cmr2":16777216,"un_h":1879194040,"vpn":0,"kd":0,"fkd":3672518972,"pd":-1872573247,"dyn":"","do":0,"tk":true}"#),
        ])

        let r = rand()
        let signKey = hex("8ebdfa3806ecc5cee79423e6029ed82540bc2218bb7eaef71cb691f7aa8aa2f5")
        let hash = sm3(signKey + le32(r) + signKey)
        let d1 = Int32(bitPattern: UInt32(bitPattern: r) >> 16) & 255
        let mixed = (d1 << 11) | Int32(bitPattern: UInt32(bitPattern: r) >> 24)
        let seed = le32(~(mixed ^ (d1 >> 5) ^ d1))
        var transformed = Array((hex("4001000000000000") + xmxor(message, hash)).reversed())
        for i in 0..<transformed.count {
            transformed[i] = transformed[i] ^ seed[(~i) & 3]
        }
        let check = ((Int32(querySm3[0]) & 63) << 14)
            | 0x18000001
            | ((Int32(queryBodyTs[0]) & 63) << 8)
        var packed: [UInt8] = [0x35]
        packed += le32(rand())
        packed += le32(check)
        packed += transformed
        packed += [UInt8(truncatingIfNeeded: r >> 16), UInt8(truncatingIfNeeded: r >> 24)]
        let encrypted = AesV3(hex("f1593376766ea98d34f31b057a9d5be4"), ts32)
            .encrypt(packed, hex("1fe109a4125283f418de9e051a969e12"))
        let versionBytes = hex("03000000f7e85ffad7d7dc3bd62ac87057cf6118")
        var prefix = [UInt8]()
        var at = 0
        while at < 20 {
            prefix += le32(i32(versionBytes, at, little: true) ^ ts32)
            at += 4
        }
        return base64(prefix + [UInt8(truncatingIfNeeded: r), UInt8(truncatingIfNeeded: r >> 8), 0, 1] + encrypted)
    }

    /// 官方 App 的 sec_device_token：25 个字符，首位固定是 A。
    ///
    /// 2026-11-23：站方网关（tt_agw）开始校验 x-medusa 明文里的这个字段，缺了它就回 HTTP 200 + 0 字节。
    private func secDeviceToken() -> String {
        if processNonce.count == 25 && processNonce.hasPrefix("A") { return processNonce }
        var body = String(processNonce.prefix(24))
        if body.count < 24 { body += String(repeating: "A", count: 24 - body.count) }
        return "A" + body
    }

    /// v5（04.10.03）的 medusa：明文里带专用 magic、许可证号与进程 nonce，
    /// 密文用 v5 专用 sbox 与位序加密。
    ///
    /// 明文里写哪几个字段、写成什么值，由协议档案说了算 —— 那是站方会改的数据；
    /// xmxor、sm3、字节序这些算法留在这里。
    private func medusaV5(
        _ url: String,
        _ body: [UInt8]?,
        _ ts: Int32,
        _ who: [String: String],
        _ profile: PlaybackProfile
    ) -> String {
        let spec = profile.v5
        let query = sm3(Array(substringAfterQuestionMark(url).utf8))
        let bodyDigest = body.map { md5($0) } ?? [UInt8](repeating: 0, count: 16)
        let f13 = hashF13(query, bodyDigest, Int(ts))
        let flags = spec.medusa.flags

        let values = ProtoValues()
        // 身份字段（device_id / version_name / os_version / channel 那些）来自 query：
        // medusa 明文里的每一个都要跟 query 对得上，缺一个就是 HTTP 200 + 0 字节。
        for (key, value) in who { values.put(key, value) }
        values.put("ts", Int64(ts))
        values.put("nowMs", clock())
        values.put("processStarted", processStarted)
        values.put("f13", f13)
        values.put("query6", Array(query[0..<6]))
        values.put("secToken", secDeviceToken())
        values.put("magic", spec.magic)
        values.put("license", spec.license)
        values.put("flags", flags)

        // 随机量的取值顺序跟改造前一致：envLaunch → envPid → 明文里的 rand → nonce → 包头 rand。
        values.put("envLaunch", Int64(saturatingInt(random() * 21) + 100))
        values.put("envPid", Int64(saturatingInt(random() * 2000) + 10001))

        let deviceInfo = ProtoCodec.encode(spec.medusa.device, values)
        values.put("device", deviceInfo)
        let envSub13 = ProtoCodec.encode(spec.medusa.envSub13, values)
        values.put("envSub13", envSub13)
        let env = ProtoCodec.encode(spec.medusa.env, values)
        values.put("env", env)
        let nested = ProtoCodec.encode(spec.medusa.nested, values)
        values.put("nested", nested)

        values.put("rand", unsigned(rand()))
        let message = ProtoCodec.encode(spec.medusa.message, values)

        let nonce = rand()
        let key = spec.signKey
        let hash = sm3(key + le32(nonce) + key)
        let high = Int32(bitPattern: UInt32(bitPattern: nonce) >> 16) & 255
        let mixed = (high << 11) | Int32(bitPattern: UInt32(bitPattern: nonce) >> 24)
        let seed = le32(~(mixed ^ (high >> 5) ^ high))
        var transformed = Array((flags + xmxor(message, hash)).reversed())
        for i in 0..<transformed.count {
            transformed[i] = transformed[i] ^ seed[(~i) & 3]
        }
        let check = 0x18000001
            | ((Int32(query[0]) & 63) << 14)
            | ((Int32(f13[0]) & 63) << 8)
        var packed: [UInt8] = [0xca]
        packed += le32(rand())
        packed += le32(check)
        packed += transformed
        packed += [UInt8(truncatingIfNeeded: nonce >> 16), UInt8(truncatingIfNeeded: nonce >> 24)]
        let encrypted = AesV3(digest("MD5", Array(key[0..<16])), ts, v5: true, sbox: spec.sbox)
            .encrypt(packed, digest("MD5", Array(key[16..<32])))

        var prefix = le32(Int32(5)) + spec.magic
        let tsBytes = le32(ts)
        for i in 0..<prefix.count {
            prefix[i] = prefix[i] ^ tsBytes[i & 3]
        }
        var output = prefix
        output += [UInt8(truncatingIfNeeded: nonce),
                   UInt8(truncatingIfNeeded: nonce >> 8),
                   0,
                   1]
        output += encrypted
        return base64(output)
    }

    // MARK: - helios

    func helios(_ ts: Int, profile: PlaybackProfile = PlaybackProfiles.active) -> String {
        let random32 = rand()
        let ascii = Array(hex(md5(le32(random32) + Array("8662".utf8))).utf8)
        var words = (0..<4).map { i64(ascii, $0 * 8, little: true) }
        var table: [Int64] = [words[0]]
        var b0 = words.removeFirst()
        var b8 = words.removeFirst()
        for i in 0..<34 {
            var x8 = (ror(b8, 8) &+ b0) ^ Int64(i)
            words.append(x8)
            x8 = x8 ^ ror(b0, 61)
            table.append(x8)
            b0 = x8
            b8 = words.removeFirst()
        }
        let license = mobileV5 ? profile.v5.license : "1588093228"
        let text = Array("\(ts)-\(license)-8662".utf8)
        let padding = 16 - text.count % 16
        var data = text
        data += [UInt8](repeating: UInt8(padding), count: padding)
        var output = le32(random32)
        var at = 0
        while at < data.count {
            var a = i64(data, at, little: true)
            var b = i64(data, at + 8, little: true)
            for i in 0..<34 {
                b = table[i] ^ (a &+ ror(b, 8))
                a = b ^ ror(a, 61)
            }
            output += le64(a) + le64(b)
            at += 16
        }
        return base64(output)
    }

    // MARK: - 签一条请求

    func sign(_ base: String, _ device: [String: String], body: [UInt8]? = nil) -> Request {
        _ = identityValue(device, "device_id")
        _ = identityValue(device, "iid")
        let now = clock()
        let ts32 = Int32(truncatingIfNeeded: now / 1000)
        for offset in 0...127 {
            let ticket = now + Int64(offset)
            var values = QueryValues(dictionary: device)
            values.put("ts", String(ts32))
            values.put("_rticket", String(ticket))
            let query = Signer.encode(values)
            if branch(query, body, Int(ts32)) == 0 {
                let url = base + "?" + query
                // 随机数的取用顺序：gorgon 的 random → helios → medusa。
                let gorgonRandom = (random() * 65536).toSigningInt32()
                let gorgonValue = gorgon(query, body, Int(ts32), Int(gorgonRandom))
                let heliosValue = helios(Int(ts32))
                let medusaValue = medusa(url, body, Int(ts32), device: device)
                var headers: [String: String] = [:]
                headers["User-Agent"] = body != nil ? VendorConstants.VIDEO_UA : VendorConstants.APP_UA
                headers["Accept"] = "application/json; charset=utf-8,application/x-protobuf"
                headers["x-ss-req-ticket"] = String(ticket)
                headers["x-tt-request-tag"] = "t=0;n=0"
                headers["sdk-version"] = "2"
                headers["passport-sdk-version"] = "50561"
                headers["x-xs-from-web"] = "0"
                headers["x-khronos"] = String(ts32)
                headers["x-ladon"] = base64(be32(ts32))
                headers["x-argus"] = base64(le32(ts32))
                headers["x-gorgon"] = gorgonValue
                headers["x-helios"] = heliosValue
                headers["x-medusa"] = medusaValue
                headers["x-tt-dt"] = ""
                if let body {
                    headers["Content-Type"] = "application/json; charset=UTF-8"
                    headers["x-vc-bdturing-sdk-version"] = "3.7.2.cn"
                    headers["x-ss-stub"] = hex(md5(body)).uppercased()
                }
                return Request(url: url, headers: headers, body: body)
            }
        }
        preconditionFailure("无法生成请求签名")
    }

    /// 播放取址的签名（v5 走这一条）。
    ///
    /// query 里已经有设备字段与身份，签名把 query 原文与 body 一起算进去；
    /// v5 的 hash 分支只有 12 一支，所以这里靠微调 _rticket 找到那一支（最多试 1024 次）。
    /// v5 的头集合由协议档案说了算（当前是三个：x-khronos / x-helios / x-medusa）。
    ///
    /// - Note: 这个重载收的是无序字典，query 的字段顺序走 `QueryValues` 的确定性规则；
    ///   要与 Kotlin 的 LinkedHashMap 顺序逐字节一致，请用下面收 `QueryValues` 的重载
    ///   （`PlaybackProfile.deviceQuery` / `tabQuery` 给的就是它）。
    func signPlayback(
        _ base: String,
        _ values: [String: String],
        body: [UInt8]?,
        now: Int64,
        profile: PlaybackProfile = PlaybackProfiles.active
    ) -> Request {
        signPlayback(base, QueryValues(dictionary: values), body: body, now: now, profile: profile)
    }

    func signPlayback(
        _ base: String,
        _ values: QueryValues,
        body: [UInt8]?,
        now: Int64,
        profile: PlaybackProfile = PlaybackProfiles.active
    ) -> Request {
        let ts32 = Int32(truncatingIfNeeded: now / 1000)
        for offset in 0...1023 {
            let ticket = now + Int64(offset)
            var query = values
            query.put("_rticket", String(ticket))
            let encoded = Signer.encode(query)
            if branch(encoded, body, Int(ts32)) != 0 { continue }
            let url = base + "?" + encoded
            let gorgonRandom = (random() * 65536).toSigningInt32()
            let gorgonValue = gorgon(encoded, body, Int(ts32), Int(gorgonRandom))
            let heliosValue = helios(Int(ts32), profile: profile)
            // medusa 明文里的身份必须是 query 里的那一份，不是写死的占位值。
            let medusaValue = medusa(url, body, Int(ts32), device: values.asDictionary, profile: profile)
            var headers: [String: String] = [:]
            headers["User-Agent"] = VendorConstants.VIDEO_UA
            headers["Accept"] = "application/json; charset=utf-8,application/x-protobuf"
            headers["x-ss-req-ticket"] = String(ticket)
            headers["sdk-version"] = "2"
            headers["x-xs-from-web"] = "0"
            headers["x-khronos"] = String(ts32)
            headers["x-ladon"] = base64(be32(ts32))
            headers["x-argus"] = base64(le32(ts32))
            headers["x-gorgon"] = gorgonValue
            headers["x-helios"] = heliosValue
            headers["x-medusa"] = medusaValue
            if mobileV5 {
                let allowed = Set(profile.v5.headers)
                headers = headers.filter { allowed.contains($0.key) }
            }
            if let body {
                headers["Content-Type"] = "application/json; charset=utf-8"
                headers["x-ss-stub"] = hex(md5(body)).uppercased()
            }
            return Request(url: url, headers: headers, body: body)
        }
        preconditionFailure("无法生成播放签名")
    }

    // MARK: - query 编码

    static func encode(_ values: [String: String]) -> String {
        encode(QueryValues(dictionary: values))
    }

    static func encode(_ values: QueryValues) -> String {
        var out = ""
        var first = true
        for (key, value) in values.pairs {
            if !first { out += "&" }
            first = false
            out += encodeValue(key)
            out += "="
            out += encodeValue(value)
        }
        return out
    }

    /// Java 的 `URLEncoder.encode(value, "UTF-8")` + `.replace("+","%20").replace("%7E","~")`。
    ///
    /// 不转义的只有字母、数字与 `- _ . *`；空格变 `+`（这里直接写 %20）；`~` 转成 %7E 之后
    /// 再换回 `~`，所以最终就是原样。其余按 UTF-8 字节转大写 %XX。
    static func encodeValue(_ value: String) -> String {
        var out = ""
        out.reserveCapacity(value.utf8.count)
        for byte in value.utf8 {
            switch byte {
            case 0x41...0x5a, 0x61...0x7a, 0x30...0x39, 0x2d, 0x5f, 0x2e, 0x2a:
                out.append(Character(UnicodeScalar(byte)))
            case 0x20:
                out.append("%20")
            default:
                out.append("%")
                out.append(Character(UnicodeScalar(Signer.upperHexDigits[Int(byte >> 4)])))
                out.append(Character(UnicodeScalar(Signer.upperHexDigits[Int(byte & 15)])))
            }
        }
        return out.replacingOccurrences(of: "%7E", with: "~")
    }

    // MARK: - 工具

    /// Kotlin 的 `substringAfter('?')`：找不到就返回原串。
    private func substringAfterQuestionMark(_ url: String) -> String {
        guard let mark = url.firstIndex(of: "?") else { return url }
        return String(url[url.index(after: mark)...])
    }

    private static func reverseBits32(_ value: Int32) -> Int32 {
        var x = UInt32(bitPattern: value)
        var out: UInt32 = 0
        for _ in 0..<32 {
            out = (out << 1) | (x & 1)
            x >>= 1
        }
        return Int32(bitPattern: out)
    }

    // MARK: - protobuf（签名用的那一小份）

    private enum FieldValue {
        case int(Int64)
        case double(Double)
        case bytes([UInt8])
        case string(String)
    }

    private struct Field {
        let tag: Int
        let value: FieldValue
        let type: String
    }

    private func f(_ tag: Int, _ value: Int, _ type: String = "string") -> Field {
        Field(tag: tag, value: .int(Int64(value)), type: type)
    }

    private func f(_ tag: Int, _ value: Int64, _ type: String = "string") -> Field {
        Field(tag: tag, value: .int(value), type: type)
    }

    private func f(_ tag: Int, _ value: String, _ type: String = "string") -> Field {
        Field(tag: tag, value: .string(value), type: type)
    }

    private func f(_ tag: Int, _ value: [UInt8], _ type: String = "string") -> Field {
        Field(tag: tag, value: .bytes(value), type: type)
    }

    private func f(_ tag: Int, _ value: Double, _ type: String = "string") -> Field {
        Field(tag: tag, value: .double(value), type: type)
    }

    private func proto(_ fields: [Field]) -> [UInt8] {
        var out = [UInt8]()
        for field in fields {
            switch field.type {
            case "sint":
                guard case .int(let n) = field.value else {
                    preconditionFailure("签名字段 \(field.tag) 要数字")
                }
                out += ProtoCodec.varint(Int64(field.tag) << 3)
                out += ProtoCodec.varint(n < 0 ? (((0 &- n) &* 2) &- 1) : (n &* 2))
            case "float":
                let number: Double
                switch field.value {
                case .double(let value): number = value
                case .int(let value): number = Double(value)
                default: preconditionFailure("签名字段 \(field.tag) 要小数")
                }
                out += ProtoCodec.varint((Int64(field.tag) << 3) | 5)
                out += le32(Int32(bitPattern: Float(number).bitPattern))
            default:
                let bytes: [UInt8]
                switch field.value {
                case .bytes(let value): bytes = value
                case .string(let value): bytes = Array(value.utf8)
                default: preconditionFailure("签名字段 \(field.tag) 要字符串或字节")
                }
                if !bytes.isEmpty {
                    out += ProtoCodec.varint((Int64(field.tag) << 3) | 2)
                    out += ProtoCodec.varint(Int64(bytes.count))
                    out += bytes
                }
            }
        }
        return out
    }

    // MARK: - 表

    /// 老协议的 6 个 hash 分支起始常数。
    private static let hashBranches: [Int32] = [
        Int32(bitPattern: 0xc4a78580), Int32(bitPattern: 0xb3c0fd39),
        Int32(bitPattern: 0xc58c5686), Int32(bitPattern: 0xc9aa3ba7),
        Int32(bitPattern: 0xf5a7adf2), Int32(bitPattern: 0x963c2ed1),
    ]

    /// hashF13 的 8 个初始轮常量。
    private static let initialWords: [Int32] = [
        Int32(bitPattern: 0x7aba4fc8), Int32(bitPattern: 0x67166507),
        Int32(bitPattern: 0x6403fa00), Int32(bitPattern: 0x340f512f),
        984304912, Int32(bitPattern: 0xb31d643a),
        Int32(bitPattern: 0xab4fabed), Int32(bitPattern: 0x804b3850),
    ]

    /// v5 只有一支：96 轮，索引与老协议不同。
    private static let chosenV5: [Int] = [96, 1, 3, 4, 0, 6, 5, 2, 0, 7, 7]

    /// 老协议 6 个分支各自的轮数与 8 个下标。
    private static let chosenBranches: [[Int]] = [
        [101, 5, 7, 6, 3, 2, 1, 0, 5, 4, 3],
        [96, 0, 6, 7, 5, 3, 2, 1, 5, 4, 4],
        [96, 7, 6, 2, 1, 4, 0, 5, 4, 3, 5],
        [99, 3, 6, 2, 4, 5, 1, 0, 0, 7, 6],
        [96, 0, 5, 6, 7, 3, 1, 2, 5, 4, 4],
        [100, 2, 0, 3, 5, 4, 6, 7, 2, 1, 5],
    ]

    private static let upperHexDigits: [UInt8] = Array("0123456789ABCDEF".utf8)
}

// MARK: - 小工具

private extension Double {
    /// Kotlin 的 `(v * 65536).toInt()`：截断取整，再按 32 位截断。
    func toSigningInt32() -> Int32 {
        Int32(truncatingIfNeeded: Int64(self))
    }
}
