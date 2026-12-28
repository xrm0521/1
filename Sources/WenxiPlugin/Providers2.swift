import Foundation
import CryptoKit
import CommonCrypto

// 迅雷 / 115 / 天翼 / 移动云盘。协议移植自 文析助手 AsterLink (AGPL-3.0)；
// 115 加密改编自 SheltonZhu/115driver (MIT)。四家均可免登录列目录，下载需登录。

func md5Hex(_ s: String) -> String {
    Insecure.MD5.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
}

func storedCookieHeader(provider: ProviderKind) -> String {
    WenxiStore.cookies(provider: provider).values
        .flatMap { $0.map { "\($0.key)=\($0.value)" } }
        .joined(separator: "; ")
}

// MARK: - 迅雷

final class XunleiProvider: ShareProvider {
    let kind: ProviderKind = .xunlei
    private let http = HTTPClient()
    private static let clientID = "Xqp0kJBXWhwaTpB6"
    private static let version = "1.93.9"
    private static let salts = [
        "nSRZ+dnDOmo6D1T2nSKYP2qJ", "IYXEGQcnn9EPsfbBGN7mOTeo", "KsNB42qr58JR7sZw/ZJpH+cy2",
        "GxVMxHYFNwWCjtPE", "+QoEaqp", "hsCZLjlslE/6v6uziIzGCnw7mL", "1X5EmnTRduq9YHHJrna",
        "vtWp5chbRbIiVvNn+l", "Zfk0F", "l", "Wj+LeMfybKPoZep3m6T3k", "lybzZGLYzhgBwM3CDO",
        "7oNGgod8jui69+Z", "pGW", "+gjRQKugSO3PXtWKa31cYZKI+z",
    ]

    private var deviceID: String {
        let defaults = UserDefaults.standard
        if let existing = defaults.string(forKey: "wenxi.xunlei.device") { return existing }
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        defaults.set(id, forKey: "wenxi.xunlei.device")
        return id
    }

    private func captchaToken(action: String) async throws -> String {
        let timestamp = String(Int64(Date().timeIntervalSince1970 * 1000))
        var d = Self.clientID + Self.version + "pan.xunlei.com" + deviceID + timestamp
        for salt in Self.salts { d = md5Hex(d + salt) }
        let body: [String: Any] = [
            "client_id": Self.clientID, "device_id": deviceID, "action": action,
            "captcha_token": "",
            "meta": ["client_version": Self.version, "package_name": "pan.xunlei.com",
                     "timestamp": timestamp, "captcha_sign": "1." + d,
                     "user_id": ""] as [String: Any],
        ]
        let resp = try await http.postJSON(
            URL(string: "https://xluser-ssl.xunlei.com/v1/shield/captcha/init")!,
            referer: URL(string: "https://pan.xunlei.com/"), object: body,
            headers: baseHeaders())
        guard let json = resp.json else { throw fail("迅雷验证接口响应异常") }
        if !jsonString(json, "url").isEmpty {
            throw fail("迅雷要求人工验证，请到「我的」打开迅雷登录完成验证后重试")
        }
        let token = jsonString(json, "captcha_token")
        guard !token.isEmpty else { throw fail("迅雷验证 token 获取失败") }
        return token
    }

    private func baseHeaders() -> [String: String] {
        ["X-Client-Id": Self.clientID, "X-Device-Id": deviceID,
         "X-Client-Version": Self.version, "Accept": "application/json;charset=UTF-8"]
    }

