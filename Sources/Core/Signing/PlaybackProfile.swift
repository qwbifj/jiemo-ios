// SPDX-License-Identifier: GPL-3.0-only
//
// 逐行对照 core/PlaybackProfile.kt。
//
// 站方会改的那部分数据：
//
//  - 这份档案（数据）：medusa 明文的字段表、magic / license / signKey / sbox、
//    取址门的 host / path / UA、query 里的设备档案。站方改的是这些。
//  - 代码（算法）：xmxor / hashF13 / sm3 / AesV3 的表与位序、随机量的取法、
//    编码规则，都在 Signer 里。
//
// 端上从远端拉这份 JSON 覆盖内置默认；拉不到、解析不过、校验不过、版本号不新，
// 一律继续用内置默认。
//
import Foundation

// MARK: - query 的有序字段表

/// 有序的 query 字段表（Kotlin 那边是 LinkedHashMap）。
///
/// 顺序就是签名的字节顺序：签名把 query 原文的字节一起算进去，顺序变了就是另一份签名。
struct QueryValues {

    private(set) var keys: [String] = []
    private var storage: [String: String] = [:]

    init() {}

    init(_ pairs: [(String, String)]) {
        for pair in pairs { put(pair.0, pair.1) }
    }

    /// 从无序的字典还原。
    ///
    /// Swift 的 Dictionary 没有插入顺序，所以这里定一个确定性的顺序：先按设备身份表的固定顺序，
    /// 剩下的按键名排序。这样同一份字典永远生成同一条 query，签名可复现。
    init(dictionary: [String: String]) {
        let known = VendorConstants.deviceKeys
        let knownSet = Set(known)
        for key in known where dictionary[key] != nil {
            put(key, dictionary[key]!)
        }
        for key in dictionary.keys.filter({ !knownSet.contains($0) }).sorted() {
            put(key, dictionary[key]!)
        }
    }

    var count: Int { keys.count }
    var isEmpty: Bool { keys.isEmpty }
    var asDictionary: [String: String] { storage }
    var pairs: [(String, String)] { keys.map { ($0, storage[$0] ?? "") } }

    /// Kotlin 的 map[key] = value：已存在就原位替换，否则追加到末尾。
    mutating func put(_ key: String, _ value: String) {
        if storage[key] == nil { keys.append(key) }
        storage[key] = value
    }

    mutating func remove(_ key: String) {
        guard storage.removeValue(forKey: key) != nil else { return }
        keys.removeAll { $0 == key }
    }

    subscript(key: String) -> String? {
        get { storage[key] }
        set {
            if let value = newValue { put(key, value) } else { remove(key) }
        }
    }
}

// MARK: - 档案

final class PlaybackProfile {

    let schema: Int
    let revision: Int64
    let updatedAt: String
    let note: String
    let v5: V5Profile

    init(_ schema: Int, _ revision: Int64, _ updatedAt: String, _ note: String, _ v5: V5Profile) {
        self.schema = schema
        self.revision = revision
        self.updatedAt = updatedAt
        self.note = note
        self.v5 = v5
    }

    // MARK: 嵌套类型

    /// 取址这一门（v5）的全部档案。
    ///
    /// - magic: medusa 明文里的 magic 与密文前缀，共用一份。
    /// - license: 许可证号：medusa 明文与 helios 里各用一次。
    /// - signKey: 签名密钥：明文哈希与密文密钥都从它派生。
    /// - sbox: v5 专用的字节替换表（1024 字节，4 组 x 256）。
    /// - headers: 这一次签名带哪几个头（顺序即写入顺序）。
    final class V5Profile {
        let magic: [UInt8]
        let license: String
        let signKey: [UInt8]
        let sbox: [UInt8]
        let headers: [String]
        let deviceLevel: Int
        let medusa: MedusaProfile
        let modelGate: GateProfile
        let tabGate: TabGateProfile
        let deviceProfile: DeviceProfileSpec
        let tabQuery: DeviceProfileSpec
        let modelBody: String

        init(magic: [UInt8],
             license: String,
             signKey: [UInt8],
             sbox: [UInt8],
             headers: [String],
             deviceLevel: Int,
             medusa: MedusaProfile,
             modelGate: GateProfile,
             tabGate: TabGateProfile,
             deviceProfile: DeviceProfileSpec,
             tabQuery: DeviceProfileSpec,
             modelBody: String) {
            self.magic = magic
            self.license = license
            self.signKey = signKey
            self.sbox = sbox
            self.headers = headers
            self.deviceLevel = deviceLevel
            self.medusa = medusa
            self.modelGate = modelGate
            self.tabGate = tabGate
            self.deviceProfile = deviceProfile
            self.tabQuery = tabQuery
            self.modelBody = modelBody
        }
    }

    /// 一个 protobuf 字段：tag + 类型 + 取值。
    final class ProtoField {
        let tag: Int
        let type: String
        let literal: ProtoValue?
        let ref: String?

