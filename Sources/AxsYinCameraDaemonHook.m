#import "AxsYinCameraDaemonHook.h"
#import "AxsYinCameraTrace.h"
#import "AxsYinCameraPreferences.h"
#import <objc/runtime.h>
#import <dlfcn.h>

// =============================================================================
//  守护进程服务端保活 hook（详见 .h 顶部架构说明）。
//  纯 runtime：method_setImplementation 替换 ObjC 方法，不引用 MSHookMessageEx、
//  不链接 CydiaSubstrate，可在 NathanLR + ElleKit 注入的 mediaserverd 内运行。
//
//  目标（对标同机已验证的 SneakySupport.dylib / K2gecamen）：
//   1) -[FigCaptureClientSessionMonitor _updateClientStateCondition:newValue:]
//      （及 SessionMonitorClient / ApplicationStateMonitorClient 等同族类）：
//      总开关开且客户端为 SpringBoard（或无法识别）时吞掉后台状态上报，
//      让 mediaserverd 不据此撤销相机（reason=1）。
//   2) hasBackgroundCameraAccess：总开关开时强 YES。
//   3) deviceLocked / setDeviceLocked:（仅 FigCapture 家族类）：总开关开时
//      让服务端认为设备未锁定，覆盖锁屏场景（SneakyCam 同机实证目标）。
//  所有决策异常一律 fail-open 调原 IMP，绝不能拖垮 mediaserverd。
// =============================================================================

// 已替换方法的原 IMP 表。key = "类名|selector|i/c"，value = 原 IMP 指针。
// bridge 内沿继承链向上查找，兼容子类实例。
static NSMutableDictionary<NSString *, NSValue *> *axs_yincamera_origMap(void) {
    static NSMutableDictionary *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ map = [NSMutableDictionary dictionary]; });
    return map;
}

// 已 hook 的 Method 指针集合，避免对同一 Method 重复替换。
static NSMutableSet<NSValue *> *axs_yincamera_hookedMethods(void) {
    static NSMutableSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ set = [NSMutableSet set]; });
    return set;
}

// 命中计数（诊断用；long 对齐自增在 arm64 上原子，轻微竞争只影响统计精度）。
static long g_axs_swallowCount = 0;   // 吞掉后台状态上报
static long g_axs_passCount = 0;      // 识别为其它客户端，放行
static long g_axs_disabledCount = 0;  // 总开关关闭，放行
static long g_axs_bgYesCount = 0;     // hasBackgroundCameraAccess 强 YES
static long g_axs_lockedNoCount = 0;  // deviceLocked 强 NO
static long g_axs_setLockedCount = 0;// 吞掉 setDeviceLocked:
static long g_axs_identitySpoofCount = 0; // isEqualToString: 身份伪装命中
static BOOL g_axs_firstStateLogged = NO;

#pragma mark - 框架加载（Celestial 私有类惰性注册）

static void axs_yincamera_loadFramework(NSString *path) {
    NSBundle *bundle = [NSBundle bundleWithPath:path];
    if (!bundle) {
        axs_yincamera_log(@"[MS-hook] 框架路径不存在: %@", path);
        return;
    }
    NSError *error = nil;
    if ([bundle loadAndReturnError:&error]) {
        axs_yincamera_log(@"[MS-hook] 已加载框架 %@", bundle.bundlePath.lastPathComponent);
    } else if (error) {
        // 已加载通常返回成功；这里只记录真实错误。
        axs_yincamera_log(@"[MS-hook] 框架 %@ 加载返回: %@",
                          bundle.bundlePath.lastPathComponent, error.localizedDescription);
    }
}

static void axs_yincamera_forceLoadFrameworks(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        axs_yincamera_loadFramework(@"/System/Library/PrivateFrameworks/Celestial.framework");
        // K2gecamen 链接 CameraKit；部分 iOS 版本的相机状态监控类位于其中，尝试加载（失败无害）。
        axs_yincamera_loadFramework(@"/System/Library/PrivateFrameworks/CameraKit.framework");
    });
}

#pragma mark - 客户端识别（尽量精准，避免影响其它 App 的相机策略）

