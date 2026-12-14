#import "AxsYinCameraDaemonHook.h"
#import "AxsYinCameraPreferences.h"
#import "AxsYinCameraCommon.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <stdarg.h>        // va_list（诊断日志可变参数）
#import <unistd.h>        // getpid（诊断日志）
#import <mach-o/dyld.h>   // _dyld_register_func_for_add_image（惰性框架事件驱动补扫）
#import <os/lock.h>       // os_unfair_lock（热路径低开销锁）
#import <mach/mach_time.h> // mach_absolute_time（缓存 TTL 兜底，无定时器）

// =============================================================================
//  守护进程服务端保活 hook（详见 .h 顶部架构说明）。
//  纯 runtime：method_setImplementation 替换 ObjC 方法，不引用 MSHookMessageEx、
//  不链接 CydiaSubstrate，可在 NathanLR + ElleKit 注入的 mediaserverd 内运行。
//
//  目标（对标同机已验证的 SneakySupport.dylib / K2gecamen，及 iOS16 现代 rootless
//  实现 BetterAlarm / PullOver-X POCameraCompatibility / Chevron CV3CameraBridge）：
//   1) -[FigCaptureClientSessionMonitor _updateClientStateCondition:newValue:]
//      （及 SessionMonitorClient / ApplicationStateMonitorClient 等同族类）：
//      仅当客户端是 SpringBoard 采集端（或身份未知但插件正在录像）时吞掉后台状态
//      上报，让 mediaserverd 不据此撤销相机（reason=1）。
//      【版本差异】该 selector 仅存在于 iOS15 及更早、以及 iOS17+（类名在 iOS17 由
//      FigCaptureClientSessionMonitor 重命名为 FigCaptureClientApplicationStateMonitor）；
//      iOS16 的 CMCapture 状态机移除了它（iOS16 Runtime Headers 全量 dump 无此方法，
//      BetterAlarm 源码亦明确标注 “Pre-iOS 16” 才 hook 它）。运行时扫描“存在才挂”，
//      iOS16 上自动跳过，绝不因找不到方法而崩溃。
//   2) hasBackgroundCameraAccess：仅对上述插件采集端强 YES。这是 iOS16 后台保活的
//      【核心且唯一】服务端 hook 点——iOS16 上该方法位于
//      FigCaptureClientSessionMonitorClient（iOS17+ 位于
//      FigCaptureClientApplicationStateMonitorClient），两个类都在 FigCapture 前缀扫描
//      范围内，动态命中、跨版本通用（BetterAlarm 标注 “// iOS 16” 即只 hook 此点）。
//   3) deviceLocked / setDeviceLocked:（仅 FigCapture 家族类）：仅在插件录像窗口内
//      让服务端认为设备未锁定，覆盖锁屏场景（SneakyCam 同机实证目标）；iOS16/17 的
//      FigCaptureDeviceLockStateMonitor 实际无此二 selector（只有 observer 回调），
//      扫描不到即跳过，无害。
//   4) deviceLockStateMonitor:didUpdateDeviceLockState:（iOS16 锁屏入口，iOS17 亦有）：
//      仅吞掉“锁定(YES)”且属于插件采集端的回调，解锁与其它 App 透传，作为 iOS16
//      锁屏保活的明确落点（iOS16 无 _updateClientStateCondition，锁屏状态经此回调进入）。
//
//  安装时机（v5.10.13 增强，兼容 Dopamine/ElleKit 与 iOS16）：
//   - 立即扫描 + 1/3/8/15/30s 定时重试（保留，覆盖早期类未注册）；
//   - 新增 _dyld_register_func_for_add_image 事件驱动补扫：CMCapture.framework 随
//     Celestial 惰性加载，dyld 每加载一个镜像就异步补扫一次，比纯定时更及时可靠
//     （PullOver-X / Chevron 现代 rootless 实现同款机制）。
//
//  v5.10.12 关键修复（系统相机切后台绿点残留）：
//   旧实现对“无法识别身份”的客户端默认吞状态、且 hasBackgroundCameraAccess 只要
//   总开关开就对所有客户端强 YES，误伤 com.apple.camera 等系统 App——系统相机切
//   后台后服务端仍保留其相机占用，状态栏绿点不消失，只有杀掉相机进程才释放。
//   现统一为“按 applicationID 精确分类 + 录像状态门控”：明确的其它 App 一律透传
//   原 IMP；身份未知且未录像时 fail-open 透传；状态文件缺失/异常也按未录像处理。
//   所有决策异常一律 fail-open 调原 IMP，绝不能拖垮 mediaserverd。
// =============================================================================

// 已替换方法的原 IMP 表。key = "类名|selector|i/c"，value = 原 IMP 指针。
// bridge 内沿继承链向上查找，兼容子类实例。
static NSMutableDictionary<NSString *, NSValue *> *axs_yincamera_origMap(void) {
    static NSMutableDictionary *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ map = [NSMutableDictionary dictionary]; });
    return map;
}

// 已 hook 的方法 key 集合（key = "类名|selector|i/c"，与 origMap 同规则）。
// 不用 Method 指针做 key：method_setImplementation 后部分 runtime 版本会让原 Method
// 指针失效/重建，导致重复 rescan 时误判“未 hook”而把 orig 覆盖成 bridge 自身（递归）。
static NSMutableSet<NSString *> *axs_yincamera_hookedKeys(void) {
    static NSMutableSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ set = [NSMutableSet set]; });
    return set;
}

