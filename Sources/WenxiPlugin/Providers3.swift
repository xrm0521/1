import Foundation
import CryptoKit
import CommonCrypto

// 百度 / 阿里 / 夸克 / UC / PikPak / 光鸭。
// 协议移植自 文析助手 AsterLink (z7786/wenxi, AGPL-3.0)，本插件同为 AGPL-3.0。
// 六家均可免登录列分享目录；直链规则各异（见各 provider 注释与发现页状态）。

// MARK: - 通用小工具

func sha1Hex(_ s: String) -> String {
    Insecure.SHA1.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
}

func sha256Hex(_ s: String) -> String {
    SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
}

/// AES-128（ECB 或 CBC，PKCS7）。key/iv 为原始字节。
func aes128(_ data: Data, key: [UInt8], iv: [UInt8]?, encrypt: Bool) -> Data? {
    let options = CCOptions(kCCOptionPKCS7Padding) | (iv == nil ? CCOptions(kCCOptionECBMode) : 0)
    var out = [UInt8](repeating: 0, count: data.count + Int(kCCBlockSizeAES128))
    var outLen = 0
    let input = [UInt8](data)
    let operation = encrypt ? CCOperation(kCCEncrypt) : CCOperation(kCCDecrypt)
    // [UInt8]? 不能隐式转 UnsafeRawPointer?，iv 有无分开传
    let status: CCCryptorStatus
    if let iv {
        status = CCCrypt(operation, CCAlgorithm(kCCAlgorithmAES), options,
                         key, key.count, iv,
                         input, input.count,
                         &out, out.count, &outLen)
    } else {
        status = CCCrypt(operation, CCAlgorithm(kCCAlgorithmAES), options,
                         key, key.count, nil,
                         input, input.count,
                         &out, out.count, &outLen)
    }
    guard status == CCCryptorStatus(kCCSuccess) else { return nil }
    return Data(out.prefix(outLen))
}

func hexString(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
}

func dataFromHex(_ hex: String) -> Data? {
    let chars = Array(hex)
    guard chars.count % 2 == 0 else { return nil }
    var bytes: [UInt8] = []
    bytes.reserveCapacity(chars.count / 2)
    var i = 0
    while i < chars.count {
        guard let b = UInt8(String(chars[i...i + 1]), radix: 16) else { return nil }
        bytes.append(b)
        i += 2
    }
    return Data(bytes)
}

/// 登录 token 可能是纯字符串，也可能是 JSON（localStorage 抓的整包）
func tokenJSON(provider: ProviderKind) -> [String: Any] {
    guard let raw = WenxiStore.token(provider: provider),
          let data = raw.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return [:] }
    return obj
}

func queryValue(_ url: URL, _ names: [String]) -> String? {
    URLComponents(url: url, resolvingAgainstBaseURL: false)?
        .queryItems?.first(where: { names.contains($0.name) })?.value
}

// MARK: - 百度网盘（免登录列目录；下载需登录转存）

final class BaiduProvider: ShareProvider {
    let kind: ProviderKind = .baidu
    private let http = HTTPClient()
    private static let ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
    private static let appUA = "netdisk;13.15.4;AsterLink;android-android;13;JSbridge4.4.0;jointBridge;1.1.0;"

    private func surl(from url: URL) -> String? {
        if let s = queryValue(url, ["surl"]), !s.isEmpty { return s }
        // /s/1<shareId>：去掉第一个字符才是 API 的 surl
        guard let raw = regexFirst(#"/s/([A-Za-z0-9_-]+)"#, in: url.path), raw.count > 1
        else { return nil }
        return String(raw.dropFirst())
    }

    private var deviceID: String {
        let defaults = UserDefaults.standard
        if let existing = defaults.string(forKey: "wenxi.baidu.device") { return existing }
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").uppercased() + "|0"
        defaults.set(id, forKey: "wenxi.baidu.device")
        return id
    }

    func parse(link: RecognizedLink, parentID: String) async throws -> ParseResult {
        guard let surl = surl(from: link.url) else { throw fail("百度分享链接无效") }
        let referer = URL(string: "https://pan.baidu.com/s/1\(surl)")!
        var sekey = ""
        if let code = link.extractCode, !code.isEmpty {
            let resp = try await http.postForm(
                URL(string: "https://pan.baidu.com/share/verify?surl=\(formEscape(surl))")!,
                referer: referer,
                fields: ["pwd": code, "vcode_str": "", "vcode": ""])
            guard let json = resp.json else { throw fail("百度验证响应异常") }
            let errno = jsonInt(json, "errno")
            if errno == -12 { throw fail("百度提取码错误") }
            guard errno == 0 else { throw fail("百度提取码验证失败（errno \(errno)），可能触发验证码，稍后再试") }
            let randsk = jsonString(json, "randsk")
            sekey = randsk.removingPercentEncoding ?? randsk
            if !sekey.isEmpty {
                http.setCookie(host: "pan.baidu.com", name: "BDCLND",
                               value: formEscape(sekey))
            }
        }
        let dir = parentID == "0" ? "/" : parentID
        var items: [CloudItem] = []
        var shareID = ""
        var uk = ""
        var title = "百度分享"
        var page = 1
        while page <= 20 {
            var components = URLComponents(string: "https://pan.baidu.com/rest/2.0/xpan/share")!
            components.queryItems = [
                URLQueryItem(name: "method", value: "list"),
                URLQueryItem(name: "shorturl", value: surl),
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "num", value: "100"),
                URLQueryItem(name: "root", value: dir == "/" ? "1" : "0"),
                URLQueryItem(name: "dir", value: dir),
                URLQueryItem(name: "sekey", value: sekey),
            ]
            let resp = try await http.get(components.url!, referer: referer,
                                          headers: ["User-Agent": Self.ua])
            guard let json = resp.json else { throw fail("百度列表响应异常") }
            let errno = jsonInt(json, "errno")
            if errno == -12 || errno == 2 {
                throw fail(link.extractCode == nil ? "此百度分享需要提取码" : "百度提取码错误或已失效")
            }
            if errno == -9 || errno == 31066 { throw fail("百度分享已失效或被取消") }
            guard errno == 0 else { throw fail("百度列表失败（errno \(errno)）") }
            shareID = jsonString(json, "share_id")
            uk = jsonString(json, "uk")
            if !jsonString(json, "title").isEmpty { title = jsonString(json, "title") }
            let list = (json["list"] as? [[String: Any]]) ?? []
            for j in list {
                let isDir = jsonInt(j, "isdir") == 1
                let path = jsonString(j, "path")
                items.append(CloudItem(
                    id: isDir ? path : jsonString(j, "fs_id"),
                    name: jsonString(j, "server_filename"),
                    size: jsonInt(j, "size"),
                    isDirectory: isDir,
                    extra: ["fs_id": jsonString(j, "fs_id"), "path": path,
                            "share_id": shareID, "uk": uk, "sekey": sekey]))
            }
            if list.count < 100 { break }
            page += 1
        }
        let note = WenxiStore.hasLogin(provider: .baidu)
            ? nil : "免登录只能看目录；下载需先到「我的」登录百度"
        return ParseResult(title: title, provider: kind, items: items, note: note,
                           parentID: dir)
    }

