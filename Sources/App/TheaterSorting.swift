// SPDX-License-Identifier: GPL-3.0-only
//
// 剧场排序：对照 TheaterPage.kt 的 load()（热度 / 集数 / 组合，客户端合并）。
//
import Foundation

struct TheaterSort: Equatable {
    var heat = false
    var episodes = false
    /// true = 集数多优先
    var epDesc = true

    var isDefault: Bool { !heat && !episodes }

    var label: String {
        switch (heat, episodes) {
        case (true, true): return epDesc ? "热度+集数多" : "热度+集数少"
        case (true, false): return "热度排序"
        case (false, true): return epDesc ? "集数多优先" : "集数少优先"
        case (false, false): return "推荐排序"
        }
    }
}

enum TheaterSorting {

    /// 从角标「全 78 集」里取集数
    static func episodeCount(_ series: Series) -> Int {
        guard let match = series.badge.range(of: "[0-9]+\\s*集", options: .regularExpression) else { return 0 }
        let digits = series.badge[match].filter { $0.isNumber }
        return Int(digits) ?? 0
    }

    /// 从「6448万热度」里取数值
    static func heatValue(_ text: String) -> Int64 {
        if let match = text.range(of: "[0-9.]+\\s*万", options: .regularExpression) {
            let number = text[match].filter { $0.isNumber || $0 == "." }
            return Int64((Double(number) ?? 0) * 10000)
        }
        if let match = text.range(of: "[0-9]+", options: .regularExpression) {
            return Int64(text[match]) ?? 0
        }
        return 0
    }

    /// 按勾选的维度组合拉数据
    static func build(repo: ContentRepository, type: ContentType, sort: TheaterSort, page: Int) throws -> [Series] {
        if sort.heat && sort.episodes {
            let hot = repo.rankingList(type: type, force: true).items
            var heatOf: [String: Int64] = [:]
            for series in hot {
                heatOf[series.id] = heatValue(series.badge)
            }
            var shelf: [String: Series] = [:]
            for series in fetchPages(repo: repo, pages: 1...5, type: type) {
                shelf[series.id] = series
            }
            let rows = hot.filter { series in
                guard let shelved = shelf[series.id] else { return false }
                return episodeCount(shelved) > 0
            }
            let maxHeat = max(1, rows.map { heatOf[$0.id] ?? 0 }.max() ?? 1)
            let maxEp = max(1, rows.map { episodeCount(shelf[$0.id]!) }.max() ?? 1)
            return rows.map { series -> (Series, Double) in
                let hs = Double(heatOf[series.id] ?? 0) / Double(maxHeat)
                let raw = Double(episodeCount(shelf[series.id]!)) / Double(maxEp)
                let es = sort.epDesc ? raw : 1.0 - raw
                return (series, hs * 0.5 + es * 0.5)
            }
            .sorted { $0.1 > $1.1 }
            .map { pair in
                var series = pair.0
                let ep = episodeCount(shelf[series.id]!)
                var badge = series.badge
                if badge.hasSuffix("热度") { badge.removeLast(2) }
                series.badge = badge + " · \(ep)集"
                return series
            }
        }

        if sort.heat {
            return repo.rankingList(type: type, force: true).items
        }

        if sort.episodes {
            var shelf: [String: Series] = [:]
            for series in fetchPages(repo: repo, pages: 1...3, type: type) {
                shelf[series.id] = series
            }
            let rows = shelf.values.filter { episodeCount($0) > 0 }
            return rows.sorted {
                sort.epDesc ? episodeCount($0) > episodeCount($1)
                            : episodeCount($0) < episodeCount($1)
            }
        }

        return try repo.home(page: page, type: type).items
    }

    /// 并发拉多页货架，再按页码顺序拼起来（串行拉要十几秒，用户等不起）
    private static func fetchPages(repo: ContentRepository, pages: ClosedRange<Int>, type: ContentType) -> [Series] {
        let queue = DispatchQueue(label: "com.jiemo.theater.pages", attributes: .concurrent)
        let group = DispatchGroup()
        let lock = NSLock()
        var collected: [Int: [Series]] = [:]

        for page in pages {
            group.enter()
            queue.async {
                defer { group.leave() }
                if let items = try? repo.home(page: page, type: type).items {
                    lock.lock()
                    collected[page] = items
                    lock.unlock()
                }
            }
        }
        _ = group.wait(timeout: .now() + 30)

        var rows: [Series] = []
        for page in pages {
            rows.append(contentsOf: collected[page] ?? [])
        }
        return rows
    }
}
