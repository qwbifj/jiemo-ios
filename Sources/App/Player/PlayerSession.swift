// SPDX-License-Identifier: GPL-3.0-only
//
// 播放会话：进播放页 → 取详情 → 取流 → 起播；切集/续看/自动连播/进度存盘。
//
import Foundation
import UIKit

final class PlayerSession: ObservableObject {

    let series: Series
    private let repo: ContentRepository
    private let store: Store
    private let playQueue: DispatchQueue
    let engine = PlayerEngine()
    /// 上下相邻两集的预览播放器（静音、只留首帧）
    let prevEngine = PlayerEngine()
    let nextEngine = PlayerEngine()

    @Published private(set) var episodes: [String] = []
    @Published private(set) var index: Int = 0
    @Published private(set) var loading = true
    @Published private(set) var loadingText = "正在准备…"
    @Published private(set) var errorText: String?
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var playing = false
    @Published private(set) var speed: Double = 1
    @Published private(set) var quality: String = ""
    @Published private(set) var buffering = false

    private var localMode = false
    private var localEpisodes: [DownloadedEpisode] = []
    private var loadToken = 0
    private var neighborToken = 0
    private var lastSaveAt = Date.distantPast
    /// 从外部点进来时要跳到的断点；剧内翻页用自己的每集断点
    private var pendingResume: Double = 0

    init(series: Series, repo: ContentRepository, store: Store, playQueue: DispatchQueue) {
        self.series = series
        self.repo = repo
        self.store = store
        self.playQueue = playQueue
        self.speed = store.speed
        self.quality = "\(store.quality)P"
        prevEngine.isMuted = true
        prevEngine.pauseWhenReady = true
        nextEngine.isMuted = true
        nextEngine.pauseWhenReady = true

        engine.onTime = { [weak self] seconds in
            guard let self else { return }
            self.currentTime = seconds
            self.duration = self.engine.duration
            self.saveProgressPeriodically(seconds)
        }
        engine.onReady = { [weak self] in
            guard let self else { return }
            self.loading = false
            self.errorText = nil
            self.playing = self.engine.isPlaying
            if self.pendingResume > 0 {
                self.engine.seek(to: self.pendingResume)
                self.pendingResume = 0
            }
            self.prepareNeighbors()
        }
        engine.onEnded = { [weak self] in
            guard let self else { return }
            self.onEpisodeFinished()
        }
        engine.onFailed = { [weak self] message in
            guard let self else { return }
            self.loading = false
            self.errorText = message
        }
        engine.onBuffering = { [weak self] waiting in
            self?.buffering = waiting
        }
    }

    /// 播放已下载的分集：直接用本地 mp4，不取流不解密
    convenience init(local item: DownloadedEpisode, repo: ContentRepository, store: Store, playQueue: DispatchQueue) {
        self.init(series: Series(id: item.seriesId, title: item.seriesTitle, cover: item.cover),
                  repo: repo, store: store, playQueue: playQueue)
        localMode = true
        localEpisodes = DownloadManager.shared.items
            .filter { $0.seriesId == item.seriesId }
            .sorted { $0.ep < $1.ep }
        episodes = localEpisodes.map { $0.episodeId }
        index = localEpisodes.firstIndex(where: { $0.ep == item.ep }) ?? 0
    }

    // MARK: - 起步

