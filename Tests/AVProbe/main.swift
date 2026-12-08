// SPDX-License-Identifier: GPL-3.0-only
//
// AVFoundation 探针：验证 AVURLAsset + 自定义 scheme + 资源加载器能不能吃下解密流。
// 在 macOS 上跑（AVFoundation 同一套），比模拟器快得多。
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

let assetURL = URL(string: "jiemo://episode/probe")!
let asset = AVURLAsset(url: assetURL, options: [
    AVURLAssetPreferPreciseDurationAndTimingKey: true,
])
asset.resourceLoader.setDelegate(loader, queue: DispatchQueue(label: "com.jiemo.probe.loader"))

log("asset 异步加载中…")
let semaphore = DispatchSemaphore(value: 0)
asset.loadValuesAsynchronously(forKeys: ["playable", "duration", "tracks"]) {
    var error: NSError?
    let playableStatus = asset.statusOfValue(forKey: "playable", error: &error)
    log("playable status=\(playableStatus.rawValue) error=\(String(describing: error))")

    let durationStatus = asset.statusOfValue(forKey: "duration", error: &error)
    log("duration status=\(durationStatus.rawValue) error=\(String(describing: error))")
    log("duration=\(asset.duration.seconds)")

    let tracksStatus = asset.statusOfValue(forKey: "tracks", error: &error)
    log("tracks status=\(tracksStatus.rawValue) error=\(String(describing: error))")
    log("tracks=\(asset.tracks.count)")
    for track in asset.tracks {
        log("  track mediaType=\(track.mediaType.rawValue) size=\(track.naturalSize) bitrate=\(track.estimatedDataRate)")
    }
    semaphore.signal()
}
semaphore.wait()

// 再用 AVPlayerItem 看能不能进入 readyToPlay
let item = AVPlayerItem(asset: asset)
let player = AVPlayer(playerItem: item)
player.isMuted = true
var observation: NSKeyValueObservation?
let statusSemaphore = DispatchSemaphore(value: 0)
observation = item.observe(\.status, options: [.new, .initial]) { observed, _ in
    log("item.status=\(observed.status.rawValue) error=\(String(describing: observed.error))")
    if observed.status == .readyToPlay || observed.status == .failed {
        statusSemaphore.signal()
    }
}
let deadline = DispatchTime.now() + 25
let result = statusSemaphore.wait(timeout: deadline)
if result == .timedOut {
    log("item 25 秒内没有进入 readyToPlay/failed，status=\(item.status.rawValue)")
}
observation?.invalidate()

if item.status == .readyToPlay {
    player.play()
    Thread.sleep(forTimeInterval: 4)
    let time = player.currentTime().seconds
    log("播放 4 秒后 currentTime=\(time)")
    if time.isFinite && time > 0 {
        log("== AVPlayer 能播 ==")
        exit(0)
    }
    log("== AVPlayer 起播但时间没走 ==")
    exit(2)
}

log("== AVPlayer 打不开 ==")
exit(1)
