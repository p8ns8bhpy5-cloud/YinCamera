#import "AxsYinCameraIndicatorHook.h"
#import "AxsYinCameraConfig.h"
#import "AxsYinCameraRecorder.h"
#import "AxsYinCameraTrace.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <os/lock.h>

// =============================================================================
//  录像时隐藏系统隐私指示器（iOS14+ 绿点=摄像头 / 橙点=麦克风）
//
//  iOS17 链路（依据 MTACS/iOS-17-Runtime-Headers 核对）：
//    SBSensorActivityDataProvider（数据源，SpringBoard）
//        ├─> SBRecordingIndicatorManager（状态机：缓存归因集合、决定显隐）
//        │      ├─ _setIndicatorVisible:atLocation:
//        │      └─ 持有 3 个 SBRecordingIndicatorViewController：
//        │             _recordingIndicatorViewController（独立窗）
//        │             _recordingIndicatorViewControllerSystemAperturePortal（灵动岛）
//        │             _recordingIndicatorViewControllerUIKitStatusBarPortal（状态栏 portal）
//        └─> SBControlCenterController → CCUISensorActivityDataProvider
//                                          （控制中心顶部“相机/麦克风”列表）
//
//  主动隐藏（v5.10.8 起严格收敛，只走系统正规入口）：
//    从已捕获 Manager 强持有的 3 个 VC ivar 取 VC（生命周期由 Manager 保证、
//    经 isKindOfClass 校验），在主线程调用系统自己的 updateIndicatorVisibility:NO，
//    并延迟 0.2/0.6/1.2/2.0s 重复以覆盖 VC 延迟创建。
//    不递归视图树、不直接读写任何私有视图对象的 hidden/alpha、不做关联对象还原。
//    录像停止也不主动调 YES：系统状态机在采集停止后自然驱动显隐，被动 hook 在
//    suppressed=NO 时对所有入口完全透传。
//
//  被动兜底（纯透传/强制 NO，不碰 ivar）：
//    hook VC 全部显隐入口（公开 + 私有 spring 动画）+ 状态栏容器 setHidden:
//    + 控制中心数据 getter，录像期间系统任何重新显示都被强制改回隐藏。
//
//  Manager 的 init / activityDidChange / _setIndicatorVisible:atLocation: 三个 hook
//  仅用于捕获 Manager 实例（主动隐藏收集 VC 的数据来源）：先调原 IMP 再捕获，
//  不改任何参数/返回值/ivar。v5.10.10 起移除纯诊断状态读取与日志。
//
//  绝不 hook SBSensorActivityDataProvider 的 getter 返回空集合、不修改 Manager
//  状态方法的参数或 ivar，避免污染系统状态机。
//
//  纯 runtime method_setImplementation / class_addMethod，不引用
//  MSHookMessageEx、不链接 substrate。所有安装与回调均 @try 容错，任何异常
//  都退化为“不隐藏 / 透传”，绝不影响 SpringBoard。
// =============================================================================

#pragma mark - 类名 / ivar 常量

static NSString *const kAxsClsIndicatorVC = @"SBRecordingIndicatorViewController";
static NSString *const kAxsClsStatusBarSensorViewST = @"STUIStatusBarSensorActivityView";
static NSString *const kAxsClsStatusBarSensorViewUI = @"_UIStatusBarSensorActivityView";
static NSString *const kAxsClsManager = @"SBRecordingIndicatorManager";
static NSString *const kAxsClsCCProvider = @"CCUISensorActivityDataProvider";

// Manager 持有的 3 个指示器 VC ivar（iOS17 头文件确认，运行时动态查找，缺失跳过）。
static NSArray<NSString *> *axs_yincamera_managerVCIvars(void) {
    static NSArray *arr;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        arr = @[
            @"_recordingIndicatorViewController",
            @"_recordingIndicatorViewControllerSystemAperturePortal",
            @"_recordingIndicatorViewControllerUIKitStatusBarPortal",
        ];
    });
    return arr;
}

#pragma mark - 抑制判定（开关 + 录像状态）