static NSString *axs_yincamera_detectClientID(id self) {
    if (!self) return nil;
    // 前 4 个 key 严格对齐 SneakySupport 0x4434 反汇编出的客户端身份字段：
    // applicationID / clientApplicationID / bundleID / bundleIdentifier。
    NSArray<NSString *> *keys = @[
        @"applicationID", @"clientApplicationID", @"bundleID", @"bundleIdentifier",
        @"clientID", @"clientIdentifier", @"clientBundleID",
        @"clientProcessName", @"processName", @"clientName", @"applicationIdentifier"
    ];
    for (NSString *key in keys) {
        @try {
            id value = [self valueForKey:key];
            if ([value isKindOfClass:[NSString class]] && [(NSString *)value length] > 0) {
                return (NSString *)value;
            }
        } @catch (__unused NSException *e) {}
    }
    // 兜底：遍历 ivar，找名字里带 applicationid/clientid/bundleid 的字符串。
    @try {
        unsigned int count = 0;
        Ivar *ivars = class_copyIvarList(object_getClass(self), &count);
        for (unsigned int i = 0; i < count; i++) {
            const char *ivarName = ivar_getName(ivars[i]);
            NSString *name = [NSString stringWithUTF8String:ivarName ?: ""];
            NSString *lower = name.lowercaseString;
            if ([lower containsString:@"applicationid"] ||
                [lower containsString:@"clientid"] ||
                [lower containsString:@"bundleid"]) {
                id value = object_getIvar(self, ivars[i]);
                if ([value isKindOfClass:[NSString class]] && [(NSString *)value length] > 0) {
                    free(ivars);
                    return (NSString *)value;
                }
            }
        }
        free(ivars);
    } @catch (__unused NSException *e) {}
    return nil;
}

static void axs_yincamera_dumpIvars(id self) {
    @try {
        Class cls = object_getClass(self);
        unsigned int count = 0;
        Ivar *ivars = class_copyIvarList(cls, &count);
        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        for (unsigned int i = 0; i < count; i++) {
            Ivar ivar = ivars[i];
            const char *name = ivar_getName(ivar);
            id value = object_getIvar(self, ivar);
            NSString *desc = [value description];
            if (desc.length > 100) {
                desc = [[desc substringToIndex:100] stringByAppendingString:@"…"];
            }
            [parts addObject:[NSString stringWithFormat:@"%s=%@", name ?: "?", desc ?: @"nil"]];
        }
        free(ivars);
        axs_yincamera_log(@"[MS-hook] 首次命中实例 %@ ivars: %@",
                          NSStringFromClass(cls),
                          parts.count ? [parts componentsJoinedByString:@"; "] : @"（无）");
    } @catch (NSException *e) {
        axs_yincamera_log(@"[MS-hook] dumpIvars 异常: %@", e.reason);
    }
}

#pragma mark - 决策：是否吞掉这次“客户端进入后台”的状态上报

static BOOL axs_yincamera_shouldSwallowStateUpdate(id self, SEL _cmd, id condition, id newValue) {
    NSDictionary *prefs = axs_yincamera_readPreferences();
    BOOL enabled = [prefs[@"enabled"] boolValue];
    if (!enabled) {
        g_axs_disabledCount++;
        return NO;  // 总开关关闭：完全放行，恢复系统原生策略
    }

    NSString *clientID = axs_yincamera_detectClientID(self);
    NSString *lower = clientID.lowercaseString;
    // 对齐 SneakySupport 0x4434：精确匹配 com.apple.springboard / SpringBoard，
    // 同时保留 containsString 兜底（部分版本带前缀/后缀）。
    BOOL isSpringBoard = clientID.length > 0 &&
        ([lower isEqualToString:@"com.apple.springboard"] ||
         [lower isEqualToString:@"springboard"] ||
         [lower containsString:@"springboard"]);
    // 明确识别为其它 App 客户端（含 bundle id 形态但不含 springboard）→ 放行，不影响别的 App。
    BOOL isOtherClient = clientID.length > 0 && !isSpringBoard;

    // 判定：
    //  - 明确是 SpringBoard 客户端 → 吞掉（我们的采集端，阻止后台/锁屏撤销）；
    //  - 明确是其它 App 客户端 → 放行（尊重系统策略，避免误伤）；
    //  - 无法识别 → 吞掉。原因：filter 已把本 dylib 限定注入 SpringBoard 与相机守护进程，
    //    守护进程内的状态回调绝大多数对应 SB 采集会话；若因字段名差异识别不到而放行，
    //    会重现 v5.2 的 reason=1 失败。未知客户端吞掉是“宁可多保活”的保守选择。
    BOOL swallow = !isOtherClient;

    if (!g_axs_firstStateLogged) {
        g_axs_firstStateLogged = YES;
        axs_yincamera_log(@"[MS-hook] 首次状态更新 class=%@ sel=%@ condition=%@ newValue=%@ clientID=%@ → %@",
                          NSStringFromClass(object_getClass(self)),
                          NSStringFromSelector(_cmd),
                          condition ?: @"nil", newValue ?: @"nil",
                          clientID ?: @"（未识别）",
                          swallow ? @"吞掉（阻止撤销）" : @"放行（非 SpringBoard）");
        axs_yincamera_dumpIvars(self);
    }

    if (swallow) g_axs_swallowCount++;
    else g_axs_passCount++;
    return swallow;
}

