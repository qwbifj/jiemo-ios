// SPDX-License-Identifier: GPL-3.0-only
//
// AES：只做签名需要的 CBC 解密（无填充，和 Kotlin 的 "AES/CBC/NoPadding" 一致）。
// 视频的 CTR 解密在 MediaCrypto 里，不需要这一份。
//
import Foundation
import CommonCrypto

func aesCBCDecrypt(key: [UInt8], iv: [UInt8], data: [UInt8]) -> [UInt8] {
    precondition(data.count % kCCBlockSizeAES128 == 0, "AES-CBC 数据长度必须是 16 的倍数")
    precondition(key.count == 16 || key.count == 24 || key.count == 32, "AES 密钥长度非法")
    precondition(iv.count == kCCBlockSizeAES128, "AES IV 长度非法")
    if data.isEmpty { return [] }

    var out = [UInt8](repeating: 0, count: data.count + kCCBlockSizeAES128)
    var moved = 0
    let status = out.withUnsafeMutableBytes { outBuffer in
        key.withUnsafeBytes { keyBuffer in
            iv.withUnsafeBytes { ivBuffer in
                data.withUnsafeBytes { dataBuffer in
                    CCCrypt(
                        CCOperation(kCCDecrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(0),
                        keyBuffer.baseAddress, key.count,
                        ivBuffer.baseAddress,
                        dataBuffer.baseAddress, data.count,
                        outBuffer.baseAddress, outBuffer.count,
                        &moved
                    )
                }
            }
        }
    }
    precondition(status == kCCSuccess, "AES-CBC 解密失败（\(status)）")
    return Array(out[0..<moved])
}

/// 去掉 PKCS7 填充（Kotlin 端的手工处理）
func stripPKCS7(_ bytes: [UInt8]) -> [UInt8] {
    guard let last = bytes.last else { return bytes }
    let padding = Int(last)
    if padding >= 1, padding <= 16, padding <= bytes.count {
        return Array(bytes[0..<(bytes.count - padding)])
    }
    return bytes
}
