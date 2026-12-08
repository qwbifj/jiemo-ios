// SPDX-License-Identifier: GPL-3.0-only
//
// 直播探针：在 macOS runner 上直接打线上接口，验证「首页 → 详情 → 签名取址 → 解密播放头」整条链路。
// 不依赖 iPhone，也不用 Xcode：swiftc 编成命令行程序直接跑。
//
import Foundation

func log(_ message: String) {
    print(message)
    fflush(stdout)
}

func fail(_ message: String) -> Never {
    log("FAILED: \(message)")
    exit(1)
}

let repo = ContentRepository()
log("== 1. 首页 ==")
let home: CatalogPage
do {
    home = try repo.home(page: 1, type: .short)
} catch {
    fail("home: \(error)")
}
log("items=\(home.items.count) totalPages=\(home.totalPages.map(String.init) ?? "-") hasMore=\(home.hasMore) serverProblem=\(home.serverProblem)")
for item in home.items.prefix(3) {
    log("  \(item.id) | \(item.title) | \(item.cover.prefix(50))")
}
guard let first = home.items.first else { fail("首页没有内容") }
guard !first.id.isEmpty, first.id.allSatisfy({ $0.isNumber }) else { fail("首页 id 形状不对: \(first.id)") }

log("== 2. 详情 ==")
let detail: Detail
do {
    detail = try repo.detail(id: first.id)
} catch {
    fail("detail: \(error)")
}
log("episodes=\(detail.episodes.count) first=\(detail.episodes.first ?? "-") title=\(detail.series.title)")
guard !detail.episodes.isEmpty else { fail("分集为空") }

log("== 3. 签名取址 ==")
let episodeId = detail.episodes[0]
var stream: StreamInfo?
var lastError: Error?
for attempt in 1...3 {
    do {
        let info = try repo.stream(seriesId: first.id, id: episodeId)
        stream = info
        log("attempt \(attempt): quality=\(info.quality) keyLen=\(info.key?.count ?? 0) url=\(info.url.prefix(80))")
        break
    } catch {
        lastError = error
        log("attempt \(attempt) 失败: \(error)")
    }
}
guard let info = stream else { fail("取址三次都失败: \(String(describing: lastError))") }
guard info.url.hasPrefix("http") else { fail("播放地址不是 http: \(info.url)") }
if let key = info.key, key.count != 16 { log("警告：key 长度 \(key.count)，期望 16") }

log("== 4. 拉流 + 解密 ==")
let video = RemoteVideo(info: info)
do {
    try video.prepare()
    log("prepare ok total=\(video.total) durationMs=\(video.durationMs) header=\(video.header.count)")
    let head = try video.read(0, 4096)
    log("decrypt head=\(head.count) bytes, nonzero=\(head.contains { $0 != 0 })")
    guard video.total > 0 else { fail("资源大小为 0") }
    guard head.count > 0, head.contains(where: { $0 != 0 }) else { fail("解密结果全是 0") }
} catch {
    fail("RemoteVideo: \(error)")
}

log("== 5. 第二集（验证地址缓存/批量门） ==")
if detail.episodes.count > 1 {
    do {
        let second = try repo.stream(seriesId: first.id, id: detail.episodes[1])
        log("ep2 quality=\(second.quality) url=\(second.url.prefix(60))")
    } catch {
        log("ep2 失败（不算致命）: \(error)")
    }
}

log("== 6. 热榜 ==")
for type in [ContentType.short, ContentType.comic] {
    let hot = repo.rankingList(type: type, force: true)
    log("rankingList \(type.label): items=\(hot.items.count) positions=\(hot.positions.count) updated=\(hot.updatedText)")
    for item in hot.items.prefix(3) {
        log("  \(item.id) | \(item.title) | badge=\(item.badge)")
    }
}

log("== 7. 搜索 + 分季 ==")
do {
    let page = try repo.search(keyword: "都市", page: 1, type: .short, local: nil)
    log("search items=\(page.items.count) matched=\(page.matchedCount.map(String.init) ?? "-") problem=\(page.serverProblem)")
    for item in page.items.prefix(3) { log("  \(item.id) | \(item.title)") }
} catch {
    log("search 失败: \(error)")
}
do {
    let seasons = try repo.seasons(series: first)
    log("seasons=\(seasons.count) \(seasons.map { $0.season })")
} catch {
    log("seasons 失败: \(error)")
}

log("== 全部通过 ==")
