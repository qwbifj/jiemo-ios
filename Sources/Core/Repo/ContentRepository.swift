// SPDX-License-Identifier: GPL-3.0-only
//
// 逐行对照 core/ContentRepository.kt 的**非播放**部分（原文件 1811 行）。
// 播放/取址/设备注册/降级链在 `ContentRepository+Playback.swift`。
//
// 移植约定（与 docs/PORTING.md 一致）：
//  1. Kotlin 的 ByteArray ↔ [UInt8]；
//  2. 站方 JSON 脏（字符串/数字混、转义 URL、`_ROUTER_DATA` 大对象），一律照
//     `optString/optJSONObject` 的容错逻辑走，空 body / 0 字节 / 非 0 code 的
//     处理与 Kotlin 完全一致（这类「软拦截」是站方常态）；
//  3. 站方会抛 IllegalArgumentException 的 `require(...)`，在 Swift 里改成抛
//     `RepoError.message(...)`——崩溃不是移植，报错才是；
//  4. Kotlin 的 `synchronized(lock)` 用 `NSLock`/`NSRecursiveLock`；
//     缓存（address/ranking/identity）照原键。
//
// 说明：Swift 的 `private` 是**文件级**的，而 Kotlin 的 private 成员被播放那个
// 文件用到了（addressLookup / cachedAddress / text / card …），所以这些成员在
// Swift 里只能放宽到 internal。没有加 `private` 不代表它可以随便改。
//
import Foundation

// MARK: - 站方 JSON 的「读不懂」

/// 对照 `org.json.JSONException`。
///
/// 站方答了、但形状是本客户端读不了的时候用它，好让调用方把它与「暂时不可用」分开：
/// 形状变了是常驻的，等下去不会把站方改回去（见 `ServerSearchProblem`）。
enum RepoJsonError: Error {
    case shape
}

// MARK: - 文本工具（对照 Kotlin 同文件顶部的扩展与顶层函数）

/// 站方 id：1..30 位纯数字。
///
/// 对照 `Regex("[0-9]{1,30}")` 的 `matches`（整串匹配）。
func isNumericId(_ value: String) -> Bool {
    let bytes = value.utf8
    if bytes.isEmpty || bytes.count > 30 { return false }
    for byte in bytes where byte < 48 || byte > 57 { return false }
    return true
}

/// Java 的 `\s` 只认 ASCII 空白；ICU 的 `\s` 还会吃全角空格，所以这里写死。
private let asciiSpace = "[ \\t\\n\\x0B\\f\\r]"

/// `SEASON_MARK`：`[（(【\[]?\s*第\s*([0-9一二三四五六七八九十百零两]+)\s*季\s*[）)】\]]?`
private let seasonMarkPattern: NSRegularExpression? = try? NSRegularExpression(
    pattern: "[（(【\\[]?\(asciiSpace)*第\(asciiSpace)*([0-9一二三四五六七八九十百零两]+)\(asciiSpace)*季\(asciiSpace)*[）)】\\]]?"
)

/// `EMPTY_BRACKETS`：`[（(【\[]\s*[）)】\]]`
private let emptyBracketsPattern: NSRegularExpression? = try? NSRegularExpression(
    pattern: "[（(【\\[]\(asciiSpace)*[）)】\\]]"
)

private let chineseDigits: [Character: Int] = [
    "零": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4,
    "五": 5, "六": 6, "七": 7, "八": 8, "九": 9,
]

/// "第七季" -> 7，"（第二季）" -> 2；标题里没有季号标记时 nil。
func seasonNumber(_ title: String) -> Int? {
    guard let pattern = seasonMarkPattern,
          let match = pattern.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)),
          match.numberOfRanges > 1,
          let range = Range(match.range(at: 1), in: title) else { return nil }
    let raw = String(title[range])
    if let number = Int(raw) { return number > 0 ? number : nil }
    // 中文数字。写法只有「十二」「二十」「一百零二」这类，简繁通用的十/百进位即可。
    var total = 0
    var digit = -1          // 尚未遇到进位字前累积的数字
    var seen = false
    for character in raw {
        if character == "百" {
            let head = digit >= 0 ? digit : 1     // 「百」前无数字时按「一百」理解
            total += head * 100
            digit = -1
            seen = true
        } else if character == "十" {
            let head = digit >= 0 ? digit : 1     // 「十二」=12，「二十」=20
            total += head * 10
            digit = -1
            seen = true
        } else if let value = chineseDigits[character] {
            // 「零」在「一百零二」里只是占位，不占数位；其它数字重复出现则非法。
            if value == 0 {
                seen = true
                continue
            }
            if digit >= 0 { return nil }          // 「一二三」不是合法数字
            digit = value
            seen = true
        } else {
            return nil
        }
    }
    if !seen { return nil }
    let number = total + (digit >= 0 ? digit : 0)
    return number > 0 ? number : nil
}

