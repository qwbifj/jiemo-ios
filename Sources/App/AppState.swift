// SPDX-License-Identifier: GPL-3.0-only
//
// 全局状态：仓库、本地存储、三个 tab 的列表状态、当前播放会话。
//
import Foundation
import UIKit

enum Tab {
    case home
    case theater
    case mine
}

/// 全屏浮层：收藏/历史/预约列表、搜索
enum LibraryKind {
    case favorites
    case history
    case reservations

    var title: String {
        switch self {
        case .favorites: return "我的收藏"
        case .history: return "观看历史"
        case .reservations: return "我的预约"
        }
    }
}

enum AppOverlay: Equatable {
    case none
    case library(LibraryKind)
    case search
    case downloads
    case downloadedEpisodes(seriesId: String, title: String)
}

/// 一个可下拉刷新的列表状态
struct FeedState {
    var items: [Series] = []
    var page: Int = 0
    var hasMore: Bool = true
    var loading: Bool = false
    var error: String?
    var loaded = false
}

@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    let repo = ContentRepository()
    let store = Store.shared

    /// 列表/详情/搜索（4 线程，对照 Android worker）
    let workQueue = DispatchQueue(label: "com.jiemo.work", qos: .userInitiated, attributes: .concurrent)
    /// 只给当前集取流（2 线程，避免被预取饿死）
    let playQueue = DispatchQueue(label: "com.jiemo.play", qos: .userInitiated, attributes: .concurrent)

    @Published var tab: Tab = .home
    @Published var home = FeedState()
    @Published var theater = FeedState()
    @Published var homeType: ContentType = .short
    @Published var theaterType: ContentType = .short
    @Published var theaterSort = TheaterSort()
    @Published var overlay: AppOverlay = .none
    /// 面板打开时把底部导航压下去（安卓的 sheetHost 在 navBar 之上）
    @Published var navHidden = false
    /// 截图调试用：进入剧场后自动弹出排序面板
    @Published var autoShowSort = false
    @Published var playerSession: PlayerSession?

    private init() {
        // 截图调试开关
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-open-search") { overlay = .search }
        if arguments.contains("-open-favorites") { overlay = .library(.favorites) }
        if arguments.contains("-open-history") { overlay = .library(.history) }
        if arguments.contains("-open-downloads") { overlay = .downloads }
        if arguments.contains("-open-theater") { tab = .theater }
        if arguments.contains("-sort-heat") { theaterSort = TheaterSort(heat: true) }
        if arguments.contains("-sort-both") { theaterSort = TheaterSort(heat: true, episodes: true) }
        if arguments.contains("-open-sort") { autoShowSort = true }
        if arguments.contains("-downloads-after") {
            // 截图脚本用：先播 + 下载，过一会儿自动切到下载管理页
            DispatchQueue.main.asyncAfter(deadline: .now() + 24) { [weak self] in
                guard let self else { return }
                self.closePlayer()
                self.overlay = .downloads
            }
        }
    }

    /// 调试开关：`-autoplay` 启动后自动打开首页第一部剧（模拟器截图用）
    private var autoPlayPending = ProcessInfo.processInfo.arguments.contains("-autoplay")
    private var reserveDemoPending = ProcessInfo.processInfo.arguments.contains("-reserve-demo")

    var versionText: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    // MARK: - 首页

    func loadHome(refresh: Bool = false) {
        guard !home.loading else { return }
        if !refresh && home.loaded { return }
        let nextPage = refresh ? 1 : home.page + 1
        home.loading = true
        if refresh { home.error = nil }

        let type = homeType
        workQueue.async { [weak self] in
            guard let self else { return }
            do {
                let page = try self.repo.home(page: nextPage, type: type)
                DispatchQueue.main.async {
                    var items = refresh ? page.items : self.home.items + page.items
                    // 去重（分页之间可能重叠）
                    var seen = Set<String>()
                    items = items.filter { seen.insert($0.id).inserted }
                    self.home.items = items
                    self.home.page = nextPage
                    self.home.hasMore = page.hasMore
                    self.home.loading = false
                    self.home.loaded = true
                    self.home.error = nil
                    if self.autoPlayPending, let first = items.first {
                        self.autoPlayPending = false
                        self.openSeries(first)
                    }
                    if ProcessInfo.processInfo.arguments.contains("-fav-demo"), let first = items.first,
                       !Store.shared.isFavorite(first.id) {
                        Store.shared.setFavorite(first.id, true, title: first.title, cover: first.cover)
                        if ProcessInfo.processInfo.arguments.contains("-show-favorites") {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                                self.overlay = .library(.favorites)
                            }
                        }
                    }
                    if self.reserveDemoPending, let first = items.first {
                        self.reserveDemoPending = false
                        self.toggleReservation(first)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                            self.overlay = .library(.reservations)
                        }
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    self.home.loading = false
                    self.home.loaded = true
                    self.home.error = (error as? LocalizedError)?.errorDescription ?? "\(error)"
                }
            }
        }
    }

    func loadMoreHomeIfNeeded(currentItem: Series) {
        guard let index = home.items.firstIndex(where: { $0.id == currentItem.id }) else { return }
        if index >= home.items.count - 6, home.hasMore, !home.loading {
            loadHome()
        }
    }

    func switchHomeType(_ type: ContentType) {
        guard type != homeType else { return }
        homeType = type
        home = FeedState()
        loadHome(refresh: true)
    }

    func switchTheaterType(_ type: ContentType) {
        guard type != theaterType else { return }
        theaterType = type
        theater = FeedState()
        loadTheater(refresh: true)
    }

    func loadMoreTheaterIfNeeded(currentItem: Series) {
        guard let index = theater.items.firstIndex(where: { $0.id == currentItem.id }) else { return }
        if index >= theater.items.count - 6, theater.hasMore, !theater.loading {
            loadTheater()
        }
    }

    // MARK: - 剧场（v1 先按站方顺序，排序面板后续补）

    func loadTheater(refresh: Bool = false) {
        guard !theater.loading else { return }
        if !refresh && theater.loaded && theaterSort.isDefault { return }
        let nextPage = refresh ? 1 : theater.page + 1
        theater.loading = true
        let type = theaterType
        let sort = theaterSort
        workQueue.async { [weak self] in
            guard let self else { return }
            do {
                let items: [Series]
                let hasMore: Bool
                if sort.isDefault {
                    let page = try self.repo.routePage(page: nextPage,
                                                      route: type == .comic ? .comicDrama : .realDrama)
                    items = page.items
                    hasMore = page.hasMore
                } else {
                    items = try TheaterSorting.build(repo: self.repo, type: type, sort: sort, page: 1)
                    hasMore = false
                }
                DispatchQueue.main.async {
                    var rows = refresh ? items : self.theater.items + items
                    var seen = Set<String>()
                    rows = rows.filter { seen.insert($0.id).inserted }
                    self.theater.items = rows
                    self.theater.page = nextPage
                    self.theater.hasMore = hasMore
                    self.theater.loading = false
                    self.theater.loaded = true
                    self.theater.error = nil
                }
            } catch {
                DispatchQueue.main.async {
                    self.theater.loading = false
                    self.theater.loaded = true
                    self.theater.error = (error as? LocalizedError)?.errorDescription ?? "\(error)"
                }
            }
        }
    }

    func switchTheaterSort(_ sort: TheaterSort) {
        guard sort != theaterSort else { return }
        theaterSort = sort
        theater = FeedState()
        loadTheater(refresh: true)
    }

    // MARK: - 预约下一季

    @Published var hint: String?

    private var hintItem: DispatchWorkItem?

    func showHint(_ text: String) {
        hint = text
        hintItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.hint = nil
        }
        hintItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: item)
    }

    func isReserved(_ series: Series) -> Bool { store.isReserved(series.id) }

    func toggleReservation(_ series: Series) {
        if store.isReserved(series.id) {
            store.unreserve(series.id)
            showHint("已取消预约")
        } else {
            let season = seasonNumber(series.title) ?? 1
            store.reserve(series.id, title: series.title, cover: series.cover, season: season)
            showHint("已预约，新季上线会在应用内提醒")
        }
    }

    /// 预约更新检查：6 小时一次，查不到就跳过（启动路径上绝不能抛）
    func checkReservedUpdates() {
        let ids = store.reservedIds
        guard !ids.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        guard now - store.reserveCheckedAt >= 6 * 3600 else { return }
        store.reserveCheckedAt = now

        let repo = self.repo
        let store = self.store
        workQueue.async { [weak self] in
            var updates: [String] = []
            for id in ids {
                let series = Series(id: id, title: store.reservedName(id), cover: store.reservedCover(id))
                guard let seasons = try? repo.seasons(series: series), !seasons.isEmpty else { continue }
                let top = seasons.map { $0.season }.max() ?? 0
                guard top > store.reservedSeason(id) else { continue }
                store.reserve(id, title: series.title, cover: series.cover, season: top)
                updates.append(series.title)
            }
            guard !updates.isEmpty else { return }
            DispatchQueue.main.async {
                self?.showHint("预约更新：\(updates.joined(separator: "、")) 已上线新季")
            }
        }
    }

    // MARK: - 缓存

    func clearCache() {
        URLCache.shared.removeAllCachedResponses()
        CoverCache.shared.clear()
        let tmp = FileManager.default.temporaryDirectory
        if let items = try? FileManager.default.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) {
            for url in items { try? FileManager.default.removeItem(at: url) }
        }
        showHint("缓存已清理")
    }
    // MARK: - 播放

    func openSeries(_ series: Series) {
        guard playerSession == nil else { return }
        let session = PlayerSession(series: series, repo: repo, store: store, playQueue: playQueue)
        playerSession = session
        session.start()
    }

    /// 播放已下载的分集（本地文件，不走网络与解密）
    func playLocal(_ item: DownloadedEpisode) {
        guard playerSession == nil else { return }
        let session = PlayerSession(local: item, repo: repo, store: store, playQueue: playQueue)
        playerSession = session
        session.start()
    }

    func closePlayer() {
        playerSession?.stop()
        playerSession = nil
    }
}