static BOOL axs_yincamera_indicatorSuppressed(void) {
    @try {
        // 面板开关，默认开启（这是“隐录”的核心诉求）。Config 监听 Darwin 通知自动 reload。
        BOOL enabled = [[AxsYinCameraConfig axs_yincamera_shared]
            axs_yincamera_boolForKey:@"hidePrivacyIndicator" defaultValue:YES];
        if (enabled) {
            // Recorder 单例 init 只建串行队列/通知，不启动相机，hook 回调里读取安全。
            return [[AxsYinCameraRecorder axs_yincamera_sharedRecorder]
                axs_yincamera_isVideoRecording];
        }
    } @catch (__unused NSException *e) {
        // 任何异常都不抑制，避免误伤系统指示器。
    }
    return NO;
}

#pragma mark - 原 IMP 表（沿继承链查找，兼容父类 hook）

static NSMutableDictionary<NSString *, NSValue *> *axs_yincamera_indicatorOrigMap(void) {
    static NSMutableDictionary *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ map = [NSMutableDictionary dictionary]; });
    return map;
}

// 热路径快速 orig 表：key = Class 指针 + SEL 指针，安装时同步写入，bridge 零字符串直查。
static NSMutableDictionary<NSString *, NSValue *> *g_axs_indicatorFastMap = nil;
static os_unfair_lock g_axs_indicatorFastLock = OS_UNFAIR_LOCK_INIT;

static NSString *axs_yincamera_indicatorFastKey(Class cls, SEL sel) {
    return [NSString stringWithFormat:@"%p|%p", (void *)cls, (void *)sel];
}

static void axs_yincamera_indicatorFastSet(Class cls, SEL sel, IMP orig) {
    if (!cls || !sel || !orig) return;
    NSString *key = axs_yincamera_indicatorFastKey(cls, sel);
    os_unfair_lock_lock(&g_axs_indicatorFastLock);
    if (!g_axs_indicatorFastMap) g_axs_indicatorFastMap = [NSMutableDictionary dictionary];
    g_axs_indicatorFastMap[key] = [NSValue valueWithPointer:orig];
    os_unfair_lock_unlock(&g_axs_indicatorFastLock);
}

static IMP axs_yincamera_indicatorFastLookup(Class cls, SEL sel) {
    os_unfair_lock_lock(&g_axs_indicatorFastLock);
    IMP found = NULL;
    while (cls) {
        NSValue *v = g_axs_indicatorFastMap[axs_yincamera_indicatorFastKey(cls, sel)];
        if (v) { found = (IMP)v.pointerValue; break; }
        cls = class_getSuperclass(cls);
    }
    os_unfair_lock_unlock(&g_axs_indicatorFastLock);
    return found;
}

static IMP axs_yincamera_lookupIndicatorOrig(id self, SEL _cmd) {
    Class cls = object_getClass(self);
    // 省电：优先走 Class/SEL 指针快速表（无字符串拼接），未命中再回退字符串表。
    IMP fast = axs_yincamera_indicatorFastLookup(cls, _cmd);
    if (fast) return fast;

    NSString *selName = NSStringFromSelector(_cmd);
    @synchronized (axs_yincamera_indicatorOrigMap()) {
        while (cls) {
            NSString *key = [NSString stringWithFormat:@"%@|%@", NSStringFromClass(cls), selName];
            NSValue *value = axs_yincamera_indicatorOrigMap()[key];
            if (value) return (IMP)value.pointerValue;
            cls = class_getSuperclass(cls);
        }
    }
    return NULL;
}

#pragma mark - Manager 实例捕获（weak，不延长生命周期）

// 捕获到的 SBRecordingIndicatorManager 实例（weak，不延长其生命周期）。
static NSHashTable *axs_yincamera_managerSet(void) {
    static NSHashTable *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ set = [NSHashTable weakObjectsHashTable]; });
    return set;
}

