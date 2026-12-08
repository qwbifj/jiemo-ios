// SPDX-License-Identifier: GPL-3.0-only
//
// 逐行对照 core/HotRank.kt。
//
// 站方的热播榜。
//
// 站方一条路线一个榜——`/rank/hot-real-drama`、`/rank/hot-comic-drama`、`/rank/hot-ai-drama`——
// 外加一个总榜 `/rank/hot-drama`，就是同一份热榜把三条路线交错排开。2026-10-19 实测：
// 《谁让这个文盲修仙的第五季》在漫剧榜和总榜上都写着「7613万热度」，而总榜的前几行
// 正是漫剧榜前两名、AI 榜前两名、真人剧榜，按热度降序。
//
// 所以一部剧的热度属于这部剧，不属于印着它的那块榜。这才让「一个货架一块榜」成为可能——
// 漫剧在站方是两条路线（comic-drama 与 ai-drama），没有哪块榜同时装下两条，
// 但它们的热度可比，于是两块榜可以并成用户期待的那一份列表：最热的漫剧排在最前。
//
// 两种榜的数据位置也不一样。AI 榜和总榜把数据放在延迟 JSON 里；真人剧榜和漫剧榜没有，
// 它们的行得从渲染好的卡片里读出来。两条路都试，按这个顺序。
//
// 只读站方序列化出来的数据，绝不执行它的脚本。
//
// 移植说明：Kotlin 用 Jsoup 的 CSS 选择器，iOS 没有 Jsoup，这里的 `html*` 函数是
// 一组**容错的、手写的**扫描器，只覆盖本文件真正用到的那几个选择器
//（`script[data-fn-name][data-fn-args]`、`article[aria-labelledby^=rank-title-]`、
// `img[src]`、`p[class*=…]`、`nav[aria-label=榜单分页]`、`a[href]`、`[aria-current=page]`）。
// 它比 Jsoup 弱，但它是照着同一份 HTML 形状写的，并且解析失败时与 Kotlin 一样退到渲染卡片那条路。
//
import Foundation

enum HotRank {

    // MARK: - 数据

    /// 一块榜，站方给的样子。
    final class Board {
        let route: Route
        let items: [Series]
        let positions: [String: RankPosition]
        let totalPages: Int
        let updatedText: String

        init(route: Route, items: [Series], positions: [String: RankPosition],
             totalPages: Int, updatedText: String) {
            self.route = route
            self.items = items
            self.positions = positions
            self.totalPages = totalPages
            self.updatedText = updatedText
        }
    }

    /// 一个货架的热榜：它收着的每一部剧，一个顺序，以及每一部的位置。
    final class HotList {
        let items: [Series]
        let positions: [String: RankPosition]
        let updatedText: String
        let fetchedAt: Int64
        /// 这份列表是为哪一档抓的。
        ///
        /// 两个货架是两块不同的榜，用户在这两者之间选，所以一份列表只对它是从哪来的那一档有效。
        /// 这个字段让这句话可被检查：一份说不出自己属于哪一档的列表根本不该展示，
        /// 因为漫剧榜的第一行出现在真人剧的标题下，不是一份过期的列表，是别人的列表。
        let type: ContentType

        init(items: [Series], positions: [String: RankPosition], updatedText: String,
             fetchedAt: Int64, type: ContentType) {
            self.items = items
            self.positions = positions
            self.updatedText = updatedText
            self.fetchedAt = fetchedAt
            self.type = type
        }

        /// 这份列表旧到值得重抓时为真。
        func isStale(_ now: Int64) -> Bool { now - fetchedAt > HotRank.FRESH_MS }
    }

    /// 一份空榜：抓不到时的兜底（接口不抛错，见 `ContentRepository.rankingList` 的说明）。
    static func empty(_ type: ContentType, now: Int64 = 0) -> HotList {
        HotList(items: [], positions: [:], updatedText: "", fetchedAt: now, type: type)
    }

    // MARK: - 常量

