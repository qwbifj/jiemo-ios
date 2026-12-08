// SPDX-License-Identifier: GPL-3.0-only
//
// 常量表：逐项对照 core/VendorConstants.kt 与 core/V5Constants.kt。
//
// 这里的每一张表都是签名的输入：数值、顺序、字节都不能差一个。
// 表里的 AesV3 替换表（sbox）与 hashTable 已被 Tests/signing.json 的
// 12 组黄金样本逐位验证过（ts 的四种取模覆盖了 sbox 的四组）。
//
import Foundation

/// 与 Kotlin 的 `require(...)` 对齐：档案不合法时必须停住，不能带着半对的数据去算签名。
@inline(__always)
func signingRequire(_ condition: Bool, _ message: @autoclosure () -> String) throws {
    if !condition { throw CoreError.message(message()) }
}

enum VendorConstants {

    // MARK: - User-Agent

    static let VIDEO_UA = "com.phoenix.read/71332 (Linux; U; Android 16; zh_CN; 25053RT47C; Build/BP2A.250605.031.A3; Cronet/TTNetVersion:04657795 2026-01-23 QuicVersion:c67e9834 2025-09-08)"
    static let APP_UA = "com.phoenix.read/72232 (Linux; U; Android 16; zh_CN; 25053RT47C; Build/BP2A.250605.031.A3)"
    /// 播放模型请求用的厂商 UA；上游 0.16.10 的 video_tab 门戴的就是这一档。
    static let PLAYER_UA = "com.phoenix.read/71532 (Linux; U; Android 9; SM-N9860; Build/PQ3A.190705.10241111;tt-ok/3.12.13.20)"

    // MARK: - 设备身份

    /// 设备身份的字段表。**顺序即 query 的字节顺序**（Kotlin 那边是 linkedMapOf）。
    ///
    /// iid / device_id 是空的：每次签名都要用 `newDevice()` 现生成，见下面的说明。
    static let devicePairs: [(key: String, value: String)] = [
        ("iid", ""),
        ("device_id", ""),
        ("ac", "wifi"),
        ("channel", "update_64"),
        ("aid", "8662"),
        ("app_name", "novelread"),
        ("version_code", "71332"),
        ("version_name", "7.1.3.32"),
        ("device_platform", "android"),
        ("os", "android"),
        ("ssmix", "a"),
        ("device_type", "25053RT47C"),
        ("device_brand", "Redmi"),
        ("language", "zh"),
        ("os_api", "36"),
        ("os_version", "16"),
        ("manifest_version_code", "71332"),
        ("resolution", "1280*2772"),
        ("dpi", "520"),
        ("update_version_code", "71332"),
        ("host_abi", "arm64-v8a"),
        ("dragon_device_type", "phone"),
        ("pv_player", "71332"),
        ("compliance_status", "0"),
        ("need_personal_recommend", "1"),
        ("player_so_load", "1"),
        ("is_android_pad_screen", "0"),
    ]

    static let deviceKeys: [String] = devicePairs.map { $0.key }

    static let device: [String: String] = Dictionary(
        uniqueKeysWithValues: devicePairs.map { ($0.key, $0.value) }
    )

    /// 一次请求一份新身份。
    ///
    /// 写死的那对 iid / device_id 在 drpys 的上游源码里公布过，服务器现在对它们回
    /// HTTP 200 + 0 字节（静默封锁），而且同一对复用几次之后也会被拒，所以必须每次现生成，
    /// 并且同一份既要进 query 也要进 `x-medusa`（见 `Signer.medusa`）。
    static func newDevice(random: () -> Double = { Double.random(in: 0..<1) }) -> [String: String] {
        func identity(_ digits: Int) -> String {
            var out = ""
            out.reserveCapacity(digits)
            for _ in 1...digits { out += String(Int(random() * 10)) }
            return out
        }
        var out = device
        out["iid"] = identity(16)
        out["device_id"] = identity(16)
        return out
    }

    // MARK: - AesV3 的替换表（老协议）

