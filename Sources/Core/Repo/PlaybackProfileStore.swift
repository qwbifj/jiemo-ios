// SPDX-License-Identifier: GPL-3.0-only
//
// 对照 core/PlaybackProfileStore.kt（Android 那边是 filesDir 下的
// `playback-profile.json`，见 app 的 PlaybackProfileUpdater）。
//
// 协议档案的本地缓存。
//
// 缓存的是远端下发那份档案的序列化形态：解析不过就当没有缓存（继续用内置默认），
// 不去猜、不去修补——一份坏档案比没有档案更危险。
//
// 移植说明：
//  - Android 用文件 + 原子替换（先写 .part 再 move），iOS 用 UserDefaults 存同一份 JSON 文本，
//    键名照 Kotlin 的文件名 `playback-profile.json`；
//  - 远端拉取（core/PlaybackProfileRepository.kt）**没有**移植：它只是一次 HTTPS GET +
//    严格校验，交给后续的更新器去写；这里只负责存取。
//
import Foundation

final class PlaybackProfileStore {

    /// 与 Android 的 `playback-profile.json` 同名，方便两边对照排查。
    static let DEFAULT_KEY = "playback-profile.json"

    private let defaults: UserDefaults
    private let key: String
    private let lock = NSLock()

    init(defaults: UserDefaults = .standard, key: String = PlaybackProfileStore.DEFAULT_KEY) {
        self.defaults = defaults
        self.key = key
    }

    /// 读本地缓存。读不到、解析不过都返回 nil（继续用内置默认）。
    func load() -> PlaybackProfile? {
        guard let text = defaults.string(forKey: key) else { return nil }
        guard let profile = try? PlaybackProfile.parse(text) else { return nil }
        return profile
    }

    /// 写缓存。
    ///
    /// Kotlin 那边是先写临时文件再原子替换，免得中途断电留下半份档案；
    /// UserDefaults 的单键写入本身就是原子的，所以这里只需要一把锁挡住并发写。
    func save(_ profile: PlaybackProfile) {
        lock.lock()
        defer { lock.unlock() }
        defaults.set(jsonEncode(profile.toJson()), forKey: key)
    }

    /// 丢掉缓存（测试与「恢复内置默认」用）。
    func clear() {
        lock.lock()
        defer { lock.unlock() }
        defaults.removeObject(forKey: key)
    }
}