    /// App 一页的卡片数，调用方不说的时候用它。
    ///
    /// App 的网格六列宽，页大小不是六的倍数就会以一行不满收尾——那是 App 其余部分
    /// 最小心避免的一件事。十八是三整行，也是浏览列表用的页大小。
    /// App 会传自己的大小进来，因为行宽是 App 自己的事，两边不能各自漂移。
    static let DEFAULT_PAGE_SIZE = 18

    /// 抓来的榜在重抓之前服务多久。
    ///
    /// 站方的榜一天才更新一次——页面上写着「10月20日已更新」——抓得更勤只是拿同样的列表
    /// 去烧站方的限流。一天也正是用户期待的量：一份每几小时就在脚下变一次的热榜不是热榜。
    static let FRESH_MS: Int64 = 24 * 60 * 60 * 1000

    /// 站方把这条路线挂在哪个 router 键下面。
    static func routeKey(_ route: Route) -> String { "rank_\(route.rankPath)/page" }

    // MARK: - 解析

    /// 解析一页榜。
    static func parse(_ html: String, _ page: Int, _ route: Route) throws -> Board {
        do {
            // 页头那句「10月20日已更新」。取不到就当空串，不影响后面的解析。
            let updatedText: String = {
                guard let router = try? ContentRepository.extractRouter(html) else { return "" }
                guard let loader = router.obj("loaderData") else { return "" }
                guard let block = loader.obj(routeKey(route)) else { return "" }
                return block.str("updatedText")
            }()

            // 延迟 JSON 那条路：script[data-fn-name][data-fn-args]。
            for tag in htmlTags(html) where tag.name == "script" {
                let name = tag.attributes["data-fn-name"] ?? ""
                if name != "r" && name != "mergeLoaderData" { continue }
                guard let argsText = tag.attributes["data-fn-args"] else { continue }
                guard let args = parseJSON(argsText) as? JSONArr else {
                    throw RepoError.message("\(route.label)榜格式已变化")
                }
                if jsonArrayString(args, 0) != routeKey(route) { continue }
                var raw: Any?
                if name == "r" && jsonArrayString(args, 1) == "content" {
                    raw = args.count > 2 ? args[2] : nil
                } else if name == "mergeLoaderData" {
                    if args.count > 1, let list = args[1] as? JSONArr {
                        let match = list.compactMap { $0 as? JSONObj }.first {
                            $0.str("key") == "content" && $0.str("routerDataFnName") == "p"
                        }
                        if let refs = match?.arr("routerDataFnArgs") { raw = refs.first }
                    }
                } else {
                    raw = nil
                }
                let payload: JSONObj?
                if let object = raw as? JSONObj {
                    payload = object
                } else if let text = raw as? String {
                    payload = parseJSONObject(text)
                } else {
                    payload = nil
                }
                guard let payload else { continue }
                if !payload.bool("isSuccess") { throw RepoError.message("\(route.label)榜暂不可用") }
                guard let rows = payload.arr("rankList") else {
                    throw RepoError.message("\(route.label)榜格式已变化")
                }
                guard let pagination = payload.obj("pagination") else {
                    throw RepoError.message("\(route.label)榜分页信息缺失")
                }
                let totalPages = pagination.int("totalPages", 0)
                if totalPages < 1 || pagination.int("pageNum", page) != page {
                    throw RepoError.message("\(route.label)榜分页信息异常")
                }
                var positions: [String: RankPosition] = [:]
                var items: [Series] = []
                for row in rows.objects() {
                    let count = row.int("episodeCount", row.arr("episodeVids")?.count ?? 0)
                    let tags = row.arr("tags") ?? []
                    var id = row.str("seriesId")
                    if id.isEmpty { id = row.str("id") }
                    if positions[id] == nil {
                        let rawRank = row.int("rank")
                        var rank: Int?
                        if rawRank > 0 { rank = rawRank }
                        positions[id] = RankPosition(rank: rank, heat: row.str("heatText"))
                    }
                    var tagText: [String] = []
                    for index in 0..<min(tags.count, 5) { tagText.append(jsonArrayString(tags, index)) }
                    let badge = count > 0 ? "全 \(count) 集" : row.str("heatText")
                    items.append(Series(id: id, title: row.str("title"),
                                        cover: cleanUrl(row.str("cover")),
                                        description: row.str("description"),
                                        badge: badge,
                                        tags: tagText.joined(separator: " · ")))
                }
                let validItems = dedupe(items.filter { isNumericId($0.id) && !profileIsBlank($0.title) })
                let keptIds = Set(validItems.map { $0.id })
                return Board(route: route, items: validItems,
                             positions: positions.filter { keptIds.contains($0.key) },
                             totalPages: min(totalPages, 100), updatedText: updatedText)
            }
            if let cards = parseRankCards(html, route, page) { return cards }
            return try renderedBoard(html, page, route)
        } catch let error as RepoError {
            // Kotlin 那边 IOException 原样上抛，其它异常包成「格式已变化」。
            throw error
        } catch {
            throw RepoError.message("\(route.label)榜格式已变化")
        }
    }

