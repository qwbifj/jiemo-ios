// SPDX-License-Identifier: GPL-3.0-only
//
// 下载管理：取流 → 逐块解密 → 写本地 mp4；已下载的直接本地播放。
// 对照 Android 的 Downloads.kt（文件放在 Documents/dl/<seriesId>_<ep>.mp4）。
//
import Foundation
import UIKit

struct DownloadedEpisode: Codable, Identifiable {
    let seriesId: String
    let seriesTitle: String
    let cover: String
    let ep: Int
    let episodeId: String
    let size: Int64
    let createdAt: TimeInterval

    var id: String { "\(seriesId)_\(ep)" }
    var fileName: String { "\(seriesId)_\(ep).mp4" }
}

@MainActor
final class DownloadManager: ObservableObject {
    static let shared = DownloadManager()

    @Published private(set) var items: [DownloadedEpisode] = []
    /// key = "seriesId_ep"
    @Published private(set) var progress: [String: Double] = [:]
    @Published private(set) var activeKey: String?

    private let queue = DispatchQueue(label: "com.jiemo.downloads", qos: .utility, attributes: .concurrent)
    private let metaKey = "dl_items_v1"

    private init() {
        loadFromDisk()
    }

    // MARK: - 路径

    var directory: URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("dl", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    func localURL(_ item: DownloadedEpisode) -> URL {
        directory.appendingPathComponent(item.fileName)
    }

    func episode(seriesId: String, ep: Int) -> DownloadedEpisode? {
        items.first { $0.seriesId == seriesId && $0.ep == ep }
    }

    func isDownloaded(seriesId: String, ep: Int) -> Bool {
        episode(seriesId: seriesId, ep: ep) != nil
    }

    func isDownloading(seriesId: String, ep: Int) -> Bool {
        progress["\(seriesId)_\(ep)"] != nil
    }

    // MARK: - 下载

    func download(series: Series, ep: Int, episodeId: String, repo: ContentRepository, quality: Int) {
        let key = "\(series.id)_\(ep)"
        guard progress[key] == nil else { return }
        if isDownloaded(seriesId: series.id, ep: ep) { return }

        progress[key] = 0
        activeKey = key

        queue.async { [weak self] in
            guard let self else { return }
            do {
                let info = try repo.stream(seriesId: series.id, id: episodeId, maxQuality: quality)
                let video = RemoteVideo(info: info)
                try video.prepare()
                let total = video.total
                guard total > 0 else { throw RepoError.message("资源大小为 0") }

                let tmp = self.directory.appendingPathComponent(key + ".part")
                FileManager.default.createFile(atPath: tmp.path, contents: nil)
                guard let handle = FileHandle(forWritingAtPath: tmp.path) else {
                    throw RepoError.message("无法写入下载文件")
                }
                defer { try? handle.close() }

                var offset: Int64 = 0
                while offset < total {
                    let size = Int(min(Int64(1024 * 1024), total - offset))
                    let chunk = try video.read(offset, size)
                    if chunk.isEmpty { break }
                    handle.write(Data(chunk))
                    offset += Int64(chunk.count)
                    let ratio = Double(offset) / Double(total)
                    DispatchQueue.main.async {
                        self.progress[key] = ratio
                    }
                }
                video.close()

                guard offset == total else {
                    try? FileManager.default.removeItem(at: tmp)
                    throw RepoError.message("下载不完整")
                }

                let item = DownloadedEpisode(
                    seriesId: series.id,
                    seriesTitle: series.title,
                    cover: series.cover,
                    ep: ep,
                    episodeId: episodeId,
                    size: total,
                    createdAt: Date().timeIntervalSince1970
                )
                let final = self.directory.appendingPathComponent(item.fileName)
                try? FileManager.default.removeItem(at: final)
                try FileManager.default.moveItem(at: tmp, to: final)

                DispatchQueue.main.async {
                    self.items.removeAll { $0.seriesId == series.id && $0.ep == ep }
                    self.items.append(item)
                    self.items.sort { ($0.seriesId, $0.ep) < ($1.seriesId, $1.ep) }
                    self.progress[key] = nil
                    self.activeKey = nil
                    self.saveToDisk()
                }
            } catch {
                DispatchQueue.main.async {
                    self.progress[key] = nil
                    self.activeKey = nil
                }
            }
        }
    }

    func delete(_ item: DownloadedEpisode) {
        let url = localURL(item)
        try? FileManager.default.removeItem(at: url)
        items.removeAll { $0.id == item.id }
        saveToDisk()
    }

    func deleteSeries(_ seriesId: String) {
        for item in items where item.seriesId == seriesId {
            try? FileManager.default.removeItem(at: localURL(item))
        }
        items.removeAll { $0.seriesId == seriesId }
        saveToDisk()
    }

    func clearAll() {
        for item in items {
            try? FileManager.default.removeItem(at: localURL(item))
        }
        items.removeAll()
        saveToDisk()
    }

    func seriesGroups() -> [(id: String, title: String, cover: String, count: Int)] {
        var order: [String] = []
        var map: [String: (String, String, Int)] = [:]
        for item in items {
            if map[item.seriesId] == nil {
                map[item.seriesId] = (item.seriesTitle, item.cover, 0)
                order.append(item.seriesId)
            }
            if var entry = map[item.seriesId] {
                entry.2 += 1
                map[item.seriesId] = entry
            }
        }
        return order.compactMap { id in
            guard let entry = map[id] else { return nil }
            return (id, entry.0, entry.1, entry.2)
        }
    }

    // MARK: - 持久化

    private func loadFromDisk() {
        guard let data = UserDefaults.standard.data(forKey: metaKey),
              let decoded = try? JSONDecoder().decode([DownloadedEpisode].self, from: data) else { return }
        // 文件可能被系统清掉，列表以磁盘为准
        items = decoded.filter { FileManager.default.fileExists(atPath: localURL($0).path) }
    }

    private func saveToDisk() {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: metaKey)
        }
    }
}
