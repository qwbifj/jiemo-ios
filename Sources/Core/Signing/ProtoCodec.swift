// SPDX-License-Identifier: GPL-3.0-only
//
// protobuf（varint 编码）的最小实现：只做签名协议用到的那几种字段类型。
//
// 这部分是**算法**，不外置：站方一次都没动过它，外置了反而多一个出错的地方。
// 外置的只是「写哪几个字段、写成什么值」（见 PlaybackProfile）。
//
import Foundation

/// 一个运行时取值的类型（Kotlin 那边是 `Any`：Int / Long / Double / ByteArray / String）。
enum ProtoValue {
    case int(Int64)
    case double(Double)
    case bytes([UInt8])
    case string(String)
}

extension ProtoValue {

    /// `(value as Number).toLong()`
    var int64Value: Int64 {
        switch self {
        case .int(let value): return value
        case .double(let value): return Int64(value)
        case .bytes: preconditionFailure("协议字段要数字，给的是字节")
        case .string: preconditionFailure("协议字段要数字，给的是字符串")
        }
    }

    /// `(value as Number).toDouble()` / `(value as Number).toFloat()`
    var doubleValue: Double {
        switch self {
        case .int(let value): return Double(value)
        case .double(let value): return value
        case .bytes: preconditionFailure("协议字段要数字，给的是字节")
        case .string: preconditionFailure("协议字段要数字，给的是字符串")
        }
    }

    /// `value as ByteArray`
    var bytesValue: [UInt8] {
        switch self {
        case .bytes(let value): return value
        case .int: preconditionFailure("协议字段要字节，给的是数字")
        case .double: preconditionFailure("协议字段要字节，给的是小数")
        case .string: preconditionFailure("协议字段要字节，给的是字符串")
        }
    }

    /// `value as String`
    var stringValue: String {
        switch self {
        case .string(let value): return value
        case .int: preconditionFailure("协议字段要字符串，给的是数字")
        case .double: preconditionFailure("协议字段要字符串，给的是小数")
        case .bytes: preconditionFailure("协议字段要字符串，给的是字节")
        }
    }
}

/// 运行时取值表：协议档案里的 `${名字}` 在这里查。
///
/// 名字有两类，一类是协议自己算出来的（时间戳、随机数、哈希），一类是身份带来的
/// （device_id、version_name 那些）。两类混在一张表里，档案写起来简单。
final class ProtoValues {

    private var values: [String: ProtoValue] = [:]

    init() {}

    func put(_ name: String, _ value: ProtoValue) { values[name] = value }
    func put(_ name: String, _ value: Int64) { values[name] = .int(value) }
    func put(_ name: String, _ value: Int) { values[name] = .int(Int64(value)) }
    func put(_ name: String, _ value: String) { values[name] = .string(value) }
    func put(_ name: String, _ value: [UInt8]) { values[name] = .bytes(value) }
    func put(_ name: String, _ value: Double) { values[name] = .double(value) }

    func get(_ name: String) -> ProtoValue {
        guard let value = values[name] else {
            preconditionFailure("协议档案引用了未知的运行时取值：\(name)")
        }
        return value
    }

    func contains(_ name: String) -> Bool { values[name] != nil }
}

enum ProtoCodec {

    /// protobuf 的 varint。
    static func varint(_ value: Int64) -> [UInt8] {
        var n = value
        var out = [UInt8]()
        out.reserveCapacity(10)
        while n > 127 {
            out.append(UInt8((n & 127) | 128))
            n >>= 7
        }
        out.append(UInt8(n))
        return out
    }

    /// 按字段表编码一段 protobuf。
    ///
    /// 字段的**顺序就是字节顺序**，所以档案里的字段表不能重排。
    ///
    /// - Note: 取值类型对不上时（档案非法）直接停住，与 Kotlin 的 ClassCastException 同效；
    ///   档案在 `PlaybackProfile.validate()` 里已经挡过一遍。
    static func encode(_ fields: [PlaybackProfile.ProtoField], _ values: ProtoValues) -> [UInt8] {
        var out = [UInt8]()
        for field in fields {
            let value = field.resolve(values)
            switch field.type {
            case "sint":
                let n = value.int64Value
                out += varint(Int64(field.tag) << 3)
                // 注意：这不是标准 zigzag —— 负数走的是 -n*2-1，照抄 Kotlin。
                out += varint(n < 0 ? (((0 &- n) &* 2) &- 1) : (n &* 2))
            case "float":
                out += varint((Int64(field.tag) << 3) | 5)
                out += le32(Int32(bitPattern: Float(value.doubleValue).bitPattern))
            case "bytes":
                let bytes = value.bytesValue
                if !bytes.isEmpty {
                    out += varint((Int64(field.tag) << 3) | 2)
                    out += varint(Int64(bytes.count))
                    out += bytes
                }
            default:
                let bytes = Array(value.stringValue.utf8)
                if !bytes.isEmpty {
                    out += varint((Int64(field.tag) << 3) | 2)
                    out += varint(Int64(bytes.count))
                    out += bytes
                }
            }
        }
        return out
    }
}
