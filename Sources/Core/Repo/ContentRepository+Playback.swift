// SPDX-License-Identifier: GPL-3.0-only
//
// 逐行对照 core/ContentRepository.kt 的**播放/取址**部分 + core/V5Playback.kt。
//
// 语义红线：
//  1. **顺序**：签名/query 依赖字段顺序，一律用有序的 `QueryValues`
//     （`PlaybackProfile.deviceQuery/tabQuery` 给的就是它）；
//  2. **取址降级链**：v5 → tab → registered → signed → web，顺序与条件照 Kotlin，
//     含 EmptySignedAnswer 重试、SampleClip 判定、RegistrationUnavailable 的 retryAfter；
//  3. **并发**：Kotlin 的 `synchronized(lock)` → `NSRecursiveLock`（`playbackIdentity`
//     里会重入），缓存键照原样（`"<id>:<maxQuality>"`）；
//  4. **Android 专有**：OkHttp 的 CookieJar 用「本来就没有 cookie 的 URLSession」代替
//     （`HttpClient` 是 ephemeral + 不存 cookie）；连接池驱逐用 `http.isolated()`
//     （一条全新的连接池）；`Executors` 用 GCD；`System.currentTimeMillis` 用注入的 clock。
//
import Foundation
import CommonCrypto
import Security

// MARK: - 身份

/// 播放身份。
///
/// 站方发的身份（medusa 明文与 query 都要用同一份）。
/// medusa 的明文里逐个引用了 version_name / device_id / device_type / device_brand /
/// channel / os_version，站方拿它们跟 query 对账，少一个就是 HTTP 200 + 0 字节的静默封锁。
///
/// - cdid: 注册 body 里的那个 cdid，播放 query 必须回同一个值，不是每次现随机。
/// - klinkEgdi: 注册响应里的 `klink_egdi`（跟随上游带上，留着无副作用）。
/// - cookie: 注册下发的会话 cookie（`Set-Cookie`）。官方客户端在 `video_tab` 门上会回放它，
///   我们也照做。注意：随移植的 `HttpResponse` 只保留每个头的**最后一份**，
///   所以多个 `Set-Cookie` 只能拼出最后一个（见 `PlaybackDevice.sessionCookie`）。
struct PlaybackIdentity {
    let cdid: String
    let iid: String
    let deviceId: String
    let klinkEgdi: String
    let cookie: String

    init(cdid: String, iid: String, deviceId: String, klinkEgdi: String = "", cookie: String = "") {
        self.cdid = cdid
        self.iid = iid
        self.deviceId = deviceId
        self.klinkEgdi = klinkEgdi
        self.cookie = cookie
    }
}

/// 一个缓存下来的地址：流本身，以及取到它的时刻。
struct CachedAddress {
    let stream: StreamInfo
    let at: Int64
}

/// 模型里的一档清晰度：地址、高度，以及那一档条目本身。
struct RenditionRow {
    let url: String
    let height: Int
    let item: JSONObj
}

/// 签名接口的一次回答：正文，或者失败的原因（两个都可能为空 = 空答）。
struct SignedAnswer {
    let body: String
    let failure: Error?
}

/// 注册被拒（站方说「现在不发设备给你」）。
///
/// 与「网络坏了」要分开：一个该等，一个该重试。见 `ContentRepository.playbackIdentity`。
struct PlaybackRegistrationRefusedError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

// MARK: - 失败分类（对照 core/NetworkFailure.kt）

/// 请求根本没到服务器。
///
/// 屏幕上看不出区别的两件事：站方答了但本客户端用不了，或者网络根本没通。
/// 只有前者「再问一次」会变好——这个区别决定「换一条路再问同一个站」值不值得等。
func isNetworkFailure(_ error: Error) -> Bool {
    var current: Error? = error
    var depth = 0
    while let cause = current, depth < 8 {
        if let urlError = cause as? URLError {
            switch urlError.code {
            case .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
                 .notConnectedToInternet, .dnsLookupFailed, .cannotLoadFromNetwork,
                 .secureConnectionFailed, .resourceUnavailable:
                return true
            default:
                break
            }
        }
        current = underlyingError(cause)
        depth += 1
    }
    return false
}

/// 这次工作是被**主动**取消的。
func isCancellation(_ error: Error) -> Bool {
    var current: Error? = error
    var depth = 0
    while let cause = current, depth < 8 {
        if cause is CancellationError { return true }
        if let urlError = cause as? URLError, urlError.code == .cancelled { return true }
        current = underlyingError(cause)
        depth += 1
    }
    return false
}

/// 等着等去什么都没来。
///
/// 这是「换一条新连接」能走开的那种失败：停住的连接在等一个不会答话的服务器，
/// 而被拒绝的连接是在跟一个不在的主机说话。
func isTimeoutFailure(_ error: Error) -> Bool {
    var current: Error? = error
    var depth = 0
    while let cause = current, depth < 8 {
        if let urlError = cause as? URLError, urlError.code == .timedOut { return true }
        current = underlyingError(cause)
        depth += 1
    }
    return false
}

/// 播放身份没拿到。
///
/// 身份是播放接口检查的东西，没有它，剩下的只有公开页——而那一页只放十秒试看。
/// 所以身份的缺席不是「可以往下退」的邀请，而是「必须停在这里」的理由。
func isRegistrationUnavailable(_ error: Error) -> Bool {
    guard let repo = error as? RepoError else { return false }
    if case .registrationUnavailable = repo { return true }
    return false
}

/// 换一条路再问同一个站有没有用。
///
/// 这是降级之前必须先回答的问题。公开播放页是同一个房间的另一扇门，所以只有第一扇门
/// 答了「用不了」的时候它才有用。网络死了和被取消了说的是同一句话：别再敲了。
func fallbackCannotHelp(_ error: Error) -> Bool {
    isNetworkFailure(error) || isCancellation(error) || isRegistrationUnavailable(error)
}

/// 空答（HTTP 200 + 0 字节）。
func isEmptySignedAnswer(_ error: Error) -> Bool {
    guard let repo = error as? RepoError else { return false }
    if case .emptySignedAnswer = repo { return true }
    return false
}

/// 公开页没有这一集。
func isPublicPageHasNoEpisode(_ error: Error) -> Bool {
    guard let repo = error as? RepoError else { return false }
    if case .publicPageHasNoEpisode = repo { return true }
    return false
}

/// 站方拒绝发号（而不是网络坏了）。
func isRegistrationRefused(_ error: Error) -> Bool {
    var current: Error? = error
    var depth = 0
    while let cause = current, depth < 8 {
        if cause is PlaybackRegistrationRefusedError { return true }
        current = underlyingError(cause)
        depth += 1
    }
    return false
}

private func underlyingError(_ error: Error) -> Error? {
    let nsError = error as NSError
    if let inner = nsError.userInfo[NSUnderlyingErrorKey] as? Error { return inner }
    return nil
}

// MARK: - 失败重试策略（对照 core/SignedRetryPolicy.kt）

/// 一集的播放地址怎么取。
///
/// 签名接口大约八次里有七次用空 body 拒绝一次。那个比例 2026-10-27 在对线上接口的一百次
/// 尝试上测出来，而且它不随那些通常能解释这种事的东西变：不随请求频率（连着十二次和
/// 每隔四秒一次被拒得一样）、不随设备身份、不随请求骑的那条连接、也不随它落到的服务器
/// 地址——两个 IPv4、三个 IPv6 被拒的频率彼此相同。那是抛硬币，不是限流，也不是封这个客户端。
///
/// 所以唯一有用的是再问一次，剩下的问题就是一屏幕「正在获取播放地址…」能容下几次。
///
/// 串行地问塞不进去。一次尝试在跑这个的盒子上大约一秒，所以连着六次就是六秒的沉默——
/// 而四秒的预算在列表走完之前就把它截短了，一台比笔记本慢的盒子于是问得比代码说的还少。
/// 一次问十二个是一个来回：同一天下午实测，十二次并行尝试的一波里，十二波每一波都找到了
/// 可用回答，每次 188 ms 到 487 ms。
///
/// 两波十二次是二十四次尝试。按实测的拒绝率，剩下大约百分之二没法解决，
/// 而它替代的六次串行尝试是百分之五十七——而且等待是两个来回而不是六个。
enum SignedRetryPolicy {
    /// 一波同时发几个签名尝试。
    static let WAVE_SIZE = 12
    /// 一集最多花几波在签名接口上。
    static let WAVES = 2
    /// 整次取址最多花多久（毫秒）。
    static let BUDGET_MS: Int64 = 9_000
    /// 后面那一波至少还剩多少预算才准开工。
    static let WAVE_RESERVE_MS: Int64 = 3_500

    /// 第 index 波还准不准开工（从 0 数）。
    static func waveAllowed(_ index: Int, _ elapsedMs: Int64) -> Bool {
        index == 0 || elapsedMs + WAVE_RESERVE_MS <= BUDGET_MS
    }
}

// MARK: - gzip

/// gzip 打包（**stored** 块：不压缩，但格式完全合法）。
///
/// 站方这两处（v5 取址 body、设备注册 body）要的都是 gzip 过的字节，头里还要
/// `Content-Encoding: gzip` / `log-encode-type: gzip`。iOS 的 Compression 框架只给
/// raw deflate / zlib，没有 gzip 外壳，而这里的数据只有几百到几 KB，
/// 用「存储块」的 gzip 是最省事又零依赖的做法：任何解码器都认。
func gzipStored(_ input: [UInt8]) -> [UInt8] {
    // 头：1f 8b / deflate / 无 flags / mtime=0 / XFL=0 / OS=0
    var out: [UInt8] = [0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]
    if input.isEmpty {
        // 空输入也得有一个 final stored block
        out.append(contentsOf: [0x01, 0x00, 0x00, 0xff, 0xff])
    } else {
        var at = 0
        while at < input.count {
            let end = min(input.count, at + 65535)
            let chunk = input[at..<end]
            let final = end >= input.count
            out.append(final ? 0x01 : 0x00)
            let length = chunk.count
            out.append(UInt8(length & 0xff))
            out.append(UInt8((length >> 8) & 0xff))
            let complement = ~length & 0xffff
            out.append(UInt8(complement & 0xff))
            out.append(UInt8((complement >> 8) & 0xff))
            out.append(contentsOf: chunk)
            at = end
        }
    }
    let crc = crc32(input)
    out.append(UInt8(crc & 0xff))
    out.append(UInt8((crc >> 8) & 0xff))
    out.append(UInt8((crc >> 16) & 0xff))
    out.append(UInt8((crc >> 24) & 0xff))
    let size = UInt32(truncatingIfNeeded: input.count)
    out.append(UInt8(size & 0xff))
    out.append(UInt8((size >> 8) & 0xff))
    out.append(UInt8((size >> 16) & 0xff))
    out.append(UInt8((size >> 24) & 0xff))
    return out
}

private let crc32Table: [UInt32] = {
    var table = [UInt32](repeating: 0, count: 256)
    for index in 0..<256 {
        var value = UInt32(index)
        for _ in 0..<8 {
            value = (value & 1) != 0 ? (0xedb88320 ^ (value >> 1)) : (value >> 1)
        }
        table[index] = value
    }
    return table
}()