    /// base64 解码后正好 1024 字节 = 4 组 × 256。AesV3 按 `ts and 3` 选一组。
    static let sbox: [UInt8] = (try? decode64("+n0Ia5xZs0sEXznQOEqRmQBnpiCf9U2Ccybu3xhmgzOAAxn72f6uqqmwUsYL83klTni0NqxdGieeiNu9PGPsSRXBMB/cuFbUbM3KCUPINaPvHvSW0vwOcnuUhNHqRVpiAj/TEoE0K91+5ijypUYTATsh9mE3KSoN7Yyvv51cuyR2D3XkU4nhmI2xmmVwT1RMWKtub4sjxAcRDLrPoKSO2AU9FLLadMPX577Wf95IFj6FkKFVt3dCIsmGUC4X+WQxLJvxbRxEaOPpqJOXyzJX6+Vxaq3AzMfF/WAdoi1Hp+JRaV56zgpBtpWP97mH4DoGEIq1+FvV8LyS/3wvwugbQOwb2r26mJEMsiuDQTRn+wrYdrVGBVlhI3WQhyrjUBVMrLF5667llUcEaPCGPVGLD8qO5LlO8hKCvA7V9+8oJc9bXelqVQLhM76T5/WtnT45JKji+hdX0HoNCDDWuKON/QeaxB5uImSX0h2wv0VmP2zd2yeApxHcpsVS+MC2yFwAc2B7oBkTqsk1SEvTpM2fmfMQREBUfin0Bh+iq6EvPPavhWI2IX9e3yAas7Tm/3KEj2UmlFp36kN4x0rMLBRrxuh0U/zUHM4xcAMYjJY4MonxOl/X+alpt2M3WMI7w3HLnpIBigtNiJu7T21v4P6lSd5WFgntnMEt7oF92XzRLkJbTcGmXepE/UVOG6E/0YnhfS+q26utWcuxzpooyeD2cDlK1/8w9d28VzsRjbLuALbmGlp8+d7EzS6Au7lMpZ+ECMZvQmzwJ+eLOpxR+2chdUExp8ogQyq3v9l68rX4jCwjg0+PYKAEEzcU4wHFY2ZcdIHfWL1okD3SszT0GZMyKdZJrg1L2AeerB4tC0C4crp2EHGo5FYdSP7lwkeR2ocmnR+Ia8CYviUJlzOjhRZef9xuVOn3qcjow3fQgivsAmKKkg4+sA8F8/GWeDiGNhg8JM8KtFPMYWWkx5TVFX5t73kiNRJqjlIGVXtGZFCV4gzt0xcDopuZ6xz8r9Rzafpf9ywev8jh8592gHFIqpStZPuJxmDDMrNN0uBE3V+oscdoIzTJbRJ/t+sVvqnReJOgDJKk10fjisJwqyZBmnmn2BSFj8BvVtCMEbkuPOKdzw7eA11GPs04Qw8zWtkaZWwiO/wwpojqN6K0jY5RnNZA7vn4hPSul+nKCkVnVwQvg1zVxcSCtqORmB9KrJaBbssbCQivGJVJfVTt+hYxOtq4ZvWl8f4QAQZ0zGPffCgl9s6yT4vlvIdpu4YhBwA25wtQWZsc6GJYGWHyvSdeuh3mmUI9DSq13Fsp8C1MU3tqc04/df9LoTUXVXI5INOw/e8C7Hd+5CvbkMEFnnrUUmskEw==")) ?? []

    // MARK: - hashF13 的轮常量表

    /// 64 个 32 位常量（Kotlin 的 `intArrayOf(0x…toInt(), …)`）。
    static let hashTable: [Int32] = [
        Int32(bitPattern: 0xebb64faf), Int32(bitPattern: 0x07aadcc2),
        Int32(bitPattern: 0xcf3187bf), Int32(bitPattern: 0xe01138ff),
        Int32(bitPattern: 0x6d0bfcff), Int32(bitPattern: 0x5a30a3be),
        Int32(bitPattern: 0xb41ad638), Int32(bitPattern: 0x34180eb8),
        Int32(bitPattern: 0xf233eb6f), Int32(bitPattern: 0xb1a584cc),
        Int32(bitPattern: 0xccc30dc7), Int32(bitPattern: 0x47d1db51),
        Int32(bitPattern: 0xd55653de), Int32(bitPattern: 0x70a84fa1),
        Int32(bitPattern: 0x57473c12), Int32(bitPattern: 0xf76f0288),
        Int32(bitPattern: 0x2c077f0a), Int32(bitPattern: 0xda0dcad0),
        Int32(bitPattern: 0xfbb86f6c), Int32(bitPattern: 0xfdc4cf00),
        Int32(bitPattern: 0x688a020d), Int32(bitPattern: 0xe676c6a6),
        Int32(bitPattern: 0x8cd6338b), Int32(bitPattern: 0x1a3c8d0e),
        Int32(bitPattern: 0xcce8b06b), Int32(bitPattern: 0x6ad0ed0b),
        Int32(bitPattern: 0xa0522717), Int32(bitPattern: 0xdc71ac83),
        Int32(bitPattern: 0x2285db71), Int32(bitPattern: 0xd5b4dda6),
        Int32(bitPattern: 0x736f8650), Int32(bitPattern: 0x6560306c),
        Int32(bitPattern: 0x617ce2a6), Int32(bitPattern: 0xe423417e),
        Int32(bitPattern: 0x0a40e143), Int32(bitPattern: 0x544e4032),
        Int32(bitPattern: 0x88dffb2a), Int32(bitPattern: 0x716c1ae0),
        Int32(bitPattern: 0x4c467a88), Int32(bitPattern: 0x05b23bb3),
        Int32(bitPattern: 0xe1d0b866), Int32(bitPattern: 0xbaa3dcb8),
        Int32(bitPattern: 0xae3374d3), Int32(bitPattern: 0xc3381a50),
        Int32(bitPattern: 0x1702f75b), Int32(bitPattern: 0xfe6da368),
        Int32(bitPattern: 0xf0b4cf48), Int32(bitPattern: 0x4e0ffbb8),
        Int32(bitPattern: 0x72aad10d), Int32(bitPattern: 0x26c53a3d),
        Int32(bitPattern: 0xf2bce0f6), Int32(bitPattern: 0xb4557581),
        Int32(bitPattern: 0x4a257fdd), Int32(bitPattern: 0x8c3182a2),
        Int32(bitPattern: 0xab0b3b86), Int32(bitPattern: 0x3d5dfb14),
        Int32(bitPattern: 0x4f103634), Int32(bitPattern: 0xd37b52d7),
        Int32(bitPattern: 0x444eff16), Int32(bitPattern: 0xeb0a33d1),
        Int32(bitPattern: 0x6ca86f6e), Int32(bitPattern: 0x00284ba7),
        Int32(bitPattern: 0x08387cfa), Int32(bitPattern: 0x5fb37586),
    ]
}

