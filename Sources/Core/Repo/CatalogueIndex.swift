// SPDX-License-Identifier: GPL-3.0-only
//
// 逐行对照 core/CatalogueIndex.kt（含同文件里的 CatalogueSnapshot / CatalogueIndexDisk）。
//
// 站方全部剧集的本地索引，这样搜索不会被它渲染的那十行卡住。
//
// 站方不给搜索翻页：`/search/<关键词>` 服务端只渲染十行，十七个不同的翻页参数一律无视；
// 页面自己的 JS bundle 不发任何 API 调用，所以公开站也只有那十行；而签名 App 接口
// `reading/bookapi/search/tab/v/` 对十三种参数形态都回 HTTP 200 + 0 字节，
// 同一进程里对 `video_model/v1/` 的对照请求却回 24 KB。所以十行是**服务端**的天花板，
// 不是客户端的短处。
//
// 站方**会**翻页的是目录：三条命名路线各 34 页 × 24 行，2400 部，两两重叠为零。
// 本地索引由 `CatalogueBuilder` 走这些页建起来，这个类用它做本地搜索。
//
// 匹配是**排序**而不是布尔，因为一句平的「包含」会丢掉用户真正打的那部：
// 「谁让这个文盲修仙的」必须排在「谁让这个文盲修仙的第三季」的邻居前面。
//
import Foundation

final class CatalogueIndex {

    /// 一条索引项，外加它来自哪条路线。
    ///
    /// 分类打标签之前的索引（以及根本没想过目录的测试）里 `route` 是 nil。
    /// 这类项对**每一个**过滤都算命中，这样老索引还能浏览，而不是一片空白。
    private struct Entry {
        let series: Series
        let title: String
        let tags: String
        let route: Route?
    }

    /// 索引项按目录顺序保存，所以同分时落到站方自己的排名上。
    ///
    /// 归一化后的标题和标签在这里算一次：一次搜索要扫 2400 条，
    /// 每敲一个键都对每条跑两遍正则替换，那就会成为一次按键里最慢的部分。
    private let ordered: [Entry]

    init(entries: [Series], routes: [Route?] = []) {
        var rows: [Entry] = []
        rows.reserveCapacity(entries.count)
        /// id -> 在 rows 里的下标
        var at: [String: Int] = [:]
        for (position, series) in entries.enumerated() {
            let route: Route? = position < routes.count ? routes[position] : nil
            if let known = at[series.id] {
                // 同一部剧可能来两次：一次来自还没记分类的老索引，一次来自补记分类的重走查。
                // 记了分类的那份必须赢。老的 distinctBy 留的是先到的那份，也就是没分类的那份——
                // 于是标签抓回来了、存下去了，搜索按分类过滤时却仍然把这一行当成「哪边都算」，
                // 分不开，而且补多少次都补不好。
                if route != nil {
                    rows[known] = Entry(series: rows[known].series, title: rows[known].title,
                                        tags: rows[known].tags, route: route)
                }
            } else {
                at[series.id] = rows.count
                rows.append(Entry(series: series,
                                  title: normalizeForSearch(series.title),
                                  tags: normalizeForSearch(series.tags),
                                  route: route))
            }
        }
        self.ordered = rows
    }

    /// 这里每一部都记着自己来自哪条路线时为真。
    ///
    /// 只有这时候搜索才谈得上按目录切分。缺标签读作「两边都算」，
    /// 所以标签出现之前写下的索引仍然能浏览——但同一份宽容也让「在它上面过滤」
    /// 变成一个看起来生效的空操作。调用方检查这个值并直说，而不是默默交出
    /// 无视用户所选的搜索结果。
    var labelled: Bool { ordered.allSatisfy { $0.route != nil } }