    /// 渲染卡片那条路：有些回答里已经有卡片，而延迟 JSON 还没解出来。
    private static func renderedBoard(_ html: String, _ page: Int, _ route: Route) throws -> Board {
        guard let router = try? ContentRepository.extractRouter(html),
              let loader = router.obj("loaderData"),
              let routeData = loader.obj(routeKey(route)) else {
            throw RepoError.message("页面没有\(route.label)榜数据")
        }
        if routeData.str("rankKey") != route.rankKey || routeData.int("pageNum") != page {
            throw RepoError.message("\(route.label)榜分页信息异常")
        }
        var positions: [String: RankPosition] = [:]
        var items: [Series] = []

        for article in htmlTags(html) where article.name == "article" {
            guard let labelled = article.attributes["aria-labelledby"], labelled.hasPrefix("rank-title-") else { continue }
            let inner = htmlInner(html, article)
            let id = String(labelled.dropFirst("rank-title-".count))
            let children = htmlTags(inner)

            // 标题：id 与 aria-labelledby 同名的那个元素
            var title = ""
            for child in children where child.attributes["id"] == labelled {
                title = htmlText(htmlInner(inner, child))
                break
            }
            if !isNumericId(id) || profileIsBlank(title) { continue }

            if positions[id] == nil {
                var rank: Int?
                for child in children where (child.attributes["class"] ?? "").contains("badge-number-") {
                    let text = htmlText(htmlInner(inner, child))
                    if let number = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)), number > 0 {
                        rank = number
                    }
                    break
                }
                var heat = ""
                for child in children where child.name == "p" && (child.attributes["class"] ?? "").contains("metrics-") {
                    heat = htmlText(htmlInner(inner, child))
                    break
                }
                positions[id] = RankPosition(rank: rank, heat: heat)
            }

            var cover = ""
            for child in children where child.name == "img" && child.attributes["src"] != nil {
                cover = child.attributes["src"] ?? ""
                break
            }
            var description = ""
            for child in children where child.name == "p" && (child.attributes["class"] ?? "").contains("description-") {
                description = htmlText(htmlInner(inner, child))
                break
            }
            var metrics = ""
            for child in children where child.name == "p" && (child.attributes["class"] ?? "").contains("metrics-") {
                metrics = htmlText(htmlInner(inner, child))
                break
            }
            var categories: [String] = []
            for child in children where child.name == "p" && (child.attributes["class"] ?? "").contains("categories-") {
                let categoriesInner = htmlInner(inner, child)
                let spans = htmlTags(categoriesInner).filter { $0.name == "span" }
                for span in spans.prefix(5) { categories.append(htmlText(htmlInner(categoriesInner, span))) }
                break
            }