func crc32(_ bytes: [UInt8]) -> UInt32 {
    var crc: UInt32 = 0xffffffff
    for byte in bytes {
        crc = crc32Table[Int((crc ^ UInt32(byte)) & 0xff)] ^ (crc >> 8)
    }
    return crc ^ 0xffffffff
}

// MARK: - 设备注册（对照 core/PlaybackDevice.kt）

/// 匿名播放设备。
///
/// 播放接口以前接受现编的设备身份，2026-10-27 起不接受了：`device_id` 和 `iid` 都是
/// 现编的请求回 HTTP 200 + 0 字节，跟一个已经不在的接口没有区别。接口没走——它开始
/// 检查这个身份是不是它见过的，而它接受的身份是平台发过号的那种。
///
/// 所以 App 注册一次匿名设备，之后每个播放请求都回放它的 `device_id` 和 `iid`。
/// 注册就是 App 自己首次启动时打的 `device_register`：body 是 gzip 过的 JSON 信封、
/// 用 ttEncrypt 加密，回答里带回这两个数字。
///
/// 这个枚举只注册一次、把号码交回来，什么都不留。调用方持有身份，
/// 所以一次注册的生命周期就是调用方的生命周期——也就是说，测试想注册多少台设备都行，
/// 一个回答不会漏到下一个里去。
enum PlaybackDevice {

    private static let REGISTER_URL = "https://log5-applog-lf.fqnovel.com/service/2/device_register/?tt_data=a&cronet_version=8d40f833_2026-03-03&ttnet_version=4.2.243.31-douyin&use_store_region_cookie=1"

    /// App 自己的 UA——注册不是播放请求。
    private static let REGISTER_UA = "com.phoenix.read/72232 (Linux; U; Android 16; zh_CN; 25053RT47C; Build/BP2A.250605.031.A3)"

    /// ttEncrypt 派生密钥用的固定盐，App 里就带着这一份。
    private static let KDF_SALT = "4dd4c2e6b83162090e52b3c7a6733ba41cb2462b829ab58a196b39db57177524f49baf7f08e8d68d26a72e37c1a95a2f1f05a51892aef2949732b62a38aadd58"

    /// 注册一次匿名设备，返回播放请求要用的那两个数字。
    ///
    /// - Throws: 注册发不出去，或者答回来的东西不带那两个数字时。
    static func register(_ http: HttpClient, now: Int64) throws -> PlaybackIdentity {
        // 注册 body 里带着一个 cdid，而播放 query 必须带着同一个——所以在这里铸好、
        // 跟身份一起交回去。
        let cdid = UUID().uuidString.lowercased()
        let body = registerBody(now: now, cdid: cdid)
        let headers: [String: String] = [
            "User-Agent": REGISTER_UA,
            "Accept": "application/json",
            "Content-Type": "application/octet-stream;tt-data=a",
            "log-encode-type": "gzip",
            "x-ss-dp": "8662",
            "x-ss-req-ticket": String(now),
            "x-vc-bdturing-sdk-version": "4.0.3.cn",
            "lc": "101",
            "sdk-version": "2",
            "passport-sdk-version": "5051452",
            "x-neptune": "-8|50:51:59:30:40:47:49:39",
            "x-ss-stub": hex(md5(body)).uppercased(),
        ]
        let response = try http.send("POST", REGISTER_URL, headers: headers,
                                     body: Data(body), timeout: ContentRepository.REGISTRATION_CALL_TIMEOUT)
        // 注册还会把会话 cookie 一起下发；它属于这个身份，得跟着每个播放请求走。
        var setCookie = ""
        for (key, value) in response.headers where key.caseInsensitiveCompare("Set-Cookie") == .orderedSame {
            setCookie = value
        }
        let text = String(decoding: response.data, as: UTF8.self)
        if !response.isSuccessful { throw RepoError.httpStatus(response.status) }
        if text.isEmpty { throw RepoError.message("播放设备注册响应为空") }
        guard let json = parseJSONObject(text) else {
            throw RepoError.message("播放设备注册响应无法解析")
        }
        // 注册回答根本没有状态字段——它直接回身份本身（`server_time`、`device_id`、
        // `install_id`、`device_token`），没有 `code`。所以缺字段不是拒绝，只有字段在
        // 而说了别的话才是。把缺席读成失败，会把一次成功的注册扔掉。
        let code: Int
        if json.has("code") {
            code = json.int("code", -1)
        } else if json.has("Code") {
            code = json.int("Code", -1)
        } else {
            code = 0
        }
        let deviceId = responseId(json, "device_id")
        let iid = responseId(json, "install_id")
        if code != 0 {
            throw PlaybackRegistrationRefusedError(message: "播放设备注册被拒绝 code=\(code)")
        }
        if deviceId.isEmpty || iid.isEmpty {
            throw PlaybackRegistrationRefusedError(message: "播放设备注册没有发回可用身份（站方这次没放号，稍后再试）")
        }
        return PlaybackIdentity(cdid: cdid, iid: iid, deviceId: deviceId,
                                klinkEgdi: json.str("klink_egdi"),
                                cookie: sessionCookie(setCookie))
    }

    /// 注册的 `Set-Cookie` 里的会话 cookie。
    ///
    /// 只需要每段的第一节 `name=value`；同一段的其余部分是 cookie 的属性
    ///（`Path`、`Expires`……），那是**回给**服务器的，不该出现在我们发出去的请求里。
    ///
    /// 注意：Kotlin 拿到的是全部 `Set-Cookie` 头，这里只有最后一份（见 `HttpResponse`）。
    static func sessionCookie(_ header: String) -> String {
        var cookies: [(String, String)] = []
        for segment in header.split(separator: ",", omittingEmptySubsequences: true) {
            let first = segment.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: true).first
            let pair = (first.map { String($0) } ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard let equals = pair.firstIndex(of: "=") else { continue }
            let name = String(pair[..<equals]).trimmingCharacters(in: .whitespacesAndNewlines)
            let value = String(pair[pair.index(after: equals)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty || value.isEmpty { continue }
            if let index = cookies.firstIndex(where: { $0.0 == name }) {
                cookies[index] = (name, value)
            } else {
                cookies.append((name, value))
            }
        }
        return cookies.map { "\($0.0)=\($0.1)" }.joined(separator: "; ")
    }

    /// 注册回答里的那个数字。
    ///
    /// 回答把它写成两种形态——一个数字和它的字符串形态——而播放请求要的是字符串形态，
    /// 因为一个以 double 抵达的数字会在去 query 的路上丢掉最后几位。
    static func responseId(_ response: JSONObj, _ name: String) -> String {
        let preferred = response.str("\(name)_str")
        if !preferred.isEmpty && isNumericId(preferred),
           preferred.contains(where: { $0 != "0" }) {
            return preferred
        }
        guard let raw = response[name], !(raw is NSNull) else { return "" }
        if let number = raw as? NSNumber, number.int64Value > 0 {
            // Kotlin: raw.toString()；整数型 JSON 数字在 org.json 里就是 Long。
            return String(number.int64Value)
        }
        return ""
    }

    /// 注册要的 ttEncrypt body。
    ///
    /// 布局是 App 自己的：六个字节的标记、三十二个随机字节，然后是信封——
    /// 压缩后 JSON 的摘要加上压缩后的 JSON——用随机字节派生出的密钥做 AES-128-CBC。
    static func registerBody(now: Int64, cdid: String) -> [UInt8] {
        var header: JSONObj = [:]
        header["display_name"] = "红果免费短剧"
        header["update_version_code"] = 73932
        header["manifest_version_code"] = 73932
        header["app_version_minor"] = "7.3.9.32"
        header["aid"] = 8662
        header["channel"] = "update_64"
        header["package"] = "com.phoenix.read"
        header["app_version"] = "7.3.9.32"
        header["version_code"] = 73932
        header["sdk_version"] = "3.7.0-rc.34-fanqie-xiaoshuo"
        header["sdk_target_version"] = 29
        header["git_hash"] = "3a88f4e"
        header["os"] = "Android"
        header["os_version"] = "16"
        header["os_api"] = 36
        header["device_model"] = "25053RT47C"
        header["device_brand"] = "Redmi"
        header["device_manufacturer"] = "Redmi"
        header["cpu_abi"] = "arm64-v8a"
        header["release_build"] = "b5e187f"
        header["density_dpi"] = 520
        header["display_density"] = "mdpi"
        header["resolution"] = "1280x2772"
        header["language"] = "zh"
        header["timezone"] = 8
        header["access"] = "wifi"
        header["not_request_sender"] = 0
        header["carrier"] = "CHINA MOBILE"
        header["mcc_mnc"] = "46000"
        header["rom"] = "eng.root.20231116.160340"
        header["rom_version"] = "W528JS release-keys"
        header["cdid"] = cdid
        header["sig_hash"] = "56a962410c494bbaf0b58dba20cae56f"
        header["openudid"] = hex(randomBytes(8))
        header["clientudid"] = UUID().uuidString.lowercased()
        header["ipv6_list"] = [Any]()
        header["region"] = "CN"
        header["tz_name"] = "Asia/Shanghai"
        header["tz_offset"] = 28800
        header["sim_region"] = "cn"
        header["sim_serial_number"] = [Any]()
        header["oaid_may_support"] = false
        header["req_id"] = UUID().uuidString.lowercased()
        header["device_platform"] = "android"
        let custom: JSONObj = [
            "account_region_src": "fallback",
            "account_region": "cn",
            "host_bit": 64,
            "dragon_device_type": "phone",
        ]
        header["custom"] = custom
        header["pre_installed_channel"] = ""
        header["apk_first_install_time"] = now
        header["is_system_app"] = 0
        header["sdk_flavor"] = "china"
        header["guest_mode"] = 0

        let envelope: JSONObj = [
            "magic_tag": "ss_app_log",
            "header": header,
            "_gen_time": now,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: envelope, options: []) else {
            return []
        }
        let compressed = gzipStored([UInt8](data))
        let random = randomBytes(32)
        let derived = sha512(sha512(random) + hex(KDF_SALT))
        let plain = sha512(compressed) + compressed
        let cipher = aesEncryptPKCS7(plain, key: Array(derived[0..<16]), iv: Array(derived[16..<32]))
        return hex("746305100000") + random + cipher
    }

    static func randomBytes(_ count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        if status != errSecSuccess {
            for index in 0..<count { bytes[index] = UInt8.random(in: 0...255) }
        }
        return bytes
    }

    /// AES-128-CBC + PKCS7（Kotlin 那边是 `AES/CBC/PKCS5Padding`）。
    ///
    /// 只有注册 body 用得上；视频那条链的 AES 在 MediaCrypto 里，是 CTR，跟这个无关。
    static func aesEncryptPKCS7(_ plain: [UInt8], key: [UInt8], iv: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: plain.count + kCCBlockSizeAES128)
        var moved = 0
        let status = out.withUnsafeMutableBytes { outBuffer in
            key.withUnsafeBytes { keyBuffer in
                iv.withUnsafeBytes { ivBuffer in
                    plain.withUnsafeBytes { plainBuffer in
                        CCCrypt(CCOperation(kCCEncrypt),
                                CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(kCCOptionPKCS7Padding),
                                keyBuffer.baseAddress, key.count,
                                ivBuffer.baseAddress,
                                plainBuffer.baseAddress, plain.count,
                                outBuffer.baseAddress, outBuffer.count,
                                &moved)
                    }
                }
            }
        }
        precondition(status == kCCSuccess, "AES-CBC 加密失败（\(status)）")
        return Array(out[0..<moved])
    }
}

// MARK: - v5 取址门（对照 core/V5Playback.kt）

/// v5（04.10.03）取址门。
///
/// 站方在 2026-11-16 下午改掉了取址协议：旧的 GET /reading/bookapi/video_tab/... 与
/// POST /novel/player/multi_video_model/v1/ 一律回 HTTP 200 + 0 字节（软拦截）。
/// 现行的是 POST /novel/player/multi_video_model/player/v1：body 是 gzip 过的 JSON，
/// 头里只带 x-khronos / x-helios / x-medusa 三个 v5 签名头。
///
/// 这一门里「门在哪、穿什么 UA、query 怎么写」全部由协议档案（`PlaybackProfile`）说了算——
/// 那是站方会改的数据；签名算法留在 `Signer` 里。
enum V5Playback {

