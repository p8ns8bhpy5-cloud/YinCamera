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

static IMP axs_yincamera_origIncreaseIMP = NULL;
static IMP axs_yincamera_origDecreaseIMP = NULL;

static void axs_yincamera_increaseBridge(id self, SEL _cmd, id modifiers) {
    if (axs_yincamera_origIncreaseIMP) {
        @try {
            ((void (*)(id, SEL, id))axs_yincamera_origIncreaseIMP)(self, _cmd, modifiers);
        } @catch (__unused NSException *e) {}
    }
    @try {
        [[AxsYinCameraGestureHandler axs_yincamera_sharedHandler] axs_yincamera_pressVolumeUp];
    } @catch (__unused NSException *e) {}
}

static void axs_yincamera_decreaseBridge(id self, SEL _cmd, id modifiers) {
    if (axs_yincamera_origDecreaseIMP) {
        @try {
            ((void (*)(id, SEL, id))axs_yincamera_origDecreaseIMP)(self, _cmd, modifiers);
        } @catch (__unused NSException *e) {}
    }
    @try {
        [[AxsYinCameraGestureHandler axs_yincamera_sharedHandler] axs_yincamera_pressVolumeDown];
    } @catch (__unused NSException *e) {}
}

static void axs_yincamera_installHardwareButtonHooks(void) {
    Class cls = NSClassFromString(@"SBVolumeHardwareButtonActions");
    if (!cls) {
        axs_yincamera_log(@"[hook] 未找到 SBVolumeHardwareButtonActions，依赖候选表兜底");
        return;
    }
    Method inc = class_getInstanceMethod(cls, @selector(volumeIncreasePressDownWithModifiers:));
    if (inc) {
        axs_yincamera_origIncreaseIMP = method_getImplementation(inc);
        method_setImplementation(inc, (IMP)axs_yincamera_increaseBridge);
        axs_yincamera_log(@"[hook] SBVolumeHardwareButtonActions 上键已挂接");
    } else {
        axs_yincamera_log(@"[hook] 未找到 volumeIncreasePressDownWithModifiers:");
    }
    Method dec = class_getInstanceMethod(cls, @selector(volumeDecreasePressDownWithModifiers:));
    if (dec) {
        axs_yincamera_origDecreaseIMP = method_getImplementation(dec);
        method_setImplementation(dec, (IMP)axs_yincamera_decreaseBridge);
        axs_yincamera_log(@"[hook] SBVolumeHardwareButtonActions 下键已挂接");
    } else {
        axs_yincamera_log(@"[hook] 未找到 volumeDecreasePressDownWithModifiers:");
    }
}

#pragma mark - 兜底 SpringBoard 候选 selector

static NSMutableDictionary<NSString *, NSValue *> *axs_yincamera_origImpMap(void) {
    static NSMutableDictionary *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ map = [NSMutableDictionary dictionary]; });
    return map;
}

// 只收录带一个参数的 selector，保证 bridge (id,SEL,id) 签名与原 IMP 一致。
static NSDictionary<NSString *, NSNumber *> *axs_yincamera_volumeCandidates(void) {
    return @{
        @"volumeUpButtonPressed:":  @0,
        @"volumeUpButtonDown:":     @0,
        @"handleVolumeUp:":          @0,
        @"volumeDownButtonPressed:":@1,
        @"volumeDownButtonDown:":    @1,
        @"handleVolumeDown:":        @1,
    };
}

static void axs_yincamera_candidateBridge(id self, SEL _cmd, id arg) {
    NSString *name = NSStringFromSelector(_cmd);
    NSValue *impValue = axs_yincamera_origImpMap()[name];
    if (impValue) {
        IMP orig = impValue.pointerValue;
        @try {
            ((void (*)(id, SEL, id))orig)(self, _cmd, arg);
        } @catch (__unused NSException *e) {}
    }
    NSNumber *direction = axs_yincamera_volumeCandidates()[name];
    if (!direction) return;
    @try {
        if (direction.integerValue == 0) {
            [[AxsYinCameraGestureHandler axs_yincamera_sharedHandler] axs_yincamera_pressVolumeUp];
        } else {
            [[AxsYinCameraGestureHandler axs_yincamera_sharedHandler] axs_yincamera_pressVolumeDown];
        }
    } @catch (__unused NSException *e) {}
}

static BOOL axs_yincamera_candidateHooksInstalled = NO;

static void axs_yincamera_installCandidateHooks(void) {
    if (axs_yincamera_candidateHooksInstalled) return;
    Class springBoard = NSClassFromString(@"SpringBoard");
    if (!springBoard) {
        axs_yincamera_log(@"[hook] 未找到 SpringBoard 类，跳过候选音量键");
        return;
    }

    NSDictionary *candidates = axs_yincamera_volumeCandidates();
    NSMutableArray<NSString *> *hit = [NSMutableArray array];
    NSMutableArray<NSString *> *miss = [NSMutableArray array];

    [candidates enumerateKeysAndObjectsUsingBlock:^(NSString *selName, NSNumber *dir, BOOL *stop) {
        SEL sel = NSSelectorFromString(selName);
        Method method = class_getInstanceMethod(springBoard, sel);
        if (!method) {
            [miss addObject:selName];
            return;
        }
        IMP orig = method_getImplementation(method);
        axs_yincamera_origImpMap()[selName] = [NSValue valueWithPointer:orig];
        method_setImplementation(method, (IMP)axs_yincamera_candidateBridge);
        [hit addObject:selName];
    }];

    axs_yincamera_candidateHooksInstalled = YES;
    axs_yincamera_log(@"[hook] 候选音量键命中: %@", hit);
    if (miss.count) axs_yincamera_log(@"[hook] 候选音量键未命中: %@", miss);
}

#pragma mark - 音量键总安装（受总开关控制，幂等）

static BOOL axs_yincamera_volumeHookInstalled = NO;

static void axs_yincamera_installVolumeHooks(void) {
    if (axs_yincamera_volumeHookInstalled) return;
    if (!axs_yincamera_isSpringBoardProc()) return;

    BOOL enabled = [axs_yincamera_readPreferences()[@"enabled"] boolValue];
    if (!enabled) {
        axs_yincamera_log(@"[hook] 总开关未开启，暂不安装音量键 hook");
        return;
    }

    @try { axs_yincamera_installHardwareButtonHooks(); }
    @catch (NSException *e) { axs_yincamera_log(@"[hook] 主点音量键异常: %@", e.reason); }
    @try { axs_yincamera_installCandidateHooks(); }
    @catch (NSException *e) { axs_yincamera_log(@"[hook] 候选音量键异常: %@", e.reason); }

    axs_yincamera_volumeHookInstalled = YES;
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
