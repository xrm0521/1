import Foundation
import SwiftUI
import GnoixPluginKit

/// 文析插件入口：宿主 dlopen 后按 manifest.entryClass 找到本类并调用 register()。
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
public final class WenxiModule: GnoixModule {
    public static var descriptor = GnoixModuleDescriptor(
        id: "wenxi",
        title: "文析",
        iconSystemName: "link.circle.fill",
        order: 140,
        version: "0.2.0"
    )
    public static var capabilities: Set<GnoixCapability> = [.largeCache, .localNetwork]

    public init() {}

    public func makeRootView(context: GnoixModuleContext) -> AnyView {
        WenxiStorage.dataDirectory = context.storage.dataDirectory
        return AnyView(WenxiRootView())
    }

    public func makeSettingsView(context: GnoixModuleContext) -> AnyView? {
        WenxiStorage.dataDirectory = context.storage.dataDirectory
        return AnyView(WenxiRootView(initialPage: .mine))
    }
}

enum WenxiStorage {
    static var dataDirectory: URL?
    static var dataDirectoryOrTemp: URL { dataDirectory ?? FileManager.default.temporaryDirectory }
    static var downloadsDirectory: URL {
        let base = dataDirectoryOrTemp
        let dir = base.appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