    private func shareID(from url: URL) -> String? {
        regexFirst(#"/s/([A-Za-z0-9_-]+)"#, in: url.path)
    }

    func parse(link: RecognizedLink, parentID: String) async throws -> ParseResult {
        guard let shareID = shareID(from: link.url) else { throw fail("迅雷分享链接无效") }
        if parentID == "0" {
            let token = try await captchaToken(action: "GET:/drive/v1/share")
            var components = URLComponents(string: "https://api-pan.xunlei.com/drive/v1/share")!
            components.queryItems = [
                URLQueryItem(name: "share_id", value: shareID),
                URLQueryItem(name: "pass_code", value: link.extractCode ?? ""),
                URLQueryItem(name: "limit", value: "100"),
                URLQueryItem(name: "page_token", value: ""),
                URLQueryItem(name: "thumbnail_size", value: "SIZE_LARGE"),
            ]
            var headers = baseHeaders(); headers["X-Captcha-Token"] = token
            let resp = try await http.get(components.url!,
                                          referer: URL(string: "https://pan.xunlei.com/"),
                                          headers: headers)
            guard let json = resp.json else { throw fail("迅雷响应异常") }
            let status = jsonString(json, "share_status")
            if status == "PASS_CODE_ERROR" { throw fail("迅雷提取码错误") }
            if status.hasPrefix("PASS_CODE") { throw fail("此迅雷分享需要提取码") }
            if status != "OK" && !status.isEmpty { throw fail("迅雷分享状态异常：\(status)") }
            let items = files(from: json, passCodeToken: jsonString(json, "pass_code_token"))
            return ParseResult(title: jsonString(json, "title").isEmpty ? "迅雷分享" : jsonString(json, "title"),
                               provider: kind, items: items)
        }
        // 子目录：parentID 形如 文件夹id|pass_code_token
        let parts = parentID.split(separator: "|", maxSplits: 1).map(String.init)
        let token = try await captchaToken(action: "GET:/drive/v1/share/detail")
        var components = URLComponents(string: "https://api-pan.xunlei.com/drive/v1/share/detail")!
        components.queryItems = [
            URLQueryItem(name: "share_id", value: shareID),
            URLQueryItem(name: "parent_id", value: parts.first ?? ""),
            URLQueryItem(name: "pass_code_token", value: parts.count > 1 ? parts[1] : ""),
            URLQueryItem(name: "limit", value: "100"),
            URLQueryItem(name: "page_token", value: ""),
            URLQueryItem(name: "thumbnail_size", value: "SIZE_LARGE"),
        ]
        var headers = baseHeaders(); headers["X-Captcha-Token"] = token
        let resp = try await http.get(components.url!,
                                      referer: URL(string: "https://pan.xunlei.com/"),
                                      headers: headers)
        guard let json = resp.json else { throw fail("迅雷响应异常") }
        let items = files(from: json, passCodeToken: parts.count > 1 ? parts[1] : "")
        return ParseResult(title: "迅雷分享", provider: kind, items: items, parentID: parentID)
    }

    private func files(from json: [String: Any], passCodeToken: String) -> [CloudItem] {
        ((json["files"] as? [[String: Any]]) ?? []).map { j in
            let isDir = jsonString(j, "kind") == "drive#folder"
            return CloudItem(
                id: isDir ? "\(jsonString(j, "id"))|\(passCodeToken)" : jsonString(j, "id"),
                name: jsonString(j, "name"),
                size: Int64(jsonString(j, "size")) ?? 0,
                isDirectory: isDir,
                modified: jsonString(j, "modified_time"),
                extra: ["pass_code_token": passCodeToken])
        }
    }

    func resolveDownload(item: CloudItem, link: RecognizedLink) async throws -> CloudItem {
        guard let token = WenxiStore.token(provider: .xunlei), !token.isEmpty else {
            throw fail("迅雷下载需要登录：到「我的」打开迅雷登录并保存登录状态")
        }
        guard let shareID = shareID(from: link.url) else { throw fail("迅雷分享链接无效") }
        func authHeaders(action: String) async throws -> [String: String] {
            var h = baseHeaders()
            h["Authorization"] = "Bearer \(token)"
            h["X-Captcha-Token"] = try await captchaToken(action: action)
            return h
        }
        let referer = URL(string: "https://pan.xunlei.com/")!
        // 1) 临时目录
        var headers = try await authHeaders(action: "POST:/drive/v1/files")
        let create = try await http.postJSON(
            URL(string: "https://api-pan.xunlei.com/drive/v1/files")!, referer: referer,
            object: ["kind": "drive#folder", "name": "文析转存\(Int(Date().timeIntervalSince1970))",
                     "parent_id": "", "space": ""], headers: headers)
        guard let createJSON = create.json,
              let folder = createJSON["file"] as? [String: Any],
              !jsonString(folder, "id").isEmpty else {
            throw fail("迅雷转存失败（登录可能已失效，请重新登录）")
        }
        let folderID = jsonString(folder, "id")
        let makeAuthHeaders = authHeaders
        defer {
            Task {
                let h = (try? await makeAuthHeaders("POST:/drive/v1/files:batchDelete")) ?? [:]
                _ = try? await self.http.postJSON(
                    URL(string: "https://api-pan.xunlei.com/drive/v1/files:batchDelete")!,
                    referer: referer, object: ["ids": [folderID], "space": ""], headers: h)
            }
        }
        // 2) 转存
        headers = try await authHeaders(action: "POST:/drive/v1/share/restore")
        let restore = try await http.postJSON(
            URL(string: "https://api-pan.xunlei.com/drive/v1/share/restore")!, referer: referer,
            object: ["share_id": shareID,
                     "pass_code_token": item.extra["pass_code_token"] ?? "",
                     "parent_id": folderID, "ancestor_ids": [String](),
                     "file_ids": [item.id], "specify_parent_id": true], headers: headers)
        guard let restoreJSON = restore.json else { throw fail("迅雷转存响应异常") }
        var newID = ""
        if let params = restoreJSON["params"] as? [String: Any] {
            if let trace = params["trace_file_ids"] as? String,
               let data = trace.data(using: .utf8),
               let map = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                newID = jsonString(map, item.id)
            }
            if newID.isEmpty { newID = jsonString(params, "file_id") }
        }
        guard !newID.isEmpty else {
            throw fail("迅雷转存失败：\(jsonString(restoreJSON, "error_description"))")
        }
        // 3) 取链
        headers = try await authHeaders(action: "GET:/drive/v1/files/\(newID)")
        let detail = try await http.get(
            URL(string: "https://api-pan.xunlei.com/drive/v1/files/\(newID)?_magic=2021&usage=PLAY&thumbnail_size=SIZE_LARGE")!,
            referer: referer, headers: headers)
        guard let detailJSON = detail.json else { throw fail("迅雷取链响应异常") }
        var direct = ""
        if let links = detailJSON["links"] as? [String: Any],
           let octet = links["application/octet-stream"] as? [String: Any] {
            direct = jsonString(octet, "url")
        }
        if direct.isEmpty { direct = jsonString(detailJSON, "web_content_link") }
        guard let url = URL(string: direct) else { throw fail("迅雷未返回下载地址") }
        var resolved = item
        resolved.downloadURL = url
        resolved.headers = ["User-Agent": "ANDROID-com.xunlei.downloadprovider/8.31.0.9726 netWorkType/5G appid/40"]
        return resolved
    }
}

