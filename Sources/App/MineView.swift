// SPDX-License-Identifier: GPL-3.0-only
//
// 我的：头部渐变 + 统计 + 继续观看 + 我的收藏 + 播放设置。
//
import SwiftUI

struct MineView: View {
    @EnvironmentObject private var app: AppState

    @State private var favoriteIds: [String] = []
    @State private var historyIds: [String] = []
    @State private var autoNext = true

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 3)

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                header

                statsRow

                if !historyIds.isEmpty {
                    section(title: "继续观看", ids: historyIds, history: true)
                }

                if !favoriteIds.isEmpty {
                    section(title: "我的收藏", ids: favoriteIds, history: false)
                } else {
                    VStack(spacing: 8) {
                        Text("还没有收藏")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.txt3)
                        Text("播放页右侧的心形按钮可以收藏")
                            .font(.system(size: 11.5))
                            .foregroundStyle(Theme.txt3.opacity(0.7))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 26)
                    .cardBackground()
                    .padding(.horizontal, 16)
                }

                entries

                settings

                Text("红果短剧非官方客户端 · 与官方无关\n仅供学习交流，请勿用于商业用途")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.txt3.opacity(0.6))
                    .multilineTextAlignment(.center)
                    .padding(.bottom, Theme.navHeight + 20)
            }
        }
        .onAppear(perform: reload)
    }

    private func reload() {
        favoriteIds = Store.shared.favoriteIds(limit: 18)
        historyIds = Store.shared.historyIds(limit: 18)
        autoNext = Store.shared.autoNext
    }

    // MARK: - 头部

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                ZStack {
                    Circle().fill(Color.white.opacity(0.12))
                    Image(systemName: "person.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(Theme.brand)
                }
                .frame(width: 54, height: 54)

                VStack(alignment: .leading, spacing: 4) {
                    Text("本地用户")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(.white)
                    Text("芥末短剧 iOS · 无需登录")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.txt3)
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.top, 42)
            .padding(.bottom, 14)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            LinearGradient(colors: [Color(hex: 0x2A1013), Theme.bgPage], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .top)
        )
    }

    // MARK: - 统计

    private var statsRow: some View {
        HStack(spacing: 0) {
            statCell("收藏", "\(favoriteIds.count)")
            statCell("看过", "\(historyIds.count)")
            statCell("清晰度", "1080P")
        }
        .padding(.vertical, 12)
        .cardBackground()
        .padding(.horizontal, 16)
    }

    private func statCell(_ title: String, _ value: String) -> some View {
        VStack(spacing: 4) {
            Text(value)
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(.white)
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(Theme.txt3)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - 网格

    private func section(title: String, ids: [String], history: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)

            LazyVGrid(columns: columns, alignment: .leading, spacing: 10) {
                ForEach(ids, id: \.self) { id in
                    Button {
                        openStored(id: id, history: history)
                    } label: {
                        SeriesCard(series: storedSeries(id: id, history: history))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private func storedSeries(id: String, history: Bool) -> Series {
        let title = history ? Store.shared.historyTitle(id) : Store.shared.favoriteName(id)
        let cover = history ? Store.shared.historyCover(id) : Store.shared.favoriteCover(id)
        return Series(id: id, title: title.isEmpty ? "未知剧集" : title, cover: cover)
    }

    private func openStored(id: String, history: Bool) {
        app.openSeries(storedSeries(id: id, history: history))
    }

    // MARK: - 入口

    private var entries: some View {
        VStack(spacing: 1) {
            entryRow("我的收藏", detail: "\(favoriteIds.count) 部") {
                app.overlay = .library(.favorites)
            }
            entryRow("观看历史", detail: "\(historyIds.count) 部") {
                app.overlay = .library(.history)
            }
            entryRow("我的预约", detail: "\(Store.shared.reservedIds.count) 部") {
                app.overlay = .library(.reservations)
            }
            entryRow("下载管理", detail: "\(DownloadManager.shared.items.count) 集") {
                app.overlay = .downloads
            }
            entryRow("搜索剧集", detail: "") {
                app.overlay = .search
            }
        }
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.bgCard))
        .padding(.horizontal, 16)
    }

    private func entryRow(_ title: String, detail: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.txt2)
                Spacer()
                if !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.txt3)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.txt3)
            }
            .padding(.horizontal, 14)
            .frame(height: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 设置

    private var settings: some View {
        VStack(spacing: 1) {
            HStack {
                Text("自动连播")
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.txt2)
                Spacer()
                Toggle("", isOn: Binding(
                    get: { autoNext },
                    set: { value in
                        autoNext = value
                        Store.shared.autoNext = value
                    }
                ))
                .labelsHidden()
                .tint(Theme.brand)
            }
            .padding(.horizontal, 14)
            .frame(height: 48)

            HStack {
                Text("版本")
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.txt2)
                Spacer()
                Text(app.versionText)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(Theme.txt3)
            }
            .padding(.horizontal, 14)
            .frame(height: 48)

            Button {
                app.clearCache()
            } label: {
                HStack {
                    Text("清除缓存")
                        .font(.system(size: 14))
                        .foregroundStyle(Theme.txt2)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.txt3)
                }
                .padding(.horizontal, 14)
                .frame(height: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.bgCard))
        .padding(.horizontal, 16)
    }
}
