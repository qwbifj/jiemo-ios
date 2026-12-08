// SPDX-License-Identifier: GPL-3.0-only
//
// 逐行对照 core/CatalogSnapshot.kt。
//
// 首页那一页的落盘形态。**只有**第一页的元数据；签名播放地址和账号数据永不落盘。
//
import Foundation

/// 首屏缓存：下次启动先把上次那一页画出来，再去请求。
enum CatalogSnapshot {

    /// 七天。首页是站方每天在变的东西，再旧就不值得拿出来顶一阵了。
    private static let MAX_AGE: Int64 = 7 * 24 * 60 * 60 * 1000

    /// 只留 30 条，简介截到 1500 字。
    static func encode(items: [Series], hasMore: Bool, now: Int64) -> String {
        let rows: [JSONObj] = items.prefix(30).map { series in
            var copy = series
            copy.description = String(series.description.prefix(1500))
            return copy.toJson()
        }
        let root: JSONObj = [
            "savedAt": now,
            "hasMore": hasMore,
            "items": rows,
        ]
        return jsonEncode(root)
    }

    /// 任何读不了、过期、为空的东西都返回 nil——缓存丢了就丢了，不值得为它失败。
    static func decode(_ value: String, now: Int64) -> CatalogPage? {
        if value.count > 200_000 { return nil }
        guard let root = parseJSONObject(value) else { return nil }
        guard let savedAt = jsonRequiredInt64(root, "savedAt") else { return nil }
        let age = now - savedAt
        if age < 0 || age > MAX_AGE { return nil }
        guard let rows = root.arr("items") else { return nil }
        if rows.count < 1 || rows.count > 30 { return nil }
        var items: [Series] = []
        for row in rows {
            guard let object = row as? JSONObj else { return nil }
            items.append(Series.fromJson(object))
        }
        for series in items {
            if !isNumericId(series.id) || profileIsBlank(series.title) { return nil }
        }
        var seen: Set<String> = []
        let unique = items.filter { seen.insert($0.id).inserted }
        return CatalogPage(items: unique, hasMore: root.bool("hasMore"))
    }
}
