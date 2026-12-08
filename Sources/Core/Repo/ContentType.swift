// SPDX-License-Identifier: GPL-3.0-only
//
// 逐行对照 core/ContentType.kt。
//
// 两个货架（用户挑的）与三条路线（站方自己的目录）。老 `?tab=` 只是两值别名：
// `tab=1` 与 `/category/real-drama` 逐页一致，其余值（含 `tab=2`/`tab=9`）一律回漫剧
// 或者干脆退回 `tab=1`——实测 `tab=0..15` 只有两套不同列表（800 部 / 74 部）。
// 命名路线才是真正的独立目录，两两重叠为零，新剧正是从这里才找得到（它们在
// `comic-drama`，而 `?tab=1` 永远到不了那里）。
//
// `ai-drama` 是另外 800 部漫剧而不是第三个货架，所以折进漫剧（多走一页目录，
// 多 800 部可搜）。站方的第四条路线 `/category/comic`（漫画，74 部）永不展示：
// 它的 `vid_list` 是漫画章节、id 段不同（711… 对 768…/769…），签名播放接口对
// 试过的八部一律 HTTP 500。
//
// `Route.categorySlug` 是每条路线唯一不同的东西，解析器、分页形状
//（`pagination.totalPages`）、详情/播放链三者共用。
//
import Foundation

/// 用户能挑的两个货架，以及站方用来提供它们的路线。
enum ContentType: String, CaseIterable {
    case short = "short"
    case comic = "comic"

    /// Kotlin 的 `storedValue`（写进备份/索引的就是这个）。
    var storedValue: String { rawValue }

    var label: String {
        switch self {
        case .short: return "真人剧"
        case .comic: return "漫剧"
        }
    }

    /// 这一档对应哪几条路线，顺序照站方列的来。
    var routes: [Route] { Route.allCases.filter { $0.type == self } }

    /// 旧版本写过、这一版不再提供的分类值（"ai" 现在就是漫剧的一部分）。
    static let retiredStoredValues: Set<String> = ["ai"]

    /// 未知值退到 fallback，而不是报错。
    ///
    /// 这里以前是硬查找，恢复备份时遇到已删掉的分类就抛「内容类型无效」，
    /// 于是一份好好的备份看起来像坏文件，整次导入被拒。旧偏好不是坏数据——
    /// 备份的其余部分照样校验——所以类型降级，收藏/历史/进度都回来。
    ///
    /// "ai" 落在这里，而它现在就是漫剧：那个值当年是独立的 AI 分类，
    /// 那些剧如今属于漫剧，所以退回漫剧正是用户的意思。
    static func fromStored(_ value: String?, fallback: ContentType = .comic) -> ContentType {
        guard let value, let hit = ContentType(rawValue: value) else { return fallback }
        return hit
    }
}

/// 站方的一条货架，以及为它作答的那一档。
///
/// id 命名空间是路线自己的，并且故意复用老的按档游标（"short"、"comic"），
/// 这样在 AI 剧折进来之前写下的索引仍然保住书签：已经走完的两条照旧算走完，
/// 只剩 `ai-drama` 要补。
///
/// `rankKey` 是站方自己对这条路线热榜的称呼。它跟 `categorySlug` 不是同一个串，
/// 也没法从它推出来——站方把 `/category/real-drama` 的榜叫 "real"、
/// `/category/comic-drama` 的叫 "comic"、`/category/ai-drama` 的叫 "ai"——
/// 所以这里写死，不在请求时猜。
enum Route: String, CaseIterable {
    case realDrama = "short"
    case comicDrama = "comic"
    case aiDrama = "ai"

    /// Kotlin 的 `storedValue`。注意它跟 `categorySlug` 不是一回事。
    var storedValue: String { rawValue }

    var label: String {
        switch self {
        case .realDrama: return "真人剧"
        case .comicDrama: return "漫剧"
        case .aiDrama: return "AI剧"
        }
    }

    var categorySlug: String {
        switch self {
        case .realDrama: return "real-drama"
        case .comicDrama: return "comic-drama"
        case .aiDrama: return "ai-drama"
        }
    }

    /// 站方对这条路线热榜的称呼。
    var rankKey: String {
        switch self {
        case .realDrama: return "real"
        case .comicDrama: return "comic"
        case .aiDrama: return "ai"
        }
    }

    var type: ContentType {
        switch self {
        case .realDrama: return .short
        case .comicDrama, .aiDrama: return .comic
        }
    }

    /// 这条路线热榜所在的路径。
    var rankPath: String { "hot-\(categorySlug)" }

    /// 存储 id 指向的路线；这一版删掉的路线返回 nil。
    static func fromStored(_ value: String?) -> Route? {
        guard let value else { return nil }
        return Route(rawValue: value)
    }
}
