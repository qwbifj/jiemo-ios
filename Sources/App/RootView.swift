// SPDX-License-Identifier: GPL-3.0-only
//
// 根视图：三个 tab + 底部导航 + 全屏播放层。
// 不用 NavigationStack —— 播放器实例和列表滚动位置都要一直活着。
//
import SwiftUI

struct RootView: View {
    @EnvironmentObject private var app: AppState

    var body: some View {
        ZStack(alignment: .bottom) {
            Theme.bgPage.ignoresSafeArea()

            Group {
                switch app.tab {
                case .home:
                    HomeView()
                case .theater:
                    TheaterView()
                case .mine:
                    MineView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            navBar
                .opacity(app.navHidden ? 0 : 1)
                .allowsHitTesting(!app.navHidden)

            switch app.overlay {
            case .library(let kind):
                LibraryView(kind: kind)
                    .zIndex(10)
            case .search:
                SearchView()
                    .zIndex(10)
            case .downloads:
                DownloadsView()
                    .zIndex(10)
            case .downloadedEpisodes(let seriesId, let title):
                DownloadedEpisodesView(seriesId: seriesId, title: title)
                    .zIndex(10)
            case .none:
                EmptyView()
            }

            if let session = app.playerSession {
                PlayerView(session: session)
                    .transition(.opacity)
                    .zIndex(20)
            }

            if let hint = app.hint {
                Text(hint)
                    .font(.system(size: 13))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Capsule().fill(Color.black.opacity(0.78)))
                    .padding(.bottom, 120)
                    .zIndex(30)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: app.hint)
        .preferredColorScheme(.dark)
    }

    private var navBar: some View {
        HStack(spacing: 0) {
            navItem(.home, icon: "house.fill", title: "首页")
            navItem(.theater, icon: "play.rectangle.fill", title: "剧场")
            navItem(.mine, icon: "person.fill", title: "我的")
        }
        .frame(height: Theme.navHeight)
        .background(
            LinearGradient(colors: [Color.black.opacity(0.95), .black], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .bottom)
        )
    }

    private func navItem(_ tab: Tab, icon: String, title: String) -> some View {
        Button {
            app.tab = tab
        } label: {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .semibold))
                Text(title)
                    .font(.system(size: 9.5, weight: .medium))
            }
            .foregroundStyle(app.tab == tab ? Theme.brand : Theme.txt3)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
