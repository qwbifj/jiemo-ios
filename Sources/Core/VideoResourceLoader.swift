// SPDX-License-Identifier: GPL-3.0-only
//
// 把加密流接进 AVPlayer。
//
// AVPlayer 只认标准协议，但 `AVURLAsset.resourceLoader` 允许我们接管任意自定义 scheme：
// 播放器每次要数据都会回调这里，我们现取现解再喂回去 —— 不需要本地 HTTP 服务。
//
import AVFoundation

final class VideoResourceLoader: NSObject, AVAssetResourceLoaderDelegate {

    /// 自定义 scheme，播放时用它包住真实地址
    static let scheme = "jiemo"

    private let video: RemoteVideo
    /// 串行队列：解密和读取都不是线程安全的，必须一个一个来
    private let queue = DispatchQueue(label: "com.jiemo.videoloader")

    init(video: RemoteVideo) {
        self.video = video
    }

    /// 单次回给播放器的最大字节数，太大会长时间占住解码
    private static let chunkSize = 512 * 1024

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        queue.async { [weak self] in
            guard let self else {
                loadingRequest.finishLoading(with: VideoError.message("播放器已释放"))
                return
            }
            do {
                try self.handle(loadingRequest)
            } catch {
                loadingRequest.finishLoading(with: error)
            }
        }
        return true
    }

    /// 播放器取消请求时把流也关掉，别让请求继续排队
    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        // 取消由播放器自己收尾，这里再 finish 会触发
        // "finishLoadingWithError was sent to an instance that was already finished"
        debugLog("cancel offset=\(loadingRequest.dataRequest?.requestedOffset ?? -1)")
        video.close()
    }

    private func debugLog(_ message: String) {
        if ProcessInfo.processInfo.environment["JIEMO_DEBUG"] == "1" {
            print("[loader] \(message)")
            fflush(stdout)
        }
    }

    private func handle(_ request: AVAssetResourceLoadingRequest) throws {
        // 第一次会先问「有多大、是什么类型」
        if video.total == 0 {
            try video.prepare()
            debugLog("prepare ok total=\(video.total) duration=\(video.durationMs)")
        }

        if let info = request.contentInformationRequest {
            info.contentLength = video.total
            info.contentType = "public.mpeg-4"
            info.isByteRangeAccessSupported = true
        }

        guard let dataRequest = request.dataRequest else {
            request.finishLoading()
            return
        }

        let start = Int64(dataRequest.requestedOffset)
        let wanted = dataRequest.requestsAllDataToEndOfResource ? Int(video.total - start) : dataRequest.requestedLength
        debugLog("request offset=\(start) wanted=\(wanted) allToEnd=\(dataRequest.requestsAllDataToEndOfResource)")
        var cursor = start
        var written = 0

        while written < wanted {
            let remaining = wanted - written
            let size = min(Self.chunkSize, remaining)
            let chunk = try video.read(cursor, size)
            if chunk.isEmpty { break }
            dataRequest.respond(with: Data(chunk))
            cursor += Int64(chunk.count)
            written += chunk.count
        }
        debugLog("finish offset=\(start) written=\(written)")
        request.finishLoading()
    }
}