// 热路径快速 orig 表：key = Class 指针（非字符串）+ SEL 指针，value = 原 IMP。
// 安装时与 origMap 同步写入；bridge 内沿继承链用指针直查，避免每次
// NSStringFromClass/stringWithFormat/NSStringFromSelector 与 @synchronized 开销。
// 用 os_unfair_lock 保护（rescan 可能在启动后 30s 内新增条目），查找临界区极短。
static NSMutableDictionary<NSString *, NSValue *> *g_axs_origFastMap = nil;
static os_unfair_lock g_axs_origFastLock = OS_UNFAIR_LOCK_INIT;

// 快速表 key：用 Class 指针地址 + SEL 指针地址拼成唯一字符串（仅安装侧拼接，热路径不拼）。
static NSString *axs_yincamera_origFastKey(Class cls, SEL sel, BOOL isClassMethod) {
    return [NSString stringWithFormat:@"%p|%p|%c", (void *)cls, (void *)sel, isClassMethod ? 'c' : 'i'];
}

static void axs_yincamera_origFastSet(Class cls, SEL sel, BOOL isClassMethod, IMP orig) {
    if (!cls || !sel || !orig) return;
    NSString *key = axs_yincamera_origFastKey(cls, sel, isClassMethod);
    os_unfair_lock_lock(&g_axs_origFastLock);
    if (!g_axs_origFastMap) g_axs_origFastMap = [NSMutableDictionary dictionary];
    g_axs_origFastMap[key] = [NSValue valueWithPointer:orig];
    os_unfair_lock_unlock(&g_axs_origFastLock);
}

// 热路径查找：沿继承链用 Class/SEL 指针直查快速表；未命中返回 NULL（调用方回退旧表）。
static IMP axs_yincamera_origFastLookup(id self, SEL _cmd) {
    BOOL isClassMethod = class_isMetaClass(object_getClass(self));
    Class cls = isClassMethod ? (Class)self : object_getClass(self);
    os_unfair_lock_lock(&g_axs_origFastLock);
    IMP found = NULL;
    while (cls) {
        NSString *key = axs_yincamera_origFastKey(cls, _cmd, isClassMethod);
        NSValue *v = g_axs_origFastMap[key];
        if (v) { found = (IMP)[v pointerValue]; break; }
        cls = class_getSuperclass(cls);
    }
    os_unfair_lock_unlock(&g_axs_origFastLock);
    return found;
}

#pragma mark - 诊断日志（默认关闭，供 iOS16 Dopamine 真机排查注入/命中）

// 诊断开关缓存：bridge 为高频路径，只读此静态变量（零文件 IO）；在 install/rescan
// 时由 axs_yincamera_refreshDaemonDebug 从偏好 daemonDebug 刷新。默认 NO，不影响行为。
static BOOL axs_yincamera_daemonDebug = NO;

static BOOL axs_yincamera_refreshDaemonDebug(void) {
    @try {
        axs_yincamera_daemonDebug = [axs_yincamera_readPreferences()[@"daemonDebug"] boolValue];
    } @catch (__unused NSException *e) {
        axs_yincamera_daemonDebug = NO;
    }
    return axs_yincamera_daemonDebug;
}

static void axs_yincamera_daemonLog(NSString *format, ...) {
    if (!axs_yincamera_daemonDebug || format.length == 0) return;
    va_list args;
    va_start(args, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSLog(@"[YinCameraDaemon] %@", msg);
}

// 宏包裹：debug 关闭时 if 条件为假，参数表达式不求值，避免高频 bridge 里的额外开销。
#define AxsDaemonLog(...) do { if (axs_yincamera_daemonDebug) axs_yincamera_daemonLog(__VA_ARGS__); } while (0)

#pragma mark - 热路径缓存（省电核心：bridge 内零磁盘 IO / 零重反射 / 零字符串拼接）
//
// 这些 bridge 运行在 mediaserverd/cameracaptured 等 7×24 守护进程的相机状态机高频
// 路径上。v5.10.13 之前每次调用都：读偏好 plist + 读录像状态 plist + 对 client 做
// 十余次 selector/KVC/两次 class_copyIvarList 反射 + 加锁拼字符串查 orig。持续的磁盘
// IO、堆分配与锁竞争会带来可感知的额外耗电。这里把“不变/低频变化”的结果缓存：
//   1) 偏好：启动读一次，Darwin 偏好变更通知即时刷新，另加 5s TTL 兜底防通知丢失；
//   2) 录像状态：SB 写状态后 post AxsYinCameraNotifyStateChanged 即时刷新，0.5s TTL 兜底；
//   3) 客户端身份：同一 client 对象只反射一次（weak key 不延长生命周期）；
//   4) orig IMP：安装后按 Class 指针 + SEL 直查，不再每次拼字符串/遍历继承链。
// 所有缓存均 fail-open：任何异常都回退到“读盘/反射/透传原 IMP”，绝不改变门控正确性。

static os_unfair_lock g_axs_cacheLock = OS_UNFAIR_LOCK_INIT;

// 偏好缓存（不可变字典，锁内只做指针读写）。
static NSDictionary *g_axs_prefsCache = nil;
static uint64_t g_axs_prefsLastRead = 0;
#define AXS_PREFS_TTL_NS (5ull * NSEC_PER_SEC)

// 录像状态缓存。
static BOOL g_axs_recordingCache = NO;
static BOOL g_axs_recordingCacheValid = NO;
static uint64_t g_axs_recordingLastRead = 0;
#define AXS_RECORDING_TTL_NS (500ull * NSEC_PER_MSEC)

// 客户端身份缓存：key=client 对象(weak)，value=applicationID 字符串(strong)。
static NSMapTable *g_axs_identityCache = nil;

static uint64_t axs_yincamera_now_ns(void) {
    static mach_timebase_info_data_t tb;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ mach_timebase_info(&tb); });
    uint64_t t = mach_absolute_time();
    return t * (uint64_t)tb.numer / (uint64_t)tb.denom;
}

