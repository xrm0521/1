import SwiftUI

/// 文析品牌色：清爽蓝绿（AsterLink 星链感），浅色干净背景 + 大圆角 + 柔和阴影。
enum WenxiTheme {
    static let accent = Color(red: 0.05, green: 0.55, blue: 0.62)      // 青蓝
    static let accentSoft = Color(red: 0.88, green: 0.96, blue: 0.96)  // 选中高亮底
    static let background = Color(red: 0.96, green: 0.97, blue: 0.98)
    static let card = Color.white
    static let ink = Color(red: 0.12, green: 0.14, blue: 0.16)
    static let subInk = Color(red: 0.45, green: 0.48, blue: 0.52)
    static let searchFill = Color(red: 0.90, green: 0.95, blue: 0.95)
    static let cardRadius: CGFloat = 22
}

extension View {
    func wenxiCard() -> some View {
        self
            .background(WenxiTheme.card)
            .clipShape(RoundedRectangle(cornerRadius: WenxiTheme.cardRadius, style: .continuous))
            .shadow(color: .black.opacity(0.06), radius: 16, x: 0, y: 6)
    }
}
