// SPDX-License-Identifier: GPL-3.0-only
//
// AVFoundation 探针：验证 AVURLAsset + 自定义 scheme + 资源加载器能不能吃下解密流。
// 注意：AVPlayer 的加载要靠主线程 RunLoop 推动，不能用信号量把主线程堵死。
//
import AVFoundation
import Foundation

func log(_ message: String) {
    print(message)
    fflush(stdout)
}

func fail(_ message: String) -> Never {
    log("FAILED: \(message)")
    exit(1)
}

/// 一边跑 RunLoop 一边等条件成立（等价于 iOS 上主线程正常转）
@discardableResult
func spin(until condition: () -> Bool, timeout: TimeInterval) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
    return condition()
}

let repo = ContentRepository()

let home: CatalogPage
let detail: Detail
let stream: StreamInfo
do {
    home = try repo.home(page: 1, type: .short)
    guard let first = home.items.first else { fail("首页空") }
    detail = try repo.detail(id: first.id)
    guard let episode = detail.episodes.first else { fail("分集空") }
    stream = try repo.stream(seriesId: first.id, id: episode)
} catch {
    fail("取流失败: \(error)")
}

log("stream: \(stream.quality) key=\(stream.key?.count ?? 0) url=\(stream.url.prefix(60))")

setenv("JIEMO_DEBUG", "1", 1)
let video = RemoteVideo(info: stream)
let loader = VideoResourceLoader(video: video)

let asset = AVURLAsset(url: URL(string: "jiemo://episode/probe")!, options: [
    AVURLAssetPreferPreciseDurationAndTimingKey: true,
])
asset.resourceLoader.setDelegate(loader, queue: DispatchQueue(label: "com.jiemo.probe.loader"))

var assetDone = false
asset.loadValuesAsynchronously(forKeys: ["playable", "duration", "tracks"]) {
    assetDone = true
}
guard spin(until: { assetDone }, timeout: 20) else { fail("asset 20 秒没加载完") }

var error: NSError?
log("playable status=\(asset.statusOfValue(forKey: "playable", error: &error).rawValue) error=\(String(describing: error))")
log("duration=\(asset.duration.seconds)")
log("tracks=\(asset.tracks.count)")
for track in asset.tracks {
    log("  track mediaType=\(track.mediaType.rawValue) size=\(track.naturalSize)")
}

// 用 AVPlayerItem 看能不能进入 readyToPlay（主线程 RunLoop 一直在转）
let item = AVPlayerItem(asset: asset)
let player = AVPlayer(playerItem: item)
player.isMuted = true

let ready = spin(until: { item.status != .unknown }, timeout: 30)
log("item.status=\(item.status.rawValue) error=\(String(describing: item.error)) ready=\(ready)")

if item.status == .readyToPlay {
    player.play()
    Thread.sleep(forTimeInterval: 5)
    let time = player.currentTime().seconds
    log("播放 5 秒后 currentTime=\(time)")
    if time.isFinite && time > 0 {
        log("== AVPlayer 能播 ==")
        exit(0)
    }
    log("== AVPlayer 起播但时间没走 ==")
    exit(2)
}

log("== AVPlayer 打不开 ==")
exit(1)
