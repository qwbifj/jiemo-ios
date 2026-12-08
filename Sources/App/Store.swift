// SPDX-License-Identifier: GPL-3.0-only
//
// 本地存储：对照 Android 的 Store.kt（SharedPreferences 文件名 jiemo）。
// 读取全部走软转换：覆盖安装时旧键类型不同也不能崩。
//
import Foundation

final class Store {
    static let shared = Store()

    private let defaults = UserDefaults.standard

    // MARK: - 安全读写

    private func bool(_ key: String, _ fallback: Bool = false) -> Bool {
        if let n = defaults.object(forKey: key) as? NSNumber { return n.boolValue }
        if let s = defaults.object(forKey: key) as? String { return s == "true" || s == "1" }
        return fallback
    }

    private func string(_ key: String, _ fallback: String = "") -> String {
        guard let value = defaults.object(forKey: key) else { return fallback }
        if let s = value as? String { return s }
        if let n = value as? NSNumber { return n.stringValue }
        return fallback
    }

    private func int(_ key: String, _ fallback: Int = 0) -> Int {
        if let n = defaults.object(forKey: key) as? NSNumber { return n.intValue }
        if let s = defaults.object(forKey: key) as? String, let n = Int(s) { return n }
        return fallback
    }

    private func int64(_ key: String, _ fallback: Int64 = 0) -> Int64 {
        if let n = defaults.object(forKey: key) as? NSNumber { return n.int64Value }
        if let s = defaults.object(forKey: key) as? String, let n = Int64(s) { return n }
        return fallback
    }

    private func double(_ key: String, _ fallback: Double = 0) -> Double {
        if let n = defaults.object(forKey: key) as? NSNumber { return n.doubleValue }
        if let s = defaults.object(forKey: key) as? String, let n = Double(s) { return n }
        return fallback
    }

    // MARK: - 收藏

    func isFavorite(_ id: String) -> Bool { bool("fav_\(id)") }

    func setFavorite(_ id: String, _ on: Bool, title: String = "", cover: String = "") {
        defaults.set(on, forKey: "fav_\(id)")
        if on {
            defaults.set(title, forKey: "name_\(id)")
            defaults.set(cover, forKey: "cover_\(id)")
        }
    }

    var favoriteIds: [String] {
        favoriteIds(limit: 18)
    }

    func favoriteIds(limit: Int) -> [String] {
        defaults.dictionaryRepresentation().keys
            .filter { $0.hasPrefix("fav_") && bool($0) }
            .map { String($0.dropFirst(4)) }
            .sorted { int64("hist_\($0)") > int64("hist_\($1)") }
            .prefix(limit)
            .map { $0 }
    }

    func favoriteName(_ id: String) -> String { string("name_\(id)") }
    func favoriteCover(_ id: String) -> String { string("cover_\(id)") }

    // MARK: - 历史与进度

    /// 全局续播点：仅当上次看的就是这部剧时才有效
    func resumeSeconds(_ id: String) -> Double {
        guard string("last_id") == id else { return 0 }
        return double("last_sec")
    }

    func resumeEpisode(_ id: String) -> Int {
        guard string("last_id") == id else { return 0 }
        return int("last_ep")
    }

    /// 每集自己的断点
    func episodeSeconds(_ id: String, _ ep: Int) -> Double {
        double("epsec_\(id)_\(ep)")
    }

    func saveProgress(series: Series, ep: Int, sec: Double, cover: String = "") {
        guard sec > 0 else { return }
        let id = series.id
        defaults.set(id, forKey: "last_id")
        defaults.set(ep, forKey: "last_ep")
        defaults.set(sec, forKey: "last_sec")
        defaults.set(Int(Date().timeIntervalSince1970), forKey: "hist_\(id)")
        defaults.set(series.title, forKey: "hist_name_\(id)")
        defaults.set(ep, forKey: "hist_ep_\(id)")
        defaults.set(sec, forKey: "epsec_\(id)_\(ep)")
        if !cover.isEmpty { defaults.set(cover, forKey: "cover_\(id)") }
    }