// 读取偏好（带缓存）。返回的字典在调用期间由 ARC 持有，线程安全。
static NSDictionary *axs_yincamera_cachedPrefs(void) {
    uint64_t now = axs_yincamera_now_ns();
    os_unfair_lock_lock(&g_axs_cacheLock);
    BOOL fresh = g_axs_prefsCache != nil && (now - g_axs_prefsLastRead) < AXS_PREFS_TTL_NS;
    NSDictionary *cached = g_axs_prefsCache;
    os_unfair_lock_unlock(&g_axs_cacheLock);
    if (fresh) return cached;

    // 锁外做磁盘 IO（避免阻塞其它线程的快速路径），双检后回写。
    NSDictionary *disk = nil;
    @try { disk = axs_yincamera_readPreferences(); } @catch (__unused NSException *e) { disk = nil; }
    if (![disk isKindOfClass:[NSDictionary class]]) disk = @{};
    os_unfair_lock_lock(&g_axs_cacheLock);
    g_axs_prefsCache = disk;
    g_axs_prefsLastRead = axs_yincamera_now_ns();
    os_unfair_lock_unlock(&g_axs_cacheLock);
    return disk;
}

// 偏好变更通知：立即失效，下次读取时重建（不直接读盘，避免在通知回调线程做 IO）。
static void axs_yincamera_invalidatePrefsCache(void) {
    os_unfair_lock_lock(&g_axs_cacheLock);
    g_axs_prefsCache = nil;
    g_axs_prefsLastRead = 0;
    os_unfair_lock_unlock(&g_axs_cacheLock);
}

// 读取“插件是否正在录像”（带缓存 + TTL 兜底）。
static BOOL axs_yincamera_cachedRecordingActive(void) {
    uint64_t now = axs_yincamera_now_ns();
    os_unfair_lock_lock(&g_axs_cacheLock);
    BOOL fresh = g_axs_recordingCacheValid && (now - g_axs_recordingLastRead) < AXS_RECORDING_TTL_NS;
    BOOL cached = g_axs_recordingCache;
    os_unfair_lock_unlock(&g_axs_cacheLock);
    if (fresh) return cached;

    BOOL disk = NO;
    @try {
        NSDictionary *st = [NSDictionary dictionaryWithContentsOfFile:AxsYinCameraStatePath];
        if ([st isKindOfClass:[NSDictionary class]]) {
            disk = [st[AxsYinCameraStateVideo] boolValue];
        }
    } @catch (__unused NSException *e) { disk = NO; }
    os_unfair_lock_lock(&g_axs_cacheLock);
    g_axs_recordingCache = disk;
    g_axs_recordingCacheValid = YES;
    g_axs_recordingLastRead = axs_yincamera_now_ns();
    os_unfair_lock_unlock(&g_axs_cacheLock);
    return disk;
}

// 状态变更通知：立即失效，下次读取时重建。
static void axs_yincamera_invalidateRecordingCache(void) {
    os_unfair_lock_lock(&g_axs_cacheLock);
    g_axs_recordingCacheValid = NO;
    g_axs_recordingLastRead = 0;
    os_unfair_lock_unlock(&g_axs_cacheLock);
}

// 客户端身份缓存查询：命中直接返回（不反射）；未命中返回 nil，由调用方反射后回填。
static NSString *axs_yincamera_cachedIdentity(id client) {
    if (!client) return nil;
    os_unfair_lock_lock(&g_axs_cacheLock);
    NSString *idv = nil;
    if (g_axs_identityCache) idv = [g_axs_identityCache objectForKey:client];
    os_unfair_lock_unlock(&g_axs_cacheLock);
    return idv;
}

static void axs_yincamera_storeIdentity(id client, NSString *identity) {
    if (!client || identity.length == 0) return;
    os_unfair_lock_lock(&g_axs_cacheLock);
    if (!g_axs_identityCache) {
        // weak key：client 释放后自动移除，不延长其生命周期；strong value 持有 ID 字符串。
        g_axs_identityCache = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsWeakMemory
                                                    valueOptions:NSPointerFunctionsStrongMemory];
    }
    [g_axs_identityCache setObject:identity forKey:client];
    os_unfair_lock_unlock(&g_axs_cacheLock);
}

// 守护进程内 Darwin 通知：偏好变更 / 录像状态变更 → 失效对应缓存。
static void axs_yincamera_daemonCacheNotify(CFNotificationCenterRef center, void *observer,
                                            CFStringRef name, const void *object, CFDictionaryRef info) {
    (void)center; (void)observer; (void)object; (void)info;
    NSString *note = (__bridge NSString *)name;
    if ([note isEqualToString:AxsYinCameraPreferencesChanged]) {
        axs_yincamera_invalidatePrefsCache();
    } else if ([note isEqualToString:AxsYinCameraNotifyStateChanged]) {
        axs_yincamera_invalidateRecordingCache();
    }
}

