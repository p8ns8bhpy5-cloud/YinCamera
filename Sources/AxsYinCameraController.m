#import "AxsYinCameraController.h"
#import "AxsYinCameraConfig.h"
#import "AxsYinCameraPreferences.h"
#import "AxsYinCameraRecorder.h"
#import "AxsYinCameraGestureHandler.h"
#import "AxsYinCameraDaemonHook.h"
#import "AxsYinCameraIndicatorHook.h"
#import "AxsYinCameraTrace.h"
#import "AxsYinCameraCommon.h"
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <string.h>
#import <sys/stat.h>

// =============================================================================
//  双进程架构（对标同机已验证的 SneakyCam / K2gecamen）
//
//  SpringBoard 进程（[SB]）：
//    - 音量键双击手势（SBVolumeHardwareButtonActions + 候选 selector）；
//    - AVCaptureSession 录像采集（Recorder）；
//    - 面板 Darwin 通知的采集执行端。
//
//  相机守护进程 mediaserverd / cameracaptured / replayd（[MS]/[CAP]/[RPL]）：
//    - 不做采集、不装音量键 hook；
//    - 安装 AxsYinCameraDaemonHook：在“服务端”hook FigCapture 状态监控，
//      阻止 mediaserverd 因 SpringBoard 进入后台/锁屏而撤销相机（reason=1）。
//
//  历史教训：v5.2 把 FigCapture hook 装在 SpringBoard 客户端，状态上报方法
//  从未命中（上报=0），且 dylib 装在 TweakInject 导致 mediaserverd 零注入
//  （无 [MS] 日志），故 504 次 reason=1 全部失败。v5.3 改为 DynamicLibraries
//  打包 + 守护进程服务端 hook。
// =============================================================================

#pragma mark - 音量键 hook（仅 SpringBoard；先调原实现，再通知手势状态机）
//
//  精确对标同机真机验证可用的 SneakyCam（反汇编其主 dylib 0x88dc 安装函数）：
//  它对三个类、两套 API 共 hook 6 个方法，任一命中都能收到物理音量键：
//    1) SBVolumeHardwareButtonActions（iOS17 新硬件 API，带 modifiers 参数）
//         - volumeIncreasePressDownWithModifiers:   上键
//         - volumeDecreasePressDownWithModifiers:   下键
//    2) SBVolumeControl（旧 API，无参 pressed）
//         - increaseVolumePressed / decreaseVolumePressed
//    3) VolumeControl（旧 API，无参 pressed）
//         - increaseVolumePressed / decreaseVolumePressed
//  三套 hook 可能对同一次按键都上报，GestureHandler 内有 0.15s 去重窗口。

// 每个被 hook 方法的原 IMP，key = "类名|selector"（类名为安装时的类，可能是父类）。
static NSMutableDictionary<NSString *, NSValue *> *axs_yincamera_volumeOrigMap(void) {
    static NSMutableDictionary *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ map = [NSMutableDictionary dictionary]; });
    return map;
}

// 沿继承链查找原 IMP：hook 装在父类、self 为子类实例时也能命中。
static IMP axs_yincamera_lookupVolumeOrig(id self, SEL _cmd) {
    Class cls = object_getClass(self);
    NSString *selName = NSStringFromSelector(_cmd);
    @synchronized (axs_yincamera_volumeOrigMap()) {
        while (cls) {
            NSString *key = [NSString stringWithFormat:@"%@|%@", NSStringFromClass(cls), selName];
            NSValue *value = axs_yincamera_volumeOrigMap()[key];
            if (value) return (IMP)value.pointerValue;
            cls = class_getSuperclass(cls);
        }
    }
    return NULL;
}

// 统一 bridge：所有音量键 selector 都按 (self, _cmd, arg) 三参签名实现。
//  - 带参方法（volumeIncreasePressDownWithModifiers: 等）：arg 即 modifiers，原样转发；
//  - 无参方法（increaseVolumePressed 等）：调用方不会传 x2，arg 为寄存器残留值，
//    但原 IMP 不读取该参数，多传一个 x2 无副作用。
// 统一三参可避免“无参 bridge 转发带参原 IMP 时丢失 modifiers”的签名不匹配崩溃。
//
// v5.8.1 重要修正：本插件只 hook 两个“按下(Down)”方法，状态机为纯 down 驱动
// （长按到点触发一次即复位，不依赖松开事件）。iOS17 实测 PressUp 系列 selector
// 要么不存在、要么是系统内部状态机方法（如 _handleVolumeButtonUpForIncrease:、
// volumeIncreasePressUp），v5.8 曾动态 hook 这些内部“松开”方法，导致按上键时
// SpringBoard 崩溃注销。故这里只做 down 分发，绝不 hook/分发任何 release 方法。
//
// 上键：selector 含 Increase / volumeUp / UpButton；下键：含 Decrease / volumeDown / DownButton。
static void axs_yincamera_volumeBridge(id self, SEL _cmd, id arg) {
    IMP orig = axs_yincamera_lookupVolumeOrig(self, _cmd);
    if (orig) {
        @try {
            ((void (*)(id, SEL, id))orig)(self, _cmd, arg);
        } @catch (__unused NSException *e) {}
    }
    @try {
        NSString *sel = NSStringFromSelector(_cmd);
        BOOL isUpKey = [sel containsString:@"Increase"] ||
                       [sel containsString:@"volumeUp"] ||
                       [sel containsString:@"UpButton"];
        // 最上游诊断：只要 hook 被系统调用就记录（区分“事件没到 hook”与“状态机误判”）。
        axs_yincamera_gestureLog(@"[hook] 命中 selector=%@ self=%@ orig=%@",
                                 sel, NSStringFromClass([self class]),
                                 orig ? @"yes" : @"NO");
        AxsYinCameraGestureHandler *h = [AxsYinCameraGestureHandler axs_yincamera_sharedHandler];
        // 传入 self：新 API 下即 SBVolumeHardwareButtonActions 实例，供长按到点读取
        // 系统维护的 _volumeXxxIsDown 真实按住状态（旧 API 兜底对象无该 ivar，内部自动降级）。
        if (isUpKey) [h axs_yincamera_pressVolumeUpWithActions:self];
        else [h axs_yincamera_pressVolumeDownWithActions:self];
    } @catch (__unused NSException *e) {}
}

