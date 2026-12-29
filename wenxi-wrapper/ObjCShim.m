#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

// v0.2.2 hardening:
// - wx_msg1 actually passes its argument (the source package dropped it;
//   previously patched by sed in CI, now fixed in source).
// - Every entry point is wrapped in @try/@catch. An NSException from
//   Flutter/plugin registration used to abort the whole host app
//   ("点开就闪退"); now it is reported via wenxi_last_error() and the
//   wrapper shows it on screen instead.
// - Bridge validity (pluginRegistry / applicationRegistrar / messenger)
//   is verified before calling the original AppDelegate; if the bridge
//   is unusable we fall back to GeneratedPluginRegistrant directly.
// - Plugin registration runs at most once per process.

static NSString *gWenxiLastError = nil;

static void wx_set_error(NSString *message) {
    gWenxiLastError = [message copy];
    NSLog(@"[WenxiGnoixPlugin] %@", message);
}

const char *wenxi_last_error(void) {
    return gWenxiLastError ? [gWenxiLastError UTF8String] : NULL;
}

static id wx_msg0(id obj, const char *selName) {
    SEL sel = sel_registerName(selName);
    return ((id (*)(id, SEL))objc_msgSend)(obj, sel);
}

static id wx_msg1(id obj, const char *selName, id arg) {
    SEL sel = sel_registerName(selName);
    return ((id (*)(id, SEL, id))objc_msgSend)(obj, sel, arg);
}

static id wx_alloc_init0(Class cls) {
    id allocated = wx_msg0((id)cls, "alloc");
    if (!allocated) return nil;
    return wx_msg0(allocated, "init");
}

// 从已转成 dylib 的原 App Runner 里创建原 AppDelegate 实例。
// AppDelegate 内部带有 GeneratedPluginRegistrant 和所有原生 MethodChannel。
void *wenxi_create_app_delegate(void) {
    @try {
        Class cls = NSClassFromString(@"_TtC6Runner11AppDelegate");
        if (!cls) cls = NSClassFromString(@"Runner.AppDelegate");
        if (!cls) {
            wx_set_error(@"未找到原 AppDelegate 类（_TtC6Runner11AppDelegate）");
            return NULL;
        }
        id obj = wx_alloc_init0(cls);
        if (!obj) {
            wx_set_error(@"原 AppDelegate 创建失败（alloc/init 返回 nil）");
            return NULL;
        }
        return (__bridge_retained void *)obj;
    } @catch (NSException *e) {
        wx_set_error([NSString stringWithFormat:@"创建原 AppDelegate 异常：%@ %@",
                      e.name, e.reason ?: @""]);
        return NULL;
    }
}

static BOOL gWenxiPluginsRegistered = NO;

// 兜底：直接用 GeneratedPluginRegistrant 注册全部 Flutter 插件。
// FlutterEngine 本身 conforms to FlutterPluginRegistry。
static BOOL wx_register_plugins_fallback(id engine) {
    Class registrant = NSClassFromString(@"GeneratedPluginRegistrant");
    SEL sel = sel_registerName("registerWithRegistry:");
    if (!registrant || ![registrant respondsToSelector:sel]) {
        wx_set_error(@"未找到 GeneratedPluginRegistrant，插件未注册");
        return NO;
    }
    ((void (*)(id, SEL, id))objc_msgSend)((id)registrant, sel, engine);
    return YES;
}

// 用 Flutter.framework 内部的 FlutterImplicitEngineBridgeImpl 包住我们的 engine，
// 再调用原 AppDelegate 的 didInitializeImplicitFlutterEngine: 注册插件与渠道。
// 返回 bridge（retained）；失败返回 NULL 并设置 wenxi_last_error，
// 但插件注册兜底成功时仍返回非 NULL 的哨兵对象表示可继续启动。
void *wenxi_setup_flutter_bridge(void *engine, void *delegate) {
    if (!engine) {
        wx_set_error(@"engine 为空，无法建立桥接");
        return NULL;
    }
    if (gWenxiPluginsRegistered) {
        NSLog(@"[WenxiGnoixPlugin] 插件已注册过，跳过重复注册");
        return (__bridge_retained void *)[[NSObject alloc] init];
    }
    @try {
        Class bridgeClass = NSClassFromString(@"FlutterImplicitEngineBridgeImpl");
        id bridge = nil;
        if (bridgeClass && delegate) {
            id allocated = wx_msg0((id)bridgeClass, "alloc");
            if (allocated) {
                bridge = wx_msg1(allocated, "initWithEngine:", (__bridge id)engine);
            }
        }
        BOOL bridgeUsable = NO;
        if (bridge) {
            id registry = wx_msg0(bridge, "pluginRegistry");
            id registrar = wx_msg0(bridge, "applicationRegistrar");
            id messenger = registrar ? wx_msg0(registrar, "messenger") : nil;
            bridgeUsable = (registry != nil && registrar != nil && messenger != nil);
            if (!bridgeUsable) {
                wx_set_error([NSString stringWithFormat:
                    @"Flutter 桥接不完整 registry=%@ registrar=%@ messenger=%@，改用兜底注册",
                    registry, registrar, messenger]);
            }
        }
        SEL setup = sel_registerName("didInitializeImplicitFlutterEngine:");
        if (bridgeUsable && delegate &&
            [(__bridge id)delegate respondsToSelector:setup]) {
            ((void (*)(id, SEL, id))objc_msgSend)((__bridge id)delegate, setup, bridge);
            gWenxiPluginsRegistered = YES;
            return (__bridge_retained void *)bridge;
        }
        // 兜底路径：至少把 Flutter 插件注册上，原生渠道可能不可用。
        if (wx_register_plugins_fallback((__bridge id)engine)) {
            gWenxiPluginsRegistered = YES;
            return (__bridge_retained void *)[[NSObject alloc] init];
        }
        return NULL;
    } @catch (NSException *e) {
        wx_set_error([NSString stringWithFormat:@"注册插件/渠道异常：%@ %@",
                      e.name, e.reason ?: @""]);
        // 注册中途异常后不要再走兜底重复注册，直接报告失败。
        return NULL;
    }
}