static void axs_yincamera_captureManager(id mgr) {
    if (!mgr) return;
    @try {
        Class mgrCls = NSClassFromString(kAxsClsManager);
        if (mgrCls && [mgr isKindOfClass:mgrCls]) {
            @synchronized (axs_yincamera_managerSet()) {
                [axs_yincamera_managerSet() addObject:mgr];
            }
        }
    } @catch (__unused NSException *e) {}
}

#pragma mark - 主动控制：仅收集 Manager 持有的指示器 VC（v5.10.8 安全收敛）

// 收集当前所有指示器 VC。
// 唯一来源：已捕获 Manager 强持有的 3 个 VC ivar。Manager 是指示器状态机、
// 长生命周期，VC 由其强持有；这里再做 isKindOfClass 校验，杜绝野指针/错类。
// 【不要】在此遍历 window 视图树或 nextResponder/subviews（v5.10.7 崩溃源）。
static void axs_yincamera_collectIndicatorVCs(NSMutableArray **outVCs) {
    NSMutableArray *vcs = [NSMutableArray array];
    Class vcCls = NSClassFromString(kAxsClsIndicatorVC);
    @try {
        for (id mgr in axs_yincamera_managerSet().allObjects) {
            Class mgrCls = object_getClass(mgr);
            for (NSString *ivarName in axs_yincamera_managerVCIvars()) {
                Ivar iv = class_getInstanceVariable(mgrCls, ivarName.UTF8String);
                if (!iv) continue;
                id vc = object_getIvar(mgr, iv);  // 对象 ivar，Manager 强持有，安全
                if (vc && vcCls && [vc isKindOfClass:vcCls] && ![vcs containsObject:vc]) {
                    [vcs addObject:vc];
                }
            }
        }
    } @catch (__unused NSException *e) {}
    if (outVCs) *outVCs = vcs;
}

#pragma mark - 主动应用（仅调用系统正规显隐入口）

// 必须在主线程调用；内部自动切主线程。
// 只对 Manager 持有的有效 VC 调用系统自己的 updateIndicatorVisibility:NO，
// 不直接改任何视图 hidden/alpha、不做关联对象还原。系统方法内部会正确处理
// 动画与 portal 投影，避免与系统布局/动画冲突导致的硬崩溃。
static void axs_yincamera_applyIndicatorHidden(BOOL hidden) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            axs_yincamera_applyIndicatorHidden(hidden);
        });
        return;
    }

    BOOL suppressed = axs_yincamera_indicatorSuppressed();
    if (hidden && !suppressed) return;  // 状态已翻转，无需再隐藏

    NSMutableArray *vcs = nil;
    axs_yincamera_collectIndicatorVCs(&vcs);

    if (hidden) {
        for (id vc in vcs) {
            @try {
                if ([vc respondsToSelector:@selector(updateIndicatorVisibility:)]) {
                    ((void (*)(id, SEL, BOOL))objc_msgSend)(
                        vc, @selector(updateIndicatorVisibility:), NO);
                }
            } @catch (__unused NSException *e) {}
        }
    }
    // hidden==NO（录像停止）：不主动调用 YES、不还原视图。
    // 系统状态机在采集停止后自然驱动显隐；主动强制 YES 反而可能在“相机 App 已切后台、
    // 无真实活动”时把残留绿点重新点亮。
}

// 录像状态翻转后的主动应用 + 延迟兜底（覆盖指示器 VC 延迟创建/Manager 延迟捕获）。
static void axs_yincamera_handleRecordingStateChange(BOOL recording) {
    if (!recording) return;  // 停止录像不主动恢复，交给系统原生状态链路
    axs_yincamera_applyIndicatorHidden(YES);
    for (NSNumber *delay in @[@0.2, @0.6, @1.2, @2.0]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                      dispatch_get_main_queue(), ^{
            @try {
                if (axs_yincamera_indicatorSuppressed()) {
                    axs_yincamera_applyIndicatorHidden(YES);
                }
            } @catch (__unused NSException *e) {}
        });
    }
}

#pragma mark - bridge：对象 getter（控制中心数据容器）

