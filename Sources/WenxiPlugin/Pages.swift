import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 通用头部（图标 + 标题 + 副标题，对齐截图排版）

struct PageHeader: View {
    let title: String
    let subtitle: String
    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(LinearGradient(colors: [WenxiTheme.accent, Color(red: 0.1, green: 0.75, blue: 0.7)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 54, height: 54)
                Image(systemName: "link")
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(.white)
            }
            .shadow(color: WenxiTheme.accent.opacity(0.35), radius: 10, x: 0, y: 5)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 28, weight: .bold)).foregroundStyle(WenxiTheme.ink)
                Text(subtitle).font(.system(size: 14)).foregroundStyle(WenxiTheme.subInk)
            }
            Spacer()
        }
    }
}

struct SearchBar: View {
    @Binding var text: String
    let placeholder: String
    var actionTitle: String = "搜索"
    var onSubmit: () -> Void = {}
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(WenxiTheme.subInk)
            TextField(placeholder, text: $text)
                .font(.system(size: 16))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .onSubmit(onSubmit)
            Button(actionTitle, action: onSubmit)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(WenxiTheme.ink)
        }
        .padding(.horizontal, 18)
        .frame(height: 54)
        .background(WenxiTheme.searchFill)
        .clipShape(Capsule())
    }
}

/// 分类标签 + 下划线指示（对齐截图「真人剧/漫剧/推荐」样式）
struct CategoryTabs: View {
    let items: [String]
    @Binding var selected: Int
    @Namespace private var ns
    var body: some View {
        HStack(spacing: 30) {
            ForEach(items.indices, id: \.self) { i in
                Button { withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { selected = i } } label: {
                    VStack(spacing: 7) {
                        Text(items[i])
                            .font(.system(size: 18, weight: selected == i ? .bold : .medium))
                            .foregroundStyle(selected == i ? WenxiTheme.ink : WenxiTheme.subInk)
                        ZStack {
                            Capsule().fill(Color.clear).frame(width: 26, height: 3.5)
                            if selected == i {
                                Capsule().fill(WenxiTheme.accent).frame(width: 26, height: 3.5)
                                    .matchedGeometryEffect(id: "tabline", in: ns)
                            }
                        }
                    }
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
    }
}

// MARK: - 首页：粘贴链接解析 + 网盘列表

struct HomePage: View {
    @ObservedObject var transfers: TransferStore
    @State private var linkText = ""
    @State private var tab = 0
    @State private var recognized: RecognizedLink?
    @State private var notice: String?

    private let drives = ["百度网盘", "阿里云盘", "夸克", "123云盘", "蓝奏云", "迅雷", "UC网盘", "115", "天翼云盘", "移动云盘", "PikPak", "GitHub"]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                PageHeader(title: "文析", subtitle: "网盘链接，一贴即达")
                SearchBar(text: $linkText, placeholder: "粘贴分享链接或口令", actionTitle: "解析") { parse() }

                HStack(spacing: 12) {
                    pillButton("粘贴剪贴板", icon: "doc.on.clipboard") { paste() }
                    pillButton("清空", icon: "trash") { linkText = ""; recognized = nil; notice = nil }
                    Spacer()
                }

                if let r = recognized { recognizedCard(r) }
                if let notice {
                    Text(notice).font(.system(size: 14)).foregroundStyle(WenxiTheme.subInk)
                }

                CategoryTabs(items: ["网盘", "最近解析", "收藏"], selected: $tab)

                if tab == 0 {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 14)], spacing: 14) {
                        ForEach(drives, id: \.self) { name in
                            VStack(spacing: 10) {
                                Image(systemName: "externaldrive.fill")
                                    .font(.system(size: 24))
                                    .foregroundStyle(WenxiTheme.accent)
                                Text(name).font(.system(size: 14, weight: .medium)).foregroundStyle(WenxiTheme.ink)
                            }
                            .frame(maxWidth: .infinity).padding(.vertical, 18)
                            .wenxiCard()
                        }
                    }
                } else {
                    emptyState(tab == 1 ? "还没有解析记录" : "还没有收藏的分享")
                }
                Spacer(minLength: 110) // 给悬浮按钮留净空
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
        }
    }

    private func pillButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(WenxiTheme.accent)
                .padding(.horizontal, 14).padding(.vertical, 9)
                .background(WenxiTheme.accentSoft)
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func recognizedCard(_ r: RecognizedLink) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "checkmark.seal.fill").foregroundStyle(WenxiTheme.accent)
                Text("已识别：\(r.providerName)").font(.system(size: 17, weight: .bold)).foregroundStyle(WenxiTheme.ink)
                Spacer()
            }
            Text(r.url.absoluteString)
                .font(.system(size: 13)).foregroundStyle(WenxiTheme.subInk)
                .lineLimit(2)
            if let code = r.extractCode {
                Text("提取码：\(code)").font(.system(size: 14, weight: .semibold)).foregroundStyle(WenxiTheme.ink)
            }
            Text("MVP 阶段：链接识别已通，各网盘直链解析逐个接入中。")
                .font(.system(size: 13)).foregroundStyle(WenxiTheme.subInk)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .wenxiCard()
    }

    private func emptyState(_ text: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "tray").font(.system(size: 30)).foregroundStyle(WenxiTheme.subInk)
            Text(text).font(.system(size: 15)).foregroundStyle(WenxiTheme.subInk)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 44)
        .wenxiCard()
    }

    private func paste() {
        #if canImport(UIKit)
        if let s = UIPasteboard.general.string, !s.isEmpty {
            linkText = s
            parse()
        } else { notice = "剪贴板里没有文字" }
        #endif
    }

    private func parse() {
        notice = nil
        recognized = LinkRecognizer.recognize(linkText)
        if recognized == nil { notice = "没识别出网盘链接，检查一下链接或口令是否完整" }
    }
}

