import SwiftUI
import Combine
import WebKit
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 首页状态（解析逻辑与视图分离，异步不卡 UI）

@MainActor
final class HomeState: ObservableObject {
    @Published var linkText = ""
    @Published var parsing = false
    @Published var errorText: String?
    @Published var notice: String?
    @Published var result: ParseResult?
    @Published var link: RecognizedLink?
    @Published var resolvingID: String?
    private var cache: [String: (Date, ParseResult)] = [:]
    /// 目录栈：(标题, parentID, 分享链接) 返回上级用
    @Published var stack: [(title: String, parentID: String, url: URL?)] = []

    func parse() {
        let text = linkText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { errorText = "先粘贴分享链接"; return }
        guard let recognized = LinkRecognizer.recognize(text) else {
            // WebDAV 地址不一定带网盘域名，单独兜底
            if let url = URL(string: text), url.scheme == "https" || url.scheme == "http" {
                startParse(RecognizedLink(provider: .webdav, url: url, extractCode: nil), parentID: "0")
                return
            }
            errorText = "没识别出网盘链接，检查链接或口令是否完整"
            return
        }
        WenxiStore.addHistory(text)
        stack = []
        startParse(recognized, parentID: "0")
    }

    func openDirectory(_ item: CloudItem) {
        guard let link else { return }
        if let current = result {
            stack.append((current.title, current.parentID, link.url))
        }
        if let shareURL = item.shareURL {
            // 蓝奏子文件夹/文件目录：换分享链接解析
            let sub = RecognizedLink(provider: link.provider, url: shareURL,
                                     extractCode: link.extractCode)
            startParse(sub, parentID: "0", keepLink: true)
        } else {
            // 123/GitHub/WebDAV：同链接换 parentID
            startParse(link, parentID: item.id, keepLink: true)
        }
    }

    func goBack() {
        guard let link, let previous = stack.popLast() else { return }
        let back = RecognizedLink(provider: link.provider,
                                  url: previous.url ?? link.url,
                                  extractCode: link.extractCode)
        startParse(back, parentID: previous.parentID, keepLink: true)
    }

    private func startParse(_ recognized: RecognizedLink, parentID: String, keepLink: Bool = false) {
        guard let provider = ProviderRegistry.provider(for: recognized.provider) else {
            errorText = "没识别出这个链接属于哪个网盘，检查链接是否完整"
            result = nil
            return
        }
        if !keepLink { link = recognized } else if link == nil { link = recognized }
        let cacheKey = "\(recognized.url.absoluteString)|\(recognized.extractCode ?? "")|\(parentID)"
        if let (date, cached) = cache[cacheKey], Date().timeIntervalSince(date) < 300 {
            result = cached
            link = recognized
            notice = cached.note
            return
        }
        parsing = true
        errorText = nil
        notice = nil
        Task {
            do {
                let parsed = try await provider.parse(link: recognized, parentID: parentID)
                self.cache[cacheKey] = (Date(), parsed)
                self.result = parsed
                self.link = recognized
                self.notice = parsed.note
            } catch {
                self.errorText = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
            self.parsing = false
        }
    }

    /// 文件项：补直链后回调（下载/复制）
    func resolve(_ item: CloudItem, completion: @escaping (CloudItem) -> Void) {
        guard let link, let provider = ProviderRegistry.provider(for: link.provider) else { return }
        if item.downloadURL != nil { completion(item); return }
        resolvingID = item.id
        Task {
            do {
                let resolved = try await provider.resolveDownload(item: item, link: link)
                if resolved.downloadURL == nil {
                    self.errorText = "没拿到直链，重新解析一次再试"
                } else {
                    completion(resolved)
                }
            } catch {
                self.errorText = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
            self.resolvingID = nil
        }
    }

    func pasteFromClipboard() {
        #if canImport(UIKit)
        if let s = UIPasteboard.general.string, !s.isEmpty {
            linkText = s
            parse()
        } else {
            errorText = "剪贴板里没有文字"
        }
        #endif
    }
}

// MARK: - 通用小组件

struct PageTitle: View {
    let title: String
    var body: some View {
        Text(title)
            .font(.system(size: 26, weight: .bold))
            .foregroundStyle(WenxiTheme.ink)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct EmptyHint: View {
    let icon: String
    let text: String
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 30)).foregroundStyle(WenxiTheme.subInk)
            Text(text).font(.system(size: 15)).foregroundStyle(WenxiTheme.subInk)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }
}

// MARK: - 首页

struct HomePage: View {
    @ObservedObject var state: HomeState
    @ObservedObject var transfers: TransferStore
    @State private var actionItem: CloudItem?
    @State private var toast: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                PageTitle(title: "文析")