    private static let signer = Signer(mobileV5: true)

    /// 取址门的调用时限（Kotlin 的 addressHttp：callTimeout 10s）。
    private static let GATE_TIMEOUT: TimeInterval = ContentRepository.ADDRESS_CALL_TIMEOUT

    /// 站方发的身份（medusa 明文与 query 都要用同一份）。
    private static func identityValues(_ identity: PlaybackIdentity) -> [String: String] {
        [
            "cdid": identity.cdid,
            "iid": identity.iid,
            "device_id": identity.deviceId,
            "klink_egdi": identity.klinkEgdi,
        ]
    }

    /// 取一集的播放模型（video_model）。空答、业务码非 0、结构不对都返回 nil。
    static func model(client: HttpClient, identity: PlaybackIdentity, id: String,
                      now: Int64) throws -> JSONObj? {
        let profile = PlaybackProfiles.active
        let gate = profile.v5.modelGate
        // 站方现在要的是**完整设备档案**：query 里的字段同时被写进 medusa 明文，少一个就空答。
        let values = profile.deviceQuery(identityValues(identity), withRomVersion: false)
        let base = "https://\(gate.host)\(gate.path)"
        // Kotlin 把 modelBody 解析成 JSONObject 再 toString（紧凑化一遍）。这里直接用模板文本：
        // body 只被 md5、签名、服务端 JSON 解析用到，格式化差异对这三者都无影响。
        let bytes = gzipStored(Array(profile.modelBody(id).utf8))
        // 签名吃的是最终 query 原文与真正发出去的 body（gzip 之后的字节）。
        let signed = signer.signPlayback(base, values, body: bytes, now: now, profile: profile)
        var headers = signed.headers
        // 签名头先落，再落这几个固定的：User-Agent 要与 query 里的设备字段对得上，
        // 被签名头里的那份覆盖掉就成了另一个机型。
        headers["User-Agent"] = gate.userAgent
        headers["Accept"] = "application/json; charset=utf-8,application/x-protobuf"
        headers["Content-Encoding"] = "gzip"
        headers["x-ss-stub"] = hex(md5(bytes)).uppercased()
        let response = try client.send("POST", signed.url, headers: headers,
                                       body: Data(bytes), timeout: GATE_TIMEOUT)
        if !response.isSuccessful { throw RepoError.httpStatus(response.status) }
        let text = String(decoding: response.data, as: UTF8.self)
        if profileIsBlank(text) { return nil }
        guard let root = parseJSONObject(text) else { return nil }
        let code = root.has("code") ? root.int("code", -1) : root.int("Code", -1)
        if code != 0 { return nil }
        guard let data = root.obj("data") else { return nil }
        // 模型挂在 mixed_video_id_map 用的那个键（1004）下面这一集的位置上。
        let entries = data.obj("1004") ?? data
        var raw: Any?
        if let entry = entries.obj(id), let value = entry["video_model"] {
            raw = value
        } else if let entry = data.obj(id), let value = entry["video_model"] {
            raw = value
        } else {
            raw = data["video_model"]
        }
        if let object = raw as? JSONObj { return object }
        if let string = raw as? String { return parseJSONObject(string) }
        return nil
    }

    /// tab 取址门用 **v5 签名**的那一套 GET。
    ///
    /// 2026-11-23 实测（上游 0.16.12 同日发现）：站方现在要求这条 GET 也用 v5 的签名——
    /// 头里只带 x-khronos / x-helios / x-medusa 三个，而且 medusa 吃的是
    /// **MD5(空字节)**（不是 16 个零字节）；query 用的是 v5 那套设备字段
    /// （version_code 74332 / vivo_8662_64 / PGT-AN10 / Android 12）。
    ///
    /// 这一套答出 21684 字节的完整模型（code=0），播放 1080P 成功；
    /// 同一时刻另外两套形态仍然回 0 字节。
    static func tabModel(client: HttpClient, identity: PlaybackIdentity, id: String,
                         now: Int64, host: String) throws -> String {
        let profile = PlaybackProfiles.active
        let gate = profile.v5.tabGate
        let values = profile.tabQuery(identityValues(identity), id: id)
        let base = "https://\(host)" + gate.path
        // 空字节只是**签名输入**：这条 GET 没有正文，但 medusa 要的是 MD5(空字节)，
        // 不是 16 个零字节——差这一位，站方就回 0 字节。
        let signed = signer.signPlayback(base, values, body: [], now: now, profile: profile)
        var headers: [String: String] = [
            "User-Agent": gate.userAgent,
            "Accept": "application/json; charset=utf-8",
            "Accept-Language": "zh-CN,zh;q=0.9",
        ]
        for (key, value) in signed.headers { headers[key] = value }
        // 这三个头是 POST 才有的：空字节只是签名输入，不能留在请求上。
        headers.removeValue(forKey: "x-ss-stub")
        headers.removeValue(forKey: "Content-Type")
        headers.removeValue(forKey: "Content-Encoding")
        let response = try client.send("GET", signed.url, headers: headers, timeout: GATE_TIMEOUT)
        if !response.isSuccessful { throw RepoError.httpStatus(response.status) }
        return String(decoding: response.data, as: UTF8.self)
    }

    /// 拉一部剧的完整分集目录（`/reading/bookapi/directory/all_items/v/`，v5 签名）。
    ///
    /// 2026-11-27 实测：官网详情页（`detail?series_id=`）的 `vid_list` 改成了仅 5 条的混淆串
    /// （`v1_...`），不再下发全集纯数字 `video_id`。这里改走站方 App 的目录接口拿全量 `item_id`。
    static func directoryItems(client: HttpClient, identity: PlaybackIdentity, bookId: String,
                               now: Int64, host: String) throws -> String {
        let profile = PlaybackProfiles.active
        let gate = profile.v5.tabGate
        var values = profile.deviceQuery(identityValues(identity), withRomVersion: true)
        values["book_id"] = bookId
        values["need_version"] = "true"
        let base = "https://\(host)/reading/bookapi/directory/all_items/v/"
        let signed = signer.signPlayback(base, values, body: [], now: now, profile: profile)
        var headers: [String: String] = [
            "User-Agent": gate.userAgent,
            "Accept": "application/json; charset=utf-8",
            "Accept-Language": "zh-CN,zh;q=0.9",
        ]
        for (key, value) in signed.headers { headers[key] = value }
        headers.removeValue(forKey: "x-ss-stub")
        headers.removeValue(forKey: "Content-Type")
        headers.removeValue(forKey: "Content-Encoding")
        let response = try client.send("GET", signed.url, headers: headers, timeout: GATE_TIMEOUT)
        if !response.isSuccessful { throw RepoError.httpStatus(response.status) }
        return String(decoding: response.data, as: UTF8.self)
    }
}

// MARK: - 取址链

extension ContentRepository {

    // MARK: 常量（对照 Kotlin 的 companion object）

    /// 还在答话的那个签名播放接口；见 `stream`。
    static let VIDEO_MODEL_API = "https://api5-normal-sinfonlineb.fqnovel.com/novel/player/video_model/v1/"

    /// 播放接口现在的样子：同一个接口、同一个 host，但请求不一样——
    /// 这一条带注册身份、完全不带签名。
    static let PLAYBACK_API = "https://api5-normal-sinfonlineb.fqnovel.com/novel/player/multi_video_model/v1/"

    /// 播放接口按顺序问哪几个 host。
    ///
    /// 第一个对这个客户端回空 body；第二个带同一份回答。每一集两个都问，
    /// 因为第一个才是「站方不再针对这个客户端」时会好的那个。
    static let PLAYBACK_HOSTS = ["api5-normal-sinfonlineb.fqnovel.com", "api5-normal-hl.fqnovel.com"]

    /// 官方 App 现在用的取址路径（GET，参数全在 query 上）。
    static let PLAYBACK_TAB_PATH = "/reading/bookapi/video_tab/multi_video_model/v1/"

    /// 一集最多用几个身份。
    ///
    /// 换号是要花站方发号配额的，而配额很紧——一次检测 16 集、一集最多换八个号，
    /// 最多能烧掉 128 次注册；实测第 30 集起注册就被拒（RegistrationUnavailable
    /// + 10 分钟退避），表现从「有几集放不了」变成「十分钟都放不了」。
    static let PLAYBACK_IDENTITY_ROUNDS = 2

    /// 两次换号之间至少隔多久（换号 = 一次注册 = 一次配额）。
    static let PLAYBACK_IDENTITY_ROTATE_COOLDOWN_MS: Int64 = 30_000

    /// 分集门最多换几个身份（Kotlin 保留的常量，现在换号统一由整条链决定）。
    static let PLAYBACK_TAB_MAX_IDENTITIES = 8

    /// 一个身份最多问几次（坏号是永久坏的，问第三次没意义）。
    static let PLAYBACK_TAB_ATTEMPTS_PER_IDENTITY = 2

    /// 同一个身份的两次询问之间、以及换号之后，等多久再问。
    static let PLAYBACK_TAB_RETRY_GAP_MS: Int64 = 500

    /// 一个注册身份最多用多久（两小时换一次）。
    static let PLAYBACK_IDENTITY_MAX_AGE_MS: Int64 = 2 * 60 * 60 * 1000

    /// 一次注册失败之后多久不再重试（不是记住失败，只是不重试）。
    static let PLAYBACK_REGISTRATION_RETRY_MS: Int64 = 5_000

    /// 站方拒绝发号之后多久不去烦它（分钟级，不是秒级）。
    static let PLAYBACK_REGISTRATION_REFUSED_BACKOFF_MS: Int64 = 10 * 60_000

    /// 拒绝发号时说的话，用坐在盒子前面的人能听懂的话。
    static let REGISTRATION_REFUSED_REASON = "站方暂时没有给这台设备发号，稍后会自动重试"

    /// 一条签名请求最多带几集。
    ///
    /// 实测 2026-11-05：十五集回来每一集的完整模型，二十集被拒，
    /// 回的是「video_id list len over limit:20」。十五是这个大小，也正是它把
    /// 「每集一次注册」变成「每十五集一次注册」。
    static let PLAYBACK_BATCH_SIZE = 15