static void axs_yincamera_installCacheObservers(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CFNotificationCenterRef nc = CFNotificationCenterGetDarwinNotifyCenter();
        CFNotificationCenterAddObserver(nc, NULL, axs_yincamera_daemonCacheNotify,
                                        (__bridge CFStringRef)AxsYinCameraPreferencesChanged,
                                        NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(nc, NULL, axs_yincamera_daemonCacheNotify,
                                        (__bridge CFStringRef)AxsYinCameraNotifyStateChanged,
                                        NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    });
}

#pragma mark - 框架加载（Celestial 私有类惰性注册）

static void axs_yincamera_loadFramework(NSString *path) {
    NSBundle *bundle = [NSBundle bundleWithPath:path];
    if (!bundle) {
        return;
    }
    NSError *error = nil;
    if ([bundle loadAndReturnError:&error]) {
    } else if (error) {
        // 已加载通常返回成功；这里只记录真实错误。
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

#pragma mark - 客户端识别（精准区分 SpringBoard 采集端 / 其它 App / 未知）

// 直接按 selector 取字符串（比 KVC 更稳：部分私有属性 KVC 会因访问控制抛异常）。
static NSString *axs_yincamera_stringFromSelector(id obj, SEL sel) {
    if (!obj || !sel) return nil;
    @try {
        if (![obj respondsToSelector:sel]) return nil;
        id value = ((id (*)(id, SEL))objc_msgSend)(obj, sel);
        if ([value isKindOfClass:[NSString class]] && [(NSString *)value length] > 0) {
            return (NSString *)value;
        }
    } @catch (__unused NSException *e) {}
    return nil;
}

// 从一个对象上按候选字段名取客户端身份字符串（直接方法调用 + KVC 双路径）。
// 前 4 个 key 严格对齐 SneakySupport 0x4434 反汇编出的客户端身份字段：
// applicationID / clientApplicationID / bundleID / bundleIdentifier。
static NSString *axs_yincamera_identityFromObject(id obj) {
    if (!obj) return nil;
    NSArray<NSString *> *keys = @[
        @"applicationID", @"clientApplicationID", @"bundleID", @"bundleIdentifier",
        @"clientID", @"clientIdentifier", @"clientBundleID",
        @"clientProcessName", @"processName", @"clientName", @"applicationIdentifier"
    ];
    for (NSString *key in keys) {
        SEL sel = NSSelectorFromString(key);
        NSString *value = axs_yincamera_stringFromSelector(obj, sel);
        if (value.length > 0) return value;
        @try {
            id kv = [obj valueForKey:key];
            if ([kv isKindOfClass:[NSString class]] && [(NSString *)kv length] > 0) {
                return (NSString *)kv;
            }
        } @catch (__unused NSException *e) {}
    }
    return nil;
}

// monitor 通常持有 _client / client 身份对象（iOS17 头文件实证：
// FigCaptureClientApplicationStateMonitor._client 为 ...MonitorClient，后者自带
// applicationID 与 hasBackgroundCameraAccess）。递归一层从持有者上取身份。
static NSString *axs_yincamera_identityFromClientHolder(id self) {
    if (!self) return nil;
    NSArray<NSString *> *holderSels = @[
        @"client", @"_client", @"clientObject", @"applicationStateMonitorClient",
        @"stateMonitorClient", @"monitorClient", @"captureClient"
    ];
    for (NSString *selName in holderSels) {
        SEL sel = NSSelectorFromString(selName);
        id holder = nil;
        @try {
            if ([self respondsToSelector:sel]) {
                holder = ((id (*)(id, SEL))objc_msgSend)(self, sel);
            }
        } @catch (__unused NSException *e) {}
        if (!holder) {
            @try { holder = [self valueForKey:selName]; } @catch (__unused NSException *e) {}
        }
        if (holder && holder != self) {
            NSString *idv = axs_yincamera_identityFromObject(holder);
            if (idv.length > 0) return idv;
        }
    }
    // ivar 兜底：遍历名字含 client 的对象 ivar，再从其上取身份（仅一层，类型校验防野指针）。
    @try {
        unsigned int count = 0;
        Ivar *ivars = class_copyIvarList(object_getClass(self), &count);
        for (unsigned int i = 0; i < count; i++) {
            const char *ivarNameC = ivar_getName(ivars[i]);
            NSString *ivarName = [NSString stringWithUTF8String:ivarNameC ?: ""];
            if (![ivarName.lowercaseString containsString:@"client"]) continue;
            const char *type = ivar_getTypeEncoding(ivars[i]);
            if (!type || type[0] != '@') continue;  // 只处理对象类型 ivar
            id holder = object_getIvar(self, ivars[i]);
            if (!holder || holder == self) continue;
            NSString *idv = axs_yincamera_identityFromObject(holder);
            if (idv.length > 0) {
                free(ivars);
                return idv;
            }
        }
        free(ivars);
    } @catch (__unused NSException *e) {}
    return nil;
}

static NSString *axs_yincamera_detectClientID(id self) {
    if (!self) return nil;
    // 省电：同一 client 对象的身份固定，命中缓存直接返回，跳过十余次 selector/KVC/ivar 反射。
    NSString *cached = axs_yincamera_cachedIdentity(self);
    if (cached.length > 0) return cached;

    NSString *result = nil;
    // 1) self 自身直接携带身份（Client 对象，或自带 applicationID 的 Monitor）。
    NSString *idv = axs_yincamera_identityFromObject(self);
    if (idv.length > 0) {
        result = idv;
    } else {
        // 2) self 是 monitor，身份在其持有的 client 对象上。
        idv = axs_yincamera_identityFromClientHolder(self);
        if (idv.length > 0) {
            result = idv;
        } else {
            // 3) 兜底：遍历 self 的 ivar，找名字带 applicationid/clientid/bundleid 的字符串。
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
                            result = (NSString *)value;
                            break;
                        }
                    }
                }
                free(ivars);
            } @catch (__unused NSException *e) {}
        }
    }
    if (result.length > 0) axs_yincamera_storeIdentity(self, result);
    return result;
}

