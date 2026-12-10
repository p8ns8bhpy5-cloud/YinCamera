#import "AxsYinCameraController.h"
#import "AxsYinCameraConfig.h"
#import "AxsYinCameraPreferences.h"
#import "AxsYinCameraRecorder.h"
#import "AxsYinCameraGestureHandler.h"
#import "AxsYinCameraTrace.h"
#import "AxsYinCameraCommon.h"
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <string.h>

// =============================================================================
//  进程角色
//
//  采集引擎（AVCaptureSession 拍照/录像）、音量键 hook、FigCapture 后台保活
//  主逻辑都运行在 SpringBoard 进程：这是 SneakyCam 已验证路线（状态栏相机指示
//  显示 SpringBoard 使用相机），也是 NathanLR + ElleKit 确定会注入的进程。
//  mediaserverd / Celestial / cameracaptured / replayd 若被注入，只额外安装
//  FigCapture 补丁作为双保险，不运行采集，避免双进程竞争录像。
// =============================================================================
static BOOL axs_yincamera_isSpringBoard(void) {
    return NSClassFromString(@"SpringBoard") != nil;
}

// =============================================================================
//  相机策略补丁（机制 1:1 对标 SneakySupport / Jamf 公开研究，代码原创）
//
//  原理：客户端进程（SpringBoard）切后台/锁屏时，Celestial 私有类
//  FigCaptureClientSessionMonitor 会通过 _updateClientStateCondition:newValue:
//  把“进入后台”的状态上报给 mediaserverd，相机服务据此撤销相机（表现为
//  reason=1 VideoDeviceNotAvailableInBackground、startRunning 静默失败）。
//  吞掉该上报并把 hasBackgroundCameraAccess 强置为 YES，即可阻止撤销。
//
//  iOS17 上具体类名有变体（SessionMonitor / MonitorClient /
//  ApplicationStateMonitorClient 等），因此不写死类名，改为扫描进程内全部
//  FigCaptureClient* 类，凡实现目标方法的一律挂接；私有类惰性加载，故可反复
//  调用、逐点幂等、命中后跳过。
// =============================================================================

static BOOL axs_yincamera_policyFirstSwallowLogged = NO;
static BOOL axs_yincamera_policyHit[2] = {NO, NO};  // [0]=状态上报吞掉 [1]=后台权限强 YES
static int  axs_yincamera_policyRetryCount = 0;

static void axs_yincamera_forceLoadFrameworks(void) {
    NSArray<NSString *> *paths = @[
        @"/System/Library/PrivateFrameworks/Celestial.framework",
        @"/System/Library/Frameworks/ReplayKit.framework",
    ];
    for (NSString *path in paths) {
        NSBundle *bundle = [NSBundle bundleWithPath:path];
        if (!bundle) {
            axs_yincamera_log(@"[patch] 框架路径不存在: %@", path);
            continue;
        }
        NSError *error = nil;
        if (![bundle loadAndReturnError:&error]) {
            // 已加载会返回失败，属正常；仅记录真实错误。
            if (error && error.code != NSFileNoSuchFileError) {
                axs_yincamera_log(@"[patch] 框架 %@ 加载: %@（已加载则忽略）",
                    bundle.bundlePath.lastPathComponent, error.localizedDescription);
            }
        } else {
            axs_yincamera_log(@"[patch] 已强制加载 %@", bundle.bundlePath.lastPathComponent);
        }
    }
}

// 吞掉客户端状态上报：相机服务器从此不知晓本进程的前后台变化。
static void axs_yincamera_policySwallow(id self, SEL _cmd, id condition, id newValue) {
    if (!axs_yincamera_policyFirstSwallowLogged) {
        axs_yincamera_policyFirstSwallowLogged = YES;
        axs_yincamera_log(@"[patch] 已拦截客户端状态上报 class=%@ condition=%@ newValue=%@",
            NSStringFromClass([self class]), condition, newValue);
    }
    // 不调用原实现——这正是绕过后台撤销的机制本体。
}

// 强制声明“拥有后台相机权限”。
static BOOL axs_yincamera_policyHasBgAccess(id self, SEL _cmd) {
    return YES;
}

