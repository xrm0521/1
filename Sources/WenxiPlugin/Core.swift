import Foundation
import Combine

// 文析 Gnoix 插件核心：链接识别、HTTP、凭据存储、下载传输。
// 解析协议移植自开源项目 文析助手 AsterLink (z7786/wenxi, AGPL-3.0)，本插件同为 AGPL-3.0。

// MARK: - 模型

struct RecognizedLink {
    let provider: ProviderKind
    let url: URL
    let extractCode: String?
    var providerName: String { provider.displayName }
}

enum ProviderKind: String, CaseIterable, Identifiable {
    case lanzou, pan123, baidu, aliyun, quark, uc, xunlei, pan115, tianyi, c139
    case pikpak, weiyun, ctfile, feijipan, guangya, wopan, ilanzou, github, webdav, unknown
    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .lanzou: return "蓝奏云"
        case .pan123: return "123云盘"
        case .baidu: return "百度网盘"
        case .aliyun: return "阿里云盘"
        case .quark: return "夸克网盘"
        case .uc: return "UC网盘"
        case .xunlei: return "迅雷云盘"
        case .pan115: return "115网盘"
        case .tianyi: return "天翼云盘"
        case .c139: return "移动云盘"
        case .pikpak: return "PikPak"
        case .weiyun: return "腾讯微云"
        case .ctfile: return "城通网盘"
        case .feijipan: return "小飞机网盘"
        case .guangya: return "光鸭云盘"
        case .wopan: return "沃盘"
        case .ilanzou: return "蓝奏优享"
        case .github: return "GitHub"
        case .webdav: return "WebDAV"
        case .unknown: return "未知网盘"
        }
    }
    /// 网页登录地址（需要登录的网盘在「我的」里打开登录，cookie 存本地）
    var loginURL: URL? {
        switch self {
        case .baidu: return URL(string: "https://pan.baidu.com/")
        case .aliyun: return URL(string: "https://www.alipan.com/drive")
        case .quark: return URL(string: "https://pan.quark.cn/?fr=pc&platform=pc")
        case .uc: return URL(string: "https://drive.uc.cn/")
        case .xunlei: return URL(string: "https://pan.xunlei.com/")
        case .pan115: return URL(string: "https://115.com/")
        case .tianyi: return URL(string: "https://cloud.189.cn/")
        case .c139: return URL(string: "https://caiyun.139.com/")
        case .pikpak: return URL(string: "https://mypikpak.com/drive/all")
        case .weiyun: return URL(string: "https://www.weiyun.com/disk")
        case .ctfile: return URL(string: "https://my.ctfile.com/login")
        case .feijipan: return URL(string: "https://www.feijipan.com/console/files/0")
        case .guangya: return URL(string: "https://www.guangyapan.com/#/oauth/login")
        case .wopan: return URL(string: "https://panservice.mail.wo.cn/h5/wocloud_ai/login")
        case .pan123: return URL(string: "https://www.123pan.com/")
        case .lanzou: return URL(string: "https://www.lanzou.com/")
        case .ilanzou: return URL(string: "https://www.ilanzou.com/#/login")
        case .github, .webdav, .unknown: return nil
        }
    }
}

struct CloudItem: Identifiable, Hashable {
    var id: String
    var name: String
    var size: Int64 = 0
    var isDirectory: Bool = false
    var modified: String = ""
    /// 子目录/子文件的分享链接（蓝奏文件夹内文件、GitHub 目录等）
    var shareURL: URL? = nil
    /// 已解析出的直链
    var downloadURL: URL? = nil
    var headers: [String: String] = [:]
    var extra: [String: String] = [:]
}

struct ParseResult {
    var title: String
    var provider: ProviderKind
    var items: [CloudItem]
    var note: String? = nil
    /// 当前目录标识（123 的 ParentFileId 等），返回上级用
    var parentID: String = "0"
}

enum WenxiError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let s): return s }
    }
}

func fail(_ s: String) -> WenxiError { .message(s) }

// MARK: - 链接识别