/// v04.10.03 wire constants; 见 Kotlin 侧 SIGNING_V5.md 的推导与验证。
enum V5Constants {
    static let magic: [UInt8] = hex("2d4b4fca49750d433fb5ae2c226dcc56")
    static let license = "646637794"
    static let signKey: [UInt8] = hex("b23c2a470a20d105dc3f8c4438f8272ed46d6c89ffdcdedd5108698d26e9489d")
    /// 1024 字节 = 4 组 × 256，AesV3 的 v5 分支按 `ts and 3` 选一组。
    static let sbox: [UInt8] = hex(
        "53290fe9e51f316f90f74a7e034d367784ab49237cd0135cdc632c322fd3be0e2624a417ecd9151a7ff64f60730a87f9445ec6ada2f865d22b696c4188f24c0d"
        + "f37b75510b939f6bc2fe6883e68bc8c722181ba0bdb08c9871b50c9a16b46eea8eed20ba4b8a14e0fcf1468dbbef05a93e5a9d7dcf06898635c1fd99f5de287a"
        + "80c594daaab19b6279fbd75070cb52eb2555c456e39e7839853874e2f0013ac0b64742d8ca10e4b79c955de8b843ce4ed464a6a72ed508091c92e7b3eedd1e1d"
        + "d12afac321618fa3d65f9167c982f43d66a53c6a1997585b346dbf9672ff37cdbc073b2dae11453304df00815476b2a13fccdb30b957a8acafe1274002485912"
        + "38922563e36406d37a24100b7902a028044e218453c2a399199c9d13dc40c55ba67e502273850ebdc1a2e2188b8f2d9e3cb909b8c46a2a9f4a6dd93007eafa65"
        + "b7b3a881aa908cc74f0ad76bbbb58617c37012ca05a469fd44e62eecf1e4272ce860c0ae5eadf99b20d8f0234174006f3f110d7657d01645d4eff8f71471cbfe"
        + "1cb2f52648727bf3c9de55153e031b4d61757db63dbf7782eeafe9018a8891362fb14759ac32bab03b349aeb5a377c5156be4c8dfbe13a684bda39cf836697c8"
        + "94545fe0f2491acea9fc6252f4ff1e0fe72bd2df6e67a7f635e5bcc6d1a5dd951d89960887a18eb40c785cdb1f80ed42299333ab98cdd67f316cd54346585dcc"
        + "d759fb722789b08807cc0fda293f7e5e1819bb0353517020b31d3d00374952bea2c421e862040a9ec892a05b266b7a0d0cc316f483b81af39715657ffe32ad8d"
        + "e0c13077646035236ee5363e5f900e9a7cf850a81cd9960b6df73317226f99eaa6fff15cec34acb98246639b918ab2851466a7cdfc4ad1b52c2ae95a58d3734e"
        + "47ddd5b7560193f644ef9c408b7dee39b4d6aabf4de761e3252d4c7ba3843187745d55e6a5db05d42b45caed43c0c5d0b64bfa9d94a4a9d8f2f0e1a108dcfd28"
        + "8fd2bc1fc7bd675412138169cb09249875ba3b68cfb11180afae104fc9789571c6dfce02413886796ae21e3c488cc21b9f423a066c2eabf98e2fdeeb5776e4f5"
        + "d09a515ba58cbbab3e37b09fd4f6d9244df80512e84cd7956be301cf64f1429d58577cc241f3a2c655144f81aaf95a4e108da894b38970561ae9002619fbbac9"
        + "1fa922ed202bfc62cb08e0de2a7f3631435f8b47c8a3c563b4db4071ce74c46da6fa696a9e282d1e825d663b93bfd56c48dce1884bb10fccea063929f746443f"
        + "d830a4232e53da21a1f2d1bdfebc3a02c10a1b8ad31d04fd616590d272ac737e98eb33af60528716bee78ec0ee8699031177277d9cff32542c67caf5f4459168"
        + "1335ae0e178f3409a7803db83892dde5b9b7f0c750e24aef077badd678a09b850b84ec1597e4963cb5e675df1c0d6fb618496ecd76c35c798325590c2fb27a5e"
    )
}