/// 去掉季号标记，好让一部剧的每一季落到同一个基础标题上。
func seriesBaseTitle(_ title: String) -> String {
    var out = title
    if let pattern = seasonMarkPattern {
        out = pattern.stringByReplacingMatches(in: out,
                                              range: NSRange(out.startIndex..., in: out),
                                              withTemplate: "")
    }
    if let pattern = emptyBracketsPattern {
        out = pattern.stringByReplacingMatches(in: out,
                                              range: NSRange(out.startIndex..., in: out),
                                              withTemplate: "")
    }
    out = out.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
    return out.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// 空白与标点在「按名字找一部剧」时没有意义。
///
/// 对照 Kotlin 的 `Regex("[\\s\\p{P}\\p{S}]+")`：CharacterSet 的并集正好是
/// White_Space / P* / S* 这三类。
private let searchNoise: CharacterSet = CharacterSet.whitespacesAndNewlines
    .union(.punctuationCharacters)
    .union(.symbols)

/// 转小写，去掉空白与标点。
func normalizeForSearch(_ value: String) -> String {
    value.lowercased().components(separatedBy: searchNoise).joined()
}

/// `title` 是不是真的提到了 `keyword`？
///
/// 站方的搜索从不说没有。搜一部它不带的剧，它照样回十条同类热门，还为这样一个词
/// 报出 174-210 的 `totalCount`，好像真的命中了什么——于是「庆余年」回来的是
/// 《剑神归来》《零下五十度我被困在公司》，十行里没有一个字包含这个词。
/// 搜索是在固定的十条上做模糊排序，永远不是过滤，所以这条线只能客户端自己划。
///
/// 标点被忽略，因为没人会一字不差地重打标题里的标点：手机上搜「伪人降临 我是
/// 全场唯一预言家第三季」会落到「伪人降临！我是全场唯一预言家第三季」。
func mentions(_ title: String, _ keyword: String) -> Bool {
    let needle = normalizeForSearch(keyword)
    return !needle.isEmpty && normalizeForSearch(title).contains(needle)
}

/// 这一行回答了用户问的东西吗？
///
/// 普通规矩是：这一行的标题必须包含这个词——站方对每个查询都回十条自信的同类行，
/// 这条线只能客户端自己划。
///
/// 规矩为一个站方不肯收的词弯一次。站方把查询限在三十个字以内（2026-10-23 实测：
/// 更长的回 `400 invalid_query`，"Provide one non-empty search query of at most
/// 30 characters"），所以长词在发出去之前必须被切短。切短之后的词比任何能回答它的
/// 标题都长，因为标题是它的**开头**，于是普通规矩永远不成立，什么都匹配不上。
///
/// 坐在用户打的这个词**里面**的标题确实回答了它：用户打了剧名又打了更多，
/// 站方回的是那部剧。同一天实测：四十个字的查询「我在末世打脸女主了第二季番外篇
/// 全集高清无删减完整版在线观看…」原样发回来是 400，切到三十个字就回来了
/// 《我在末世打脸女主了》。
func answers(_ title: String, _ keyword: String, _ truncated: Bool) -> Bool {
    if mentions(title, keyword) { return true }
    if !truncated { return false }
    let needle = normalizeForSearch(keyword)
    let candidate = normalizeForSearch(title)
    return !candidate.isEmpty && needle.contains(candidate)
}

// MARK: - 仓库

/// 内容仓库：首页 / 剧场 / 搜索 / 详情 / 分季 / 播放地址。
///
/// 一个 App 只造一个（设备注册是每会话一次的请求），测试可以自己造一个，
/// 不会继承别人的身份。
final class ContentRepository {

    let http: HttpClient
    let clock: () -> Int64
    /// 老协议（v3/v4）那条链用的签名器。v5 的签名器在 `ContentRepository+Playback.swift`。
    let signer: Signer
    let site = "https://hongguoduanju.com"

    /// 已经抓过的榜，按档存，所以翻页不要钱。
    private let rankingLock = NSRecursiveLock()
    private var rankingCache: [ContentType: HotRank.HotList] = [:]

    // MARK: 播放用的状态
    //
    // 这些成员被 `ContentRepository+Playback.swift` 读写；Swift 的 private 是文件级的，
    // 所以它们只能是 internal。存放位置必须在类体里——扩展加不了存储属性。

    /// 注册出来的播放身份，以及最后一次注册尝试失败的时刻。
    ///
    /// 身份属于这个仓库而不是某个进程级单例：App 整场会话只造一个仓库，
    /// 所以设备反正只注册一次；而一个自己造仓库的测试，不会继承另一个测试的身份。
    let identityLock = NSRecursiveLock()
    var registeredIdentity: PlaybackIdentity?
    /// 这个身份是什么时候注册出来的（用来给它定个寿命）。
    var registeredIdentityAt: Int64 = 0
    var registrationFailedAt: Int64 = 0
    /// 站方拒绝发号之后，到什么时候为止不再去烦它。
    var registrationRefusedUntil: Int64 = 0
    /// 上一次换号的时间（毫秒）。0 = 还没换过。
    var playbackIdentityRotatedAt: Int64 = 0

    /// 已经取到的地址，以及每个地址是什么时候取的。
    let addressLock = NSLock()
    var addressCache: [String: CachedAddress] = [:]
    /// `addressCache` 的插入顺序（Kotlin 那边是 LinkedHashMap）。
    var addressOrder: [String] = []

    init(http: HttpClient = HttpClient(),
         clock: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) }) {
        self.http = http
        self.clock = clock
        self.signer = Signer(clock: clock)
    }

    // MARK: - 传输

    /// 发一个站点请求，返回正文。
    ///
    /// - signed: 已经签好的请求（头 + body）。body 非 nil 就 POST，否则 GET。
    /// - client: 用哪个客户端发（取址门要换一条新连接时传 `http.isolated()`）。
    /// - timeout: 这一次请求的时限（Kotlin 那边靠不同的 OkHttpClient 表达）。
    ///
    /// 站方对「不属于自己客户端」的请求一律回 HTTP 200 + 0 字节，所以空 body 不是
    /// 错误——这里只负责把它原样交回去，由各自的解析器决定那是什么意思。
    func text(_ url: String, signed: Signer.Request? = nil, client: HttpClient? = nil,
              timeout: TimeInterval? = nil) throws -> String {
        var headers: [String: String] = [
            "User-Agent": VendorConstants.VIDEO_UA,
            "Accept-Language": "zh-CN,zh;q=0.9",
        ]
        if let signed {
            for (key, value) in signed.headers { headers[key] = value }
        }
        let signedBody: [UInt8]? = signed?.body
        let body = signedBody.map { Data($0) }
        let response = try (client ?? http).send(body == nil ? "GET" : "POST", url,
                                                 headers: headers, body: body, timeout: timeout)
        if !response.isSuccessful { throw RepoError.httpStatus(response.status) }
        // Kotlin 先看 contentLength 再看实际读到的字节；URLSession 是整包读回来再看。
        if response.data.count > Self.MAX_BODY_BYTES { throw RepoError.message("内容响应过大") }
        // 站方偶尔发非 UTF-8 的坏字节；与 Kotlin 一样用替换字符，而不是整页变成空串。
        return String(decoding: response.data, as: UTF8.self)
    }

    /// 取一页的 `loaderData`（站方 SSR 的 `_ROUTER_DATA` 里那块）。
    func router(_ url: String) throws -> JSONObj {
        let html = try text(url)
        let root = try ContentRepository.extractRouter(html)
        guard let loader = root.obj("loaderData") else {
            throw RepoError.message("页面数据结构已变化")
        }
        return loader
    }

    /// 一张卡片。
    ///
    /// 站方把同一份数据放在好几层里：列表行里有 `video_data`，详情页里是平的，
    /// 名字可能是 `series_name` / `series_title` / `name`。照着 Kotlin 的优先级读。
    func card(_ item: JSONObj) -> Series {
        let o = item.obj("video_data") ?? item
        let count = o.int("episode_cnt", o.obj("series_episode_info")?.int("episode_cnt", 0) ?? 0)
        let tags = o.arr("tags") ?? o.arr("category_list") ?? []
        var title = o.str("series_name")
        if title.isEmpty { title = o.str("series_title") }
        if title.isEmpty { title = item.str("name") }
        var badge = o.str("episode_right_text")
        if badge.isEmpty && count > 0 { badge = "全 \(count) 集" }
        var tagText: [String] = []
        for index in 0..<min(tags.count, 5) {
            if let object = tags[index] as? JSONObj {
                // Kotlin: `tags.optJSONObject(it)?.str("name") ?: tags.optString(it)`
                tagText.append(object.str("name"))
            } else {
                tagText.append(jsonArrayString(tags, index))
            }
        }
        return Series(id: o.str("series_id"),
                      title: title,
                      cover: cleanUrl(o.str("series_cover")),
                      description: o.str("series_intro"),
                      badge: badge,
                      tags: tagText.joined(separator: " · "))
    }

    /// 只留下像样的行：id 是纯数字、标题非空，按 id 去重（先到的赢）。
    func valid(_ rows: [Series]) -> [Series] {
        var seen: Set<String> = []
        var out: [Series] = []
        out.reserveCapacity(rows.count)
        for row in rows {
            if !isNumericId(row.id) { continue }
            if profileIsBlank(row.title) { continue }
            if !seen.insert(row.id).inserted { continue }
            out.append(row)
        }
        return out
    }

    // MARK: - 榜

    /// 一个货架的热榜。
    ///
    /// 榜一页二十行，而且没有页大小参数可改——2026-10-19 实测十种写法
    ///（pageSize、page_size、size、limit、rows、count、per_page、num 及各种组合），
    /// 一律二十。二十不是 App 六列的整数倍，所以照着榜画一页，最后一行永远不满——
    /// 而 App 其余部分靠「把每页做成行宽的整数倍」避开了这件事。于是 App 用
    /// `HotRank.page` 从这份列表里切自己的页。
    ///
    /// 列表本身是这一档全部路线的所有榜并成的一个热度顺序，因为热度是每部剧一个数，
    /// 在每块榜上读出来都一样。并整份列表也正是让排名有意义的原因：漫剧榜的第 21 名
    /// 比重 AI 榜第 30 名——没有一个统一顺序，第二屏的「第 41 名」就会比第一屏的
    /// 「第 40 名」还热（2026-10-19 实测：第一屏最后一张 5437万，第二屏第一张 5500万）。
    ///
    /// 抓整档是拿到一个顺序的唯一办法：真人剧五个请求，漫剧（两块榜）十个，
    /// 实测两秒。列表整场会话都留着，所以翻页不再花任何东西。
    ///
    /// 一块榜失败不该把整个分页拖垮：其余照样列出来，这一档的热榜短一点而不是没有。
    /// 只有每一块榜都失败才算这次失败。
    ///
    /// - Parameter force: 就算手上有刚抓过的列表，也再抓一次。
    ///
    /// - Note: Kotlin 版本在全部失败时**抛异常**；按调用方约定，Swift 这个接口不抛，
    ///   所以这里退回手上那份旧榜；一份都没有时返回空榜（`items` 为空）。
    ///   这是本移植唯一一处主动放宽了错误语义的地方，调用方用 `items.isEmpty` 判失败。
    func rankingList(type: ContentType = .short, force: Bool = false) -> HotRank.HotList {
        rankingLock.lock()
        defer { rankingLock.unlock() }
        let now = clock()
        if let cached = rankingCache[type], !force, !cached.isStale(now) { return cached }

        var failure: Error?
        var boards: [HotRank.Board] = []
        for route in type.routes {
            var page = 1
            while page <= Self.MAX_RANK_PAGES {
                var maybeBoard: HotRank.Board?
                do {
                    let html = try text("\(site)/rank/\(route.rankPath)?page=\(page)")
                    maybeBoard = try HotRank.parse(html, page, route)
                } catch {
                    if failure == nil { failure = error }
                    break
                }
                guard let board = maybeBoard else { break }
                if board.items.isEmpty { break }
                boards.append(board)
                if page >= board.totalPages { break }
                page += 1
            }
        }
        if boards.isEmpty {
            if let cached = rankingCache[type] { return cached }
            return HotRank.empty(type, now: now)
        }
        let list = HotRank.combine(boards, type)
        rankingCache[type] = list
        return list
    }

    /// 把抓过的榜扔掉，下一次就真的去站方那里要。
    ///
    /// 与 `rankingList` 同一把锁，理由也一样：它清空的正是那个方法读写的 map，
    /// 而在一张 LinkedHashMap 被另一个线程遍历的时候清空它，不是件安全的事。
    func clearRankingCache() {
        rankingLock.lock()
        rankingCache.removeAll()
        rankingLock.unlock()
    }

    // MARK: - 浏览

    /// 一条路线的一页，站方给的样子。
    ///
    /// 走查一页一页地吃这个，因为每条路线有自己的页数和自己的书签。浏览不吃它：
    /// 一档是按整档浏览的，那是 `home` 的活。
    ///
    /// 站方报的页数跟着一起带上，因为 App 自己算不出来：浏览的一页是按 App 自己的
    /// 列宽画的网格，屏幕上的行数说不出站方有多少页。2026-10-20 实测：一页 24 行、
    /// 每条路线 34 页（800 部）。
    func routePage(page: Int = 1, route: Route = .realDrama) throws -> CatalogPage {
        try requirePage(page)
        let suffix = page > 1 ? "?page=\(page)" : ""
        let data = try router("\(site)/category/\(route.categorySlug)" + suffix)
        guard let section = data.obj("category_page") ?? data.obj("category_$") else {
            throw RepoError.message("首页数据结构已变化")
        }
        guard let rows = section.arr("recommendList") ?? section.obj("categoryData")?.arr("recommendList") else {
            throw RepoError.message("首页数据暂不可用")
        }
        let items = valid(rows.objects().map { card($0) })
        let lastPage = section.obj("pagination")?.int("totalPages", 100) ?? 100
        let totalPages = min(lastPage, 100)
        var result = CatalogPage(items: items, hasMore: !items.isEmpty && page < totalPages)
        result.totalPages = totalPages
        return result
    }

    /// 浏览用户挑的某一档目录（按 `ContentType` 命名）。
    ///
    /// 退休的 `?tab=1&sort_type=1` 浏览路径只到过 874 部，而且 `sort_type` 在那里本来
    /// 就是死的——0/1/2/3/4 的头一页逐字节相同，所以根本没有「最新优先」可要。
    /// 命名路线才是站方真正的导航。
    ///
    /// 一档可以由多条路线提供：漫剧是 `comic-drama` **和** `ai-drama`，浏览漫剧两条货架
    /// 都显示。每条路线保留自己的顺序，而且它们是**拼接**而不是交错——第一条货架自己的
    /// 「热门」列表仍然是屏幕上第一样东西，第二条货架在同一页跟着它，而不是 34 页之后。
    ///
    /// 热榜故意不再挂在这个方法后面：它只从 `rankingList` 走，所以浏览一个分类和读一份
    /// 榜单是两个独立的视图，而不是一个悄悄顶掉另一个。
    func home(page: Int = 1, type: ContentType = .short) throws -> CatalogPage {
        try requirePage(page)
        // 漫剧这一档由两条货架拼成，其中一条挂掉时不该把整页变成空白：能拿多少算多少，
        // 页面照样能翻。只有两条都失败，才算这次请求失败。
        var failure: Error?
        var pages: [CatalogPage] = []
        for route in type.routes {
            do {
                pages.append(try routePage(page: page, route: route))
            } catch {
                if failure == nil { failure = error }
            }
        }
        if pages.isEmpty { throw failure ?? RepoError.message("首页数据暂不可用") }

        var seen: Set<String> = []
        var items: [Series] = []
        for pageResult in pages {
            for series in pageResult.items where seen.insert(series.id).inserted {
                items.append(series)
            }
        }
        // 同一档的两条货架是齐步走的：一条走完了，这一页就不完整了。所以总页数取短的那条——
        // 再往后还能看到长出来的那条，可那不是这一档的完整一页。
        // 站方今天给三条货架报的都是 34 页（实测 2026-10-20，800 部，一页 24 条），取短的
        // 不改变今天的数字，但它写的是那条规则，而不是今天恰好相等。
        let totalPages = pages.compactMap { $0.totalPages }.min()
        // 「还有下一页」和「一共有几页」必须是同一个数。不然页码选择器能翻到的最后一页，
        // 和「下一页」按到底的那一页，会打起来。
        let hasMore: Bool
        if let totalPages {
            hasMore = !items.isEmpty && page < totalPages
        } else {
            hasMore = !items.isEmpty && pages.contains { $0.hasMore }
        }
        var result = CatalogPage(items: items, hasMore: hasMore)
        result.totalPages = totalPages
        return result
    }

    // MARK: - 搜索

    /// 有本地索引就搜整个目录，没有就走公开页。
    ///
    /// 公开页是唯一还会答话的来源，而它只回十行、且没有任何办法多要：`?page=` 和另外
    /// 十七种翻页写法都回逐字节相同的页，页面的 JS bundle 自己不发任何 API 调用，
    /// 签名 App 接口 `reading/bookapi/search/tab/v/` 对试过的每一种参数形态都回
    /// HTTP 200 + 0 字节，而同一进程里 `video_model/v1/` 回 24 KB。所以只靠公开页，
    /// 十行是任何客户端改动都抬不起来的天花板——见 `CatalogueIndex`，它由**确实**能翻的
    /// 目录页建起来，把十行变成完整的 2400 部。
    ///
    /// 每个搜索仍然问站方一次，它回来而索引从没见过的东西，在有位置的时候补在后面。
    /// 这让新上架的剧保持可达，又不至于让十行没排名的结果压过一条本机精确命中。
    ///
    /// 站方有两条路，两者的差别正是「今天上架的剧到底搜不搜得到」的全部原因：
    /// 搜索结果那条路按热度排，只有整个剧名才会命中；联想建议那条路按剧名排，半截词
    /// 就能命中——2026-10-24 实测《我刚穿越，校花竟是重生女帝》：结果那条路用它 22 页的
    /// 任何一页都找不到，而建议那条路对「我刚穿越」和「校花竟是重生女帝」都排第一。
    /// 见 `siteRows`。
    ///
    /// `type` 只在 `local` 真能分类它的剧时才收窄本地索引——见 `CatalogueIndex.labelled`。
    /// 它收窄不了站方：公开搜索页根本不接受分类参数。实践中这不是损失，因为站方永远
    /// 只贡献十行补位，而索引会回库里每一条命中。2026-10-19 在整库上实测（2400 部：
    /// 800 真人剧、1600 漫剧）：「都市」命中 1042 部其中 670 部是漫剧，所以不分档时，
    /// 一个题材搜索想要的东西大半被另一档混着。三条路线互不相交，切分本身是干净的。
    ///
    /// `CatalogPage.matchedCount` 记录有多少行真的提到了这个词。这不是锦上添花：
    /// 站方对每个查询都回十行、从不回空列表，所以「站内没有这部剧」只能客户端自己判——
    /// 见 `mentions`。
    func search(keyword: String, page: Int = 1, type: ContentType = .short, local: CatalogueIndex? = nil) throws -> CatalogPage {
        try requireSearch(keyword, page)
        // 站方的搜索接口只收 30 个字（2026-10-23 实测：超了回 400 invalid_query，
        // "Provide one non-empty search query of at most 30 characters"）。超长的话只能截。
        //
        // 截的是**问站方的那一句**，不是用户打的那一句：本机索引是我们自己的数据，没有这个
        // 限制。两侧各走各的路——本机这一侧认「剧名是这几个字的开头」（`CatalogueIndex` 的
        // loose），站方答回来的行按 `answers` 判是不是命中。
        let siteKeyword = String(keyword.prefix(Self.SITE_QUERY_LIMIT))
        let truncated = siteKeyword.count < keyword.count

        var fuzzy = false
        var localRows: [Series] = []
        if let local {
            let outcome = local.searchAllowingTypo(keyword, limit: Self.SEARCH_LOCAL_LIMIT, type: type, loose: truncated)
            fuzzy = outcome.relaxed
            localRows = outcome.rows
        }
        // 命中的总数要单独数一遍，不能从手上这份列表数出来。列表是给一页用的，总数是给
        // 「第 X/Y 页 · 共 N 部」用的，两者的口径必须一致——之前总数是列表长度，而列表被
        // 截断过，于是「都市」明明命中 1042 部却写成「共 400 部」，翻过 13 页之后剩下的
        // 600 多部再也走不到，翻页还会撞上一张「没有找到相关剧」的空白页。
        // 命中为零时走的是错字容错，那份列表才是用户看到的，所以总数就取它。
        let localTotal: Int
        if let local {
            localTotal = fuzzy ? localRows.count : local.count(keyword, type: type, loose: truncated)
        } else {
            localTotal = 0
        }

        // 站方只在第一页问。它的十行只是给索引没填满的那一页补位，所以在第二页再问一次，
        // 花掉一个请求换回来的全是已经并进来的行——而没有索引的时候，花掉一个请求什么也答不了。
        //
        // 取不到就算了，不能把整页拖下水：它只是补位，搜索的主体是本机索引。
        // 2026-10-22 实测站方把搜索页改成了纯前端渲染，这一路已经取不到了（首页/分类/榜单仍正常）。
        // 之前它一失败，整页就变成「暂时无法加载」，而本机索引里明明有上千条命中。
        //
        // 但「取不到」有两种，界面上不能都叫「暂时」：见 `ServerSearchProblem`。
        //
        // 站方有两条路：搜索结果（十条同类热门）和联想建议（按剧名找）。索引没答上来的时候
        // 两条都问——索引答不上来的时候，多半正是站上新剧还没被走查收进去的时候，
        // 而搜索结果那一条路对半截词是找不到它的（见 `siteRows`）。
        var serverProblem = ServerSearchProblem.none
        var serverRows: [Series] = []
        if page == 1 {
            do {
                serverRows = try siteRows(siteKeyword, askSuggestion: localRows.isEmpty)
            } catch {
                serverProblem = classifyServerFailure(error)
                serverRows = []
            }
        }

        // 分类过滤只在索引真能分类时才生效。索引里的每部剧都记着自己属于哪套目录，才谈得上
        // 「只看漫剧」；索引还欠着标签时（刚装上、或正在补建），硬过滤会把服务端的补位行全判成
        // 「不属于真人剧」而丢掉，搜什么都不出东西——一个看起来生效、实际把人全筛没了的开关，
        // 比没有这个开关更糟。所以这里退回不过滤，界面上另有交代。
        //
        // 索引里根本没有的那些行同样不能丢。站方搜索能搜到的剧，比本机走查得到的多：走查只覆盖
        // 三条分类目录共 2400 部，而《回到心跳开始时》在站方搜索里是第一行，在这 2400 部里一部
        // 都没有（2026-10-19 实测）。这类剧只有站方搜索这一条路，索引永远装不下它；把它按
        // 「不属于当前分类」筛掉，等于让这部剧从此搜不到——恰恰是过滤最不该做的事。
        // 索引判不出来的行一律留下：分类过滤只筛索引能分类的行，判不出来的就别替它下结论。
        let scoped: [Series]
        if let local, local.labelled {
            scoped = serverRows.filter { row in
                guard let route = local.routeOf(row.id) else { return true }
                return route.type == type
            }
        } else {
            scoped = serverRows
        }

        let known = Set(localRows.map { $0.id })
        let unseen = scoped.filter { !known.contains($0.id) }
        // 一条本机命中必须单独待着：搜「雾锁情迷」只找到一部剧，用站方的模糊行给它补满一页，
        // 会把九部不相干的剧埋到它下面。索引一条都没中找到时，那些行就是仅剩的东西，
        // 于是整份显示出来，标上「以下是同类推荐」。
        let filler: [Series]
        if localRows.isEmpty {
            filler = unseen
        } else {
            filler = unseen.filter { answers($0.title, keyword, truncated) }
        }

        let window: [Series]
        if localRows.isEmpty {
            if page > 1 {
                window = []
            } else {
                // 命中的排前面，同类推荐排后面。站方搜索结果那一条路给的是十条同类热门，
                // 而新剧常常只在联想建议那一行里——排在十条不相干的后面，就等于没有。
                let hits = scoped.filter { answers($0.title, keyword, truncated) }
                let hitIds = Set(hits.map { $0.id })
                window = hits + scoped.filter { !hitIds.contains($0.id) }
            }
        } else {
            let start = (page - 1) * Self.SEARCH_PAGE_SIZE
            var slice = Array(localRows.dropFirst(min(start, localRows.count)).prefix(Self.SEARCH_PAGE_SIZE))
            // 只有第一页会向站方借位置，所以翻页永远不会在两种排序之间漂移。
            if page == 1 && slice.count < Self.SEARCH_PAGE_SIZE {
                slice += filler.prefix(Self.SEARCH_PAGE_SIZE - slice.count)
            }
            window = slice
        }

        let hasMore = localTotal > page * Self.SEARCH_PAGE_SIZE
        // 本机命中就算数，哪怕这个词只在标签里——《雾锁情迷》带着「总裁」这个标签——
        // 否则分页条会在列着正好命中那些剧的同时宣称「站内没有《总裁》」。
        let matched = localTotal + filler.filter { answers($0.title, keyword, truncated) }.count
        // 翻页一共会走多少。站方补位只在第一页计入，因为只有第一页真的并了进去，
        // 这样数字不会随着用户翻页而变。
        let total = localTotal + (page == 1 ? filler.count : 0)

        var seen: Set<String> = []
        let items = window.filter { seen.insert($0.id).inserted }
        var result = CatalogPage(items: items, hasMore: hasMore)
        result.matchedCount = matched
        result.totalHits = total
        result.fuzzy = fuzzy
        result.serverProblem = serverProblem
        return result
    }

    /// 站方那一路的失败，是「等一等就好」还是「等不来」。
    ///
    /// 站方用 5xx 说「现在不行，过会儿再来」（实测约百分之一），用 4xx 说「这个查询我不接」——
    /// 后者是常驻的，等下去也不会变。形状变了（答了但读不懂）同样是常驻的：等不会把站方改回去。
    ///
    /// 所以：5xx 归「暂时」，4xx 和读不懂归「用不了」。网络错误（超时、断线）也是暂时的——
    /// 它跟 5xx 是同一种事。
    func classifyServerFailure(_ error: Error) -> ServerSearchProblem {
        if error is RepoJsonError { return .rejected }
        if let repo = error as? RepoError {
            switch repo {
            case .searchShapeChanged:
                return .rejected
            case .httpStatus(let code) where (400...499).contains(code):
                return .rejected
            default:
                return .unavailable
            }
        }
        return .unavailable
    }

    /// 站方搜索的十条补位行。
    ///
    /// 2026-10-22 实测：站方把 `/search/{关键词}` 改成了**纯前端渲染**——HTML 里不再有
    /// `_ROUTER_DATA` 数据块（三个不同关键词返回的页面字节完全相同），数据改由
    /// `/api/search/result?query=…` 下发。**参数名是 `query`，不是 `keyword`**（用 keyword
    /// 回的是 400，用 query 才回 200）。
    ///
    /// 字段形状和当年 SSR 那份一模一样（`searchList[].video_data.*`），所以解析照旧。
    /// 这个接口还能翻页（请求参数 `page`，响应里是 `pageNum`/`totalPages`/`hasMore`），
    /// 但 App 的搜索主体是本机索引，站方这一路仍然只问第一页——它只是补位。
    ///
    /// 这个接口只收 30 个字（`SITE_QUERY_LIMIT`），超了回 400。截断在 `search` 里做。
    func publicSearch(_ keyword: String) throws -> [Series] {
        let body = try text("\(site)/api/search/result?query=\(Signer.encodeValue(keyword))")
        guard let root = parseJSONObject(body), let rows = root.arr("searchList") else {
            throw RepoError.searchShapeChanged
        }
        return valid(rows.objects().map { card($0) })
    }

    /// 站方的两条路，合起来才是「新剧搜得到」的那一条路。
    ///
    /// 搜索结果那条路（`/api/search/result`）**只在用户打了完整剧名时才命中**：站方是模糊排序、
    /// 固定十条，同类的热门剧挤在前面。实测 2026-10-24：《我刚穿越，校花竟是重生女帝》（当天上架，
    /// 站方漫剧目录第 15 页）用完整剧名查是**第一行**，用「我刚穿越」或「校花竟是重生女帝」查，
    /// **翻完 22 页（220 行）也不出现**。新剧还没进本机索引时，这条路等于没有。
    ///
    /// 联想建议那条路（`/api/search/suggestion/`）是**按剧名**排的，半截词就够得着：同样这两个
    /// 半截词，它都把这部剧排在**第一行**（同一天实测）。新剧还没进本机索引时，这是唯一一条
    /// 能找到它的路——而本机索引要等走查目录才收得到，站上新到目录里得再等一天。
    ///
    /// 只在索引没答上来的时候问它：索引答上来了，页面上已经有三十条本机索引的结果，
    /// 再多问一次只是多一个请求；索引答不上来，正是「站上新剧还没收录」的时候。
    ///
    /// 两条路各坏各的：只坏一条的时候，手上还有站方的行，说「站方不可用」就是把有的东西说成没有。
    /// 两条都空才算站方没答上来。
    func siteRows(_ keyword: String, askSuggestion: Bool) throws -> [Series] {
        var rows: [Series] = []
        var failure: Error?
        // 「答了」和「答回几行」是两件事：站方对一个没有的剧回一个空列表，那是答案，不是故障。
        var answered = false
        do {
            rows += try publicSearch(keyword)
            answered = true
        } catch {
            failure = error
        }
        if askSuggestion {
            do {
                rows += try suggestionSearch(keyword)
                answered = true
            } catch {
                if failure == nil { failure = error }
            }
        }
        if !answered, let failure { throw failure }
        var seen: Set<String> = []
        return rows.filter { seen.insert($0.id).inserted }
    }

    /// 站方的联想建议：比搜索结果更会找新剧的那一条路。
    ///
    /// 建议里的行分好几种，只一种能进列表：
    /// - `short_play_name` 且 video_data 齐全——剧名、id、集数、封面都在，能直接用。
    /// - `title` 型的行，id 藏在 `keyword` 里，但那是**另一部剧**的 id，收进来就是个笃定的错答案。
    /// - `common_query` / `category` / `short_play_actor` 型的行根本没有剧。
    ///
    /// video_data 空着的 `short_play_name` 行同样不能要：实测「我刚穿越，校花竟是重生女帝第二季」
    /// （id 7699791879176473662）的详情页回 **404**，收进来就是一部点开就报错的剧——站方给同一部剧
    /// 的两个条目里，有一个是死的（见 docs/research/2026-10-23-hongguo-search-api.md）。
    func suggestionSearch(_ keyword: String) throws -> [Series] {
        let body = try text("\(site)/api/search/suggestion/?query=\(Signer.encodeValue(keyword))")
        guard let root = parseJSONObject(body), let rows = root.arr("suggestionList") else {
            throw RepoError.searchShapeChanged
        }
        let picked = rows.objects()
            .filter { $0.str("word_type") == "short_play_name" }
            .filter { ($0.obj("video_data")?.int("episode_cnt", 0) ?? 0) > 0 }
        return valid(picked.map { card($0) })
    }

    // MARK: - 详情

    /// 一部剧的详情：卡片 + 全部分集 id。
    ///
    /// 2026-11-27 实测：官网详情页把 `vid_list` 改成了仅 5 条的混淆串（`v1_...`），
    /// 不再下发全集纯数字 id。回落站方 App 目录接口拿全量纯数字 item_id。
    func detail(id: String) throws -> Detail {
        guard isNumericId(id) else { throw RepoError.message("剧集 id 无效") }
        let root = try router("\(site)/detail?series_id=\(id)")
        guard let o = root.obj("detail_page")?.obj("seriesDetail") else {
            throw RepoError.message("剧集详情暂不可用")
        }
        let raw = o.arr("vid_list")
        let webEpisodes: [String] = (raw ?? []).map { jsonValueString($0) ?? "" }
        let episodes: [String]
        if !webEpisodes.isEmpty,
           webEpisodes.allSatisfy({ isNumericId($0) }),
           Set(webEpisodes).count == webEpisodes.count {
            episodes = webEpisodes
        } else {
            guard let fallback = try directoryEpisodes(id) else {
                throw RepoError.message("分集数据异常")
            }
            episodes = fallback
        }
        let base = card(o)
        // Kotlin 是 `card(o).copy(id = id)`；Swift 的 Series.id 是 let，所以重建一个。
        let series = Series(id: id, title: base.title, cover: base.cover,
                            description: base.description, badge: base.badge, tags: base.tags)
        return Detail(series: series, episodes: episodes)
    }

    /// 走站方 App 目录接口 `/reading/bookapi/directory/all_items/v/` 取全量纯数字分集 id。
    ///
    /// 先试 v4 签名（免设备注册，不消耗发号配额）；空答或失败再退到 v5 签名（复用已注册身份）。
    func directoryEpisodes(_ bookId: String) throws -> [String]? {
        let hosts = PlaybackProfiles.active.v5.tabGate.hosts
        for host in hosts {
            var body = ""
            do {
                body = try directoryItemsV4(host, bookId)
            } catch {
                if isCancellation(error) { throw error }
                body = ""
            }
            if let ids = parseDirectoryEpisodes(body) { return ids }
        }
        let identity: PlaybackIdentity
        do {
            identity = try playbackIdentity()
        } catch {
            if isCancellation(error) { throw error }
            return nil
        }
        for host in hosts {
            var body = ""
            do {
                body = try addressLookup { client in
                    try V5Playback.directoryItems(client: client, identity: identity,
                                                  bookId: bookId, now: self.clock(), host: host)
                }
            } catch {
                if isCancellation(error) { throw error }
                body = ""
            }
            if let ids = parseDirectoryEpisodes(body) { return ids }
        }
        return nil
    }

    /// 目录接口的 v4 签名形态（免注册）。
    func directoryItemsV4(_ host: String, _ bookId: String) throws -> String {
        var dev = VendorConstants.newDevice()
        dev["book_id"] = bookId
        dev["need_version"] = "true"
        let signed = signer.sign("https://\(host)/reading/bookapi/directory/all_items/v/", dev, body: nil)
        return try addressLookup { client in
            let response = try client.send("GET", signed.url, headers: signed.headers,
                                           timeout: Self.ADDRESS_CALL_TIMEOUT)
            if !response.isSuccessful { throw RepoError.httpStatus(response.status) }
            return String(decoding: response.data, as: UTF8.self)
        }
    }

    /// 目录回答里的 `item_data_list`。任何一条不是纯数字就整份作废（跟 Kotlin 一样）。
    func parseDirectoryEpisodes(_ text: String) -> [String]? {
        if profileIsBlank(text) { return nil }
        guard let root = parseJSONObject(text) else { return nil }
        let hasCode = root.has("code") || root.has("Code")
        if hasCode {
            let code = root.has("code") ? root.int("code", -1) : root.int("Code", -1)
            if code != 0 { return nil }
        } else if root.str("message").lowercased() != "success" {
            return nil
        }
        guard let list = root.obj("data")?.arr("item_data_list"), !list.isEmpty else { return nil }
        var ids: Set<String> = []
        var order: [String] = []
        for item in list {
            guard let row = item as? JSONObj else { return nil }
            let itemId = row.str("item_id")
            if !isNumericId(itemId) { return nil }
            if ids.insert(itemId).inserted { order.append(itemId) }
        }
        return order.isEmpty ? nil : order
    }

    // MARK: - 分季

    /// 找同一部剧的其它季。
    ///
    /// App 有「系列剧」这个 tab，但没有任何服务端接口暴露这层关系：每一条 `/novel/series/`
    /// 和 `/novel/bookapi/series_*` 路径都回 404（用 `video_model/v1/` 做过对照请求），
    /// 公开详情页没有 series 字段，参考 APK 的 DEX 里连 `season`/`sub_series` 这个串都没有。
    /// 每一季就是它自己的 `series_id`，只是标题里带着季号标记。
    ///
    /// 所以只能用手上剩下的数据把关系捞回来：搜基础标题，留下归一化之后落在同一个基础上的。
    /// 这是故意保守的——「变废为宝…」和「捡废为宝…」是两部不同的剧，都各自有第二季，
    /// 模糊匹配会把它们错并成一部，所以去掉标记之后标题必须完全相同。
    ///
    /// 只返回当前这部剧的兄弟姐妹；它从不因为空而抛错，因为只有一季才是常态，
    /// 不该把这个常态变成一次报错。
    ///
    /// - Note: 签名带 `throws` 只为与调用方约定一致；实现与 Kotlin 一样**从不抛**——
    ///   搜索失败时返回空列表，而不是让界面上的「系列剧」变成一条报错。
    func seasons(series: Series) throws -> [SeasonEntry] {
        if !isNumericId(series.id) { return [] }
        let base = seriesBaseTitle(series.title)
        if profileIsBlank(base) { return [] }
        let rows: [Series]
        do {
            rows = try search(keyword: base, page: 1).items
        } catch {
            return []
        }
        var found: [(order: Int, entry: SeasonEntry)] = []
        for (order, row) in rows.enumerated() {
            if seriesBaseTitle(row.title) != base { continue }
            let number = seasonNumber(row.title) ?? 1   // 无季号者即第一季
            found.append((order: order, entry: SeasonEntry(series: row, season: number)))
        }
        var seen: Set<String> = []
        let unique = found.filter { seen.insert($0.entry.series.id).inserted }
        // Kotlin 的 sortedBy 稳定；Swift 的不稳定，所以把原下标带上。
        return unique.sorted { lhs, rhs in
            if lhs.entry.season != rhs.entry.season { return lhs.entry.season < rhs.entry.season }
            return lhs.order < rhs.order
        }.map { $0.entry }
    }

    // MARK: - 参数校验

    /// Kotlin 的 `require(page in 1..100)`。
    private func requirePage(_ page: Int) throws {
        if !(1...100).contains(page) { throw RepoError.message("页码无效") }
    }

    /// Kotlin 的 `require(keyword.isNotBlank() && keyword.length<=80 && page in 1..100)`。
    private func requireSearch(_ keyword: String, _ page: Int) throws {
        if profileIsBlank(keyword) { throw RepoError.message("搜索关键词不能为空") }
        if keyword.count > 80 { throw RepoError.message("搜索关键词过长") }
        if !(1...100).contains(page) { throw RepoError.message("页码无效") }
    }
}

