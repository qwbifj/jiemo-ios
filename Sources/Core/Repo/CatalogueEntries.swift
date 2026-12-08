// SPDX-License-Identifier: GPL-3.0-only
//
// 逐行对照 core/CatalogueEntries.kt。
//
// 走查已经收下的剧集，每部带着它来自哪条路线。
//
// 合并按 id 来，这正是这个类的全部意义。
//
// 走查会把看到的每一部都当作「新的」，因为它不记得上一趟——而且它也不能记得：
// 重走查正是「在路线被打标签之前写下的索引」补上标签的办法，已经收下的剧也必须再回来
// 一次，标签才贴得上。所以把走查返回的东西**追加**到已有库上，每重走一趟库就翻一倍：
// 2400 部变 4800 行，屏幕上的数字说 4800，索引写出去时带一个没有读者会接受的计数
//（`rows.length() in 1..4000`），于是下一次启动读到一个读不了的文件，整个库被扔掉。
//
// 替换而不是追加，同时保住三件事：计数是不同剧集的数目、落盘的仍是一部一行、
// 第二趟学到的标签替换第一趟缺的那份。
//
// 插入顺序就是走查自己的顺序，替换不改变它，所以目录保住站方的排名——
// 搜索结果的同分排序正是按它裁决的。
//
import Foundation

final class CatalogueEntries {

    /// id -> 剧集。Swift 的 Dictionary 没有插入顺序，所以另存一条键序来对齐
    /// Kotlin 的 LinkedHashMap。
    private var order: [String: Series] = [:]
    private var sequence: [String] = []
    private var labels: [String: Route?] = [:]

    init(entries: [Series] = [], routes: [Route?] = []) {
        for (position, series) in entries.enumerated() {
            if order[series.id] == nil { sequence.append(series.id) }
            order[series.id] = series
            labels[series.id] = position < routes.count ? routes[position] : nil
        }
    }

    /// 把走查刚返回的东西记下来，记在 `route` 名下。
    ///
    /// 已经收下的剧是替换而不是再加一份。替换用的是刚下线的那个版本，
    /// 所以标题、封面，以及——这件事的意义所在——它是在哪条路线上找到的，都是最新的。
    func add(_ fresh: [Series], route: Route?) {
        for series in fresh {
            if order[series.id] == nil { sequence.append(series.id) }
            order[series.id] = series
            labels[series.id] = route
        }
    }

    /// 收下了多少部不同的剧。
    var size: Int { order.count }

    /// 剧集，按第一次看到的先后。
    var entries: [Series] { sequence.compactMap { order[$0] } }

    /// 每部剧来自哪条路线，与 `entries` 平行；从没记过的位置是 nil。
    var routes: [Route?] { sequence.map { labels[$0] ?? nil } }
}
