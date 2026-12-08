// SPDX-License-Identifier: GPL-3.0-only
//
// 首页：推荐网格（3 列）+ 真人剧/漫剧切换 + 下拉刷新 + 上拉加载。
//
import SwiftUI

struct SeriesCard: View {
    let series: Series

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ZStack(alignment: .bottomLeading) {
                RemoteCover(url: series.cover)
                    .aspectRatio(Theme.coverAspect, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))

                if !series.badge.isEmpty {
                    Text(series.badge)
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
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct HomeView: View {
    @EnvironmentObject private var app: AppState

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 3)

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                header
                    .padding(.horizontal, 14)
                    .padding(.top, 6)

                if let error = app.home.error, app.home.items.isEmpty {
                    ErrorView(message: error) { app.loadHome(refresh: true) }
                } else if app.home.items.isEmpty && app.home.loading {
                    ProgressView()
                        .tint(Theme.brand)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 80)
                } else {
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                        ForEach(app.home.items) { series in
                            Button {
                                app.openSeries(series)
                            } label: {
                                SeriesCard(series: series)
                            }
                            .buttonStyle(.plain)
                            .onAppear { app.loadMoreHomeIfNeeded(currentItem: series) }
                        }
                    }
                    .padding(.horizontal, 14)
                }

                if app.home.loading && !app.home.items.isEmpty {
                    ProgressView().tint(Theme.brand).frame(maxWidth: .infinity).padding(.vertical, 16)
                }

                Color.clear.frame(height: Theme.navHeight + 12)
            }
        }
        .refreshable { app.loadHome(refresh: true) }
        .onAppear {
            app.loadHome()
            app.checkReservedUpdates()
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("推荐")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(.white)
                Spacer()
                Button {
                    app.overlay = .search
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Theme.txt2)
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
                HStack(spacing: 6) {
                    ForEach([ContentType.short, ContentType.comic], id: \.rawValue) { type in
                        Button {
                            app.switchHomeType(type)
                        } label: {
                            Text(type.label)
                                .font(.system(size: 12.5, weight: app.homeType == type ? .semibold : .regular))
                                .foregroundStyle(app.homeType == type ? Color.black : Theme.txt2)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(Capsule().fill(app.homeType == type ? Theme.brand : Color.white.opacity(0.08)))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }
}

struct ErrorView: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Text(message)
                .font(.system(size: 13.5))
                .foregroundStyle(Theme.txt2)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button(action: retry) {
                Text("重试")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 9)
                    .background(Capsule().fill(Theme.brand))
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
    }
}