void axs_yincamera_installPolicyPatch(void) {
    // 仅在 SpringBoard 安装（采集进程）；守护进程注入不确定，避免在 mediaserverd
    // 内做不必要的 hook 而影响系统媒体服务稳定性。
    if (!axs_yincamera_isSpringBoard()) return;
    // 总开关关闭时不安装（Recorder 每次 startRunning 也会调用，这里兜底）。
    BOOL enabled = [axs_yincamera_readPreferences()[@"enabled"] boolValue];
    if (!enabled) return;

    static dispatch_once_t loadOnce;
    dispatch_once(&loadOnce, ^{
        axs_yincamera_forceLoadFrameworks();
    });

    if (axs_yincamera_policyHit[0] && axs_yincamera_policyHit[1]) return;
    axs_yincamera_policyRetryCount++;

    unsigned int count = 0;
    Class *classes = objc_copyClassList(&count);
    if (!classes) return;

    SEL condSel = sel_registerName("_updateClientStateCondition:newValue:");
    SEL bgSel   = sel_registerName("hasBackgroundCameraAccess");
    NSMutableArray<NSString *> *seen = [NSMutableArray array];

    for (unsigned int i = 0; i < count; i++) {
        const char *name = class_getName(classes[i]);
        if (!strstr(name, "FigCaptureClient")) continue;
        [seen addObject:[NSString stringWithUTF8String:name]];

        if (!axs_yincamera_policyHit[0]) {
            Method m = class_getInstanceMethod(classes[i], condSel);
            if (m) {
                method_setImplementation(m, (IMP)axs_yincamera_policySwallow);
                axs_yincamera_policyHit[0] = YES;
                axs_yincamera_log(@"[patch] ✔ %@ -> _updateClientStateCondition:newValue: 已吞掉",
                    [NSString stringWithUTF8String:name]);
            }
        }
        if (!axs_yincamera_policyHit[1]) {
            Method m = class_getInstanceMethod(classes[i], bgSel);
            if (m) {
                method_setImplementation(m, (IMP)axs_yincamera_policyHasBgAccess);
                axs_yincamera_policyHit[1] = YES;
                axs_yincamera_log(@"[patch] ✔ %@ -> hasBackgroundCameraAccess 强 YES",
                    [NSString stringWithUTF8String:name]);
            }
        }
    }
    free(classes);

    axs_yincamera_log(@"[patch] 第 %d 次扫描：FigCaptureClient*=[%@] 状态上报=%d 后台权限=%d",
        axs_yincamera_policyRetryCount,
        seen.count ? [seen componentsJoinedByString:@", "] : @"（空）",
        (int)axs_yincamera_policyHit[0], (int)axs_yincamera_policyHit[1]);
}

// =============================================================================
//  AVCaptureSession stopRunning 防断流（纯运行时 swizzle，不依赖 substrate）
//
//  仅当被调用的 session 是本引擎持有的会话、且正在录像/临时拍照、且配置允许
//  锁屏保活时才拦截；其它 session（系统相机等）一律放行。本引擎主动 teardown
//  时会置 tearingDown，此时放行，保证能正常停止。
// =============================================================================
static IMP axs_yincamera_origStopRunningIMP = NULL;

static void axs_yincamera_stopRunningBridge(id self, SEL _cmd) {
    AxsYinCameraRecorder *recorder = [AxsYinCameraRecorder axs_yincamera_sharedRecorder];
    @try {
        if ([recorder axs_yincamera_shouldBlockStopRunningForSession:(AVCaptureSession *)self]) {
            axs_yincamera_log(@"[hook] 拦截本引擎 session 的 stopRunning（锁屏/后台保活）");
            return;
        }
    } @catch (__unused NSException *e) {
    }
    if (axs_yincamera_origStopRunningIMP) {
        ((void (*)(id, SEL))axs_yincamera_origStopRunningIMP)(self, _cmd);
    }
}

static void axs_yincamera_installStopRunningHook(void) {
    if (!axs_yincamera_isSpringBoard()) return;
    Class cls = [AVCaptureSession class];
    Method method = class_getInstanceMethod(cls, @selector(stopRunning));
    if (!method) {
        axs_yincamera_log(@"[hook] 未找到 AVCaptureSession stopRunning");
        return;
    }
    axs_yincamera_origStopRunningIMP = method_setImplementation(method,
        (IMP)axs_yincamera_stopRunningBridge);
    axs_yincamera_log(@"[hook] AVCaptureSession stopRunning 已挂接");
}

// =============================================================================
//  音量键 hook（两套候选，命中率优先；GestureHandler 内做时间窗去重）
//
//  主点：SneakyCam 验证过的 SBVolumeHardwareButtonActions
//        volumeIncrease/DecreasePressDownWithModifiers:
//  兜底：SpringBoard 类上的一组历史候选 selector（iOS 版本差异）。
//  两套都先调用原实现，保留系统正常音量调节，再通知手势状态机。
// =============================================================================

#pragma mark - 主点 SBVolumeHardwareButtonActions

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

// selector -> 方向（0=上，1=下），仅收录“按下”事件（双击判定只看按下）。
// 只收录带一个参数的 selector，保证 bridge 的 (id,SEL,id) 签名与原 IMP 完全一致；
// 无参的 volumeUp/volumeDown 历史 selector 不收录（主点 SBVolumeHardwareButtonActions 已覆盖）。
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

static BOOL axs_yincamera_volumeHooksInstalled(void) {
    return axs_yincamera_volumeHookInstalled;
}