                HStack(spacing: 10) {
                    TextField("粘贴分享链接（可带提取码）", text: $state.linkText, axis: .vertical)
                        .font(.system(size: 16))
                        .lineLimit(1...3)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .background(WenxiTheme.card)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    Button(state.parsing ? "解析中" : "解析") { state.parse() }
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .frame(height: 48)
                        .background(state.parsing ? Color.gray : WenxiTheme.accent)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .disabled(state.parsing)
                }

                HStack(spacing: 16) {
                    Button("粘贴剪贴板") { state.pasteFromClipboard() }
                    Button("清空") {
                        state.linkText = ""
                        state.result = nil
                        state.errorText = nil
                        state.stack = []
                    }
                    Spacer()
                    if state.parsing { ProgressView() }
                }
                .font(.system(size: 15))
                .foregroundStyle(WenxiTheme.accent)

                if let error = state.errorText {
                    Text(error)
                        .font(.system(size: 15))
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let toast {
                    Text(toast).font(.system(size: 15)).foregroundStyle(WenxiTheme.accent)
                }

                if let result = state.result {
                    resultSection(result)
                } else if !state.parsing {
                    EmptyHint(icon: "link",
                              text: "支持文析的全部网盘：蓝奏/123/百度/阿里/夸克/UC/迅雷/115/天翼/移动/PikPak/城通/小飞机/光鸭/沃盘/GitHub/WebDAV 等\n各网盘状态在「发现」页")
                }

                Spacer(minLength: 110) // 内容底部留白，避开宿主栏与悬浮按钮
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
        }
        .confirmationDialog(actionItem?.name ?? "", isPresented: Binding(
            get: { actionItem != nil },
            set: { if !$0 { actionItem = nil } }
        ), titleVisibility: .visible) {
            Button("下载") {
                if let item = actionItem { download(item) }
                actionItem = nil
            }
            Button("复制直链") {
                if let item = actionItem { copyLink(item) }
                actionItem = nil
            }
            Button("取消", role: .cancel) { actionItem = nil }
        }
    }

    @ViewBuilder
    private func resultSection(_ result: ParseResult) -> some View {
        HStack(spacing: 8) {
            if !state.stack.isEmpty {
                Button {
                    state.goBack()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 16, weight: .semibold))
                }
                .foregroundStyle(WenxiTheme.accent)
            }
            Text(result.title)
                .font(.system(size: 17, weight: .semibold))
                .lineLimit(1)
            Spacer()
            Text(result.provider.displayName)
                .font(.system(size: 13))
                .foregroundStyle(WenxiTheme.subInk)
        }

        if let note = state.notice {
            Text(note).font(.system(size: 14)).foregroundStyle(WenxiTheme.subInk)
        }

        VStack(spacing: 0) {
            ForEach(result.items) { item in
                Button {
                    if item.isDirectory {
                        state.openDirectory(item)
                    } else {
                        actionItem = item
                    }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: item.isDirectory ? "folder" : "doc")
                            .font(.system(size: 20))
                            .foregroundStyle(WenxiTheme.accent)
                            .frame(width: 26)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.name)
                                .font(.system(size: 16))
                                .foregroundStyle(WenxiTheme.ink)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            let detail = [formatSize(item.size), item.modified]
                                .filter { !$0.isEmpty }.joined(separator: " · ")
                            if !detail.isEmpty {
                                Text(detail).font(.system(size: 13))
                                    .foregroundStyle(WenxiTheme.subInk)
                            }
                        }
                        Spacer()
                        if state.resolvingID == item.id {
                            ProgressView()
                        } else {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(WenxiTheme.subInk)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if item.id != result.items.last?.id {
                    Divider().padding(.leading, 52)
                }
            }
        }
        .background(WenxiTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func download(_ item: CloudItem) {
        state.resolve(item) { resolved in
            guard let url = resolved.downloadURL else { return }
            transfers.download(url: url, name: resolved.name, headers: resolved.headers)
            toast = "已加入传输：\(resolved.name)"
        }
    }

    private func copyLink(_ item: CloudItem) {
        state.resolve(item) { resolved in
            guard let url = resolved.downloadURL else { return }
            #if canImport(UIKit)
            UIPasteboard.general.string = url.absoluteString
            #endif
            toast = "直链已复制（时效短，尽快用）"
        }
    }
}

