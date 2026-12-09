// SPDX-License-Identifier: GPL-3.0-only
//
// 搜索：全屏浮层，输入框 + 搜索历史 + 结果网格（对照 Android 的 openSearch）。
//
import SwiftUI

struct SearchView: View {
    @EnvironmentObject private var app: AppState

    @State private var keyword = ""
    @State private var submitted = ""
    @State private var results: [Series] = []
    @State private var loading = false
    @State private var errorText: String?
    @State private var history: [String] = []
    @FocusState private var focused: Bool

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 3)

    var body: some View {
        ZStack(alignment: .top) {
            Theme.bgPage.ignoresSafeArea()

            VStack(spacing: 0) {
                searchBar

                if !results.isEmpty {
                    resultHeader
                }

                ScrollView {
                    if loading {
                        VStack(spacing: 10) {
                            ProgressView().tint(Theme.brand)
                            Text("搜索中…（站方接口较慢，请稍候）")
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.txt3)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 80)
                    } else if let errorText {
                        ErrorView(message: errorText) { runSearch(submitted, force: true) }
                    } else if results.isEmpty {
                        emptyContent
                    } else {
                        LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                            ForEach(results) { series in
                                Button {
                                    app.openSeries(series)
                                } label: {
                                    SeriesCard(series: series)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.top, 8)
                        .padding(.bottom, 30)
                    }
                }
            }
        }
        .onAppear {
            history = Store.shared.searchHistory
            if ProcessInfo.processInfo.arguments.contains("-search-demo"), results.isEmpty {
                keyword = "都市"
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { submit() }
            }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.txt3)
                TextField("搜索剧名", text: $keyword)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .focused($focused)
                    .foregroundStyle(.white)
                    .onSubmit { submit() }
                if !keyword.isEmpty {
                    Button {
                        keyword = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(Theme.txt3)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 38)
            .background(RoundedRectangle(cornerRadius: 13).fill(Theme.bgControl))

            Button("取消") {
                app.overlay = .none
            }
            .font(.system(size: 14))
            .foregroundStyle(Theme.txt2)
        }
        .padding(.horizontal, 12)
        .padding(.top, 50)
        .padding(.bottom, 10)
    }

    private var resultHeader: some View {
        HStack {
            Text("「\(submitted)」的结果")
                .font(.system(size: 12))
                .foregroundStyle(Theme.txt3)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 4)
    }

    private var emptyContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !history.isEmpty {
                HStack {
                    Text("搜索历史")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.txt2)
                    Spacer()
                    Button("清空") {
                        Store.shared.clearSearchHistory()
                        history = []
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.txt3)
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(history, id: \.self) { word in
                            Button {
                                keyword = word
                                submit()
                            } label: {
                                Text(word)
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(Theme.txt2)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(Capsule().fill(Theme.bgControl))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            } else {
                Text("输入剧名搜索，支持站内全集")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Theme.txt3)
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
    }

    private func submit() {
        let word = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty else { return }
        Store.shared.addSearch(word)
        history = Store.shared.searchHistory
        focused = false
        runSearch(word, force: false)
    }

    private func runSearch(_ word: String, force: Bool) {
        let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        submitted = trimmed
        loading = true
        errorText = nil
        let repo = app.repo
        let queue = app.workQueue
        queue.async {
            do {
                let page = try repo.search(keyword: trimmed, page: 1, type: .short, local: nil)
                DispatchQueue.main.async {
                    loading = false
                    results = page.items
                    if page.items.isEmpty {
                        errorText = "没有找到「\(trimmed)」"
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    loading = false
                    results = []
                    errorText = (error as? LocalizedError)?.errorDescription ?? "搜索失败"
                }
            }
        }
    }
}
