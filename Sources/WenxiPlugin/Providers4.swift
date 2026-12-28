import Foundation
import CryptoKit
import CommonCrypto

// 城通 / 小飞机 / 沃盘 / 微云 / 蓝奏优享。
// 协议移植自 文析助手 AsterLink (z7786/wenxi, AGPL-3.0)，本插件同为 AGPL-3.0。
// 微云与蓝奏优享在文析里不支持分享解析（仅个人盘），此处按官网接口做实验性支持并明确标注。

// MARK: - 城通网盘（游客可解析，常需验证码；直链要等 wait_seconds）

final class CtfileProvider: ShareProvider {
    let kind: ProviderKind = .ctfile
    private let http = HTTPClient()
    private static let webapi = "https://webapi.ctfile.com"

    private func headers() -> [String: String] {
        ["Referer": "https://www.ctfile.com/"]
    }

    /// 分享段：f/file/d/dir/s + id
    private func shareParts(from url: URL) -> (segment: String, id: String)? {
        guard let m = regexAll(#"^/(f|file|d|dir|s)/([A-Za-z0-9]+(?:[-_][A-Za-z0-9]+)*)"#,
                               in: url.path).first, m.count > 2 else { return nil }
        return (m[1], m[2])
    }

    private func infoEndpoint(segment: String) -> String {
        switch segment {
        case "f", "file": return "getfile.php"
        case "d", "dir": return "getdir.php"
        default: return "getshare.php"
        }
    }

    private func fetchInfo(link: RecognizedLink, segment: String, id: String,
                           folderID: String = "", fk: String = "") async throws
        -> [String: Any] {
        let paramName = String(segment.prefix(1))
        var components = URLComponents(string: "\(Self.webapi)/\(infoEndpoint(segment: segment))")!
        var query = [
            URLQueryItem(name: "path", value: segment),
            URLQueryItem(name: paramName, value: id),
            URLQueryItem(name: "passcode", value: link.extractCode
                         ?? queryValue(link.url, ["p"]) ?? ""),
            URLQueryItem(name: "url", value: link.url.absoluteString),
        ]
        if segment != "f" && segment != "file" {
            query.append(URLQueryItem(name: "folder_id", value: folderID))
            query.append(URLQueryItem(name: "fk", value: fk))
        }
        components.queryItems = query
        let resp = try await http.get(components.url!, headers: headers())
        guard let json = resp.json else { throw fail("城通响应异常") }
        let code = jsonInt(json, "code")
        let file = (json["file"] as? [String: Any]) ?? [:]
        if code == 423 {
            let errorType = jsonString(file, "error_type")
            if errorType.hasPrefix("captcha_") {
                throw fail("城通要求先过验证码（\(jsonString(file, "captcha_type"))）：插件内暂不能过验证，请在浏览器打开分享链接完成验证，或换个网络重试")
            }
            throw fail("城通提取码错误或分享需要提取码")
        }
        guard code == 200 else {
            throw fail("城通解析失败（code \(code)）：\(jsonString(json, "message"))")
        }
        return file
    }