static id axs_yincamera_indicatorObjectGetterBridge(id self, SEL _cmd) {
    IMP orig = axs_yincamera_lookupIndicatorOrig(self, _cmd);
    id real = orig ? ((id (*)(id, SEL))orig)(self, _cmd) : nil;
    if (axs_yincamera_indicatorSuppressed()) {
        NSString *sel = NSStringFromSelector(_cmd);
        if ([sel containsString:@"mostRecent"]) return nil;
        return [NSSet set];
    }
    return real;
}

#pragma mark - bridge：可见性 setter（VC 显隐入口，bool 参数）

static void axs_yincamera_indicatorVisibleBridge(id self, SEL _cmd, BOOL visible) {
    if (axs_yincamera_indicatorSuppressed()) visible = NO;
    IMP orig = axs_yincamera_lookupIndicatorOrig(self, _cmd);
    if (orig) {
        ((void (*)(id, SEL, BOOL))orig)(self, _cmd, visible);
    }
}

#pragma mark - bridge：UIView setHidden:（状态栏容器）

static void axs_yincamera_indicatorHiddenBridge(id self, SEL _cmd, BOOL hidden) {
    if (axs_yincamera_indicatorSuppressed()) hidden = YES;
    IMP orig = axs_yincamera_lookupIndicatorOrig(self, _cmd);
    if (orig) {
        ((void (*)(id, SEL, BOOL))orig)(self, _cmd, hidden);
    }
}

#pragma mark - bridge：Manager 实例捕获（init / 数据源更新 / 显隐决策）

// -[SBRecordingIndicatorManager initWithWindowScene:]
// 标准 init hook 写法：self = orig(...) 由 ARC 正确处理 init 的 +1 所有权。
static id axs_yincamera_managerInitBridge(id self, SEL _cmd, id scene) {
    IMP orig = axs_yincamera_lookupIndicatorOrig(self, _cmd);
    if (orig) {
        self = ((id (*)(id, SEL, id))orig)(self, _cmd, scene);
    }
    axs_yincamera_captureManager(self);
    return self;
}

// -[SBRecordingIndicatorManager activityDidChangeForSensorActivityDataProvider:]
static void axs_yincamera_managerActivityBridge(id self, SEL _cmd, id provider) {
    IMP orig = axs_yincamera_lookupIndicatorOrig(self, _cmd);
    if (orig) {
        ((void (*)(id, SEL, id))orig)(self, _cmd, provider);
    }
    @try {
        axs_yincamera_captureManager(self);
    } @catch (__unused NSException *e) {}
}

// -[SBRecordingIndicatorManager _setIndicatorVisible:atLocation:]
static void axs_yincamera_managerSetVisibleBridge(id self, SEL _cmd, BOOL visible, NSUInteger location) {
    IMP orig = axs_yincamera_lookupIndicatorOrig(self, _cmd);
    if (orig) {
        ((void (*)(id, SEL, BOOL, NSUInteger))orig)(self, _cmd, visible, location);
    }
    @try {
        axs_yincamera_captureManager(self);
    } @catch (__unused NSException *e) {}
}

#pragma mark - 目标清单与安装

typedef NS_ENUM(NSInteger, AxsIndicatorHookKind) {
    AxsIndicatorHookObjectGetter = 0,  // 返回空集合/nil
    AxsIndicatorHookVisible = 1,      // bool visible 参数，强制 NO
    AxsIndicatorHookHidden = 2,        // bool hidden 参数，强制 YES
    AxsIndicatorHookManagerInit = 3,   // Manager init，捕获实例
    AxsIndicatorHookManagerActivity = 4, // Manager 数据源更新，补捕获实例
    AxsIndicatorHookManagerSetVisible = 5, // Manager 显隐决策，补捕获实例
};

