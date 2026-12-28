import SwiftUI

enum WenxiPage: String, CaseIterable, Identifiable {
    case home, discover, transfers, mine
    var id: String { rawValue }
    var title: String {
        switch self {
        case .home: return "首页"
        case .discover: return "发现"
        case .transfers: return "传输"
        case .mine: return "我的"
        }
    }
    var icon: String {
        switch self {
        case .home: return "house.fill"
        case .discover: return "safari"
        case .transfers: return "arrow.down.circle"
        case .mine: return "person"
        }
    }
}

/// 根视图：刻意不做底部 Tab 栏（宿主 Gnoix 底部已有 Tab 栏，避免重叠）。
/// 导航 = 右下角悬浮按钮，点开向上展开圆角菜单，样式对齐红果插件截图。
struct WenxiRootView: View {
    @State private var page: WenxiPage
    @State private var menuOpen = false
    @StateObject private var transfers = TransferStore()

    init(initialPage: WenxiPage = .home) { _page = State(initialValue: initialPage) }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            WenxiTheme.background.ignoresSafeArea()

            Group {
                switch page {
                case .home: HomePage(transfers: transfers)
                case .discover: DiscoverPage()
                case .transfers: TransfersPage(transfers: transfers)
                case .mine: MinePage()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .transition(.opacity)

            if menuOpen {
                Color.black.opacity(0.08)
                    .ignoresSafeArea()
                    .onTapGesture { closeMenu() }
                    .transition(.opacity)
            }

            VStack(alignment: .trailing, spacing: 14) {
                if menuOpen { menuCard }
                floatingButton
            }
            // 悬浮按钮抬离底部，给宿主 Tab 栏留净空，永不重叠
            .padding(.trailing, 18)
            .padding(.bottom, 26)
        }
        .animation(.spring(response: 0.38, dampingFraction: 0.82), value: menuOpen)
        .animation(.easeInOut(duration: 0.22), value: page)
    }

    private var menuCard: some View {
        VStack(spacing: 4) {
            ForEach(WenxiPage.allCases) { item in
                Button {
                    page = item
                    closeMenu()
                } label: {
                    HStack(spacing: 14) {
                        Image(systemName: item.icon)
                            .font(.system(size: 20, weight: .semibold))
                            .frame(width: 26)
                        Text(item.title)
                            .font(.system(size: 17, weight: .semibold))
                        Spacer()
                    }
                    .foregroundStyle(page == item ? WenxiTheme.accent : WenxiTheme.ink)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 13)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(page == item ? WenxiTheme.accentSoft : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(8)
        .frame(width: 196)
        .background(.ultraThinMaterial)
        .background(Color.white.opacity(0.72))
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .shadow(color: .black.opacity(0.16), radius: 24, x: 0, y: 10)
        .transition(.scale(scale: 0.82, anchor: .bottomTrailing).combined(with: .opacity))
    }

    private var floatingButton: some View {
        Button {
            menuOpen.toggle()
        } label: {
            Image(systemName: menuOpen ? "xmark" : page.icon)
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(WenxiTheme.accent)
                .frame(width: 62, height: 62)
                .background(.ultraThinMaterial)
                .background(Color.white.opacity(0.8))
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .shadow(color: .black.opacity(0.14), radius: 18, x: 0, y: 8)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("文析导航菜单")
    }

    private func closeMenu() { menuOpen = false }
}