// MARK: - 115

final class Pan115Provider: ShareProvider {
    let kind: ProviderKind = .pan115
    private let http = HTTPClient()

    private func shareCode(from url: URL) -> String? {
        regexFirst(#"/s/([A-Za-z0-9]+)"#, in: url.path)
    }

    func parse(link: RecognizedLink, parentID: String) async throws -> ParseResult {
        guard let code = shareCode(from: link.url) else { throw fail("115 分享链接无效") }
        var items: [CloudItem] = []
        var offset = 0
        var title = "115分享"
        for _ in 0..<20 {
            var components = URLComponents(string: "https://115cdn.com/webapi/share/snap")!
            components.queryItems = [
                URLQueryItem(name: "share_code", value: code),
                URLQueryItem(name: "receive_code", value: link.extractCode ?? ""),
                URLQueryItem(name: "cid", value: parentID),
                URLQueryItem(name: "offset", value: String(offset)),
                URLQueryItem(name: "limit", value: "500"),
                URLQueryItem(name: "asc", value: "1"),
                URLQueryItem(name: "o", value: "file_name"),
            ]
            let resp = try await http.get(components.url!,
                                          referer: URL(string: "https://115.com/"))
            guard let json = resp.json else { throw fail("115 返回了验证页面，请稍后重试") }
            guard (json["state"] as? Bool) == true else {
                let message = jsonString(json, "error")
                if message.contains("提取码") { throw fail("115 提取码错误或缺失") }
                throw fail(message.isEmpty ? "115 分享解析失败" : "115：\(message)")
            }
            guard let data = json["data"] as? [String: Any] else { break }
            if let info = data["shareinfo"] as? [String: Any] {
                let t = jsonString(info, "share_title")
                if !t.isEmpty { title = t }
            }
            let list = (data["list"] as? [[String: Any]]) ?? []
            for j in list {
                let fid = jsonString(j, "fid")
                let cid = jsonString(j, "cid")
                let isDir = fid.isEmpty
                items.append(CloudItem(
                    id: isDir ? cid : fid,
                    name: jsonString(j, "n"),
                    size: jsonInt(j, "s"),
                    isDirectory: isDir,
                    extra: ["sha": jsonString(j, "sha")]))
            }
            offset += list.count
            if list.isEmpty || offset >= Int(jsonInt(data, "count")) { break }
        }
        return ParseResult(title: title, provider: kind, items: items, parentID: parentID)
    }

    func resolveDownload(item: CloudItem, link: RecognizedLink) async throws -> CloudItem {
        let cookie = storedCookieHeader(provider: .pan115)
        guard cookie.contains("UID=") else {
            throw fail("115 下载需要登录：到「我的」打开 115 登录并保存登录状态")
        }
        guard let code = shareCode(from: link.url) else { throw fail("115 分享链接无效") }
        let payload: [String: Any] = ["share_code": code,
                                      "receive_code": link.extractCode ?? "",
                                      "file_id": item.id]
        let payloadData = try JSONSerialization.data(withJSONObject: payload)
        let (key, encoded) = M115.encode(payloadData)
        let timestamp = Int(Date().timeIntervalSince1970)
        let request = try await http.request(
            "POST", URL(string: "https://proapi.115.com/app/share/downurl?t=\(timestamp)")!,
            referer: URL(string: "https://115.com/"),
            headers: ["Cookie": cookie,
                      "User-Agent": HTTPClient.desktopUA + " 115Browser/27.0.5.7"],
            body: "data=\(formEscape(encoded))".data(using: .utf8),
            contentType: "application/x-www-form-urlencoded; charset=utf-8")
        guard let json = request.json else { throw fail("115 下载接口响应异常") }
        guard (json["state"] as? Bool) == true else {
            let message = jsonString(json, "error")
            throw fail(message.isEmpty ? "115 获取下载链接失败（登录可能已失效）" : "115：\(message)")
        }
        guard let plain = M115.decode(jsonString(json, "data"), key: key),
              let decoded = (try? JSONSerialization.jsonObject(with: plain)) as? [String: Any],
              let urlObj = decoded["url"] as? [String: Any],
              let url = URL(string: jsonString(urlObj, "url")) else {
            throw fail("115 下载地址解密失败")
        }
        var resolved = item
        resolved.downloadURL = url
        resolved.headers = ["Referer": "https://115.com/",
                            "User-Agent": HTTPClient.desktopUA + " 115Browser/27.0.5.7"]
        return resolved
    }
}

/// 115 m115 加密（改编自 SheltonZhu/115driver, MIT）
enum M115 {
    static let seed: [UInt8] = [
        0xf0,0xe5,0x69,0xae,0xbf,0xdc,0xbf,0x8a,0x1a,0x45,0xe8,0xbe,0x7d,0xa6,0x73,0xb8,
        0xde,0x8f,0xe7,0xc4,0x45,0xda,0x86,0xc4,0x9b,0x64,0x8b,0x14,0x6a,0xb4,0xf1,0xaa,
        0x38,0x01,0x35,0x9e,0x26,0x69,0x2c,0x86,0x00,0x6b,0x4f,0xa5,0x36,0x34,0x62,0xa6,
        0x2a,0x96,0x68,0x18,0xf2,0x4a,0xfd,0xbd,0x6b,0x97,0x8f,0x4d,0x8f,0x89,0x13,0xb7,
        0x6c,0x8e,0x93,0xed,0x0e,0x0d,0x48,0x3e,0xd7,0x2f,0x88,0xd8,0xfe,0xfe,0x7e,0x86,
        0x50,0x95,0x4f,0xd1,0xeb,0x83,0x26,0x34,0xdb,0x66,0x7b,0x9c,0x7e,0x9d,0x7a,0x81,
        0x32,0xea,0xb6,0x33,0xde,0x3a,0xa9,0x59,0x34,0x66,0x3b,0xaa,0xba,0x81,0x60,0x48,
        0xb9,0xd5,0x81,0x9c,0xf8,0x6c,0x84,0x77,0xff,0x54,0x78,0x26,0x5f,0xbe,0xe8,0x1e,
        0x36,0x9f,0x34,0x80,0x5c,0x45,0x2c,0x9b,0x76,0xd5,0x1b,0x8f,0xcc,0xc3,0xb8,0xf5,
    ]
    static let client: [UInt8] = [0x78,0x06,0xad,0x4c,0x33,0x86,0x5d,0x18,0x4c,0x01,0x3f,0x46]
    static let modulusHex = "8686980c0f5a24c4b9d43020cd2c22703ff3f450756529058b1cf88f09b8602136477198a6e2683149659bd122c33592fdb5ad47944ad1ea4d36c6b172aad6338c3bb6ac6227502d010993ac967d1aef00f0c8e038de2e4d3bc2ec368af2e9f10a6f1eda4f7262f136420c07c331b871bf139f74f3010e3c4fe57df3afb71683"