#pragma mark - bridge（替换后的 IMP）

// 沿继承链查找原 IMP；与安装时写入的 key 规则一致。加锁与安装侧互斥，避免并发读写。
static IMP axs_yincamera_lookupOrig(id self, SEL _cmd) {
    BOOL isClassMethod = class_isMetaClass(object_getClass(self));
    Class cls = isClassMethod ? (Class)self : object_getClass(self);
    NSString *selName = NSStringFromSelector(_cmd);
    @synchronized (axs_yincamera_origMap()) {
        while (cls) {
            NSString *key = [NSString stringWithFormat:@"%@|%@|%c",
                             NSStringFromClass(cls), selName, isClassMethod ? 'c' : 'i'];
            NSValue *value = axs_yincamera_origMap()[key];
            if (value) return (IMP)[value pointerValue];
            cls = class_getSuperclass(cls);
        }
    }
    return NULL;
}

// -[FigCaptureClientSessionMonitor _updateClientStateCondition:newValue:]
static void axs_yincamera_updateStateBridge(id self, SEL _cmd, id condition, id newValue) {
    @try {
        if (axs_yincamera_shouldSwallowStateUpdate(self, _cmd, condition, newValue)) {
            return;  // 吞掉：不调用原实现，mediaserverd 不会据此撤销相机
        }
    } @catch (__unused NSException *e) {
        // 决策异常时 fail-open，继续走原实现，绝不能拖垮 mediaserverd。
    }
    IMP orig = axs_yincamera_lookupOrig(self, _cmd);
    if (orig) {
        ((void (*)(id, SEL, id, id))orig)(self, _cmd, condition, newValue);
    }
}

#pragma mark - 客户端身份伪装（对标 SneakySupport 0x41f4/0x423c）

// SneakyCam 真机验证的关键一环：hook 两个 Client 类的 isEqualToString:，
// 当比较目标是 com.apple.springboard / SpringBoard 时直接返回 YES，
// 让 mediaserverd 把我们运行在 SpringBoard 进程里的采集客户端识别为“合法的
// SpringBoard 相机客户端”，从而在切后台/锁屏时不撤销相机。
// 命中条件：总开关开 + 本对象确实是 SpringBoard 客户端（复用同一套身份判定）。
static BOOL axs_yincamera_isEqualToStringBridge(id self, SEL _cmd, NSString *other) {
    @try {
        NSDictionary *prefs = axs_yincamera_readPreferences();
        if ([prefs[@"enabled"] boolValue] && [other isKindOfClass:[NSString class]]) {
            NSString *target = [(NSString *)other lowercaseString];
            if ([target isEqualToString:@"com.apple.springboard"] ||
                [target isEqualToString:@"springboard"]) {
                // 仅当本客户端能被识别为 SpringBoard 时才伪装；识别不到也放行伪装，
                // 因为采集端确实在 SpringBoard 进程（filter 已保证只注入该进程/守护进程）。
                NSString *clientID = axs_yincamera_detectClientID(self);
                if (clientID.length == 0 ||
                    [[clientID lowercaseString] containsString:@"springboard"]) {
                    g_axs_identitySpoofCount++;
                    return YES;
                }
            }
        }
    } @catch (__unused NSException *e) {}
    IMP orig = axs_yincamera_lookupOrig(self, _cmd);
    if (orig) {
        return ((BOOL (*)(id, SEL, NSString *))orig)(self, _cmd, other);
    }
    return NO;
}

// -[... hasBackgroundCameraAccess] → 总开关开启时强 YES
static BOOL axs_yincamera_bgAccessBridge(id self, SEL _cmd) {
    @try {
        NSDictionary *prefs = axs_yincamera_readPreferences();
        if ([prefs[@"enabled"] boolValue]) {
            g_axs_bgYesCount++;
            return YES;
        }
    } @catch (__unused NSException *e) {}
    IMP orig = axs_yincamera_lookupOrig(self, _cmd);
    if (orig) {
        return ((BOOL (*)(id, SEL))orig)(self, _cmd);
    }
    return NO;
}