// MARK: - 常量（对照 Kotlin 的 companion object）

extension ContentRepository {

    /// 一块榜最多翻几页。
    ///
    /// 站方给每块榜发五页，第六页回 404——2026-10-19 在四块榜上都测过。
    /// 这个上限是安全网而不是已知数字：一块突然长起来的榜不能变成走不完的圈。
    static let MAX_RANK_PAGES = 50

    /// 一屏搜索结果，对上列表渲染的 30 行。
    static let SEARCH_PAGE_SIZE = 30

    /// 站方搜索接口最多收几个字。
    ///
    /// 2026-10-23 对线上接口实测：更长的查询回
    /// `400 {"code":"invalid_query","message":"Provide one non-empty search query of at most
    /// 30 characters."}`——那是拒绝，不是故障，等下去也不会消失。所以长词要在发出去之前切短，
    /// 而且切短这件事要交代：用户打了四十个字，站方被问了三十个。
    static let SITE_QUERY_LIMIT = 30

    /// 一次搜索留多少条本机命中。
    ///
    /// 站方一共 2400 部剧，这是任何索引都到不了的上限；它在这里是为了让将来某份索引
    /// 不至于让一次按键交回一份无界的列表。
    ///
    /// 它**不**约束工作量：`CatalogueIndex.search` 会先把所有命中排完序再取，
    /// 所以更小的上限花的时间完全一样，只会多做一件事——把库里其余的部分藏起来。
    /// 页计数和「共 N 部」那一行于是从剩下的东西算出来，两个数字都会低报，
    /// 而超过上限的那些页，在一次明显有更多命中量的搜索里翻出来是空的。
    static let SEARCH_LOCAL_LIMIT = 5000