    func parse(link: RecognizedLink, parentID: String) async throws -> ParseResult {
        guard let (segment, id) = shareParts(from: link.url) else {
            throw fail("城通分享链接无效")
        }
        // 子目录 parentID: folderId|fk
        var folderID = queryValue(link.url, ["d"]) ?? ""
        var fk = queryValue(link.url, ["fk"]) ?? ""
        if parentID != "0" {
            let parts = parentID.split(separator: "|", omittingEmptySubsequences: false)
                .map(String.init)
            folderID = parts.first ?? ""
            fk = parts.count > 1 ? parts[1] : ""
        }
        let file = try await fetchInfo(link: link, segment: segment, id: id,
                                       folderID: folderID, fk: fk)
        let listURL = jsonString(file, "url")
        let isDir = segment == "d" || segment == "dir" || segment == "s"
            || !listURL.isEmpty && jsonString(file, "file_name").isEmpty
        if !isDir {
            // 单文件
            let name = jsonString(file, "file_name").isEmpty
                ? jsonString(file, "name") : jsonString(file, "file_name")
            let size = jsonInt(file, "file_size_bytes") != 0
                ? jsonInt(file, "file_size_bytes") : jsonInt(file, "file_size")
            let item = CloudItem(
                id: jsonString(file, "file_id"), name: name, size: size,
                extra: ["segment": segment, "share_id": id,
                        "userid": jsonString(file, "userid"),
                        "file_chk": jsonString(file, "file_chk"),
                        "start_time": jsonString(file, "start_time"),
                        "wait_seconds": jsonString(file, "wait_seconds")])
            return ParseResult(title: name.isEmpty ? "城通分享" : name,
                               provider: kind, items: [item])
        }
        // 目录：file.url 是列表接口（aaData HTML 片段）
        guard listURL.hasPrefix("https://webapi.ctfile.com/"),
              let base = URL(string: listURL) else {
            throw fail("城通目录列表地址异常")
        }
        var items: [CloudItem] = []
        var start = 0
        var page = 1
        while page <= 20 {
            var components = URLComponents(url: base, resolvingAgainstBaseURL: false)!
            var query = components.queryItems ?? []
            query.append(URLQueryItem(name: "folder_id",
                                      value: folderID.isEmpty ? "0" : folderID))
            query.append(URLQueryItem(name: "iDisplayStart", value: String(start)))
            query.append(URLQueryItem(name: "iDisplayLength", value: "100"))
            query.append(URLQueryItem(name: "sEcho", value: String(page)))
            components.queryItems = query
            let resp = try await http.get(components.url!, headers: headers())
            guard let json = resp.json else { throw fail("城通目录响应异常") }
            let rows = (json["aaData"] as? [[Any]]) ?? (json["data"] as? [[Any]]) ?? []
            for row in rows {
                let html = row.map { String(describing: $0) }.joined(separator: " ")
                if let item = parseRow(html) { items.append(item) }
            }
            let total = jsonInt(json, "iTotalDisplayRecords") != 0
                ? jsonInt(json, "iTotalDisplayRecords") : jsonInt(json, "recordsFiltered")
            start += rows.count
            if rows.count < 100 || (total > 0 && Int64(start) >= total) { break }
            page += 1
        }
        let title = jsonString(file, "folder_name").isEmpty
            ? "城通分享" : jsonString(file, "folder_name")
        return ParseResult(title: title, provider: kind, items: items,
                           parentID: parentID)
    }