        init(_ tag: Int, _ type: String, _ literal: ProtoValue?, _ ref: String?) {
            self.tag = tag
            self.type = type
            self.literal = literal
            self.ref = ref
        }

        /// 取值的来源：字面量，或者一个运行时引用（${名字}）。
        func resolve(_ values: ProtoValues) -> ProtoValue {
            if let ref { return values.get(ref) }
            guard let literal else {
                preconditionFailure("协议字段 \(tag) 没有取值")
            }
            return literal
        }
    }

    /// medusa 明文里的五张字段表。顺序敏感：protobuf 的字段按写入顺序编码。
    final class MedusaProfile {
        let flags: [UInt8]
        let device: [ProtoField]
        let env: [ProtoField]
        let envSub13: [ProtoField]
        let nested: [ProtoField]
        let message: [ProtoField]

        init(flags: [UInt8],
             device: [ProtoField],
             env: [ProtoField],
             envSub13: [ProtoField],
             nested: [ProtoField],
             message: [ProtoField]) {
            self.flags = flags
            self.device = device
            self.env = env
            self.envSub13 = envSub13
            self.nested = nested
            self.message = message
        }
    }

    /// 单集取址门（POST）：一个 host、一条路径、一个 UA。
    final class GateProfile {
        let host: String
        let path: String
        let userAgent: String

        init(_ host: String, _ path: String, _ userAgent: String) {
            self.host = host
            self.path = path
            self.userAgent = userAgent
        }
    }

    /// 分集取址门（GET）：若干 host、一条路径、一个 UA。
    final class TabGateProfile {
        let hosts: [String]
        let path: String
        let userAgent: String

        init(_ hosts: [String], _ path: String, _ userAgent: String) {
            self.hosts = hosts
            self.path = path
            self.userAgent = userAgent
        }
    }

    /// query 里的一个字段：名字 + 取值 + 什么时候才带上。
    final class DeviceField {
        let key: String
        let literal: String?
        let ref: String?
        let whenMode: String

        init(_ key: String, _ literal: String?, _ ref: String?, _ whenMode: String) {
            self.key = key
            self.literal = literal
            self.ref = ref
            self.whenMode = whenMode
        }

        func resolve(_ base: [String: String]) -> String {
            if let ref {
                guard let value = base[ref] else {
                    preconditionFailure("设备档案引用了未知的身份字段：\(ref)")
                }
                return value
            }
            return literal ?? ""
        }
    }

    /// 一张有序的 query 字段表。
    final class DeviceProfileSpec {
        let fields: [DeviceField]

        init(_ fields: [DeviceField]) {
            self.fields = fields
        }
    }

    // MARK: query 组装

    /// 单集取址门（model 门）那套设备档案。
    ///
    /// 顺序不能改：签名把 query 的字节原样算进去，顺序变了就是另一份签名。
    ///
    /// - withRomVersion: 分集门要带 rom_version，单集门不带。
    /// - identity: 站方发的身份（cdid / iid / device_id / klink_egdi）。
    func deviceQuery(_ identity: [String: String], withRomVersion: Bool) -> QueryValues {
        var out = QueryValues()
        for field in v5.deviceProfile.fields {
            if field.whenMode == PlaybackProfile.WHEN_ROM && !withRomVersion { continue }
            let value = field.resolve(identity)
            if field.whenMode == PlaybackProfile.WHEN_NON_EMPTY && profileIsBlank(value) { continue }
            out.put(field.key, value)
        }
        return out
    }

    /// 分集取址门（tab 门）的完整 query：设备档案 + 业务参数。
    ///
    /// 业务参数也是站方的数据：少一个服务端回 100103 PARAM_INVALID，所以一并外置。
    func tabQuery(_ identity: [String: String], id: String) -> QueryValues {
        var base = identity
        base["id"] = id
        base["device_level"] = String(v5.deviceLevel)
        var out = deviceQuery(identity, withRomVersion: true)
        for field in v5.tabQuery.fields {
            let value = field.resolve(base)
            if field.whenMode == PlaybackProfile.WHEN_NON_EMPTY && profileIsBlank(value) { continue }
            out.put(field.key, value)
        }
        return out
    }

    /// 单集取址门的请求正文模板：把剧集 id 与设备档位填进去。
    func modelBody(_ id: String) -> String {
        v5.modelBody
            .replacingOccurrences(of: "${id}", with: id)
            .replacingOccurrences(of: "${device_level}", with: String(v5.deviceLevel))
    }

    // MARK: 序列化