static NSArray<NSDictionary *> *axs_yincamera_indicatorTargets(void) {
    static NSArray *targets;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        targets = @[
            // 1) 圆点视图 VC 的全部显隐入口（公开 + 私有 spring 动画）。
            @{@"cls": kAxsClsIndicatorVC,
              @"sel": @"updateIndicatorVisibility:", @"kind": @(AxsIndicatorHookVisible)},
            @{@"cls": kAxsClsIndicatorVC,
              @"sel": @"updateIndicatorVisibilityWithFastFadeAnimation:", @"kind": @(AxsIndicatorHookVisible)},
            @{@"cls": kAxsClsIndicatorVC,
              @"sel": @"_updateIndicatorVisibilityWithSpringAnimation:", @"kind": @(AxsIndicatorHookVisible)},

            // 2) 状态栏传感器圆点容器（SystemStatusUI / UIKitCore 双路径）。
            //    setHidden: 继承自 UIView，安装时用 class_addMethod 安全覆盖，避免改全局 UIView。
            @{@"cls": kAxsClsStatusBarSensorViewST,
              @"sel": @"setHidden:", @"kind": @(AxsIndicatorHookHidden)},
            @{@"cls": kAxsClsStatusBarSensorViewUI,
              @"sel": @"setHidden:", @"kind": @(AxsIndicatorHookHidden)},

            // 3) 控制中心顶部“相机/麦克风”列表的纯 UI 数据容器。
            @{@"cls": kAxsClsCCProvider,
              @"sel": @"activeSensorActivityData", @"kind": @(AxsIndicatorHookObjectGetter)},
            @{@"cls": kAxsClsCCProvider,
              @"sel": @"mostRecentSensorActivityData", @"kind": @(AxsIndicatorHookObjectGetter)},

            // 4) Manager 三个入口：先调原 IMP，再捕获实例（主动隐藏收集 VC 的来源），不改状态。
            @{@"cls": kAxsClsManager,
              @"sel": @"initWithWindowScene:", @"kind": @(AxsIndicatorHookManagerInit)},
            @{@"cls": kAxsClsManager,
              @"sel": @"activityDidChangeForSensorActivityDataProvider:", @"kind": @(AxsIndicatorHookManagerActivity)},
            @{@"cls": kAxsClsManager,
              @"sel": @"_setIndicatorVisible:atLocation:", @"kind": @(AxsIndicatorHookManagerSetVisible)},
        ];
    });
    return targets;
}

// 安全安装单个方法：
//  - 若方法由本类实现：保存原 IMP 后 method_setImplementation 替换；
//  - 若方法继承自父类（如 UIView setHidden:）：先 class_addMethod 在本类添加
//    override（bridge），原 IMP 取父类实现，绝不 method_setImplementation 父类
//    共享 Method（否则会污染所有 UIView 实例）。
static BOOL axs_yincamera_hookIndicatorOne(Class cls, SEL sel, AxsIndicatorHookKind kind) {
    if (!cls || !sel) return NO;
    Method method = class_getInstanceMethod(cls, sel);
    if (!method) return NO;

    NSString *key = [NSString stringWithFormat:@"%@|%@", NSStringFromClass(cls), NSStringFromSelector(sel)];
    NSMutableDictionary *map = axs_yincamera_indicatorOrigMap();
    @synchronized (map) {
        if (map[key]) return YES;  // 已安装

        IMP origIMP = method_getImplementation(method);
        IMP bridge = NULL;
        switch (kind) {
            case AxsIndicatorHookObjectGetter:
                bridge = (IMP)axs_yincamera_indicatorObjectGetterBridge; break;
            case AxsIndicatorHookVisible:
                bridge = (IMP)axs_yincamera_indicatorVisibleBridge; break;
            case AxsIndicatorHookHidden:
                bridge = (IMP)axs_yincamera_indicatorHiddenBridge; break;
            case AxsIndicatorHookManagerInit:
                bridge = (IMP)axs_yincamera_managerInitBridge; break;
            case AxsIndicatorHookManagerActivity:
                bridge = (IMP)axs_yincamera_managerActivityBridge; break;
            case AxsIndicatorHookManagerSetVisible:
                bridge = (IMP)axs_yincamera_managerSetVisibleBridge; break;
        }
        if (!bridge) return NO;

        BOOL added = class_addMethod(cls, sel, bridge, method_getTypeEncoding(method));
        if (!added) {
            // 本类已实现该方法，直接替换其 IMP。
            method_setImplementation(method, bridge);
        }
        // added=YES 时 class_addMethod 已在本类写入 bridge，origIMP 仍是父类实现。
        map[key] = [NSValue valueWithPointer:origIMP];
        // 同步写热路径快速表（Class/SEL 指针 key），bridge 内零字符串直查。
        axs_yincamera_indicatorFastSet(cls, sel, origIMP);
    }
    return YES;
}

