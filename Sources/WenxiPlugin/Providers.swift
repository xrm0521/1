import Foundation
import CryptoKit

// 各网盘分享解析。协议移植自 文析助手 AsterLink (z7786/wenxi, AGPL-3.0) 的 providers，
// 蓝奏部分另参考 LanzouAPI (MIT) / LanZouCloud-API (MIT) 的页面字段处理。

protocol ShareProvider {
    var kind: ProviderKind { get }
    func parse(link: RecognizedLink, parentID: String) async throws -> ParseResult
    /// 文件项解析直链（列表阶段没直链的在这里补）
    func resolveDownload(item: CloudItem, link: RecognizedLink) async throws -> CloudItem
}

extension ShareProvider {
    func resolveDownload(item: CloudItem, link: RecognizedLink) async throws -> CloudItem { item }
}

enum ProviderRegistry {
    static func provider(for kind: ProviderKind) -> ShareProvider? {
        switch kind {
        case .lanzou: return LanzouProvider()
        case .pan123: return Pan123Provider()
        case .github: return GitHubProvider()
        default: return ExtraProviders.provider(for: kind)
        }
    }
    /// 支持状态说明（发现页展示，不假装）
    static func statusText(for kind: ProviderKind) -> String {
        switch kind {
        case .lanzou: return "免登录解析（单文件/文件夹/提取码）"
        case .pan123: return "免登录列文件；下载需分享方流量包或登录"
        case .github: return "免登录（仓库文件/Release）"
        case .webdav: return "填服务器地址+账号后浏览下载"
        default: return ExtraProviders.statusText(for: kind)
        }
    }
}

// MARK: - 蓝奏云

final class LanzouProvider: ShareProvider {
    let kind: ProviderKind = .lanzou
    private let http = HTTPClient()

    func parse(link: RecognizedLink, parentID: String) async throws -> ParseResult {
        let (pageURL, body) = try await fetchPage(link.url, referer: link.url)
        if isUnavailable(body) { throw fail("蓝奏文件已取消分享或不存在") }
        let page = LanzouPage(body)
        if page.isFolder {
            return try await parseFolder(link: link, pageURL: pageURL, page: page)
        }
        let item = try await resolveSingle(link: link, pageURL: pageURL, page: page)
        return ParseResult(title: item.name, provider: kind, items: [item])
    }

    func resolveDownload(item: CloudItem, link: RecognizedLink) async throws -> CloudItem {
        if item.downloadURL != nil { return item }
        guard let shareURL = item.shareURL else { return item }
        let sub = RecognizedLink(provider: .lanzou, url: shareURL, extractCode: link.extractCode)
        let result = try await parse(link: sub, parentID: "0")
        guard let first = result.items.first else { throw fail("蓝奏解析失败") }
        var merged = item
        merged.downloadURL = first.downloadURL
        merged.headers = first.headers
        if merged.size == 0 { merged.size = first.size }
        return merged
    }