    /// 摊成 JSON（写缓存、生成仓库里那份下发文件都走这里）。
    func toJson() -> JSONObj {
        var v5Json: JSONObj = [:]
        v5Json["magic"] = hex(v5.magic)
        v5Json["license"] = v5.license
        v5Json["signKey"] = hex(v5.signKey)
        v5Json["sbox"] = hex(v5.sbox)
        v5Json["headers"] = v5.headers
        v5Json["deviceLevel"] = v5.deviceLevel

        var medusa: JSONObj = [:]
        medusa["flags"] = hex(v5.medusa.flags)
        medusa["device"] = PlaybackProfile.protoFieldsToJson(v5.medusa.device)
        medusa["env"] = PlaybackProfile.protoFieldsToJson(v5.medusa.env)
        medusa["envSub13"] = PlaybackProfile.protoFieldsToJson(v5.medusa.envSub13)
        medusa["nested"] = PlaybackProfile.protoFieldsToJson(v5.medusa.nested)
        medusa["message"] = PlaybackProfile.protoFieldsToJson(v5.medusa.message)
        v5Json["medusa"] = medusa

        var gates: JSONObj = [:]
        gates["model"] = PlaybackProfile.gateToJson(v5.modelGate)
        var tab: JSONObj = [:]
        tab["hosts"] = v5.tabGate.hosts
        tab["path"] = v5.tabGate.path
        tab["userAgent"] = v5.tabGate.userAgent
        gates["tab"] = tab
        v5Json["gates"] = gates

        v5Json["deviceProfile"] = PlaybackProfile.deviceSpecToJson(v5.deviceProfile)
        v5Json["tabQuery"] = PlaybackProfile.deviceSpecToJson(v5.tabQuery)
        v5Json["modelBody"] = v5.modelBody

        var root: JSONObj = [:]
        root["schema"] = schema
        root["revision"] = revision
        root["updatedAt"] = updatedAt
        root["note"] = note
        root["v5"] = v5Json
        return root
    }

    private static func gateToJson(_ gate: GateProfile) -> JSONObj {
        ["host": gate.host, "path": gate.path, "userAgent": gate.userAgent]
    }

    private static func deviceSpecToJson(_ spec: DeviceProfileSpec) -> JSONObj {
        var array: [Any] = []
        for field in spec.fields {
            var item: JSONObj = [:]
            item["key"] = field.key
            item["value"] = field.ref != nil ? "${\(field.ref!)}" : (field.literal ?? "")
            item["when"] = field.whenMode
            array.append(item)
        }
        return ["fields": array]
    }

    private static func protoFieldsToJson(_ fields: [ProtoField]) -> [Any] {
        var array: [Any] = []
        for field in fields {
            var item: JSONObj = [:]
            item["tag"] = field.tag
            item["type"] = field.type
            if let ref = field.ref {
                item["value"] = "${\(ref)}"
            } else {
                switch field.literal {
                case .some(.int(let value)): item["value"] = value
                case .some(.double(let value)): item["value"] = value
                case .some(.bytes(let value)): item["value"] = hex(value)
                case .some(.string(let value)): item["value"] = value
                case .none: item["value"] = ""
                }
            }
            array.append(item)
        }
        return array
    }

    // MARK: 常量

    /// 档案格式版本。改结构就要改这里，旧档案会被拒绝而不是被误读。
    static let SCHEMA = 1
    /// 档案的最大字节数。远端下发的档案应该是几 KB。
    static let MAX_BYTES = 256 * 1024
    /// 下发地址：仓库 main 分支上的那份 JSON。
    static let REMOTE_URL = "https://raw.githubusercontent.com/miaoxiaohu/hongguoTV/main/playback-profile.json"

    static let WHEN_ALWAYS = "always"
    static let WHEN_ROM = "rom"
    static let WHEN_NON_EMPTY = "nonEmpty"

    /// 运行时取值里，身份相关的名字（必须由设备档案提供）。
    private static let IDENTITY_REFS: Set<String> = [
        "device_id", "version_name", "device_type", "device_brand", "os_version", "channel",
    ]

    /// 设备档案（model 门 query）里允许引用的身份字段。
    private static let IDENTITY_QUERY_REFS: Set<String> = ["cdid", "iid", "device_id", "klink_egdi"]

    /// 分集参数（tab 门 query）里允许引用的字段。
    private static let TAB_QUERY_REFS: Set<String> = IDENTITY_QUERY_REFS.union(["id", "device_level"])

    /// medusa 各阶段可用引用的类型表，用于严格校验类型兼容与求值顺序。
    private static let MEDUSA_BASE_REF_TYPES: [String: String] = [
        "ts": "sint", "nowMs": "sint", "processStarted": "sint",
        "envLaunch": "sint", "envPid": "sint",
        "device_id": "string", "version_name": "string", "device_type": "string",
        "device_brand": "string", "os_version": "string", "channel": "string",
        "secToken": "string", "license": "string",
        "f13": "bytes", "query6": "bytes", "magic": "bytes", "flags": "bytes",
    ]

    /// medusa 必须能从设备档案里拿到的字段（少一个就是 HTTP 200 + 0 字节）。
    private static let REQUIRED_DEVICE_KEYS: Set<String> = [
        "device_id", "version_name", "device_type", "device_brand", "os_version", "channel",
    ]

    // MARK: 解析