    /// 播放请求声明的设备档位。
    ///
    /// 这个旋钮决定站方给哪种编码。2026-11-05 在《悍妇边军》第一季上实测，一次要十五集：
    ///  - 档位 3（本客户端以前声明的）：六集回 ByteVC1，九集回 ByteVC2，而 ByteVC2
    ///    地址背后的字节真的就是 `bvc2`——容器自己说的——没有电视解得了。
    ///  - 档位 0 和 1：十五集全回 ByteVC1，地址背后的字节是 `hvc1`，也就是 HEVC，
    ///    电视解得了的格式。
    ///
    /// 所以那九集放不了不是「这一窗坏了」：请求要的正是站方留给能解 ByteVC2 的设备的编码。
    /// 声明 1 是因为它和 0 答得一样（ByteVC1），而 1 是同一天同一集上跟 0 一起测过的。
    static let PLAYBACK_DEVICE_LEVEL = 1

    /// 一个地址能用多久。
    static let ADDRESS_CACHE_TTL_MS: Int64 = 2 * 60 * 60 * 1000

    /// 一次留多少个地址。
    static let ADDRESS_CACHE_MAX = 120

    /// 一次设备注册最多花多久。
    ///
    /// 它是整条播放链都依赖的请求，而且每场会话才有一次，所以它可以比一次取址等得久：
    /// 取址那个十秒是照着 10.04 s 的停顿量的，而答案比截止晚了 155 ms 才到——
    /// 请求在它就要成功的前一刻被杀掉，盒子于是整个重试窗口里都没有身份。
    static let REGISTRATION_CALL_TIMEOUT: TimeInterval = 20

    /// 一次取址最多花多久。
    ///
    /// 这是用户真正在等的数，所以它必须小。它约束整次取址——每一跳、DNS、握手、响应——
    /// 因为结束调用的是 call timeout，不是 connect timeout。
    static let ADDRESS_CALL_TIMEOUT: TimeInterval = 10

    /// 播放请求穿的那件 UA。
    ///
    /// 它不是签名请求穿的那件：接口把两者分得开，穿着签名请求的衣服去播放，
    /// 回的就是空 body。
    static let PLAYBACK_UA = "com.phoenix.read/71532 (Linux; U; Android 9; SM-N9860; Build/PQ3A.190705.10241111;tt-ok/3.12.13.20)"

    /// 老 POST 门用的设备参数（71332 / 7.1.3.32）。
    ///
    /// 顺序不能改：签名把 query 的字节原样算进去，顺序变了就是另一份签名。
    static let PLAYBACK_DEVICE_PARAMS: [(String, String)] = [
        ("ac", "wifi"), ("channel", "update_64"), ("aid", "8662"), ("app_name", "novelread"),
        ("version_code", "71332"), ("version_name", "7.1.3.32"), ("device_platform", "android"),
        ("os", "android"), ("ssmix", "a"), ("device_type", "25053RT47C"), ("device_brand", "Redmi"),
        ("language", "zh"), ("os_api", "36"), ("os_version", "16"), ("manifest_version_code", "71332"),
        ("resolution", "1280*2772"), ("dpi", "520"), ("update_version_code", "71332"),
        ("host_abi", "arm64-v8a"), ("dragon_device_type", "phone"), ("pv_player", "71332"),
        ("compliance_status", "0"), ("need_personal_recommend", "1"), ("player_so_load", "1"),
        ("is_android_pad_screen", "0"),
    ]

    /// 取址这条 GET 用的客户端版本（73932 / 7.3.9.32）。
    ///
    /// 与注册 body 里的版本资料一致：站方 App 自己这条取址路就是这么发的，
    /// UA、query 里的版本字段、注册 body 三处必须说同一个版本。
    /// 上面那份 `PLAYBACK_DEVICE_PARAMS`（71332 / 7.1.3.32）是老 POST 门用的，两条路不能混用。
    static let VIDEO_TAB_DEVICE_PARAMS: [(String, String)] = [
        ("ac", "wifi"), ("channel", "update_64"), ("aid", "8662"), ("app_name", "novelread"),
        ("version_code", "73932"), ("version_name", "7.3.9.32"), ("device_platform", "android"),
        ("os", "android"), ("ssmix", "a"), ("device_type", "25053RT47C"), ("device_brand", "Redmi"),
        ("language", "zh"), ("os_api", "36"), ("os_version", "16"), ("manifest_version_code", "73932"),
        ("resolution", "1280*2772"), ("dpi", "520"), ("update_version_code", "73932"),
        ("host_abi", "arm64-v8a"), ("dragon_device_type", "phone"), ("pv_player", "73932"),
        ("compliance_status", "0"), ("need_personal_recommend", "1"), ("player_so_load", "1"),
        ("is_android_pad_screen", "0"),
    ]

    /// 取址这条 GET 戴的 UA：视频 UA，把客户端版本换成 73932。
    static let PLAYBACK_TAB_UA = "com.phoenix.read/73932 (Linux; U; Android 16; zh_CN; 25053RT47C; Build/BP2A.250605.031.A3; Cronet/TTNetVersion:04657795 2026-01-23 QuicVersion:c67e9834 2025-09-08)"

    /// 播放 query 的百分号编码。
    ///
    /// 站方 App 自己的编码规则：`encodeURIComponent` 的语义，再把 `!'()` 显式转成 %XX。
    /// 与 `encodeURIComponent` 只差一处：`*` **不转义**——
    /// `resolution=1280*2772` 里的星号原样留在 query 上。
    ///
    /// 签名是按 query 的字节算的，多编一个字符，服务端算出来的摘要就对不上，
    /// 表现是 HTTP 200 + 0 字节，连错误码都没有。所以这里只能照抄，不能「顺手更严」。
    static func playbackEncode(_ value: String) -> String {
        var out = ""
        out.reserveCapacity(value.utf8.count)
        let digits: [Character] = Array("0123456789ABCDEF")
        for byte in Array(value.utf8) {
            let v = Int(byte)
            if (65...90).contains(v) || (97...122).contains(v) || (48...57).contains(v)
                || v == 45 || v == 95 || v == 46 || v == 126 || v == 42 {
                out.append(Character(UnicodeScalar(byte)))
            } else {
                out.append("%")
                out.append(digits[v >> 4])
                out.append(digits[v & 15])
            }
        }
        return out
    }

    // MARK: - 一集播放地址

    /// 一集的播放地址。
    ///
    /// - window: 这一集所在的那一段分集——详情页手上那份列表。它不是用来换集的：
    ///   它是用来说明「一次注册可以服务整段」，这是让发号限制不再成为长剧卡点的唯一办法。
    func stream(seriesId: String, id: String, maxQuality: Int = 1080, window: [String] = []) throws -> StreamInfo {
        guard isNumericId(seriesId), isNumericId(id) else {
            throw RepoError.message("剧集 id 无效")
        }
        do {
            return try streamDoors(seriesId, id, maxQuality, window)
        } catch {
            // 调用方就是坐在盒子前面等着的那个人，所以网络失败要按它本来的名字说出来：
            // 地址没取到，下一步有用的是再取一次地址——不是换一个清晰度。
            //
            // 拒绝保留它自己的说法：那是另一回事，而且它比一句泛泛的失败说得更多。
            if let repo = error as? RepoError {
                switch repo {
                case .addressLookup, .sampleClip, .registrationUnavailable, .publicPageHasNoEpisode:
                    throw error
                default:
                    break
                }
            }
            if isCancellation(error) { throw error }
            if isNetworkFailure(error) {
                throw RepoError.addressLookup(timedOut: isTimeoutFailure(error), message: "")
            }
            throw error
        }
    }

    /// 按今天会答话的顺序去敲几扇门。
    ///
    /// 门本身在 `stream` 上描述过；这里决定的是顺序。
    func streamDoors(_ seriesId: String, _ id: String, _ maxQuality: Int, _ window: [String]) throws -> StreamInfo {
        var failure: Error?
        // 一集最多用 PLAYBACK_IDENTITY_ROUNDS 个身份：两道门都空答才换号，
        // 而且换号有冷却（见 rotatePlaybackIdentity）——换号要花站方的发号配额，
        // 2026-11-20 实测换得太勤会把配额打爆（注册被拒 + 10 分钟退避）。
        rounds: for round in 0..<Self.PLAYBACK_IDENTITY_ROUNDS {
            do {
                return try v5Stream(id, maxQuality)
            } catch {
                let v5 = error
                if isCancellation(v5) || fallbackCannotHelp(v5) { throw v5 }
                do {
                    return try tabStream(id, maxQuality)
                } catch {
                    let tab = error
                    if isCancellation(tab) { throw tab }
                    failure = tab
                    if fallbackCannotHelp(tab) { throw tab }
                    // 这个身份两道门都空答：换一个身份再来一轮（冷却期内就不换）。
                    if round == 0 && rotatePlaybackIdentity(clock()) { continue rounds }
                    break rounds
                }
            }
        }
        let problem = failure ?? RepoError.emptySignedAnswer
        // 它空答时站方没说原因，往后退回老门；老门也空答才轮到公开页（只有 10 秒试看）。
        if fallbackCannotHelp(problem) { throw problem }
        return try streamDoorsLegacy(seriesId, id, maxQuality, window)
    }

    /// 老的三道门：注册身份 → 签名 POST → 公开页。
    ///
    /// 2026-11-10 起站方把 POST /novel/player/multi_video_model/v1/ 这一族关掉了
    ///（带签名的请求一律 HTTP 200 + 0 字节），所以这一串只剩公开页还有用——
    /// 但公开页只有 10 秒试看。
    func streamDoorsLegacy(_ seriesId: String, _ id: String, _ maxQuality: Int, _ window: [String]) throws -> StreamInfo {
        do {
            return try registeredStream(id, maxQuality, window)
        } catch {
            let registered = error
            // 签名那道门跟注册那道门在同一个 host 上，所以第一次尝试死于网络时，
            // 第二次会死于同一张网——而用户听到任何声音之前的等待会跟着变长。
            // 公开页是另一个 host，但它只有十秒试看，也不值得绕这一趟。
            if fallbackCannotHelp(registered) { throw registered }
            do {
                return try signedStream(id, maxQuality)
            } catch {
                let signed = error
                if fallbackCannotHelp(signed) { throw signed }
                do {
                    return try webStream(seriesId, id, maxQuality)
                } catch {
                    let web = error
                    // 公开页只放前三集，所以它的 404 意思是「这一集不在公开页上」——
                    // 不是「这部剧只有 3 集」。因为一次尝试被拒，就对整部剧下后一个结论，
                    // 是从一个从来就没有过这一集的页面上，得出一个听起来永久的判决；
                    // 而那正是签名那条路降级到这里以前会产生的效果。
                    if isEmptySignedAnswer(signed) && isPublicPageHasNoEpisode(web) {
                        throw RepoError.emptySignedAnswer
                    }
                    throw web
                }
            }
        }
    }