    /// `keyword` 的排名命中，最好的在前，最多 `limit` 条。
    ///
    /// 空输入什么都不命中，而不是命中一切；`ContentRepository.mentions` 靠的是同一条规矩，
    /// 一个索引如果对一串空白返回整个库，「站内没有这部剧」的提示就彻底废了。
    ///
    /// `type` 收窄到一档。值得有，因为同一个词两边都命中：2026-10-19 在整库
    ///（2400 部）上实测，「都市」命中 1042 部其中 670 部是漫剧，「穿越」545 部其中 476 部，
    /// 「重生」358 部其中 289 部。所以按类型搜一个题材，大部分想要的东西会被埋掉。
    /// nil 表示不过滤，这也是「剧集没有分类标签」的索引退回去的地方。
    ///
    /// `loose` 多收一种形状，而且只对长到不可能是标题的词开放：
    /// 标题可以落在词的**开头**，而不是词落在标题里。见 `rank`。
    func search(_ keyword: String, limit: Int = CatalogueIndex.DEFAULT_LIMIT, type: ContentType? = nil, loose: Bool = false) -> [Series] {
        let needle = normalizeForSearch(keyword)
        if needle.isEmpty || limit <= 0 { return [] }
        let pool = poolFor(type)
        var ranked: [(rank: Int, titleLength: Int, order: Int, series: Series)] = []
        for (order, entry) in pool.enumerated() {
            guard let rank = rank(entry, needle, loose) else { continue }
            ranked.append((rank: rank, titleLength: entry.series.title.count, order: order, series: entry.series))
        }
        ranked.sort { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            if lhs.titleLength != rhs.titleLength { return lhs.titleLength < rhs.titleLength }
            return lhs.order < rhs.order
        }
        return ranked.prefix(limit).map { $0.series }
    }

    /// `id` 被记在哪条路线下；索引从没记过就返回 nil。
    func routeOf(_ id: String) -> Route? {
        ordered.first { $0.series.id == id }?.route
    }

    /// 命中多少条，不受 `search` 的上限约束。
    ///
    /// `type` 的收窄方式与 `search` 一致，这样计数和它描述的那份列表说的是同一档目录。
    /// 只有数整个池子，这个数字才诚实：从一份被截断的列表上数出来的，是留下的数目，
    /// 不是存在的数目。
    func count(_ keyword: String, type: ContentType? = nil, loose: Bool = false) -> Int {
        let needle = normalizeForSearch(keyword)
        if needle.isEmpty { return 0 }
        return poolFor(type).reduce(0) { total, entry in
            total + (rank(entry, needle, loose) != nil ? 1 : 0)
        }
    }

    /// 这个索引收了多少部剧，给设置页那行字和建库进度用。
    var size: Int { ordered.count }

    /// 一档目录里从 `offset` 开始的 `size` 部剧。
    ///
    /// 顺序是那一档目录自己的顺序，不是我们的某种排名，也不是最新优先——早先那个
    /// `newest()` 的名字宣称了数据支撑不了的东西，用户有理由问「随便看看」为什么是这些剧。
    /// 诚实的答案也只能是一个名字。
    ///
    /// `type` 过滤到一档，因为背后的路线是各自排序的独立货架：把三条挨着走完，
    /// 800 部真人剧就会全部排在 1600 部漫剧前面，所以对扁平列表做过滤才是
    /// 「真人剧」和「漫剧」各自从自己的第一页开始，而不是漫剧那一档落在第 800 行。
    /// nil 表示「不过滤」，也是没有分类标签的索引退回去的地方。
    func browse(offset: Int, size: Int, type: ContentType? = nil) -> [Series] {
        if offset < 0 || size <= 0 { return [] }
        let source = poolFor(type)
        if offset >= source.count { return [] }
        let end = min(source.count, offset + size)
        return source[offset..<end].map { $0.series }
    }

    /// `type` 这一档有多少部剧，好让浏览页那一行写出「共 N 部」。
    func sizeOf(_ type: ContentType) -> Int {
        ordered.reduce(0) { total, entry in
            total + ((entry.route == nil || entry.route!.type == type) ? 1 : 0)
        }
    }

