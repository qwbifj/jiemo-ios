// SPDX-License-Identifier: GPL-3.0-only
//
// 视觉规格：对照 Android 端 Widgets.kt。Android 的 dp 在 iOS 直接当 pt 用。
//
import SwiftUI

enum Theme {
    // 主色：安卓原版是红 #FF3B30，"芥末"是品牌名，iOS 版改成芥末黄
    static let brand = Color(hex: 0xD9ED40)
    static let brandDeep = Color(hex: 0xB4C42A)
    static let brandOrange = Color(hex: 0xFF7A3D)

    static let bgPage = Color(hex: 0x0C0C0E)
    static let bgCard = Color(hex: 0x17171A)
    static let bgSheet = Color(hex: 0x1C1C20)
    static let bgControl = Color(hex: 0x26262B)
    static let bgRow = Color(hex: 0x2C2C31)

    static let txt1 = Color.white
    static let txt2 = Color.white.opacity(0.8)
    static let txt3 = Color.white.opacity(0.5)

    static let line = Color.white.opacity(0.1)
    static let scrim = Color.black.opacity(0.77)

    /// 网格封面比例（安卓 1.34，iOS 统一 3:4）
    static let coverAspect: CGFloat = 3.0 / 4.0
    static let cardRadius: CGFloat = 8
    static let sheetRadius: CGFloat = 20
    static let navHeight: CGFloat = 58
}

extension Color {
    init(hex: UInt32, alpha: Double = 1) {
        let r = Double((hex >> 16) & 0xff) / 255
        let g = Double((hex >> 8) & 0xff) / 255
        let b = Double(hex & 0xff) / 255
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }
}

extension View {
    /// 压在画面上的文字用阴影，不用遮罩（照 Android :411 的做法）
    func onVideoShadow(_ radius: CGFloat = 3.5, dy: CGFloat = 2) -> some View {
        shadow(color: Color.black.opacity(0.9), radius: radius, x: 0, y: dy)
    }

    func cardBackground(_ radius: CGFloat = Theme.cardRadius) -> some View {
        background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(Theme.bgCard))
    }
}

/// 把秒格式化成 mm:ss / h:mm:ss
func formatTime(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "00:00" }
    let total = Int(seconds)
    let h = total / 3600
    let m = (total % 3600) / 60
    let s = total % 60
    if h > 0 {
        return String(format: "%d:%02d:%02d", h, m, s)
    }
    return String(format: "%02d:%02d", m, s)
}

/// 集数徽标文案：优先用剧的 badge（"全78集"），没有就自己拼
func episodeBadge(_ series: Series, episodeCount: Int) -> String {
    let badge = series.badge.trimmingCharacters(in: .whitespaces)
    if !badge.isEmpty { return badge }
    return episodeCount > 0 ? "全\(episodeCount)集" : ""
}

/// 只有上面两角圆角的面板形状（iOS 15 没有 UnevenRoundedRectangle）
struct TopRoundedShape: Shape {
    var radius: CGFloat = Theme.sheetRadius

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let r = min(radius, min(rect.width, rect.height) / 2)
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        path.addQuadCurve(to: CGPoint(x: rect.minX + r, y: rect.minY),
                          control: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + r),
                          control: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}