    func resolveDownload(item: CloudItem, link: RecognizedLink) async throws -> CloudItem {
        let cookie = storedCookieHeader(provider: .baidu)
        guard cookie.contains("BDUSS=") else {
            throw fail("百度下载需要登录：到「我的」打开百度登录并保存登录状态")
        }
        let bduss = regexFirst(#"BDUSS=([^;]+)"#, in: cookie) ?? ""
        var params = URLComponents()
        params.queryItems = [
            URLQueryItem(name: "app_id", value: "250528"),
            URLQueryItem(name: "clienttype", value: "1"),
            URLQueryItem(name: "version", value: "13.15.4"),
            URLQueryItem(name: "channel", value: ""),
            URLQueryItem(name: "bdstoken", value: md5Hex(bduss)),
            URLQueryItem(name: "devuid", value: deviceID),
            URLQueryItem(name: "cuid", value: deviceID),
            URLQueryItem(name: "freeisp", value: "0"),
            URLQueryItem(name: "queryfree", value: "2"),
            URLQueryItem(name: "apn_id", value: "0_0"),
        ]
        let query = params.percentEncodedQuery ?? ""
        let headers = ["Cookie": cookie, "User-Agent": Self.appUA]
        let referer = URL(string: "https://pan.baidu.com/")!
        let stamp = String(Int(Date().timeIntervalSince1970))
        let tempDir = "/文析助手临时转存/tr_\(UUID().uuidString.prefix(8))"
        // 建临时目录
        _ = try await http.postForm(
            URL(string: "https://pan.baidu.com/api/create?\(query)&a=commit&norename=")!,
            referer: referer,
            fields: ["path": tempDir, "isdir": "1", "size": "0", "block_list": "[]",
                     "local_ctime": stamp, "local_mtime": stamp])
        defer {
            Task {
                _ = try? await self.http.postForm(
                    URL(string: "https://pan.baidu.com/api/filemanager?\(query)&async=0&onnest=fail&opera=delete&newVerify=1")!,
                    referer: referer, fields: ["filelist": "[\"\(tempDir)\"]"])
            }
        }
        // 转存
        let sekey = item.extra["sekey"] ?? ""
        var transferHeaders = headers
        if !sekey.isEmpty {
            transferHeaders["Cookie"] = cookie + "; BDCLND=" + formEscape(sekey)
        }
        let transferURL = "https://pan.baidu.com/share/transfer?\(query)"
            + "&shareid=\(item.extra["share_id"] ?? "")&from=\(item.extra["uk"] ?? "")"
            + "&sekey=\(formEscape(sekey))&ondup=newcopy"
        let transferBody = "fsidlist=\(formEscape("[\"\(item.extra["fs_id"] ?? item.id)\"]"))"
            + "&path=\(formEscape(tempDir))&force=1"
        let transfer = try await http.request(
            "POST", URL(string: transferURL)!, referer: referer, headers: transferHeaders,
            body: transferBody.data(using: .utf8),
            contentType: "application/x-www-form-urlencoded; charset=utf-8")
        guard let tjson = transfer.json, jsonInt(tjson, "errno") == 0 else {
            let errno = transfer.json.map { jsonInt($0, "errno") } ?? -1
            if errno == -6 { throw fail("百度登录已失效，请到「我的」重新登录") }
            throw fail("百度转存失败（errno \(errno)），可能空间不足或分享失效")
        }
        var toFsID = ""
        if let extra = tjson["extra"] as? [String: Any],
           let list = extra["list"] as? [[String: Any]], let first = list.first {
            toFsID = jsonString(first, "to_fs_id")
        }
        guard !toFsID.isEmpty else { throw fail("百度转存未返回文件信息") }
        // 取链
        let metasURL = "https://pan.baidu.com/api/filemetas?\(query)&dlink=1"
            + "&fsids=\(formEscape("[\"\(toFsID)\"]"))"
        let metas = try await http.get(URL(string: metasURL)!, referer: referer,
                                       headers: headers)
        guard let mjson = metas.json,
              let info = (mjson["info"] as? [[String: Any]])?.first,
              let url = URL(string: jsonString(info, "dlink")) else {
            throw fail("百度取链失败，登录可能已失效，请重新登录")
        }
        var resolved = item
        resolved.downloadURL = url
        resolved.headers = ["Cookie": cookie, "User-Agent": Self.appUA,
                            "Referer": "https://pan.baidu.com/",
                            "Accept-Encoding": "identity"]
        return resolved
    }
}

// MARK: - 阿里云盘（免登录列目录；下载需登录转存）

final class AliyunProvider: ShareProvider {
    let kind: ProviderKind = .aliyun
    private let http = HTTPClient()