            items.append(Series(id: id, title: title, cover: cover,
                                description: description, badge: metrics,
                                tags: categories.joined(separator: " · ")))
        }

        let validItems = dedupe(items)
        if validItems.isEmpty { throw RepoError.message("页面没有\(route.label)榜数据") }

        // 分页：nav[aria-label=榜单分页]
        var paging: TagHit?
        for tag in htmlTags(html) where tag.name == "nav" && tag.attributes["aria-label"] == "榜单分页" {
            paging = tag
            break
        }
        guard let paging else { throw RepoError.message("\(route.label)榜分页信息缺失") }
        let pagingInner = htmlInner(html, paging)
        let pagingTags = htmlTags(pagingInner)
        var currentPage: Int?
        for child in pagingTags where child.attributes["aria-current"] == "page" {
            currentPage = Int(htmlText(htmlInner(pagingInner, child)).trimmingCharacters(in: .whitespacesAndNewlines))
            break
        }
        if currentPage != page { throw RepoError.message("\(route.label)榜分页信息异常") }

        var lastPage = page
        for child in pagingTags where child.name == "a" {
            guard let href = child.attributes["href"] else { continue }
            // Kotlin: substringAfter("?page=", "").substringBefore('&').toIntOrNull()
            var tail = ""
            if let mark = href.range(of: "?page=") {
                tail = String(href[mark.upperBound...])
            }
            if let amp = tail.firstIndex(of: "&") { tail = String(tail[..<amp]) }
            if let number = Int(tail), number > lastPage { lastPage = number }
        }
        return Board(route: route, items: validItems, positions: positions,
                     totalPages: min(lastPage, 100), updatedText: routeData.str("updatedText"))
    }

    // MARK: - 合并

    /// 把一个货架的几块榜并成一份热榜。
    ///
    /// 站方自己的排名是按路线的——漫剧榜在漫剧里从 1 数起，AI 榜在 AI 里从 1 数起——
    /// 所以一页上摆两块榜就会有两个「第 1 名」。并起来之后重新编号，
    /// 并且像站方自己的榜那样跨页接着数（实测：一块榜的第 2 页从 21 开始，不是从 1）。
    ///
    /// 顺序是热度降序，因为热度跨榜可比。读不出来的热度排在最后而不是猜一个：
    /// 一行错位是小事，而在用户读排名的那个位置替他编一个数字，是撒谎。
    static func combine(_ boards: [Board], _ type: ContentType) -> HotList {
        var rows: [(position: RankPosition?, series: Series)] = []
        for board in boards {
            for series in board.items {
                rows.append((position: board.positions[series.id], series: series))
            }
        }
        // 同一部剧可能出现在两块榜上——站方的总榜装着每条路线最热的剧，而路线自己的榜
        // 也可能重复一部。更热的那份按热度顺序在前，所以 id 只留一次。
        var seen: Set<String> = []
        let unique = rows.filter { seen.insert($0.series.id).inserted }
        // 稳定降序：热度相同按原顺序（Swift 的 sort 不稳定，所以把下标带上）。
        let ordered = unique.enumerated().sorted { lhs, rhs in
            let left = heatValue(lhs.element.position?.heat) ?? Int64.min
            let right = heatValue(rhs.element.position?.heat) ?? Int64.min
            if left != right { return left > right }
            return lhs.offset < rhs.offset
        }.map { $0.element }

        var positions: [String: RankPosition] = [:]
        for (index, row) in ordered.enumerated() {
            positions[row.series.id] = RankPosition(rank: index + 1, heat: row.position?.heat ?? "")
        }
        var updated = ""
        for board in boards where !profileIsBlank(board.updatedText) {
            updated = board.updatedText
            break
        }
        return HotList(items: ordered.map { $0.series }, positions: positions, updatedText: updated,
                       fetchedAt: nowMillis(), type: type)
    }

    /// 列表的一页。
    ///
    /// App 的网格六列宽，页大小不是六的倍数就会以一行不满收尾——那是 App 其余部分
    /// 最小心避免的一件事。App 会传自己的大小进来，因为行宽是 App 自己的事，
    /// 两边不能各自漂移。
    static func page(_ list: HotList, _ page: Int, _ pageSize: Int) -> CatalogPage {
        precondition(page >= 1 && pageSize > 0, "页号与页大小必须有效")
        let start = min(list.items.count, (page - 1) * pageSize)
        let end = min(list.items.count, start + pageSize)
        let items = start < end ? Array(list.items[start..<end]) : []
        let totalPages = max(1, (list.items.count + pageSize - 1) / pageSize)
        return CatalogPage(items: items,
                           hasMore: !items.isEmpty && page < totalPages,
                           ranking: HotRanking(positions: list.positions,
                                               totalPages: totalPages,
                                               updatedText: list.updatedText))
    }

    // MARK: - 落盘

    /// 把列表写下来，好让下一次启动在网络答话之前就有东西可看。
    ///
    /// 每部剧的简介不写，跟目录索引一样：详情页在打开时才取它，
    /// 留两百份只会让文件大上一倍，换来一段在这里没人读的文字。
    static func encode(_ list: HotList) -> String {
        let items: [JSONObj] = list.items.map { series in
            let position = list.positions[series.id]
            var row: JSONObj = [
                "i": series.id,
                "t": series.title,
                "c": series.cover,
                "b": series.badge,
                "g": series.tags,
            ]
            let rankValue: Any = (position?.rank).map { $0 as Any } ?? NSNull()
            row["r"] = rankValue
            row["h"] = position?.heat ?? ""
            return row
        }
        let root: JSONObj = [
            "fetchedAt": list.fetchedAt,
            "updatedText": list.updatedText,
            // 货架跟列表一起走。没有它，一份写下来的列表就没法交给某一档而不靠猜，
            // 而在这里猜，正是让一个货架显示另一个货架榜单的方式。
            "shelf": list.type.storedValue,
            "items": items,
        ]
        return jsonEncode(root)
    }

    /// 读回 `encode` 写的东西；任何读不了的都返回 nil——一份坏列表不值得为它失败。
    static func decode(_ value: String) -> HotList? {
        guard let root = parseJSONObject(value) else { return nil }
        // 存下来的旧版本没有「属于哪一档」这一栏。那份榜单属于哪一档已经无从判断，
        // 宁可当作没有——猜一个（比方说一律当漫剧）会让真人剧那一档画出漫剧的榜，
        // 而且一猜就错一整天。
        guard root.has("shelf") else { return nil }
        guard let type = ContentType(rawValue: root.str("shelf")) else { return nil }
        guard let rows = root.arr("items") else { return nil }
        var items: [Series] = []
        var positions: [String: RankPosition] = [:]
        for row in rows {
            guard let object = row as? JSONObj else { continue }
            guard let id = jsonRequiredString(object, "i"), let title = jsonRequiredString(object, "t") else { continue }
            items.append(Series(id: id, title: title, cover: object.str("c"),
                                description: "", badge: object.str("b"), tags: object.str("g")))
            positions[id] = RankPosition(rank: object.isNull("r") ? nil : object.int("r"),
                                         heat: object.str("h"))
        }
        if items.isEmpty { return nil }
        guard let fetchedAt = jsonRequiredInt64(root, "fetchedAt") else { return nil }
        return HotList(items: items, positions: positions, updatedText: root.str("updatedText"),
                       fetchedAt: fetchedAt, type: type)
    }

    /// "8370万热度" -> 837000000。
    ///
    /// 站方这个数字偶尔会被中间一个控制字符搞坏——真人剧榜实测过「5997\u0000万热度」——
    /// 所以先把文本剥到只剩数字和单位再读。压根没有热度就返回 nil，
    /// 由调用方决定拿一行排不进去的怎么办。
    static func heatValue(_ heat: String?) -> Int64? {
        guard let heat else { return nil }
        let text = String(heat.filter { $0.isNumber || $0 == "." || $0 == "万" || $0 == "亿" })
        guard let expression = try? NSRegularExpression(pattern: "([0-9]+(?:\\.[0-9]+)?)([万亿]?)"),
              let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let numberRange = Range(match.range(at: 1), in: text),
              let number = Double(String(text[numberRange])) else { return nil }
        var scale = 1.0
        if let scaleRange = Range(match.range(at: 2), in: text) {
            switch String(text[scaleRange]) {
            case "万": scale = 10_000
            case "亿": scale = 100_000_000
            default: scale = 1
            }
        }
        let value = number * scale
        if !value.isFinite || value >= 9.2e18 || value <= -9.2e18 { return nil }
        return Int64(value)
    }

    /// 热榜，一档一份。
    ///
    /// 两个货架是不同的榜，用户在这两者之间选，所以一份列表恰好只属于其中一个。
    /// 把它们按列表自己带的货架存起来，就交不出「把另一档的榜给了这一档」这种错：
    /// 没有一份列表是不带它的货架让人去查的。
    ///
    /// 这不是理论上的担心。列表以前是不带货架的一个裸列表，页面于是有什么画什么——
    /// 从漫剧切到真人剧，就把漫剧的榜摆在真人剧的标题下面，而真人剧自己的榜永远没被抓过，
    /// 因为缓存里那份能回答它，而且比一天还新。
    final class Cache {
        private let lock = NSLock()
        private var lists: [ContentType: HotList] = [:]

        /// `type` 那一档的列表，不管多旧。
        func get(_ type: ContentType) -> HotList? {
            lock.lock()
            defer { lock.unlock() }
            return lists[type]
        }

        /// `type` 那一档的列表，只要它还够新。
        func fresh(_ type: ContentType, now: Int64) -> HotList? {
            guard let list = get(type) else { return nil }
            return list.isStale(now) ? nil : list
        }

        /// 把列表存在它被抓好时所属的那一档下面。
        func put(_ list: HotList) {
            lock.lock()
            defer { lock.unlock() }
            lists[list.type] = list
        }

        /// 一档的列表写在哪里。
        static func key(_ type: ContentType) -> String { "ranking-\(type.storedValue)" }
    }
}

