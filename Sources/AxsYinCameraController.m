#import "AxsYinCameraController.h"
#import "AxsYinCameraConfig.h"
#import "AxsYinCameraPreferences.h"
#import "AxsYinCameraRecorder.h"
#import "AxsYinCameraGestureHandler.h"
#import "AxsYinCameraDaemonHook.h"
#import "AxsYinCameraTrace.h"
#import "AxsYinCameraCommon.h"
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <string.h>

// =============================================================================
//  双进程架构（对标同机已验证的 SneakyCam / K2gecamen）
//
//  SpringBoard 进程（[SB]）：
//    - 音量键双击手势（SBVolumeHardwareButtonActions + 候选 selector）；
//    - AVCaptureSession 采集（拍照/录像，Recorder）；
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
// 事件分类（v5.6 新增长按，需要区分按下/抬起）：
//   上键：selector 含 Increase / volumeUp / UpButton；下键：含 Decrease / volumeDown / DownButton。
//   抬起：selector 含 PressUp / Released / ButtonUp / Up:（注意 PressDown 不含这些）。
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
        BOOL isRelease = [sel containsString:@"PressUp"] ||
                         [sel containsString:@"Released"] ||
                         [sel containsString:@"ButtonUp"] ||
                         [sel containsString:@"UpWith"] ||
                         [sel containsString:@"Release"] ||
                         [sel containsString:@"Up:"];
        AxsYinCameraGestureHandler *h = [AxsYinCameraGestureHandler axs_yincamera_sharedHandler];
        if (isRelease) {
            if (isUpKey) [h axs_yincamera_releaseVolumeUp];
            else [h axs_yincamera_releaseVolumeDown];
        } else {
            if (isUpKey) [h axs_yincamera_pressVolumeUp];
            else [h axs_yincamera_pressVolumeDown];
        }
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
        axs_yincamera_log(@"[hook] 总开关未开启，暂不安装音量键 hook");
        return;
    }

    NSMutableArray<NSString *> *hit = [NSMutableArray array];
    NSMutableArray<NSString *> *miss = [NSMutableArray array];

    // 1) iOS17 新硬件 API：SBVolumeHardwareButtonActions（带 modifiers 参数）。
    //    down 与 up 对称，up 用于长按“松开停止”（按住录像/连拍）。
    Class hw = NSClassFromString(@"SBVolumeHardwareButtonActions");
    if (hw) {
        if (axs_yincamera_hookVolumeMethod(hw, @selector(volumeIncreasePressDownWithModifiers:), YES))
            [hit addObject:@"SBVolumeHardwareButtonActions.volumeIncreasePressDownWithModifiers:"];
        else [miss addObject:@"SBVolumeHardwareButtonActions.volumeIncreasePressDownWithModifiers:"];
        if (axs_yincamera_hookVolumeMethod(hw, @selector(volumeDecreasePressDownWithModifiers:), YES))
            [hit addObject:@"SBVolumeHardwareButtonActions.volumeDecreasePressDownWithModifiers:"];
        else [miss addObject:@"SBVolumeHardwareButtonActions.volumeDecreasePressDownWithModifiers:"];
        // 抬起事件（长按结束）。
        if (axs_yincamera_hookVolumeMethod(hw, @selector(volumeIncreasePressUpWithModifiers:), YES))
            [hit addObject:@"SBVolumeHardwareButtonActions.volumeIncreasePressUpWithModifiers:"];
        else [miss addObject:@"SBVolumeHardwareButtonActions.volumeIncreasePressUpWithModifiers:"];
        if (axs_yincamera_hookVolumeMethod(hw, @selector(volumeDecreasePressUpWithModifiers:), YES))
            [hit addObject:@"SBVolumeHardwareButtonActions.volumeDecreasePressUpWithModifiers:"];
        else [miss addObject:@"SBVolumeHardwareButtonActions.volumeDecreasePressUpWithModifiers:"];
    } else {
        [miss addObject:@"SBVolumeHardwareButtonActions(类不存在)"];
    }

    // 2) 旧 API：SBVolumeControl / VolumeControl 的 increase/decreaseVolumePressed（无参）。
    //    这是 SneakyCam 真机验证可用的兜底路径，iOS17 上部分机型/场景仍走这里。
    //    同时尝试 released/up 变体，为长按提供抬起事件（不同 iOS 版本命名不同，动态探测）。
    NSArray<NSString *> *oldClasses = @[@"SBVolumeControl", @"VolumeControl"];
    NSArray<NSString *> *upSelectors = @[
        @"increaseVolumePressed", @"decreaseVolumePressed",
        @"increaseVolumeReleased", @"decreaseVolumeReleased",
        @"increaseVolumeUp", @"decreaseVolumeUp",
        @"volumeIncreaseButtonUp", @"volumeDecreaseButtonUp",
    ];
    for (NSString *clsName in oldClasses) {
        Class cls = NSClassFromString(clsName);
        if (!cls) { [miss addObject:[NSString stringWithFormat:@"%@(类不存在)", clsName]]; continue; }
        for (NSString *selName in upSelectors) {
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

    // 4) 运行时枚举音量相关类的全部实例方法：
    //    a) 打印方法清单到日志，便于在 iOS17 真机上确认“松开”事件的真实 selector；
    //    b) 对名字同时满足“音量方向 + 抬起语义”的方法动态 hook，尽量补上 pressUp。
    //    纯 down 驱动的单次型手势（录像开关/切摄像头/拍照）不依赖松开，这里只为
    //    videoHold/burst 等按住型动作提供“松开停止”。
    NSArray<NSString *> *dumpClasses = @[
        @"SBVolumeHardwareButtonActions", @"SBVolumeControl", @"VolumeControl",
        @"SBVolumeHardwareButton", @"SBHardwareButton", @"SBVolumeHardwareButtonController"
    ];
    for (NSString *clsName in dumpClasses) {
        Class cls = NSClassFromString(clsName);
        if (!cls) continue;
        unsigned int methodCount = 0;
        Method *methods = class_copyMethodList(cls, &methodCount);
        NSMutableArray<NSString *> *names = [NSMutableArray arrayWithCapacity:methodCount];
        for (unsigned int i = 0; i < methodCount; i++) {
            SEL sel = method_getName(methods[i]);
            NSString *selName = NSStringFromSelector(sel);
            [names addObject:selName];

            // 动态补 hook：仅当 selector 明显是“音量键 + 抬起/释放”时。
            BOOL volumeDir = [selName containsString:@"Volume"] ||
                             [selName containsString:@"Increase"] ||
                             [selName containsString:@"Decrease"] ||
                             [selName containsString:@"volumeUp"] ||
                             [selName containsString:@"volumeDown"];
            BOOL releaseSemantic = [selName containsString:@"PressUp"] ||
                                   [selName containsString:@"Released"] ||
                                   [selName containsString:@"ButtonUp"] ||
                                   [selName containsString:@"UpWith"] ||
                                   [selName containsString:@"Release"];
            if (volumeDir && releaseSemantic) {
                if (axs_yincamera_hookVolumeMethod(cls, sel, YES)) {
                    NSString *tag = [NSString stringWithFormat:@"%@.%@(动态松开)", clsName, selName];
                    if (![hit containsObject:tag]) [hit addObject:tag];
                }
            }
        }
        free(methods);
        if (names.count) {
            NSArray<NSString *> *sorted = [names sortedArrayUsingSelector:@selector(compare:)];
            axs_yincamera_log(@"[hook] %@ 实例方法(%lu): %@", clsName,
                              (unsigned long)sorted.count, sorted);
        }
    }

    axs_yincamera_volumeHookInstalled = YES;
    axs_yincamera_log(@"[hook] 音量键 hook 命中 %lu 个: %@", (unsigned long)hit.count, hit);
    if (miss.count) axs_yincamera_log(@"[hook] 音量键未命中 %lu 个: %@", (unsigned long)miss.count, miss);
}

#pragma mark - Darwin 通知：面板按钮 / 音量键 / 外部命令的跨进程通道

static void axs_yincamera_notifyObserver(CFNotificationCenterRef center, void *observer,
                                           CFStringRef name, const void *object, CFDictionaryRef info) {
    NSString *note = (__bridge NSString *)name;
    BOOL isSB = axs_yincamera_isSpringBoardProc();
    BOOL isDaemon = axs_yincamera_isDaemonProc();

    // 心跳：每个收到 ping 的进程都留痕。面板据此判断守护进程是否被注入。
    if ([note isEqualToString:AxsYinCameraNotifyPing]) {
        axs_yincamera_log(@"[pong] 进程 %@ 在线（角色=%@ pid=%d uid=%d）",
                          axs_yincamera_processName(),
                          isSB ? @"SpringBoard" : (isDaemon ? @"守护进程" : @"其它"),
                          (int)getpid(), (int)getuid());
        return;
    }

    // 诊断：SB 跑采集链路诊断，守护进程跑服务端 hook 诊断，两边都写日志。
    if ([note isEqualToString:AxsYinCameraNotifyDiagnose]) {
        if (isSB) {
            [[AxsYinCameraRecorder axs_yincamera_sharedRecorder] axs_yincamera_runDiagnostics];
        } else if (isDaemon) {
            [[AxsYinCameraDaemonHook axs_yincamera_shared] axs_yincamera_runDiagnostics];
        } else {
            axs_yincamera_log(@"[diag] 未知进程 %@ 收到诊断，忽略", axs_yincamera_processName());
        }
        return;
    }

    // 配置变更：SB 补装音量键；守护进程的 bridge 每次直接读偏好文件，无需重装。
    if ([note isEqualToString:AxsYinCameraPreferencesChanged]) {
        if (isSB && !axs_yincamera_volumeHookInstalled) {
            @try { axs_yincamera_installVolumeHooks(); }
            @catch (NSException *e) { axs_yincamera_log(@"[hook] 补装音量键异常: %@", e.reason); }
        }
        return;
    }

    // 采集前兜底：守护进程收到保活通知时立即补扫一次服务端 hook，
    // 覆盖 Celestial 类延迟加载导致重试尚未命中的情况。
    if ([note isEqualToString:AxsYinCameraNotifyEnsureHook]) {
        if (isDaemon) {
            @try { [[AxsYinCameraDaemonHook axs_yincamera_shared] axs_yincamera_rescan]; }
            @catch (NSException *e) { axs_yincamera_log(@"[MS-hook] 通知触发 rescan 异常: %@", e.reason); }
        }
        return;
    }

    // 采集触发：拍照 / 录像统一只在 SpringBoard 执行（采集引擎在 SB）。
    BOOL isPhoto = [note isEqualToString:AxsYinCameraNotifyCapturePhoto];
    BOOL isVideo = [note isEqualToString:AxsYinCameraNotifyToggleVideo] ||
                   [note isEqualToString:AxsYinCameraNotifyStartVideo] ||
                   [note isEqualToString:AxsYinCameraNotifyStopVideo];
    if (isPhoto || isVideo) {
        // 守护进程不采集，只在采集开始前补一次服务端 hook。
        if (isDaemon) {
            @try { [[AxsYinCameraDaemonHook axs_yincamera_shared] axs_yincamera_rescan]; }
            @catch (__unused NSException *e) {}
            return;
        }
        if (!isSB) return;

        // 直接读偏好文件最新值：面板“先原子写文件、再发通知”，收到时文件必已落盘。
        BOOL enabled = [axs_yincamera_readPreferences()[@"enabled"] boolValue];
        if (!enabled) {
            axs_yincamera_log(@"[notify] 总开关关闭，忽略 %@", note);
            return;
        }
        [[AxsYinCameraConfig axs_yincamera_shared] axs_yincamera_reload];

        AxsYinCameraRecorder *recorder = [AxsYinCameraRecorder axs_yincamera_sharedRecorder];
        if (isPhoto) {
            [recorder axs_yincamera_capturePhoto];
        } else if ([note isEqualToString:AxsYinCameraNotifyToggleVideo]) {
            [recorder axs_yincamera_toggleVideo];
        } else if ([note isEqualToString:AxsYinCameraNotifyStartVideo]) {
            [recorder axs_yincamera_startVideo];
        } else {
            [recorder axs_yincamera_stopVideo];
        }
        return;
    }
}

static void axs_yincamera_installNotifications(void) {
    CFNotificationCenterRef center = CFNotificationCenterGetDarwinNotifyCenter();
    NSArray<NSString *> *names = @[
        AxsYinCameraNotifyToggleVideo,
        AxsYinCameraNotifyStartVideo,
        AxsYinCameraNotifyStopVideo,
        AxsYinCameraNotifyCapturePhoto,
        AxsYinCameraNotifyDiagnose,
        AxsYinCameraNotifyPing,
        AxsYinCameraNotifyEnsureHook,
        AxsYinCameraPreferencesChanged,
    ];
    for (NSString *name in names) {
        CFNotificationCenterAddObserver(center, NULL, axs_yincamera_notifyObserver,
                                        (__bridge CFStringRef)name, NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
    }
    axs_yincamera_log(@"[notify] 已注册 %lu 个触发通知", (unsigned long)names.count);
}

@implementation AxsYinCameraController

+ (void)axs_yincamera_install {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        @autoreleasepool {
            BOOL isSB = axs_yincamera_isSpringBoardProc();
            BOOL isDaemon = axs_yincamera_isDaemonProc();

            // 分段容错：任一段失败只丢该段功能并写日志，绝不影响宿主进程启动。
            @try {
                [AxsYinCameraConfig axs_yincamera_shared];
                axs_yincamera_installNotifications();
            } @catch (NSException *e) {
                axs_yincamera_log(@"[install] 通知注册段异常: %@", e.reason);
            }

            if (isSB) {
                @try { axs_yincamera_installVolumeHooks(); }
                @catch (NSException *e) { axs_yincamera_log(@"[install] 音量键挂接段异常: %@", e.reason); }
                // 提前安装全局快门静音 hook（不依赖首次拍照），覆盖 iOS17 快门声播放类。
                @try { [AxsYinCameraRecorder axs_yincamera_installShutterSilence]; }
                @catch (NSException *e) { axs_yincamera_log(@"[install] 快门静音挂接段异常: %@", e.reason); }
                axs_yincamera_log(@"[install] 隐相机已注入 SpringBoard（采集 + 手势进程）");
            } else if (isDaemon) {
                @try { [[AxsYinCameraDaemonHook axs_yincamera_shared] axs_yincamera_install]; }
                @catch (NSException *e) { axs_yincamera_log(@"[install] 守护进程 hook 段异常: %@", e.reason); }
                axs_yincamera_log(@"[install] 隐相机已注入守护进程 %@（服务端保活）",
                                   axs_yincamera_processName());
            } else {
                axs_yincamera_log(@"[install] 隐相机注入未识别进程 %@（仅注册通知）",
                                  axs_yincamera_processName());
            }

            // postinst 标记：确认 dpkg 是否执行过安装脚本（重启过守护进程）。
            NSDictionary *pm = [NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/YinCamera.postinst"];
            if (pm) {
                axs_yincamera_log(@"[install] postinst 标记存在（安装脚本执行过）");
            } else {
                axs_yincamera_log(@"[install] ⚠ postinst 标记不存在——若刚安装，请重启手机并重新越狱（NathanLR）后再测试");
            }
        }
    });
}

@end
