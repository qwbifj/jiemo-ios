// SPDX-License-Identifier: GPL-3.0-only
//
// 剧场：分类 tab + 排序面板（热度/集数/组合）+ 3 列网格。
//
import SwiftUI

struct TheaterView: View {
    @EnvironmentObject private var app: AppState
    @State private var showSort = false

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 3)

    var body: some View {
        ZStack(alignment: .bottom) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    header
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
            .onAppear {
                app.loadTheater()
                if app.autoShowSort {
                    app.autoShowSort = false
                    showSort = true
                }
            }
            .onChange(of: showSort) { shown in
                app.navHidden = shown
            }
            .onDisappear {
                if showSort {
                    showSort = false
                    app.navHidden = false
                }
            }

            if showSort {
                SortPanel(initial: app.theaterSort,
                          onChange: { app.switchTheaterSort($0) },
                          onClose: { showSort = false })
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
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

            HStack(spacing: 6) {
                Button {
                    showSort = true
                } label: {
                    HStack(spacing: 4) {
                        Text(app.theaterSort.label)
                            .font(.system(size: 12.5, weight: .medium))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(app.theaterSort.isDefault ? Theme.txt2 : Theme.brand)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
                Spacer()
            }
        }
    }
}

private struct SortPanel: View {
    let initial: TheaterSort
    let onChange: (TheaterSort) -> Void
    let onClose: () -> Void

    @State private var sort: TheaterSort

    init(initial: TheaterSort, onChange: @escaping (TheaterSort) -> Void, onClose: @escaping () -> Void) {
        self.initial = initial
        self.onChange = onChange
        self.onClose = onClose
        _sort = State(initialValue: initial)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.55)
                .ignoresSafeArea()
                .onTapGesture(perform: onClose)

            VStack(spacing: 0) {
                HStack {
                    Text("排序")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                    Spacer()
                    Button("完成", action: onClose)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Theme.brand)
                }
                .padding(.horizontal, 18)
                .padding(.top, 16)
                .padding(.bottom, 8)

                row(title: "按热度", on: sort.heat) {
                    sort.heat.toggle()
                    apply()
                }

                row(title: "按集数", on: sort.episodes) {
                    sort.episodes.toggle()
                    apply()
                }

                HStack(spacing: 8) {
                    directionChip("集数多优先", active: sort.epDesc) {
                        sort.epDesc = true
                        apply()
                    }
                    directionChip("集数少优先", active: !sort.epDesc) {
                        sort.epDesc = false
                        apply()
                    }
                    Spacer()
                }
                .padding(.horizontal, 18)
                .padding(.top, 10)
                .opacity(sort.episodes ? 1 : 0.35)
                .allowsHitTesting(sort.episodes)

                Text("热度来自站方榜单，集数来自货架，两者都勾选时各占一半综合排序")
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(Theme.txt3)
                    .padding(.horizontal, 18)
                    .padding(.top, 10)
                    .padding(.bottom, 34)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(
                TopRoundedShape()
                    .fill(Theme.bgSheet)
            )
        }
        .ignoresSafeArea(edges: .bottom)
        .frame(width: UIScreen.main.bounds.width, height: UIScreen.main.bounds.height)
        .position(x: UIScreen.main.bounds.width / 2, y: UIScreen.main.bounds.height / 2)
    }

    private func apply() {
        onChange(sort)
    }

    private func row(title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.txt2)
                Spacer()
                Image(systemName: on ? "checkmark.square.fill" : "square")
                    .font(.system(size: 17))
                    .foregroundStyle(on ? Theme.brand : Theme.txt3)
            }
            .padding(.horizontal, 18)
            .frame(height: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func directionChip(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12.5, weight: active ? .semibold : .regular))
                .foregroundStyle(active ? Color.black : Theme.txt2)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Capsule().fill(active ? Theme.brand : Color.white.opacity(0.08)))
        }
        .buttonStyle(.plain)
    }
}