    /// `search`，字面命中为零时再退一步做一字容错。
    ///
    /// 在电视键盘上打一长串中文标题，错一个字太常见了，值得接住：
    /// 搜「雾锁请迷」应该还能找到《雾锁情迷》。容错只在结果为空时跑，
    /// 所以它永远不会顶掉真正的命中；而且只对四个字以上的词开放——
    /// 两个字的词错一个就落到另一个不相干的词上，一个自信的错答案比空白页更糟。
    ///
    /// 布尔值说明结果是不是来自容错，好让分页条说出来。
    func searchAllowingTypo(_ keyword: String, limit: Int = CatalogueIndex.DEFAULT_LIMIT, type: ContentType? = nil, loose: Bool = false) -> (rows: [Series], relaxed: Bool) {
        let literal = search(keyword, limit: limit, type: type, loose: loose)
        if !literal.isEmpty { return (rows: literal, relaxed: false) }
        let needle = normalizeForSearch(keyword)
        if needle.count < CatalogueIndex.TYPO_FLOOR { return (rows: [], relaxed: false) }
        // 容错必须尊重同一个过滤，否则打错字的漫剧标题会以真人剧的身份回来，
        // 页面就会宣称自己被过滤了，其实没有。
        let pool = poolFor(type)
        var relaxed: [(distance: Int, titleLength: Int, order: Int, series: Series)] = []
        for (order, entry) in pool.enumerated() {
            let distance = editDistanceWithinOne(needle, entry.title)
            if distance > 1 { continue }
            relaxed.append((distance: distance, titleLength: entry.series.title.count, order: order, series: entry.series))
        }
        relaxed.sort { lhs, rhs in
            if lhs.distance != rhs.distance { return lhs.distance < rhs.distance }
            if lhs.titleLength != rhs.titleLength { return lhs.titleLength < rhs.titleLength }
            return lhs.order < rhs.order
        }
        let rows = relaxed.prefix(limit).map { $0.series }
        return (rows: rows, relaxed: !rows.isEmpty)
    }

    /// Levenshtein 距离，最多到 `budget`。
    ///
    /// 老老实实的两行 DP。有两条走捷径的写法都试过，都值得记下来：
    ///
    /// - 手写的「只推进长的那一边」在末字替换上判错，而在串中间做同样的替换却靠运气对了。
    /// - 某一行最小值超过预算就退出更糟：DP 的行最小值**不单调**。拿「总裁回未」对
    ///   「总裁归来」，第 2 行最低到 2，可第 3 行在共同的「回」上又重新对齐、掉回 1。
    ///   总数确实是单次替换。
    ///
    /// 活下来的只有长度差早退，因为那是输入自身的性质，不是矩阵的性质。
    /// 扫 2400 部是几毫秒，而且只在字面搜索空手而归时才跑。
    func editDistanceWithinOne(_ a: String, _ b: String, budget: Int = 1) -> Int {
        if a == b { return 0 }
        let left = Array(a)
        let right = Array(b)
        // 长度差比预算还大，剩下那几次编辑永远补不上。
        if abs(left.count - right.count) > budget { return budget + 1 }
        var previous = (0...right.count).map { $0 }
        if !left.isEmpty {
            for i in 1...left.count {
                var current = [Int](repeating: 0, count: right.count + 1)
                current[0] = i
                if !right.isEmpty {
                    for j in 1...right.count {
                        let substitution = left[i - 1] == right[j - 1] ? 0 : 1
                        current[j] = min(current[j - 1] + 1, previous[j] + 1, previous[j - 1] + substitution)
                    }
                }
                previous = current
            }
        }
        let distance = previous[right.count]
        return distance > budget ? budget + 1 : distance
    }

    // MARK: - 私有

    private func poolFor(_ type: ContentType?) -> [Entry] {
        guard let type else { return ordered }
        return ordered.filter { $0.route == nil || $0.route!.type == type }
    }

