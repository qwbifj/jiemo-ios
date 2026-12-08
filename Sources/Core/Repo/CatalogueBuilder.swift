// SPDX-License-Identifier: GPL-3.0-only
//
// 逐行对照 core/CatalogueBuilder.kt。
//
// 走站方的分页目录，好让本地搜索索引收下它的全部剧集。
//
// 目录是站方唯一还在老老实实翻页的东西：每条命名路线 34 页 × 24 行，每条 800 部，
// 实测三条之间零重复、零重叠。`CatalogueIndex` 就是用这个建起来的，
// 因为搜索页自己永远只会渲染十行。
//
// 页面一到手就交给 `onPage`，而不是攒到最后一起返回，这样建库进行到第二分钟时
// 发出的搜索已经覆盖了大部分库。请求故意是串行的——并发只买到速度，
// 付出的是撞限流的风险，而这个还会答话的接口对调用频率已经很敏感了。
//
import Foundation

/// 一页到手，带着一次检查点需要的所有东西。
///
/// - fresh: 这一页新增的、走查还没见过的剧。
/// - total: 到目前为止收下的总数，包含上一趟留下的。
/// - cursor: 路线 -> 已经折进来的最后一页，好让下一趟续跑而不是重来。
/// - done: 走到最后一页、再也不需要请求的路线。
struct WalkStep {
    let fresh: [Series]
    let route: Route
    let total: Int
    let cursor: [Route: Int]
    let done: Set<Route>
}

/// 一趟走查看到了什么。
///
/// 游标是让这件事在慢机器上能干完的东西。J1900 跑完 102 个串行请求要几分钟，
/// 所以一趟被打断的走查——用户切走 App、盒子内存不够、某一页超时——
/// 必须能续，而不是从头再来。没有它索引永远完不成：每次启动都从第一页开始、
/// 都在同一个地方死掉，而一趟「短到会被打断」的走查，永远也走不到值得存下来的地方。
///
/// - routes: `shows` 里每一部剧来自哪条路线，平行列表。三条路线是各自排序的独立货架，
///   把它们交错会把每条自己的顺序毁掉——所以浏览是按档过滤，而不是齐步走。
/// - gaps: 熬过重试还是失败了的页。洞要记下来而不是藏起来，
///   因为一个悄悄藏起剧集的库，比一个承认漏了一页的库更糟。
struct CatalogueWalk {
    let shows: [Series]
    let routes: [Route]
    let cursor: [Route: Int]
    let done: Set<Route>
    let gaps: [String]

    /// 每条路线都走到了末尾，而且没有跳过任何一页。
    var complete: Bool { gaps.isEmpty && done.count == Route.allCases.count }
}

/// 走站方的分页目录，好让本地搜索索引收下它的全部剧集。
final class CatalogueBuilder {

    private let repository: ContentRepository
    /// 每页试几次，第一次也算在内。测试传 1，这样重试测试不花墙钟时间。
    private let attempts: Int
    private let retryPauseMillis: Int64

    init(repository: ContentRepository,
         attempts: Int = CatalogueBuilder.PAGE_ATTEMPTS,
         retryPauseMillis: Int64 = CatalogueBuilder.RETRY_PAUSE_MILLIS) {
        self.repository = repository
        self.attempts = attempts
        self.retryPauseMillis = retryPauseMillis
    }