// 在指定类上 hook 一个实例方法（统一三参 bridge，withArg 仅用于日志/语义，不影响签名）。
static BOOL axs_yincamera_hookVolumeMethod(Class cls, SEL sel, BOOL withArg) {
    (void)withArg;  // 统一三参 bridge，保留参数仅为调用点语义清晰
    if (!cls || !sel) return NO;
    Method method = class_getInstanceMethod(cls, sel);
    if (!method) return NO;
    NSString *key = [NSString stringWithFormat:@"%@|%@", NSStringFromClass(cls), NSStringFromSelector(sel)];
    if (axs_yincamera_volumeOrigMap()[key]) return YES;  // 已 hook
    IMP orig = method_getImplementation(method);
    axs_yincamera_volumeOrigMap()[key] = [NSValue valueWithPointer:orig];
    method_setImplementation(method, (IMP)axs_yincamera_volumeBridge);
    return YES;
}

static BOOL axs_yincamera_volumeHookInstalled = NO;

static void axs_yincamera_installVolumeHooks(void) {
    if (axs_yincamera_volumeHookInstalled) return;
    if (!axs_yincamera_isSpringBoardProc()) return;

    BOOL enabled = [axs_yincamera_readPreferences()[@"enabled"] boolValue];
    if (!enabled) {
        axs_yincamera_gestureLog(@"[install] 总开关 enabled=NO，暂不安装音量键 hook");
        return;
    }

    NSMutableArray<NSString *> *hit = [NSMutableArray array];

    // 1) iOS17 新硬件 API：SBVolumeHardwareButtonActions（带 modifiers 参数）。
    //    v5.8.1 起只 hook 两个“按下(Down)”方法。长按到点即触发一次并复位，不依赖松开；
    //    绝不 hook PressUp/Release 系列（iOS17 上它们是系统音量状态机内部方法，hook 会注销）。
    Class hw = NSClassFromString(@"SBVolumeHardwareButtonActions");
    if (hw) {
        if (axs_yincamera_hookVolumeMethod(hw, @selector(volumeIncreasePressDownWithModifiers:), YES))
            [hit addObject:@"SBVolumeHardwareButtonActions.volumeIncreasePressDownWithModifiers:"];
        if (axs_yincamera_hookVolumeMethod(hw, @selector(volumeDecreasePressDownWithModifiers:), YES))
            [hit addObject:@"SBVolumeHardwareButtonActions.volumeDecreasePressDownWithModifiers:"];
    } else {
        axs_yincamera_gestureLog(@"[install] 未找到 SBVolumeHardwareButtonActions 类");
    }

    // 2) 旧 API：SBVolumeControl / VolumeControl 的 increase/decreaseVolumePressed（无参）。
    //    这是 SneakyCam 真机验证可用的兜底路径，iOS17 上部分机型/场景仍走这里。
    //    同样只取“按下(Pressed)”方法，不 hook 任何 Released/Up 变体。
    NSArray<NSString *> *oldClasses = @[@"SBVolumeControl", @"VolumeControl"];
    NSArray<NSString *> *downSelectors = @[
        @"increaseVolumePressed", @"decreaseVolumePressed",
    ];
    for (NSString *clsName in oldClasses) {
        Class cls = NSClassFromString(clsName);
        if (!cls) continue;
        for (NSString *selName in downSelectors) {
            SEL sel = NSSelectorFromString(selName);
            if (class_getInstanceMethod(cls, sel)) {
                if (axs_yincamera_hookVolumeMethod(cls, sel, NO))
                    [hit addObject:[NSString stringWithFormat:@"%@.%@", clsName, selName]];
            }
        }
    }

    // 3) 额外候选：SpringBoard 上历史版本出现过的音量 selector（带一个参数），
    //    仅在上述主路径都未命中时作为补充，避免遗漏。
    Class sb = NSClassFromString(@"SpringBoard");
    if (sb) {
        NSDictionary<NSString *, NSNumber *> *candidates = @{
            @"volumeUpButtonPressed:":  @0,
            @"volumeUpButtonDown:":     @0,
            @"handleVolumeUp:":         @0,
            @"volumeDownButtonPressed:":@1,
            @"volumeDownButtonDown:":   @1,
            @"handleVolumeDown:":       @1,
        };
        [candidates enumerateKeysAndObjectsUsingBlock:^(NSString *selName, NSNumber *dir, BOOL *stop) {
            SEL sel = NSSelectorFromString(selName);
            if (class_getInstanceMethod(sb, sel)) {
                if (axs_yincamera_hookVolumeMethod(sb, sel, YES))
                    [hit addObject:[NSString stringWithFormat:@"SpringBoard.%@", selName]];
            }
        }];
    }

    axs_yincamera_volumeHookInstalled = YES;
    axs_yincamera_gestureLog(@"[install] 音量键 hook 安装完成，命中 %lu 个：%@",
                             (unsigned long)hit.count, hit.count ? hit : @"（无，需关注）");
}

