// SPDX-License-Identifier: GPL-3.0-only
//
// 一路加密流：HTTP Range 读取 + 实时解密。
//
// 对照 Android 端的 `RemoteVideo.kt`。之所以不用本地 HTTP 代理，是因为
// iOS 有 `AVAssetResourceLoaderDelegate` —— 播放器每次要数据时回调我们，
// 我们现取现解，不需要另起服务、也不占端口。
//
import Foundation

struct StreamInfo {
    let url: String
    let key: [UInt8]?
    let quality: String
}

enum VideoError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let m): return m
        }
    }
}

final class RemoteVideo {

    let info: StreamInfo

    private(set) var total: Int64 = 0
    private(set) var durationMs: Int64 = 0
    /// 已解密的头部，`decrypt` 要用它覆盖
    private(set) var header: [UInt8] = []
    private var prepared: MediaCrypto.Prepared?
    private var prefix: [UInt8] = []
    private var ready = false
    private var closed = false
    private let lock = NSRecursiveLock()

    /// 一次 Range 最多要 8MB，和 Android 端一致
    private static let maxRange: Int64 = 8 * 1024 * 1024
    private static let maxContinuations = 64
    /// 少于这个时长的是预览片段，不是正片
    private static let sampleClipMaxMs: Int64 = 12_000

    init(info: StreamInfo) {
        self.info = info
    }

    // MARK: - 准备

    /// 读出索引并确认这确实是一集
    @discardableResult
    func prepare() throws -> RemoteVideo {
        lock.lock()
        defer { lock.unlock() }
        if prepared != nil { return self }

        let first = try range(0, 256 * 1024 - 1)
        total = first.total
        prefix = first.bytes

        let headerEnd = try MediaCrypto.headerEnd(first.bytes, total: total)
        var headerBytes = first.bytes
        if headerEnd > first.bytes.count {
            let rest = try range(Int64(first.bytes.count), Int64(headerEnd - 1))
            headerBytes += rest.bytes
        } else {
            headerBytes = Array(first.bytes[0..<headerEnd])
        }
        header = headerBytes

        let index = try MediaCrypto.prepare(headerBytes, key: info.key)
        if index.samples.contains(where: { $0.end > total }) {
            throw VideoError.message("视频样本超出资源大小")
        }
        durationMs = MediaCrypto.mediaDurationMs(headerBytes) ?? 0
        if durationMs > 0, durationMs <= Self.sampleClipMaxMs {
            throw VideoError.message("这是预览片段，不是正片（\(durationMs)ms）")
        }

        prepared = index
        ready = true
        return self
    }

    // MARK: - 读取

    /// 读 [start, start+length) 并解密
    func read(_ start: Int64, _ length: Int) throws -> [UInt8] {
        lock.lock()
        defer { lock.unlock() }
        guard length > 0, length <= 1024 * 1024, start >= 0 else {
            throw VideoError.message("读取参数非法")
        }
        if closed { throw VideoError.message("播放已取消") }
        guard ready, let prepared else { throw VideoError.message("视频尚未准备完成") }

        let size = total
        if start >= size { return [] }
        let end = min(size, start + Int64(length))

        // 先用预热缓存，够不着的部分再请求
        var cached = prefix
        if start >= Int64(cached.count), !cached.isEmpty {
            prefix = []
            cached = []
        }
        let available = max(0, Int(min(end, Int64(cached.count)) - start))
        var raw: [UInt8] = available > 0 ? Array(cached[Int(start)..<(Int(start) + available)]) : []
        if start + Int64(available) < end {
            let rest = try range(start + Int64(available), end - 1)
            raw += rest.bytes
        }
        return try MediaCrypto.decrypt(raw, start: start, key: info.key, prepared: prepared)
    }

    func close() {
        lock.lock()
        closed = true
        lock.unlock()
    }

    // MARK: - Range 请求

    private struct RangeResult {
        let bytes: [UInt8]
        let total: Int64
    }

    /// 服务器可能少给，继续往后要就行
    private func range(_ start: Int64, _ end: Int64) throws -> RangeResult {
        guard start >= 0, end >= start, end - start < Self.maxRange else {
            throw VideoError.message("请求范围过大")
        }
        var out: [UInt8] = []
        var cursor = start
        var full: Int64 = 0
        var continuations = 0

        while cursor <= end {
            let part = try requestRange(cursor, end)
            full = part.total
            if part.bytes.isEmpty { break }
            out += part.bytes
            cursor += Int64(part.bytes.count)
            if cursor > end || cursor > full - 1 { break }
            continuations += 1
            if continuations > Self.maxContinuations {
                throw VideoError.message("视频分段响应过短")
            }
        }
        return RangeResult(bytes: out, total: full)
    }

    private func requestRange(_ start: Int64, _ end: Int64) throws -> RangeResult {
        guard let url = URL(string: info.url) else {
            throw VideoError.message("播放地址无效")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue(Vendor.iosVideoUA, forHTTPHeaderField: "User-Agent")
        request.setValue("https://novel.snssdk.com/", forHTTPHeaderField: "Referer")
        request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")

        let (data, response) = try HTTP.sync(request)
        guard response.statusCode == 206 else {
            throw VideoError.message("视频服务器不支持分段读取（HTTP \(response.statusCode)）")
        }
        guard let contentRange = response.value(forHTTPHeaderField: "Content-Range"),
              let parsed = Self.parseContentRange(contentRange) else {
            throw VideoError.message("视频分段响应异常")
        }
        let (from, to, full) = parsed
        guard full > 0 else { throw VideoError.message("视频分段范围不匹配") }
        guard from == start, to >= from, to <= full - 1 else {
            throw VideoError.message("视频分段范围不匹配")
        }
        if total != 0, full != total {
            throw VideoError.message("视频资源已变化，请重试")
        }

        // 服务器可能给多了，只取请求范围内的部分
        let usable = min(to, end)
        let need = Int(usable - from + 1)
        guard need > 0 else { throw VideoError.message("视频分段为空") }
        var bytes = [UInt8](data)
        if bytes.count > need { bytes = Array(bytes[0..<need]) }
        return RangeResult(bytes: bytes, total: full)
    }

    /// `bytes 0-1023/204800`
    private static func parseContentRange(_ value: String) -> (Int64, Int64, Int64)? {
        let parts = value.split(separator: " ")
        guard parts.count == 2, parts[0] == "bytes" else { return nil }
        let nums = parts[1].split(separator: "/")
        guard nums.count == 2 else { return nil }
        let span = nums[0].split(separator: "-")
        guard span.count == 2,
              let from = Int64(span[0]),
              let to = Int64(span[1]),
              let full = Int64(nums[1]) else { return nil }
        return (from, to, full)
    }
}

// MARK: - 同步 HTTP

enum HTTP {

    /// 同步发一个请求。资源加载器的回调本身在后台线程，这里阻塞等待不会卡 UI。
    static func sync(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let semaphore = DispatchSemaphore(value: 0)
        var result: (Data, HTTPURLResponse)?
        var failure: Error?

        URLSession.shared.dataTask(with: request) { data, response, error in
            if let error {
                failure = error
            } else if let data, let http = response as? HTTPURLResponse {
                result = (data, http)
            } else {
                failure = VideoError.message("网络响应无效")
            }
            semaphore.signal()
        }.resume()

        semaphore.wait()
        if let failure { throw failure }
        guard let result else { throw VideoError.message("网络请求失败") }
        return result
    }
}

/// 请求头里的固定标识，和 Android 端保持一致
enum Vendor {
    static let iosVideoUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
}
