import SwiftUI
import Combine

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
        case .home: return "house"
        case .discover: return "safari"
        case .transfers: return "arrow.down.circle"
        case .mine: return "person"
        }
    }
}

/// 根视图：不用底部 Tab 栏（宿主 Gnoix 底部已有 Tab 栏，避免重叠）。
/// 导航 = 右下角悬浮按钮展开菜单；按钮在宿主栏上方，内容底部留白，不挡操作。
/// 无弹簧/毛玻璃/重阴影动画，点击即时响应。
struct WenxiRootView: View {
    @State private var page: WenxiPage
    @State private var menuOpen = false
    @StateObject private var transfers = TransferStore()
    @StateObject private var homeState = HomeState()

    init(initialPage: WenxiPage = .home) { _page = State(initialValue: initialPage) }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            WenxiTheme.background.ignoresSafeArea()

            Group {
                switch page {
                case .home: HomePage(state: homeState, transfers: transfers)
                case .discover: DiscoverPage { linkText in
                    homeState.linkText = linkText
                    page = .home
                    homeState.parse()
                }
                case .transfers: TransfersPage(transfers: transfers)
                case .mine: MinePage { linkText in
                    homeState.linkText = linkText
                    page = .home
                    homeState.parse()
                }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if menuOpen {
                Color.black.opacity(0.12)
                    .ignoresSafeArea()
                    .onTapGesture { menuOpen = false }
            }

            VStack(alignment: .trailing, spacing: 12) {
                if menuOpen { menuCard }
                floatingButton
            }
            .padding(.trailing, 18)
            .padding(.bottom, 28) // 抬离宿主底部 Tab 栏，永不重叠
        }
    }

    private var menuCard: some View {
        VStack(spacing: 0) {
            ForEach(WenxiPage.allCases) { item in
                Button {
                    page = item
                    menuOpen = false
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: item.icon)
                            .font(.system(size: 18))
                            .frame(width: 24)
                        Text(item.title).font(.system(size: 16))
                        Spacer()
                        if page == item {
                            Image(systemName: "checkmark")
                                .font(.system(size: 14, weight: .semibold))
                        }
                    }
                    .foregroundStyle(page == item ? WenxiTheme.accent : WenxiTheme.ink)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 13)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if item != WenxiPage.allCases.last {
                    Divider().padding(.leading, 52)
                }
            }
        }
        .frame(width: 190)
        .background(WenxiTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .stroke(WenxiTheme.separator, lineWidth: 0.5))
    }

    private var floatingButton: some View {
        Button {
            menuOpen.toggle()
        } label: {
            Image(systemName: menuOpen ? "xmark" : "line.3.horizontal")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 54, height: 54)
                .background(WenxiTheme.accent)
                .clipShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("文析导航菜单")
    }
}