#pragma mark - 录像状态（跨进程文件）与统一干预门控

// 读取跨进程状态文件，判断 SpringBoard 侧当前是否正在录像（供守护进程决策）。
// v5.10.12 起改为 fail-open：文件缺失 / 读取异常 / 格式不符 / video=0 一律视为“未录像”。
// 原因：无法确认在录像时绝不能干预任何客户端，优先保证系统相机等正常 App 的原生
// 前后台策略（修复“系统相机切后台后绿点不消失、只有杀后台才消失”）。插件自己的
// SpringBoard 采集端通常能被 applicationID 明确识别，不依赖本文件兜底。
static BOOL axs_yincamera_ourRecordingActive(void) {
    // v5.10.14 省电：走缓存（Darwin 即时失效 + 0.5s TTL 兜底），不再每次读磁盘。
    return axs_yincamera_cachedRecordingActive();
}

typedef NS_ENUM(NSInteger, AxsYinCameraClientKind) {
    AxsYinCameraClientKindUnknown = 0,
    AxsYinCameraClientKindOurs = 1,   // com.apple.springboard：插件采集端
    AxsYinCameraClientKindOther = 2, // 明确的其它 App（com.apple.camera 等）
};

static AxsYinCameraClientKind axs_yincamera_classifyClient(id self, NSString **outID) {
    NSString *clientID = axs_yincamera_detectClientID(self);
    if (outID) *outID = clientID;
    if (clientID.length == 0) return AxsYinCameraClientKindUnknown;
    NSString *lower = clientID.lowercaseString;
    // 对齐 SneakySupport 0x4434：精确匹配 com.apple.springboard / SpringBoard，
    // 同时保留 containsString 兜底（部分版本带前缀/后缀）。
    if ([lower isEqualToString:@"com.apple.springboard"] ||
        [lower isEqualToString:@"springboard"] ||
        [lower containsString:@"springboard"]) {
        return AxsYinCameraClientKindOurs;
    }
    return AxsYinCameraClientKindOther;
}

// 统一门控：本次服务端调用是否允许插件干预（吞状态 / 强后台权限 / 身份伪装）。
//  - 总开关关闭：绝不干预，完全恢复系统原生策略；
//  - 明确是 SpringBoard 采集端：干预（后台/锁屏录像保活）；
//  - 明确是其它 App（含系统相机 com.apple.camera 及任何第三方 App）：绝不干预，
//    完全透传原 IMP，避免误伤导致其切后台不释放相机、状态栏指示灯残留；
//  - 身份无法识别：仅在插件确实正在录像时保守干预（兜底，避免 v5.2 reason=1 回归），
//    未录像时一律透传（fail-open）。
static BOOL axs_yincamera_shouldInterveneForClient(id self) {
    @try {
        NSDictionary *prefs = axs_yincamera_cachedPrefs();
        BOOL enabled = [prefs[@"enabled"] boolValue];

        AxsYinCameraClientKind kind = axs_yincamera_classifyClient(self, NULL);
        if (axs_yincamera_daemonDebug) {
            AxsDaemonLog(@"client 决策 enabled=%d kind=%ld class=%@",
                         enabled, (long)kind, NSStringFromClass([self class]));
        }
        if (!enabled) return NO;

        switch (kind) {
            case AxsYinCameraClientKindOurs:
                return YES;
            case AxsYinCameraClientKindOther:
                return NO;
            case AxsYinCameraClientKindUnknown:
            default:
                return axs_yincamera_ourRecordingActive();
        }
    } @catch (__unused NSException *e) {
        return NO;  // 决策异常 fail-open，绝不拖垮 mediaserverd
    }
}

// 全局锁状态 hook（deviceLocked / setDeviceLocked:）没有 per-client 身份，
// 仅在插件录像窗口内干预（锁屏后台保活）；未录像时完全透传，不影响正常使用。
static BOOL axs_yincamera_shouldInterveneForLockState(void) {
    @try {
        NSDictionary *prefs = axs_yincamera_cachedPrefs();
        if (![prefs[@"enabled"] boolValue]) return NO;
        return axs_yincamera_ourRecordingActive();
    } @catch (__unused NSException *e) {
        return NO;
    }
}

#pragma mark - bridge（替换后的 IMP）

