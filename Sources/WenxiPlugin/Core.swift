import Foundation

// MARK: - 链接识别（MVP 已实现：从分享文案里抽 URL + 提取码 + 判定网盘）

struct RecognizedLink {
    let providerName: String
    let url: URL
    let extractCode: String?
}

enum LinkRecognizer {
    private static let hosts: [(String, String)] = [
        ("pan.baidu.com", "百度网盘"),
        ("aliyundrive.com", "阿里云盘"),
        ("alipan.com", "阿里云盘"),
        ("pan.quark.cn", "夸克网盘"),
        ("123pan.com", "123云盘"),
        ("123684.com", "123云盘"),
        ("lanzou", "蓝奏云"),
        ("pan.xunlei.com", "迅雷云盘"),
        ("drive.uc.cn", "UC网盘"),
        ("115.com", "115网盘"),
        ("cloud.189.cn", "天翼云盘"),
        ("caiyun.139.com", "移动云盘"),
        ("mypikpak.com", "PikPak"),
        ("github.com", "GitHub"),
        ("weiyun.com", "腾讯微云"),
        ("ctfile.com", "城通网盘"),
        ("feijipan.com", "小飞机网盘"),
    ]

    static func recognize(_ text: String) -> RecognizedLink? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // 从整段分享文案里抽第一个 http(s) URL
        let pattern = #"https?://[^\s，。；、）)】\]\"']+"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
              let range = Range(match.range, in: trimmed),
              let url = URL(string: String(trimmed[range])),
              let host = url.host?.lowercased()
        else { return nil }

        let provider = hosts.first(where: { host.contains($0.0) })?.1 ?? "未知网盘"

        // 提取码：优先 URL 参数 pwd，次选文案里的「提取码/密码: xxxx」
        var code = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "pwd" })?.value
        if code == nil {
            let codePattern = #"(?:提取码|密码|pwd)[:：\s]*([A-Za-z0-9]{4,8})"#
            if let r = try? NSRegularExpression(pattern: codePattern),
               let m = r.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
               m.numberOfRanges > 1,
               let cr = Range(m.range(at: 1), in: trimmed) {
                code = String(trimmed[cr])
            }
        }
        return RecognizedLink(providerName: provider, url: url, extractCode: code)
    }
}

// MARK: - 传输（MVP：URLSession 直链下载骨架；网盘直链解析接入后喂给这里）

struct TransferTask: Identifiable {
    let id = UUID()
    var name: String
    var progress: Double = 0
    var stateText: String = "等待中"
}

@MainActor
final class TransferStore: NSObject, ObservableObject, URLSessionDownloadDelegate {
    @Published var tasks: [TransferTask] = []
    private var session: URLSession!
    private var taskIndex: [Int: UUID] = [:]

    override init() {
        super.init()
        session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
    }

    func download(url: URL, name: String? = nil) {
        let task = TransferTask(name: name ?? url.lastPathComponent, stateText: "下载中")
        tasks.insert(task, at: 0)
        let dl = session.downloadTask(with: url)
        taskIndex[dl.taskIdentifier] = task.id
        dl.resume()
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let p = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        let id = downloadTask.taskIdentifier
        Task { @MainActor in
            guard let uuid = self.taskIndex[id],
                  let i = self.tasks.firstIndex(where: { $0.id == uuid }) else { return }
            self.tasks[i].progress = p
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        let dest = WenxiStorage.downloadsDirectory
            .appendingPathComponent(downloadTask.originalRequest?.url?.lastPathComponent ?? "download.bin")
        try? FileManager.default.removeItem(at: dest)
        try? FileManager.default.moveItem(at: location, to: dest)
        let id = downloadTask.taskIdentifier
        Task { @MainActor in
            guard let uuid = self.taskIndex[id],
                  let i = self.tasks.firstIndex(where: { $0.id == uuid }) else { return }
            self.tasks[i].progress = 1
            self.tasks[i].stateText = "已完成"
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let id = task.taskIdentifier
        Task { @MainActor in
            guard let uuid = self.taskIndex[id],
                  let i = self.tasks.firstIndex(where: { $0.id == uuid }) else { return }
            self.tasks[i].stateText = "失败：\(error.localizedDescription)"
        }
    }
}