    private func shareID(from url: URL) -> (id: String, fast: Bool)? {
        if let id = regexFirst(#"^/s/([A-Za-z0-9]+)"#, in: url.path) { return (id, false) }
        if let id = regexFirst(#"^/t/([A-Za-z0-9]+)"#, in: url.path) { return (id, true) }
        if let fragment = url.fragment,
           let id = regexFirst(#"/s/([A-Za-z0-9]+)"#, in: fragment) { return (id, false) }
        return nil
    }

    private func headers(canary: String = "client=web,app=adrive,version=v6.8.12",
                         extra: [String: String] = [:]) -> [String: String] {
        var h = ["Referer": "https://www.alipan.com/", "Origin": "https://www.alipan.com",
                 "X-Canary": canary, "X-Request-Id": UUID().uuidString]
        for (k, v) in extra { h[k] = v }
        return h
    }

    private func shareToken(shareID: String, code: String?) async throws -> String {
        let resp = try await http.postJSON(
            URL(string: "https://api.aliyundrive.com/v2/share_link/get_share_token")!,
            object: ["share_id": shareID, "share_pwd": code ?? ""],
            headers: headers())
        guard let json = resp.json else { throw fail("阿里响应异常") }
        let token = jsonString(json, "share_token")
        if token.isEmpty {
            let codeText = jsonString(json, "code")
            if codeText.contains("SharePwd") { throw fail("阿里提取码错误") }
            if codeText.contains("Cancelled") || codeText.contains("Expired") {
                throw fail("阿里分享已取消或过期")
            }
            throw fail("阿里获取分享凭证失败：\(jsonString(json, "message"))")
        }
        return token
    }

    func parse(link: RecognizedLink, parentID: String) async throws -> ParseResult {
        guard let (shareID, fast) = shareID(from: link.url) else {
            throw fail("阿里分享链接无效")
        }
        if fast {
            // 快传：免登录只能看预览
            let resp = try await http.postJSON(
                URL(string: "https://api.aliyundrive.com/adrive/v1/share/getByAnonymous")!,
                object: ["share_id": shareID],
                headers: headers(canary: "client=web,app=adrive,version=v0.0.1"))
            guard let json = resp.json else { throw fail("阿里快传响应异常") }
            let preview = (json["preview_file_list"] as? [[String: Any]]) ?? []
            let items = preview.map { j in
                CloudItem(id: jsonString(j, "file_id"), name: jsonString(j, "name"),
                          size: jsonInt(j, "size"),
                          isDirectory: jsonString(j, "type") == "folder",
                          extra: ["share_id": shareID, "fast": "1"])
            }
            return ParseResult(title: jsonString(json, "share_name").isEmpty
                               ? "阿里快传" : jsonString(json, "share_name"),
                               provider: kind, items: items,
                               note: "快传免登录只能预览；下载需登录后整包转存")
        }
        let token = try await shareToken(shareID: shareID, code: link.extractCode)
        let parent = parentID == "0" ? "root" : parentID
        var items: [CloudItem] = []
        var marker = ""
        var title = "阿里分享"
        for _ in 0..<10 {
            let resp = try await http.postJSON(
                URL(string: "https://api.aliyundrive.com/adrive/v2/file/list_by_share")!,
                object: ["share_id": shareID, "parent_file_id": parent, "limit": 200,
                         "marker": marker, "all": false, "fields": "*",
                         "url_expire_sec": 14400, "order_by": "name",
                         "order_direction": "ASC"],
                headers: headers(extra: ["X-Share-Token": token]))
            guard let json = resp.json else { throw fail("阿里列表响应异常") }
            if resp.status == 429 {
                throw fail("阿里请求过于频繁，稍等几秒再解析")
            }
            let list = (json["items"] as? [[String: Any]]) ?? []
            for j in list {
                items.append(CloudItem(
                    id: jsonString(j, "file_id"), name: jsonString(j, "name"),
                    size: jsonInt(j, "size"),
                    isDirectory: jsonString(j, "type") == "folder",
                    modified: jsonString(j, "updated_at"),
                    extra: ["share_id": shareID]))
            }
            marker = jsonString(json, "next_marker")
            if marker.isEmpty { break }
            try? await Task.sleep(nanoseconds: 1_000_000_000) // 阿里限流：分页间隔 1 秒
        }
        if parent == "root" {
            let info = try? await http.postJSON(
                URL(string: "https://api.aliyundrive.com/adrive/v3/share_link/get_share_by_anonymous")!,
                object: ["share_id": shareID], headers: headers())
            if let infoJSON = info?.json {
                let name = jsonString(infoJSON, "share_name")
                if !name.isEmpty { title = name }
            }
        }
        let note = tokenJSON(provider: .aliyun)["access_token"] == nil
            ? "免登录只能看目录；下载需先到「我的」登录阿里" : nil
        return ParseResult(title: title, provider: kind, items: items, note: note,
                           parentID: parent)
    }

    /// 登录态 access_token（过期自动用 refresh_token 刷新并回存轮换值）
    private func accessToken() async throws -> String {
        var stored = tokenJSON(provider: .aliyun)
        let access = (stored["access_token"] as? String)
            ?? (stored["accessToken"] as? String) ?? ""
        let refresh = (stored["refresh_token"] as? String)
            ?? (stored["refreshToken"] as? String) ?? ""
        if access.isEmpty && refresh.isEmpty {
            throw fail("阿里下载需要登录：到「我的」打开阿里登录并保存登录状态")
        }
        if !refresh.isEmpty {
            let resp = try await http.postJSON(
                URL(string: "https://auth.aliyundrive.com/v2/account/token")!,
                object: ["refresh_token": refresh, "grant_type": "refresh_token"],
                headers: headers())
            if let json = resp.json, !jsonString(json, "access_token").isEmpty {
                stored["access_token"] = jsonString(json, "access_token")
                if !jsonString(json, "refresh_token").isEmpty {
                    stored["refresh_token"] = jsonString(json, "refresh_token")
                }
                if let data = try? JSONSerialization.data(withJSONObject: stored) {
                    WenxiStore.setToken(provider: .aliyun,
                                        token: String(data: data, encoding: .utf8))
                }
                return jsonString(json, "access_token")
            }
        }
        if access.isEmpty { throw fail("阿里登录已失效，请到「我的」重新登录") }
        return access
    }

    func resolveDownload(item: CloudItem, link: RecognizedLink) async throws -> CloudItem {
        let access = try await accessToken()
        let auth = headers(extra: ["Authorization": "Bearer \(access)"])
        // 账号信息拿 drive_id
        let userResp = try await http.postJSON(
            URL(string: "https://user.aliyundrive.com/v2/user/get")!,
            object: [:], headers: auth)
        guard let user = userResp.json else { throw fail("阿里账号信息响应异常") }
        let driveID = jsonString(user, "default_drive_id")
        guard !driveID.isEmpty else { throw fail("阿里登录已失效，请到「我的」重新登录") }
        // 临时目录
        let folderResp = try await http.postJSON(
            URL(string: "https://api.aliyundrive.com/adrive/v2/file/createWithFolders")!,
            object: ["drive_id": driveID, "parent_file_id": "root",
                     "name": "文析临时转存_\(UUID().uuidString.prefix(8))",
                     "type": "folder", "check_name_mode": "refuse"],
            headers: auth)
        guard let folder = folderResp.json,
              !jsonString(folder, "file_id").isEmpty else {
            throw fail("阿里转存失败：\(folderResp.json.map { jsonString($0, "message") } ?? "设备会话可能被拒，请重新登录")")
        }
        let folderID = jsonString(folder, "file_id")
        defer {
            Task {
                _ = try? await self.http.postJSON(
                    URL(string: "https://api.aliyundrive.com/v2/recyclebin/trash")!,
                    object: ["drive_id": driveID, "file_id": folderID], headers: auth)
            }
        }
        let shareID = item.extra["share_id"] ?? ""
        var newFileID = ""
        if item.extra["fast"] == "1" {
            // 快传整包保存
            let canary = "client=web,app=adrive,version=v0.0.1"
            let tokenResp = try await http.postJSON(
                URL(string: "https://api.aliyundrive.com/adrive/v1/share/getShareToken")!,
                object: ["share_id": shareID],
                headers: headers(canary: canary, extra: ["Authorization": "Bearer \(access)"]))
            let shareTok = tokenResp.json.map { jsonString($0, "share_token") } ?? ""
            let saveResp = try await http.postJSON(
                URL(string: "https://api.aliyundrive.com/adrive/v1/share/saveFile")!,
                object: ["share_id": shareID, "to_drive_id": driveID,
                         "to_parent_file_id": folderID],
                headers: headers(canary: canary,
                                 extra: ["Authorization": "Bearer \(access)",
                                         "X-Share-Token": shareTok]))
            if let json = saveResp.json,
               let list = json["items"] as? [[String: Any]],
               let body = list.first?["body"] as? [String: Any] {
                newFileID = jsonString(body, "file_id")
            }
        } else {
            let token = try await shareToken(shareID: shareID, code: link.extractCode)
            var batchHeaders = auth
            batchHeaders["X-Share-Token"] = token
            let batchBody: [String: Any] = [
                "share_id": shareID, "file_id": item.id,
                "to_drive_id": driveID, "to_parent_file_id": folderID,
                "auto_rename": true,
            ]
            let batchRequest: [String: Any] = [
                "id": "0", "method": "POST", "url": "/file/copy",
                "headers": ["Content-Type": "application/json"] as [String: Any],
                "body": batchBody,
            ]
            let batchObject: [String: Any] = [
                "resource": "file", "requests": [batchRequest],
            ]
            let batchResp = try await http.postJSON(
                URL(string: "https://api.aliyundrive.com/adrive/v4/batch")!,
                object: batchObject, headers: batchHeaders)
            if let json = batchResp.json,
               let responses = json["responses"] as? [[String: Any]],
               let body = responses.first?["body"] as? [String: Any] {
                newFileID = jsonString(body, "file_id")
                let taskID = jsonString(body, "async_task_id")
                if !taskID.isEmpty {
                    for _ in 0..<60 {
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                        let taskResp = try await http.postJSON(
                            URL(string: "https://api.aliyundrive.com/v2/async_task/get")!,
                            object: ["async_task_id": taskID], headers: auth)
                        let state = taskResp.json.map { jsonString($0, "state") } ?? ""
                        if state == "succeed" || state == "success" { break }
                        if state == "failed" { throw fail("阿里转存任务失败") }
                    }
                }
            }
        }
        guard !newFileID.isEmpty else { throw fail("阿里转存失败，可能空间不足或文件被和谐") }
        // 取直链
        let dlResp = try await http.postJSON(
            URL(string: "https://api.aliyundrive.com/v2/file/get_download_url")!,
            object: ["drive_id": driveID, "file_id": newFileID, "expire_sec": 14400],
            headers: headers(canary: "client=Android,app=adrive,version=v4.1.0",
                             extra: ["Authorization": "Bearer \(access)"]))
        var direct = ""
        if let json = dlResp.json {
            direct = jsonString(json, "download_url")
            if direct.isEmpty { direct = jsonString(json, "cdn_url") }
            if direct.isEmpty { direct = jsonString(json, "url") }
        }
        guard let url = URL(string: direct) else {
            throw fail("阿里取链失败：\(dlResp.json.map { jsonString($0, "message") } ?? "未知错误")")
        }
        var resolved = item
        resolved.downloadURL = url
        resolved.headers = ["Referer": "https://www.aliyundrive.com/"]
        return resolved
    }
}

// MARK: - 夸克 / UC（同协议；免登录列目录，游客直链先行，登录转存兜底）

final class QuarkUCProvider: ShareProvider {
    let kind: ProviderKind
    private let http = HTTPClient()
    private var isQuark: Bool { kind == .quark }
    private var base: String { isQuark ? "https://drive-pc.quark.cn" : "https://pc-api.uc.cn" }
    private var commonQuery: String { isQuark ? "pr=ucpro&fr=pc" : "pr=UCBrowser&fr=pc" }
    private var origin: String { isQuark ? "https://pan.quark.cn" : "https://drive.uc.cn" }
    private var webUA: String {
        isQuark
            ? "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36 QuarkPC/6.0.8.649"
            : "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
    }
    private var downloadUA: String {
        isQuark
            ? "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36 QuarkPC/6.9.7.761 QuarkCloudDrivePC/6.9.7.761 quark-cloud-drive/2.5.40"
            : "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/100.0.0.0 Safari/537.36 uc-cloud-drive/1.8.8"
    }

    init(kind: ProviderKind) { self.kind = kind }

    private func shareID(from url: URL) -> String? {
        regexFirst(#"/s/([A-Za-z0-9]+)"#, in: url.path)
    }

    private func headers(cookie: String = "") -> [String: String] {
        var h = ["User-Agent": webUA, "Origin": origin, "Referer": origin + "/"]
        if !cookie.isEmpty { h["Cookie"] = cookie }
        return h
    }

    private func session(shareID: String, code: String?) async throws
        -> (stoken: String, title: String, firstFid: String) {
        var body: [String: Any] = ["pwd_id": shareID, "passcode": code ?? ""]
        if isQuark { body["support_visit_limit_private_share"] = true }
        else { body["share_for_transfer"] = true }
        let resp = try await http.postJSON(
            URL(string: "\(base)/1/clouddrive/share/sharepage/token?\(commonQuery)")!,
            object: body, headers: headers())
        guard let json = resp.json, let data = json["data"] as? [String: Any],
              !jsonString(data, "stoken").isEmpty else {
            let message = resp.json.map { jsonString($0, "message") } ?? ""
            throw fail(message.isEmpty ? "\(kind.displayName)分享凭证获取失败（提取码可能错误）" : message)
        }
        return (jsonString(data, "stoken"), jsonString(data, "title"),
                jsonString(data, "first_fid"))
    }

    func parse(link: RecognizedLink, parentID: String) async throws -> ParseResult {
        guard let shareID = shareID(from: link.url) else {
            throw fail("\(kind.displayName)分享链接无效")
        }
        let (stoken, title, firstFid) = try await session(shareID: shareID,
                                                           code: link.extractCode)
        let pdir = parentID == "0" ? (firstFid.isEmpty ? "0" : firstFid) : parentID
        var items: [CloudItem] = []
        var page = 1
        let pageSize = isQuark ? 100 : 50
        while page <= 20 {
            let detailURL: String
            if isQuark {
                detailURL = "\(base)/1/clouddrive/share/sharepage/detail?\(commonQuery)"
                    + "&pwd_id=\(shareID)&stoken=\(formEscape(stoken))&pdir_fid=\(pdir)"
                    + "&ver=2&force=0&_fetch_banner=0&_fetch_share=0&fetch_relate_conversation=0"
                    + "&_page=\(page)&_size=\(pageSize)&_fetch_total=1&_sort=file_type:asc,file_name:asc"
            } else {
                detailURL = "\(base)/1/clouddrive/transfer_share/detail?\(commonQuery)"
                    + "&pwd_id=\(shareID)&stoken=\(formEscape(stoken))&pdir_fid=\(pdir)"
                    + "&entry=ft&fetch_file_list=1&passcode=\(formEscape(link.extractCode ?? ""))"
                    + "&_fetch_task=1&_fetch_share=1&_page=\(page)&_size=\(pageSize)&_fetch_total=1&_sort="
            }
            var detailHeaders = headers()
            if !isQuark {
                detailHeaders["Origin"] = "https://fast.uc.cn"
                detailHeaders["Referer"] = "https://fast.uc.cn/"
            }
            let resp = try await http.get(URL(string: detailURL)!, headers: detailHeaders)
            guard let json = resp.json, jsonInt(json, "code") == 0,
                  let data = json["data"] as? [String: Any] else {
                throw fail("\(kind.displayName)列表失败：\(resp.json.map { jsonString($0, "message") } ?? "响应异常")")
            }
            var list = (data["list"] as? [[String: Any]]) ?? []
            if list.isEmpty, let detail = data["detail_info"] as? [String: Any] {
                list = (detail["list"] as? [[String: Any]]) ?? []
            }
            for j in list {
                let isDir = (j["dir"] as? Bool) ?? (jsonInt(j, "dir") == 1)
                items.append(CloudItem(
                    id: jsonString(j, "fid"), name: jsonString(j, "file_name"),
                    size: jsonInt(j, "size"), isDirectory: isDir,
                    extra: ["share_fid_token": jsonString(j, "share_fid_token"),
                            "stoken": stoken, "share_id": shareID,
                            "pdir_fid": pdir]))
            }
            if list.count < pageSize { break }
            page += 1
        }
        return ParseResult(title: title.isEmpty ? "\(kind.displayName)分享" : title,
                           provider: kind, items: items, parentID: pdir)
    }

    func resolveDownload(item: CloudItem, link: RecognizedLink) async throws -> CloudItem {
        let shareID = item.extra["share_id"] ?? shareID(from: link.url) ?? ""
        var stoken = item.extra["stoken"] ?? ""
        let cookie = storedCookieHeader(provider: kind)
        // 先试分享直链（游客/登录通用）
        if let resolved = try? await shareDownload(item: item, shareID: shareID,
                                                   stoken: stoken, cookie: cookie) {
            return resolved
        }
        // 凭证可能过期：刷新 stoken 再试
        if let fresh = try? await session(shareID: shareID, code: link.extractCode) {
            stoken = fresh.stoken
            if let resolved = try? await shareDownload(item: item, shareID: shareID,
                                                       stoken: stoken, cookie: cookie) {
                return resolved
            }
        }
        // 登录转存兜底
        guard cookie.contains("__pus=") else {
            if isQuark && item.size > 50 * 1024 * 1024 {
                throw fail("夸克游客不支持下载超过 50MB 的文件：到「我的」登录夸克后再下载")
            }
            throw fail("\(kind.displayName)游客直链受限：到「我的」登录后下载")
        }
        return try await transferDownload(item: item, shareID: shareID,
                                          stoken: stoken, cookie: cookie)
    }

    private func shareDownload(item: CloudItem, shareID: String, stoken: String,
                               cookie: String) async throws -> CloudItem {
        let version = isQuark ? "6.9.7.761" : "1.8.8"
        var body: [String: Any] = [
            "fids": [item.id],
            "fids_token": [item.extra["share_fid_token"] ?? ""],
            "pwd_id": shareID, "stoken": stoken,
        ]
        if isQuark { body["speedup_session"] = ""; body["token"] = "" }
        var h = headers(cookie: cookie)
        h["User-Agent"] = downloadUA
        let resp = try await http.postJSON(
            URL(string: "\(base)/1/clouddrive/file/download?\(commonQuery)&sys=win32&ve=\(version)")!,
            object: body, headers: h)
        guard let json = resp.json, jsonInt(json, "code") == 0,
              let data = (json["data"] as? [[String: Any]])?.first,
              let url = URL(string: jsonString(data, "download_url")) else {
            throw fail("\(kind.displayName)直链获取失败")
        }
        var resolved = item
        resolved.downloadURL = url
        resolved.headers = ["User-Agent": downloadUA, "Referer": origin + "/"]
        if !cookie.isEmpty { resolved.headers["Cookie"] = cookie }
        return resolved
    }

    private func transferDownload(item: CloudItem, shareID: String, stoken: String,
                                  cookie: String) async throws -> CloudItem {
        let h = headers(cookie: cookie)
        // 临时目录
        let createResp = try await http.postJSON(
            URL(string: "\(base)/1/clouddrive/file?\(commonQuery)")!,
            object: ["pdir_fid": "0", "file_name": "文析助手临时转存",
                     "dir_path": "", "dir_init_lock": false],
            headers: h)
        guard let createJSON = createResp.json,
              let createData = createJSON["data"] as? [String: Any],
              !jsonString(createData, "fid").isEmpty else {
            throw fail("\(kind.displayName)转存失败（登录可能已失效，请重新登录）")
        }
        let folderID = jsonString(createData, "fid")
        defer {
            Task {
                _ = try? await self.http.postJSON(
                    URL(string: "\(self.base)/1/clouddrive/file/delete?\(self.commonQuery)&uc_param_str=")!,
                    object: ["action_type": 2, "filelist": [folderID],
                             "exclude_fids": [String]()],
                    headers: h)
            }
        }
        // 转存
        let saveResp = try await http.postJSON(
            URL(string: "\(base)/1/clouddrive/share/sharepage/save?\(commonQuery)")!,
            object: ["pwd_id": shareID, "stoken": stoken,
                     "pdir_fid": item.extra["pdir_fid"] ?? "0",
                     "to_pdir_fid": folderID, "fid_list": [item.id],
                     "fid_token_list": [item.extra["share_fid_token"] ?? ""],
                     "scene": "link"],
            headers: h)
        guard let saveJSON = saveResp.json,
              let saveData = saveJSON["data"] as? [String: Any],
              !jsonString(saveData, "task_id").isEmpty else {
            let message = saveResp.json.map { jsonString($0, "message") } ?? ""
            if message.contains("capacity") {
                throw fail("\(kind.displayName)空间不足，转存失败")
            }
            throw fail("\(kind.displayName)转存失败：\(message)")
        }
        let taskID = jsonString(saveData, "task_id")
        var newFid = ""
        for _ in 0..<60 {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            let taskResp = try await http.get(
                URL(string: "\(base)/1/clouddrive/task?\(commonQuery)&task_id=\(taskID)&retry_index=0")!,
                headers: h)
            guard let taskJSON = taskResp.json,
                  let taskData = taskJSON["data"] as? [String: Any] else { continue }
            let status = jsonInt(taskData, "status") != 0
                ? jsonInt(taskData, "status") : jsonInt(taskData, "task_status")
            if status == 2 || jsonInt(taskData, "finished_at") > 0 {
                if let saveAs = taskData["save_as"] as? [String: Any],
                   let fids = saveAs["save_as_top_fids"] as? [String] {
                    newFid = fids.first ?? ""
                }
                break
            }
            if status == 3 || status == 4 { throw fail("\(kind.displayName)转存任务失败") }
        }
        guard !newFid.isEmpty else { throw fail("\(kind.displayName)转存超时") }
        // 个人文件取链
        let version = isQuark ? "3.23.2" : "1.6.1"
        var dh = h
        dh["User-Agent"] = downloadUA
        let dlResp = try await http.postJSON(
            URL(string: "\(base)/1/clouddrive/file/download?\(commonQuery)&sys=win32&ve=\(version)")!,
            object: ["fids": [newFid]], headers: dh)
        guard let dlJSON = dlResp.json,
              let data = (dlJSON["data"] as? [[String: Any]])?.first else {
            throw fail("\(kind.displayName)取链失败")
        }
        var direct = jsonString(data, "download_url")
        if direct.isEmpty { direct = jsonString(data, "url") }
        guard let url = URL(string: direct) else { throw fail("\(kind.displayName)未返回直链") }
        var resolved = item
        resolved.downloadURL = url
        resolved.headers = ["User-Agent": downloadUA, "Referer": origin + "/",
                            "Cookie": cookie]
        return resolved
    }
}

// MARK: - PikPak（免登录列目录；下载需登录转存）

final class PikPakProvider: ShareProvider {
    let kind: ProviderKind = .pikpak
    private let http = HTTPClient()
    private static let webClientID = "YUMx5nI8ZU8Ap8pm"
    private static let androidUA = "ANDROID-com.pikcloud.pikpak/1.21.0"

    private var deviceID: String {
        let stored = tokenJSON(provider: .pikpak)
        if let id = stored["device_id"] as? String, !id.isEmpty {
            return id.replacingOccurrences(of: "-", with: "")
        }
        let defaults = UserDefaults.standard
        if let existing = defaults.string(forKey: "wenxi.pikpak.device") { return existing }
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        defaults.set(id, forKey: "wenxi.pikpak.device")
        return id
    }

    private func shareID(from url: URL) -> String? {
        regexFirst(#"^/s/([A-Za-z0-9_-]+)"#, in: url.path)
            ?? url.fragment.flatMap { regexFirst(#"/s/([A-Za-z0-9_-]+)"#, in: $0) }
    }

    private func listHeaders() -> [String: String] {
        ["User-Agent": Self.androidUA, "X-Device-Id": deviceID,
         "X-Client-Id": "YNxT9w7GMdWvEOKa"]
    }

    func parse(link: RecognizedLink, parentID: String) async throws -> ParseResult {
        guard let shareID = shareID(from: link.url) else { throw fail("PikPak 分享链接无效") }
        if parentID == "0" {
            var components = URLComponents(string: "https://api-drive.mypikpak.com/drive/v1/share")!
            components.queryItems = [
                URLQueryItem(name: "share_id", value: shareID),
                URLQueryItem(name: "limit", value: "100"),
                URLQueryItem(name: "thumbnail_size", value: "SIZE_SMALL"),
            ]
            if let code = link.extractCode, !code.isEmpty {
                components.queryItems?.append(URLQueryItem(name: "pass_code", value: code))
            }
            let resp = try await http.get(components.url!, headers: listHeaders())
            guard let json = resp.json else { throw fail("PikPak 响应异常") }
            let status = jsonString(json, "share_status")
            if status == "PASS_CODE_ERROR" { throw fail("PikPak 提取码错误") }
            if status.hasPrefix("PASS_CODE") { throw fail("此 PikPak 分享需要提取码") }
            if status == "NOT_FOUND" || status == "DELETED" || status == "EXPIRED" {
                throw fail("PikPak 分享已失效")
            }
            let passToken = jsonString(json, "pass_code_token")
            let items = files(from: json, passToken: passToken, shareID: shareID,
                              ancestors: [])
            let note = tokenJSON(provider: .pikpak)["access_token"] == nil
                ? "免登录只能看目录；下载需先到「我的」登录 PikPak" : nil
            return ParseResult(title: jsonString(json, "title").isEmpty
                               ? "PikPak 分享" : jsonString(json, "title"),
                               provider: kind, items: items, note: note)
        }
        // 子目录 parentID: folderId|pass_code_token|ancestor1,ancestor2
        let parts = parentID.split(separator: "|", omittingEmptySubsequences: false)
            .map(String.init)
        let folderID = parts.first ?? ""
        let passToken = parts.count > 1 ? parts[1] : ""
        let ancestors = parts.count > 2 && !parts[2].isEmpty
            ? parts[2].split(separator: ",").map(String.init) : []
        var components = URLComponents(string: "https://api-drive.mypikpak.com/drive/v1/share/detail")!
        components.queryItems = [
            URLQueryItem(name: "share_id", value: shareID),
            URLQueryItem(name: "limit", value: "100"),
            URLQueryItem(name: "thumbnail_size", value: "SIZE_SMALL"),
            URLQueryItem(name: "pass_code_token", value: passToken),
            URLQueryItem(name: "parent_id", value: folderID),
        ]
        let resp = try await http.get(components.url!, headers: listHeaders())
        guard let json = resp.json else { throw fail("PikPak 响应异常") }
        let items = files(from: json, passToken: passToken, shareID: shareID,
                          ancestors: ancestors + [folderID])
        return ParseResult(title: "PikPak 分享", provider: kind, items: items,
                           parentID: parentID)
    }

    private func files(from json: [String: Any], passToken: String, shareID: String,
                       ancestors: [String]) -> [CloudItem] {
        ((json["files"] as? [[String: Any]]) ?? []).map { j in
            let isDir = jsonString(j, "kind") == "drive#folder"
            let id = jsonString(j, "id")
            return CloudItem(
                id: isDir ? "\(id)|\(passToken)|\(ancestors.joined(separator: ","))" : id,
                name: jsonString(j, "name"),
                size: Int64(jsonString(j, "size")) ?? 0,
                isDirectory: isDir,
                modified: jsonString(j, "modified_time"),
                extra: ["pass_code_token": passToken, "share_id": shareID,
                        "ancestor_ids": ancestors.joined(separator: ",")])
        }
    }

    func resolveDownload(item: CloudItem, link: RecognizedLink) async throws -> CloudItem {
        let stored = tokenJSON(provider: .pikpak)
        guard let access = stored["access_token"] as? String, !access.isEmpty else {
            throw fail("PikPak 下载需要登录：到「我的」打开 PikPak 登录并保存登录状态")
        }
        let shareID = item.extra["share_id"] ?? shareID(from: link.url) ?? ""
        func authHeaders() -> [String: String] {
            var h = ["Authorization": "Bearer \(access)", "X-Device-Id": deviceID,
                     "X-Client-Id": Self.webClientID,
                     "Origin": "https://mypikpak.com",
                     "Referer": "https://mypikpak.com/",
                     "X-Sdk-Version": "8.1.4", "X-Protocol-Version": "301"]
            if let captcha = stored["captcha_token"] as? String, !captcha.isEmpty {
                h["X-Captcha-Token"] = captcha
            }
            return h
        }
        let referer = URL(string: "https://mypikpak.com/")!
        // 临时目录
        let createResp = try await http.postJSON(
            URL(string: "https://api-drive.mypikpak.com/drive/v1/files")!,
            referer: referer,
            object: ["kind": "drive#folder",
                     "name": "AsterLink临时转存_\(UUID().uuidString.prefix(8))",
                     "parent_id": "", "space": ""],
            headers: authHeaders())
        guard let createJSON = createResp.json,
              let folder = createJSON["file"] as? [String: Any],
              !jsonString(folder, "id").isEmpty else {
            throw fail("PikPak 转存失败（登录可能已失效，请重新登录）")
        }
        let folderID = jsonString(folder, "id")
        let deleteHeaders = authHeaders()
        defer {
            Task {
                _ = try? await self.http.postJSON(
                    URL(string: "https://api-drive.mypikpak.com/drive/v1/files:batchDelete")!,
                    referer: referer, object: ["ids": [folderID], "space": ""],
                    headers: deleteHeaders)
            }
        }
        // 转存
        let ancestors = (item.extra["ancestor_ids"] ?? "")
            .split(separator: ",").map(String.init)
        let restoreResp = try await http.postJSON(
            URL(string: "https://api-drive.mypikpak.com/drive/v1/share/restore")!,
            referer: referer,
            object: ["share_id": shareID,
                     "pass_code_token": item.extra["pass_code_token"] ?? "",
                     "file_ids": [item.id], "ancestor_ids": ancestors,
                     "parent_id": folderID, "specify_parent_id": true],
            headers: authHeaders())
        guard let restoreJSON = restoreResp.json else { throw fail("PikPak 转存响应异常") }
        let taskID = jsonString(restoreJSON, "restore_task_id")
        if !taskID.isEmpty {
            for _ in 0..<60 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                let taskResp = try await http.get(
                    URL(string: "https://api-drive.mypikpak.com/drive/v1/tasks/\(taskID)")!,
                    referer: referer, headers: authHeaders())
                let phase = taskResp.json.map { jsonString($0, "phase") } ?? ""
                if phase == "PHASE_TYPE_COMPLETE" { break }
                if phase == "PHASE_TYPE_ERROR" || phase == "PHASE_TYPE_CANCELED" {
                    throw fail("PikPak 转存失败（可能空间不足）")
                }
            }
        }
        // 在临时目录里按名称找副本
        var listComponents = URLComponents(string: "https://api-drive.mypikpak.com/drive/v1/files")!
        listComponents.queryItems = [
            URLQueryItem(name: "parent_id", value: folderID),
            URLQueryItem(name: "limit", value: "100"),
            URLQueryItem(name: "thumbnail_size", value: "SIZE_SMALL"),
        ]
        let listResp = try await http.get(listComponents.url!, referer: referer,
                                          headers: authHeaders())
        guard let listJSON = listResp.json,
              let files = listJSON["files"] as? [[String: Any]],
              let copy = files.first(where: { jsonString($0, "name") == item.name })
                ?? files.first else {
            throw fail("PikPak 转存后未找到文件")
        }
        let newID = jsonString(copy, "id")
        let detailResp = try await http.get(
            URL(string: "https://api-drive.mypikpak.com/drive/v1/files/\(newID)?thumbnail_size=SIZE_SMALL")!,
            referer: referer, headers: authHeaders())
        guard let detail = detailResp.json else { throw fail("PikPak 取链响应异常") }
        var direct = ""
        if let links = detail["links"] as? [String: Any],
           let octet = links["application/octet-stream"] as? [String: Any] {
            direct = jsonString(octet, "url")
        }
        if direct.isEmpty { direct = jsonString(detail, "web_content_link") }
        guard let url = URL(string: direct) else { throw fail("PikPak 未返回下载地址") }
        var resolved = item
        resolved.downloadURL = url
        resolved.headers = ["User-Agent": Self.androidUA]
        return resolved
    }
}

// MARK: - 光鸭云盘（免登录列目录；直链看分享者设置，207 时登录转存）

final class GuangyaProvider: ShareProvider {
    let kind: ProviderKind = .guangya
    private let http = HTTPClient()

    private func shareID(from url: URL) -> String? {
        regexFirst(#"/s/([A-Za-z0-9_-]+)"#, in: url.path)
            ?? url.fragment.flatMap { regexFirst(#"/s/([A-Za-z0-9_-]+)"#, in: $0) }
    }

    private func headers(access: String = "") -> [String: String] {
        let did = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let traceID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let spanID = String(UUID().uuidString.replacingOccurrences(of: "-", with: "")
            .lowercased().prefix(16))
        var h = ["Accept": "application/json, text/plain, */*",
                 "Origin": "https://www.guangyapan.com",
                 "Referer": "https://www.guangyapan.com/",
                 "did": did,
                 "dt": "4",
                 "traceparent": "00-\(traceID)-\(spanID)-01"]
        if !access.isEmpty { h["Authorization"] = "Bearer \(access)" }
        return h
    }

    private func call(_ path: String, _ body: [String: Any],
                      access: String = "") async throws -> [String: Any] {
        let resp = try await http.postJSON(
            URL(string: "https://api.guangyapan.com\(path)")!,
            object: body, headers: headers(access: access))
        guard let json = resp.json else { throw fail("光鸭响应异常") }
        return json
    }

    private func accessToken(shareID: String, code: String?) async throws -> String {
        let json = try await call("/userres/v1/get_share_access_token",
                                  ["shareId": shareID, "code": code ?? ""])
        if jsonInt(json, "code") == 209 { throw fail("光鸭提取码错误") }
        guard let data = json["data"] as? [String: Any],
              !jsonString(data, "accessToken").isEmpty else {
            throw fail("光鸭分享凭证获取失败：\(jsonString(json, "msg"))")
        }
        return jsonString(data, "accessToken")
    }

    func parse(link: RecognizedLink, parentID: String) async throws -> ParseResult {
        guard let shareID = shareID(from: link.url) else { throw fail("光鸭分享链接无效") }
        let code = link.extractCode ?? queryValue(link.url, ["code"])
        let token = try await accessToken(shareID: shareID, code: code)
        let parent = parentID == "0" ? "" : parentID
        var items: [CloudItem] = []
        var cursor: Int64 = 0
        var total: Int64 = 0
        for _ in 0..<20 {
            var body: [String: Any] = ["parentId": parent, "pageSize": 100,
                                       "orderBy": 0, "sortType": 0,
                                       "accessToken": token]
            if cursor > 0 { body["cursor"] = cursor }
            let json = try await call("/userres/v1/get_share_page_files_list", body)
            guard let data = json["data"] as? [String: Any] else {
                throw fail("光鸭列表失败：\(jsonString(json, "msg"))")
            }
            total = jsonInt(data, "total")
            cursor = jsonInt(data, "cursor")
            let list = (data["list"] as? [[String: Any]]) ?? []
            for j in list {
                items.append(CloudItem(
                    id: jsonString(j, "fileId"), name: jsonString(j, "fileName"),
                    size: jsonInt(j, "fileSize"),
                    isDirectory: jsonInt(j, "resType") == 2,
                    extra: ["access_token": token, "share_id": shareID]))
            }
            if cursor >= total || list.isEmpty { break }
        }
        var title = "光鸭分享"
        if parent.isEmpty {
            if let summary = try? await call("/userres/v1/get_share_summary",
                                             ["shareId": shareID]),
               let data = summary["data"] as? [String: Any],
               !jsonString(data, "title").isEmpty {
                title = jsonString(data, "title")
            }
        }
        return ParseResult(title: title, provider: kind, items: items,
                           parentID: parent.isEmpty ? "0" : parent)
    }

    func resolveDownload(item: CloudItem, link: RecognizedLink) async throws -> CloudItem {
        let shareToken = item.extra["access_token"] ?? ""
        // 先试免登录直链
        let json = try await call("/userres/v1/get_share_download_url",
                                  ["fileId": item.id, "accessToken": shareToken])
        if let data = json["data"] as? [String: Any] {
            var direct = jsonString(data, "signedURL")
            if direct.isEmpty { direct = jsonString(data, "signedUrl") }
            if direct.isEmpty { direct = jsonString(data, "downloadUrl") }
            if direct.isEmpty { direct = jsonString(data, "url") }
            if let url = URL(string: direct), !direct.isEmpty {
                var resolved = item
                resolved.downloadURL = url
                resolved.headers = ["Referer": "https://www.guangyapan.com/"]
                return resolved
            }
        }
        // 207 等：分享者未开免登录下载，登录转存
        let stored = tokenJSON(provider: .guangya)
        guard let access = stored["access_token"] as? String, !access.isEmpty else {
            throw fail("分享者未开启免登录下载：到「我的」登录光鸭后再下载")
        }
        // 临时目录
        let createJSON = try await call("/userres/v1/file/create_folder",
                                        ["parentId": "",
                                         "fileName": "AsterLink临时转存_\(UUID().uuidString.prefix(8))"],
                                        access: access)
        var folderID = ""
        if let data = createJSON["data"] as? [String: Any] {
            folderID = jsonString(data, "fileId")
            if folderID.isEmpty { folderID = jsonString(data, "id") }
        }
        // 转存（临时目录建失败就转存到根目录）
        let restoreJSON = try await call("/userres/v1/restore_share",
                                         ["accessToken": shareToken,
                                          "fileIds": [item.id],
                                          "parentId": folderID],
                                         access: access)
        guard let restoreData = restoreJSON["data"] as? [String: Any] else {
            throw fail("光鸭转存失败（登录可能已失效，请重新登录）")
        }
        let taskID = jsonString(restoreData, "taskId")
        if !taskID.isEmpty {
            for _ in 0..<60 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                let statusJSON = try await call("/userres/v1/get_task_status",
                                                ["taskId": taskID], access: access)
                let status = (statusJSON["data"] as? [String: Any])
                    .map { jsonInt($0, "status") } ?? 0
                if status == 2 { break }
                if status == 3 { throw fail("光鸭转存任务失败（可能空间不足）") }
            }
        }
        // 在临时目录（或根目录）找副本
        var newID = ""
        for _ in 0..<10 {
            let listJSON = try await call("/userres/v1/file/get_file_list",
                                          ["parentId": folderID, "pageSize": 100,
                                           "orderBy": 0, "sortType": 0, "page": 0],
                                          access: access)
            if let data = listJSON["data"] as? [String: Any],
               let list = data["list"] as? [[String: Any]],
               let copy = list.first(where: { jsonString($0, "fileName") == item.name }) {
                newID = jsonString(copy, "fileId")
                break
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        guard !newID.isEmpty else { throw fail("光鸭转存后未找到文件") }
        let dlJSON = try await call("/userres/v1/get_res_download_url",
                                    ["fileId": newID], access: access)
        var direct = ""
        if let data = dlJSON["data"] as? [String: Any] {
            direct = jsonString(data, "signedURL")
            if direct.isEmpty { direct = jsonString(data, "signedUrl") }
            if direct.isEmpty { direct = jsonString(data, "downloadUrl") }
        }
        guard let url = URL(string: direct), !direct.isEmpty else {
            throw fail("光鸭取链失败")
        }
        var resolved = item
        resolved.downloadURL = url
        resolved.headers = ["Referer": "https://www.guangyapan.com/"]
        return resolved
    }
}
