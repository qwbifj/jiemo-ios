// SPDX-License-Identifier: GPL-3.0-only
//
// 数据模型：对照 core/ContentRepository.kt 里的 data class / 异常。
//
import Foundation

struct Series: Identifiable, Equatable {
    let id: String
    let title: String
    var cover: String
    var description: String
    var badge: String
    var tags: String

    init(id: String, title: String, cover: String = "", description: String = "",
         badge: String = "", tags: String = "") {
        self.id = id
        self.title = title
        self.cover = cover
        self.description = description
        self.badge = badge
        self.tags = tags
    }

    func toJson() -> JSONObj {
        [
            "id": id,
            "title": title,
            "cover": cover,
            "description": description,
            "badge": badge,
            "tags": tags,
        ]
    }

    static func fromJson(_ o: JSONObj) -> Series {
        Series(
            id: o.str("id"),
            title: o.str("title"),
            cover: o.str("cover"),
            description: o.str("description"),
            badge: o.str("badge"),
            tags: o.str("tags")
        )
    }
}

struct Detail {
    let series: Series
    let episodes: [String]
}

/// 多季剧的一季
struct SeasonEntry {
    let series: Series
    let season: Int
}

enum ServerSearchProblem {
    case none
    case unavailable
    case rejected
}

struct RankPosition {
    let rank: Int?
    let heat: String
}

struct HotRanking {
    let positions: [String: RankPosition]
    let totalPages: Int
    let updatedText: String
}

struct CatalogPage {
    let items: [Series]
    let hasMore: Bool
    var ranking: HotRanking? = nil
    var matchedCount: Int? = nil
    var totalHits: Int? = nil
    var fuzzy: Bool = false
    var totalPages: Int? = nil
    var serverProblem: ServerSearchProblem = .none

    var serverFailed: Bool { serverProblem != .none }
}

/// 站方的错误分类，和 Kotlin 端的异常一一对应
enum RepoError: LocalizedError {
    case badUrl(String)
    case badResponse
    case httpStatus(Int)
    case emptySignedAnswer
    case publicPageHasNoEpisode
    case registrationUnavailable(retryAfterMs: Int64, reason: String)
    case sampleClip(sampleMs: Int64)
    case addressLookup(timedOut: Bool, message: String)
    case searchSessionExpired
    case searchShapeChanged
    case message(String)

    var errorDescription: String? {
        switch self {
        case .badUrl: return "请求地址无效"
        case .badResponse: return "网络响应无效"
        case .httpStatus(let code): return "内容请求失败（HTTP \(code)）"
        case .emptySignedAnswer: return "播放接口返回空内容"
        case .publicPageHasNoEpisode: return "该来源每部剧只提供前 3 集，本集暂无资源"
        case .registrationUnavailable(_, let reason):
            return reason.isEmpty ? "播放设备注册未成功，请稍后重试" : reason
        case .sampleClip(let ms): return "只取到 \(ms / 1000) 秒试看片段，不是完整剧集"
        case .addressLookup(let timedOut, let message):
            return message.isEmpty ? (timedOut ? "获取播放地址超时" : "获取播放地址失败") : message
        case .searchSessionExpired: return "搜索结果已过期，请从第 1 页重新搜索"
        case .searchShapeChanged: return "搜索数据结构已变化"
        case .message(let text): return text
        }
    }
}