// MARK: - 发现：各网盘支持状态（真实状态，不占位）

struct DiscoverPage: View {
    var onParse: (String) -> Void
    private let kinds: [ProviderKind] = [
        .lanzou, .pan123, .baidu, .aliyun, .quark, .uc, .xunlei, .pan115,
        .tianyi, .c139, .pikpak, .weiyun, .ctfile, .feijipan, .guangya,
        .wopan, .ilanzou, .github, .webdav,
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                PageTitle(title: "发现")
                Text("各网盘解析支持状态。点任意一行去首页粘贴链接解析；需要登录的在「我的」里登录。")
                    .font(.system(size: 14)).foregroundStyle(WenxiTheme.subInk)

                VStack(spacing: 0) {
                    ForEach(kinds) { kind in
                        Button {
                            onParse("")
                        } label: {
                            HStack(spacing: 12) {
                                Text(kind.displayName)
                                    .font(.system(size: 16))
                                    .foregroundStyle(WenxiTheme.ink)
                                    .frame(width: 92, alignment: .leading)
                                Text(ProviderRegistry.statusText(for: kind))
                                    .font(.system(size: 13))
                                    .foregroundStyle(WenxiTheme.subInk)
                                    .multilineTextAlignment(.leading)
                                Spacer()
                                if WenxiStore.hasLogin(provider: kind) {
                                    Text("已登录").font(.system(size: 12))
                                        .foregroundStyle(WenxiTheme.accent)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if kind != kinds.last { Divider().padding(.leading, 14) }
                    }
                }
                .background(WenxiTheme.card)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                Spacer(minLength: 110)
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
        }
    }
}

// MARK: - 传输

struct TransfersPage: View {
    @ObservedObject var transfers: TransferStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                PageTitle(title: "传输")
                if transfers.tasks.isEmpty {
                    EmptyHint(icon: "arrow.down.circle", text: "暂无下载任务\n在首页解析后点文件下载")
                } else {
                    VStack(spacing: 0) {
                        ForEach(transfers.tasks) { task in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 10) {
                                    Text(task.name)
                                        .font(.system(size: 16))
                                        .lineLimit(1)
                                    Spacer()
                                    Text(task.speedText.isEmpty ? task.stateText
                                         : "\(task.stateText) · \(task.speedText)")
                                        .font(.system(size: 13))
                                        .foregroundStyle(WenxiTheme.subInk)
                                }
                                ProgressView(value: task.progress)
                                    .tint(WenxiTheme.accent)
                                if task.fileURL == nil {
                                    HStack(spacing: 18) {
                                        if task.paused {
                                            Button("继续") { transfers.resume(task.id) }
                                        } else {
                                            Button("暂停") { transfers.pause(task.id) }
                                        }
                                        Button("取消") { transfers.cancel(task.id) }
                                    }
                                    .font(.system(size: 14))
                                    .foregroundStyle(WenxiTheme.accent)
                                }
                                if let fileURL = task.fileURL {
                                    ShareLink(item: fileURL) {
                                        Text("分享/保存文件")
                                            .font(.system(size: 14))
                                            .foregroundStyle(WenxiTheme.accent)
                                    }
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            if task.id != transfers.tasks.last?.id {
                                Divider().padding(.leading, 14)
                            }
                        }
                    }
                    .background(WenxiTheme.card)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    Text("文件保存在插件数据目录的 Downloads 文件夹。")
                        .font(.system(size: 13)).foregroundStyle(WenxiTheme.subInk)
                }
                Spacer(minLength: 110)
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
        }
    }
}

// MARK: - 我的：账号登录 / 历史 / 关于

struct MinePage: View {
    var onParse: (String) -> Void
    @State private var loginKind: ProviderKind?
    @State private var refreshTick = 0
    @State private var webdavAccount = WenxiStore.token(provider: .webdav) ?? ""