// 以下用 objc runtime 调用 Flutter.framework 的公开类，避免依赖 IPA 里被裁掉的 Flutter 头文件。
void *wenxi_create_dart_project(const char *bundlePath) {
    if (!bundlePath) return NULL;
    @try {
        Class cls = NSClassFromString(@"FlutterDartProject");
        if (!cls) {
            wx_set_error(@"未找到 FlutterDartProject 类（Flutter.framework 未加载？）");
            return NULL;
        }
        NSString *path = [NSString stringWithUTF8String:bundlePath];
        NSBundle *bundle = [NSBundle bundleWithPath:path];
        if (!bundle) {
            wx_set_error([NSString stringWithFormat:@"App.framework bundle 无效：%@", path]);
            return NULL;
        }
        id allocated = wx_msg0((id)cls, "alloc");
        if (!allocated) return NULL;
        id project = wx_msg1(allocated, "initWithPrecompiledDartBundle:", bundle);
        if (!project) {
            wx_set_error(@"FlutterDartProject 初始化返回 nil");
            return NULL;
        }
        return (__bridge_retained void *)project;
    } @catch (NSException *e) {
        wx_set_error([NSString stringWithFormat:@"创建 Dart 工程异常：%@ %@",
                      e.name, e.reason ?: @""]);
        return NULL;
    }
}

void *wenxi_create_flutter_engine(const char *name, void *project) {
    if (!name || !project) return NULL;
    @try {
        Class cls = NSClassFromString(@"FlutterEngine");
        if (!cls) {
            wx_set_error(@"未找到 FlutterEngine 类（Flutter.framework 未加载？）");
            return NULL;
        }
        id allocated = wx_msg0((id)cls, "alloc");
        if (!allocated) return NULL;
        SEL sel = sel_registerName("initWithName:project:");
        id engine = ((id (*)(id, SEL, id, id))objc_msgSend)(
            allocated, sel, [NSString stringWithUTF8String:name], (__bridge id)project
        );
        if (!engine) {
            wx_set_error(@"FlutterEngine 初始化返回 nil");
            return NULL;
        }
        return (__bridge_retained void *)engine;
    } @catch (NSException *e) {
        wx_set_error([NSString stringWithFormat:@"创建 Flutter 引擎异常：%@ %@",
                      e.name, e.reason ?: @""]);
        return NULL;
    }
}

int wenxi_run_engine(void *engine, const char *entrypoint) {
    if (!engine) return 0;
    @try {
        SEL sel = sel_registerName("runWithEntrypoint:");
        NSString *entry = entrypoint ? [NSString stringWithUTF8String:entrypoint] : nil;
        BOOL ok = ((BOOL (*)(id, SEL, id))objc_msgSend)((__bridge id)engine, sel, entry);
        if (!ok) {
            wx_set_error(@"Flutter 引擎 runWithEntrypoint 返回 NO");
        }
        return ok ? 1 : 0;
    } @catch (NSException *e) {
        wx_set_error([NSString stringWithFormat:@"启动 Flutter 引擎异常：%@ %@",
                      e.name, e.reason ?: @""]);
        return 0;
    }
}

void *wenxi_create_flutter_view_controller(void *engine) {
    if (!engine) return NULL;
    @try {
        Class cls = NSClassFromString(@"FlutterViewController");
        if (!cls) {
            wx_set_error(@"未找到 FlutterViewController 类");
            return NULL;
        }
        id allocated = wx_msg0((id)cls, "alloc");
        if (!allocated) return NULL;
        SEL sel = sel_registerName("initWithEngine:nibName:bundle:");
        id vc = ((id (*)(id, SEL, id, id, id))objc_msgSend)(
            allocated, sel, (__bridge id)engine, nil, nil
        );
        if (!vc) {
            wx_set_error(@"FlutterViewController 初始化返回 nil");
            return NULL;
        }
        return (__bridge_retained void *)vc;
    } @catch (NSException *e) {
        wx_set_error([NSString stringWithFormat:@"创建 Flutter 页面异常：%@ %@",
                      e.name, e.reason ?: @""]);
        return NULL;
    }
}
