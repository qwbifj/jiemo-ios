// SPDX-License-Identifier: GPL-3.0-only
//
// 签名黄金样本验证：用安卓端 core/src/test/resources/signing.json 里钉死的
// 12 组 (ts, url, body) -> (hash, gorgon, helios, medusa)，验证 Swift 移植的逐位一致。
//
// 在 macOS runner 上用 swiftc 编成本机可执行文件跑，不依赖模拟器：
//   swiftc ... Support/*.swift Signing/*.swift Tests/SignerOracle/main.swift -o oracle
//   ./oracle Tests/signing.json
//
import Foundation

setvbuf(stdout, nil, _IONBF, 0)

var failures = 0
var checks = 0

func check(_ name: String, _ actual: String, _ expected: String) {
    checks += 1
    if actual == expected {
        print("PASS \(name)")
    } else {
        failures += 1
        print("FAIL \(name)")
        print("  expected: \(expected)")
        print("  actual  : \(actual)")
    }
}

func checkInt(_ name: String, _ actual: Int, _ expected: Int) {
    check(name, String(actual), String(expected))
}

let arguments = CommandLine.arguments
guard arguments.count > 1 else {
    print("用法: oracle <signing.json>")
    exit(2)
}

let path = arguments[1]
guard let raw = FileManager.default.contents(atPath: path) else {
    print("读不到样本文件: \(path)")
    exit(2)
}
guard let rows = try JSONSerialization.jsonObject(with: raw) as? [[String: Any]] else {
    print("样本格式不对")
    exit(2)
}

// 样本是用旧的内置设备对抓的，签名只能拿同一份身份重放
var oracleDevice = VendorConstants.device
oracleDevice["iid"] = "1905892595382586"
oracleDevice["device_id"] = "1905892595378490"

for (index, row) in rows.enumerated() {
    guard let ts = row["ts"] as? Int,
          let url = row["url"] as? String,
          let expectedHash = row["hash"] as? String,
          let expectedGorgon = row["gorgon"] as? String,
          let expectedHelios = row["helios"] as? String,
          let expectedMedusa = row["medusa"] as? String else {
        print("第 \(index) 行缺字段")
        failures += 1
        continue
    }
    let bodyText = row["body"] as? String
    let body: [UInt8]? = bodyText.map { Array($0.utf8) }
    let query: String
    if let mark = url.firstIndex(of: "?") {
        query = String(url[url.index(after: mark)...])
    } else {
        query = url
    }

    // 和 Kotlin 单测同样的确定性随机源
    var seed: Int64 = 17
    let signer = Signer(
        clock: { Int64(ts) * 1000 },
        processNonce: nil,
        mobileV5: false,
        random: {
            seed = (seed &* 1664525 &+ 1013904223) & 0xffffffff
            return Double(seed) / 4294967296.0
        }
    )

    checkInt("branch[\(index)]", signer.branch(query, body, ts), 0)

    let queryDigest = sm3(Array(query.utf8))
    let bodyDigest = body.map { md5($0) } ?? [UInt8](repeating: 0, count: 16)
    check("hash[\(index)]", hex(signer.hashF13(queryDigest, bodyDigest, ts)), expectedHash)
    check("gorgon[\(index)]", signer.gorgon(query, body, ts, 42131), expectedGorgon)
    check("helios[\(index)]", signer.helios(ts), expectedHelios)
    check("medusa[\(index)]", signer.medusa(url, body, ts, device: oracleDevice), expectedMedusa)
}

print("----")
print("checks: \(checks), failures: \(failures)")
exit(failures == 0 ? 0 : 1)