    private let loginKinds: [ProviderKind] = [
        .baidu, .aliyun, .quark, .uc, .xunlei, .pan115, .tianyi, .c139,
        .pikpak, .weiyun, .ctfile, .feijipan, .guangya, .wopan, .pan123, .lanzou, .ilanzou,
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                PageTitle(title: "我的")

                Text("网盘账号").font(.system(size: 17, weight: .semibold))
                Text("点开网页登录，登录成功进入网盘页面后点「保存登录状态」，cookie/token 只存本机插件目录。")
                    .font(.system(size: 13)).foregroundStyle(WenxiTheme.subInk)
                VStack(spacing: 0) {
                    ForEach(loginKinds) { kind in
                        Button {
                            loginKind = kind
                        } label: {
                            HStack {
                                Text(kind.displayName)
                                    .font(.system(size: 16))
                                    .foregroundStyle(WenxiTheme.ink)
                                Spacer()
                                Text(WenxiStore.hasLogin(provider: kind) ? "已登录" : "未登录")
                                    .font(.system(size: 13))
                                    .foregroundStyle(WenxiStore.hasLogin(provider: kind)
                                                     ? WenxiTheme.accent : WenxiTheme.subInk)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(WenxiTheme.subInk)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if kind != loginKinds.last { Divider().padding(.leading, 14) }
                    }
                }
                .background(WenxiTheme.card)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .id(refreshTick)

                Text("WebDAV 账号").font(.system(size: 17, weight: .semibold))
                HStack(spacing: 10) {
                    TextField("账号:密码", text: $webdavAccount)
                        .font(.system(size: 15))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .padding(.horizontal, 12).padding(.vertical, 10)
                        .background(WenxiTheme.card)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    Button("保存") {
                        WenxiStore.setToken(provider: .webdav,
                                            token: webdavAccount.isEmpty ? nil : webdavAccount)
                    }
                    .foregroundStyle(WenxiTheme.accent)
                }

                HStack {
                    Text("解析历史").font(.system(size: 17, weight: .semibold))
                    Spacer()
                    if !WenxiStore.history().isEmpty {
                        Button("清空") {
                            WenxiStore.clearHistory()
                            refreshTick += 1
                        }
                        .font(.system(size: 14)).foregroundStyle(WenxiTheme.accent)
                    }
                }
                if WenxiStore.history().isEmpty {
                    Text("还没有解析记录").font(.system(size: 14))
                        .foregroundStyle(WenxiTheme.subInk)
                } else {
                    VStack(spacing: 0) {
                        ForEach(WenxiStore.history(), id: \.self) { entry in
                            Button {
                                onParse(entry)
                            } label: {
                                Text(entry)
                                    .font(.system(size: 14))
                                    .foregroundStyle(WenxiTheme.ink)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 11)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            Divider().padding(.leading, 14)
                        }
                    }
                    .background(WenxiTheme.card)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .id(refreshTick)
                }

                Text("关于").font(.system(size: 17, weight: .semibold))
                Text("文析插件 v0.2.0。解析协议移植自开源项目 文析助手 AsterLink（z7786/wenxi，AGPL-3.0），本插件同为 AGPL-3.0，源码在 GitHub 仓库 xrm0521/gnoix-wenxi-plugin。网盘接口与风控随时可能变化；请只下载你有权下载的文件。")
                    .font(.system(size: 13)).foregroundStyle(WenxiTheme.subInk)

                Spacer(minLength: 110)
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
        }
        .sheet(item: $loginKind) { kind in
            LoginSheet(kind: kind) {
                refreshTick += 1
            }
        }
    }
}

// MARK: - 网页登录（抓 cookie 存本地）

final class LoginWebViewHolder {
    weak var webView: WKWebView?
}

struct LoginSheet: View {
    let kind: ProviderKind
    var onSaved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var saved = false
    @State private var holder = LoginWebViewHolder()

