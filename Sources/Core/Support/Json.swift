// SPDX-License-Identifier: GPL-3.0-only
//
// JSON 便利方法：对照 Android 端的 JSONObject / JSONArray 用法。
// 站点返回的 JSON 形状多变，用 [String: Any] 比 Codable 更贴近原来的代码。
//
import Foundation

typealias JSONObj = [String: Any]
typealias JSONArr = [Any]

func parseJSONObject(_ text: String) -> JSONObj? {
    guard let data = text.data(using: .utf8) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data, options: [])) as? JSONObj
}

func parseJSON(_ text: String) -> Any? {
    guard let data = text.data(using: .utf8) else { return nil }
    return try? JSONSerialization.jsonObject(with: data, options: [])
}

extension Dictionary where Key == String, Value == Any {

    func isNull(_ key: String) -> Bool {
        guard let value = self[key] else { return true }
        return value is NSNull
    }

    /// Kotlin 的 `str(key)`：null / 缺失都当空串，其余转字符串再 trim
    func str(_ key: String) -> String {
        guard let value = self[key], !(value is NSNull) else { return "" }
        if let s = value as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let n = value as? NSNumber { return n.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
        return "\(value)".trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func obj(_ key: String) -> JSONObj? {
        guard let value = self[key], !(value is NSNull) else { return nil }
        return value as? JSONObj
    }

    func arr(_ key: String) -> JSONArr? {
        guard let value = self[key], !(value is NSNull) else { return nil }
        return value as? JSONArr
    }

    func int(_ key: String, _ fallback: Int = 0) -> Int {
        guard let value = self[key], !(value is NSNull) else { return fallback }
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String, let n = Int(s) { return n }
        return fallback
    }

    func int64(_ key: String, _ fallback: Int64 = 0) -> Int64 {
        guard let value = self[key], !(value is NSNull) else { return fallback }
        if let n = value as? NSNumber { return n.int64Value }
        if let s = value as? String, let n = Int64(s) { return n }
        return fallback
    }

    func double(_ key: String, _ fallback: Double = 0) -> Double {
        guard let value = self[key], !(value is NSNull) else { return fallback }
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String, let n = Double(s) { return n }
        return fallback
    }

    func bool(_ key: String, _ fallback: Bool = false) -> Bool {
        guard let value = self[key], !(value is NSNull) else { return fallback }
        if let n = value as? NSNumber { return n.boolValue }
        if let s = value as? String { return s == "true" || s == "1" }
        return fallback
    }

    func has(_ key: String) -> Bool {
        guard let value = self[key] else { return false }
        return !(value is NSNull)
    }
}

extension Array where Element == Any {
    func objects() -> [JSONObj] { compactMap { $0 as? JSONObj } }
}

/// 站方有些地址被转义过（"https:\/\/..."），统一清一遍
func cleanUrl(_ value: String) -> String {
    value
        .replacingOccurrences(of: "\\/", with: "/")
        .replacingOccurrences(of: "\\u002F", with: "/", options: .caseInsensitive)
        .replacingOccurrences(of: "\\u0026", with: "&")
        .replacingOccurrences(of: "&amp;", with: "&")
}