    static func parse(_ text: String) throws -> PlaybackProfile {
        try signingRequire(Array(text.utf8).count <= MAX_BYTES, "协议档案过大")
        guard let root = parseJSONObject(text) else {
            throw CoreError.message("协议档案不是合法的 JSON 对象")
        }
        return try fromJson(root)
    }

    static func fromJson(_ root: JSONObj) throws -> PlaybackProfile {
        try signingRequire((profileInt(root, "schema") ?? -1) == SCHEMA, "协议档案版本不认识")
        let revision = profileInt64(root, "revision") ?? -1
        try signingRequire(revision >= 1, "协议档案版本号非法")
        guard let v5 = root.obj("v5") else { throw CoreError.message("协议档案缺 v5") }
        guard let medusaJson = v5.obj("medusa") else { throw CoreError.message("协议档案缺 v5.medusa") }
        guard let gates = v5.obj("gates") else { throw CoreError.message("协议档案缺 v5.gates") }
        guard let modelGateJson = gates.obj("model") else { throw CoreError.message("协议档案缺 v5.gates.model") }
        guard let tabGateJson = gates.obj("tab") else { throw CoreError.message("协议档案缺 v5.gates.tab") }
        guard let deviceProfileJson = v5.obj("deviceProfile") else { throw CoreError.message("协议档案缺 v5.deviceProfile") }
        guard let tabQueryJson = v5.obj("tabQuery") else { throw CoreError.message("协议档案缺 v5.tabQuery") }

        let magic = try hexBytes(try requiredString(v5, "magic"), "magic")
        let license = try requiredString(v5, "license")
        let signKey = try hexBytes(try requiredString(v5, "signKey"), "signKey")
        let sbox = try hexBytes(try requiredString(v5, "sbox"), "sbox")
        let headers = try stringArray(v5["headers"], "v5.headers")
        guard let deviceLevel = profileInt(v5, "deviceLevel") else {
            throw CoreError.message("协议档案缺 v5.deviceLevel")
        }

        let profile = PlaybackProfile(
            SCHEMA, revision,
            profileString(root, "updatedAt") ?? "", profileString(root, "note") ?? "",
            V5Profile(
                magic: magic,
                license: license,
                signKey: signKey,
                sbox: sbox,
                headers: headers,
                deviceLevel: deviceLevel,
                medusa: MedusaProfile(
                    flags: try hexBytes(try requiredString(medusaJson, "flags"), "medusa.flags"),
                    device: try protoFields(try requiredArray(medusaJson, "device"), "medusa.device"),
                    env: try protoFields(try requiredArray(medusaJson, "env"), "medusa.env"),
                    envSub13: try protoFields(try requiredArray(medusaJson, "envSub13"), "medusa.envSub13"),
                    nested: try protoFields(try requiredArray(medusaJson, "nested"), "medusa.nested"),
                    message: try protoFields(try requiredArray(medusaJson, "message"), "medusa.message")
                ),
                modelGate: try gate(modelGateJson),
                tabGate: TabGateProfile(
                    try stringArray(tabGateJson["hosts"], "v5.gates.tab.hosts"),
                    try requiredString(tabGateJson, "path"),
                    try requiredString(tabGateJson, "userAgent")
                ),
                deviceProfile: try deviceSpec(deviceProfileJson),
                tabQuery: try deviceSpec(tabQueryJson),
                modelBody: try requiredString(v5, "modelBody")
            )
        )
        try profile.validate()
        return profile
    }

    private static func gate(_ object: JSONObj) throws -> GateProfile {
        GateProfile(try requiredString(object, "host"),
                    try requiredString(object, "path"),
                    try requiredString(object, "userAgent"))
    }

    private static func protoFields(_ array: [Any], _ what: String) throws -> [ProtoField] {
        var out: [ProtoField] = []
        out.reserveCapacity(array.count)
        for element in array {
            guard let item = element as? JSONObj else {
                throw CoreError.message("\(what) 里有不是对象的字段")
            }
            guard let tag = profileInt(item, "tag") else {
                throw CoreError.message("\(what) 的字段缺 tag")
            }
            let type = try requiredString(item, "type")
            try signingRequire(["sint", "float", "string", "bytes"].contains(type),
                               "协议字段类型不认识：\(type)")
            try signingRequire((1...2047).contains(tag), "协议字段 tag 非法：\(tag)")
            guard let raw = item["value"], !(raw is NSNull) else {
                throw CoreError.message("协议字段 \(tag) 缺取值")
            }
            switch type {
            case "sint":
                if let text = raw as? String {
                    out.append(ProtoField(tag, type, nil, try refName(text)))
                } else if let number = raw as? NSNumber {
                    out.append(ProtoField(tag, type, .int(number.int64Value), nil))
                } else {
                    throw CoreError.message("协议字段 \(tag) 的类型与取值不匹配")
                }
            case "float":
                if let text = raw as? String {
                    out.append(ProtoField(tag, type, nil, try refName(text)))
                } else if let number = raw as? NSNumber {
                    out.append(ProtoField(tag, type, .double(number.doubleValue), nil))
                } else {
                    throw CoreError.message("协议字段 \(tag) 的类型与取值不匹配")
                }
            case "string":
                if let text = raw as? String, text.hasPrefix("${") {
                    out.append(ProtoField(tag, type, nil, try refName(text)))
                } else if let text = raw as? String {
                    out.append(ProtoField(tag, type, .string(text), nil))
                } else {
                    throw CoreError.message("协议字段 \(tag) 的类型与取值不匹配")
                }
            default:
                if let text = raw as? String, text.hasPrefix("${") {
                    out.append(ProtoField(tag, type, nil, try refName(text)))
                } else if let text = raw as? String {
                    out.append(ProtoField(tag, type, .bytes(try hexBytes(text, "字段 \(tag)")), nil))
                } else {
                    throw CoreError.message("协议字段 \(tag) 的类型与取值不匹配")
                }
            }
        }
        return out
    }

