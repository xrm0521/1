#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>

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

// v0.2.4: Dart native assets (objective_c, used by path_provider /
// shared_preferences foundation) are dlopen'ed by the VM with the relative
// path "objective_c.framework/objective_c" from NativeAssetsManifest.json.
// Inside the nested plugin layout that relative lookup can miss, and the
// first getApplicationSupportDirectory() in AppServices.open then throws a
// generic error -> Dart "启动恢复" page. Preloading the framework by its
// full path puts the image in the process so the VM's dlopen finds the
// already-loaded library.
int wenxi_preload_library(const char *path) {
    if (!path) return 0;
    void *handle = dlopen(path, RTLD_NOW | RTLD_GLOBAL);
    if (!handle) {
        const char *err = dlerror();
        wx_set_error([NSString stringWithFormat:@"预加载 %s 失败：%s",
                      path, err ?: "unknown"]);
        return 0;
    }
    NSLog(@"[WenxiGnoixPlugin] preloaded %s", path);
    return 1;
}

// Which registration path was taken: "delegate" (original AppDelegate,
// native channels present), "fallback" (GeneratedPluginRegistrant only),
// or "already". Surfaced in the startup log for diagnosis.
static NSString *gWenxiRegistrationMode = @"none";

const char *wenxi_registration_mode(void) {
    return [gWenxiRegistrationMode UTF8String];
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
static id gWenxiFallbackChannel = nil;

// Fallback only: if the original AppDelegate path is unavailable, the Dart
// side still calls com.asterlink.app/native during startup
// (restoreAppleStorage -> "restoreStorage", uncaught). Without a handler
// that is a MissingPluginException and the app lands on the Dart startup
// recovery page. Register a minimal handler for the storage methods so
// startup can proceed; download-core methods remain unimplemented.
static void wx_register_fallback_native_channel(id engine) {
    @try {
        Class channelClass = NSClassFromString(@"FlutterMethodChannel");
        SEL factory = sel_registerName("methodChannelWithName:binaryMessenger:");
        SEL messengerSel = sel_registerName("binaryMessenger");
        if (!channelClass || ![channelClass respondsToSelector:factory] ||
            ![engine respondsToSelector:messengerSel]) {
            return;
        }
        id messenger = wx_msg0(engine, "binaryMessenger");
        if (!messenger) return;
        id channel = ((id (*)(id, SEL, id, id))objc_msgSend)(
            (id)channelClass, factory, @"com.asterlink.app/native", messenger);
        if (!channel) return;
        void (^handler)(id, void (^)(id)) = ^(id call, void (^result)(id)) {
            NSString *method = nil;
            NSDictionary *args = nil;
            @try {
                method = wx_msg0(call, "method");
                id rawArgs = wx_msg0(call, "arguments");
                if ([rawArgs isKindOfClass:[NSDictionary class]]) args = rawArgs;
            } @catch (NSException *e) {
            }
            if ([method isEqualToString:@"restoreStorage"]) {
                result(@{@"paths" : @{}, @"home" : NSHomeDirectory()});
            } else if ([method isEqualToString:@"resolveDirectory"]) {
                result(args[@"path"] ?: NSHomeDirectory());
            } else if ([method isEqualToString:@"freeSpace"]) {
                NSString *path = args[@"path"] ?: NSHomeDirectory();
                NSDictionary *attrs =
                    [[NSFileManager defaultManager] attributesOfFileSystemForPath:path error:nil];
                result(@{@"bytes" : attrs[NSFileSystemFreeSize] ?: @(-1)});
            } else if ([method isEqualToString:@"storageVolume"] ||
                       [method isEqualToString:@"createHardLink"]) {
                result(nil);
            } else {
                // FlutterMethodNotImplemented is an extern constant in
                // Flutter.framework, not a class.
                void *symbol = dlsym(RTLD_DEFAULT, "FlutterMethodNotImplemented");
                result(symbol ? (__bridge id)(*(void *const *)symbol) : nil);
            }
        };
        SEL setHandler = sel_registerName("setMethodCallHandler:");
        ((void (*)(id, SEL, id))objc_msgSend)(channel, setHandler, handler);
        gWenxiFallbackChannel = channel;
        NSLog(@"[WenxiGnoixPlugin] fallback native channel registered");
    } @catch (NSException *e) {
        wx_set_error([NSString stringWithFormat:@"兜底原生渠道注册异常：%@ %@",
                      e.name, e.reason ?: @""]);
    }
}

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
        gWenxiRegistrationMode = @"already";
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
            gWenxiRegistrationMode = @"delegate";
            return (__bridge_retained void *)bridge;
        }
        // 兜底路径：至少把 Flutter 插件注册上，并补一个最小原生渠道，
        // 否则 Dart 启动期 restoreStorage 调用会 MissingPluginException。
        if (wx_register_plugins_fallback((__bridge id)engine)) {
            wx_register_fallback_native_channel((__bridge id)engine);
            gWenxiPluginsRegistered = YES;
            gWenxiRegistrationMode = @"fallback";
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