enum LinkRecognizer {
    private static let hosts: [(String, ProviderKind)] = [
        ("pan.baidu.com", .baidu),
        ("aliyundrive.com", .aliyun), ("alipan.com", .aliyun), ("alywp.net", .aliyun),
        ("pan.quark.cn", .quark),
        ("drive.uc.cn", .uc), ("fast.uc.cn", .uc),
        ("123pan.com", .pan123), ("123pan.cn", .pan123), ("123684.com", .pan123),
        ("123865.com", .pan123), ("123912.com", .pan123),
        ("ilanzou.com", .ilanzou),
        ("lanzou", .lanzou), ("woozooo.com", .lanzou), ("lanrar.com", .lanzou),
        ("pan.xunlei.com", .xunlei),
        ("115.com", .pan115), ("anxia.com", .pan115),
        ("cloud.189.cn", .tianyi),
        ("caiyun.139.com", .c139), ("yun.139.com", .c139),
        ("mypikpak.com", .pikpak), ("mypikpak.net", .pikpak), ("pikpak.com", .pikpak),
        ("weiyun.com", .weiyun),
        ("ctfile.com", .ctfile), ("ctfile.cn", .ctfile), ("400gb.com", .ctfile),
        ("545c.com", .ctfile), ("pipipan.com", .ctfile),
        ("feijipan.com", .feijipan),
        ("guangyapan.com", .guangya),
        ("pan.wo.cn", .wopan), ("panservice.mail.wo.cn", .wopan),
        ("github.com", .github), ("raw.githubusercontent.com", .github),
    ]

    static func recognize(_ text: String) -> RecognizedLink? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let pattern = #"https?://[^\s，。；、）)】\]\"']+"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
              let range = Range(match.range, in: trimmed) else { return nil }
        var urlString = String(trimmed[range])
        // 去掉尾部粘连的标点
        while let last = urlString.last, ".,;!?".contains(last) { urlString.removeLast() }
        guard let url = URL(string: urlString), let host = url.host?.lowercased() else { return nil }
        let provider = hosts.first(where: { host.contains($0.0) })?.1 ?? .unknown
        var code = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { ["pwd", "pass", "passcode", "password", "code", "p"].contains($0.name) })?.value
        if code == nil {
            let codePattern = #"(?:提取码|密码|访问码|pwd)[:：\s]*([A-Za-z0-9]{4,8})"#
            if let r = try? NSRegularExpression(pattern: codePattern),
               let m = r.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
               m.numberOfRanges > 1,
               let cr = Range(m.range(at: 1), in: trimmed) {
                code = String(trimmed[cr])
            }
        }
        return RecognizedLink(provider: provider, url: url, extractCode: code)
    }
}

// MARK: - HTTP（手动重定向 + cookie 罐，蓝奏/123 等协议需要）

struct HTTPResponse {
    var status: Int
    var headers: [String: String]
    var data: Data
    var finalURL: URL
    var text: String { String(data: data, encoding: .utf8) ?? "" }
    func header(_ name: String) -> String { headers[name.lowercased()] ?? "" }
    var json: [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}

final class HTTPClient: NSObject, URLSessionTaskDelegate {
    static let desktopUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/127.0.0.0 Safari/537.36"
    private var session: URLSession!
    private(set) var cookies: [String: [String: String]] = [:] // host -> name -> value

    override init() {
        super.init()
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.timeoutIntervalForRequest = 15
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    func setCookie(host: String, name: String, value: String) {
        cookies[host, default: [:]][name] = value
    }
    func seedCookies(_ stored: [String: String], forHost host: String) {
        for (k, v) in stored { cookies[host, default: [:]][k] = v }
    }
    private func cookieHeader(for url: URL) -> String {
        guard let host = url.host else { return "" }
        var pairs: [String] = []
        for (h, jar) in cookies where host == h || host.hasSuffix("." + h) || h.hasSuffix("." + host) {
            for (k, v) in jar { pairs.append("\(k)=\(v)") }
        }
        return pairs.joined(separator: "; ")
    }
    private func absorb(url: URL, response: HTTPURLResponse) {
        guard let host = url.host,
              let fields = response.allHeaderFields as? [String: String] else { return }
        for cookie in HTTPCookie.cookies(withResponseHeaderFields: fields, for: url) {
            cookies[cookie.domain.hasPrefix(".") ? String(cookie.domain.dropFirst()) : host,
                    default: [:]][cookie.name] = cookie.value
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil) // 手动跟随，协议层自己处理跳转/验证
    }

    func request(_ method: String, _ url: URL, referer: URL? = nil,
                 headers extra: [String: String] = [:], body: Data? = nil,
                 contentType: String? = nil) async throws -> HTTPResponse {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(Self.desktopUA, forHTTPHeaderField: "User-Agent")
        if let referer { req.setValue(referer.absoluteString, forHTTPHeaderField: "Referer") }
        let cookie = cookieHeader(for: url)
        if !cookie.isEmpty { req.setValue(cookie, forHTTPHeaderField: "Cookie") }
        for (k, v) in extra { req.setValue(v, forHTTPHeaderField: k) }
        if let body {
            req.httpBody = body
            if let contentType { req.setValue(contentType, forHTTPHeaderField: "Content-Type") }
            if let referer, let scheme = referer.scheme, let host = referer.host {
                req.setValue("\(scheme)://\(host)", forHTTPHeaderField: "Origin")
            }
            req.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        }
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw fail("网络响应异常") }
        absorb(url: url, response: http)
        var headers: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            headers[String(describing: k).lowercased()] = String(describing: v)
        }
        return HTTPResponse(status: http.statusCode, headers: headers, data: data, finalURL: url)
    }

