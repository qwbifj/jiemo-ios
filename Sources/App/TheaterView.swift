// SPDX-License-Identifier: GPL-3.0-only
//
// 剧场：分类 tab + 3 列网格（排序面板后续按 5.4 补）。
//
import SwiftUI

struct TheaterView: View {
    @EnvironmentObject private var app: AppState

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 3)

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Text("剧场")
                        .font(.system(size: 22, weight: .bold))
                        .foregroundStyle(.white)
                    Spacer()
                    ForEach([ContentType.short, ContentType.comic], id: \.rawValue) { type in
                        Button {
                            app.switchTheaterType(type)
                        } label: {
                            Text(type.label)
                                .font(.system(size: 12.5, weight: app.theaterType == type ? .semibold : .regular))
                                .foregroundStyle(app.theaterType == type ? Color.black : Theme.txt2)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(Capsule().fill(app.theaterType == type ? Theme.brand : Color.white.opacity(0.08)))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 6)

                if let error = app.theater.error, app.theater.items.isEmpty {
                    ErrorView(message: error) { app.loadTheater(refresh: true) }
                } else if app.theater.items.isEmpty && app.theater.loading {
                    ProgressView().tint(Theme.brand).frame(maxWidth: .infinity).padding(.top, 80)
                } else {
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                        ForEach(app.theater.items) { series in
                            Button {
                                app.openSeries(series)
                            } label: {
                                SeriesCard(series: series)
                            }
                            .buttonStyle(.plain)
                            .onAppear { app.loadMoreTheaterIfNeeded(currentItem: series) }
                        }
                    }
                    .padding(.horizontal, 14)
                }

                if app.theater.loading && !app.theater.items.isEmpty {
                    ProgressView().tint(Theme.brand).frame(maxWidth: .infinity).padding(.vertical, 16)
                }

                Color.clear.frame(height: Theme.navHeight + 12)
            }
        }
        .refreshable { app.loadTheater(refresh: true) }
        .onAppear { app.loadTheater() }
    }
}