// MARK: - 极简 HTML 扫描（Jsoup 选择器的替代）

/// 一个开标签：名字、属性、以及 `>` 之后的那个位置。
struct TagHit {
    let name: String
    let attributes: [String: String]
    let openEnd: String.Index
}

/// 扫出文档里所有开标签。
///
/// 只做本文件需要的事：跳过注释/CDATA/结束标签，读属性时跳过引号里的 `>`。
private func htmlTags(_ html: String) -> [TagHit] {
    var hits: [TagHit] = []
    var i = html.startIndex
    while i < html.endIndex {
        guard html[i] == "<" else {
            i = html.index(after: i)
            continue
        }
        let rest = html[i...]
        if rest.hasPrefix("<!--") {
            if let end = html.range(of: "-->", range: i..<html.endIndex) {
                i = end.upperBound
                continue
            }
            break
        }
        if rest.hasPrefix("</") || rest.hasPrefix("<!") {
            if let end = rest.firstIndex(of: ">") {
                i = html.index(after: end)
                continue
            }
            break
        }
        var j = html.index(after: i)
        var name = ""
        while j < html.endIndex, isTagNameCharacter(html[j]) {
            name.append(html[j])
            j = html.index(after: j)
        }
        if name.isEmpty {
            i = html.index(after: i)
            continue
        }
        var k = j
        var quote: Character?
        var openEnd: String.Index?
        while k < html.endIndex {
            let ch = html[k]
            if let active = quote {
                if ch == active { quote = nil }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch == ">" {
                openEnd = k
                break
            }
            k = html.index(after: k)
        }
        guard let openEnd else { break }
        let attributeText = String(html[j..<openEnd])
        hits.append(TagHit(name: name.lowercased(),
                           attributes: htmlAttributes(attributeText),
                           openEnd: openEnd))
        i = html.index(after: openEnd)
    }
    return hits
}

private func isTagNameCharacter(_ ch: Character) -> Bool {
    ch.isLetter || ch.isNumber || ch == "-" || ch == "_" || ch == ":"
}

/// 解析一段属性文本（`>` 之前、标签名之后的部分）。
private func htmlAttributes(_ source: String) -> [String: String] {
    var result: [String: String] = [:]
    let chars = Array(source)
    var i = 0
    while i < chars.count {
        while i < chars.count, chars[i].isWhitespace { i += 1 }
        if i >= chars.count { break }
        if chars[i] == "/" || chars[i] == ">" {
            i += 1
            continue
        }
        var name = ""
        while i < chars.count, !chars[i].isWhitespace, chars[i] != "=", chars[i] != ">", chars[i] != "/" {
            name.append(chars[i])
            i += 1
        }
        while i < chars.count, chars[i].isWhitespace { i += 1 }
        if i < chars.count, chars[i] == "=" {
            i += 1
            while i < chars.count, chars[i].isWhitespace { i += 1 }
            var value = ""
            if i < chars.count, chars[i] == "\"" || chars[i] == "'" {
                let quote = chars[i]
                i += 1
                while i < chars.count, chars[i] != quote {
                    value.append(chars[i])
                    i += 1
                }
                if i < chars.count { i += 1 }
            } else {
                while i < chars.count, !chars[i].isWhitespace, chars[i] != ">" {
                    value.append(chars[i])
                    i += 1
                }
            }
            if !name.isEmpty { result[name.lowercased()] = htmlDecodeEntities(value) }
        } else if !name.isEmpty {
            result[name.lowercased()] = ""
        }
    }
    return result
}

/// 一个开标签之后、对应结束标签之前的那段 HTML。
///
/// 只找**第一个**同名结束标签，够用于本文件的标签（标题、`p`、`span`、`nav`、`article`）。
private func htmlInner(_ html: String, _ hit: TagHit) -> String {
    let start = html.index(after: hit.openEnd)
    guard let close = html.range(of: "</" + hit.name, options: [.caseInsensitive], range: start..<html.endIndex) else {
        return String(html[start..<html.endIndex])
    }
    return String(html[start..<close.lowerBound])
}

/// Jsoup 的 `Element.text()`：去标签、解实体、压空白。
private func htmlText(_ fragment: String) -> String {
    var text = ""
    var i = fragment.startIndex
    while i < fragment.endIndex {
        if fragment[i] == "<" {
            if let end = fragment[i...].firstIndex(of: ">") {
                i = fragment.index(after: end)
                continue
            }
            text.append(fragment[i])
            i = fragment.index(after: i)
            continue
        }
        text.append(fragment[i])
        i = fragment.index(after: i)
    }
    return collapseWhitespace(htmlDecodeEntities(text))
}

private func collapseWhitespace(_ value: String) -> String {
    value.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
}

/// 解 HTML 实体（属性值和文本都要）。
///
/// 命名实体一次一个地换，`&amp;` 放最后，免得 `&amp;quot;` 被先解成引号。
/// 站方这两个字段里真正出现的只有 `&quot;`。
private func htmlDecodeEntities(_ value: String) -> String {
    guard value.contains("&") else { return value }
    var out = ""
    out.reserveCapacity(value.count)
    var i = value.startIndex
    while i < value.endIndex {
        guard value[i] == "&" else {
            out.append(value[i])
            i = value.index(after: i)
            continue
        }
        var j = value.index(after: i)
        var body = ""
        var semicolon: String.Index?
        while j < value.endIndex, body.count < 12 {
            let ch = value[j]
            if ch == ";" {
                semicolon = j
                break
            }
            if ch == "&" || ch == " " || ch == "<" || ch == ">" || ch == "\n" || ch == "\t" { break }
            body.append(ch)
            j = value.index(after: j)
        }
        if let semicolon, let character = htmlEntity(body) {
            out.append(character)
            i = value.index(after: semicolon)
        } else {
            out.append("&")
            i = value.index(after: i)
        }
    }
    return out
}

private func htmlEntity(_ body: String) -> Character? {
    if body.hasPrefix("#x") || body.hasPrefix("#X") {
        guard let value = UInt32(body.dropFirst(2), radix: 16),
              let scalar = Unicode.Scalar(value) else { return nil }
        return Character(scalar)
    }
    if body.hasPrefix("#") {
        guard let value = UInt32(body.dropFirst(1), radix: 10),
              let scalar = Unicode.Scalar(value) else { return nil }
        return Character(scalar)
    }
    switch body {
    case "quot": return "\""
    case "apos": return "'"
    case "amp": return "&"
    case "lt": return "<"
    case "gt": return ">"
    case "nbsp": return "\u{00A0}"
    default: return nil
    }
}

/// 按 id 去重，保留先到的那个。
private func dedupe(_ items: [Series]) -> [Series] {
    var seen: Set<String> = []
    return items.filter { seen.insert($0.id).inserted }
}

/// 真实时钟（Kotlin 那边的 `System.currentTimeMillis()`）。
private func nowMillis() -> Int64 {
    Int64((Date().timeIntervalSince1970 * 1000).rounded())
}

// MARK: - 渲染卡片解析（正则版）
//
// 手写 HTML 扫描器对站方现在的 article 结构会漏字段，这里用正则兜底：
// 一页 20 张卡片，字段都在 article 内固定的 class 前缀里。

private func rankCapture(_ pattern: String, _ text: String, _ group: Int = 1) -> String? {
    guard let regex = try? NSRegularExpression(pattern: pattern,
                                               options: [.dotMatchesLineSeparators, .caseInsensitive]) else {
        return nil
    }
    let ns = text as NSString
    guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
          match.numberOfRanges > group else { return nil }
    let range = match.range(at: group)
    guard range.location != NSNotFound else { return nil }
    return ns.substring(with: range)
}

private func rankText(_ fragment: String) -> String {
    var text = fragment.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
    text = htmlDecodeEntities(text)
    text = text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
    return text.trimmingCharacters(in: .whitespacesAndNewlines)
}

func parseRankCards(_ html: String, _ route: Route, _ page: Int) -> HotRank.Board? {
    let chunks = html.components(separatedBy: "<article").dropFirst().map { chunk -> String in
        if let end = chunk.range(of: "</article>") {
            return String(chunk[..<end.lowerBound])
        }
        return chunk
    }
    guard !chunks.isEmpty else { return nil }

    var items: [Series] = []
    var positions: [String: RankPosition] = [:]
    for chunk in chunks {
        guard let id = rankCapture(#"aria-labelledby="rank-title-([0-9]+)""#, chunk) else { continue }
        let title = rankText(rankCapture(#"<h2[^>]*id="rank-title-[0-9]+"[^>]*>(.*?)</h2>"#, chunk) ?? "")
        guard !title.isEmpty else { continue }
        let cover = rankCapture(#"<img[^>]+src="([^"]+)""#, chunk) ?? ""
        let heat = rankText(rankCapture(#"class="[^"]*pc-metrics[^"]*"[^>]*>(.*?)</p>"#, chunk) ?? "")
        let description = rankText(rankCapture(#"class="[^"]*pc-description[^"]*"[^>]*>(.*?)</p>"#, chunk) ?? "")
        let rank = rankCapture(#"badge-number[^"]*"[^>]*>([0-9]+)<"#, chunk).flatMap { Int($0) }
        positions[id] = RankPosition(rank: rank, heat: heat)
        items.append(Series(id: id, title: title, cover: cleanUrl(cover),
                            description: description, badge: heat, tags: ""))
    }
    guard !items.isEmpty else { return nil }

    var seen = Set<String>()
    let unique = items.filter { seen.insert($0.id).inserted }
    let updated = htmlDecodeEntities(rankCapture(#""updatedText":"([^"]*)""#, html) ?? "")
    return HotRank.Board(route: route, items: unique, positions: positions,
                         totalPages: max(1, page), updatedText: updated)
}