    private func parseRow(_ html: String) -> CloudItem? {
        // 名称：a[title] 或链接文本
        var name = regexFirst(#"title="([^"]+)""#, in: html) ?? ""
        if name.isEmpty {
            name = regexFirst(#"<a[^>]*>([^<]+)</a>"#, in: html) ?? ""
        }
        name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }
        // 子目录 load_subdir(123,'fk')
        if let sub = regexAll(#"load_subdir\((\d+),\s*'([^']*)'\)"#, in: html).first,
           sub.count > 2 {
            return CloudItem(id: "\(sub[1])|\(sub[2])", name: name, isDirectory: true)
        }
        // input value f123 / d123
        let key = regexFirst(#"value="([fd]\d+)""#, in: html) ?? ""
        // href 指向城通分享链接
        let href = regexFirst(#"href="([^"]+)""#, in: html) ?? ""
        if let hrefURL = URL(string: href), let (segment, id) = shareParts(from: hrefURL) {
            let isDir = segment == "d" || segment == "dir" || segment == "s"
            return CloudItem(id: key.isEmpty ? id : String(key.dropFirst()),
                             name: name, isDirectory: isDir,
                             shareURL: isDir ? hrefURL : nil,
                             extra: ["segment": segment, "share_id": id,
                                     "share_url": href])
        }
        if key.hasPrefix("d") {
            return CloudItem(id: String(key.dropFirst()) + "|", name: name,
                             isDirectory: true)
        }
        if key.hasPrefix("f") {
            return CloudItem(id: String(key.dropFirst()), name: name)
        }
        return nil
    }

    func resolveDownload(item: CloudItem, link: RecognizedLink) async throws -> CloudItem {
        // 重新拿新鲜 file_chk / wait_seconds
        var file: [String: Any] = [:]
        if let segment = item.extra["segment"], let shareID = item.extra["share_id"] {
            let subLink = RecognizedLink(
                provider: .ctfile,
                url: URL(string: item.extra["share_url"] ?? "") ?? link.url,
                extractCode: link.extractCode)
            file = try await fetchInfo(link: subLink, segment: segment, id: shareID)
        }
        let userid = jsonString(file, "userid").isEmpty
            ? (item.extra["userid"] ?? "") : jsonString(file, "userid")
        let fileChk = jsonString(file, "file_chk").isEmpty
            ? (item.extra["file_chk"] ?? "") : jsonString(file, "file_chk")
        let startTime = jsonString(file, "start_time").isEmpty
            ? (item.extra["start_time"] ?? "") : jsonString(file, "start_time")
        let wait = jsonInt(file, "wait_seconds") != 0
            ? jsonInt(file, "wait_seconds") : Int64(item.extra["wait_seconds"] ?? "") ?? 0
        let fid = jsonString(file, "file_id").isEmpty ? item.id : jsonString(file, "file_id")
        guard !userid.isEmpty, !fileChk.isEmpty else {
            throw fail("城通直链参数不完整，重新解析后再试")
        }
        if wait > 0 {
            if wait > 120 {
                throw fail("城通要求等待 \(wait) 秒后才能下载，请稍后再点下载")
            }
            try? await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000_000)
        }
        var components = URLComponents(string: "\(Self.webapi)/get_down_url.php")!
        components.queryItems = [
            URLQueryItem(name: "uid", value: userid),
            URLQueryItem(name: "fid", value: fid),
            URLQueryItem(name: "file_chk", value: fileChk),
            URLQueryItem(name: "start_time", value: startTime),
            URLQueryItem(name: "wait_seconds", value: String(wait)),
        ]
        let resp = try await http.get(components.url!, headers: headers())
        guard let json = resp.json, jsonInt(json, "code") == 200 else {
            throw fail("城通取链失败（code \(resp.json.map { jsonInt($0, "code") } ?? -1)）")
        }
        var direct = jsonString(json, "download_url")
        if direct.isEmpty { direct = jsonString(json, "downurl") }
        guard let url = URL(string: direct) else { throw fail("城通未返回直链") }
        var resolved = item
        resolved.downloadURL = url
        resolved.headers = headers()
        return resolved
    }
}

// MARK: - 小飞机网盘（免登录列目录+直链，AES-ECB 加密参数）

final class FeijipanProvider: ShareProvider {
    let kind: ProviderKind = .feijipan
    private let http = HTTPClient()
    private static let key = [UInt8]("dingHao-disk-app".utf8)
    private var uuid = ""

    private func encrypt(_ s: String) -> String {
        aes128(Data(s.utf8), key: Self.key, iv: nil, encrypt: true)
            .map(hexString) ?? ""
    }

    private func decryptHex(_ hex: String) -> String? {
        guard let data = dataFromHex(hex),
              let plain = aes128(data, key: Self.key, iv: nil, encrypt: false)
        else { return nil }
        return String(data: plain, encoding: .utf8)
    }

    private func headers() -> [String: String] {
        ["Origin": "https://www.feijipan.com",
         "Referer": "https://www.feijipan.com/",
         "Accept-Language": "zh-CN"]
    }

    private func commonQuery(extra: Bool = true) -> String {
        let stamp = String(Int64(Date().timeIntervalSince1970 * 1000))
        var q = "uuid=\(uuid)&devType=6&devCode=\(uuid)&devModel=chrome"
            + "&devVersion=153&appVersion=&timestamp=\(encrypt(stamp))"
        if extra { q += "&extra=2" }
        if let token = appToken(), !token.isEmpty {
            q += "&appToken=" + formEscape(token).replacingOccurrences(of: "%3A", with: ":")
        }
        return q
    }

    private func appToken() -> String? {
        let stored = tokenJSON(provider: .feijipan)
        if let token = stored["appToken"] as? String, !token.isEmpty { return token }
        return nil
    }

    private func ensureUUID() async throws {
        if !uuid.isEmpty { return }
        let stored = tokenJSON(provider: .feijipan)
        if let saved = stored["uuid"] as? String, !saved.isEmpty {
            uuid = saved
            return
        }
        let resp = try await http.get(
            URL(string: "https://api.feijipan.com/ws/getUuid?\(commonQuery())")!,
            headers: headers())
        guard let json = resp.json, jsonInt(json, "code") == 200,
              !jsonString(json, "uuid").isEmpty else {
            throw fail("小飞机设备初始化失败（可能被风控，稍后重试）")
        }
        uuid = jsonString(json, "uuid")
    }

    private func shareID(from url: URL) -> String? {
        regexFirst(#"^/s/([A-Za-z0-9]{4,64})/?$"#, in: url.path)
            ?? url.fragment.flatMap { regexFirst(#"/s/([A-Za-z0-9]{4,64})"#, in: $0) }
    }

    func parse(link: RecognizedLink, parentID: String) async throws -> ParseResult {
        guard let shareID = shareID(from: link.url) else {
            throw fail("小飞机分享链接无效")
        }
        try await ensureUUID()
        let code = link.extractCode ?? queryValue(link.url, ["code"]) ?? ""
        var items: [CloudItem] = []
        var page = 1
        while page <= 20 {
            let path: String
            if parentID == "0" {
                path = "/ws/recommend/list?\(commonQuery())&shareId=\(shareID)"
                    + "&code=\(formEscape(code))&offset=\(page)&limit=60&type=0"
            } else {
                path = "/ws/share/list?\(commonQuery())&shareId=\(shareID)"
                    + "&code=\(formEscape(code))&offset=\(page)&limit=60&folderId=\(parentID)"
            }
            let resp = try await http.request(
                "POST", URL(string: "https://api.feijipan.com\(path)")!,
                headers: headers())
            if resp.status == 403 || resp.status == 409 {
                throw fail("小飞机触发访问验证（HTTP \(resp.status)），稍后重试")
            }
            guard let json = resp.json else { throw fail("小飞机响应异常") }
            let status = jsonInt(json, "status")
            if status == 1 || status == 2 { throw fail("小飞机提取码错误或缺失") }
            if status == -1 { throw fail("小飞机分享已失效") }
            guard jsonInt(json, "code") == 200 else {
                throw fail("小飞机列表失败（code \(jsonInt(json, "code"))）")
            }
            var list = (json["list"] as? [[String: Any]]) ?? []
            // 摊平 fileList 嵌套
            var flat: [[String: Any]] = []
            for entry in list {
                if let nested = entry["fileList"] as? [[String: Any]], !nested.isEmpty {
                    flat.append(contentsOf: nested)
                } else {
                    flat.append(entry)
                }
            }
            list = flat
            for j in list {
                let isDir = jsonInt(j, "fileType") == 2
                if isDir {
                    items.append(CloudItem(id: jsonString(j, "folderId"),
                                           name: jsonString(j, "folderName"),
                                           isDirectory: true))
                } else {
                    let kib = Double(jsonString(j, "fileSize")) ?? 0
                    items.append(CloudItem(
                        id: jsonString(j, "fileId"),
                        name: jsonString(j, "fileName"),
                        size: Int64(kib * 1024),
                        extra: ["share_id": shareID, "code": code]))
                }
            }
            let totalPage = jsonInt(json, "totalPage")
            if list.count < 60 || (totalPage > 0 && Int64(page) >= totalPage) { break }
            page += 1
        }
        return ParseResult(title: "小飞机分享", provider: kind, items: items,
                           parentID: parentID)
    }

    func resolveDownload(item: CloudItem, link: RecognizedLink) async throws -> CloudItem {
        try await ensureUUID()
        let shareID = item.extra["share_id"] ?? shareID(from: link.url) ?? ""
        let code = item.extra["code"] ?? link.extractCode ?? ""
        let stamp = String(Int64(Date().timeIntervalSince1970 * 1000))
        let userID = (tokenJSON(provider: .feijipan)["userId"] as? String) ?? ""
        // timestamp 必须与 auth 内 stamp 一致，手动拼 query
        var query = "uuid=\(uuid)&devType=6&devCode=\(uuid)&devModel=chrome"
            + "&devVersion=153&appVersion=&timestamp=\(encrypt(stamp))&extra=2"
        if let token = appToken(), !token.isEmpty {
            query += "&appToken=" + formEscape(token).replacingOccurrences(of: "%3A", with: ":")
        }
        query += "&shareId=\(shareID)&code=\(formEscape(code))&enable=1"
            + "&downloadId=\(encrypt("\(item.id)|\(userID)"))"
            + "&auth=\(encrypt("\(item.id)|\(stamp)"))"
        let resp = try await http.get(
            URL(string: "https://api.feijipan.com/ws/file/download?\(query)")!,
            headers: headers())
        guard let json = resp.json, jsonInt(json, "code") == 200,
              let direct = decryptHex(jsonString(json, "downloadUrl")),
              let url = URL(string: direct) else {
            throw fail("小飞机取链失败（可能被风控或分享失效）")
        }
        var resolved = item
        resolved.downloadURL = url
        resolved.headers = headers()
        return resolved
    }
}

// MARK: - 沃盘（免登录只看根目录；子目录/下载需登录）

final class WopanProvider: ShareProvider {
    let kind: ProviderKind = .wopan
    private let http = HTTPClient()
    private static let origin = "https://panservice.mail.wo.cn"
    private static let appSecret = "XFmi9GS2hzk98jGX"
    private static let iv = [UInt8]("wNSOYIB1k1DjY5lA".utf8)

    private func encryptParam(_ object: [String: Any], key: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        let keyBytes = [UInt8](key.utf8)
        return aes128(data, key: Array(keyBytes.prefix(16)), iv: Self.iv, encrypt: true)?
            .base64EncodedString() ?? ""
    }

    private func decryptData(_ base64: String, key: String) -> Any? {
        guard let data = Data(base64Encoded: base64),
              let plain = aes128(data, key: Array([UInt8](key.utf8).prefix(16)),
                                 iv: Self.iv, encrypt: false)
        else { return nil }
        return try? JSONSerialization.jsonObject(with: plain)
    }

    private func dispatcher(channel: String, key: String, body: [String: Any],
                            headers extra: [String: String] = [:]) async throws -> Any {
        let resTime = Int64(Date().timeIntervalSince1970 * 1000)
        let reqSeq = Int.random(in: 100000...189999)
        let sign = md5Hex("\(key)\(resTime)\(reqSeq)\(channel)")
        let payload: [String: Any] = [
            "header": ["key": key, "resTime": resTime, "reqSeq": reqSeq,
                       "channel": channel, "sign": sign,
                       "version": ""] as [String: Any],
            "body": body,
        ]
        var h = ["Origin": Self.origin,
                 "Referer": "\(Self.origin)/h5/wocloudshare/"]
        for (k, v) in extra { h[k] = v }
        let resp = try await http.postJSON(
            URL(string: "\(Self.origin)/\(channel)/dispatcher")!,
            object: payload, headers: h)
        guard let json = resp.json,
              let rsp = json["RSP"] as? [String: Any] else {
            throw fail("沃盘响应异常")
        }
        let rspCode = jsonString(rsp, "RSP_CODE")
        if rspCode == "130013" { throw fail("沃盘分享已删除或取消") }
        guard rspCode == "0000" || rspCode.isEmpty else {
            throw fail("沃盘接口失败（\(rspCode)）：\(jsonString(rsp, "RSP_DESC"))")
        }
        return rsp["DATA"] ?? ""
    }

    /// 短链跳转拿 shareId/shareCode/clientId
    private func resolveShare(link: RecognizedLink) async throws
        -> (shareID: String, code: String, clientID: String) {
        if let shareID = queryValue(link.url, ["shareId", "surl"]), !shareID.isEmpty {
            return (shareID, link.extractCode
                    ?? queryValue(link.url, ["shareCode"]) ?? "",
                    queryValue(link.url, ["clientId"]) ?? "1001000035")
        }
        var url = link.url
        if url.host == "pan.wo.cn" {
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
            components.host = "panservice.mail.wo.cn"
            url = components.url ?? url
        }
        for _ in 0..<6 {
            let resp = try await http.get(url, headers: ["Referer": "https://pan.wo.cn/"])
            if [301, 302, 303, 307, 308].contains(resp.status) {
                let location = resp.header("location")
                guard let next = URL(string: location, relativeTo: url)?.absoluteURL
                else { break }
                if let shareID = queryValue(next, ["shareId", "surl"]), !shareID.isEmpty {
                    return (shareID, link.extractCode
                            ?? queryValue(next, ["shareCode"]) ?? "",
                            queryValue(next, ["clientId"]) ?? "1001000035")
                }
                url = next
                continue
            }
            break
        }
        throw fail("沃盘短链解析失败，确认链接完整")
    }

    private func accessToken() -> String {
        let stored = tokenJSON(provider: .wopan)
        return (stored["access_token"] as? String)
            ?? (stored["accessToken"] as? String)
            ?? WenxiStore.token(provider: .wopan) ?? ""
    }

    private func loginCall(key: String, params: [String: Any]) async throws -> Any {
        let access = accessToken()
        guard access.count >= 16 else {
            throw fail("沃盘此操作需要登录：到「我的」打开沃盘登录并保存登录状态")
        }
        var merged = params
        merged["clientId"] = "1001000035"
        let body: [String: Any] = [
            "secret": true,
            "param": encryptParam(merged, key: String(access.prefix(16))),
        ]
        let data = try await dispatcher(
            channel: "wohome", key: key, body: body,
            headers: ["Accesstoken": access, "Origin": "https://pan.wo.cn",
                      "Referer": "https://pan.wo.cn/"])
        if let encrypted = data as? String {
            return decryptData(encrypted, key: String(access.prefix(16))) ?? [String: Any]()
        }
        return data
    }

    func parse(link: RecognizedLink, parentID: String) async throws -> ParseResult {
        let (shareID, code, clientID) = try await resolveShare(link: link)
        if parentID != "0" {
            // 子目录需登录
            let data = try await loginCall(key: "QueryShareFiles",
                                           params: ["directoryId": parentID,
                                                    "id": shareID])
            let files = ((data as? [String: Any])?["files"] as? [[String: Any]]) ?? []
            return ParseResult(title: "沃盘分享", provider: kind,
                               items: files.map { item(from: $0, shareID: shareID) },
                               parentID: parentID)
        }
        let body: [String: Any] = [
            "clientId": clientID, "secret": true, "secretType": "ClientSecret",
            "param": encryptParam(["shareId": shareID, "shareCode": code],
                                  key: Self.appSecret),
        ]
        let data = try await dispatcher(channel: "100002", key: "ShareFileDetail",
                                        body: body)
        guard let encrypted = data as? String,
              let decoded = decryptData(encrypted, key: Self.appSecret) else {
            throw fail("沃盘分享数据解密失败")
        }
        let list = (decoded as? [[String: Any]])
            ?? ((decoded as? [String: Any])?["files"] as? [[String: Any]]) ?? []
        let items = list.map { item(from: $0, shareID: shareID) }
        let note = accessToken().isEmpty
            ? "免登录只能看根目录；进子目录和下载需先到「我的」登录沃盘" : nil
        return ParseResult(title: "沃盘分享", provider: kind, items: items, note: note)
    }

    private func item(from j: [String: Any], shareID: String) -> CloudItem {
        let isDir = jsonString(j, "type") == "0"
        let name = jsonString(j, "name").isEmpty
            ? jsonString(j, "fileName") : jsonString(j, "name")
        let size = jsonInt(j, "fileSize") != 0 ? jsonInt(j, "fileSize") : jsonInt(j, "size")
        return CloudItem(id: jsonString(j, "id"), name: name, size: size,
                         isDirectory: isDir,
                         extra: ["fid": jsonString(j, "fid"), "share_id": shareID])
    }

    func resolveDownload(item: CloudItem, link: RecognizedLink) async throws -> CloudItem {
        let fid = item.extra["fid"] ?? ""
        guard !fid.isEmpty else { throw fail("沃盘文件标识缺失，重新解析后再试") }
        let data = try await loginCall(key: "GetDownloadUrlV2",
                                       params: ["type": "1", "fidList": [fid]])
        var direct = ""
        if let list = data as? [[String: Any]] {
            for entry in list where jsonString(entry, "fid") == fid
                || list.count == 1 {
                direct = jsonString(entry, "downloadUrl")
                if !direct.isEmpty { break }
            }
        } else if let dict = data as? [String: Any] {
            direct = jsonString(dict, "downloadUrl")
        }
        guard let url = URL(string: direct), !direct.isEmpty else {
            throw fail("沃盘取链失败（登录可能已失效，请重新登录）")
        }
        var resolved = item
        resolved.downloadURL = url
        resolved.headers = ["Referer": "https://pan.wo.cn/"]
        return resolved
    }
}

// MARK: - 腾讯微云（文析不支持分享解析；官网免登录接口实验性支持）

final class WeiyunProvider: ShareProvider {
    let kind: ProviderKind = .weiyun
    private let http = HTTPClient()

    private func shareKey(from url: URL) -> String? {
        regexFirst(#"^/(?:s/)?([A-Za-z0-9_-]+)"#, in: url.path)
    }

    func parse(link: RecognizedLink, parentID: String) async throws -> ParseResult {
        guard let key = shareKey(from: link.url) else { throw fail("微云分享链接无效") }
        let stamp = Int64(Date().timeIntervalSince1970 * 1000)
        let reqHeader: [String: Any] = [
            "seq": stamp, "type": 1, "cmd": 12002, "appid": 30113, "version": 3,
            "major_version": 3, "minor_version": 3, "fix_version": 3,
            "wx_openid": "", "user_flag": 0,
        ]
        let tokenInfo: [String: Any] = ["token_type": 0, "login_key_type": 1,
                                        "login_key_value": ""]
        let extHead: [String: Any] = [
            "token_info": tokenInfo,
            "language_info": ["language_type": 2052] as [String: Any],
        ]
        let shareBody: [String: Any] = [
            "share_pwd": link.extractCode ?? "", "share_key": key,
        ]
        let reqBody: [String: Any] = [
            "ReqMsg_body": [
                "ext_req_head": extHead,
                ".weiyun.WeiyunShareViewMsgReq_body": shareBody,
            ] as [String: Any],
        ]
        func jsonText(_ object: [String: Any]) -> String {
            (try? JSONSerialization.data(withJSONObject: object))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        }
        let resp = try await http.postJSON(
            URL(string: "https://share.weiyun.com/webapp/json/weiyunShareNoLogin/WeiyunShareView?g_tk=0&_=\(stamp)")!,
            referer: link.url,
            object: ["req_header": jsonText(reqHeader), "req_body": jsonText(reqBody)],
            headers: ["Cookie": "wyctoken=0"])
        guard let json = resp.json else {
            throw fail("微云分享接口无响应（腾讯风控可能拦截，请在浏览器打开分享链接）")
        }
        // 响应信封：data/result -> rsp_body -> RspMsg_body -> .weiyun.WeiyunShareViewMsgRsp_body
        var node: Any = json
        for step in ["data", "result"] {
            if let dict = node as? [String: Any], let next = dict[step] {
                node = next
                break
            }
        }
        if let text = node as? String,
           let data = text.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) {
            node = obj
        }
        var items: [CloudItem] = []
        collectFiles(node, into: &items)
        if items.isEmpty {
            throw fail("微云分享解析未拿到文件列表（文析本体也不支持微云分享；可到「我的」登录微云后从个人盘下载，或在浏览器打开链接）")
        }
        return ParseResult(title: "微云分享", provider: kind, items: items,
                           note: "微云分享为实验性支持；下载大概率需登录")
    }

    /// 递归找文件项（字段名未实测，宽容匹配）
    private func collectFiles(_ node: Any, into items: inout [CloudItem]) {
        if let dict = node as? [String: Any] {
            let name = jsonString(dict, "filename").isEmpty
                ? (jsonString(dict, "file_name").isEmpty
                   ? jsonString(dict, "name") : jsonString(dict, "file_name"))
                : jsonString(dict, "filename")
            let fileID = jsonString(dict, "file_id")
            if !name.isEmpty && !fileID.isEmpty {
                items.append(CloudItem(id: fileID, name: name,
                                       size: jsonInt(dict, "file_size"),
                                       isDirectory: jsonInt(dict, "is_dir") == 1))
                return
            }
            for value in dict.values { collectFiles(value, into: &items) }
        } else if let array = node as? [Any] {
            for value in array { collectFiles(value, into: &items) }
        }
    }

    func resolveDownload(item: CloudItem, link: RecognizedLink) async throws -> CloudItem {
        throw fail("微云分享下载需登录且接口未确认：请到「我的」登录微云，或在浏览器打开分享链接下载")
    }
}

// MARK: - 蓝奏优享 ilanzou（文析不支持分享解析；登录后浏览个人盘）

final class IlanzouProvider: ShareProvider {
    let kind: ProviderKind = .ilanzou
    private let http = HTTPClient()
    private static let key = [UInt8]("lanZouY-disk-app".utf8)
    private var uuid = ""

    private func encrypt(_ s: String) -> String {
        aes128(Data(s.utf8), key: Self.key, iv: nil, encrypt: true)
            .map(hexString) ?? ""
    }

    private func headers() -> [String: String] {
        ["Origin": "https://www.ilanzou.com",
         "Referer": "https://www.ilanzou.com/",
         "Accept-Language": "zh-CN"]
    }

    private func appToken() -> String? {
        let stored = tokenJSON(provider: .ilanzou)
        if let token = stored["appToken"] as? String, !token.isEmpty { return token }
        let cookie = storedCookieHeader(provider: .ilanzou)
        return regexFirst(#"appToken=([^;]+)"#, in: cookie)
    }

    private func commonQuery(extra: Bool = true) -> String {
        let stamp = String(Int64(Date().timeIntervalSince1970 * 1000))
        var q = "uuid=\(uuid)&devType=6&devCode=\(uuid)&devModel=chrome"
            + "&devVersion=125&appVersion=&timestamp=\(encrypt(stamp))"
        if extra { q += "&extra=2" }
        if let token = appToken(), !token.isEmpty {
            q += "&appToken=" + formEscape(token).replacingOccurrences(of: "%3A", with: ":")
        }
        return q
    }

    private func ensureUUID() async throws {
        if !uuid.isEmpty { return }
        let stored = tokenJSON(provider: .ilanzou)
        if let saved = stored["uuid"] as? String, !saved.isEmpty {
            uuid = saved
            return
        }
        let resp = try await http.get(
            URL(string: "https://apis.ilanzou.com/unproved/getUuid?\(commonQuery())")!,
            headers: headers())
        guard let json = resp.json, jsonInt(json, "code") == 200,
              !jsonString(json, "uuid").isEmpty else {
            throw fail("蓝奏优享设备初始化失败（可能被风控，稍后重试）")
        }
        uuid = jsonString(json, "uuid")
    }

    func parse(link: RecognizedLink, parentID: String) async throws -> ParseResult {
        guard appToken() != nil else {
            throw fail("蓝奏优享不支持免登录分享解析（文析本体同样不支持）：到「我的」登录蓝奏优享后，这里会列出你的个人盘文件")
        }
        try await ensureUUID()
        let folderID = parentID == "0" ? "0" : parentID
        var items: [CloudItem] = []
        var page = 1
        while page <= 20 {
            let url = "https://apis.ilanzou.com/proved/record/file/list"
                + "?offset=\(page)&limit=60&folderId=\(folderID)&type=0&\(commonQuery())"
            let resp = try await http.get(URL(string: url)!, headers: headers())
            guard let json = resp.json, jsonInt(json, "code") == 200 else {
                throw fail("蓝奏优享列表失败（登录可能已失效，请重新登录）")
            }
            let list = (json["list"] as? [[String: Any]]) ?? []
            for j in list {
                if jsonInt(j, "fileType") == 2 {
                    items.append(CloudItem(id: jsonString(j, "folderId"),
                                           name: jsonString(j, "folderName"),
                                           isDirectory: true))
                } else {
                    let kib = Double(jsonString(j, "fileSize")) ?? 0
                    items.append(CloudItem(id: jsonString(j, "fileId"),
                                           name: jsonString(j, "fileName"),
                                           size: Int64(kib * 1024)))
                }
            }
            let totalPage = jsonInt(json, "totalPage")
            if list.count < 60 || (totalPage > 0 && Int64(page) >= totalPage) { break }
            page += 1
        }
        return ParseResult(title: "蓝奏优享个人盘", provider: kind, items: items,
                           note: "蓝奏优享不支持分享解析，这里是你的个人盘",
                           parentID: parentID)
    }

    func resolveDownload(item: CloudItem, link: RecognizedLink) async throws -> CloudItem {
        try await ensureUUID()
        // userId 从账号接口拿
        var userID = (tokenJSON(provider: .ilanzou)["userId"] as? String) ?? ""
        if userID.isEmpty {
            let resp = try await http.get(
                URL(string: "https://apis.ilanzou.com/proved/user/account/map?\(commonQuery())")!,
                headers: headers())
            if let json = resp.json, let map = json["map"] as? [String: Any] {
                userID = jsonString(map, "userId")
            }
        }
        let stamp = String(Int64(Date().timeIntervalSince1970 * 1000))
        var query = "uuid=\(uuid)&devType=6&devCode=\(uuid)&devModel=chrome"
            + "&devVersion=125&appVersion=&timestamp=\(encrypt(stamp))"
        if let token = appToken(), !token.isEmpty {
            query += "&appToken=" + formEscape(token).replacingOccurrences(of: "%3A", with: ":")
        }
        query += "&enable=1&downloadId=\(encrypt("\(item.id)|\(userID)"))"
            + "&auth=\(encrypt("\(item.id)|\(stamp)"))"
        let resp = try await http.get(
            URL(string: "https://apis.ilanzou.com/unproved/file/redirect?\(query)")!,
            headers: headers())
        var direct = resp.header("location")
        if direct.isEmpty, let json = resp.json {
            direct = jsonString(json, "url")
            if direct.isEmpty, let data = json["data"] as? [String: Any] {
                direct = jsonString(data, "url")
            }
        }
        guard let url = URL(string: direct), !direct.isEmpty else {
            throw fail("蓝奏优享取链失败（登录可能已失效，请重新登录）")
        }
        var resolved = item
        resolved.downloadURL = url
        resolved.headers = headers()
        return resolved
    }
}