    /// 一页正文的上限（Kotlin 是 16 MiB）。
    static let MAX_BODY_BYTES = 16 * 1024 * 1024

    /// 从站方 HTML 里抠出 `_ROUTER_DATA` 那个 JSON 对象。
    ///
    /// 站方的页把 SSR 数据塞进一个 script 里的 JSON 字面量，前后还有别的脚本；
    /// 这里按括号配对（并跳过字符串里的引号与转义）找到那个对象的右边。
    static func extractRouter(_ html: String) throws -> JSONObj {
        let bytes = Array(html.utf8)
        guard let marker = findBytes(bytes, Array("_ROUTER_DATA".utf8)) else {
            throw RepoError.message("页面没有内容数据")
        }
        let openBrace = UInt8(ascii: "{")
        var first = -1
        var index = marker
        while index < bytes.count {
            if bytes[index] == openBrace {
                first = index
                break
            }
            index += 1
        }
        if first < 0 { throw RepoError.message("页面数据格式错误") }

        let quote = UInt8(ascii: "\"")
        let backslash = UInt8(ascii: "\\")
        let openBracket = UInt8(ascii: "[")
        let closeBrace = UInt8(ascii: "}")
        let closeBracket = UInt8(ascii: "]")
        var depth = 0
        var quoted = false
        var escaped = false
        var cursor = first
        while cursor < bytes.count {
            let ch = bytes[cursor]
            if quoted {
                if escaped {
                    escaped = false
                } else if ch == backslash {
                    escaped = true
                } else if ch == quote {
                    quoted = false
                }
                cursor += 1
                continue
            }
            if ch == quote {
                quoted = true
            } else if ch == openBrace || ch == openBracket {
                depth += 1
            } else if ch == closeBrace || ch == closeBracket {
                depth -= 1
                if depth == 0 {
                    let json = String(decoding: bytes[first...cursor], as: UTF8.self)
                    guard let object = parseJSONObject(json) else {
                        throw RepoError.message("页面数据格式错误")
                    }
                    return object
                }
            }
            cursor += 1
        }
        throw RepoError.message("页面数据不完整")
    }