    func get(_ url: URL, referer: URL? = nil, headers: [String: String] = [:]) async throws -> HTTPResponse {
        try await request("GET", url, referer: referer, headers: headers)
    }

    func postForm(_ url: URL, referer: URL, fields: [String: String]) async throws -> HTTPResponse {
        let body = fields.map { "\(formEscape($0.key))=\(formEscape($0.value))" }
            .joined(separator: "&").data(using: .utf8)
        return try await request("POST", url, referer: referer, body: body,
                                 contentType: "application/x-www-form-urlencoded; charset=utf-8")
    }

    func postJSON(_ url: URL, referer: URL? = nil, object: [String: Any],
                  headers: [String: String] = [:]) async throws -> HTTPResponse {
        let body = try JSONSerialization.data(withJSONObject: object)
        return try await request("POST", url, referer: referer, headers: headers, body: body,
                                 contentType: "application/json;charset=UTF-8")
    }
}

func formEscape(_ s: String) -> String {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
}

// MARK: - 正则小工具

func regexFirst(_ pattern: String, in text: String, group: Int = 1) -> String? {
    guard let r = try? NSRegularExpression(pattern: pattern, options: [.dotAllLineSeparators]),
          let m = r.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
          m.numberOfRanges > group,
          let range = Range(m.range(at: group), in: text) else { return nil }
    return String(text[range])
}

func regexAll(_ pattern: String, in text: String) -> [[String]] {
    guard let r = try? NSRegularExpression(pattern: pattern, options: [.dotAllLineSeparators]) else { return [] }
    return r.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { m in
        (0..<m.numberOfRanges).map { i in
            guard let range = Range(m.range(at: i), in: text) else { return "" }
            return String(text[range])
        }
    }
}

func jsonString(_ dict: [String: Any], _ key: String) -> String {
    if let s = dict[key] as? String { return s }
    if let n = dict[key] as? NSNumber { return n.stringValue }
    return ""
}
func jsonInt(_ dict: [String: Any], _ key: String) -> Int64 {
    if let n = dict[key] as? NSNumber { return n.int64Value }
    if let s = dict[key] as? String { return Int64(s) ?? 0 }
    return 0
}

func formatSize(_ bytes: Int64) -> String {
    if bytes <= 0 { return "" }
    let units = ["B", "KB", "MB", "GB", "TB"]
    var value = Double(bytes); var i = 0
    while value >= 1024 && i < units.count - 1 { value /= 1024; i += 1 }
    return i == 0 ? "\(bytes) B" : String(format: "%.1f %@", value, units[i])
}

// MARK: - 凭据与历史（存插件数据目录）