// -[... deviceLocked] → 总开关开启时强 NO（服务端认为设备未锁定，锁屏也不撤相机）
static BOOL axs_yincamera_deviceLockedBridge(id self, SEL _cmd) {
    @try {
        NSDictionary *prefs = axs_yincamera_readPreferences();
        if ([prefs[@"enabled"] boolValue]) {
            g_axs_lockedNoCount++;
            return NO;
        }
    } @catch (__unused NSException *e) {}
    IMP orig = axs_yincamera_lookupOrig(self, _cmd);
    if (orig) {
        return ((BOOL (*)(id, SEL))orig)(self, _cmd);
    }
    return NO;
}

// -[... setDeviceLocked:] → 总开关开启时吞掉，阻止服务端把锁定状态置为 YES
static void axs_yincamera_setDeviceLockedBridge(id self, SEL _cmd, BOOL locked) {
    @try {
        NSDictionary *prefs = axs_yincamera_readPreferences();
        if ([prefs[@"enabled"] boolValue]) {
            g_axs_setLockedCount++;
            return;  // 吞掉锁定写入
        }
    } @catch (__unused NSException *e) {}
    IMP orig = axs_yincamera_lookupOrig(self, _cmd);
    if (orig) {
        ((void (*)(id, SEL, BOOL))orig)(self, _cmd, locked);
    }
}

#pragma mark - 方法匹配与安装

static BOOL axs_yincamera_isUpdateStateSelector(SEL sel) {
    NSString *name = NSStringFromSelector(sel);
    if ([name isEqualToString:@"_updateClientStateCondition:newValue:"]) return YES;
    // 兜底：同族变体（参数标签可能随版本变化），要求确实带 newValue 两参。
    if ([name hasPrefix:@"_updateClientStateCondition"] &&
        [name containsString:@"newValue"]) {
        return YES;
    }
    return NO;
}

static BOOL axs_yincamera_isBgAccessSelector(SEL sel) {
    return [NSStringFromSelector(sel) isEqualToString:@"hasBackgroundCameraAccess"];
}

static BOOL axs_yincamera_isDeviceLockedGetter(SEL sel) {
    return [NSStringFromSelector(sel) isEqualToString:@"deviceLocked"];
}

static BOOL axs_yincamera_isSetDeviceLocked(SEL sel) {
    return [NSStringFromSelector(sel) isEqualToString:@"setDeviceLocked:"];
}

static void axs_yincamera_installOne(Method method, Class cls, SEL sel, BOOL isClassMethod, IMP bridge) {
    if (!method) return;
    NSValue *methodKey = [NSValue valueWithPointer:method];
    IMP orig = method_getImplementation(method);
    NSString *key = [NSString stringWithFormat:@"%@|%@|%c",
                     NSStringFromClass(cls), NSStringFromSelector(sel),
                     isClassMethod ? 'c' : 'i'];
    @synchronized (axs_yincamera_origMap()) {
        if ([axs_yincamera_hookedMethods() containsObject:methodKey]) return;
        axs_yincamera_origMap()[key] = [NSValue valueWithPointer:orig];
        [axs_yincamera_hookedMethods() addObject:methodKey];
    }
    method_setImplementation(method, bridge);

    axs_yincamera_log(@"[MS-hook] ✔ %@ %@ %@ 已挂接（orig=%p）",
                      isClassMethod ? @"+" : @"-",
                      NSStringFromClass(cls), NSStringFromSelector(sel), orig);
}

