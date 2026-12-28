import Foundation

// 其余网盘 provider（百度/阿里/夸克/UC/迅雷/115/天翼/移动/PikPak/微云/城通/小飞机/光鸭/沃盘/蓝奏优享/WebDAV）
// 协议移植自 文析助手 AsterLink (z7786/wenxi, AGPL-3.0)。

enum ExtraProviders {
    static func provider(for kind: ProviderKind) -> ShareProvider? {
        switch kind {
        case .webdav: return WebDAVProvider()
        case .xunlei: return XunleiProvider()
        case .pan115: return Pan115Provider()
        case .tianyi: return TianyiProvider()
        case .c139: return C139Provider()
        case .baidu: return BaiduProvider()
        case .aliyun: return AliyunProvider()
        case .quark: return QuarkUCProvider(kind: .quark)
        case .uc: return QuarkUCProvider(kind: .uc)
        case .pikpak: return PikPakProvider()
        case .guangya: return GuangyaProvider()
        case .ctfile: return CtfileProvider()
        case .feijipan: return FeijipanProvider()
        case .wopan: return WopanProvider()
        case .weiyun: return WeiyunProvider()
        case .ilanzou: return IlanzouProvider()
        default: return nil
        }
    }
    static func statusText(for kind: ProviderKind) -> String {
        switch kind {
        case .webdav: return "填服务器地址+账号后浏览下载"
        case .xunlei: return "免登录列文件；下载需登录转存"
        case .pan115: return "免登录列文件；下载需登录"
        case .tianyi: return "免登录列文件；下载需登录"
        case .c139: return "免登录列文件；下载需登录转存"
        case .baidu: return "免登录列文件；下载需登录转存"
        case .aliyun: return "免登录列文件；下载需登录转存"
        case .quark: return "免登录列文件；游客可下小文件，大文件需登录"
        case .uc: return "免登录列文件；游客直链先行，失败需登录"
        case .pikpak: return "免登录列文件；下载需登录转存"
        case .guangya: return "免登录列文件；直链看分享者设置，否则登录转存"
        case .ctfile: return "游客解析下载；常需过验证码（插件内暂不能过）"
        case .feijipan: return "免登录列文件+直链（风控较严）"
        case .wopan: return "免登录看根目录；子目录/下载需登录"
        case .weiyun: return "实验性：文析本体不支持微云分享，下载需登录"
        case .ilanzou: return "不支持分享解析；登录后浏览个人盘下载"
        default: return "解析接入中"
        }
    }
}

// MARK: - WebDAV（PROPFIND 列目录，Basic 认证下载）

final class WebDAVProvider: ShareProvider {
    let kind: ProviderKind = .webdav
    private let http = HTTPClient()

    // 链接格式：webdav://user:pass@host/path 或 https://host/path（账号在「我的」里存 token 字段 user:pass）
    func parse(link: RecognizedLink, parentID: String) async throws -> ParseResult {
        var url = link.url
        if parentID != "0", let sub = URL(string: parentID) { url = sub }
        var headers: [String: String] = ["Depth": "1", "Content-Type": "application/xml; charset=utf-8"]
        if let auth = authHeader(for: url) { headers["Authorization"] = auth }
        let body = """
        <?xml version="1.0" encoding="utf-8"?><propfind xmlns="DAV:"><prop><displayname/><getcontentlength/><resourcetype/><getlastmodified/></prop></propfind>
        """.data(using: .utf8)
        let resp = try await http.request("PROPFIND", url, headers: headers, body: body)
        if resp.status == 401 { throw fail("WebDAV 需要账号密码：链接写成 https://账号:密码@服务器/路径，或到「我的」保存") }
        guard resp.status == 207 || resp.status == 200 else {
            throw fail("WebDAV 服务器响应异常（HTTP \(resp.status)）")
        }
        let xml = resp.text
        var items: [CloudItem] = []
        for block in regexAll(#"<(?:\w+:)?response>([\s\S]*?)</(?:\w+:)?response>"#, in: xml) where block.count > 1 {
            let chunk = block[1]
            guard let href = regexFirst(#"<(?:\w+:)?href>([^<]+)</(?:\w+:)?href>"#, in: chunk) else { continue }
            let decodedHref = href.removingPercentEncoding ?? href
            guard let itemURL = URL(string: href, relativeTo: url)?.absoluteURL else { continue }
            if itemURL.path == url.path || itemURL.path + "/" == url.path { continue }
            let isDir = chunk.contains("<collection") || decodedHref.hasSuffix("/")
            let name = regexFirst(#"<(?:\w+:)?displayname>([^<]*)</(?:\w+:)?displayname>"#, in: chunk)
                ?? itemURL.lastPathComponent
            let size = Int64(regexFirst(#"<(?:\w+:)?getcontentlength>(\d+)</(?:\w+:)?getcontentlength>"#,
                                        in: chunk) ?? "") ?? 0
            items.append(CloudItem(id: itemURL.absoluteString,
                                   name: name.removingPercentEncoding ?? name,
                                   size: size, isDirectory: isDir,
                                   modified: regexFirst(#"<(?:\w+:)?getlastmodified>([^<]+)</(?:\w+:)?getlastmodified>"#,
                                                        in: chunk) ?? "",
                                   downloadURL: isDir ? nil : itemURL,
                                   headers: authHeader(for: url).map { ["Authorization": $0] } ?? [:]))
        }
        items.sort { ($0.isDirectory ? 0 : 1, $0.name) < ($1.isDirectory ? 0 : 1, $1.name) }
        return ParseResult(title: url.host ?? "WebDAV", provider: kind, items: items,
                           parentID: url.absoluteString)
    }

    private func authHeader(for url: URL) -> String? {
        if let user = url.user {
            let pass = url.password ?? ""
            let raw = "\(user.removingPercentEncoding ?? user):\(pass.removingPercentEncoding ?? pass)"
            return "Basic " + Data(raw.utf8).base64EncodedString()
        }
        if let saved = WenxiStore.token(provider: .webdav), saved.contains(":") {
            return "Basic " + Data(saved.utf8).base64EncodedString()
        }
        return nil
    }
}