    /// 一集播放地址，走站方现行的 v5 取址门。
    ///
    /// 2026-11-16 实测：老的 GET /reading/bookapi/video_tab/... 与 POST
    /// /novel/player/multi_video_model/v1/ 都回 HTTP 200 + 0 字节（软拦截），
    /// 现在还在答的是 POST /novel/player/multi_video_model/player/v1——
    /// body 是 gzip 过的 JSON，头里只带 x-khronos / x-helios / x-medusa 三个 v5 签名头。
    func v5Stream(_ id: String, _ maxQuality: Int) throws -> StreamInfo {
        if let cached = cachedAddress(id, maxQuality) { return cached }
        guard let model = try v5VideoModel(id) else { throw RepoError.emptySignedAnswer }
        let stream = try episodeStream(model, maxQuality)
        rememberAddress(id, maxQuality, stream)
        return stream
    }

    /// v5 门问一集的播放模型：空答就换一个身份再问。
    ///
    /// 2026-11-20 实测：v5 门刚接进来的时候，**一次空答就直接判失败**。站方偶尔回的一次空体
    /// （HTTP 200 + 0 字节）于是把这一集判死，降级链一路退到公开页，用户只看到 10 秒试看片段。
    /// 现在跟 tab 门一样：同一个身份最多问两次（间隔 PLAYBACK_TAB_RETRY_GAP_MS），
    /// 整轮都空答就丢掉这个身份换一个新注册的，最多换 PLAYBACK_TAB_MAX_IDENTITIES 个身份。
    /// 注册被拒仍然直接上抛（长退避），不被后面的空答盖成「空内容」。
    func v5VideoModel(_ id: String) throws -> JSONObj? {
        var failure: Error?
        var empty = false
        // 身份跨集复用（2026-11-15 实测）；换号由整条链统一决定，见 streamDoors。
        //
        // 注册被拒是站点「现在不发设备给你」，再问只会把限流拉长——长退避直接上抛，
        // 不要让它被后面的空答盖成「空内容」。
        let current = try playbackIdentity()
        for attempt in 0..<Self.PLAYBACK_TAB_ATTEMPTS_PER_IDENTITY {
            if attempt > 0 {
                Thread.sleep(forTimeInterval: Double(Self.PLAYBACK_TAB_RETRY_GAP_MS) / 1000.0)
            }
            var model: JSONObj?
            do {
                model = try addressLookup { client in
                    try V5Playback.model(client: client, identity: current, id: id, now: self.clock())
                }
            } catch {
                if isCancellation(error) { throw error }
                failure = error
                continue
            }
            if let model { return model }
            empty = true
        }
        if !empty, let failure { throw failure }
        throw RepoError.emptySignedAnswer
    }

    /// 一路地址，走 tab 取址门。
    func tabStream(_ id: String, _ maxQuality: Int) throws -> StreamInfo {
        if let cached = cachedAddress(id, maxQuality) { return cached }
        guard let model = try tabVideoModel(id) else { throw RepoError.emptySignedAnswer }
        let stream = try episodeStream(model, maxQuality)
        rememberAddress(id, maxQuality, stream)
        return stream
    }

    /// 播放模型：拿一个身份问这一集；这个身份整轮都空答，就换一个新身份再问。
    ///
    /// **2026-11-15 实测（这一段整段改写了）**：
    ///  - 站方发的号有一半是坏的。注册响应里看不出好坏（好号坏号的 device_id /
    ///    install_id / device_token 长得一模一样），只有拿号去取址才知道。
    ///  - 坏号是**号级**的：6 个新号各拿同一集连问 3 次，结果是
    ///    OKOKOK / 空空空 / OKOKOK / 空空空 / OKOKOK / 空空空 —— 每个号内部三次
    ///    结果完全一致，号与号之间好坏交替。
    ///  - 坏号**不会自己变好**：坏号隔 30 秒再问还是全空，好号隔 30 秒再问还是全通。
    ///  - 好号可以长期跨集复用：同一个身份连取 60 集全部成功。
    ///
    /// 所以「放不了下一集」的真正机制是「每集换一个身份」：每集都有大约一半的
    /// 概率踩到坏号，那一集就永远取不到地址——正是用户说的「**有时候**」。
    func tabVideoModel(_ id: String) throws -> JSONObj? {
        // 注册被拒是站点「现在不发设备给你」，长退避直接上抛，不被空答盖住。
        let current = try playbackIdentity()
        // 一个身份只问一轮：这一轮已经把两个域 × 三种形态都试过了
        //（站方发的号约一半是坏的，而且坏号永久坏——同一个号再问一遍也是空答）。
        if let model = try tabVideoModelOnce(id, current) { return model }
        throw RepoError.emptySignedAnswer
    }

    /// 一次 GET 请求的播放模型；空答、结构不对、业务码非 0 都算没有。
    ///
    /// 2026-11-20：站方把这一族门整体软拦截了（HTTP 200 + 0 字节，server: volc-dcdn），
    /// 而且与请求形态无关——v5 门、tab 门、单集门，四种 query、两种签名、带不带会话
    /// cookie，九种形态实测都是同一个空答（上游 N3urda/hongguoTV 当天也一样）。
    /// 所以这里不再赌某一种形态能活：**两种形态都发**——上游 0.16.10 的现行形态先发，
    /// 我们自己 551 Argus 那一套后发（后者是 11-20 03:37 还在答的那一形态）。
    ///
    /// 移植说明：551 Argus 那一套（`PlayerSigner`，见 core/Argus.kt）没有移植，
    /// 所以这里只发两种形态，见下面的 `// TODO(未移植)`。
    func tabVideoModelOnce(_ id: String, _ identity: PlaybackIdentity) throws -> JSONObj? {
        var failure: Error?
        var answered = false
        // 分集门问哪几个 host 由协议档案说了算（站方换域时不用发版）。
        for host in PlaybackProfiles.active.v5.tabGate.hosts {
            // ① v5 签名（现行，2026-11-23 实测答得出来）
            do {
                let body = try addressLookup { client in
                    try V5Playback.tabModel(client: client, identity: identity, id: id,
                                            now: self.clock(), host: host)
                }
                answered = true
                if let model = parseTabModel(body, id) { return model }
            } catch {
                if isCancellation(error) { throw error }
                if failure == nil { failure = error }
            }
            // ② 上游 0.16.10 的 v4 signPlayback 形态（站方哪天换回去还能接住）
            do {
                let body = try addressLookup { client in
                    try self.tabVideoModelText(host, id, identity, client: client)
                }
                answered = true
                if let model = parseTabModel(body, id) { return model }
            } catch {
                if isCancellation(error) { throw error }
                if failure == nil { failure = error }
            }
            // TODO(未移植): ③ 我们自己那套 551 Argus 形态（core/ContentRepository.kt 的
            //   tabVideoModelLegacyText + PlayerSigner.headers）。Argus.kt 还没移植，
            //   而它 2026-11-20 之后一直空答，所以先不发这一形态。
        }
        if !answered, let failure { throw failure }
        return nil
    }

    /// 从一次回答里取出这一集的播放模型。
    ///
    /// 模型挂在 video_model_data 下面这一集的位置上；老形状直接挂在 data 下面。
    func parseTabModel(_ text: String, _ id: String) -> JSONObj? {
        guard let root = parseJSONObject(text) else { return nil }
        let code = root.has("code") ? root.int("code", -1) : root.int("Code", -1)
        if code != 0 { return nil }
        guard let data = root.obj("data") else { return nil }
        let rows = data.obj("video_model_data") ?? data
        var row: JSONObj?
        if let direct = rows.obj(id) {
            row = direct
        } else {
            // Kotlin: rows.keys().asSequence().mapNotNull { rows.optJSONObject(it) }.firstOrNull()
            for key in rows.keys.sorted() {
                if let candidate = rows.obj(key) {
                    row = candidate
                    break
                }
            }
        }
        guard let row else { return nil }
        guard let raw = row["video_model"] else { return nil }
        let model: JSONObj?
        if let object = raw as? JSONObj {
            model = object
        } else if let string = raw as? String {
            model = parseJSONObject(string)
        } else {
            model = nil
        }
        guard let model else { return nil }
        // 没有片源、也没有第二个地址，就是这一集没有可播的东西。
        if (model.arr("video_list")?.count ?? 0) == 0 && !model.has("fallback_api") { return nil }
        return model
    }

    /// 上游 0.16.10 现行的那条 GET：完整设备资料 + 真实身份 + version 覆盖，
    /// 签名用 `Signer.signPlayback`，UA 用播放模型那一档，注册时下发的会话 cookie 一起带上。
    ///
    /// 2026-11-20 实测：站方这一族门当时整体软拦截，但形态照上游留着——
    /// 站方收紧是按「路径 + 指纹」来的，跟上游走最保险。
    func tabVideoModelText(_ host: String, _ id: String, _ identity: PlaybackIdentity,
                           client: HttpClient) throws -> String {
        // 设备资料用站方 App 的全套字段（VendorConstants.device），身份与版本覆盖在上面。
        var values = QueryValues()
        for pair in VendorConstants.devicePairs { values.put(pair.key, pair.value) }
        // 已存在就原位替换，不存在就追加到末尾（Kotlin 的 LinkedHashMap 语义）。
        values["device_id"] = identity.deviceId
        values["iid"] = identity.iid
        values["cdid"] = identity.cdid
        values["version_code"] = "73932"
        values["manifest_version_code"] = "73932"
        values["update_version_code"] = "73932"
        values["pv_player"] = "73932"
        values["version_name"] = "7.3.9.32"
        // App 这条 GET 把参数写在 query 上，body 是空的。
        values["video_id"] = id
        values["video_id_type"] = "0"
        values["device_level"] = String(Self.PLAYBACK_DEVICE_LEVEL)
        values["need_all_video_definition"] = "1"
        values["need_mp4_align"] = "0"
        values["use_os_player"] = "0"
        values["video_platform"] = "1024"
        values["source"] = "0"
        values["from_video_id"] = ""
        let base = "https://\(host)" + Self.PLAYBACK_TAB_PATH
        let signed = signer.signPlayback(base, values, body: nil, now: clock())
        var headers = signed.headers
        if headers["Accept-Language"] == nil { headers["Accept-Language"] = "zh-CN,zh;q=0.9" }
        // 上游这一门戴的是播放模型那一档 UA（71532 / SM-N9860）。
        headers["User-Agent"] = VendorConstants.PLAYER_UA
        // 注册时下发的会话 cookie 一起带上（上游 0.16.10 就是这么发的）。
        if !profileIsBlank(identity.cookie) { headers["Cookie"] = identity.cookie }
        let response = try client.send("GET", signed.url, headers: headers,
                                       timeout: Self.ADDRESS_CALL_TIMEOUT)
        if !response.isSuccessful { throw RepoError.httpStatus(response.status) }
        return String(decoding: response.data, as: UTF8.self)
    }

    /// 我们自己那套 551 Argus 形态的 query：参数顺序照抄站方 App。
    ///
    /// 顺序不是排版问题：签名把 query 的字节原样算进去，顺序变了就是另一份签名。
    /// App 的写法是「设备字段 → 注册身份（device_id / iid / cdid）→ 业务参数 → ts / _rticket」。
    ///
    /// 现在只有 551 Argus 那一形态（未移植）用它，留着是为了照原样保存参数表。
    func tabQuery(_ id: String, _ identity: PlaybackIdentity, _ ts: Int64, _ ticket: Int64) -> String {
        var values = QueryValues()
        for pair in Self.VIDEO_TAB_DEVICE_PARAMS { values.put(pair.0, pair.1) }
        values["device_id"] = identity.deviceId
        values["iid"] = identity.iid
        values["cdid"] = identity.cdid
        values["video_id"] = id
        values["video_id_type"] = "0"
        values["device_level"] = String(Self.PLAYBACK_DEVICE_LEVEL)
        values["need_all_video_definition"] = "1"
        values["need_mp4_align"] = "0"
        values["use_os_player"] = "0"
        values["video_platform"] = "1024"
        values["source"] = "0"
        values["from_video_id"] = ""
        values["ts"] = String(ts)
        values["_rticket"] = String(ticket)
        return values.pairs.map { Self.playbackEncode($0.0) + "=" + Self.playbackEncode($0.1) }
            .joined(separator: "&")
    }