    /// "1080P" / "1920x1080" / "720" -> 高度。
    ///
    /// 先认 2160/1440/1080/720/576/540/480/360 里出现的那一个，再认宽度写法，最后才当数字解析。
    static func qualityNumber(_ value: String) -> Int {
        if let hit = firstRegexMatch(value, "2160|1440|1080|720|576|540|480|360"), let number = Int(hit) {
            return number
        }
        switch value {
        case "1920": return 1080
        case "1280": return 720
        case "1024": return 576
        case "854": return 480
        case "640": return 360
        default: return Int(value) ?? 0
        }
    }
}

// MARK: - 小工具

/// 在字节里找第一次出现的位置（朴素搜索，够用于 HTML 里的 marker）。
func findBytes(_ haystack: [UInt8], _ needle: [UInt8]) -> Int? {
    if needle.isEmpty { return 0 }
    if haystack.count < needle.count { return nil }
    let last = haystack.count - needle.count
    var index = 0
    while index <= last {
        if haystack[index] == needle[0] {
            var matched = true
            var offset = 1
            while offset < needle.count {
                if haystack[index + offset] != needle[offset] {
                    matched = false
                    break
                }
                offset += 1
            }
            if matched { return index }
        }
        index += 1
    }
    return nil
}

/// 正则的第一次命中（有捕获组就取第一组，没有就取整段）。
func firstRegexMatch(_ text: String, _ pattern: String) -> String? {
    guard let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
          let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else {
        return nil
    }
    let index = match.numberOfRanges > 1 ? 1 : 0
    guard let range = Range(match.range(at: index), in: text) else { return nil }
    return String(text[range])
}

/// 真实时钟（Kotlin 的 `System.currentTimeMillis()`）。
func currentTimeMillis() -> Int64 {
    Int64((Date().timeIntervalSince1970 * 1000).rounded())
}