    /// 这一条回答了这个词多少，或者完全不回答时返回 nil。
    ///
    /// 前三种是普通形状：标题就是这个词、标题以这个词开头（用户打了标题的一部分）、
    /// 标题中间夹着这个词。标签排在后面，因为标签也是真命中——《雾锁情迷》带着
    /// 「总裁」这个标签，标题里却没有这两个字，站方自己的搜索也把这类行排在前面。
    ///
    /// `loose` 多收一种别人漏掉的形状，而且只对长到不可能是标题的词开放：
    /// 标题坐在词的**开头**。用户打了剧名又打了更多——
    /// 「我在末世打脸女主了第二季番外篇全集高清无删减完整版在线观看…」——
    /// 而他要的那个剧名，就是他打的那串字的开头。2026-10-23 实测：站方直接拒了这个查询
    ///（它只收三十个字），本机索引对它也一条都不中，因为四十个字的词不在十二个字的标题里。
    ///
    /// 它故意排在三种普通形状后面：一个刚好以某个短标题开头的词，是比标题直接包含
    /// 更弱的命中；而松形状只对长到一眼看出「用户打了不止一个标题」的词开放。
    private func rank(_ entry: Entry, _ needle: String, _ loose: Bool) -> Int? {
        if entry.title == needle { return 0 }
        if entry.title.hasPrefix(needle) { return 1 }
        if entry.title.contains(needle) { return 2 }
        if loose && !entry.title.isEmpty && needle.hasPrefix(entry.title) { return 3 }
        if entry.tags.contains(needle) { return 4 }
        return nil
    }

    // MARK: - 常量

    /// 一页显示 30 行；这个上限留出几页滚动的余量，又不至于做无界的工作。
    static let DEFAULT_LIMIT = 200
    /// 短于这个长度，错一个字就是另一个词，不是错字。
    static let TYPO_FLOOR = 4
}

// MARK: - 解码后的索引 + 走查状态

/// 一份解码后的索引，外加「走到哪了」的走查状态。
///
/// - entries: 剧集本身，这样建库可以在它们后面追加而不必重取。
/// - cursor: 路线 -> 已经折进来的最后一页。
/// - done: 走到最后一页的路线。
/// - savedAt: 这份快照写下的时间，好判断它多旧。
///
/// Kotlin 那边是 data class + `val index by lazy`；Swift 里 `lazy` 需要可变的
/// 存储，所以这里用 class，`index` 仍然是惰性、线程安全地算一次。
final class CatalogueSnapshot {

    let entries: [Series]
    /// `entries` 里每一部剧来自哪条路线，平行列表；没记过的地方是 nil。
    let routes: [Route?]
    let cursor: [Route: Int]
    let done: Set<Route>
    let savedAt: Int64

    init(entries: [Series], routes: [Route?], cursor: [Route: Int], done: Set<Route>, savedAt: Int64 = 0) {
        self.entries = entries
        self.routes = routes
        self.cursor = cursor
        self.done = done
        self.savedAt = savedAt
    }

    lazy var index: CatalogueIndex = CatalogueIndex(entries: entries, routes: routes)

    var size: Int { entries.count }

    /// 走查走到了每一条路线的末尾时为真。
    var walkedToEnd: Bool { done.count == Route.allCases.count }

    /// 这份索引旧到值得重建时为真。
    ///
    /// 旧不代表没用。它意味着站上可能上架了这份索引从没听说过的剧，所以该重建——
    /// 不是该把它扔掉。扔掉它正是让重建变得可见的做法：计数掉到零，
    /// 搜索退回站方渲染的那十行，直到走查追上。过期的索引继续服务，重建在它背后跑。
    func isStale(_ now: Int64) -> Bool { now - savedAt > CatalogueIndexDisk.MAX_AGE }

    /// 每一部剧都记着自己来自哪条路线时为真。
    ///
    /// 尺寸检查与 nil 检查同等重要：`routes` 默认是空列表，而对空列表做 `all` 是
    /// 空洞的真，于是一份完全没标签的快照会毫无阻碍地通过。
    var labelled: Bool { routes.count == entries.count && routes.allSatisfy { $0 != nil } }