    /// 播放接口现在的样子：带注册身份、不带签名。
    ///
    /// 2026-10-27：接口不再接受签名请求了——带着签名头和现编身份的请求回 HTTP 200 + 0 字节，
    /// 而带着平台注册的身份、完全不带签名头的请求被接受了。
    ///
    /// 2026-11-02：那还不是结局。接口又要签名了，而带着注册身份却没有签名头的请求，
    /// 同样被静默拒掉——HTTP 200、零字节。目录一直好着，所以唯一的症状是每一集都播十秒
    /// 试看然后停住。这里按 `Signer` 签每一条别的请求的方式签：query 带着注册身份和时间戳，
    /// 六个签名头一起走。
    ///
    /// 回答里每个被问到的分集都有一条，带的模型通常内联着各档清晰度；
    /// 只有部分回答指向另一个地址。
    func registeredStream(_ id: String, _ maxQuality: Int, _ window: [String]) throws -> StreamInfo {
        // 已经取过的地址就是不要钱的地址。
        if let cached = cachedAddress(id, maxQuality) { return cached }
        // 一条签名请求带一整段分集，这就是全部意义：注册——站方限量的事——
        // 这一整段只花一次，而不是每集一次。
        let ids = windowFor(id, window)
        let batch = try batchAddresses(ids, maxQuality)
        for (key, value) in batch { rememberAddress(key, maxQuality, value) }
        if let hit = batch[id] { return hit }
        // 回答回来了而没有这一集：它带的模型只有电视解不了的编码，而站方对单独问的一集
        // 回的是另一份模型。所以单独问它一次。
        let single = try batchAddresses([id], maxQuality)
        for (key, value) in single { rememberAddress(key, maxQuality, value) }
        if let hit = single[id] { return hit }
        throw RepoError.addressLookup(timedOut: false, message: "没有取到这一集的播放地址")
    }

    /// 几集一起问的地址，一次签名请求。
    ///
    /// 接口收一串 id：2026-11-05 实测，十五个回来每一集的完整模型，二十个被拒，
    /// 回的是「video_id list len over limit:20」。
    func batchAddresses(_ ids: [String], _ maxQuality: Int) throws -> [String: StreamInfo] {
        let list = ids.map { "\"\($0)\"" }.joined(separator: ",")
        let bodyText = """
        {"biz_param":{"detail_page_version":0,"device_level":\(Self.PLAYBACK_DEVICE_LEVEL),"disable_digg_stat":false,"need_all_video_definition":true,"need_mp4_align":false,"use_os_player":false,"use_server_dns":false,"video_platform":1024},"mixed_video_id_map":{"1004":[\(list)]}}
        """
        let body = Array(bodyText.utf8)
        let answerText = try signedPlaybackWithIdentity(body)
        guard let answer = parseJSONObject(answerText) else { throw RepoJsonError.shape }
        let code = answer.has("code") ? answer.int("code", -1) : answer.int("Code", -1)
        if code != 0 { throw RepoError.message("播放接口暂不可用") }
        guard let data = answer.obj("data") else { throw RepoError.message("播放信息为空") }
        var out: [String: StreamInfo] = [:]
        for id in ids {
            // 模型挂在这一集下面；老形状把它直接挂在 `data` 下面。
            var raw: Any?
            if let entry = data.obj(id), let value = entry["video_model"] {
                raw = value
            } else {
                raw = data["video_model"]
            }
            let model: JSONObj?
            if let object = raw as? JSONObj {
                model = object
            } else if let string = raw as? String {
                model = parseJSONObject(string)
            } else {
                model = nil
            }
            // 一集解不出来，不该把另外十四集拖下水。
            guard let model else { continue }
            guard let stream = try? episodeStream(model, maxQuality) else { continue }
            out[id] = stream
        }
        return out
    }

    /// 一集的地址，从回答带的模型里取。
    ///
    /// 一个所有档位都是 ByteVC2 的模型，没有任何电视解得了的东西——站方在一次要一整段的时候
    /// 就给这种，而同一集单独问回来是 ByteVC1。模型指向的第二个地址是出路，
    /// 所以模型自己没得放的时候就去要它。
    func episodeStream(_ model: JSONObj, _ maxQuality: Int) throws -> StreamInfo {
        if !playableRenditions(model).isEmpty { return try pickStream(model, maxQuality) }
        let fallback = fallbackApi(model)
        if !fallback.hasPrefix("https://") {
            throw RepoError.message("没有电视可播放的清晰度，请稍后再试或选择其他剧集")
        }
        let info = try fallbackInfo(fallback)
        if !playableRenditions(info).isEmpty { return try pickStream(info, maxQuality) }
        // 全档都是 ByteVC2：这一集的内联模型和它的备用地址都只给了电视解不了的编码。
        // 官方播放器这时会带着 codec_type 再要一次备用地址。2026-11-10 实测（漫剧
        // 《重生后我给emo修士当狗》第一集 7703473857562151961）：codec_type=3 才给 ByteVC1
        //（HEVC，电视能放），codec_type=0/1/2/4/5 以及不带这个参数都只给 ByteVC2。
        let compatible = try fallbackInfo(fallbackWithCodec(fallback, "3"))
        if !playableRenditions(compatible).isEmpty { return try pickStream(compatible, maxQuality) }
        // 还是只有 ByteVC2：备用地址自己带着站方的「vcube 改良」标记
        //（encode_user_tag=only_roi_vcube_improve_1）与它钉住的转码版本清单（force_fids），
        // 站方照着只给字节家的 ByteVC2，电视解不了。
        //
        // 2026-11-15 实测（短剧《修仙满级回现代，我让全家横着走！》第 40 集
        // 7703417207283272728）：把这两个参数去掉再问同一集，站方改给 ByteVC1，四个档位
        //（360p~1080p）全可播；只去掉其中一个仍然只给 ByteVC2。同一集去掉
        // encode_user_tag 之后 codec_type 换成 0/1/2/3/4/5/bytevc1/hevc 全都还是 ByteVC2，
        // 所以真正起作用的是「去掉这两个参数」，不是 codec_type。
        //
        // 这两个参数不是签名的一部分（备用地址的 auth_policy 只是 {"vs":3,"uid":"0"}），
        // 去掉之后地址照样有效——去掉 encode_user_tag 单独那一档实测长度从 16.7K 降到
        // 10.5K，正是从「五个 ByteVC2 档位」换成「四个 ByteVC1 档位」。
        let plain = try fallbackInfo(fallbackWithoutVcubeTags(fallback))
        // 到这里还是不行的话，就是真的没有电视能播的清晰度了（pickStream 会抛异常）。
        return try pickStream(plain, maxQuality)
    }

    /// 去掉备用地址上站方的「只给 ByteVC2」标记。
    ///
    /// 两个参数一起去掉才有效（实测），单独去掉任何一个都还是 ByteVC2。
    func fallbackWithoutVcubeTags(_ fallback: String) -> String {
        var out = fallback
        for name in ["encode_user_tag", "force_fids"] {
            out = out.replacingOccurrences(of: "([?&])" + name + "=[^&]*",
                                           with: "$1", options: .regularExpression)
            out = out.replacingOccurrences(of: "?&", with: "?")
        }
        return out
    }

    /// 备用地址（fallback_api）回来的播放信息。
    func fallbackInfo(_ fallback: String) throws -> JSONObj {
        let body = try text(fallback, timeout: Self.ADDRESS_CALL_TIMEOUT)
        guard let outer = parseJSONObject(body) else { throw RepoJsonError.shape }
        guard let data = outer.obj("video_info")?.obj("data") else {
            throw RepoError.message("没有播放资源")
        }
        return data
    }

    /// 给备用地址换一个 codec_type。
    ///
    /// 备用地址自己是带签名的（auth_policy 在 query 里），所以只能改 query，不能重签；
    /// 这里只动 codec_type 这一个参数，其余原样保留。
    func fallbackWithCodec(_ fallback: String, _ codec: String) -> String {
        let pattern = "([?&])codec_type=[^&]*"
        if fallback.range(of: pattern, options: .regularExpression) != nil {
            return fallback.replacingOccurrences(of: pattern, with: "$1codec_type=" + codec,
                                                 options: .regularExpression)
        }
        return fallback + (fallback.contains("?") ? "&" : "?") + "codec_type=" + codec
    }

    /// 一条请求带哪几集，想要的正好在里面。
    ///
    /// 窗口从想要的那一集开始，所以它后面那些——用户马上要看的那些——在同一个回答里。
    func windowFor(_ id: String, _ window: [String]) -> [String] {
        if window.isEmpty { return [id] }
        guard let index = window.firstIndex(of: id) else { return [id] }
        let last = max(0, window.count - Self.PLAYBACK_BATCH_SIZE)
        let from = min(index, last)
        let end = min(window.count, from + Self.PLAYBACK_BATCH_SIZE)
        return Array(window[from..<end])
    }

    // MARK: 地址缓存

    func addressKey(_ id: String, _ maxQuality: Int) -> String { "\(id):\(maxQuality)" }

    /// 这一集已经取过的地址，如果它还有用。
    func cachedAddress(_ id: String, _ maxQuality: Int) -> StreamInfo? {
        addressLock.lock()
        defer { addressLock.unlock() }
        let key = addressKey(id, maxQuality)
        guard let entry = addressCache[key] else { return nil }
        if clock() - entry.at > Self.ADDRESS_CACHE_TTL_MS {
            addressCache.removeValue(forKey: key)
            addressOrder.removeAll { $0 == key }
            return nil
        }
        return entry.stream
    }

    /// 留一个地址，好让它周围的几集不必再问一次。
    func rememberAddress(_ id: String, _ maxQuality: Int, _ stream: StreamInfo) {
        addressLock.lock()
        defer { addressLock.unlock() }
        let key = addressKey(id, maxQuality)
        if addressCache.count >= Self.ADDRESS_CACHE_MAX {
            // Kotlin 是 LinkedHashMap：满了就丢最老的那个键。
            while addressCache.count >= Self.ADDRESS_CACHE_MAX, let oldest = addressOrder.first {
                addressOrder.removeFirst()
                addressCache.removeValue(forKey: oldest)
            }
        }
        if addressCache[key] == nil { addressOrder.append(key) }
        addressCache[key] = CachedAddress(stream: stream, at: clock())
    }

    // MARK: - 老签名门（注册身份 → 签名 POST）

