// SPDX-License-Identifier: GPL-3.0-only
//
// 第一版界面：品牌页 + 自检面板。
// 后续替换为首页 / 剧场 / 播放页。
//
import SwiftUI

struct RootView: View {
    @EnvironmentObject private var app: AppState

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 18) {
                Spacer()

                Text("芥末短剧")
                    .font(.system(size: 40, weight: .bold))
                    .foregroundStyle(Color(red: 0.85, green: 0.93, blue: 0.25))

                Text("iOS 版 · 正在移植")
                    .font(.system(size: 15))
                    .foregroundStyle(.white.opacity(0.55))

                Text("版本 \(app.versionText)")
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.35))

                Spacer()

                if !app.statusLines.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(app.statusLines, id: \.self) { line in
                            Text(line)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.75))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(14)
                    .background(Color.white.opacity(0.06))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal, 24)
                }

                Button {
                    app.runSelfCheck()
                } label: {
                    Text("运行自检")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(Color(red: 0.85, green: 0.93, blue: 0.25))
                        .clipShape(Capsule())
                }
                .padding(.horizontal, 40)
                .padding(.bottom, 40)
            }
        }
    }
}

#Preview {
    RootView().environmentObject(AppState.shared)
}