    static func derive(_ seedBytes: [UInt8], size: Int) -> [UInt8] {
        (0..<size).map { i in
            UInt8(truncatingIfNeeded: (Int(seedBytes[i]) + Int(seed[size * i])) & 0xff)
                ^ seed[size * (size - 1 - i)]
        }
    }
    static func xor(_ data: [UInt8], _ key: [UInt8]) -> [UInt8] {
        let mod = data.count % 4
        return data.enumerated().map { i, byte in
            byte ^ key[(i < mod ? i : i - mod) % key.count]
        }
    }
    static func encode(_ json: Data) -> (key: [UInt8], base64: String) {
        var rng = SystemRandomNumberGenerator()
        let key = (0..<16).map { _ in UInt8.random(in: 1...255, using: &rng) }
        let inner = xor(Array(json), derive(key, size: 4)).reversed()
        let raw = key + xor(Array(inner), client)
        var out: [UInt8] = []
        var offset = 0
        while offset < raw.count {
            let chunk = Array(raw[offset..<min(offset + 117, raw.count)])
            offset += chunk.count
            var block: [UInt8] = [0x00, 0x02]
            let padCount = 128 - chunk.count - 3
            for _ in 0..<padCount { block.append(UInt8.random(in: 1...255, using: &rng)) }
            block.append(0x00)
            block.append(contentsOf: chunk)
            out.append(contentsOf: BigInt.rsaPublic(block, modulusHex: modulusHex))
        }
        return (key, Data(out).base64EncodedString())
    }
    static func decode(_ base64: String, key: [UInt8]) -> Data? {
        guard let data = Data(base64Encoded: base64) else { return nil }
        let bytes = Array(data)
        var plain: [UInt8] = []
        var offset = 0
        while offset + 128 <= bytes.count {
            let block = BigInt.rsaPublic(Array(bytes[offset..<offset + 128]),
                                         modulusHex: modulusHex)
            offset += 128
            guard block.count == 128, block[0] == 0 else { return nil }
            guard let separator = block.dropFirst(2).firstIndex(of: 0) else { return nil }
            plain.append(contentsOf: block[(separator + 1)...])
        }
        guard plain.count > 16 else { return nil }
        let head = Array(plain[0..<16])
        let body = Array(plain[16...])
        let step1 = xor(body, derive(head, size: 12)).reversed()
        return Data(xor(Array(step1), derive(key, size: 4)))
    }
}

/// 1024 位大整数模幂（RSA 公钥运算 e=65537），小端 UInt64 肢
enum BigInt {
    typealias Limbs = [UInt64]
    static func fromBytesBE(_ bytes: [UInt8]) -> Limbs {
        var limbs = Limbs(repeating: 0, count: 16)
        for (i, byte) in bytes.reversed().enumerated() {
            limbs[i / 8] |= UInt64(byte) << (8 * (i % 8))
        }
        return limbs
    }
    static func toBytesBE(_ limbs: Limbs) -> [UInt8] {
        (0..<128).reversed().map { i in
            UInt8(truncatingIfNeeded: limbs[i / 8] >> (8 * (i % 8)))
        }
    }
    static func compare(_ a: Limbs, _ b: Limbs) -> Int {
        for i in stride(from: 15, through: 0, by: -1) {
            if a[i] != b[i] { return a[i] > b[i] ? 1 : -1 }
        }
        return 0
    }
    static func subtract(_ a: Limbs, _ b: Limbs) -> Limbs {
        var result = Limbs(repeating: 0, count: 16)
        var borrow: UInt64 = 0
        for i in 0..<16 {
            let (d1, o1) = a[i].subtractingReportingOverflow(b[i])
            let (d2, o2) = d1.subtractingReportingOverflow(borrow)
            result[i] = d2
            borrow = (o1 || o2) ? 1 : 0
        }
        return result
    }
    static func mulMod(_ a: Limbs, _ b: Limbs, _ mod: Limbs) -> Limbs {
        // 32 肢乘积后逐位约减（简单但够用：65537 次方只需 17 次乘法）
        var product = [UInt64](repeating: 0, count: 32)
        for i in 0..<16 where a[i] != 0 {
            // UInt128 是 iOS 18+ 类型，部署目标 iOS 16 不能用，改全宽乘法+进位
            var carry: UInt64 = 0
            for j in 0..<16 {
                let (hi, lo) = a[i].multipliedFullWidth(by: b[j])
                let (s1, o1) = product[i + j].addingReportingOverflow(lo)
                let (s2, o2) = s1.addingReportingOverflow(carry)
                product[i + j] = s2
                carry = hi &+ (o1 ? 1 : 0) &+ (o2 ? 1 : 0)
            }
            var k = i + 16
            while carry > 0 && k < 32 {
                let (s, o) = product[k].addingReportingOverflow(carry)
                product[k] = s
                carry = o ? 1 : 0
                k += 1
            }
        }
        // 长除法约减：从高位逐位
        var remainder = Limbs(repeating: 0, count: 16)
        for bit in stride(from: 2047, through: 0, by: -1) {
            // remainder <<= 1
            var carry: UInt64 = 0
            for i in 0..<16 {
                let next = remainder[i] >> 63
                remainder[i] = (remainder[i] << 1) | carry
                carry = next
            }
            remainder[0] |= (product[bit / 64] >> (bit % 64)) & 1
            if carry != 0 || compare(remainder, mod) >= 0 {
                remainder = subtract(remainder, mod)
            }
        }
        return remainder
    }
    static func rsaPublic(_ block: [UInt8], modulusHex: String) -> [UInt8] {
        var modulusBytes: [UInt8] = []
        var hex = modulusHex
        if hex.count % 2 == 1 { hex = "0" + hex }
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            modulusBytes.append(UInt8(hex[idx..<next], radix: 16) ?? 0)
            idx = next
        }
        let mod = fromBytesBE(modulusBytes)
        var base = fromBytesBE(block)
        if compare(base, mod) >= 0 { base = subtract(base, mod) }
        var result = Limbs(repeating: 0, count: 16)
        result[0] = 1
        var exponent = 65537
        var b = base
        while exponent > 0 {
            if exponent & 1 == 1 { result = mulMod(result, b, mod) }
            exponent >>= 1
            if exponent > 0 { b = mulMod(b, b, mod) }
        }
        return toBytesBE(result)
    }
}

