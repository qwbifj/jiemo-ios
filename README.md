# 芥末短剧 · iOS

安卓手机版（`kotlin-tv/jiemo` + `core`）的 iOS 原生复刻。Swift + UIKit/SwiftUI，工程交给 XcodeGen 生成。

## 出包方式（不用 Mac）

GitHub Actions 的 macOS runner 编未签名 IPA：

```bash
python tools/gh_push.py     # 推代码（GitHub API，绕开本机 TLS 问题）
python tools/gh_run.py      # 触发构建 → 等 → 下载 ipa
```

产物：仓库根目录的 `JieMoTV-unsigned.ipa`，再用 Sideloadly 用自己的 Apple ID 自签装进 iPhone。

## 本机没有的东西

- Windows 上编不了 iOS：没有 Xcode/iOS SDK，也没有 macOS 工具链（这台机器外网 TLS 还被拦截，只能走 Python + GitHub API）。
- 所有编译验证都在云端 runner 完成；本地只写代码。

## 目录

```
project.yml            XcodeGen 工程描述
Info.plist             应用信息（含 ATS 明文放行）
Sources/App/           界面与全局状态
Sources/Core/          解密 / 读流 / AVPlayer 资源加载器
Resources/Assets.xcassets  图标
.github/workflows/ios-build.yml  云 Mac 出包
```