    /// 走查走到每一档目录的末尾**并且**每一部剧都有标签时为真。
    ///
    /// 后半句不是装饰。搜索通过这些标签收窄到一档，而缺标签读作「两边都算」，
    /// 所以标签出现之前写下的索引会假装什么都没选，继续把两档混在一起。
    /// 更糟的是，把这种状态叫「完成」就再也不会重走查，标签也就永远到不了。
    /// 一份回答不了「这一页全是漫剧吗」的索引，还没干完它的活。
    var complete: Bool { walkedToEnd && labelled }
}

// MARK: - 索引导出/导入

/// 索引在磁盘上的形态。
///
/// 只写搜索结果需要的五个字段。目录行还带着完整的 `series_intro`，
/// 留着它会让 2400 部剧的 JSON 冲过 800 KB，而那是详情页打开时反正要去取的文字。
///
/// 走查游标跟行一起写，这正是重点：一份说不出自己走到哪停下的索引必须被扔掉重建，
/// 而在慢机器上它从来活不到值得保留的时候。这个字段出现之前写下的索引，
/// 解码出来只是没有游标，代价是多走一整趟，然后写出新形状。
enum CatalogueIndexDisk {

    /// 索引服务多久之后该重建。
    ///
    /// 一天，因为站方**每天**都有剧上下架，一周才刷一次的索引就比它服务的对象晚一周。
    /// 2026-10-24 实测：《我刚穿越，校花竟是重生女帝》当天上架，在漫剧目录第 15 页，
    /// 而一周前的索引从没听说过它——搜索除了站方自己的联想建议接口，没有别的路能找到它，
    /// 而那恰恰是唯一一条按剧名而不是按热度排序的路。
    ///
    /// 重建是 102 个串行请求，而且它跑在已经在服务的索引背后，
    /// 所以每天一次对用户是零成本的。它不会做的是一天跑多次：
    /// 这个数字就是一天，被打断的建库从游标续跑，而不是从头再来。
    static let MAX_AGE: Int64 = 24 * 60 * 60 * 1000

    private static let MAX_CHARS = 1_500_000

    static func encode(entries: [Series], now: Int64) -> String {
        encode(entries: entries, routes: [], cursor: [:], done: [], now: now)
    }

    static func encode(entries: [Series], routes: [Route?], cursor: [Route: Int], done: Set<Route>, now: Int64) -> String {
        let kinds: [Any] = entries.indices.map { position -> Any in
            guard position < routes.count, let route = routes[position] else { return NSNull() }
            return route.storedValue
        }
        var cursorJson: JSONObj = [:]
        for (route, page) in cursor { cursorJson[route.storedValue] = page }
        let items: [JSONObj] = entries.map { series in
            [
                "i": series.id,
                "t": series.title,
                "c": series.cover,
                "b": series.badge,
                "g": series.tags,
            ]
        }
        let root: JSONObj = [
            "savedAt": now,
            "count": entries.count,
            "kinds": kinds,
            "cursor": cursorJson,
            "done": done.map { $0.storedValue },
            "items": items,
        ]
        return jsonEncode(root)
    }