// MARK: - 天翼云盘

final class TianyiProvider: ShareProvider {
    let kind: ProviderKind = .tianyi
    private let http = HTTPClient()

    private func shareCode(from url: URL) -> String? {
        if let code = regexFirst(#"/t/([A-Za-z0-9]+)"#, in: url.path) { return code }
        if let code = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "code" })?.value { return code }
        if let fragment = url.fragment,
           let code = regexFirst(#"/t/([A-Za-z0-9]+)"#, in: fragment) { return code }
        return nil
    }

    private func api(_ path: String, _ params: [String: String],
                     extraHeaders: [String: String] = [:]) async throws -> [String: Any] {
        var components = URLComponents(string: "https://cloud.189.cn/api/\(path).action")!
        var query = params.map { URLQueryItem(name: $0.key, value: $0.value) }
        query.append(URLQueryItem(name: "noCache",
                                  value: String(Int64(Date().timeIntervalSince1970 * 1_000_000))))
        components.queryItems = query
        var headers = ["Accept": "application/json;charset=UTF-8", "Sign-Type": "1"]
        for (k, v) in extraHeaders { headers[k] = v }
        let resp = try await http.get(components.url!,
                                      referer: URL(string: "https://cloud.189.cn/web/"),
                                      headers: headers)
        guard let json = resp.json else {
            throw fail("天翼响应异常（HTTP \(resp.status)）")
        }
        let resCode = jsonInt(json, "res_code")
        if resCode != 0 {
            let errorCode = jsonString(json, "errorCode")
            let message = jsonString(json, "res_message")
            switch errorCode {
            case "ShareAuditNotPass", "ShareAuditWaiting":
                throw fail("天翼分享审核未通过或审核中")
            case "AccessCodeError", "ShareAccessCodeNotMatch":
                throw fail("天翼访问码错误")
            case "ShareNotFound", "ShareExpired", "ShareCanceled":
                throw fail("天翼分享不存在或已失效")
            default:
                throw fail(message.isEmpty ? "天翼请求失败（\(errorCode)）" : "天翼：\(message)")
            }
        }
        return json
    }

