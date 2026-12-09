// SPDX-License-Identifier: GPL-3.0-only
//
// 下载管理页：已下载剧列表 → 该剧选集 → 点播本地文件。
//
import SwiftUI

struct DownloadsView: View {
    @EnvironmentObject private var app: AppState
    @ObservedObject private var downloads = DownloadManager.shared

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 3)

    var body: some View {
        ZStack(alignment: .top) {
            Theme.bgPage.ignoresSafeArea()

            VStack(spacing: 0) {
                header

                if downloads.items.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "arrow.down.circle")
                            .font(.system(size: 34))
                            .foregroundStyle(Theme.txt3.opacity(0.6))
                        Text("还没有下载，播放页右上角可以下载本集")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.txt3)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.top, 120)
                } else {
                    ScrollView {
                        LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                            ForEach(downloads.seriesGroups(), id: \.id) { group in
                                Button {
                                    app.overlay = .downloadedEpisodes(seriesId: group.id, title: group.title)
                                } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    ZStack(alignment: .bottomLeading) {
                                        RemoteCover(url: group.cover)
                                            .aspectRatio(Theme.coverAspect, contentMode: .fit)
                                            .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
                                        Text("已下载 \(group.count) 集")
                                            .font(.system(size: 9, weight: .medium))
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1.5)
                                            .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.8)))
                                            .padding(5)
                                    }
                                    Text(group.title)
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(Theme.txt2)
                                        .lineLimit(2)
                                }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                        .padding(.bottom, 30)
                    }
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button {
                app.overlay = .none
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 42, height: 42)
                    .contentShape(Rectangle())
            }
            Text("下载管理")
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(.white)
            Spacer()
            if !downloads.items.isEmpty {
                Button("清空") {
                    downloads.clearAll()
                }
                .font(.system(size: 12.5))
                .foregroundStyle(Theme.txt3)
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, 44)
        .padding(.bottom, 10)
    }
}

/// 某部剧的已下载分集（点一下播本地文件）
struct DownloadedEpisodesView: View {
    let seriesId: String
    let title: String

    @EnvironmentObject private var app: AppState
    @ObservedObject private var downloads = DownloadManager.shared

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 5)

    var body: some View {
        ZStack(alignment: .top) {
            Theme.bgPage.ignoresSafeArea()
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Button {
                        app.overlay = .downloads
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 42, height: 42)
                    }
                    Text(title)
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 8)
                .padding(.top, 44)
                .padding(.bottom, 12)

                ScrollView {
                    LazyVGrid(columns: columns, spacing: 8) {
                        ForEach(downloads.items.filter { $0.seriesId == seriesId }) { item in
                            Button {
                                app.playLocal(item)
                            } label: {
                                Text("\(item.ep + 1)")
                                    .font(.system(size: 13.5))
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 40)
                                    .background(RoundedRectangle(cornerRadius: 8).fill(Theme.bgControl))
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button("删除本集", role: .destructive) {
                                    downloads.delete(item)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
        }
    }
}