// 沿继承链查找原 IMP；与安装时写入的 key 规则一致。加锁与安装侧互斥，避免并发读写。
static IMP axs_yincamera_lookupOrig(id self, SEL _cmd) {
    // 省电：优先走 Class/SEL 指针快速表（无字符串拼接、无 @synchronized）。
    IMP fast = axs_yincamera_origFastLookup(self, _cmd);
    if (fast) return fast;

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
        // 仅对 SpringBoard 采集端（或录像中的未知客户端）吞掉后台状态上报；
        // 系统相机等明确的其它 App 一律透传，保证其切后台时系统正常撤销相机。
        if (axs_yincamera_shouldInterveneForClient(self)) {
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

// -[... hasBackgroundCameraAccess]
// v5.10.12 关键修复：旧实现只要总开关开就对所有客户端强返 YES，导致系统相机 App
// 切后台后仍被服务端授予后台相机权限、相机不释放、状态栏绿点残留（杀后台才消失）。
// 现在仅对插件自己的 SpringBoard 采集端（或录像中的未知客户端）强 YES；
// 系统相机等其它 App 一律调用原 IMP，返回系统原生的后台权限判定。
static BOOL axs_yincamera_bgAccessBridge(id self, SEL _cmd) {
    @try {
        if (axs_yincamera_shouldInterveneForClient(self)) {
            return YES;
        }
    } @catch (__unused NSException *e) {}
    IMP orig = axs_yincamera_lookupOrig(self, _cmd);
    if (orig) {
        return ((BOOL (*)(id, SEL))orig)(self, _cmd);
    }
    return NO;
}

// -[... deviceLocked] → 仅录像窗口内强 NO（服务端认为设备未锁定，锁屏也不撤相机）
static BOOL axs_yincamera_deviceLockedBridge(id self, SEL _cmd) {
    @try {
        if (axs_yincamera_shouldInterveneForLockState()) {
            return NO;
        }
    } @catch (__unused NSException *e) {}
    IMP orig = axs_yincamera_lookupOrig(self, _cmd);
    if (orig) {
        return ((BOOL (*)(id, SEL))orig)(self, _cmd);
    }
    return NO;
}

// -[... setDeviceLocked:] → 仅录像窗口内吞掉，阻止服务端把锁定状态置为 YES
static void axs_yincamera_setDeviceLockedBridge(id self, SEL _cmd, BOOL locked) {
    @try {
        if (axs_yincamera_shouldInterveneForLockState()) {
            return;  // 吞掉锁定写入
        }
    } @catch (__unused NSException *e) {}
    IMP orig = axs_yincamera_lookupOrig(self, _cmd);
    if (orig) {
        ((void (*)(id, SEL, BOOL))orig)(self, _cmd, locked);
    }
}

// -[FigCaptureClientSessionMonitor/ApplicationStateMonitor
//   deviceLockStateMonitor:didUpdateDeviceLockState:]
// iOS16 专属锁屏入口（iOS16 移除了 _updateClientStateCondition:newValue:，锁屏状态经此
// observer 回调写入 _deviceIsLocked 并触发相机撤销；iOS17+ 该回调内部再转调
// _updateClientStateCondition，故本 hook 在 iOS17 上也会命中、与状态 hook 双保险）。
// 仅在“插件总开关开 + 正在录像（shouldInterveneForLockState）”且“该客户端确属插件采集端
// （shouldInterveneForClient：明确其它 App 如 com.apple.camera 一律 NO）”时，吞掉锁定
// (locked==YES) 回调；解锁(NO)、未录像、或系统相机等其它 App 一律透传。双重门控，绝不重蹈
// v5.10.12 之前“系统相机切后台/锁屏不释放、绿点常亮”的误伤。
static void axs_yincamera_lockStateCallbackBridge(id self, SEL _cmd, id monitor, BOOL locked) {
    @try {
        if (locked &&
            axs_yincamera_shouldInterveneForLockState() &&
            axs_yincamera_shouldInterveneForClient(self)) {
            return;  // 吞掉“设备已锁定”上报，服务端维持未锁定状态，不撤销相机
        }
    } @catch (__unused NSException *e) {
        // 决策异常 fail-open，继续走原实现。
    }
    IMP orig = axs_yincamera_lookupOrig(self, _cmd);
    if (orig) {
        ((void (*)(id, SEL, id, BOOL))orig)(self, _cmd, monitor, locked);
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

// 签名校验：hasBackgroundCameraAccess 是无参实例 getter（self+_cmd 共 2 个参数），
// 返回 BOOL（类型编码首字符 'B' 或 'c'）。对齐 POCameraCompatibility 的
// method_getNumberOfArguments==2 防御，避免误挂同名但签名不同的方法导致 bridge 崩溃。
static BOOL axs_yincamera_isBgAccessMethod(Method m) {
    if (!m) return NO;
    if (method_getNumberOfArguments(m) != 2) return NO;
    const char *ret = method_getTypeEncoding(m);
    // 类型编码以返回类型开头；BOOL 在 arm64 上通常编码为 'B'（也可能是 'c'）。
    if (ret && ret[0] != 'B' && ret[0] != 'c') return NO;
    return YES;
}

static BOOL axs_yincamera_isDeviceLockedGetter(SEL sel) {
    return [NSStringFromSelector(sel) isEqualToString:@"deviceLocked"];
}

static BOOL axs_yincamera_isSetDeviceLocked(SEL sel) {
    return [NSStringFromSelector(sel) isEqualToString:@"setDeviceLocked:"];
}

// 锁屏 observer 回调：deviceLockStateMonitor:didUpdateDeviceLockState:（三参实例方法）。
static BOOL axs_yincamera_isLockStateCallback(SEL sel) {
    return [NSStringFromSelector(sel) isEqualToString:@"deviceLockStateMonitor:didUpdateDeviceLockState:"];
}

static void axs_yincamera_installOne(Method method, Class cls, SEL sel, BOOL isClassMethod, IMP bridge) {
    if (!method || !cls || !sel) return;
    NSString *key = [NSString stringWithFormat:@"%@|%@|%c",
                     NSStringFromClass(cls), NSStringFromSelector(sel),
                     isClassMethod ? 'c' : 'i'];
    @synchronized (axs_yincamera_origMap()) {
        // 稳定字符串 key 幂等：同一 类+selector+实例/类 只替换一次，重复 rescan 直接返回。
        if ([axs_yincamera_hookedKeys() containsObject:key]) return;
        IMP orig = method_getImplementation(method);
        // 防御：若当前 IMP 已是本插件 bridge（理论上 key 去重已挡住，这里双保险），
        // 绝不能把 bridge 自身存成 orig，否则调用原实现会无限递归。
        if (orig == bridge) return;
        axs_yincamera_origMap()[key] = [NSValue valueWithPointer:orig];
        [axs_yincamera_hookedKeys() addObject:key];
        // 同步写热路径快速表（Class/SEL 指针 key），bridge 内零字符串直查。
        axs_yincamera_origFastSet(cls, sel, isClassMethod, orig);
    }
    method_setImplementation(method, bridge);
    // 仅在“本次真正新挂”时记录（提前 return 的重复扫描不打，避免刷屏）。
    AxsDaemonLog(@"hook 安装 %@", key);
}

// 扫描单个类的实例方法 + 类方法，命中目标 selector 即挂接。
static void axs_yincamera_hookClass(Class cls) {
    unsigned int instCount = 0;
    Method *instMethods = class_copyMethodList(cls, &instCount);
    for (unsigned int i = 0; i < instCount; i++) {
        Method m = instMethods[i];
        SEL sel = method_getName(m);
        NSString *selName = NSStringFromSelector(sel);
        if (axs_yincamera_isUpdateStateSelector(sel)) {
            axs_yincamera_installOne(m, cls, sel, NO, (IMP)axs_yincamera_updateStateBridge);
        } else if (axs_yincamera_isBgAccessSelector(sel) && axs_yincamera_isBgAccessMethod(m)) {
            axs_yincamera_installOne(m, cls, sel, NO, (IMP)axs_yincamera_bgAccessBridge);
        } else if (axs_yincamera_isDeviceLockedGetter(sel)) {
            axs_yincamera_installOne(m, cls, sel, NO, (IMP)axs_yincamera_deviceLockedBridge);
        } else if (axs_yincamera_isSetDeviceLocked(sel)) {
            axs_yincamera_installOne(m, cls, sel, NO, (IMP)axs_yincamera_setDeviceLockedBridge);
        } else if (axs_yincamera_isLockStateCallback(sel)) {
            axs_yincamera_installOne(m, cls, sel, NO, (IMP)axs_yincamera_lockStateCallbackBridge);
        }
        // 注：不再 hook isEqualToString:。它是 NSString 专属方法，FigCapture 的
        // Client/Monitor 为 NSObject 子类，class_copyMethodList 不会列出继承方法，
        // 该分支本就挂不上；若某 FigCapture 类自身实现同名方法，用三参 bridge 替换反而
        // 有签名不符风险。iOS16 起的现代方案（BetterAlarm/POCameraCompatibility/
        // Chevron）均只靠 hasBackgroundCameraAccess + applicationID 精确门控，无需伪装比较。
    }
    free(instMethods);

    Class meta = object_getClass(cls);
    unsigned int clsCount = 0;
    Method *classMethods = class_copyMethodList(meta, &clsCount);
    for (unsigned int i = 0; i < clsCount; i++) {
        Method m = classMethods[i];
        SEL sel = method_getName(m);
        NSString *selName = NSStringFromSelector(sel);
        if (axs_yincamera_isUpdateStateSelector(sel)) {
            axs_yincamera_installOne(m, cls, sel, YES, (IMP)axs_yincamera_updateStateBridge);
        } else if (axs_yincamera_isBgAccessSelector(sel) && axs_yincamera_isBgAccessMethod(m)) {
            axs_yincamera_installOne(m, cls, sel, YES, (IMP)axs_yincamera_bgAccessBridge);
        } else if (axs_yincamera_isDeviceLockedGetter(sel)) {
            axs_yincamera_installOne(m, cls, sel, YES, (IMP)axs_yincamera_deviceLockedBridge);
        } else if (axs_yincamera_isSetDeviceLocked(sel)) {
            axs_yincamera_installOne(m, cls, sel, YES, (IMP)axs_yincamera_setDeviceLockedBridge);
        } else if (axs_yincamera_isLockStateCallback(sel)) {
            axs_yincamera_installOne(m, cls, sel, YES, (IMP)axs_yincamera_lockStateCallbackBridge);
        }
    }
    free(classMethods);
}

#pragma mark - 扫描入口（幂等，可反复调用）

@interface AxsYinCameraDaemonHook ()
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
    return self;
}

// 定时重试收敛：累计 hook 数连续两次 rescan 不变且已挂到至少 1 个，即认为目标类已
// 全部就绪，后续梯度重试直接跳过，避免启动后 30s 内反复 objc_copyClassList 全量扫描。
static NSUInteger g_axs_lastHookCount = 0;
static NSUInteger g_axs_unchangedRounds = 0;
static BOOL g_axs_rescanSettled = NO;

- (void)axs_yincamera_rescan {
    @synchronized (self) {
        // 注意：不能在此因 settled 直接 return——dyld 事件 / ensureHook 兜底触发的
        // rescan 必须始终执行，以覆盖 Celestial/CMCapture 惰性加载出的新类。
        // hookClass 内部按 key 幂等去重，重复扫描不会重复安装。
        axs_yincamera_refreshDaemonDebug();
        axs_yincamera_forceLoadFrameworks();

        unsigned int count = 0;
        Class *classes = objc_copyClassList(&count);
        if (!classes) {
            AxsDaemonLog(@"rescan: objc_copyClassList 返回空，跳过");
            return;
        }

        NSUInteger figCaptureClasses = 0;
        for (unsigned int i = 0; i < count; i++) {
            Class cls = classes[i];
            const char *cname = class_getName(cls);
            if (!cname) continue;
            NSString *name = [NSString stringWithUTF8String:cname];
            // 只看 FigCapture 家族（服务端相机状态监控都在这个前缀下）。
            if (![name containsString:@"FigCapture"]) continue;

            figCaptureClasses++;
            axs_yincamera_hookClass(cls);
        }
        free(classes);

        NSUInteger hooked = [axs_yincamera_hookedKeys() count];
        if (hooked > 0 && hooked == g_axs_lastHookCount) {
            g_axs_unchangedRounds++;
            // 连续 2 轮数量不变即收敛（首轮立即扫描 + 1s 重试后通常已稳定）。
            if (g_axs_unchangedRounds >= 2) g_axs_rescanSettled = YES;
        } else {
            g_axs_unchangedRounds = 0;
        }
        g_axs_lastHookCount = hooked;
        AxsDaemonLog(@"rescan 完成：FigCapture 类 %lu 个，累计已挂 hook %lu 个，settled=%d",
                     (unsigned long)figCaptureClasses, (unsigned long)hooked, g_axs_rescanSettled);
    }
}

// dyld add-image 回调里不能直接做 objc_copyClassList 这类可能触发 runtime 锁/类初始化
// 的重活（回调发生在 dyld 锁内），故统一异步派发到串行队列；队列内 @synchronized(self)
// 与 rescan 自身的幂等安装共同保证并发安全。
static void axs_yincamera_scheduleRescan(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("com.axs.yincamera.daemon-rescan", DISPATCH_QUEUE_SERIAL);
    });
    dispatch_async(queue, ^{
        @autoreleasepool {
            @try {
                [[AxsYinCameraDaemonHook axs_yincamera_shared] axs_yincamera_rescan];
            } @catch (__unused NSException *e) {}
        }
    });
}

// 每加载一个镜像（含惰性加载的 CMCapture.framework / Celestial.framework）就补扫一次。
// 仅当新镜像里确实出现 FigCapture 相关类时才值得全量扫描，避免无关镜像频繁触发。
static void axs_yincamera_dyldImageDidLoad(const struct mach_header *header, intptr_t slide) {
    (void)slide;
    @try {
        const char *path = NULL;
        if (header) {
            // _dyld_get_image_name 按 header 反查镜像路径；失败则按“可能相关”处理。
            uint32_t count = _dyld_image_count();
            for (uint32_t i = 0; i < count; i++) {
                if (_dyld_get_image_header(i) == header) {
                    path = _dyld_get_image_name(i);
                    break;
                }
            }
        }
        // 省电：只在明确相关的相机/媒体框架加载时才全量 rescan。
        // 旧条件 containsString:@"capture" 过宽（大量无关框架路径含 capture），会触发多余扫描。
        BOOL relevant = NO;
        if (path) {
            NSString *lower = [[NSString stringWithUTF8String:path] lowercaseString];
            relevant = [lower containsString:@"cmcapture"] ||
                       [lower containsString:@"celestial"] ||
                       [lower containsString:@"camerakit"] ||
                       [lower containsString:@"figcapture"] ||
                       [lower containsString:@"cameracaptured"] ||
                       [lower containsString:@"mediaserverd"];
        }
        if (relevant) {
            axs_yincamera_scheduleRescan();
        }
    } @catch (__unused NSException *e) {
        // 回调内异常不触发 rescan（避免异常路径反复调度全量扫描）；定时兜底仍在。
    }
}

- (void)axs_yincamera_install {
    if (self.installed) return;
    self.installed = YES;

    // 诊断：能打印此行即证明 dylib 已被注入到当前守护进程（Dopamine/NathanLR 注入链正常）。
    axs_yincamera_refreshDaemonDebug();
    AxsDaemonLog(@"install 开始 pid=%d proc=%@（若在 mediaserverd/cameracaptured 等进程看到本行，说明守护进程注入成功）",
                 getpid(), [NSProcessInfo processInfo].processName);

    // 省电：注册偏好/录像状态缓存的 Darwin 失效通知（热路径零读盘）。
    axs_yincamera_installCacheObservers();

    // 1) 立即扫描一次（此时 CMCapture 可能已随 mediaserverd 启动加载）。
    [self axs_yincamera_rescan];

    // 2) 事件驱动：注册 dyld 镜像加载回调，CMCapture/Celestial 惰性加载完成的瞬间补扫，
    //    比固定延时更及时，且对 iOS16 Dopamine / iOS17 NathanLR 均适用。
    @try {
        _dyld_register_func_for_add_image(axs_yincamera_dyldImageDidLoad);
    } @catch (__unused NSException *e) {}

    // 3) 定时梯度重试兜底，覆盖“类已注册但镜像回调遗漏/早期类未注册”等情况。
    //    一旦连续两轮 hook 数不变（已收敛），后续定时 block 直接跳过，避免反复全量扫描。
    NSArray<NSNumber *> *delays = @[@1.0, @3.0, @8.0, @15.0, @30.0];
    for (NSNumber *delay in delays) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @try {
                if (g_axs_rescanSettled) return;  // 已收敛，跳过本次全量扫描
                [[AxsYinCameraDaemonHook axs_yincamera_shared] axs_yincamera_rescan];
            } @catch (NSException *e) {
            }
        });
    }
}

@end
