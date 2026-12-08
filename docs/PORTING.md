# iOS 移植工程说明（架构 / 分工 / 现状）

## 0. 结论先行

- iOS 包只能在 macOS 上编。这台 Windows 机器没有 Xcode、没有 iOS SDK，外网 TLS 还被拦，
  所以采用「本地写代码 → GitHub Actions 的 macOS runner 编 → 下载未签名 IPA → Sideloadly 自签装机」。
- runner 用 **macos-15-intel**：`macos-14` / `macos-15` 在这个账号上会被映射成 arm64 配置
  （`macos-14-arm64-us-default is not supported`）并瞬间取消，只有 Intel 版可用。
- 签名/加密算法有黄金样本（`Tests/signing.json`，12 组），CI 里先用 `swiftc` 在 macOS 上跑
  `Tests/SignerOracle/main.swift` 校验，不一致直接失败，不进打包。

## 1. 目录

```
project.yml              XcodeGen 工程（XcodeGen 在 CI 里 brew install）
Info.plist               ATS 放行 http、竖屏+横屏、中文名
Sources/
  App/                   入口与全局状态（后续换成首页/剧场/我的/播放）
  Core/                  对照 kotlin-tv/core（GPL-3.0）
    Support/             Bytes / Digests（含 SM3）/ AES / Json / Http
    Models.swift         Series / Detail / CatalogPage / RepoError …
    Signing/             Constants / ProtoCodec / PlaybackProfile / AesV3 / Signer
    MediaCrypto.swift    内容解密（密钥派生、地址解密、MP4 索引、AES-CTR）
    RemoteVideo.swift    HTTP Range 读流 + 按样本解密
    VideoResourceLoader.swift  AVAssetResourceLoaderDelegate → AVPlayer
Tests/
  signing.json           安卓端钉死的签名黄金样本
  SignerOracle/main.swift 本机可执行校验（CI 第一步）
.github/workflows/ios-build.yml
```

## 2. 分层与数据流

```
UI (SwiftUI/UIKit)
  └── ContentRepository（对应 ContentRepository.kt）
        ├── HttpClient（URLSession 同步封装）
        ├── Signer + PlaybackProfile（请求签名 / 协议档案）
        └── V5Playback 等价逻辑（取址门）
播放：
  ContentRepository.stream(...) -> StreamInfo(url, key, quality)
  RemoteVideo(StreamInfo) ── 读 Range、解 AES-CTR
  VideoResourceLoader（自定义 scheme jiemo://）→ AVPlayer
```

## 3. 移植约定

1. `ByteArray` ↔ `[UInt8]`；`String` 用 UTF-8 直接转字节。
2. **整数**：Kotlin `Int` 是 32 位回绕。Swift 里一律 `Int32`/`UInt32` + `&+ &- &*`，
   或 `Int32(truncatingIfNeeded:)`；不要用 Int 做位运算再强转。
3. `LinkedHashMap` 的顺序会影响签名（query 字节序），Swift 用 `[(String, String)]` 有序数组表达需要顺序的场合。
4. JSON 用 `[String: Any]` + `Dictionary.str/obj/arr/int/bool` 扩展（对照 JSONObject API）。
5. 错误用 `RepoError` / `CoreError`（LocalizedError），文案与安卓一致。
6. 文件头保留 `SPDX-License-Identifier: GPL-3.0-only`。

## 4. 阶段

- [x] 云端出包管线跑通（runner 选型、产物下载）
- [x] Support 层（字节/摘要/AES/JSON/HTTP）
- [x] MediaCrypto / RemoteVideo / VideoResourceLoader（此前已有）
- [ ] Signing 层（Signer/AesV3/ProtoCodec/PlaybackProfile/常量）+ 黄金样本通过
- [ ] ContentRepository（首页/剧场/搜索/详情/取址/设备注册/评论/弹幕）
- [ ] 播放页（AVPlayer + 竖滑换集 + 控制层 + 进度续看）
- [ ] 主界面（首页/剧场/我的/收藏历史/下载）
- [ ] 1:1 细节（自动连播、预约、排序面板、横屏、沉浸）

## 5. 每个阶段的验收

- 编译：CI `xcodebuild` 绿。
- 算法：`swiftc` 跑黄金样本全 PASS。
- 功能：下载 IPA，Sideloadly 装机，手点。