    /// 播放回答，用这台设备已经有的身份去问。
    ///
    /// 这是老的 POST 门。它以前用来一个身份扔一个：2026-11-05 实测，十个用同一个身份的
    /// 取址只答了一次、空了九次，于是每次取址都得注册一次。
    ///
    /// **2026-11-15 更正**：那个实测的解释是错的。现在测清楚了——站方发的号**有一半是坏的**，
    /// 而坏号是永久的（隔 30 秒再问还是全空）；「一个号只有第一次有回答」其实是
    /// 「这个号正好抽到了坏的那一半」。好号是可以一直用的（同一个号连取 60 集全部成功）。
    ///
    /// 所以这里也改成：先用手上这个身份问，空答才丢掉它、换一个再来一次——
    /// 保留「换号重试」的能力，又不会每次都白扔一个好号。
    func signedPlaybackWithIdentity(_ body: [UInt8]) throws -> String {
        var refusal: Error?
        for _ in 0...1 {
            let identity: PlaybackIdentity
            do {
                identity = try playbackIdentity()
            } catch {
                refusal = error
                continue
            }
            var body2 = ""
            do {
                body2 = try signedPlaybackAnswer(identity, body)
            } catch {
                refusal = error
                body2 = ""
            }
            if !profileIsBlank(body2) { return body2 }
            // 空答：这个号多半是坏的（站方发的号约一半坏，且坏号永久坏），换一个新的再试——
            // 但丢号要花站方的发号配额，所以走换号冷却（见 rotatePlaybackIdentity）。
            _ = rotatePlaybackIdentity(clock())
        }
        throw refusal ?? RepoError.emptySignedAnswer
    }

    /// 换一个身份再来一轮，但换号有冷却。
    ///
    /// 返回 true 表示这个身份已经换掉了（下一个请求会重新注册），false 表示还在冷却里。
    ///
    /// 换号要花站方的发号配额：2026-11-20 实测原先一集最多换八个号，一次检测就把配额
    /// 打爆，后半程的集数直接「注册被拒」+ 10 分钟退避。所以这里按上游 0.16.10 的量级，
    /// 两次换号之间至少隔 PLAYBACK_IDENTITY_ROTATE_COOLDOWN_MS。
    func rotatePlaybackIdentity(_ now: Int64) -> Bool {
        identityLock.lock()
        defer { identityLock.unlock() }
        if now - playbackIdentityRotatedAt < Self.PLAYBACK_IDENTITY_ROTATE_COOLDOWN_MS { return false }
        playbackIdentityRotatedAt = now
        // 只在「这个身份连着几问都是空答」时用——那说明站方已经不看这个身份了，
        // 留着它只会一直空答下去。
        registeredIdentity = nil
        return true
    }

    /// 播放回答，用第二个 host 作为出路。
    ///
    /// 主 host 对这个客户端回空 body，而同样的签名请求打到第二个 host 会带回完整模型。
    /// 两个是分别签的：签名覆盖 query 和时间戳，所以为这个 host 签的请求，
    /// 不是为另一个 host 签的请求。
    func signedPlaybackAnswer(_ identity: PlaybackIdentity, _ body: [UInt8]) throws -> String {
        var device: [String: String] = [:]
        for pair in Self.PLAYBACK_DEVICE_PARAMS { device[pair.0] = pair.1 }
        device["device_id"] = identity.deviceId
        device["iid"] = identity.iid
        var refusal: Error?
        for host in Self.PLAYBACK_HOSTS {
            var answer = ""
            do {
                answer = try signedPlaybackText(host, device, body)
            } catch {
                refusal = error
                answer = ""
            }
            if !profileIsBlank(answer) { return answer }
        }
        throw refusal ?? RepoError.emptySignedAnswer
    }

    /// 一条签名播放请求。
    ///
    /// 签名在这里做而不是光靠 `Signer.sign`，是因为接口要求注册身份同时出现在 query 里
    /// 和签名里面。
    func signedPlaybackText(_ host: String, _ device: [String: String], _ body: [UInt8]) throws -> String {
        let signed = signer.sign("https://\(host)/novel/player/multi_video_model/v1/", device, body: body)
        return try addressLookup { client in
            let response = try client.send("POST", signed.url, headers: signed.headers,
                                           body: Data(body), timeout: Self.ADDRESS_CALL_TIMEOUT)
            if !response.isSuccessful { throw RepoError.httpStatus(response.status) }
            return String(decoding: response.data, as: UTF8.self)
        }
    }

    // MARK: - 清晰度

    /// 一个模型带的各档清晰度，两种形状都认。
    ///
    /// 数组形状在条目里说每一档是什么；对象形状用清晰度当键，于是那个键就是
    /// 唯一写着尺寸的地方。
    func renditions(_ info: JSONObj) -> [(String, JSONObj)] {
        var out: [(String, JSONObj)] = []
        if let array = info.arr("video_list") {
            for item in array {
                if let object = item as? JSONObj { out.append(("", object)) }
            }
        }
        if let map = info.obj("video_list") {
            for (key, value) in map {
                if let object = value as? JSONObj { out.append((key, object)) }
            }
        }
        return out
    }

    /// 电视真的解得了的那些档。
    ///
    /// ByteVC2 的档位自称 `bvc2`，而且根本不带 avcC/hvcC 记录，所以 Android 的 extractor
    /// 只找到一条音轨、没有视频轨。只有 ByteVC1（HEVC）能放。
    func playableRenditions(_ info: JSONObj) -> [(String, JSONObj)] {
        var out: [(String, JSONObj)] = []
        for pair in renditions(info) {
            let item = pair.1
            let meta = item.obj("video_meta")
            var codec = item.str("codec_type")
            if codec.isEmpty { codec = meta?.str("codec_type") ?? "" }
            codec = codec.lowercased()
            if codec == "bytevc2" || codec == "bvc2" { continue }
            var url = item.str("main_url")
            if url.isEmpty { url = item.str("backup_url") }
            if url.isEmpty { continue }
            out.append(pair)
        }
        return out
    }

    /// 模型指向的第二个地址，按它抵达的形状取。
    func fallbackApi(_ model: JSONObj) -> String {
        guard let raw = model["fallback_api"], !(raw is NSNull) else { return "" }
        if let object = raw as? JSONObj { return object.str("fallback_api") }
        if let array = raw as? JSONArr { return jsonArrayString(array, 0) }
        if let string = raw as? String {
            if let object = parseJSONObject(string) { return object.str("fallback_api") }
            return string
        }
        return ""
    }

    /// 一个视频模型里那一档能播的清晰度。
    ///
    /// 模型把每一档描述了两遍：编码和尺寸在 `video_meta` 里，地址在条目顶上，
    /// 内容密钥在 `encrypt_info` 里。从老接口来的模型把这些全放在顶层，
    /// 所以每个字段都从两处读。
    func pickStream(_ info: JSONObj, _ maxQuality: Int) throws -> StreamInfo {
        let seed = info.str("key_seed")
        let pairs = playableRenditions(info)
        var rows: [(order: Int, row: RenditionRow)] = []
        for (order, pair) in pairs.enumerated() {
            let (key, item) = pair
            let meta = item.obj("video_meta")
            var url = item.str("main_url")
            if url.isEmpty { url = item.str("backup_url") }
            if url.isEmpty { continue }
            var definition = item.str("definition")
            if definition.isEmpty { definition = meta?.str("definition") ?? "" }
            if definition.isEmpty { definition = item.str("quality_desc") }
            if definition.isEmpty { definition = item.str("height") }
            if definition.isEmpty { definition = item.str("vheight") }
            if definition.isEmpty { definition = meta?.str("vheight") ?? "" }
            if definition.isEmpty { definition = key }
            rows.append((order, RenditionRow(url: url,
                                             height: Self.qualityNumber(definition),
                                             item: item)))
        }
        rows.sort { lhs, rhs in
            if lhs.row.height != rhs.row.height { return lhs.row.height > rhs.row.height }
            return lhs.order < rhs.order
        }
        let rowsOnly = rows.map { $0.row }
        let selected: RenditionRow
        if let hit = rowsOnly.first(where: { $0.height <= maxQuality }) {
            selected = hit
        } else if let last = rowsOnly.last {
            selected = last
        } else {
            throw RepoError.message("没有电视可播放的清晰度，请稍后再试或选择其他剧集")
        }
        var url = cleanUrl(selected.url)
        if !seed.isEmpty { url = try MediaCrypto.decryptUrl(url, seed: try decode64(seed)) }
        if !url.hasPrefix("https://") && !url.hasPrefix("http://") {
            throw RepoError.message("播放地址无效")
        }
        var spade = selected.item.str("spade_a")
        if spade.isEmpty { spade = selected.item.obj("encrypt_info")?.str("spade_a") ?? "" }
        var key: [UInt8]?
        if !spade.isEmpty { key = try? MediaCrypto.deriveKey(spade) }
        let quality: String
        if selected.height > 0 {
            quality = "\(selected.height)P" + (selected.height > maxQuality ? "（兼容资源）" : "")
        } else {
            quality = "自动"
        }
        return StreamInfo(url: url, key: key, quality: quality)
    }

    // MARK: - 老签名接口（多波并行）

    /// 老签名接口：一次一个身份、一波十二个一起问。
    ///
    /// 签名接口大约八次里有七次用空 body 拒绝一次。见 `SignedRetryPolicy`。
    func signedStream(_ id: String, _ maxQuality: Int) throws -> StreamInfo {
        let payloadText = """
        {"biz_param":{"detail_page_version":0,"device_level":\(Self.PLAYBACK_DEVICE_LEVEL),"disable_digg_stat":false,"need_all_video_definition":true,"need_mp4_align":false,"use_os_player":false,"use_server_dns":false,"video_platform":1024},"video_id":"\(id)"}
        """
        let payload = Array(payloadText.utf8)
        // 每次签名尝试都用一份新身份：以前写死的那一对被所有从 drpys 源码编出来的客户端
        // 共用，现在被静默封锁（HTTP 200、空 body），而把同一对生成的再用一次，后面的回答
        // 也会变回空 body——所以 `VendorConstants.newDevice` 是**每次尝试**调一次，
        // 不是每集调一次。
        //
        // 尝试是同时跑的，不是一前一后。接口大约八次里有七次用空 body 拒绝一次，而这个比例
        // 不随请求频率、身份、连接、服务器地址变——所以再问一次是唯一有用的东西，
        // 一次并行问十二次花一个来回，而串行问六次花六个。见 `SignedRetryPolicy`。
        //
        // 循环有两道界：波数，和墙钟预算。预算重要，因为每次尝试都带着取址自己的十秒调用
        // 时限，所以对着一个会挂住的服务器打波，会花掉一分钟的沉默——远远超过盯着屏幕的
        // 那个人愿意为一集等的时间。
        let started = clock()
        var refusal: Error?
        for wave in 0..<SignedRetryPolicy.WAVES {
            if !SignedRetryPolicy.waveAllowed(wave, clock() - started) { break }
            let answers = signedWave(payload)
            let usable = answers.filter { !profileIsBlank($0.body) }
            if usable.isEmpty {
                // 带正文回来的一个都没有。要不要降级取决于这是哪一种：接口回空 body 是拒绝
                //（去问公开页），而每次尝试都死于网络是网络死了（公开页在同一张死网上）。
                if answers.contains(where: { $0.failure == nil }) {
                    refusal = RepoError.emptySignedAnswer
                } else {
                    refusal = answers.compactMap { $0.failure }.first ?? RepoError.emptySignedAnswer
                }
                continue
            }
            for answer in usable {
                // 空 body 是那一次尝试被拒，不是对这一集的判决——见 EmptySignedAnswer。
                // 不是 JSON 的正文是同一个拒绝换了顶帽子，而这一波里的下一个回答可能是好的。
                do {
                    return try parseSignedStream(answer.body, maxQuality)
                } catch let error as RepoJsonError {
                    refusal = error
                }
            }
        }
        throw refusal ?? RepoError.emptySignedAnswer
    }