    /// - resume: 每条路线已经折进来的最后一页；这一趟从下一页开始。
    /// - done: 已经走到末尾、不该再请求的路线。
    /// - isCancelled: 每个请求之前问一次，好让关掉的页面立刻停下走查。
    /// - onPage: 每页到手时收到它，带着检查点走查所需的状态。
    /// - Returns: 这一趟新增的剧集，以及下一趟该从哪里接上。
    func build(resume: [Route: Int] = [:],
               done: Set<Route> = [],
               isCancelled: () -> Bool = { false },
               onPage: (WalkStep) -> Void = { _ in }) -> CatalogueWalk {
        var seen: Set<String> = []
        var collected: [Series] = []
        var collectedRoutes: [Route] = []
        var cursor = resume
        var finished = done
        var gaps: [String] = []
        var failures = 0
        var streakStart = 0
        var lastReason = ""

        for route in Route.allCases {
            if isCancelled() || finished.contains(route) { continue }
            var page = (cursor[route] ?? 0) + 1
            while page <= CatalogueBuilder.MAX_PAGES {
                if isCancelled() { break }
                let result = fetch(route, page, isCancelled: isCancelled) { reason in
                    lastReason = reason
                    gaps.append("\(route.categorySlug) 第 \(page) 页：\(reason)")
                }
                guard let result else {
                    // 重试中途被取消：游标留在原处，好让下一趟重取这一页，
                    // 而不是为一页从没试过的东西记一个洞。
                    if isCancelled() { break }
                    failures += 1
                    if failures >= CatalogueBuilder.MAX_CONSECUTIVE_FAILURES {
                        // 三条近乎一样的「没有网络」是噪音，一行话就说清楚了。
                        if streakStart < gaps.count { gaps.removeSubrange(streakStart..<gaps.count) }
                        gaps.append("连续 \(failures) 页抓取失败（\(lastReason)），本次走查提前结束，将从断点继续")
                        return CatalogueWalk(shows: collected, routes: collectedRoutes,
                                             cursor: cursor, done: finished, gaps: gaps)
                    }
                    // 熬过重试还是失败的一页是个洞，不是放弃其余九十几个请求的理由。
                    // 跳过它、记住它，让走查走完。
                    cursor[route] = page
                    page += 1
                    continue
                }
                failures = 0
                streakStart = gaps.count
                cursor[route] = page
                page += 1
                let fresh = result.items.filter { seen.insert($0.id).inserted }
                collected += fresh
                for _ in fresh.indices { collectedRoutes.append(route) }
                // 没有行，或者站方说这是最后一页，都结束这条路线。
                // 停在 MAX_PAGES 上的算「没走完」，那是 hasMore 失控而不是走完了。
                let routeDone = result.items.isEmpty || !result.hasMore
                if routeDone { finished.insert(route) }
                onPage(WalkStep(fresh: fresh, route: route, total: collectedRoutes.count,
                                cursor: cursor, done: finished))
                if routeDone { break }
            }
            if isCancelled() { break }
        }
        return CatalogueWalk(shows: collected, routes: collectedRoutes,
                             cursor: cursor, done: finished, gaps: gaps)
    }

    /// 一页目录，重试过了才叫它一个洞。
    ///
    /// 慢机器上一次超时该只花掉一页，而不该花掉走查剩下的部分：老代码直接放弃整个目录，
    /// 在投影仪上那意味着索引永远停在上限之前——每次启动，停在同一个地方。
    ///
    /// - Returns: 那一页，或者每次尝试都失败时 nil。
    private func fetch(_ route: Route, _ page: Int,
                       isCancelled: () -> Bool,
                       onFailure: (String) -> Void) -> CatalogPage? {
        var failure: Error?
        let tries = max(attempts, 1)
        for attempt in 0..<tries {
            if attempt > 0 && (!pause() || isCancelled()) { return nil }
            do {
                return try repository.routePage(page: page, route: route)
            } catch {
                failure = error
            }
        }
        // Kotlin 取的是 `failure.message`，Swift 里用 localizedDescription（本地化过的同一句话）。
        let reason = String((failure?.localizedDescription ?? "未知原因").prefix(80))
        onFailure(reason)
        return nil
    }

    /// 等一会儿再试。
    ///
    /// Kotlin 那边被中断会返回 false；Swift 的 Thread.sleep 没有这个语义，所以恒为 true。
    private func pause() -> Bool {
        Thread.sleep(forTimeInterval: Double(retryPauseMillis) / 1000.0)
        return true
    }

    // MARK: - 常量

    /// 每条目录实测 34 页；上限是防 hasMore 失控的护栏。
    static let MAX_PAGES = 100
    /// 每页三次。够熬过一阵 WiFi 抖动，又不至于猛敲接口。
    static let PAGE_ATTEMPTS = 3
    static let RETRY_PAUSE_MILLIS: Int64 = 1_200
    /// 连续这么多页失败就放弃整趟走查。
    ///
    /// 没有它，一台没有网络的机器会白烧 102 页 × 3 次 × 45 秒的调用超时——
    /// 对着一台本来就对调用频率敏感的接口耗上几个小时，而且注定全失败。
    static let MAX_CONSECUTIVE_FAILURES = 3
}
