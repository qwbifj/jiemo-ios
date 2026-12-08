// SPDX-License-Identifier: GPL-3.0-only
//
// 热榜解析探针：拿线上保存下来的一页 HTML，看 HotRank.parse 能不能解析出来。
// 用法: hot-probe <rank.html>
//
import Foundation

func log(_ message: String) {
    print(message)
    fflush(stdout)
}

let arguments = CommandLine.arguments
guard arguments.count > 1 else {
    log("用法: hot-probe <rank.html>")
    exit(2)
}
guard let html = try? String(contentsOfFile: arguments[1], encoding: .utf8) else {
    log("读不到文件")
    exit(2)
}
log("html length=\(html.count)")

// 先看看 _ROUTER_DATA 与 article 标签计数
log("article 出现次数=\(html.components(separatedBy: "<article").count - 1)")
log("rank-title 出现次数=\(html.components(separatedBy: "rank-title-").count - 1)")
if let range = html.range(of: "rank_hot-real-drama") {
    let tail = String(html[range.lowerBound...].prefix(80))
    log("route key 附近: \(tail)")
} else {
    log("没找到 rank_hot-real-drama")
}

for route in [Route.realDrama, .comicDrama, .aiDrama] {
    do {
        let board = try HotRank.parse(html, 1, route)
        log("\(route.label): items=\(board.items.count) totalPages=\(board.totalPages) updated=\(board.updatedText)")
        for item in board.items.prefix(3) {
            log("   \(item.id) | \(item.title) | badge=\(item.badge)")
        }
    } catch {
        log("\(route.label) 解析失败: \(error)")
    }
}