static void axs_yincamera_installVolumeHooks(void) {
    if (axs_yincamera_volumeHookInstalled) return;  // 幂等：只装一次
    if (!axs_yincamera_isSpringBoard()) return;

    // 直接读偏好文件最新值，避免通知到达早于 Config 快照重载的竞态。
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

// =============================================================================
//  Darwin 通知：面板按钮 / 音量键 / 外部命令的跨进程触发通道
// =============================================================================
static void axs_yincamera_notifyObserver(CFNotificationCenterRef center, void *observer,
                                           CFStringRef name, const void *object, CFDictionaryRef info) {
    NSString *note = (__bridge NSString *)name;
    BOOL isSB = axs_yincamera_isSpringBoard();

    // 心跳应答：每个收到 ping 的进程都留痕，用于确认守护进程是否被注入。
    if ([note isEqualToString:AxsYinCameraNotifyPing]) {
        axs_yincamera_log(@"[pong] 进程 %@ 在线（角色=%@）",
            axs_yincamera_procTag(), isSB ? @"SpringBoard" : @"守护进程");
        return;
    }

    // 诊断只在 SpringBoard 跑（采集引擎在 SB）。
    if ([note isEqualToString:AxsYinCameraNotifyDiagnose]) {
        if (!isSB) return;
        [[AxsYinCameraRecorder axs_yincamera_sharedRecorder] axs_yincamera_runDiagnostics];
        return;
    }

    // 配置变更：SB 补装音量键 / 策略补丁（面板打开总开关后无需注销即可生效）。
    if ([note isEqualToString:AxsYinCameraPreferencesChanged]) {
        if (!isSB) return;
        if (!axs_yincamera_volumeHooksInstalled()) {
            @try { axs_yincamera_installVolumeHooks(); }
            @catch (NSException *e) { axs_yincamera_log(@"[hook] 补装音量键异常: %@", e.reason); }
        }
        @try { axs_yincamera_installPolicyPatch(); }
        @catch (NSException *e) { axs_yincamera_log(@"[patch] 补装异常: %@", e.reason); }
        return;
    }

    // 采集触发：拍照 / 录像统一只在 SpringBoard 执行。
    BOOL isPhoto = [note isEqualToString:AxsYinCameraNotifyCapturePhoto];
    BOOL isVideo = [note isEqualToString:AxsYinCameraNotifyToggleVideo] ||
                   [note isEqualToString:AxsYinCameraNotifyStartVideo] ||
                   [note isEqualToString:AxsYinCameraNotifyStopVideo];
    if (isPhoto || isVideo) {
        if (!isSB) {
            axs_yincamera_log(@"[notify] 守护进程收到 %@，采集统一由 SpringBoard 执行，忽略", note);
            return;
        }
        // 直接读偏好文件最新值：面板是“先原子写文件、再发 Darwin 通知”，
        // 收到通知时文件必已落盘，避免 Config 快照异步 reload 造成
        // “刚打开总开关立刻点测试却没反应”的竞态。
        BOOL enabled = [axs_yincamera_readPreferences()[@"enabled"] boolValue];
        if (!enabled) {
            axs_yincamera_log(@"[notify] 总开关关闭，忽略 %@", note);
            return;
        }
        // 强制刷新 Config 快照，保证 Recorder 内部读到最新的拍照/录像/静音等开关。
        [[AxsYinCameraConfig axs_yincamera_shared] axs_yincamera_reload];
        @try { axs_yincamera_installPolicyPatch(); }
        @catch (NSException *e) { axs_yincamera_log(@"[patch] 触发前补装异常: %@", e.reason); }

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
            // 分段容错：任一段失败只丢该段功能并写日志，绝不影响 SpringBoard 启动。
            @try {
                [AxsYinCameraConfig axs_yincamera_shared];
                axs_yincamera_installNotifications();
            } @catch (NSException *e) {
                axs_yincamera_log(@"[install] 通知注册段异常: %@", e.reason);
            }
            @try {
                axs_yincamera_installStopRunningHook();
            } @catch (NSException *e) {
                axs_yincamera_log(@"[install] stopRunning 挂接段异常: %@", e.reason);
            }
            @try {
                axs_yincamera_installPolicyPatch();
            } @catch (NSException *e) {
                axs_yincamera_log(@"[install] 策略补丁段异常: %@", e.reason);
            }
            @try {
                axs_yincamera_installVolumeHooks();
            } @catch (NSException *e) {
                axs_yincamera_log(@"[install] 音量键挂接段异常: %@", e.reason);
            }

            axs_yincamera_log(@"[install] 隐相机已注入 %@",
                axs_yincamera_isSpringBoard() ? @"SpringBoard（采集执行进程）" : @"守护进程（仅保活补丁）");

            // postinst 标记：确认 dpkg 是否执行过安装脚本（重启过 SpringBoard/守护进程）。
            NSDictionary *pm = [NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/YinCamera.postinst"];
            if (pm) {
                axs_yincamera_log(@"[install] postinst 标记存在（安装脚本执行过）");
            } else {
                axs_yincamera_log(@"[install] ⚠ postinst 标记不存在——若刚安装，请注销桌面或重启手机后再测试");
            }
        }
    });
}

@end