    private static func deviceSpec(_ object: JSONObj) throws -> DeviceProfileSpec {
        let array = try requiredArray(object, "fields")
        var fields: [DeviceField] = []
        fields.reserveCapacity(array.count)
        for element in array {
            guard let item = element as? JSONObj else {
                throw CoreError.message("设备档案里有不是对象的字段")
            }
            let key = try requiredString(item, "key")
            try signingRequire(profileIsIdentifier(key), "设备档案字段名非法：\(key)")
            let whenMode = profileString(item, "when") ?? PlaybackProfile.WHEN_ALWAYS
            try signingRequire([PlaybackProfile.WHEN_ALWAYS, PlaybackProfile.WHEN_ROM,
                                PlaybackProfile.WHEN_NON_EMPTY].contains(whenMode),
                               "设备档案条件不认识：\(whenMode)")
            let raw = try requiredString(item, "value")
            if raw.hasPrefix("${") {
                fields.append(DeviceField(key, nil, try refName(raw), whenMode))
            } else {
                fields.append(DeviceField(key, raw, nil, whenMode))
            }
        }
        try signingRequire(!fields.isEmpty, "设备档案是空的")
        try signingRequire(Set(fields.map { $0.key }).count == fields.count, "设备档案里有重名字段")
        return DeviceProfileSpec(fields)
    }

    /// ${名字} -> 名字。
    private static func refName(_ raw: String) throws -> String {
        try signingRequire(raw.hasPrefix("${") && raw.hasSuffix("}"), "引用写法不对：\(raw)")
        let start = raw.index(raw.startIndex, offsetBy: 2)
        let end = raw.index(before: raw.endIndex)
        return String(raw[start..<end])
    }

    private static func hexBytes(_ text: String, _ what: String) throws -> [UInt8] {
        let bytes = Array(text.utf8)
        try signingRequire(bytes.count % 2 == 0, "\(what) 不是合法的十六进制")
        for byte in bytes {
            try signingRequire(profileIsHexDigit(byte), "\(what) 不是合法的十六进制")
        }
        var out = [UInt8]()
        out.reserveCapacity(bytes.count / 2)
        var index = 0
        while index < bytes.count {
            out.append((profileHexValue(bytes[index]) << 4) | profileHexValue(bytes[index + 1]))
            index += 2
        }
        return out
    }

    private static func requiredString(_ object: JSONObj, _ key: String) throws -> String {
        guard let value = profileString(object, key) else {
            throw CoreError.message("协议档案缺字段：\(key)")
        }
        return value
    }

    private static func requiredArray(_ object: JSONObj, _ key: String) throws -> [Any] {
        guard let value = object[key], !(value is NSNull), let array = value as? [Any] else {
            throw CoreError.message("协议档案缺数组：\(key)")
        }
        return array
    }

    private static func stringArray(_ value: Any?, _ what: String) throws -> [String] {
        guard let array = value as? [Any] else {
            throw CoreError.message("\(what) 不是数组")
        }
        var out: [String] = []
        out.reserveCapacity(array.count)
        for element in array {
            guard let text = element as? String else {
                throw CoreError.message("\(what) 里有不是字符串的项")
            }
            out.append(text)
        }
        return out
    }

    // MARK: 校验