enum WenxiStore {
    private static var fileURL: URL {
        WenxiStorage.dataDirectoryOrTemp.appendingPathComponent("wenxi-store.json")
    }
    private static func load() -> [String: Any] {
        guard let data = try? Data(contentsOf: fileURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return obj
    }
    private static func save(_ obj: [String: Any]) {
        if let data = try? JSONSerialization.data(withJSONObject: obj) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
    /// provider rawValue -> [cookieName: value]（按域名分开存时 key 为 "provider|host"）
    static func cookies(provider: ProviderKind) -> [String: [String: String]] {
        let all = load()["cookies"] as? [String: [String: [String: String]]] ?? [:]
        return all[provider.rawValue] ?? [:]
    }
    static func setCookies(provider: ProviderKind, byHost: [String: [String: String]]) {
        var root = load()
        var all = root["cookies"] as? [String: [String: [String: String]]] ?? [:]
        all[provider.rawValue] = byHost
        root["cookies"] = all
        save(root)
    }
    static func hasLogin(provider: ProviderKind) -> Bool {
        if cookies(provider: provider).values.contains(where: { !$0.isEmpty }) {
            return true
        }
        if let token = token(provider: provider), !token.isEmpty { return true }
        return false
    }
    static func token(provider: ProviderKind) -> String? {
        (load()["tokens"] as? [String: String])?[provider.rawValue]
    }
    static func setToken(provider: ProviderKind, token: String?) {
        var root = load()
        var tokens = root["tokens"] as? [String: String] ?? [:]
        tokens[provider.rawValue] = token
        root["tokens"] = tokens
        save(root)
    }
    static func history() -> [String] { load()["history"] as? [String] ?? [] }
    static func addHistory(_ text: String) {
        var root = load()
        var h = root["history"] as? [String] ?? []
        h.removeAll { $0 == text }
        h.insert(text, at: 0)
        root["history"] = Array(h.prefix(30))
        save(root)
    }
    static func clearHistory() {
        var root = load(); root["history"] = [String](); save(root)
    }
}

// MARK: - 下载传输（多线程分片 + 断点续传 + 实时速度）
//
// 思路照文析 Go 下载核心：先探测文件大小与 Range 支持，支持则切 8 个分片
// 并发下载（URLSession 多任务），各写同一文件的不同偏移；不支持 Range 时
// 单连接下载。分片完成情况落盘，暂停/杀进程后可断点续传。

struct TransferTask: Identifiable {
    let id = UUID()
    var name: String
    var progress: Double = 0
    var stateText: String = "等待中"
    var speedText: String = ""
    var fileURL: URL? = nil
    var paused: Bool = false
}

@MainActor
final class TransferStore: ObservableObject {
    @Published var tasks: [TransferTask] = []
    private var jobs: [UUID: ChunkedDownload] = [:]

    func download(url: URL, name: String, headers: [String: String] = [:]) {
        let task = TransferTask(name: name, stateText: "连接中")
        tasks.insert(task, at: 0)
        let job = ChunkedDownload(url: url, name: name, headers: headers) { [weak self] update in
            Task { @MainActor in self?.apply(task.id, update) }
        }
        jobs[task.id] = job
        job.start()
    }

    func pause(_ id: UUID) {
        jobs[id]?.pause()
        if let i = tasks.firstIndex(where: { $0.id == id }) {
            tasks[i].paused = true
            tasks[i].stateText = "已暂停"
            tasks[i].speedText = ""
        }
    }

    func resume(_ id: UUID) {
        jobs[id]?.resume()
        if let i = tasks.firstIndex(where: { $0.id == id }) {
            tasks[i].paused = false
            tasks[i].stateText = "下载中"
        }
    }

    func cancel(_ id: UUID) {
        jobs[id]?.cancel()
        jobs[id] = nil
        tasks.removeAll { $0.id == id }
    }

    private func apply(_ id: UUID, _ update: ChunkedDownload.Update) {
        guard let i = tasks.firstIndex(where: { $0.id == id }) else { return }
        switch update {
        case .progress(let fraction, let bytesPerSecond):
            if abs(tasks[i].progress - fraction) > 0.005 { tasks[i].progress = fraction }
            tasks[i].speedText = bytesPerSecond > 0
                ? formatSize(Int64(bytesPerSecond)) + "/s" : ""
            if !tasks[i].paused { tasks[i].stateText = "下载中" }
        case .finished(let fileURL):
            tasks[i].progress = 1
            tasks[i].stateText = "已完成"
            tasks[i].speedText = ""
            tasks[i].fileURL = fileURL
            jobs[id] = nil
        case .failed(let message):
            tasks[i].stateText = message
            tasks[i].speedText = ""
        }
    }
}

final class ChunkedDownload: NSObject, URLSessionDataDelegate {
    enum Update {
        case progress(Double, Double)
        case finished(URL)
        case failed(String)
    }

    private let url: URL
    private let name: String
    private let headers: [String: String]
    private let onUpdate: (Update) -> Void
    private let chunkCount = 8
    private let queue = DispatchQueue(label: "wenxi.download")
    private var session: URLSession!
    private var totalSize: Int64 = 0
    private var downloaded: Int64 = 0
    private var chunkDone: [Bool] = []
    private var chunkBytes: [Int64] = []
    private var running: [Int: URLSessionDataTask] = [:] // taskIdentifier -> chunk index
    private var fileHandle: FileHandle?
    private var paused = false
    private var cancelled = false
    private var lastReport = Date.distantPast
    private var lastReportBytes: Int64 = 0
    private var speed: Double = 0

    private var destURL: URL { WenxiStorage.downloadsDirectory.appendingPathComponent(name) }
    private var partURL: URL { destURL.appendingPathExtension("part") }
    private var stateURL: URL {
        WenxiStorage.downloadsDirectory.appendingPathComponent(".resume-\(name).json")
    }

    init(url: URL, name: String, headers: [String: String],
         onUpdate: @escaping (Update) -> Void) {
        self.url = url
        self.name = name
        self.headers = headers
        self.onUpdate = onUpdate
        super.init()
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.httpMaximumConnectionsPerHost = 16
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    func start() {
        Task { await self.probeAndStart() }
    }

    private func makeRequest(range: ClosedRange<Int64>? = nil) -> URLRequest {
        var req = URLRequest(url: url)
        req.setValue(HTTPClient.desktopUA, forHTTPHeaderField: "User-Agent")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let range {
            req.setValue("bytes=\(range.lowerBound)-\(range.upperBound)",
                         forHTTPHeaderField: "Range")
        }
        return req
    }

    private func probeAndStart() async {
        // 探测：Range bytes=0-0，看是否 206 + Content-Range 总大小
        do {
            let (_, response) = try await session.data(for: makeRequest(range: 0...0))
            guard let http = response as? HTTPURLResponse else {
                onUpdate(.failed("下载连接异常")); return
            }
            if http.statusCode >= 400 {
                onUpdate(.failed("下载失败（HTTP \(http.statusCode)），直链可能已过期，重新解析再下"))
                return
            }
            if http.statusCode == 206,
               let range = http.value(forHTTPHeaderField: "Content-Range"),
               let total = range.split(separator: "/").last.flatMap({ Int64($0) }),
               total > 1024 * 1024 {
                totalSize = total
                startChunked()
                return
            }
            // 不支持分片或文件小：单连接
            totalSize = http.expectedContentLength > 0 ? http.expectedContentLength : 0
            startSingle()
        } catch {
            onUpdate(.failed("下载失败：\(error.localizedDescription)"))
        }
    }

    private func chunkRange(_ index: Int) -> ClosedRange<Int64> {
        let size = totalSize / Int64(chunkCount)
        let start = Int64(index) * size
        let end = index == chunkCount - 1 ? totalSize - 1 : start + size - 1
        return start...end
    }

    private func startChunked() {
        queue.sync {
            // 断点续传状态
            var resumed = false
            if let data = try? Data(contentsOf: stateURL),
               let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               (state["url"] as? String) == url.absoluteString,
               (state["total"] as? NSNumber)?.int64Value == totalSize,
               let done = state["done"] as? [Bool], done.count == chunkCount,
               FileManager.default.fileExists(atPath: partURL.path) {
                chunkDone = done
                resumed = true
            } else {
                chunkDone = Array(repeating: false, count: chunkCount)
                FileManager.default.createFile(atPath: partURL.path, contents: nil)
                if let handle = try? FileHandle(forWritingTo: partURL) {
                    try? handle.truncate(atOffset: UInt64(totalSize))
                    try? handle.close()
                }
            }
            chunkBytes = (0..<chunkCount).map { i in
                chunkDone[i] ? (chunkRange(i).upperBound - chunkRange(i).lowerBound + 1) : 0
            }
            downloaded = chunkBytes.reduce(0, +)
            fileHandle = try? FileHandle(forWritingTo: partURL)
            _ = resumed
            saveStateLocked()
            for i in 0..<chunkCount where !chunkDone[i] {
                launchChunk(i)
            }
            if chunkDone.allSatisfy({ $0 }) { finishLocked() }
        }
    }

    private func launchChunk(_ index: Int) {
        let task = session.dataTask(with: makeRequest(range: chunkRange(index)))
        running[task.taskIdentifier] = index
        task.resume()
    }

    private func startSingle() {
        queue.sync {
            chunkDone = [false]
            chunkBytes = [0]
            downloaded = 0
            FileManager.default.createFile(atPath: partURL.path, contents: nil)
            fileHandle = try? FileHandle(forWritingTo: partURL)
            let task = session.dataTask(with: makeRequest())
            running[task.taskIdentifier] = 0
            task.resume()
        }
    }

    func pause() {
        queue.sync {
            paused = true
            for task in session.getAllTasksSync() { task.suspend() }
            saveStateLocked()
        }
    }

    func resume() {
        queue.sync {
            paused = false
            for task in session.getAllTasksSync() { task.resume() }
        }
    }

    func cancel() {
        queue.sync {
            cancelled = true
            session.invalidateAndCancel()
            try? fileHandle?.close()
            try? FileManager.default.removeItem(at: partURL)
            try? FileManager.default.removeItem(at: stateURL)
        }
    }

    private func saveStateLocked() {
        guard totalSize > 0, chunkDone.count == chunkCount else { return }
        let state: [String: Any] = ["url": url.absoluteString, "total": totalSize,
                                    "done": chunkDone]
        if let data = try? JSONSerialization.data(withJSONObject: state) {
            try? data.write(to: stateURL, options: .atomic)
        }
    }

    private func finishLocked() {
        try? fileHandle?.close()
        fileHandle = nil
        try? FileManager.default.removeItem(at: destURL)
        do {
            try FileManager.default.moveItem(at: partURL, to: destURL)
            try? FileManager.default.removeItem(at: stateURL)
            onUpdate(.finished(destURL))
        } catch {
            onUpdate(.failed("保存失败：\(error.localizedDescription)"))
        }
        session.finishTasksAndInvalidate()
    }

    private func reportLocked() {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastReport)
        guard elapsed > 0.5 else { return }
        let instant = Double(downloaded - lastReportBytes) / elapsed
        speed = speed == 0 ? instant : speed * 0.6 + instant * 0.4
        lastReport = now
        lastReportBytes = downloaded
        let fraction = totalSize > 0 ? Double(downloaded) / Double(totalSize) : 0
        onUpdate(.progress(min(fraction, 1), speed))
    }

    // MARK: URLSessionDataDelegate（回调在后台队列，串行化到 queue 写文件）

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        queue.sync {
            guard !cancelled, let index = running[dataTask.taskIdentifier],
                  let handle = fileHandle else { return }
            if chunkDone.count == chunkCount {
                let offset = chunkRange(index).lowerBound + chunkBytes[index]
                try? handle.seek(toOffset: UInt64(offset))
            }
            handle.write(data)
            chunkBytes[index] += Int64(data.count)
            downloaded += Int64(data.count)
            if totalSize == 0 { totalSize = max(downloaded, 1) }
            reportLocked()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        queue.sync {
            guard !cancelled, let index = running.removeValue(forKey: task.taskIdentifier) else { return }
            if let error {
                if (error as NSError).code == NSURLErrorCancelled { return }
                // 单个分片失败：重试一次，仍失败报错（已下分片保留可续传）
                if chunkDone.count == chunkCount, !chunkDone[index] {
                    chunkBytes[index] = 0
                    downloaded = chunkBytes.reduce(0, +)
                    launchChunk(index)
                    return
                }
                onUpdate(.failed("下载失败：\(error.localizedDescription)（已下载部分保留，重新下载可续传）"))
                return
            }
            let http = task.response as? HTTPURLResponse
            if let status = http?.statusCode, status >= 400 {
                onUpdate(.failed("下载失败（HTTP \(status)），直链可能已过期，重新解析再下"))
                return
            }
            if chunkDone.count == chunkCount {
                chunkDone[index] = true
                saveStateLocked()
                if chunkDone.allSatisfy({ $0 }) {
                    downloaded = totalSize
                    reportLocked()
                    finishLocked()
                }
            } else {
                finishLocked()
            }
        }
    }
}

private extension URLSession {
    func getAllTasksSync() -> [URLSessionTask] {
        var result: [URLSessionTask] = []
        let semaphore = DispatchSemaphore(value: 0)
        getAllTasks { tasks in
            result = tasks
            semaphore.signal()
        }
        semaphore.wait()
        return result
    }
}