#pragma mark - Darwin 通知：配置变更补装 hook / 采集前守护进程保活

static void axs_yincamera_notifyObserver(CFNotificationCenterRef center, void *observer,
                                           CFStringRef name, const void *object, CFDictionaryRef info) {
    NSString *note = (__bridge NSString *)name;
    BOOL isSB = axs_yincamera_isSpringBoardProc();
    BOOL isDaemon = axs_yincamera_isDaemonProc();

    // 配置变更：SB 补装音量键；守护进程的 bridge 每次直接读偏好文件，无需重装。
    if ([note isEqualToString:AxsYinCameraPreferencesChanged]) {
        if (isSB && !axs_yincamera_volumeHookInstalled) {
            @try { axs_yincamera_installVolumeHooks(); }
            @catch (__unused NSException *e) {}
        }
        return;
    }

    // 采集前兜底：守护进程收到保活通知时立即补扫一次服务端 hook，
    // 覆盖 Celestial 类延迟加载导致重试尚未命中的情况。
    if ([note isEqualToString:AxsYinCameraNotifyEnsureHook]) {
        if (isDaemon) {
            @try { [[AxsYinCameraDaemonHook axs_yincamera_shared] axs_yincamera_rescan]; }
            @catch (__unused NSException *e) {}
        }
        return;
    }
}

static void axs_yincamera_installNotifications(void) {
    CFNotificationCenterRef center = CFNotificationCenterGetDarwinNotifyCenter();
    NSArray<NSString *> *names = @[
        AxsYinCameraNotifyEnsureHook,
        AxsYinCameraPreferencesChanged,
    ];
    for (NSString *name in names) {
        CFNotificationCenterAddObserver(center, NULL, axs_yincamera_notifyObserver,
                                        (__bridge CFStringRef)name, NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
    }
}

@implementation AxsYinCameraController

+ (void)axs_yincamera_install {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        @autoreleasepool {
            BOOL isSB = axs_yincamera_isSpringBoardProc();
            BOOL isDaemon = axs_yincamera_isDaemonProc();

            // 分段容错：任一段失败只丢该段功能（@catch 吞掉异常），绝不影响宿主进程启动。
            @try {
                [AxsYinCameraConfig axs_yincamera_shared];
                axs_yincamera_installNotifications();
            } @catch (__unused NSException *e) {}

            if (isSB) {
                axs_yincamera_gestureLog(@"[boot] 摄隐 SpringBoard 手势模块加载 pid=%d proc=%@",
                                         getpid(), axs_yincamera_processName());
                // 跨进程状态文件基线：仅在文件不存在时写一个明确的“未录像”，保证守护进程
                // 启动后能读到 video=0（而非文件缺失），并放开 0666 权限供各守护进程读取。
                // 只在缺失时创建，绝不覆盖已有真实录像状态（此时 SB 刚启动，不可能在录像）。
                @try {
                    NSFileManager *fm = [NSFileManager defaultManager];
                    if (![fm fileExistsAtPath:AxsYinCameraStatePath]) {
                        NSDictionary *baseline = @{
                            AxsYinCameraStateVideo: @NO,
                            AxsYinCameraStateVideoOwner: @(0),
                        };
                        [baseline writeToFile:AxsYinCameraStatePath atomically:YES];
                        chmod(AxsYinCameraStatePath.fileSystemRepresentation, 0666);
                    }
                } @catch (__unused NSException *e) {}

                @try { axs_yincamera_installVolumeHooks(); }
                @catch (__unused NSException *e) {}
                // 录像时隐藏状态栏绿点/橙点与控制中心相机/麦克风提示（内部自带类延迟加载重试）。
                @try { [[AxsYinCameraIndicatorHook axs_yincamera_shared] axs_yincamera_install]; }
                @catch (__unused NSException *e) {}
            } else if (isDaemon) {
                @try { [[AxsYinCameraDaemonHook axs_yincamera_shared] axs_yincamera_install]; }
                @catch (__unused NSException *e) {}
            }
        }
    });
}

@end