    /// 严格校验：宁可拒绝一份档案，也不要用一份半对的档案去签名。
    ///
    /// 站方的封锁是静默的（HTTP 200 + 0 字节），所以这里挡的是「档案本身有问题」这种
    /// 我们自己能发现的事：字段名写错、引用了不存在的取值、sbox 少了几组字节。
    func validate() throws {
        try signingRequire(v5.magic.count == 16, "magic 必须是 16 字节")
        try signingRequire(v5.signKey.count == 32, "signKey 必须是 32 字节")
        try signingRequire(v5.sbox.count == 1024, "sbox 必须是 1024 字节（4 组 x 256）")
        try signingRequire(!profileIsBlank(v5.license), "license 不能为空")
        try signingRequire(!v5.headers.isEmpty && v5.headers.count <= 8, "签名头列表不合法")
        try signingRequire(Set(v5.headers).count == v5.headers.count, "签名头列表里有重名")
        try signingRequire((0...5).contains(v5.deviceLevel), "deviceLevel 不合法")
        try signingRequire(v5.medusa.flags.count == 8, "medusa.flags 必须是 8 字节")
        try signingRequire(profileIsHost(v5.modelGate.host), "单集门 host 不合法")
        try signingRequire(v5.modelGate.path.hasPrefix("/"), "单集门 path 必须以 / 开头")
        try signingRequire(!profileIsBlank(v5.modelGate.userAgent), "单集门 UA 不能为空")
        try signingRequire(!v5.tabGate.hosts.isEmpty, "分集门没有 host")
        for host in v5.tabGate.hosts {
            try signingRequire(profileIsHost(host), "分集门 host 不合法：\(host)")
        }
        try signingRequire(v5.tabGate.path.hasPrefix("/"), "分集门 path 必须以 / 开头")
        try signingRequire(!profileIsBlank(v5.tabGate.userAgent), "分集门 UA 不能为空")
        try signingRequire(v5.modelBody.contains("${id}") && v5.modelBody.contains("${device_level}"),
                           "单集门正文模板缺占位符")
        guard parseJSONObject(modelBody("0")) != nil else {
            throw CoreError.message("单集门正文模板不是合法 JSON")
        }

        let deviceKeys = Set(v5.deviceProfile.fields.map { $0.key })
        for key in PlaybackProfile.REQUIRED_DEVICE_KEYS {
            try signingRequire(deviceKeys.contains(key), "设备档案缺字段：\(key)")
        }
        for field in v5.deviceProfile.fields {
            if let ref = field.ref {
                try signingRequire(PlaybackProfile.IDENTITY_QUERY_REFS.contains(ref),
                                   "设备档案引用了未知的身份字段：\(ref)")
            }
        }
        for field in v5.tabQuery.fields {
            if let ref = field.ref {
                try signingRequire(PlaybackProfile.TAB_QUERY_REFS.contains(ref),
                                   "分集参数引用了未知的取值：\(ref)")
            }
        }

        // 每个阶段都是在 base 上叠加前面已经生成的那些取值：
        // device -> envSub13 -> env -> nested -> message（rand 只在 message 里才有）。
        let base = PlaybackProfile.MEDUSA_BASE_REF_TYPES
        let withDevice = base.merging(["device": "bytes"]) { _, new in new }
        let withEnvSub13 = withDevice.merging(["envSub13": "bytes"]) { _, new in new }
        let withEnv = withEnvSub13.merging(["env": "bytes"]) { _, new in new }
        let withNested = withEnv.merging(["nested": "bytes"]) { _, new in new }
        let withRand = base.merging(["rand": "sint"]) { _, new in new }
        let stages: [([ProtoField], [String: String])] = [
            (v5.medusa.device, base),
            (v5.medusa.envSub13, withDevice),
            (v5.medusa.env, withEnvSub13),
            (v5.medusa.nested, withEnv),
            (v5.medusa.message, withNested.merging(withRand) { _, new in new }),
        ]
        for (list, allowed) in stages {
            try signingRequire(!list.isEmpty, "medusa 里有空字段表")
            for field in list {
                guard let ref = field.ref else { continue }
                guard let expectedType = allowed[ref] else {
                    throw CoreError.message("medusa 引用了未知或尚未生成的取值：\(ref)")
                }
                try signingRequire(field.type == expectedType,
                                   "medusa 字段 \(ref) 类型不匹配：期望 \(expectedType)，实际 \(field.type)")
            }
        }

        // medusa 明文里引用到的身份字段，必须真的在设备档案里。
        var used: Set<String> = []
        for field in v5.medusa.device + v5.medusa.env + v5.medusa.envSub13
            + v5.medusa.nested + v5.medusa.message {
            if let ref = field.ref, PlaybackProfile.IDENTITY_REFS.contains(ref) {
                used.insert(ref)
            }
        }
        for ref in used {
            try signingRequire(deviceKeys.contains(ref), "设备档案缺 medusa 需要的字段：\(ref)")
        }
    }

    // MARK: 内置默认