// 扫描单个类的实例方法 + 类方法，命中目标 selector 即挂接。
static void axs_yincamera_hookClass(Class cls, NSMutableArray<NSString *> *relatedMethods) {
    unsigned int instCount = 0;
    Method *instMethods = class_copyMethodList(cls, &instCount);
    for (unsigned int i = 0; i < instCount; i++) {
        Method m = instMethods[i];
        SEL sel = method_getName(m);
        NSString *selName = NSStringFromSelector(sel);
        if ([selName containsString:@"State"] ||
            [selName containsString:@"Background"] ||
            [selName containsString:@"CameraAccess"] ||
            [selName containsString:@"Locked"]) {
            [relatedMethods addObject:[NSString stringWithFormat:@"-%@", selName]];
        }
        if (axs_yincamera_isUpdateStateSelector(sel)) {
            axs_yincamera_installOne(m, cls, sel, NO, (IMP)axs_yincamera_updateStateBridge);
        } else if (axs_yincamera_isBgAccessSelector(sel)) {
            axs_yincamera_installOne(m, cls, sel, NO, (IMP)axs_yincamera_bgAccessBridge);
        } else if (axs_yincamera_isDeviceLockedGetter(sel)) {
            axs_yincamera_installOne(m, cls, sel, NO, (IMP)axs_yincamera_deviceLockedBridge);
        } else if (axs_yincamera_isSetDeviceLocked(sel)) {
            axs_yincamera_installOne(m, cls, sel, NO, (IMP)axs_yincamera_setDeviceLockedBridge);
        } else if ([selName isEqualToString:@"isEqualToString:"] &&
                   ([NSStringFromClass(cls) containsString:@"Client"] ||
                    [NSStringFromClass(cls) containsString:@"Monitor"])) {
            // 仅对 FigCapture 家族的 Client/Monitor 类做身份伪装，避免污染全局字符串比较。
            axs_yincamera_installOne(m, cls, sel, NO, (IMP)axs_yincamera_isEqualToStringBridge);
        }
    }
    free(instMethods);

    Class meta = object_getClass(cls);
    unsigned int clsCount = 0;
    Method *classMethods = class_copyMethodList(meta, &clsCount);
    for (unsigned int i = 0; i < clsCount; i++) {
        Method m = classMethods[i];
        SEL sel = method_getName(m);
        NSString *selName = NSStringFromSelector(sel);
        if ([selName containsString:@"State"] ||
            [selName containsString:@"Background"] ||
            [selName containsString:@"CameraAccess"] ||
            [selName containsString:@"Locked"]) {
            [relatedMethods addObject:[NSString stringWithFormat:@"+%@", selName]];
        }
        if (axs_yincamera_isUpdateStateSelector(sel)) {
            axs_yincamera_installOne(m, cls, sel, YES, (IMP)axs_yincamera_updateStateBridge);
        } else if (axs_yincamera_isBgAccessSelector(sel)) {
            axs_yincamera_installOne(m, cls, sel, YES, (IMP)axs_yincamera_bgAccessBridge);
        } else if (axs_yincamera_isDeviceLockedGetter(sel)) {
            axs_yincamera_installOne(m, cls, sel, YES, (IMP)axs_yincamera_deviceLockedBridge);
        } else if (axs_yincamera_isSetDeviceLocked(sel)) {
            axs_yincamera_installOne(m, cls, sel, YES, (IMP)axs_yincamera_setDeviceLockedBridge);
        } else if ([selName isEqualToString:@"isEqualToString:"] &&
                   ([NSStringFromClass(cls) containsString:@"Client"] ||
                    [NSStringFromClass(cls) containsString:@"Monitor"])) {
            axs_yincamera_installOne(m, cls, sel, YES, (IMP)axs_yincamera_isEqualToStringBridge);
        }
    }
    free(classMethods);
}

#pragma mark - 扫描入口（幂等，可反复调用）

@interface AxsYinCameraDaemonHook ()
@property (nonatomic, strong) NSMutableArray<NSString *> *foundClasses;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSArray<NSString *> *> *relatedByClass;
@property (nonatomic, assign) BOOL installed;
@end

@implementation AxsYinCameraDaemonHook

+ (instancetype)axs_yincamera_shared {
    static AxsYinCameraDaemonHook *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ instance = [[self alloc] init]; });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _foundClasses = [NSMutableArray array];
        _relatedByClass = [NSMutableDictionary dictionary];
    }
    return self;
}

