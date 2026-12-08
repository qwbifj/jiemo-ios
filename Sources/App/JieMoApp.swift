// SPDX-License-Identifier: GPL-3.0-only
//
// 芥末短剧 · iOS —— 应用入口
//
import SwiftUI

@main
struct JieMoApp: App {
    @StateObject private var app = AppState.shared

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(app)
                .preferredColorScheme(.dark)
                .statusBarHidden(false)
        }
    }
}