    /// 内置默认：与改造前的代码逐字节一致。
    ///
    /// 仓库里下发的那份 JSON 就是这一份的序列化，所以第一次上线拉到远端档案时行为不会有任何变化。
    static func builtin() -> PlaybackProfile {
        func sint(_ tag: Int, _ value: Int64) -> ProtoField { ProtoField(tag, "sint", .int(value), nil) }
        func sintRef(_ tag: Int, _ ref: String) -> ProtoField { ProtoField(tag, "sint", nil, ref) }
        func flt(_ tag: Int, _ value: Double) -> ProtoField { ProtoField(tag, "float", .double(value), nil) }
        func str(_ tag: Int, _ value: String) -> ProtoField { ProtoField(tag, "string", .string(value), nil) }
        func strRef(_ tag: Int, _ ref: String) -> ProtoField { ProtoField(tag, "string", nil, ref) }
        func bytesRef(_ tag: Int, _ ref: String) -> ProtoField { ProtoField(tag, "bytes", nil, ref) }
        func device(_ key: String, _ value: String,
                    _ whenMode: String = PlaybackProfile.WHEN_ALWAYS) -> DeviceField {
            DeviceField(key, value, nil, whenMode)
        }
        func deviceRef(_ key: String, _ ref: String,
                       _ whenMode: String = PlaybackProfile.WHEN_ALWAYS) -> DeviceField {
            DeviceField(key, nil, ref, whenMode)
        }

        return PlaybackProfile(
            // 版本号 0 = 内置默认（没被下发覆盖过）。下发的那份从 1 开始。
            SCHEMA, 0, "2026-11-23", "内置默认：站方 2026-11-23 那套 v5 取址协议",
            V5Profile(
                magic: V5Constants.magic,
                license: V5Constants.license,
                signKey: V5Constants.signKey,
                sbox: V5Constants.sbox,
                headers: ["x-khronos", "x-helios", "x-medusa"],
                deviceLevel: 1,
                medusa: MedusaProfile(
                    flags: hex("4480000000000000"),
                    device: [
                        sint(1, 1), sint(2, 2), str(3, "8662"), strRef(4, "device_id"),
                        strRef(5, "secToken"), str(6, "!noperm!"),
                        sint(7, -888888), sint(8, -888888), sint(9, 3), sint(10, -888888),
                        str(11, "!notset!"), str(12, "Asia/Shanghai,8"), str(13, "zh_CN"),
                        sint(14, 4),
                        flt(16, 0.0), flt(17, 0.0), flt(18, 0.0),
                        flt(19, 0.0), flt(20, 0.0), flt(21, 0.0),
                        strRef(22, "os_version"), sint(23, 41), sint(24, 36),
                        sintRef(25, "processStarted"), sintRef(26, "processStarted"),
                        sintRef(27, "processStarted"), sintRef(28, "nowMs"),
                        sint(29, -1),
                        strRef(30, "device_type"), strRef(31, "device_brand"),
                        strRef(32, "device_type"), strRef(33, "device_type"),
                        strRef(34, "device_brand"), strRef(35, "device_brand"),
                        strRef(36, "device_brand"),
                        sint(38, 31),
                    ],
                    env: [
                        sintRef(1, "envLaunch"), sint(2, 247235599), sint(3, 247235596), sint(5, 7),
                        str(6, "v04.10.03.04-bugfix"), sintRef(7, "envPid"),
                        strRef(8, "channel"),
                        bytesRef(12, "device"), bytesRef(13, "envSub13"),
                        strRef(14, "version_name"),
                    ],
                    envSub13: [sintRef(1, "ts"), sint(2, -2), sint(4, 200)],
                    nested: [sint(1, 305), sint(2, 4), sint(3, 694367), sint(5, 1621072674)],
                    message: [
                        bytesRef(1, "magic"), sint(2, 5), sintRef(3, "rand"),
                        str(4, "8662"), strRef(5, "device_id"), strRef(6, "license"),
                        strRef(7, "version_name"), str(8, "v04.10.03-ml-android"), sint(9, 0x040a0300),
                        bytesRef(10, "flags"),
                        sintRef(12, "ts"), bytesRef(13, "f13"), bytesRef(14, "query6"),
                        bytesRef(15, "nested"),
                        strRef(16, "secToken"),
                        sintRef(17, "ts"), str(20, "none"), sint(21, 312),
                        bytesRef(23, "env"),
                        str(24, #"{"cmr":16777216,"cmr2":16777216,"un_h":11,"vpn":0,"kd":0,"dyn":"","do":1,"tk":true}"#),
                    ]
                ),
                modelGate: GateProfile(
                    "api5-normal-sinfonlinea.fqnovel.com",
                    "/novel/player/multi_video_model/player/v1",
                    "com.phoenix.read/73932 (Linux; U; Android 12; zh_CN_#Hans; PGT-AN10; Build/V417IR;tt-ok/3.12.13.20)"
                ),
                tabGate: TabGateProfile(
                    ["api5-normal-sinfonlineb.fqnovel.com", "api5-normal-hl.fqnovel.com"],
                    "/reading/bookapi/video_tab/multi_video_model/v1/",
                    "com.phoenix.read/73932 (Linux; U; Android 16; zh_CN; 25053RT47C; Build/BP2A.250605.031.A3; Cronet/TTNetVersion:04657795 2026-01-23 QuicVersion:c67e9834 2025-09-08)"
                ),
                deviceProfile: DeviceProfileSpec([
                    device("device_platform", "android"), device("os", "android"), device("ssmix", "a"),
                    deviceRef("cdid", "cdid"),
                    device("channel", "vivo_8662_64"), device("aid", "8662"), device("app_name", "novelread"),
                    device("version_code", "74332"), device("version_name", "7.4.3.32"),
                    device("manifest_version_code", "74332"), device("update_version_code", "74332"),
                    device("resolution", "1920*1080"), device("dpi", "280"),
                    device("device_type", "PGT-AN10"), device("device_brand", "HONOR"),
                    device("language", "zh"), device("os_api", "31"), device("os_version", "12"),
                    device("ac", "wifi"), device("host_abi", "arm64-v8a"),
                    device("dragon_device_type", "phone"), device("pv_player", "74332"),
                    device("compliance_status", "0"), device("need_personal_recommend", "1"),
                    device("player_so_load", "1"), device("is_android_pad_screen", "0"),
                    device("rom_version", "V417IR+release-keys", PlaybackProfile.WHEN_ROM),
                    deviceRef("iid", "iid"), deviceRef("device_id", "device_id"),
                    deviceRef("klink_egdi", "klink_egdi", PlaybackProfile.WHEN_NON_EMPTY),
                ]),
                tabQuery: DeviceProfileSpec([
                    deviceRef("video_id", "id"), device("video_id_type", "0"),
                    deviceRef("device_level", "device_level"),
                    device("need_all_video_definition", "1"), device("need_mp4_align", "0"),
                    device("use_os_player", "0"), device("video_platform", "1024"),
                    device("source", "0"), device("from_video_id", ""),
                ]),
                modelBody: #"{"biz_param":{"detail_page_version":0,"device_level":${device_level},"disable_digg_stat":false,"disable_video_relate_book":false,"need_all_video_definition":true,"need_mp4_align":false,"use_os_player":false,"use_server_dns":false,"video_platform":1024},"mixed_video_id_map":{"1004":["${id}"]},"dr_scene":"player"}"#
            )
        )
    }
}

// MARK: - JSON 取值

/// JSON 里的字符串原样取出（不 trim：档案里的取值可能带空格，trim 掉就是另一个签名）。
func profileString(_ object: JSONObj, _ key: String) -> String? {
    guard let value = object[key], !(value is NSNull) else { return nil }
    if let text = value as? String { return text }
    if let number = value as? NSNumber { return number.stringValue }
    return nil
}

func profileInt(_ object: JSONObj, _ key: String) -> Int? {
    guard let value = object[key], !(value is NSNull) else { return nil }
    if let number = value as? NSNumber { return number.intValue }
    if let text = value as? String { return Int(text) }
    return nil
}

func profileInt64(_ object: JSONObj, _ key: String) -> Int64? {
    guard let value = object[key], !(value is NSNull) else { return nil }
    if let number = value as? NSNumber { return number.int64Value }
    if let text = value as? String { return Int64(text) }
    return nil
}

/// Kotlin 的 CharSequence.isBlank()
func profileIsBlank(_ value: String) -> Bool {
    for character in value where !character.isWhitespace { return false }
    return true
}

/// Regex("[a-z0-9.-]{1,120}").matches(...)
func profileIsHost(_ value: String) -> Bool {
    let bytes = Array(value.utf8)
    guard (1...120).contains(bytes.count) else { return false }
    for byte in bytes {
        let lower = byte >= 97 && byte <= 122
        let digit = byte >= 48 && byte <= 57
        if !(lower || digit || byte == 46 || byte == 45) { return false }
    }
    return true
}

/// Regex("[a-z0-9_]{1,40}").matches(...)
func profileIsIdentifier(_ value: String) -> Bool {
    let bytes = Array(value.utf8)
    guard (1...40).contains(bytes.count) else { return false }
    for byte in bytes {
        let lower = byte >= 97 && byte <= 122
        let digit = byte >= 48 && byte <= 57
        if !(lower || digit || byte == 95) { return false }
    }
    return true
}

func profileIsHexDigit(_ byte: UInt8) -> Bool {
    (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 102) || (byte >= 65 && byte <= 70)
}

func profileHexValue(_ byte: UInt8) -> UInt8 {
    switch byte {
    case 48...57: return byte - 48
    case 97...102: return byte - 87
    case 65...70: return byte - 55
    default: preconditionFailure("不是十六进制字符")
    }
}

// MARK: - 当前生效的档案

/// 端上当前生效的档案。
///
/// 只有一个可变状态：生效的那份档案。内置默认永远是兜底 —— 远端拉不到、解析不过、
/// 校验不过、版本号不新，都不动它。
enum PlaybackProfiles {

    private static let lock = NSLock()
    private static var current: PlaybackProfile = PlaybackProfile.builtin()

    /// 生效中的档案。
    static var active: PlaybackProfile {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    /// 换一份档案。
    ///
    /// 版本号只增不减：远端档案比当前旧就丢掉（防止缓存回退）。
    @discardableResult
    static func apply(_ profile: PlaybackProfile) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if profile.revision <= current.revision { return false }
        current = profile
        return true
    }

    /// 回到内置默认（只给测试用）。
    static func reset() {
        lock.lock()
        defer { lock.unlock() }
        current = PlaybackProfile.builtin()
    }
}