- (void)axs_yincamera_rescan {
    @synchronized (self) {
        axs_yincamera_forceLoadFrameworks();

        unsigned int count = 0;
        Class *classes = objc_copyClassList(&count);
        if (!classes) {
            axs_yincamera_log(@"[MS-hook] objc_copyClassList 返回空");
            return;
        }

        NSMutableArray<NSString *> *found = [NSMutableArray array];
        NSMutableDictionary<NSString *, NSArray<NSString *> *> *related = [NSMutableDictionary dictionary];

        for (unsigned int i = 0; i < count; i++) {
            Class cls = classes[i];
            const char *cname = class_getName(cls);
            if (!cname) continue;
            NSString *name = [NSString stringWithUTF8String:cname];
            // 只看 FigCapture 家族（服务端相机状态监控都在这个前缀下）。
            if (![name containsString:@"FigCapture"]) continue;

            [found addObject:name];
            NSMutableArray<NSString *> *methods = [NSMutableArray array];
            axs_yincamera_hookClass(cls, methods);
            if (methods.count) related[name] = [methods sortedArrayUsingSelector:@selector(compare:)];
        }
        free(classes);

        self.foundClasses = found;
        self.relatedByClass = related;

        axs_yincamera_log(@"[MS-hook] 扫描完成：FigCapture 类 %lu 个，已 hook 方法 %lu 个；命中 吞状态=%ld 放行=%ld 关=%ld 后台YES=%ld 锁NO=%ld 吞锁=%ld 身份伪装=%ld",
                          (unsigned long)found.count,
                          (unsigned long)axs_yincamera_hookedMethods().count,
                          g_axs_swallowCount, g_axs_passCount, g_axs_disabledCount,
                          g_axs_bgYesCount, g_axs_lockedNoCount, g_axs_setLockedCount,
                          g_axs_identitySpoofCount);
        if (found.count == 0) {
            axs_yincamera_log(@"[MS-hook] ⚠ 本进程暂未发现任何 FigCapture 类（Celestial 可能尚未加载，将重试）");
        }
    }
}

- (void)axs_yincamera_install {
    if (self.installed) return;
    self.installed = YES;

    axs_yincamera_log(@"[MS-hook] 守护进程保活 hook 安装中：进程=%@ pid=%d uid=%d euid=%d",
                      axs_yincamera_processName(), (int)getpid(), (int)getuid(), (int)geteuid());

    [self axs_yincamera_rescan];

    // 私有类随 Celestial 惰性加载，按梯度重试，覆盖“启动早期类未注册”的情况。
    NSArray<NSNumber *> *delays = @[@1.0, @3.0, @8.0, @15.0, @30.0];
    for (NSNumber *delay in delays) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @try {
                [[AxsYinCameraDaemonHook axs_yincamera_shared] axs_yincamera_rescan];
            } @catch (NSException *e) {
                axs_yincamera_log(@"[MS-hook] 重试扫描异常: %@", e.reason);
            }
        });
    }
}

- (void)axs_yincamera_runDiagnostics {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @try {
            axs_yincamera_log(@"========== 守护进程诊断开始 ==========");
            axs_yincamera_log(@"[MS-diag] 进程=%@ pid=%d uid=%d euid=%d root=%d",
                              axs_yincamera_processName(), (int)getpid(), (int)getuid(),
                              (int)geteuid(), geteuid() == 0);
            NSDictionary *prefs = axs_yincamera_readPreferences();
            axs_yincamera_log(@"[MS-diag] enabled=%d recordPhoto=%d recordVideo=%d",
                              [prefs[@"enabled"] boolValue],
                              [prefs[@"recordPhoto"] boolValue],
                              [prefs[@"recordVideo"] boolValue]);

            [self axs_yincamera_rescan];

            axs_yincamera_log(@"[MS-diag] 已发现 FigCapture 类 %lu 个：%@",
                              (unsigned long)self.foundClasses.count,
                              self.foundClasses.count ? [self.foundClasses componentsJoinedByString:@", "] : @"（无）");
            for (NSString *clsName in self.relatedByClass) {
                NSArray<NSString *> *methods = self.relatedByClass[clsName];
                axs_yincamera_log(@"[MS-diag] %@ 相关方法: %@",
                                  clsName, [methods componentsJoinedByString:@", "]);
            }
            axs_yincamera_log(@"[MS-diag] hook 命中：吞状态=%ld 放行其它客户端=%ld 总开关关放行=%ld 后台权限YES=%ld 锁NO=%ld 吞锁=%ld 身份伪装=%ld",
                              g_axs_swallowCount, g_axs_passCount, g_axs_disabledCount,
                              g_axs_bgYesCount, g_axs_lockedNoCount, g_axs_setLockedCount,
                              g_axs_identitySpoofCount);
            axs_yincamera_log(@"[MS-diag] 已 hook 方法总数=%lu",
                              (unsigned long)axs_yincamera_hookedMethods().count);
            axs_yincamera_log(@"========== 守护进程诊断结束 ==========");
        } @catch (NSException *e) {
            axs_yincamera_log(@"[MS-diag] 诊断异常: %@", e.reason);
        }
    });
}

@end