    /// 解析分享上下文：shareId / 根 fileId / 是否文件夹
    private func context(link: RecognizedLink) async throws
        -> (shareID: String, rootFileID: String, isFolder: Bool, title: String) {
        guard let code = shareCode(from: link.url) else { throw fail("天翼分享链接无效") }
        let info = try await api("open/share/getShareInfoByCodeV2", ["shareCode": code])
        var shareID = jsonString(info, "shareId")
        let shareType = jsonInt(info, "shareType")
        if shareID.isEmpty || shareType == 3 {
            guard shareType != 3 || !(link.extractCode ?? "").isEmpty else {
                throw fail("此天翼分享需要访问码")
            }
            let checked = try await api("open/share/checkAccessCode",
                                        ["shareCode": code,
                                         "accessCode": link.extractCode ?? ""])
            shareID = jsonString(checked, "shareId")
        }
        return (shareID, jsonString(info, "fileId"),
                (info["isFolder"] as? Bool) ?? false,
                jsonString(info, "fileName"))
    }

    func parse(link: RecognizedLink, parentID: String) async throws -> ParseResult {
        let ctx = try await context(link: link)
        let fileID = parentID == "0" ? ctx.rootFileID : parentID
        var headers: [String: String] = [:]
        if let code = link.extractCode, !code.isEmpty {
            headers["Cookie"] = "share_\(ctx.shareID)=\(code)"
        }
        var params: [String: String] = [
            "pageNum": "1", "pageSize": "60", "iconOption": "5",
            "orderBy": "lastOpTime", "descending": "true",
            "fileId": fileID, "isFolder": ctx.isFolder ? "true" : "false",
            "shareId": ctx.shareID, "shareMode": "1",
            "accessCode": link.extractCode ?? "",
        ]
        if ctx.isFolder { params["shareDirFileId"] = fileID }
        let json = try await api("open/share/listShareDir", params, extraHeaders: headers)
        guard let ao = json["fileListAO"] as? [String: Any] else {
            throw fail("天翼文件列表响应不完整")
        }
        var items: [CloudItem] = []
        for j in (ao["folderList"] as? [[String: Any]]) ?? [] {
            items.append(CloudItem(id: jsonString(j, "id"), name: jsonString(j, "name"),
                                   isDirectory: true,
                                   extra: ["shareId": ctx.shareID]))
        }
        for j in (ao["fileList"] as? [[String: Any]]) ?? [] {
            items.append(CloudItem(id: jsonString(j, "id"), name: jsonString(j, "name"),
                                   size: jsonInt(j, "size"),
                                   modified: jsonString(j, "lastOpTime"),
                                   extra: ["shareId": ctx.shareID, "md5": jsonString(j, "md5")]))
        }
        return ParseResult(title: ctx.title.isEmpty ? "天翼分享" : ctx.title,
                           provider: kind, items: items, parentID: fileID)
    }

    func resolveDownload(item: CloudItem, link: RecognizedLink) async throws -> CloudItem {
        let cookie = storedCookieHeader(provider: .tianyi)
        guard cookie.contains("COOKIE_LOGIN_USER") || cookie.contains("LOGIN_USER") else {
            throw fail("天翼下载需要登录：到「我的」打开天翼登录并保存登录状态")
        }
        let shareID = item.extra["shareId"] ?? ""
        var cookieHeader = cookie
        if let code = link.extractCode, !code.isEmpty {
            cookieHeader += "; share_\(shareID)=\(code)"
        }
        let json = try await api("open/file/getFileDownloadUrl",
                                 ["fileId": item.id, "dt": "1", "shareId": shareID],
                                 extraHeaders: ["Cookie": cookieHeader])
        var direct = jsonString(json, "fileDownloadUrl")
            .replacingOccurrences(of: "&amp;", with: "&")
        if direct.hasPrefix("http://download.cloud.189.cn") {
            direct = "https://" + String(direct.dropFirst("http://".count))
        }
        guard let url = URL(string: direct) else { throw fail("天翼未返回下载地址") }
        var resolved = item
        resolved.downloadURL = url
        resolved.headers = ["Referer": "https://cloud.189.cn/"]
        return resolved
    }
}

// MARK: - 移动云盘（和彩云）

final class C139Provider: ShareProvider {
    let kind: ProviderKind = .c139
    private let http = HTTPClient()
    private static let aesKey = Array("PVGDwmcvfs1uV3d1".utf8)
    private static let base = "https://share-kd-njs.yun.139.com/yun-share/richlifeApp/devapp"

