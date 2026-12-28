import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// 简洁主题：系统背景 + 一个主色，无渐变、无重阴影、无毛玻璃（延迟与花哨的来源）。
enum WenxiTheme {
    static let accent = Color(red: 0.04, green: 0.52, blue: 0.58)
    static let background = Color(.systemGroupedBackground)
    static let card = Color(.secondarySystemGroupedBackground)
    static let ink = Color.primary
    static let subInk = Color.secondary
    static let separator = Color(.separator)
}
