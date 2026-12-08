// SPDX-License-Identifier: GPL-3.0-only
//
// 全局状态（第一版只有自检信息，后续接入 ContentRepository）
//
import Foundation
import UIKit

@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    @Published var statusLines: [String] = []

    private init() {}

    var versionText: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    func runSelfCheck() {
        var lines: [String] = []
        lines.append("设备: \(UIDevice.current.model) / iOS \(UIDevice.current.systemVersion)")
        lines.append("Bundle: \(Bundle.main.bundleIdentifier ?? "?")")

        // 解密核心冒烟测试：喂一段格式正确的伪密钥，只看它能不能走完密钥派生
        let sample = Self.fakeKeyPayload()
        do {
            let key = try MediaCrypto.deriveKey(sample)
            lines.append("MediaCrypto.deriveKey OK, key=\(key.count) bytes")
        } catch {
            lines.append("MediaCrypto.deriveKey 失败: \(error.localizedDescription)")
        }

        lines.append("自检完成")
        statusLines = lines
    }

    /// 造一段能通过 deriveKey 前置检查的 base64 载荷（仅用于冒烟测试）
    private static func fakeKeyPayload() -> String {
        var bytes: [UInt8] = [3, 4, 7]              // header：长度 = raw.count - 15
        bytes.append(contentsOf: Array(repeating: 0x41, count: 64))
        return Data(bytes).base64EncodedString()
    }
}