    private func isUnavailable(_ body: String) -> Bool {
        regexFirst(#"(文件(?:夹)?取消分享了|文件(?:夹)?不存在|文件(?:夹)?已取消分享)"#, in: body) != nil
    }

    /// GET 页面：手动跟随重定向 + acw_sc__v2 验证 cookie（文析 lanzou_protocol 的固定变换）
    private func fetchPage(_ start: URL, referer: URL) async throws -> (URL, String) {
        var url = start
        var challenged = Set<String>()
        for _ in 0..<8 {
            let resp = try await http.get(url, referer: referer)
            if [301, 302, 303, 307, 308].contains(resp.status) {
                let location = resp.header("location")
                guard !location.isEmpty, let next = URL(string: location, relativeTo: url)?.absoluteURL
                else { throw fail("蓝奏页面跳转信息不完整") }
                url = next
                continue
            }
            if let cookie = Self.challengeCookie(resp.text), let host = url.host {
                guard challenged.insert(host).inserted else {
                    throw fail("蓝奏需要进一步验证，请在浏览器打开分享页完成验证后重试")
                }
                http.setCookie(host: host, name: "acw_sc__v2", value: cookie)
                continue
            }
            if resp.status == 403 { throw fail("蓝奏分享页面被拦截（HTTP 403），请稍后重试") }
            if resp.status == 429 { throw fail("蓝奏请求过于频繁，请稍后再试") }
            guard (200..<300).contains(resp.status) else {
                throw fail("蓝奏分享页面无法访问（HTTP \(resp.status)），请确认链接后重试")
            }
            return (url, resp.text)
        }
        throw fail("蓝奏页面跳转次数过多，请重新解析")
    }

    static func challengeCookie(_ source: String) -> String? {
        guard let arg = regexFirst(#"var\s+arg1\s*=\s*'([0-9a-f]{40})'"#, in: source) else { return nil }
        let positions = [15,35,29,24,33,16,1,38,10,9,19,31,40,27,22,23,25,13,6,11,39,18,20,8,14,21,32,26,2,30,7,4,17,5,3,28,34,37,12,36]
        let mask = "3000176000856006061501533003690027800375"
        let argChars = Array(arg)
        let shuffled = positions.map { argChars[$0 - 1] }
        let maskChars = Array(mask)
        var out = ""
        for i in stride(from: 0, to: mask.count, by: 2) {
            let a = Int(String(shuffled[i...i+1]), radix: 16) ?? 0
            let b = Int(String(maskChars[i...i+1]), radix: 16) ?? 0
            out += String(format: "%02x", a ^ b)
        }
        return out
    }

    private func resolveSingle(link: RecognizedLink, pageURL: URL, page: LanzouPage) async throws -> CloudItem {
        var downloadPage = page
        var referer = pageURL
        if !page.passwordRequired, let iframe = page.iframe,
           let frameURL = URL(string: iframe, relativeTo: pageURL)?.absoluteURL {
            let (frameFinal, frameBody) = try await fetchPage(frameURL, referer: pageURL)
            if isUnavailable(frameBody) { throw fail("蓝奏文件已取消分享或不存在") }
            downloadPage = LanzouPage(frameBody)
            referer = frameFinal
        }
        if page.passwordRequired && (link.extractCode ?? "").isEmpty {
            throw fail("此蓝奏分享需要提取码，请带上提取码重新解析")
        }
        let fields = try downloadPage.downloadParameters(passcode: link.extractCode)
        let endpoints = downloadPage.ajaxURLs
        guard !endpoints.isEmpty else { throw fail("蓝奏分享页面格式已变化，请稍后重试") }
        var lastStatus = 0
        for endpoint in endpoints {
            guard let api = URL(string: endpoint, relativeTo: referer)?.absoluteURL else { continue }
            let resp = try await http.postForm(api, referer: referer, fields: fields)
            lastStatus = resp.status
            if resp.status == 403 { continue }
            if resp.status == 429 { throw fail("蓝奏请求过于频繁，请稍后再试") }
            guard let json = resp.json else { throw fail("蓝奏返回了验证页面，请稍后重试") }
            guard jsonInt(json, "zt") == 1 else {
                let info = jsonString(json, "inf")
                if info.contains("密码") || info.contains("提取码") {
                    throw fail("蓝奏提取码错误，请检查后重新解析")
                }
                if info.contains("不存在") || info.contains("取消") || info.contains("过期") {
                    throw fail("蓝奏文件已取消分享或不存在")
                }
                throw fail("蓝奏解析失败：\(info.isEmpty ? "请确认链接和提取码" : info)")
            }
            let domain = jsonString(json, "dom")
            let path = jsonString(json, "url")
            guard !domain.isEmpty, !path.isEmpty, path != "0",
                  let jump = URL(string: "\(domain)/file/\(path)") else {
                throw fail("蓝奏未返回有效下载地址，请重新解析")
            }
            var name = jsonString(json, "inf").trimmingCharacters(in: .whitespaces)
            if name.isEmpty || ["0", "1", "null", "ok", "success"].contains(name.lowercased()) {
                name = page.name.isEmpty ? downloadPage.name : page.name
            }
            if name.isEmpty { name = "蓝奏文件" }
            // 跟随跳转拿到最终直链（带 down_ip cookie + 验证确认页处理）
            let direct = try await followDownload(jump, referer: pageURL)
            return CloudItem(id: link.url.absoluteString, name: name, size: page.displaySize,
                             downloadURL: direct,
                             headers: ["Referer": pageURL.absoluteString])
        }
        throw fail("蓝奏解析服务响应异常（HTTP \(lastStatus)），请稍后重试")
    }

    private func followDownload(_ start: URL, referer: URL) async throws -> URL {
        if let host = start.host { http.setCookie(host: host, name: "down_ip", value: "1") }
        var url = start
        var visited = Set<String>()
        for _ in 0..<8 {
            guard visited.insert(url.absoluteString).inserted else {
                throw fail("蓝奏下载地址循环跳转，请重新解析")
            }
            let resp = try await http.request("HEAD", url, referer: referer)
            if [301, 302, 303, 307, 308].contains(resp.status) {
                let location = resp.header("location")
                guard !location.isEmpty,
                      let next = URL(string: location, relativeTo: url)?.absoluteURL
                else { throw fail("蓝奏下载跳转信息不完整") }
                url = next
                continue
            }
            if resp.status == 200 {
                let type = resp.header("content-type").lowercased()
                if type.contains("text/html") {
                    // 可能是验证确认页：GET 拿页面走 down_r(2) 确认
                    let pageResp = try await http.get(url, referer: referer)
                    if let cookie = Self.challengeCookie(pageResp.text), let host = url.host {
                        http.setCookie(host: host, name: "acw_sc__v2", value: cookie)
                        visited.remove(url.absoluteString)
                        continue
                    }
                    if let fields = LanzouPage(pageResp.text).downloadConfirmation {
                        try await Task.sleep(nanoseconds: 2_000_000_000)
                        let confirmURL = url.deletingLastPathComponent().appendingPathComponent("ajax.php")
                        let confirm = try await http.postForm(confirmURL, referer: url, fields: fields)
                        guard let json = confirm.json, jsonInt(json, "zt") == 1,
                              !jsonString(json, "url").isEmpty,
                              jsonString(json, "url") != "?SignError",
                              let next = URL(string: jsonString(json, "url"), relativeTo: url)?.absoluteURL
                        else { throw fail("蓝奏需要进一步验证，请在浏览器打开分享页完成验证后重试") }
                        url = next
                        continue
                    }
                    throw fail("蓝奏返回的是验证页面，请在浏览器打开分享页完成验证后重试")
                }
                return url
            }
            if [403, 404, 410].contains(resp.status) {
                // HEAD 被拒不等于直链失效：把当前地址交给下载器试
                return url
            }
            return url
        }
        throw fail("蓝奏下载跳转次数过多，请重新解析")
    }

    private func parseFolder(link: RecognizedLink, pageURL: URL, page: LanzouPage) async throws -> ParseResult {
        let (endpoint, baseFields) = try page.folderRequest(passcode: link.extractCode)
        guard let api = URL(string: endpoint, relativeTo: pageURL)?.absoluteURL else {
            throw fail("蓝奏文件夹接口地址异常")
        }
        var items: [CloudItem] = []
        var seen = Set<String>()
        for pg in 1...20 {
            var fields = baseFields
            fields["pg"] = String(pg)
            fields["pwd"] = link.extractCode ?? ""
            let resp = try await http.postForm(api, referer: pageURL, fields: fields)
            if resp.status == 403 { throw fail("蓝奏文件夹请求被拦截（HTTP 403），请稍后重试") }
            if resp.status == 429 { throw fail("蓝奏请求过于频繁，请稍后再试") }
            guard let json = resp.json else { throw fail("蓝奏返回了验证页面，请稍后重试") }
            let zt = jsonInt(json, "zt")
            if zt == 2 { break }
            if zt == 3 { throw fail("蓝奏提取码错误，请检查后重新解析") }
            if zt == 4 { throw fail("蓝奏请求过于频繁，请稍后再试") }
            guard zt == 1, let rows = json["text"] as? [[String: Any]] else {
                throw fail("蓝奏文件夹解析失败，请确认分享链接和提取码后重试")
            }
            if rows.isEmpty { break }
            var added = 0
            for row in rows {
                let id = jsonString(row, "id")
                guard id.hasPrefix("i"), seen.insert(id).inserted else { continue }
                var name = jsonString(row, "name_all")
                if name.isEmpty { name = jsonString(row, "name") }
                name = name.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
                let shareURL = URL(string: "/\(id)", relativeTo: pageURL)?.absoluteURL
                items.append(CloudItem(
                    id: id, name: name,
                    size: LanzouPage.size(fromLabel: jsonString(row, "size")),
                    isDirectory: false, modified: jsonString(row, "time"),
                    shareURL: shareURL))
                added += 1
            }
            if added == 0 || rows.count < 50 { break }
        }
        // 子文件夹（VIP 模板 .mbxfolder）
        for sub in page.subfolders {
            guard let subURL = URL(string: sub.url, relativeTo: pageURL)?.absoluteURL,
                  seen.insert(subURL.absoluteString).inserted else { continue }
            items.insert(CloudItem(id: subURL.absoluteString, name: sub.name,
                                   isDirectory: true, shareURL: subURL), at: 0)
        }
        return ParseResult(title: page.folderName, provider: kind, items: items,
                           note: items.isEmpty ? "文件夹是空的" : nil)
    }
}

/// 蓝奏分享页解析（移植自文析 lanzou_protocol.dart，页面脚本只读不执行）
struct LanzouPage {
    let body: String
    let script: String
    let variables: [String: String]

    init(_ body: String) {
        self.body = body
        let rawScript = regexAll(#"<script[^>]*>(.*?)</script>"#, in: body)
            .map { $0.count > 1 ? $0[1] : "" }.joined(separator: "\n")
        script = Self.withoutComments(rawScript)
        var vars: [String: String] = [:]
        for m in regexAll(#"\b([A-Za-z_$][\w$]*)\s*=\s*('(?:\\.|[^'\\])*'|"(?:\\.|[^"\\])*")"#, in: script)
        where m.count > 2 {
            if let value = Self.literal(m[2]), !value.isEmpty { vars[m[1]] = value }
        }
        for m in regexAll(#"\b(?:var|let|const)\s+([A-Za-z_$][\w$]*)\s*=\s*(\d+)\s*(?:;|,|$)"#, in: script)
        where m.count > 2 {
            if vars[m[1]] == nil { vars[m[1]] = m[2] }
        }
        variables = vars
    }

    var passwordRequired: Bool {
        regexFirst(#"(function\s+down_p\s*\()"#, in: script) != nil
            || body.contains("type=\"password\"")
    }
    var folderPasswordRequired: Bool {
        body.contains("pwdload") || body.contains("passwddiv") || body.contains("type=\"password\"")
    }
    var isFolder: Bool {
        regexFirst(#"((?:\burl|['"]url['"])\s*:\s*['"](?:\./|/)?(?:filemoreajax|ajaxfolder)\.php)"#, in: script) != nil
    }
    var iframe: String? {
        regexFirst(#"<iframe[^>]+src=["']([^"']+)"#, in: body)
    }
    var name: String {
        if let v = regexFirst(#"class="n_box_3fn"[^>]*>([^<]+)"#, in: body) {
            let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { return t }
        }
        if let v = variables["filename"], !v.isEmpty { return v }
        if let v = regexFirst(#"<title>([^<]+)</title>"#, in: body) {
            let t = v.replacingOccurrences(of: #"\s*[-—|]\s*蓝奏(云|网盘).*$"#,
                                           with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty && t != "蓝奏云" { return t }
        }
        return ""
    }
    var folderName: String {
        if let title = regexFirst(#"document\.title\s*=\s*([A-Za-z_$][\w$]*)"#, in: script),
           let v = variables[title], !v.isEmpty { return v }
        if let v = regexFirst(#"class="user-title"[^>]*>([^<]+)"#, in: body) {
            let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { return t }
        }
        return name.isEmpty ? "蓝奏云文件夹" : name
    }
    var displaySize: Int64 {
        guard let m = regexAll(#"(?:文件大小|大小)\s*[:：]\s*([0-9]+(?:\.[0-9]+)?)\s*([KMGT]?)(?:i?B)?"#,
                               in: body).first, m.count > 2,
              let value = Double(m[1]) else { return 0 }
        let power = ["", "K", "M", "G", "T"].firstIndex(of: m[2].uppercased()) ?? 0
        return Int64(value * pow(1024.0, Double(power)))
    }
    var subfolders: [(url: String, name: String)] {
        regexAll(#"class="mbxfolder"[\s\S]*?<a[^>]+href=["']([^"']+)["'][^>]*>([\s\S]*?)</a>"#, in: body)
            .compactMap { m in
                guard m.count > 2 else { return nil }
                let label = m[2].replacingOccurrences(of: #"<[^>]+>"#, with: "",
                                                      options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return (url: m[1], name: label.isEmpty ? "子文件夹" : label)
            }
    }

    var ajaxURLs: [String] {
        var aliases: [String: [String]] = [:]
        for m in regexAll(#"\b([A-Za-z_$][\w$]*)\s*=\s*([A-Za-z_$][\w$]*)\s*;"#, in: script) where m.count > 2 {
            aliases[m[1], default: []].append(m[2])
        }
        func resolve(_ name: String, _ seen: Set<String>) -> [String] {
            if seen.count >= 32 || seen.contains(name) { return [] }
            if let literal = variables[name] { return [literal] }
            var values: [String] = []
            for target in (aliases[name] ?? []).reversed() {
                for v in resolve(target, seen.union([name])) where !values.contains(v) {
                    values.append(v)
                }
            }
            return Array(values.prefix(32))
        }
        for m in regexAll(#"(?:\burl|['"]url['"])\s*:\s*('(?:\\.|[^'\\])*'|"(?:\\.|[^"\\])*"|[A-Za-z_$][\w$]*)"#,
                          in: script) where m.count > 1 {
            let token = m[1]
            let values = Self.literal(token).map { [$0] } ?? resolve(token, [])
            let endpoints = values.filter { value in
                guard let url = URL(string: value) else { return false }
                let file = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "file" })?.value ?? ""
                return regexFirst(#"((?:^|/)ajax(?:m|files?)\.php$)"#, in: url.path) != nil
                    && !file.isEmpty && file.allSatisfy(\.isNumber)
            }
            if !endpoints.isEmpty { return endpoints }
        }
        return []
    }

    func downloadParameters(passcode: String?) throws -> [String: String] {
        var objects: [[String: String]] = []
        for m in regexAll(#"\bdata\s*:\s*\{([^{}]*)\}"#, in: script) where m.count > 1 {
            let fields = properties(m[1])
            if fields["action"] == "downprocess" { objects.append(fields) }
        }
        let fields = objects.last(where: { !($0["sign"] ?? "").isEmpty }) ?? [:]
        let sign = fields["sign"] ?? variables["wp_sign"] ?? ""
        guard !sign.isEmpty, !ajaxURLs.isEmpty else {
            throw fail("蓝奏分享页面格式已变化，请稍后重试")
        }
        if passwordRequired {
            guard let passcode, !passcode.isEmpty else {
                throw fail("此蓝奏分享需要提取码，请带上提取码重新解析")
            }
            return ["action": "downprocess", "sign": sign, "p": passcode, "kd": "1"]
        }
        let ajaxData = variables["ajaxdata"] ?? fields["signs"] ?? ""
        let key = fields["websignkey"] ?? ajaxData
        guard !key.isEmpty else { throw fail("蓝奏分享页面缺少下载参数，请稍后重试") }
        var params = ["action": "downprocess", "sign": sign, "websignkey": key,
                      "websign": fields["websign"] ?? "", "kd": "1", "ves": "1"]
        if !ajaxData.isEmpty { params["signs"] = ajaxData }
        return params
    }

    /// 文件夹列表请求：兼容 filemoreajax.php（旧模板）与 ajaxfolder.php（新模板，字段更多）
    func folderRequest(passcode: String?) throws -> (endpoint: String, fields: [String: String]) {
        if folderPasswordRequired && (passcode ?? "").isEmpty {
            throw fail("此蓝奏分享需要提取码，请带上提取码重新解析")
        }
        guard isFolder else { throw fail("蓝奏文件夹页面格式已变化，请稍后重试") }
        var endpoint: String?
        if let m = regexFirst(#"(?:\burl|['"]url['"])\s*:\s*['"]([^'"]*(?:filemoreajax|ajaxfolder)\.php[^'"]*)['"]"#,
                              in: script) {
            endpoint = m
        }
        var fields: [String: String]?
        for m in regexAll(#"(?:\bdata|['"]data['"])\s*:\s*\{([^{}]*)\}"#, in: script) where m.count > 1 {
            let f = properties(m[1])
            if ["lx", "fid", "t", "k"].allSatisfy({ !(f[$0] ?? "").isEmpty }) { fields = f }
        }
        guard let fields else { throw fail("蓝奏文件夹缺少列表参数，请稍后重试") }
        // 只保留页面给的标量字段（去掉 pg/pwd 由调用方填）
        var clean = fields
        clean.removeValue(forKey: "pg")
        clean.removeValue(forKey: "pwd")
        return (endpoint ?? "/filemoreajax.php", clean)
    }

    var downloadConfirmation: [String: String]? {
        guard regexFirst(#"(function\s+down_r\s*\(\s*el\s*\))"#, in: script) != nil,
              regexFirst(#"(\burl\s*:\s*['"](?:\./)?ajax\.php['"])"#, in: script) != nil
        else { return nil }
        for m in regexAll(#"\bdata\s*:\s*\{([^{}]*)\}"#, in: script) where m.count > 1 {
            let fields = properties(m[1])
            if let file = fields["file"], let sign = fields["sign"],
               !file.isEmpty, !sign.isEmpty {
                return ["file": file, "el": "2", "sign": sign]
            }
        }
        return nil
    }

    private func properties(_ source: String) -> [String: String] {
        var result: [String: String] = [:]
        for m in regexAll(#"(?:['"]([A-Za-z_$][\w$]*)['"]|([A-Za-z_$][\w$]*))\s*:\s*('(?:\\.|[^'\\])*'|"(?:\\.|[^"\\])*"|[A-Za-z_$][\w$]*|\d+)"#,
                          in: source) where m.count > 3 {
            let key = m[1].isEmpty ? m[2] : m[1]
            let value = m[3]
            if let literal = Self.literal(value) {
                result[key] = literal
            } else if let resolved = variables[value] {
                result[key] = resolved
            } else if !value.isEmpty, value.allSatisfy(\.isNumber) {
                result[key] = value
            }
        }
        return result
    }

    static func literal(_ token: String) -> String? {
        guard token.count >= 2, let first = token.first, first == "'" || first == "\"" else { return nil }
        let inner = String(token.dropFirst().dropLast())
        var out = ""
        var i = inner.startIndex
        while i < inner.endIndex {
            let c = inner[i]
            if c == "\\" {
                let next = inner.index(after: i)
                guard next < inner.endIndex else { break }
                let e = inner[next]
                switch e {
                case "n": out.append("\n"); i = inner.index(after: next)
                case "r": out.append("\r"); i = inner.index(after: next)
                case "t": out.append("\t"); i = inner.index(after: next)
                case "u":
                    let hexEnd = inner.index(next, offsetBy: 5, limitedBy: inner.endIndex) ?? inner.endIndex
                    let hex = String(inner[inner.index(after: next)..<hexEnd])
                    if let code = UInt32(hex, radix: 16), let scalar = UnicodeScalar(code) {
                        out.append(Character(scalar))
                    }
                    i = hexEnd
                case "x":
                    let hexEnd = inner.index(next, offsetBy: 3, limitedBy: inner.endIndex) ?? inner.endIndex
                    let hex = String(inner[inner.index(after: next)..<hexEnd])
                    if let code = UInt32(hex, radix: 16), let scalar = UnicodeScalar(code) {
                        out.append(Character(scalar))
                    }
                    i = hexEnd
                default:
                    out.append(e); i = inner.index(after: next)
                }
            } else {
                out.append(c)
                i = inner.index(after: i)
            }
        }
        return out
    }

    static func withoutComments(_ source: String) -> String {
        var out = ""
        var quote: Character?
        var i = source.startIndex
        while i < source.endIndex {
            let c = source[i]
            let next = source.index(after: i)
            let n: Character? = next < source.endIndex ? source[next] : nil
            if let q = quote {
                out.append(c)
                if c == "\\", let n {
                    out.append(n)
                    i = source.index(after: next)
                    continue
                }
                if c == q { quote = nil }
                i = next
            } else if c == "'" || c == "\"" || c == "`" {
                quote = c; out.append(c); i = next
            } else if c == "/", n == "/" {
                while i < source.endIndex && source[i] != "\n" { i = source.index(after: i) }
                out.append("\n")
            } else if c == "/", n == "*" {
                var j = source.index(after: next)
                while j < source.endIndex {
                    let after = source.index(after: j)
                    if source[j] == "*", after < source.endIndex, source[after] == "/" {
                        j = source.index(after: after)
                        break
                    }
                    j = after
                }
                i = j
                out.append(" ")
            } else {
                out.append(c); i = next
            }
        }
        return out
    }

    static func size(fromLabel label: String) -> Int64 {
        guard let m = regexAll(#"^\s*([0-9]+(?:\.[0-9]+)?)\s*([KMGT]?)(?:i?B)?\s*$"#,
                               in: label).first, m.count > 2,
              let value = Double(m[1]) else { return 0 }
        let power = ["", "K", "M", "G", "T"].firstIndex(of: m[2].uppercased()) ?? 0
        return Int64(value * pow(1024.0, Double(power)))
    }
}

// MARK: - 123云盘

final class Pan123Provider: ShareProvider {
    let kind: ProviderKind = .pan123
    private let http = HTTPClient()

    static func shareKey(from url: URL) -> String? {
        regexFirst(#"/(?:s|123pan)/([A-Za-z0-9_-]+)"#, in: url.path)
    }

    func parse(link: RecognizedLink, parentID: String) async throws -> ParseResult {
        guard let key = Self.shareKey(from: link.url) else {
            throw fail("123 分享链接缺少分享 Key")
        }
        var items: [CloudItem] = []
        var seen = Set<String>()
        for page in 1...20 {
            let data = try await shareFiles(key: key, password: link.extractCode ?? "",
                                            parent: parentID, page: page)
            let batch = files(from: data, parent: parentID)
            let fresh = batch.filter { seen.insert($0.id).inserted }
            items.append(contentsOf: fresh)
            if batch.isEmpty || fresh.isEmpty || jsonString(data, "Next") == "-1" { break }
        }
        return ParseResult(title: items.first?.name ?? "123 分享", provider: kind,
                           items: items, parentID: parentID)
    }

    private func shareFiles(key: String, password: String, parent: String, page: Int) async throws -> [String: Any] {
        var components = URLComponents(string: "https://yun.123pan.cn/b/api/share/get")!
        var query = [
            URLQueryItem(name: "limit", value: "100"),
            URLQueryItem(name: "next", value: "0"),
            URLQueryItem(name: "orderBy", value: "file_name"),
            URLQueryItem(name: "orderDirection", value: "asc"),
            URLQueryItem(name: "shareKey", value: key),
            URLQueryItem(name: "ParentFileId", value: parent),
            URLQueryItem(name: "Page", value: String(page)),
        ]
        if !password.isEmpty { query.append(URLQueryItem(name: "SharePwd", value: password)) }
        components.queryItems = query
        let resp = try await http.get(components.url!,
                                      headers: ["User-Agent": "Dart/3.12 (dart:io)"])
        guard let json = resp.json else { throw fail("123 响应异常，请稍后重试") }
        try check(json)
        guard let data = json["data"] as? [String: Any] else {
            throw fail("123 文件列表响应不完整，请刷新重试")
        }
        if (data["Expired"] as? Bool) == true { throw fail("123 分享已失效") }
        return data
    }

    private func files(from data: [String: Any], parent: String) -> [CloudItem] {
        let raw: [[String: Any]]
        if let info = data["InfoList"] as? [String: Any] {
            raw = info["list"] as? [[String: Any]] ?? []
        } else {
            raw = (data["InfoList"] as? [[String: Any]]) ?? (data["infoList"] as? [[String: Any]]) ?? []
        }
        return raw.map { j in
            CloudItem(
                id: jsonString(j, "FileId"),
                name: jsonString(j, "FileName"),
                size: jsonInt(j, "Size"),
                isDirectory: jsonInt(j, "Type") == 1,
                modified: jsonString(j, "UpdateAt"),
                extra: ["s3": jsonString(j, "S3KeyFlag"), "etag": jsonString(j, "Etag"),
                        "storage": jsonString(j, "StorageNode")])
        }
    }

    func resolveDownload(item: CloudItem, link: RecognizedLink) async throws -> CloudItem {
        guard let key = Self.shareKey(from: link.url) else { throw fail("123 分享链接无效") }
        let path = "/b/api/share/download/info"
        let (authKey, authValue) = Self.makeSign(path: path)
        let resp = try await http.postJSON(
            URL(string: "https://yun.123pan.cn\(path)")!,
            referer: URL(string: "https://yun.123pan.cn/"),
            object: ["ShareKey": key, "FileID": Int64(item.id) ?? 0,
                     "S3keyFlag": item.extra["s3"] ?? "", "Size": item.size,
                     "Etag": item.extra["etag"] ?? ""],
            headers: ["platform": "web", "app-version": "3",
                      "auth-key": authKey, "auth-value": authValue,
                      "loginuuid": Self.loginUUID()])
        guard let json = resp.json else { throw fail("123 下载接口响应异常") }
        let code = jsonInt(json, "code")
        if code == 5112 {
            throw fail("123 分享方提取流量包不足，免登录下不了。可到「我的」登录 123 账号后再试，或让分享方补流量包")
        }
        if code != 0 {
            let message = jsonString(json, "message")
            throw fail(message.isEmpty ? "123 获取下载链接失败（code=\(code)）" : "123：\(message)")
        }
        guard let data = json["data"] as? [String: Any] else { throw fail("123 没有返回下载信息") }
        let wrapped = jsonString(data, "DownloadUrl")
        guard !wrapped.isEmpty else { throw fail("123 没有返回下载信息") }
        let direct = Self.decodeDownloadURL(wrapped) ?? wrapped
        guard let url = URL(string: direct) else { throw fail("123 返回的下载地址无效") }
        var resolved = item
        resolved.downloadURL = url
        resolved.headers = ["Referer": "https://yun.123pan.cn/"]
        return resolved
    }

    private func check(_ json: [String: Any]) throws {
        let code = jsonInt(json, "code")
        if code == 0 { return }
        if code == 100011 || code == 429 { throw fail("123 请求过于频繁，请稍后重试") }
        let message = jsonString(json, "message")
        throw fail(message.isEmpty ? "123 请求失败（code=\(code)）" : "123：\(message)")
    }

    static func loginUUID() -> String {
        let defaults = UserDefaults.standard
        if let existing = defaults.string(forKey: "wenxi.pan123.loginuuid") { return existing }
        let uuid = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        defaults.set(uuid, forKey: "wenxi.pan123.loginuuid")
        return uuid
    }

    static func crc32(_ value: String) -> String {
        var crc: UInt32 = 0xffffffff
        for byte in value.utf8 {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) == 1 ? (crc >> 1) ^ 0xedb88320 : crc >> 1
            }
        }
        return String((crc ^ 0xffffffff) & 0xffffffff, radix: 16)
    }

    static func makeSign(path: String) -> (String, String) {
        let seconds = Int64(Date().timeIntervalSince1970)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let stamp = Date(timeIntervalSince1970: TimeInterval(seconds + 57600))
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: stamp)
        let minute = String(format: "%04d%02d%02d%02d%02d",
                            c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0)
        let table = Array("adefghlmyijnopkqrstubcvwsz")
        let authKey = crc32(String(minute.map { table[Int(String($0)) ?? 0] }))
        let nonce = Int.random(in: 0..<10_000_000)
        return (authKey, "\(seconds)-\(nonce)-\(crc32("\(seconds)|\(nonce)|\(path)|web|3|\(authKey)"))")
    }

    static func decodeDownloadURL(_ value: String) -> String? {
        let input = value.trimmingCharacters(in: .whitespaces)
        guard !input.isEmpty else { return nil }
        let raw: String
        if input.contains("://") {
            guard let params = URLComponents(string: input)?
                .queryItems?.first(where: { $0.name == "params" })?.value else { return nil }
            raw = params
        } else {
            raw = input
        }
        var padded = raw
        while padded.count % 4 != 0 { padded.append("=") }
        guard let data = Data(base64Encoded: padded),
              let decoded = String(data: data, encoding: .utf8),
              let url = URL(string: decoded),
              ["http", "https"].contains(url.scheme ?? "") else { return nil }
        return decoded
    }
}

// MARK: - GitHub

final class GitHubProvider: ShareProvider {
    let kind: ProviderKind = .github
    private let http = HTTPClient()

    func parse(link: RecognizedLink, parentID: String) async throws -> ParseResult {
        let parts = link.url.path.split(separator: "/").map(String.init)
        guard parts.count >= 2 else { throw fail("GitHub 链接需要是仓库地址，如 github.com/作者/仓库") }
        let owner = parts[0], repo = parts[1].replacingOccurrences(of: ".git", with: "")
        // Release 链接：/owner/repo/releases
        if parts.count >= 3, parts[2] == "releases" {
            return try await releases(owner: owner, repo: repo)
        }
        var path = ""
        var ref = ""
        if parts.count >= 4, parts[2] == "tree" || parts[2] == "blob" {
            ref = parts[3]
            path = parts.dropFirst(4).joined(separator: "/")
        }
        if parentID != "0" { path = parentID }
        var api = "https://api.github.com/repos/\(owner)/\(repo)/contents/\(path)"
        if !ref.isEmpty { api += "?ref=\(ref)" }
        let resp = try await http.get(URL(string: api)!,
                                      headers: ["Accept": "application/vnd.github+json"])
        if resp.status == 404 { throw fail("GitHub 仓库或路径不存在（私有仓库需登录，暂不支持）") }
        if resp.status == 403 { throw fail("GitHub API 限流了，请稍后再试") }
        guard let list = (try? JSONSerialization.jsonObject(with: resp.data)) as? [[String: Any]] else {
            // 单文件
            if let obj = resp.json, jsonString(obj, "type") == "file" {
                let item = CloudItem(id: jsonString(obj, "path"), name: jsonString(obj, "name"),
                                     size: jsonInt(obj, "size"),
                                     downloadURL: URL(string: jsonString(obj, "download_url")))
                return ParseResult(title: item.name, provider: kind, items: [item])
            }
            throw fail("GitHub 响应异常（HTTP \(resp.status)）")
        }
        let items = list.map { j in
            CloudItem(id: jsonString(j, "path"), name: jsonString(j, "name"),
                      size: jsonInt(j, "size"),
                      isDirectory: jsonString(j, "type") == "dir",
                      downloadURL: URL(string: jsonString(j, "download_url")))
        }.sorted { ($0.isDirectory ? 0 : 1, $0.name) < ($1.isDirectory ? 0 : 1, $1.name) }
        return ParseResult(title: "\(owner)/\(repo)", provider: kind, items: items,
                           parentID: path.isEmpty ? "0" : path)
    }

    private func releases(owner: String, repo: String) async throws -> ParseResult {
        let api = "https://api.github.com/repos/\(owner)/\(repo)/releases?per_page=10"
        let resp = try await http.get(URL(string: api)!,
                                      headers: ["Accept": "application/vnd.github+json"])
        guard let list = (try? JSONSerialization.jsonObject(with: resp.data)) as? [[String: Any]] else {
            throw fail("GitHub Release 响应异常（HTTP \(resp.status)）")
        }
        var items: [CloudItem] = []
        for release in list {
            let tag = jsonString(release, "tag_name")
            for asset in (release["assets"] as? [[String: Any]]) ?? [] {
                items.append(CloudItem(
                    id: jsonString(asset, "browser_download_url"),
                    name: "\(tag) · \(jsonString(asset, "name"))",
                    size: jsonInt(asset, "size"),
                    modified: jsonString(asset, "updated_at"),
                    downloadURL: URL(string: jsonString(asset, "browser_download_url"))))
            }
        }
        return ParseResult(title: "\(owner)/\(repo) Releases", provider: kind, items: items,
                           note: items.isEmpty ? "这个仓库没有 Release 附件" : nil)
    }
}
