// SPDX-License-Identifier: GPL-3.0-only
//
// AVPlayer 封装：一次只播一集，换集就换 AVPlayerItem + 新的 RemoteVideo/资源加载器。
//
import AVFoundation
import UIKit

final class PlayerEngine {

    let player = AVPlayer()

    private var remote: RemoteVideo?
    private var loader: VideoResourceLoader?
    private var item: AVPlayerItem?
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?

    /// 播放进度（秒），每 0.5 秒回调
    var onTime: ((Double) -> Void)?
    /// 预览层：静音、出首帧后暂停
    var isMuted = false
    var pauseWhenReady = false
    /// 首帧可播
    var onReady: (() -> Void)?
    /// 播完
    var onEnded: (() -> Void)?
    /// 失败
    var onFailed: ((String) -> Void)?
    /// 缓冲态变化
    var onBuffering: ((Bool) -> Void)?

    init() {
        player.actionAtItemEnd = .pause
        player.automaticallyWaitsToMinimizeStalling = true

        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            guard let self else { return }
            let seconds = time.seconds
            if seconds.isFinite {
                self.onTime?(seconds)
            }
            self.onBuffering?(self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate)
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self, let item = note.object as? AVPlayerItem, item === self.player.currentItem else { return }
            self.onEnded?()
        }
    }

    deinit {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        statusObservation?.invalidate()
    }

    /// 载入一路解密的流。startSec > 0 时自动定位到断点。
    func load(info: StreamInfo, startSec: Double, speed: Double) {
        unloadItem()

        let video = RemoteVideo(info: info)
        let resourceLoader = VideoResourceLoader(video: video)
        remote = video
        loader = resourceLoader

        // 自定义 scheme：真实地址由资源加载器按 Range 现取现解，AVPlayer 只认这个壳
        let stamp = UInt64(Date().timeIntervalSince1970 * 1000)
        guard let url = URL(string: "jiemo://episode/\(stamp)") else {
            onFailed?("播放地址无效")
            return
        }
        let asset = AVURLAsset(url: url, options: [
            AVURLAssetPreferPreciseDurationAndTimingKey: true,
        ])
        asset.resourceLoader.setDelegate(resourceLoader, queue: DispatchQueue(label: "com.jiemo.loader"))
        install(AVPlayerItem(asset: asset), startSec: startSec, speed: speed)
    }

    /// 播放本地已下载的文件（已解密，直接交给 AVPlayer）
    func loadLocal(url: URL, startSec: Double, speed: Double) {
        unloadItem()
        let asset = AVURLAsset(url: url, options: [
            AVURLAssetPreferPreciseDurationAndTimingKey: true,
        ])
        install(AVPlayerItem(asset: asset), startSec: startSec, speed: speed)
    }

    private func install(_ newItem: AVPlayerItem, startSec: Double, speed: Double) {
        newItem.preferredForwardBufferDuration = 8
        item = newItem

        statusObservation?.invalidate()
        statusObservation = newItem.observe(\.status, options: [.new]) { [weak self] observed, _ in
            guard let self else { return }
            switch observed.status {
            case .readyToPlay:
                DispatchQueue.main.async {
                    if startSec > 0 {
                        self.player.seek(to: CMTime(seconds: startSec, preferredTimescale: 600))
                    }
                    self.player.isMuted = self.isMuted
                    if self.pauseWhenReady {
                        // 预览层：先播一下拿到首帧，再停住
                        self.player.rate = 1
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            self.player.pause()
                        }
                    } else {
                        self.player.rate = Float(max(0.5, min(3.0, speed)))
                    }
                    self.onReady?()
                }
            case .failed:
                DispatchQueue.main.async {
                    self.onFailed?(observed.error?.localizedDescription ?? "播放失败")
                }
            default:
                break
            }
        }

        player.replaceCurrentItem(with: newItem)
    }

    var isPlaying: Bool {
        player.rate != 0 && player.timeControlStatus != .paused
    }

    var currentTime: Double {
        let seconds = player.currentTime().seconds
        return seconds.isFinite ? seconds : 0
    }

    var duration: Double {
        guard let item, item.status == .readyToPlay else { return 0 }
        let seconds = item.duration.seconds
        return seconds.isFinite ? seconds : 0
    }

    func play(speed: Double) {
        player.rate = Float(max(0.5, min(3.0, speed)))
    }

    func pause() {
        player.pause()
    }

    func seek(to seconds: Double) {
        guard seconds.isFinite, seconds >= 0 else { return }
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func unloadItem() {
        player.pause()
        statusObservation?.invalidate()
        statusObservation = nil
        if player.currentItem != nil {
            player.replaceCurrentItem(with: nil)
        }
        remote?.close()
        remote = nil
        loader = nil
        item = nil
    }

    func stop() {
        unloadItem()
        player.pause()
    }
}
