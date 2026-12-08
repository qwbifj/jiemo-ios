// SPDX-License-Identifier: GPL-3.0-only
//
// 收藏 / 历史 / 预约列表页：3 列网格，从「我的」进入，盖住底部导航。
//
import SwiftUI

struct LibraryView: View {
    let kind: LibraryKind

    @EnvironmentObject private var app: AppState
    @State private var items: [Series] = []
    @State private var episodeLabels: [String: String] = [:]

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 3)

    var body: some View {
        ZStack(alignment: .top) {
            Theme.bgPage.ignoresSafeArea()

            VStack(spacing: 0) {
                header

                if items.isEmpty {
                    emptyView
                } else {
                    ScrollView {
                        LazyVGrid(columns: columns, alignment: .leading, spacing: 10) {
                            ForEach(items) { series in
                                Button {
                                    app.openSeries(series)
                                } label: {
                                    VStack(alignment: .leading, spacing: 5) {
                                        ZStack(alignment: .bottomLeading) {
                                            RemoteCover(url: series.cover)
                                                .aspectRatio(Theme.coverAspect, contentMode: .fit)
                                                .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
                                            if let label = episodeLabels[series.id], !label.isEmpty {
                                                Text(label)
                                                    .font(.system(size: 9, weight: .medium))
                                                    .foregroundStyle(.white)
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 1.5)
                                                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.8)))
                                                    .padding(5)
                                            }
                                        }
                                        Text(series.title)
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(Theme.txt2)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 6)
                        .padding(.bottom, 30)
                    }
                }
            }
        }
        .onAppear(perform: reload)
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
            Text(kind.title)
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(.white)
            Spacer()
            Text("\(items.count) 部")
                .font(.system(size: 12))
                .foregroundStyle(Theme.txt3)
        }
        .padding(.horizontal, 8)
        .padding(.top, 44)
        .padding(.bottom, 10)
    }

    private var emptyView: some View {
        VStack(spacing: 10) {
            Image(systemName: "tray")
                .font(.system(size: 34))
                .foregroundStyle(Theme.txt3.opacity(0.6))
            Text(emptyText)
                .font(.system(size: 13))
                .foregroundStyle(Theme.txt3)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.top, 120)
    }

    private var emptyText: String {
        switch kind {
        case .favorites: return "还没有收藏，播放页右上角可以收藏"
        case .history: return "还没有观看记录"
        case .reservations: return "还没有预约"
        }
    }

    private func reload() {
        let store = Store.shared
        switch kind {
        case .favorites:
            let ids = store.favoriteIds(limit: 200)
            items = ids.map { id in
                Series(id: id,
                       title: store.favoriteName(id).isEmpty ? "未知剧集" : store.favoriteName(id),
                       cover: store.favoriteCover(id))
            }
        case .history:
            let ids = store.historyIds(limit: 200)
            items = ids.map { id in
                Series(id: id,
                       title: store.historyTitle(id).isEmpty ? "未知剧集" : store.historyTitle(id),
                       cover: store.historyCover(id))
            }
            var labels: [String: String] = [:]
            for id in ids {
                let ep = store.historyEpisode(id)
                labels[id] = "看到第 \(ep + 1) 集"
            }
            episodeLabels = labels
        case .reservations:
            let ids = store.reservedIds
            items = ids.map { id in
                Series(id: id,
                       title: store.reservedName(id).isEmpty ? "未知剧集" : store.reservedName(id),
                       cover: store.reservedCover(id))
            }
            var labels: [String: String] = [:]
            for id in ids {
                let season = store.reservedSeason(id)
                labels[id] = season > 0 ? "预约第 \(season) 季" : "已预约"
            }
            episodeLabels = labels
        }
    }
}