    private func linkID(from url: URL) -> String? {
        if let id = regexFirst(#"/w/i/([A-Za-z0-9_-]+)"#, in: url.path) { return id }
        if let fragment = url.fragment,
           let id = regexFirst(#"/w/i/([A-Za-z0-9_-]+)"#, in: fragment) { return id }
        if let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "linkID" })?.value { return id }
        return regexFirst(#"/w/([A-Za-z0-9_-]+)"#, in: url.path)
    }

    private func encrypt(_ plain: String) -> String {
        var rng = SystemRandomNumberGenerator()
        let iv = (0..<16).map { _ in UInt8.random(in: 0...255, using: &rng) }
        let data = Array(plain.utf8)
        var out = [UInt8](repeating: 0, count: data.count + Int(kCCBlockSizeAES128))
        var outLength = 0
        let status = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES),
                             CCOptions(kCCOptionPKCS7Padding),
                             Self.aesKey, Self.aesKey.count, iv,
                             data, data.count, &out, out.count, &outLength)
        guard status == CCCryptorStatus(kCCSuccess) else { return "" }
        return Data(iv + out[0..<outLength]).base64EncodedString()
    }

    private func decrypt(_ base64: String) -> String? {
        guard let raw = Data(base64Encoded: base64), raw.count > 16 else { return nil }
        let iv = Array(raw[0..<16])
        let cipher = Array(raw[16...])
        var out = [UInt8](repeating: 0, count: cipher.count + Int(kCCBlockSizeAES128))
        var outLength = 0
        let status = CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                             CCOptions(kCCOptionPKCS7Padding),
                             Self.aesKey, Self.aesKey.count, iv,
                             cipher, cipher.count, &out, out.count, &outLength)
        guard status == CCCryptorStatus(kCCSuccess) else { return nil }
        return String(bytes: Array(out[0..<outLength]), encoding: .utf8)
    }

    private func call(_ path: String, plainObject: [String: Any],
                      signed: Bool = false) async throws -> [String: Any] {
        let plainData = try JSONSerialization.data(withJSONObject: plainObject)
        let plain = String(data: plainData, encoding: .utf8) ?? "{}"
        var headers: [String: String] = [
            "hcy-cool-flag": "1",
            "x-deviceinfo": "||3|12.27.0|||||chrome 150.0.0.0|360X444|zh-cn|||",
            "x-huawei-channelsrc": "10245500",
            "x-mm-source": "0002",
            "User-Agent": "Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 Chrome/150.0.0.0 Mobile Safari/537.36",
        ]
        if signed, let auth = authorization() {
            headers["Authorization"] = auth
            headers["mcloud-sign"] = Self.mcloudSign(body: plain)
            let cookie = storedCookieHeader(provider: .c139)
            if !cookie.isEmpty { headers["Cookie"] = cookie }
        }
        let resp = try await http.request(
            "POST", URL(string: "\(Self.base)/\(path)")!,
            referer: URL(string: "https://yun.139.com/"),
            headers: headers,
            body: encrypt(plain).data(using: .utf8),
            contentType: "application/json;charset=UTF-8")
        var text = resp.text
        if (try? JSONSerialization.jsonObject(with: Data(text.utf8))) == nil {
            text = decrypt(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? text
        }
        guard let json = (try? JSONSerialization.jsonObject(with: Data(text.utf8)))
            as? [String: Any] else {
            throw fail("移动云盘响应异常（HTTP \(resp.status)）")
        }
        let resultCode = jsonString(json, "resultCode")
        if resultCode == "9188" { throw fail("移动云盘提取码错误或缺失") }
        if !resultCode.isEmpty && resultCode != "0" && resultCode != "0000" {
            let desc = jsonString(json, "desc")
            throw fail(desc.isEmpty ? "移动云盘请求失败（\(resultCode)）" : "移动云盘：\(desc)")
        }
        return json
    }

    private func authorization() -> String? {
        let cookies = WenxiStore.cookies(provider: .c139).values
            .reduce(into: [String: String]()) { $0.merge($1) { _, new in new } }
        if let auth = cookies["authorization"], !auth.isEmpty { return auth }
        if let token = WenxiStore.token(provider: .c139), !token.isEmpty { return token }
        return nil
    }

    private func account() -> String {
        guard let auth = authorization(),
              let data = Data(base64Encoded: auth.replacingOccurrences(of: "Basic ", with: "")),
              let decoded = String(data: data, encoding: .utf8) else { return "" }
        let parts = decoded.split(separator: ":").map(String.init)
        return parts.count > 1 ? parts[1] : ""
    }

    static func mcloudSign(body: String) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let timestamp = formatter.string(from: Date())
        let random = String((0..<16).map { _ in
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789".randomElement()!
        })
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.!~*'()")
        let encoded = body.addingPercentEncoding(withAllowedCharacters: allowed) ?? body
        let sorted = String(encoded.sorted())
        let sign = md5Hex(md5Hex(Data(sorted.utf8).base64EncodedString())
                          + md5Hex("\(timestamp):\(random)")).uppercased()
        return "\(timestamp),\(random),\(sign)"
    }

    func parse(link: RecognizedLink, parentID: String) async throws -> ParseResult {
        guard let id = linkID(from: link.url) else { throw fail("移动云盘分享链接无效") }
        var items: [CloudItem] = []
        var title = "移动云盘分享"
        for page in 1...10 {
            let plain: [String: Any] = [
                "getOutLinkInfoReq": [
                    "account": account(), "linkID": id,
                    "passwd": link.extractCode ?? "",
                    "caSrt": 1, "coSrt": 1, "srtDr": 0,
                    "bNum": page, "pCaID": parentID == "0" ? "root" : parentID,
                    "eNum": 200,
                ] as [String: Any],
            ]
            let json = try await call("IOutLink/getOutLinkInfoV6", plainObject: plain,
                                      signed: authorization() != nil)
            guard let data = json["data"] as? [String: Any] else { break }
            for j in (data["caLst"] as? [[String: Any]]) ?? [] {
                items.append(CloudItem(id: jsonString(j, "caID"),
                                       name: jsonString(j, "caName"),
                                       isDirectory: true,
                                       modified: jsonString(j, "udTime")))
            }
            for j in (data["coLst"] as? [[String: Any]]) ?? [] {
                items.append(CloudItem(id: jsonString(j, "coID"),
                                       name: jsonString(j, "coName"),
                                       size: jsonInt(j, "coSize"),
                                       extra: ["hash": jsonString(j, "contentHash")]))
            }
            if jsonInt(data, "nextPageCursor") == 0
                || ((data["coLst"] as? [Any])?.count ?? 0) < 200 { break }
        }
        if items.first != nil, parentID == "0" {
            title = items.count == 1 ? items[0].name : "移动云盘分享"
        }
        return ParseResult(title: title, provider: kind, items: items, parentID: parentID)
    }

    func resolveDownload(item: CloudItem, link: RecognizedLink) async throws -> CloudItem {
        guard authorization() != nil else {
            throw fail("移动云盘下载需要登录转存：到「我的」打开移动云盘登录并保存登录状态")
        }
        guard let id = linkID(from: link.url) else { throw fail("移动云盘分享链接无效") }
        let account = account()
        // 1) 转存到根目录（文析用临时目录，插件简化为根目录转存后取链）
        let createPlain: [String: Any] = [
            "createOuterLinkBatchOprTaskReq": [
                "msisdn": account, "ownerAccount": "", "taskType": 1,
                "taskInfo": [
                    "contentInfoList": ["/\(item.id)"], "catalogInfoList": [String](),
                    "newCatalogID": "root", "linkID": id,
                    "newCatalogName": "文析助手转存", "needPassword": true,
                ] as [String: Any],
                "linkID": id, "needPassword": true,
            ] as [String: Any],
            "commonAccountInfo": ["account": account, "accountType": 1] as [String: Any],
        ]
        let create = try await call("IBatchOprTask/createOuterLinkBatchOprTask",
                                    plainObject: createPlain, signed: true)
        guard let createData = create["data"] as? [String: Any],
              !jsonString(createData, "taskID").isEmpty else {
            throw fail("移动云盘转存任务创建失败")
        }
        let taskID = jsonString(createData, "taskID")
        var newID = ""
        for _ in 0..<30 {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            let queryPlain: [String: Any] = [
                "queryBatchOprTaskDetailReq": [
                    "taskID": taskID, "msisdn": account,
                    "commonAccountInfo": ["account": account,
                                          "accountType": 1] as [String: Any],
                ] as [String: Any],
            ]
            let query = try await call("IBatchOprTask/queryBatchOprTaskDetail",
                                       plainObject: queryPlain, signed: true)
            guard let data = query["data"] as? [String: Any],
                  let task = data["batchOprTask"] as? [String: Any] else { continue }
            if jsonInt(task, "taskStatus") == 2 {
                if let contentList = task["contentList"] as? [String: Any],
                   let idRsp = contentList["idRspInfo"] as? [[String: Any]] {
                    newID = idRsp.first.map { jsonString($0, "rstId") } ?? ""
                }
                break
            }
        }
        guard !newID.isEmpty else { throw fail("移动云盘转存超时或失败，请稍后重试") }
        // 2) 个人文件取链（明文 JSON + 签名）
        let bodyObject: [String: Any] = ["fileId": newID]
        let bodyData = try JSONSerialization.data(withJSONObject: bodyObject)
        let body = String(data: bodyData, encoding: .utf8) ?? "{}"
        var headers: [String: String] = [
            "Authorization": authorization() ?? "",
            "mcloud-sign": Self.mcloudSign(body: body),
            "x-yun-channel-source": "10000034", "mcloud-version": "7.17.9",
            "mcloud-client": "10701", "mcloud-channel": "1000101",
            "mcloud-route": "001", "x-yun-api-version": "v1", "caller": "web",
        ]
        let cookie = storedCookieHeader(provider: .c139)
        if !cookie.isEmpty { headers["Cookie"] = cookie }
        let resp = try await http.request(
            "POST", URL(string: "https://personal-kd-njs.yun.139.com/hcy/file/getDownloadUrl")!,
            referer: URL(string: "https://yun.139.com/"), headers: headers,
            body: bodyData, contentType: "application/json;charset=UTF-8")
        guard let json = resp.json,
              let data = json["data"] as? [String: Any],
              let url = URL(string: jsonString(data, "downloadUrl")) else {
            throw fail("移动云盘未返回下载地址（登录可能已失效）")
        }
        var resolved = item
        resolved.downloadURL = url
        resolved.headers = ["Referer": "https://yun.139.com/"]
        return resolved
    }
}
