import Foundation
import UIKit
import SwiftUI
import GnoixPluginKit

@_silgen_name("wenxi_create_app_delegate")
private func c_create_app_delegate() -> UnsafeMutableRawPointer?

@_silgen_name("wenxi_setup_flutter_bridge")
private func c_setup_flutter_bridge(
    _ engine: UnsafeMutableRawPointer?,
    _ delegate: UnsafeMutableRawPointer?
) -> UnsafeMutableRawPointer?

@_silgen_name("wenxi_create_dart_project")
private func c_create_dart_project(_ bundlePath: UnsafePointer<CChar>?) -> UnsafeMutableRawPointer?

@_silgen_name("wenxi_create_flutter_engine")
private func c_create_flutter_engine(
    _ name: UnsafePointer<CChar>?,
    _ project: UnsafeMutableRawPointer?
) -> UnsafeMutableRawPointer?

@_silgen_name("wenxi_run_engine")
private func c_run_engine(
    _ engine: UnsafeMutableRawPointer?,
    _ entrypoint: UnsafePointer<CChar>?
) -> Int32

@_silgen_name("wenxi_create_flutter_view_controller")
private func c_create_flutter_vc(_ engine: UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?

@_silgen_name("wenxi_last_error")
private func c_last_error() -> UnsafePointer<CChar>?

@_silgen_name("wenxi_preload_library")
private func c_preload_library(_ path: UnsafePointer<CChar>?) -> Int32

@_silgen_name("wenxi_registration_mode")
private func c_registration_mode() -> UnsafePointer<CChar>?

private func wenxiLastError() -> String {
    guard let ptr = c_last_error() else { return "" }
    return String(cString: ptr)
}

// 步骤日志：NSLog + Documents/wenxi-startup.log。
// 若仍闪退，日志最后一行就是崩溃发生的步骤。
private func wenxiStep(_ step: String) {
    NSLog("[WenxiGnoixPlugin] step: %@", step)
    let fm = FileManager.default
    guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
    let url = docs.appendingPathComponent("wenxi-startup.log")
    let line = "\(Date()) \(step)\n"
    if let data = line.data(using: .utf8) {
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.synchronize()
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }
}

@objc(WenxiPluginEntry)
@MainActor
public final class WenxiPluginEntry: NSObject, GnoixPluginEntryPoint {
    public static func register() {
        ModuleRegistry.shared.register(
            RegisteredModule(
                descriptor: WenxiModule.descriptor,
                capabilities: WenxiModule.capabilities,
                makeModule: { WenxiModule() }
            )
        )
    }
}

@MainActor
private final class WenxiModule: GnoixModule {
    static let descriptor = GnoixModuleDescriptor(
        id: "wenxi",
        title: "文析",
        iconSystemName: "doc.text.magnifyingglass",
        order: 95,
        version: "2.6.0"
    )

    static let capabilities: Set<GnoixCapability> = [.localNetwork, .largeCache]

    func makeRootView(context: GnoixModuleContext) -> AnyView {
        AnyView(WenxiRootView())
    }
}

private struct WenxiRootView: UIViewControllerRepresentable {
    // 单例宿主：Flutter 引擎/插件注册只能做一次。
    // 宿主反复重建根视图时复用同一 VC，避免重复创建引擎导致闪退。
    @MainActor private static let sharedHost = WenxiHostViewController()

    func makeUIViewController(context: Context) -> WenxiHostViewController {
        Self.sharedHost
    }

    func updateUIViewController(_ uiViewController: WenxiHostViewController, context: Context) {}
}

@MainActor
final class WenxiHostViewController: UIViewController {
    private var engineObject: AnyObject?
    private var projectObject: AnyObject?
    private var flutterVC: UIViewController?
    private var appDelegateObject: AnyObject?
    private var bridgeObject: AnyObject?
    private var statusLabel: UILabel?
    private var startAttempted = false
    private var lastInsets: UIEdgeInsets = UIEdgeInsets(top: -1, left: -1, bottom: -1, right: -1)

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor.systemBackground
        showError("文析加载中…")
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // 延迟到页面真正显示、布局完成后再启动引擎：
        // viewDidLoad 里同步 dlopen+跑 Dart 容易在切 Tab 时被看门狗杀掉，
        // 且此时 view 还不在 window 里、尺寸为零。
        guard !startAttempted else { return }
        startAttempted = true
        DispatchQueue.main.async { [weak self] in
            self?.startFlutter()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateFlutterSafeArea()
    }

    private struct FlutterResources {
        let runnerURL: URL
        let appFrameworkDir: URL
    }

    private static func pluginRoots() -> [URL] {
        let fm = FileManager.default
        var roots: [URL] = []
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            let pluginsDir = docs.appendingPathComponent("Plugins", isDirectory: true)
            let direct = pluginsDir.appendingPathComponent("wenxi", isDirectory: true)
            if fm.fileExists(atPath: direct.path) {
                roots.append(direct)
            }
            if let dirs = try? fm.contentsOfDirectory(at: pluginsDir, includingPropertiesForKeys: nil) {
                for dir in dirs where dir.standardizedFileURL != direct.standardizedFileURL {
                    roots.append(dir)
                }
            }
        }
        let mainFrameworks = Bundle.main.bundleURL.appendingPathComponent("Frameworks", isDirectory: true)
        let mainPluginFW = mainFrameworks.appendingPathComponent("WenxiPlugin.framework", isDirectory: true)
        if fm.fileExists(atPath: mainPluginFW.path) {
            roots.append(mainPluginFW)
        }
        if let items = try? fm.contentsOfDirectory(at: mainFrameworks, includingPropertiesForKeys: nil) {
            for item in items where item.pathExtension == "framework" {
                let plist = item.appendingPathComponent("Info.plist")
                if let data = try? Data(contentsOf: plist),
                   let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                   (dict["GnoixPluginID"] as? String)?.lowercased() == "wenxi" {
                    roots.append(item)
                }
            }
        }
        return roots
    }

    private static func dependencyDirectories(for root: URL) -> [URL] {
        var dirs = [
            root.appendingPathComponent("Frameworks", isDirectory: true),
            root.appendingPathComponent("WenxiPlugin.framework", isDirectory: true)
                .appendingPathComponent("Frameworks", isDirectory: true),
        ]
        if root.pathExtension == "framework" {
            dirs.append(root.deletingLastPathComponent())
        }
        return dirs
    }

    private static func resolveFlutterResources() -> FlutterResources? {
        let fm = FileManager.default
        let mainFrameworks = Bundle.main.bundleURL.appendingPathComponent("Frameworks", isDirectory: true)
        for root in pluginRoots() {
            for dir in dependencyDirectories(for: root) {
                let runner = dir.appendingPathComponent("Runner.dylib")
                let appFW = dir.appendingPathComponent("App.framework", isDirectory: true)
                let appExec = appFW.appendingPathComponent("App")
                if fm.fileExists(atPath: runner.path),
                   fm.fileExists(atPath: appExec.path),
                   Bundle(path: appFW.path) != nil {
                    return FlutterResources(runnerURL: runner, appFrameworkDir: appFW)
                }
            }
        }
        // 内嵌模式兜底：依赖被 Gnoix 展平到 Gnoix.app/Frameworks
        let runner = mainFrameworks.appendingPathComponent("Runner.dylib")
        let appFW = mainFrameworks.appendingPathComponent("App.framework", isDirectory: true)
        if fm.fileExists(atPath: runner.path),
           fm.fileExists(atPath: appFW.appendingPathComponent("App").path),
           Bundle(path: appFW.path) != nil {
            return FlutterResources(runnerURL: runner, appFrameworkDir: appFW)
        }
        return nil
    }

    private func showError(_ text: String) {
        NSLog("[WenxiGnoixPlugin] %@", text)
        if statusLabel == nil {
            let label = UILabel()
            label.numberOfLines = 0
            label.textAlignment = .center
            label.textColor = .secondaryLabel
            label.font = .preferredFont(forTextStyle: .footnote)
            label.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
                label.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
                label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            ])
            statusLabel = label
        }
        statusLabel?.isHidden = false
        statusLabel?.text = text
        if let statusLabel { view.bringSubviewToFront(statusLabel) }
    }

    private func startFlutter() {
        wenxiStep("start")
        guard let resources = Self.resolveFlutterResources() else {
            showError("找不到插件资源（WenxiPlugin.framework/Frameworks 或 App.framework）。")
            return
        }

        let appFrameworkDir = resources.appFrameworkDir
        let frameworksDir = resources.runnerURL.deletingLastPathComponent()
        let fm = FileManager.default
        // 引擎启动前先核对关键资源，缺了直接报错而不是让 Dart VM abort。
        let required: [(String, URL)] = [
            ("flutter_assets", appFrameworkDir.appendingPathComponent("flutter_assets", isDirectory: true)),
            ("icudtl.dat", frameworksDir.appendingPathComponent("Flutter.framework/icudtl.dat")),
            ("Flutter", frameworksDir.appendingPathComponent("Flutter.framework/Flutter")),
        ]
        for (name, url) in required where !fm.fileExists(atPath: url.path) {
            showError("插件资源不完整：缺少 \(name)（\(url.path)）。请删除插件重新导入。")
            return
        }

        let runnerPath = resources.runnerURL.path
        wenxiStep("dlopen Runner.dylib")
        guard dlopen(runnerPath, RTLD_NOW | RTLD_GLOBAL) != nil else {
            let err = String(cString: dlerror())
            showError("原 App 运行库加载失败：\(err)")
            return
        }
        wenxiStep("dlopen ok")

        // Dart native asset objective_c（path_provider 等 foundation 插件
        // 依赖）由 VM 用相对路径 dlopen，嵌套插件目录里可能找不到，
        // 启动期 getApplicationSupportDirectory 抛通用异常进恢复页。
        // 先按全路径预加载进进程。
        let objectiveC = frameworksDir
            .appendingPathComponent("objective_c.framework/objective_c")
        if fm.fileExists(atPath: objectiveC.path) {
            let ok = objectiveC.path.withCString { c_preload_library($0) }
            wenxiStep(ok != 0 ? "preload objective_c ok"
                              : "preload objective_c failed: \(wenxiLastError())")
        } else {
            wenxiStep("objective_c missing at \(objectiveC.path)")
        }

        let projectPointer = appFrameworkDir.path.withCString { c_create_dart_project($0) }
        guard let projectPointer else {
            showError("无法创建 Flutter Dart 工程。\(wenxiLastError())")
            return
        }
        projectObject = Unmanaged<AnyObject>.fromOpaque(projectPointer).takeRetainedValue()
        wenxiStep("dart project ok")

        let enginePointer = "wenxi-gnoix".withCString { c_create_flutter_engine($0, projectPointer) }
        guard let enginePointer else {
            showError("无法创建 Flutter 引擎。\(wenxiLastError())")
            return
        }
        engineObject = Unmanaged<AnyObject>.fromOpaque(enginePointer).takeRetainedValue()
        wenxiStep("engine ok")

        var delegatePointer: UnsafeMutableRawPointer?
        if let ptr = c_create_app_delegate() {
            delegatePointer = ptr
            appDelegateObject = Unmanaged<AnyObject>.fromOpaque(ptr).takeRetainedValue()
            wenxiStep("app delegate ok")
        } else {
            wenxiStep("app delegate missing: \(wenxiLastError())")
        }

        // 必须先 run 引擎，再注册插件/设 message handler：
        // Flutter 对未 run 的引擎 setMessageHandler 直接抛
        // NSInternalInconsistencyException（v0.2.2 真机报错）。
        // implicit engine 流程里框架也是先 run 再回调
        // didInitializeImplicitFlutterEngine:，这里手动复刻该顺序。
        wenxiStep("run engine")
        let runResult = "main".withCString { c_run_engine(enginePointer, $0) }
        guard runResult != 0 else {
            showError("Flutter 引擎启动失败。\(wenxiLastError())")
            return
        }
        wenxiStep("engine running")

        wenxiStep("register plugins/channels")
        if let bridgePointer = c_setup_flutter_bridge(enginePointer, delegatePointer) {
            bridgeObject = Unmanaged<AnyObject>.fromOpaque(bridgePointer).takeRetainedValue()
            let mode = c_registration_mode().map { String(cString: $0) } ?? "?"
            wenxiStep("register ok mode=\(mode)")
        } else {
            showError("注册 Flutter 插件失败：\(wenxiLastError())")
            return
        }

        wenxiStep("create flutter vc")
        guard let vcPointer = c_create_flutter_vc(enginePointer) else {
            showError("无法创建 Flutter 页面。\(wenxiLastError())")
            return
        }
        let vc = Unmanaged<UIViewController>.fromOpaque(vcPointer).takeRetainedValue()
        addChild(vc)
        vc.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(vc.view)
        NSLayoutConstraint.activate([
            vc.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            vc.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            vc.view.topAnchor.constraint(equalTo: view.topAnchor),
            vc.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        vc.didMove(toParent: self)
        flutterVC = vc
        statusLabel?.isHidden = true
        view.setNeedsLayout()
        view.layoutIfNeeded()
        wenxiStep("vc attached")
    }

    private static func findTabBar(in root: UIView?) -> UITabBar? {
        guard let root else { return nil }
        if let tabBar = root as? UITabBar, !tabBar.isHidden, tabBar.alpha > 0.01 {
            return tabBar
        }
        for sub in root.subviews {
            if let found = findTabBar(in: sub) {
                return found
            }
        }
        return nil
    }

    private func updateFlutterSafeArea() {
        guard let flutterVC, let window = view.window else { return }

        let viewFrameInWindow = view.convert(view.bounds, to: nil)
        let windowSafe = window.safeAreaInsets

        // 顶部：保证 Flutter 内容不被状态栏/刘海遮挡，同时不重复计算 SwiftUI 已让出的区域。
        let topOverlap = max(0, windowSafe.top - viewFrameInWindow.minY)
        let topExtra = max(0, topOverlap - view.safeAreaInsets.top)

        // 左右：横屏刘海安全区同样补齐。
        let leftOverlap = max(0, windowSafe.left - viewFrameInWindow.minX)
        let leftExtra = max(0, leftOverlap - view.safeAreaInsets.left)
        let rightEdge = window.bounds.width - windowSafe.right
        let rightOverlap = max(0, viewFrameInWindow.maxX - rightEdge)
        let rightExtra = max(0, rightOverlap - view.safeAreaInsets.right)

        // 底部：以 Gnoix 实际 UITabBar 顶边为基准，让文析助手自己的底部导航
        // 始终悬浮在 Gnoix 底栏上方 12pt，绝不重叠。
        var desiredBottom = max(96, view.safeAreaInsets.bottom + 8)
        if let rootView = window.rootViewController?.view,
           let tabBar = Self.findTabBar(in: rootView) {
            let tabFrame = tabBar.convert(tabBar.bounds, to: view)
            let overlap = max(0, view.bounds.maxY - tabFrame.minY)
            desiredBottom = overlap + 12
        }
        let bottomExtra = max(0, desiredBottom - view.safeAreaInsets.bottom)

        let insets = UIEdgeInsets(
            top: topExtra,
            left: leftExtra,
            bottom: bottomExtra,
            right: rightExtra
        )
        if abs(insets.top - lastInsets.top) < 0.5,
           abs(insets.bottom - lastInsets.bottom) < 0.5,
           abs(insets.left - lastInsets.left) < 0.5,
           abs(insets.right - lastInsets.right) < 0.5 {
            return
        }
        lastInsets = insets
        flutterVC.additionalSafeAreaInsets = insets
    }
}