    /// 一次签名接口提问：每个身份一次，全部同时。
    func signedWave(_ payload: [UInt8]) -> [SignedAnswer] {
        let size = SignedRetryPolicy.WAVE_SIZE
        var answers = [SignedAnswer?](repeating: nil, count: size)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: size) { index in
            let answer: SignedAnswer
            do {
                let signed = signer.sign(Self.VIDEO_MODEL_API, VendorConstants.newDevice(), body: payload)
                let body = try text(signed.url, signed: signed, timeout: Self.ADDRESS_CALL_TIMEOUT)
                answer = SignedAnswer(body: body, failure: nil)
            } catch {
                answer = SignedAnswer(body: "", failure: error)
            }
            lock.lock()
            answers[index] = answer
            lock.unlock()
        }
        return answers.map { $0 ?? SignedAnswer(body: "", failure: RepoError.emptySignedAnswer) }
    }

    /// 从一次签名回答里读出能播的那一档。
    ///
    /// 从 `signedStream` 里拆出来，好让重试循环只需要判断「回答到底来没来」；
    /// 一切决定「放什么」的东西留在一个地方。
    func parseSignedStream(_ body: String, _ maxQuality: Int) throws -> StreamInfo {
        guard let data = parseJSONObject(body) else { throw RepoJsonError.shape }
        let code = data.has("code") ? data.int("code", -1) : data.int("Code", -1)
        if code != 0 { throw RepoError.message("播放接口暂不可用") }
        guard let map = data.obj("data") else { throw RepoError.message("播放信息为空") }
        // video_model 是 JSON 编码过的字符串，不是嵌套对象。
        var model = map.obj("video_model")
        if model == nil { model = parseJSONObject(map.str("video_model")) }
        guard let model else { throw RepoError.message("播放信息为空") }
        // Kotlin: when(raw) { JSONObject -> …; JSONArray -> …; else -> 当字符串解析 }
        let fallback: String
        if let object = model["fallback_api"] as? JSONObj {
            fallback = object.str("fallback_api")
        } else if let array = model["fallback_api"] as? JSONArr {
            fallback = jsonArrayString(array, 0)
        } else {
            let rawText = jsonValueString(model["fallback_api"]) ?? "null"
            fallback = parseJSONObject(rawText)?.str("fallback_api") ?? rawText
        }
        if !fallback.hasPrefix("https://") { throw RepoError.message("播放地址格式异常") }
        let infoBody = try text(fallback, timeout: Self.ADDRESS_CALL_TIMEOUT)
        guard let outer = parseJSONObject(infoBody) else { throw RepoJsonError.shape }
        guard let info = outer.obj("video_info")?.obj("data") else {
            throw RepoError.message("没有播放资源")
        }
        guard let videoList = info.obj("video_list") else {
            throw RepoError.message("没有可用清晰度")
        }
        // ByteVC2 的档位自称 `bvc2`，而且根本不带 avcC/hvcC 记录，所以 Android 的
        // extractor 只找到一条音轨、没有视频轨。只有 ByteVC1（HEVC）能放。
        var rows: [(height: Int, key: String, item: JSONObj)] = []
        for (key, value) in videoList {
            guard let object = value as? JSONObj else { continue }
            if object.str("main_url").isEmpty { continue }
            let codec = object.str("codec_type").lowercased()
            if codec == "bytevc2" || codec == "bvc2" { continue }
            var definition = object.str("definition")
            if definition.isEmpty { definition = object.str("quality_desc") }
            if definition.isEmpty { definition = object.str("height") }
            if definition.isEmpty { definition = object.str("vheight") }
            if definition.isEmpty { definition = object.str("quality") }
            if definition.isEmpty { definition = key }
            rows.append((height: Self.qualityNumber(definition), key: key, item: object))
        }
        rows.sort { lhs, rhs in
            if lhs.height != rhs.height { return lhs.height > rhs.height }
            return lhs.key < rhs.key
        }
        let selected: (height: Int, key: String, item: JSONObj)
        if let hit = rows.first(where: { $0.height <= maxQuality }) {
            selected = hit
        } else if let last = rows.last {
            selected = last
        } else {
            throw RepoError.message("没有电视可播放的清晰度，请稍后再试或选择其他剧集")
        }
        let item = selected.item
        var url = cleanUrl(item.str("main_url"))
        let seed = info.str("key_seed")
        if !seed.isEmpty { url = try MediaCrypto.decryptUrl(url, seed: try decode64(seed)) }
        if !url.hasPrefix("https://") && !url.hasPrefix("http://") {
            throw RepoError.message("播放地址无效")
        }
        var key: [UInt8]?
        let spade = item.str("spade_a")
        if !spade.isEmpty { key = try MediaCrypto.deriveKey(spade) }
        let quality: String
        if selected.height > 0 {
            quality = "\(selected.height)P" + (selected.height > maxQuality ? "（兼容资源）" : "")
        } else {
            quality = "自动"
        }
        return StreamInfo(url: url, key: key, quality: quality)
    }

    // MARK: - 公开页

    /// 公开播放页：最后一个来源，不需要签名，但只有前三集、360p。
    func webStream(_ seriesId: String, _ id: String, _ maxQuality: Int) throws -> StreamInfo {
        var html = ""
        do {
            html = try addressLookup { client in
                try text("\(site)/player/\(seriesId)/\(id)", client: client,
                         timeout: Self.ADDRESS_CALL_TIMEOUT)
            }
        } catch {
            if let repo = error as? RepoError, case .httpStatus(404) = repo {
                throw RepoError.publicPageHasNoEpisode
            }
            throw error
        }
        let raw = firstRegexMatch(html, "\"contentUrl\"\\s*:\\s*\"([^\"]+)\"")
            ?? firstRegexMatch(html, "\"main_url\"\\s*:\\s*\"([^\"]+)\"")
        guard let raw else { throw RepoError.message("播放地址暂不可用") }
        // 页面上烤进去的 Range 参数会把播放截成那一段。
        var url = cleanUrl(raw)
        url = url.replacingOccurrences(of: "([?&])Range=[^&]*", with: "$1",
                                       options: [.regularExpression, .caseInsensitive])
        while url.hasSuffix("?") || url.hasSuffix("&") { url.removeLast() }
        if !url.hasPrefix("https://") && !url.hasPrefix("http://") {
            throw RepoError.message("播放地址格式异常")
        }
        let height = firstRegexMatch(url, "(\\d{3,4})p").flatMap { Int($0) } ?? 0
        let quality: String
        if height > 0 {
            quality = "\(height)P" + (height > maxQuality ? "（兼容资源）" : "")
        } else {
            quality = "自动"
        }
        return StreamInfo(url: url, key: nil, quality: quality)
    }

    // MARK: - 身份

    /// 注册一台匿名设备，或者把这个仓库已经有的那台交回来。
    ///
    /// - Throws: 注册发不出去，或者答回来的东西不带播放请求要的那两个数字时。
    func playbackIdentity() throws -> PlaybackIdentity {
        identityLock.lock()
        defer { identityLock.unlock() }
        if let identity = registeredIdentity {
            // 身份可以跨集复用（2026-11-15 实测：同一个身份连取 60 集全部成功），
            // 但也不该用一个身份用到天荒地老——站方可能慢慢地不看它了。
            // 所以给它定个寿命：过了就换一个，省得哪天它开始一直空答。
            if clock() - registeredIdentityAt < Self.PLAYBACK_IDENTITY_MAX_AGE_MS { return identity }
            registeredIdentity = nil
        }
        let now = clock()
        // 站方拒绝发号：那个窗口是分钟级的，不是秒级。
        if registrationRefusedUntil > now {
            throw RepoError.registrationUnavailable(retryAfterMs: registrationRefusedUntil - now,
                                                    reason: Self.REGISTRATION_REFUSED_REASON)
        }
        if registrationFailedAt > 0 && now - registrationFailedAt < Self.PLAYBACK_REGISTRATION_RETRY_MS {
            // 窗口是从尝试**失败**的那一刻量的，不是从它开始的那一刻：一次花了二十秒才失败的
            // 尝试，已经把窗口花掉了。剩下的那点时间跟着异常一起走，好让调用方在窗口结束之前
            // 不再敲门。
            throw RepoError.registrationUnavailable(
                retryAfterMs: Self.PLAYBACK_REGISTRATION_RETRY_MS - (now - registrationFailedAt),
                reason: "")
        }
        let identity: PlaybackIdentity
        do {
            identity = try registerIdentity(now)
        } catch {
            registrationFailedAt = clock()
            // 被拒绝不是网络抖动：是站方在说「现在不发号给这个客户端」，对它的回答是等，
            // 不是再问。再问一次正是让这个限制持续更久的做法。
            if isRegistrationRefused(error) {
                registrationRefusedUntil = clock() + Self.PLAYBACK_REGISTRATION_REFUSED_BACKOFF_MS
                throw RepoError.registrationUnavailable(
                    retryAfterMs: Self.PLAYBACK_REGISTRATION_REFUSED_BACKOFF_MS,
                    reason: Self.REGISTRATION_REFUSED_REASON)
            }
            throw error
        }
        registeredIdentity = identity
        registeredIdentityAt = clock()
        registrationFailedAt = 0
        return identity
    }

    /// 一次注册尝试；第一次停住时，换一条新连接再试一次。
    ///
    /// 停住的连接不会因为同一根 socket 上再问一次就回来。这里把连接池丢掉再发一次：
    /// 名字重新解析，新的尝试可能落到另一台边缘——电视上就是这样：一条到某台边缘的连接
    /// 静坐了十秒，而到另一台的新连接 215 ms 就答了。
    ///
    /// 只有「停住」才赚到第二次尝试。被拒绝的连接是在跟一个不在的主机说话，
    /// 再问一次答案还是一样。
    func registerIdentity(_ now: Int64) throws -> PlaybackIdentity {
        do {
            return try PlaybackDevice.register(http, now: now)
        } catch {
            if !isTimeoutFailure(error) || isCancellation(error) { throw error }
            return try PlaybackDevice.register(http.isolated(), now: now)
        }
    }

    /// 一次取址；第一次死于网络时，换一条新连接再来一次。
    ///
    /// 停住的连接不会因为同一根 socket 上再问一次就回来。这里丢掉池子里的连接再发一次：
    /// 名字重新解析，新的连接可以落到另一台边缘。电视上实测 2026-11-01：到某台边缘的旧连接
    /// 静坐了 10.04 s 和 15.03 s，而到另一台的新连接 215 ms 就答了。
    func addressLookup<T>(_ body: (HttpClient) throws -> T) throws -> T {
        do {
            return try body(http)
        } catch {
            if !isTimeoutFailure(error) || isCancellation(error) { throw error }
            return try body(http.isolated())
        }
    }
}