// 返回仍需重试的“类尚未加载”条目数；类已存在但方法缺失的条目直接跳过。
static NSUInteger axs_yincamera_attemptIndicatorInstall(void) {
    NSUInteger retryable = 0;
    for (NSDictionary *t in axs_yincamera_indicatorTargets()) {
        Class cls = NSClassFromString(t[@"cls"]);
        SEL sel = NSSelectorFromString(t[@"sel"]);
        if (!cls) {
            retryable++;  // framework 可能延迟加载，稍后重试
            continue;
        }
        if (!class_getInstanceMethod(cls, sel)) continue;  // 类存在但方法缺失，跳过
        axs_yincamera_hookIndicatorOne(cls, sel, (AxsIndicatorHookKind)[t[@"kind"] integerValue]);
    }
    return retryable;
}

#pragma mark - KVO：监听录像状态翻转，主动触发隐藏

@interface AxsYinCameraIndicatorHook ()
@property (nonatomic, assign) BOOL axs_yincamera_kvoInstalled;
@end

@implementation AxsYinCameraIndicatorHook

+ (instancetype)axs_yincamera_shared {
    static AxsYinCameraIndicatorHook *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ instance = [[self alloc] init]; });
    return instance;
}

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change
                       context:(void *)context {
    if ([keyPath isEqualToString:@"axs_yincamera_isVideoRecording"]) {
        id newValue = change[NSKeyValueChangeNewKey];
        BOOL recording = [newValue respondsToSelector:@selector(boolValue)]
            ? [newValue boolValue] : NO;
        axs_yincamera_handleRecordingStateChange(recording);
    } else {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
    }
}

- (void)axs_yincamera_installKVO {
    if (self.axs_yincamera_kvoInstalled) return;
    self.axs_yincamera_kvoInstalled = YES;
    @try {
        AxsYinCameraRecorder *recorder = [AxsYinCameraRecorder axs_yincamera_sharedRecorder];
        [recorder addObserver:self
                    forKeyPath:@"axs_yincamera_isVideoRecording"
                       options:NSKeyValueObservingOptionNew
                       context:NULL];
        // 安装时若已在录像（极端时序），立即补一次主动隐藏。
        if (recorder.axs_yincamera_isVideoRecording) {
            dispatch_async(dispatch_get_main_queue(), ^{
                axs_yincamera_handleRecordingStateChange(YES);
            });
        }
    } @catch (__unused NSException *e) {}
}

- (void)axs_yincamera_install {
    if (!axs_yincamera_isSpringBoardProc()) return;

    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // 后台队列重试：SpringBoard.framework / ControlCenterUI.framework /
        // SystemStatusUI.framework 理论上在延迟 8s 安装时已加载，重试仅为覆盖极端延迟。
        // 省电：梯度退避（0.5/1/2/4/8s），类全部就绪（retryable==0）立即停止，
        // 避免固定 2s×12 次在启动早期反复 NSClassFromString/class_getInstanceMethod。
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            static const NSTimeInterval delays[] = {0.5, 1.0, 2.0, 4.0, 8.0};
            for (NSUInteger i = 0; i < sizeof(delays)/sizeof(delays[0]); i++) {
                @autoreleasepool {
                    NSUInteger retryable = 0;
                    @try {
                        retryable = axs_yincamera_attemptIndicatorInstall();
                    } @catch (__unused NSException *e) {}
                    if (retryable == 0) return;  // 目标类均已处理，无需再等
                }
                [NSThread sleepForTimeInterval:delays[i]];
            }
        });

        // KVO 与类加载无关，立即安装（Recorder 单例 init 不启动相机，安全）。
        [self axs_yincamera_installKVO];
    });
}

@end