    func clearEpisodeSeconds(_ id: String, _ ep: Int) {
        defaults.removeObject(forKey: "epsec_\(id)_\(ep)")
    }

    func historyIds(limit: Int = 18) -> [String] {
        defaults.dictionaryRepresentation().keys
            .filter { $0.hasPrefix("hist_") && !$0.hasPrefix("hist_name_") && !$0.hasPrefix("hist_ep_") }
            .map { String($0.dropFirst(5)) }
            .filter { int64("hist_\($0)") > 0 }
            .sorted { int64("hist_\($0)") > int64("hist_\($1)") }
            .prefix(limit)
            .map { $0 }
    }

    func historyTitle(_ id: String) -> String { string("hist_name_\(id)") }
    func historyEpisode(_ id: String) -> Int { int("hist_ep_\(id)") }
    func historyCover(_ id: String) -> String { string("cover_\(id)") }

    // MARK: - 预约（下一季）

    func isReserved(_ id: String) -> Bool { bool("reserve_\(id)") }

    func reserve(_ id: String, title: String, cover: String, season: Int) {
        defaults.set(true, forKey: "reserve_\(id)")
        defaults.set(title, forKey: "reserve_name_\(id)")
        defaults.set(cover, forKey: "reserve_cover_\(id)")
        defaults.set(season, forKey: "reserve_season_\(id)")
        defaults.set(Date().timeIntervalSince1970, forKey: "reserve_at_\(id)")
    }

    func unreserve(_ id: String) {
        for key in ["reserve_\(id)", "reserve_name_\(id)", "reserve_cover_\(id)",
                    "reserve_season_\(id)", "reserve_at_\(id)"] {
            defaults.removeObject(forKey: key)
        }
    }

    func reservedSeason(_ id: String) -> Int { int("reserve_season_\(id)") }
    func reservedName(_ id: String) -> String { string("reserve_name_\(id)") }
    func reservedCover(_ id: String) -> String { string("reserve_cover_\(id)") }

    var reservedIds: [String] {
        defaults.dictionaryRepresentation().keys
            .filter { $0.hasPrefix("reserve_") && !$0.hasPrefix("reserve_name_") && !$0.hasPrefix("reserve_cover_")
                && !$0.hasPrefix("reserve_season_") && !$0.hasPrefix("reserve_at_") && !$0.hasPrefix("reserve_check") }
            .map { String($0.dropFirst("reserve_".count)) }
            .filter { bool("reserve_\($0)") }
            .sorted { double("reserve_at_\($0)") > double("reserve_at_\($1)") }
    }

    /// 预约更新检查的节流时间戳（6 小时）
    var reserveCheckedAt: Double {
        get { double("reserve_check_at") }
        set { defaults.set(newValue, forKey: "reserve_check_at") }
    }
    // MARK: - 播放偏好

    var quality: Int {
        get {
            let value = int("quality", 1080)
            return value > 0 ? value : 1080
        }
        set { defaults.set(newValue, forKey: "quality") }
    }

    var speed: Double {
        get {
            let value = double("speed", 1)
            return value > 0 ? value : 1
        }
        set { defaults.set(newValue, forKey: "speed") }
    }

    var autoNext: Bool {
        get { bool("autonext", true) }
        set { defaults.set(newValue, forKey: "autonext") }
    }

    var fillScreen: Bool {
        get { bool("fillscreen", false) }
        set { defaults.set(newValue, forKey: "fillscreen") }
    }

    // MARK: - 搜索历史（换行分隔，最多 20 条，新的在前）

    var searchHistory: [String] {
        string("search_history").split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    }

    func addSearch(_ keyword: String) {
        let word = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty else { return }
        var list = searchHistory.filter { $0 != word }
        list.insert(word, at: 0)
        if list.count > 20 { list = Array(list.prefix(20)) }
        defaults.set(list.joined(separator: "\n"), forKey: "search_history")
    }

    func removeSearch(_ keyword: String) {
        let list = searchHistory.filter { $0 != keyword }
        defaults.set(list.joined(separator: "\n"), forKey: "search_history")
    }

    func clearSearchHistory() {
        defaults.removeObject(forKey: "search_history")
    }
}