    var body: some View {
        NavigationStack {
            Group {
                if let url = kind.loginURL {
                    LoginWebView(url: url, holder: holder)
                } else {
                    EmptyHint(icon: "person", text: "这个网盘不需要网页登录")
                }
            }
            .navigationTitle("\(kind.displayName)登录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saved ? "已保存" : "保存登录状态") {
                        saveCookies()
                    }
                    .disabled(saved)
                }
            }
        }
    }

    private func saveCookies() {
        WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
            var byHost: [String: [String: String]] = [:]
            for cookie in cookies {
                let host = cookie.domain.hasPrefix(".")
                    ? String(cookie.domain.dropFirst()) : cookie.domain
                byHost[host, default: [:]][cookie.name] = cookie.value
            }
            WenxiStore.setCookies(provider: kind, byHost: byHost)
        }
        // 部分网盘的 token 在 localStorage（迅雷/PikPak/阿里/光鸭/沃盘/小飞机/蓝奏优享）
        let script = """
        (function(){var out={};try{for(var i=0;i<localStorage.length;i++){var k=localStorage.key(i);out[k]=localStorage.getItem(k);}}catch(e){}
        try{for(var i=0;i<sessionStorage.length;i++){var k=sessionStorage.key(i);if(!(k in out))out[k]=sessionStorage.getItem(k);}}catch(e){}
        return JSON.stringify(out);})()
        """
        if let webView = holder.webView {
            webView.evaluateJavaScript(script) { result, _ in
                if let text = result as? String,
                   let data = text.data(using: .utf8),
                   let storage = try? JSONSerialization.jsonObject(with: data)
                    as? [String: String] {
                    Self.extractToken(kind: kind, storage: storage)
                }
                DispatchQueue.main.async {
                    saved = true
                    onSaved()
                }
            }
        } else {
            saved = true
            onSaved()
        }
    }

    /// 从 localStorage 提取各网盘 token，统一存 WenxiStore.token（JSON 或纯字符串）
    static func extractToken(kind: ProviderKind, storage: [String: String]) {
        func jsonDict(_ text: String?) -> [String: Any] {
            guard let text, let data = text.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data)
                    as? [String: Any] else { return [:] }
            return obj
        }
        func saveJSON(_ dict: [String: Any]) {
            guard !dict.isEmpty,
                  let data = try? JSONSerialization.data(withJSONObject: dict) else { return }
            WenxiStore.setToken(provider: kind, token: String(data: data, encoding: .utf8))
        }
        switch kind {
        case .xunlei:
            let cred = jsonDict(storage["credentials_Xqp0kJBXWhwaTpB6"])
            if let access = cred["access_token"] as? String, !access.isEmpty {
                WenxiStore.setToken(provider: kind, token: access)
            }
        case .pikpak:
            var cred = jsonDict(storage["credentials_YUMx5nI8ZU8Ap8pm"])
            if cred.isEmpty {
                for (key, value) in storage
                where key.hasPrefix("credentials_YUMx5nI8ZU8Ap8pm@") {
                    cred = jsonDict(value)
                    if !cred.isEmpty { break }
                }
            }
            if cred["device_id"] == nil {
                cred["device_id"] = storage["deviceid"] ?? storage["_deviceid"]
            }
            let captcha = jsonDict(storage["captcha_YUMx5nI8ZU8Ap8pm"])
            if let token = captcha["captcha_token"] as? String {
                cred["captcha_token"] = token
            }
            saveJSON(cred)
        case .aliyun:
            saveJSON(jsonDict(storage["token"]))
        case .guangya:
            var cred = jsonDict(storage["credentials_aMe-8VSlkrbQXpUR"])
            if cred.isEmpty {
                for (key, value) in storage
                where key.hasPrefix("credentials_aMe-8VSlkrbQXpUR@") {
                    cred = jsonDict(value)
                    if !cred.isEmpty { break }
                }
            }
            if cred["device_id"] == nil {
                cred["device_id"] = storage["swangpan_web_device_id"]
            }
            saveJSON(cred)
        case .wopan:
            var dict = jsonDict(storage["token"])
            if let data = dict["data"] as? [String: Any] { dict = data }
            if dict["access_token"] == nil {
                dict["access_token"] = storage["access_token"] ?? storage["accessToken"]
            }
            if dict["refresh_token"] == nil {
                dict["refresh_token"] = storage["refreshToken"] ?? storage["refresh_token"]
            }
            saveJSON(dict)
        case .feijipan, .ilanzou:
            for key in ["vuex", "disk-pc-vuex", "disk-vuex"] {
                let root = jsonDict(storage[key])
                if let common = root["common"] as? [String: Any],
                   let token = common["appToken"] as? String, !token.isEmpty {
                    var dict: [String: Any] = ["appToken": token]
                    if let uuid = common["uuid"] as? String { dict["uuid"] = uuid }
                    saveJSON(dict)
                    break
                }
            }
        default:
            break
        }
    }
}

struct LoginWebView: UIViewRepresentable {
    let url: URL
    var holder: LoginWebViewHolder
    func makeUIView(context: Context) -> WKWebView {
        let webView = WKWebView(frame: .zero)
        webView.customUserAgent = HTTPClient.desktopUA
        holder.webView = webView
        webView.load(URLRequest(url: url))
        return webView
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {
        holder.webView = uiView
    }
}