// MARK: - 发现：资源搜索（占位，待接搜索源）

struct DiscoverPage: View {
    @State private var keyword = ""
    @State private var tab = 0
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                PageHeader(title: "发现", subtitle: "搜公开分享，找到好资源")
                SearchBar(text: $keyword, placeholder: "搜索资源名，发现好东西")
                CategoryTabs(items: ["全部", "影视", "软件", "文档"], selected: $tab)
                VStack(spacing: 10) {
                    Image(systemName: "safari").font(.system(size: 30)).foregroundStyle(WenxiTheme.subInk)
                    Text("资源搜索源待接入").font(.system(size: 15)).foregroundStyle(WenxiTheme.subInk)
                }
                .frame(maxWidth: .infinity).padding(.vertical, 44)
                .wenxiCard()
                Spacer(minLength: 110)
            }
            .padding(.horizontal, 20).padding(.top, 18)
        }
    }
}

// MARK: - 传输：下载任务

struct TransfersPage: View {
    @ObservedObject var transfers: TransferStore
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                PageHeader(title: "传输", subtitle: "下载任务都在这里")
                if transfers.tasks.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "arrow.down.circle").font(.system(size: 30)).foregroundStyle(WenxiTheme.subInk)
                        Text("暂无下载任务").font(.system(size: 15)).foregroundStyle(WenxiTheme.subInk)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 44)
                    .wenxiCard()
                } else {
                    ForEach(transfers.tasks) { task in
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Image(systemName: "doc.fill").foregroundStyle(WenxiTheme.accent)
                                Text(task.name).font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(WenxiTheme.ink).lineLimit(1)
                                Spacer()
                                Text(task.stateText).font(.system(size: 13)).foregroundStyle(WenxiTheme.subInk)
                            }
                            ProgressView(value: task.progress)
                                .tint(WenxiTheme.accent)
                        }
                        .padding(18)
                        .wenxiCard()
                    }
                }
                Spacer(minLength: 110)
            }
            .padding(.horizontal, 20).padding(.top, 18)
        }
    }
}

// MARK: - 我的：账号 / 收藏 / 设置

struct MinePage: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                PageHeader(title: "我的", subtitle: "账号、收藏与设置")
                VStack(spacing: 0) {
                    row(icon: "person.crop.circle", title: "网盘账号", detail: "未登录")
                    divider
                    row(icon: "star", title: "我的收藏", detail: "")
                    divider
                    row(icon: "clock.arrow.circlepath", title: "解析历史", detail: "")
                    divider
                    row(icon: "gearshape", title: "设置", detail: "")
                    divider
                    row(icon: "info.circle", title: "关于文析插件", detail: "v0.1.0")
                }
                .padding(.vertical, 6)
                .wenxiCard()
                Text("功能参考开源项目 AsterLink / 文析助手（AGPL-3.0），本插件为 SwiftUI 重写。")
                    .font(.system(size: 12)).foregroundStyle(WenxiTheme.subInk)
                Spacer(minLength: 110)
            }
            .padding(.horizontal, 20).padding(.top, 18)
        }
    }

    private var divider: some View {
        Divider().padding(.leading, 58)
    }

    private func row(icon: String, title: String, detail: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 19)).foregroundStyle(WenxiTheme.accent)
                .frame(width: 30)
            Text(title).font(.system(size: 16, weight: .medium)).foregroundStyle(WenxiTheme.ink)
            Spacer()
            if !detail.isEmpty {
                Text(detail).font(.system(size: 14)).foregroundStyle(WenxiTheme.subInk)
            }
            Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold))
                .foregroundStyle(WenxiTheme.subInk)
        }
        .padding(.horizontal, 18).padding(.vertical, 15)
        .contentShape(Rectangle())
    }
}