    func start() {
        if localMode {
            loading = false
            playCurrent()
            return
        }
        loading = true
        loadingText = "正在获取剧集…"
        let seriesId = series.id
        let token = nextToken()
        playQueue.async { [weak self] in
            guard let self else { return }
            do {
                let detail = try self.repo.detail(id: seriesId)
                DispatchQueue.main.async {
                    guard token == self.loadToken else { return }
                    self.episodes = detail.episodes
                    let resumeEp = min(max(0, self.store.resumeEpisode(seriesId)), max(0, detail.episodes.count - 1))
                    self.index = resumeEp
                    self.pendingResume = self.store.resumeSeconds(seriesId)
                    self.playCurrent()
                    if ProcessInfo.processInfo.arguments.contains("-download-demo"),
                       !detail.episodes.isEmpty {
                        DownloadManager.shared.download(series: self.series,
                                                        ep: self.index,
                                                        episodeId: detail.episodes[self.index],
                                                        repo: self.repo,
                                                        quality: self.store.quality)
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    guard token == self.loadToken else { return }
                    self.loading = false
                    self.errorText = Self.message(error, fallback: "剧集加载失败")
                }
            }
        }
    }

    private func nextToken() -> Int {
        loadToken += 1
        return loadToken
    }

    // MARK: - 取流与起播

    func playCurrent(resume: Bool = true) {
        guard index >= 0, index < episodes.count else { return }
        if localMode {
            guard index < localEpisodes.count else { return }
            let local = localEpisodes[index]
            let start = resume ? store.episodeSeconds(series.id, index) : 0
            loading = false
            errorText = nil
            engine.loadLocal(url: DownloadManager.shared.localURL(local), startSec: start, speed: speed)
            return
        }
        let token = nextToken()
        let seriesId = series.id
        let episodeId = episodes[index]
        let episodeIndex = index
        loading = true
        loadingText = "正在获取播放地址…"
        errorText = nil
        currentTime = 0
        duration = 0

        // 剧内翻页用每集断点；从外部进来用全局断点
        let startSec: Double
        if resume {
            let perEpisode = store.episodeSeconds(seriesId, episodeIndex)
            startSec = pendingResume > 0 ? pendingResume : perEpisode
        } else {
            startSec = 0
        }

        playQueue.async { [weak self] in
            guard let self else { return }
            do {
                let info = try self.repo.stream(
                    seriesId: seriesId,
                    id: episodeId,
                    maxQuality: self.store.quality
                )
                DispatchQueue.main.async {
                    guard token == self.loadToken else { return }
                    self.quality = info.quality
                    self.engine.load(info: info, startSec: startSec, speed: self.speed)
                }
            } catch {
                DispatchQueue.main.async {
                    guard token == self.loadToken else { return }
                    self.loading = false
                    self.errorText = Self.message(error, fallback: "获取播放地址失败")
                }
            }
        }
    }

    // MARK: - 控制

    func togglePlay() {
        if engine.isPlaying {
            engine.pause()
            playing = false
        } else {
            engine.play(speed: speed)
            playing = true
        }
    }

    func seek(to seconds: Double) {
        engine.seek(to: seconds)
        currentTime = seconds
        saveProgress(force: true)
    }

    func setSpeed(_ value: Double) {
        speed = value
        store.speed = value
        engine.play(speed: value)
        playing = engine.isPlaying
    }

    /// 换清晰度：从当前进度重新取流
    func changeQuality(_ quality: Int) {
        guard quality != store.quality else { return }
        store.quality = quality
        pendingResume = max(0, engine.currentTime)
        playCurrent()
    }

    func next() {
        guard index + 1 < episodes.count else { return }
        index += 1
        playCurrent(resume: true)
    }

    func previous() {
        guard index > 0 else { return }
        index -= 1
        playCurrent(resume: true)
    }

    func jump(to target: Int) {
        guard target >= 0, target < episodes.count, target != index else { return }
        index = target
        playCurrent(resume: true)
    }

    // MARK: - 存盘 / 连播

    private func saveProgressPeriodically(_ seconds: Double) {
        let now = Date()
        if now.timeIntervalSince(lastSaveAt) >= 3, seconds > 0, duration > 0, seconds < duration - 1 {
            lastSaveAt = now
            saveProgress(force: false)
        }
    }

    func saveProgress(force: Bool) {
        guard !episodes.isEmpty, index < episodes.count else { return }
        let seconds = engine.currentTime
        guard seconds > 0 else { return }
        store.saveProgress(series: series, ep: index, sec: seconds)
    }

    private func onEpisodeFinished() {
        guard !episodes.isEmpty else { return }
        store.clearEpisodeSeconds(series.id, index)
        if store.autoNext, index + 1 < episodes.count {
            next()
        } else {
            playing = false
        }
    }

    func stop() {
        saveProgress(force: true)
        loadToken += 1
        neighborToken += 1
        prevEngine.stop()
        nextEngine.stop()
        engine.stop()
    }

    var hasNext: Bool { index + 1 < episodes.count }
    var hasPrevious: Bool { index > 0 }

    /// 预加载上下相邻两集（静音、只出首帧），竖滑时才有预览画面
    private func prepareNeighbors() {
        guard !localMode, !episodes.isEmpty else { return }
        neighborToken += 1
        let token = neighborToken
        let currentIndex = index
        let seriesId = series.id
        let quality = store.quality
        let list = episodes

        prevEngine.stop()
        nextEngine.stop()

        if currentIndex > 0 {
            let episode = list[currentIndex - 1]
            playQueue.async { [weak self] in
                guard let self else { return }
                guard let info = try? self.repo.stream(seriesId: seriesId, id: episode, maxQuality: quality) else { return }
                DispatchQueue.main.async {
                    guard token == self.neighborToken, self.index == currentIndex else { return }
                    self.prevEngine.load(info: info, startSec: 0, speed: 1)
                }
            }
        }
        if currentIndex + 1 < list.count {
            let episode = list[currentIndex + 1]
            playQueue.async { [weak self] in
                guard let self else { return }
                guard let info = try? self.repo.stream(seriesId: seriesId, id: episode, maxQuality: quality) else { return }
                DispatchQueue.main.async {
                    guard token == self.neighborToken, self.index == currentIndex else { return }
                    self.nextEngine.load(info: info, startSec: 0, speed: 1)
                }
            }
        }
    }

    static func message(_ error: Error, fallback: String) -> String {
        if let localized = (error as? LocalizedError)?.errorDescription, !localized.isEmpty {
            return localized
        }
        return fallback
    }
}