    /// 任何读不了、超大、为空的东西都返回 nil——一份坏索引不值得为它失败。
    ///
    /// 过期的索引**不**丢。它仍然是这个 App 手上最好的答案，而把它扔掉正是让重建
    /// 变得可见的做法：计数掉到零，搜索退回站方渲染的那十行，直到走查追上。
    /// 所以年龄是带在快照里，由 `CatalogueSnapshot.isStale` 说出什么时候该重建。
    static func decode(_ value: String, now: Int64) -> CatalogueSnapshot? {
        if value.count > MAX_CHARS { return nil }
        guard let root = parseJSONObject(value) else { return nil }
        guard let savedAt = jsonRequiredInt64(root, "savedAt") else { return nil }
        // 走了的时钟不能读成永远新鲜。
        if now < savedAt { return nil }
        guard let rows = root.arr("items") else { return nil }
        if rows.count < 1 || rows.count > 4000 { return nil }
        guard let count = jsonRequiredInt(root, "count"), count == rows.count else { return nil }
        let kinds = root.arr("kinds")
        var entries: [Series] = []
        var routes: [Route?] = []
        for index in 0..<rows.count {
            guard let row = rows[index] as? JSONObj else { continue }
            guard let id = jsonRequiredString(row, "i"), isNumericId(id) else { continue }
            guard let title = jsonRequiredString(row, "t"), !profileIsBlank(title), title.count <= 120 else { continue }
            let cover = String(row.str("c").prefix(400))
            // 简介按需从详情页取，不进索引
            let badge = String(row.str("b").prefix(40))
            let tags = String(row.str("g").prefix(200))
            let series = Series(id: id, title: title, cover: cover, description: "",
                                badge: badge, tags: tags)
            var route: Route?
            if let kinds, index < kinds.count, let stored = kinds[index] as? String {
                if !stored.isEmpty && stored != "null" { route = Route.fromStored(stored) }
            }
            entries.append(series)
            routes.append(route)
        }
        if entries.isEmpty { return nil }
        // 路线 id 故意复用老的按档 id（"short"、"comic"），所以在 AI 剧折进来之前
        // 写下的索引保住它的书签：已经走完的两条照旧算走完，只剩 "ai" 要补。
        // 没有这一点，折进 AI 剧就要让用户在需要几分钟才走完 68 页的盒子上，
        // 重走 102 页。
        var cursor: [Route: Int] = [:]
        if let stored = root.obj("cursor") {
            for route in Route.allCases {
                let page = stored.int(route.storedValue, 0)
                if page > 0 { cursor[route] = page }
            }
        }
        // 不认识的存储值丢掉而不是整份拒绝：删掉一条路线的版本不能把索引变成读不了。
        var done: Set<Route> = []
        if let stored = root.arr("done") {
            for item in stored {
                if let text = jsonValueString(item), let route = Route.fromStored(text) { done.insert(route) }
            }
        }
        return CatalogueSnapshot(entries: entries, routes: routes, cursor: cursor, done: done, savedAt: savedAt)
    }
}

// MARK: - 小工具

/// Kotlin `JSONObject.toString()` 的等价物：紧凑 JSON 文本。
func jsonEncode(_ object: Any) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: []) else { return "{}" }
    return String(decoding: data, as: UTF8.self)
}

/// org.json 的 `getLong(name)`：取不到就 nil（Kotlin 那边会抛，调用方 `.getOrNull()` 吞掉）。
func jsonRequiredInt64(_ object: JSONObj, _ key: String) -> Int64? {
    guard let value = object[key], !(value is NSNull) else { return nil }
    if let number = value as? NSNumber { return number.int64Value }
    if let text = value as? String { return Int64(text) }
    return nil
}

/// org.json 的 `getInt(name)`：取不到就 nil。
func jsonRequiredInt(_ object: JSONObj, _ key: String) -> Int? {
    guard let value = object[key], !(value is NSNull) else { return nil }
    if let number = value as? NSNumber { return number.intValue }
    if let text = value as? String { return Int(text) }
    return nil
}

/// org.json 的 `getString(name)`：取不到就 nil。
func jsonRequiredString(_ object: JSONObj, _ key: String) -> String? {
    guard let value = object[key], !(value is NSNull) else { return nil }
    if let text = value as? String { return text }
    if let number = value as? NSNumber { return number.stringValue }
    return nil
}

/// org.json 的 `optString(index)`：标量转文本，null 当空串，对象/数组取 `toString()`。
func jsonValueString(_ value: Any?) -> String? {
    guard let value else { return nil }
    if value is NSNull { return "" }
    if let text = value as? String { return text }
    if let number = value as? NSNumber { return number.stringValue }
    if let object = value as? JSONObj { return jsonEncode(object) }
    if let array = value as? JSONArr { return jsonEncode(array) }
    return "\(value)"
}

/// 数组元素的 `optString(index)`（与 `jsonValueString` 同义，只是多一步下标检查）。
func jsonArrayString(_ array: JSONArr, _ index: Int) -> String {
    guard index >= 0, index < array.count else { return "" }
    return jsonValueString(array[index]) ?? ""
}
