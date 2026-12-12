#import "AxsYinCameraIndicatorHook.h"
#import "AxsYinCameraConfig.h"
#import "AxsYinCameraRecorder.h"
#import "AxsYinCameraTrace.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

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
//        │             每个 VC 持有 _indicatorView / _indicatorContainerView，
//        │             状态栏 STUIStatusBarSensorActivityView / _UIStatusBarSensorActivityView
//        │             内部用 _UIPortalView 投影这些 VC 的源视图。
//        └─> SBControlCenterController → CCUISensorActivityDataProvider
//                                          （控制中心顶部“相机/麦克风”列表）
//
//  【v5.10.8 崩溃修复：主动控制严格收敛，只走系统正规入口】
//  v5.10.7 曾在 KVO 触发后：①递归遍历整个 connectedScenes/windows 视图树
//  （nextResponder + subviews）；②用 object_getIvar 直接读写 VC 的
//  _indicatorView/_indicatorContainerView 并强制 hidden=YES/alpha=0。
//  真机在“先打开过系统相机 App（切后台残留 portal 视图）→ 长按插件录像”时，
//  于第一条 VC 的 updateIndicatorVisibility:NO 正常返回之后、dump 之前触发
//  EXC_BAD_ACCESS（@try 只能捕获 NSException，抓不住野指针/非法内存访问），
//  SpringBoard 直接 respring（日志最后一行停在 VC显隐 原始=0 抑制=1 最终=0）。
//
//  v5.10.8 起主动隐藏只做一件安全的事：
//    从已捕获 Manager 强持有的 3 个 VC ivar 取 VC（生命周期由 Manager 保证、
//    经 isKindOfClass 校验），在主线程调用系统自己的 updateIndicatorVisibility:NO，
//    并延迟 0.2/0.6/1.2/2.0s 重复以覆盖 VC 延迟创建。
//  不再递归视图树、不直接读写任何私有视图对象的 hidden/alpha、不做关联对象还原。
//  恢复（录像停止）也不主动调 YES：本版从未直接改视图，无需还原；系统状态机在
//  采集停止后自然驱动显隐，被动 hook 在 suppressed=NO 时对所有入口完全透传。
//
//  【被动兜底（保留，纯透传/强制 NO，不碰 ivar）】
//  hook VC 全部显隐入口（公开 + 私有 spring 动画）+ 状态栏容器 setHidden:
//  + 控制中心数据 getter，录像期间系统任何重新显示都被强制改回隐藏。
//
//  【诊断（保留，只读）】
//  纯观察 hook Manager 的 init / activityDidChange /
//  _setIndicatorVisible:atLocation:（先调原 IMP 再只读记录，绝不改参数/返回值/ivar），
//  用于定位“相机 App 切后台绿点不消失”是状态机未更新还是视觉层未执行。
//
//  【绝不重蹈 v5.10.5 污染状态机的覆辙】
//  不 hook SBSensorActivityDataProvider 的 getter 返回空集合，不修改 Manager
//  状态方法的参数或 ivar；Manager 观察 hook 先调原 IMP 再只读记录。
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
    static BOOL s_lastSuppressed = NO;
    BOOL now = NO;
    @try {
        // 面板开关，默认开启（这是“隐录”的核心诉求）。Config 监听 Darwin 通知自动 reload。
        BOOL enabled = [[AxsYinCameraConfig axs_yincamera_shared]
            axs_yincamera_boolForKey:@"hidePrivacyIndicator" defaultValue:YES];
        if (enabled) {
            // Recorder 单例 init 只建串行队列/通知，不启动相机，hook 回调里读取安全。
            now = [[AxsYinCameraRecorder axs_yincamera_sharedRecorder]
                axs_yincamera_isVideoRecording];
        }
    } @catch (__unused NSException *e) {
        now = NO;  // 任何异常都不抑制，避免误伤系统指示器
    }

    if (now != s_lastSuppressed) {
        s_lastSuppressed = now;
        axs_yincamera_log(now
            ? @"[indicator] 录像中：隐藏状态栏绿点/橙点及控制中心相机/麦克风提示"
            : @"[indicator] 录像结束：恢复系统隐私指示器显示");
    }
    return now;
}

#pragma mark - 原 IMP 表（沿继承链查找，兼容父类 hook）

static NSMutableDictionary<NSString *, NSValue *> *axs_yincamera_indicatorOrigMap(void) {
    static NSMutableDictionary *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ map = [NSMutableDictionary dictionary]; });
    return map;
}

static IMP axs_yincamera_lookupIndicatorOrig(id self, SEL _cmd) {
    Class cls = object_getClass(self);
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

// 每个 hook 首次被实际调用时记录一次，便于真机日志确认命中的渲染路径（不刷屏）。
static NSMutableSet<NSString *> *axs_yincamera_indicatorHitOnce(void) {
    static NSMutableSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ set = [NSMutableSet set]; });
    return set;
}

static void axs_yincamera_indicatorNoteHit(NSString *tag) {
    @synchronized (axs_yincamera_indicatorHitOnce()) {
        if ([axs_yincamera_indicatorHitOnce() containsObject:tag]) return;
        [axs_yincamera_indicatorHitOnce() addObject:tag];
    }
    axs_yincamera_log(@"[indicator] 运行时首次命中 %@（suppressed=%d）",
                      tag, axs_yincamera_indicatorSuppressed());
}

#pragma mark - Manager 实例捕获（weak，纯观察）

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

// 安全读取基本类型 ivar（如 unsigned long long _indicatorState）。
// 不能用 object_getIvar：它按对象 id 返回，会把整数位模式当指针；改用 ivar offset 直读。
static unsigned long long axs_yincamera_readUllIvar(id obj, NSString *ivarName) {
    @try {
        Ivar iv = class_getInstanceVariable(object_getClass(obj), ivarName.UTF8String);
        if (!iv) return 0;
        const char *base = (const char *)(__bridge void *)obj;
        return *(const unsigned long long *)(base + ivar_getOffset(iv));
    } @catch (__unused NSException *e) {
        return 0;
    }
}

#pragma mark - 诊断 dump（只读类名/状态，不碰视图对象属性）

// 只读描述 VC 列表（类名 + _indicatorState），不碰视图对象属性。
static NSString *axs_yincamera_indicatorVCsDescription(NSArray *vcs) {
    @try {
        NSMutableArray *desc = [NSMutableArray array];
        for (id vc in vcs) {
            unsigned long long state = axs_yincamera_readUllIvar(vc, @"_indicatorState");
            [desc addObject:[NSString stringWithFormat:@"%@(state=%llu)",
                             NSStringFromClass(object_getClass(vc)), state]];
        }
        return desc.count ? [desc componentsJoinedByString:@"; "] : @"无";
    } @catch (__unused NSException *e) {
        return @"读取失败";
    }
}

#pragma mark - Manager 状态只读诊断

// 安全调用 Manager 的 bool getter（isIndicatorVisible / isIndicatorVisibleAtStatusBarLocation）。
static BOOL axs_yincamera_managerBoolGetter(id mgr, SEL sel) {
    @try {
        if (mgr && [mgr respondsToSelector:sel]) {
            return ((BOOL (*)(id, SEL))objc_msgSend)(mgr, sel);
        }
    } @catch (__unused NSException *e) {}
    return NO;
}

// 只读描述 Manager 状态机缓存（活跃归因数 / 可见性），用于区分“系统仍认为相机活跃”
// （数据源/守护进程未释放）与“状态机已清空但视觉层未隐藏”。
static NSString *axs_yincamera_managersDescription(void) {
    @try {
        NSMutableArray *desc = [NSMutableArray array];
        for (id mgr in axs_yincamera_managerSet().allObjects) {
            NSUInteger activeCount = 0;
            Ivar iv = class_getInstanceVariable(object_getClass(mgr),
                                                "_activeCameraAndMicrophoneActivityAttributions");
            NSSet *set = iv ? object_getIvar(mgr, iv) : nil;
            if ([set isKindOfClass:[NSSet class]]) activeCount = set.count;
            BOOL vis = axs_yincamera_managerBoolGetter(mgr, @selector(isIndicatorVisible));
            BOOL visStatus = axs_yincamera_managerBoolGetter(mgr,
                                                             @selector(isIndicatorVisibleAtStatusBarLocation));
            [desc addObject:[NSString stringWithFormat:@"活跃归因=%lu 可见=%d 状态栏可见=%d",
                             (unsigned long)activeCount, vis, visStatus]];
        }
        return desc.count ? [desc componentsJoinedByString:@"; "] : nil;
    } @catch (__unused NSException *e) {
        return nil;
    }
}

#pragma mark - 主动应用（仅调用系统正规显隐入口，v5.10.8；v5.10.9 日志降噪）

// 一次录像会“立即 + 4 次延迟兜底”重复 apply，VC/Manager 状态通常不变。
// 以下状态仅用于日志去重：系统调用每次都照常执行，降噪只影响输出，不影响隐藏。
static NSHashTable *axs_yincamera_loggedIndicatorVCs(void) {
    static NSHashTable *table;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        table = [NSHashTable weakObjectsHashTable];  // 不持有 VC，避免影响系统对象生命周期
    });
    return table;
}
static NSString *axs_yincamera_lastApplySignature = nil;
static CFAbsoluteTime axs_yincamera_lastApplyLogTime = 0;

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
        NSHashTable *loggedVCs = axs_yincamera_loggedIndicatorVCs();
        for (id vc in vcs) {
            @try {
                if ([vc respondsToSelector:@selector(updateIndicatorVisibility:)]) {
                    // 调用前留痕：每个 VC 在本次录像会话首次调用时打印一次，
                    // 若系统方法内部硬崩溃，最后一行仍可定位到具体类；延迟兜底不重复刷屏。
                    if (![loggedVCs containsObject:vc]) {
                        [loggedVCs addObject:vc];
                        axs_yincamera_log(@"[indicator] 主动调用 %@ updateIndicatorVisibility:NO",
                                          NSStringFromClass(object_getClass(vc)));
                    }
                    ((void (*)(id, SEL, BOOL))objc_msgSend)(
                        vc, @selector(updateIndicatorVisibility:), NO);
                }
            } @catch (NSException *e) {
                axs_yincamera_log(@"[indicator] 主动隐藏 VC 异常: %@", e.reason);
            }
        }

        // 状态签名去重：仅首次 / 状态变化 / 距上次输出超过 3 秒时打印完整诊断。
        NSString *vcDesc = axs_yincamera_indicatorVCsDescription(vcs);
        NSString *mgrDesc = axs_yincamera_managersDescription();
        NSString *signature = [NSString stringWithFormat:@"VC[%@] MGR[%@]", vcDesc, mgrDesc];
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        BOOL changed = axs_yincamera_lastApplySignature == nil ||
                       ![axs_yincamera_lastApplySignature isEqualToString:signature];
        BOOL stale = (now - axs_yincamera_lastApplyLogTime) > 3.0;
        if (changed || stale) {
            axs_yincamera_lastApplySignature = signature;
            axs_yincamera_lastApplyLogTime = now;
            axs_yincamera_log(@"[indicator] 主动隐藏 VC：%lu 个 [%@]",
                              (unsigned long)vcs.count, vcDesc);
            if (mgrDesc.length) {
                axs_yincamera_log(@"[indicator] 主动隐藏时 Manager[隐藏]: %@", mgrDesc);
            }
        }
    }
    // hidden==NO（录像停止）：不主动调用 YES、不还原视图。
    // 本版从未直接修改视图，无需还原；系统状态机在采集停止后自然驱动显隐，
    // 被动 hook 在 suppressed=NO 时对所有入口完全透传，系统后续的 YES 会正常显示。
    // 主动强制 YES 反而可能在“相机 App 已切后台、无真实活动”时把残留绿点重新点亮。
}

// 录像状态翻转后的主动应用 + 延迟兜底（覆盖指示器 VC 延迟创建/Manager 延迟捕获）。
static void axs_yincamera_handleRecordingStateChange(BOOL recording) {
    if (recording) {
        // 新录像会话：重置调用留痕与日志去重，保证首次 apply 输出完整诊断。
        [axs_yincamera_loggedIndicatorVCs() removeAllObjects];
        axs_yincamera_lastApplySignature = nil;
        axs_yincamera_lastApplyLogTime = 0;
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
    } else {
        // 停止录像：不主动恢复视觉，交给系统原生状态链路（见 apply 注释）。
        axs_yincamera_log(@"[indicator] 录像状态翻转：已停止，等待系统状态机刷新指示器");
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
    axs_yincamera_indicatorNoteHit([NSString stringWithFormat:@"%@.%@",
                                    NSStringFromClass(object_getClass(self)),
                                    NSStringFromSelector(_cmd)]);
    BOOL originalVisible = visible;
    BOOL suppressed = axs_yincamera_indicatorSuppressed();
    if (suppressed) visible = NO;
    IMP orig = axs_yincamera_lookupIndicatorOrig(self, _cmd);
    if (orig) {
        ((void (*)(id, SEL, BOOL))orig)(self, _cmd, visible);
    }
    // 诊断：记录具体 VC 类名、系统本来想设置的值与最终值，定位相机后台/首次录像时序。
    axs_yincamera_log(@"[indicator] VC显隐 %@.%@ 原始=%d 抑制=%d 最终=%d",
                      NSStringFromClass(object_getClass(self)),
                      NSStringFromSelector(_cmd), originalVisible, suppressed, visible);
}

#pragma mark - bridge：UIView setHidden:（状态栏容器）

static void axs_yincamera_indicatorHiddenBridge(id self, SEL _cmd, BOOL hidden) {
    axs_yincamera_indicatorNoteHit([NSString stringWithFormat:@"%@.%@",
                                    NSStringFromClass(object_getClass(self)),
                                    NSStringFromSelector(_cmd)]);
    BOOL originalHidden = hidden;
    BOOL suppressed = axs_yincamera_indicatorSuppressed();
    if (suppressed) hidden = YES;
    IMP orig = axs_yincamera_lookupIndicatorOrig(self, _cmd);
    if (orig) {
        ((void (*)(id, SEL, BOOL))orig)(self, _cmd, hidden);
    }
    if (originalHidden != hidden) {
        axs_yincamera_log(@"[indicator] 容器setHidden %@ 原始=%d 最终=%d",
                          NSStringFromClass(object_getClass(self)), originalHidden, hidden);
    }
}

#pragma mark - bridge：Manager 纯观察（init 捕获 / 数据源更新 / 显隐决策）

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
        NSUInteger activeCount = 0;
        Ivar iv = class_getInstanceVariable(object_getClass(self),
                                            "_activeCameraAndMicrophoneActivityAttributions");
        NSSet *set = iv ? object_getIvar(self, iv) : nil;
        if ([set isKindOfClass:[NSSet class]]) activeCount = set.count;
        BOOL vis = axs_yincamera_managerBoolGetter(self, @selector(isIndicatorVisible));
        BOOL visStatus = axs_yincamera_managerBoolGetter(self,
                                                           @selector(isIndicatorVisibleAtStatusBarLocation));
        axs_yincamera_log(@"[indicator] Manager数据源更新：活跃归因=%lu 可见=%d 状态栏可见=%d",
                          (unsigned long)activeCount, vis, visStatus);
    } @catch (__unused NSException *e) {}
}

// -[SBRecordingIndicatorManager _setIndicatorVisible:atLocation:]（纯观察，不改参数）
static void axs_yincamera_managerSetVisibleBridge(id self, SEL _cmd, BOOL visible, NSUInteger location) {
    IMP orig = axs_yincamera_lookupIndicatorOrig(self, _cmd);
    if (orig) {
        ((void (*)(id, SEL, BOOL, NSUInteger))orig)(self, _cmd, visible, location);
    }
    @try {
        axs_yincamera_captureManager(self);
        BOOL vis = axs_yincamera_managerBoolGetter(self, @selector(isIndicatorVisible));
        BOOL visStatus = axs_yincamera_managerBoolGetter(self,
                                                         @selector(isIndicatorVisibleAtStatusBarLocation));
        axs_yincamera_log(@"[indicator] Manager决策显隐：入参visible=%d location=%lu → 缓存可见=%d 状态栏=%d",
                          visible, (unsigned long)location, vis, visStatus);
    } @catch (__unused NSException *e) {}
}

#pragma mark - 目标清单与安装

typedef NS_ENUM(NSInteger, AxsIndicatorHookKind) {
    AxsIndicatorHookObjectGetter = 0,  // 返回空集合/nil
    AxsIndicatorHookVisible = 1,      // bool visible 参数，强制 NO
    AxsIndicatorHookHidden = 2,        // bool hidden 参数，强制 YES
    AxsIndicatorHookManagerInit = 3,  // Manager init，捕获实例
    AxsIndicatorHookManagerActivity = 4, // Manager 数据源更新，纯观察
    AxsIndicatorHookManagerSetVisible = 5, // Manager 显隐决策，纯观察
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

            // 4) Manager 纯观察（捕获实例 + 诊断状态机决策，不修改任何状态）。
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
    }
    return YES;
}

// 已确认“类存在但方法不存在”的条目，只报告一次，不再重试。
static NSMutableSet<NSString *> *axs_yincamera_indicatorPermanentMiss(void) {
    static NSMutableSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ set = [NSMutableSet set]; });
    return set;
}

// 返回仍需重试的“类尚未加载”条目数。
static NSUInteger axs_yincamera_attemptIndicatorInstall(void) {
    NSUInteger retryable = 0;
    NSMutableArray<NSString *> *hit = [NSMutableArray array];
    NSMutableArray<NSString *> *miss = [NSMutableArray array];

    for (NSDictionary *t in axs_yincamera_indicatorTargets()) {
        NSString *clsName = t[@"cls"];
        NSString *selName = t[@"sel"];
        NSString *tag = [NSString stringWithFormat:@"%@.%@", clsName, selName];
        Class cls = NSClassFromString(clsName);
        SEL sel = NSSelectorFromString(selName);

        if (!cls) {
            retryable++;  // framework 可能延迟加载，稍后重试
            continue;
        }
        if (!class_getInstanceMethod(cls, sel)) {
            @synchronized (axs_yincamera_indicatorPermanentMiss()) {
                if (![axs_yincamera_indicatorPermanentMiss() containsObject:tag]) {
                    [axs_yincamera_indicatorPermanentMiss() addObject:tag];
                    [miss addObject:[NSString stringWithFormat:@"%@(方法不存在，跳过)", tag]];
                }
            }
            continue;
        }
        if (axs_yincamera_hookIndicatorOne(cls, sel, (AxsIndicatorHookKind)[t[@"kind"] integerValue])) {
            [hit addObject:tag];
        }
    }

    if (hit.count) axs_yincamera_log(@"[indicator] 已挂接 %lu 个: %@", (unsigned long)hit.count, hit);
    if (miss.count) axs_yincamera_log(@"[indicator] 未命中 %lu 个: %@", (unsigned long)miss.count, miss);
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
        axs_yincamera_log(@"[indicator] 已监听录像状态翻转（KVO）");
        // 安装时若已在录像（极端时序），立即补一次主动隐藏。
        if (recorder.axs_yincamera_isVideoRecording) {
            dispatch_async(dispatch_get_main_queue(), ^{
                axs_yincamera_handleRecordingStateChange(YES);
            });
        }
    } @catch (NSException *e) {
        axs_yincamera_log(@"[indicator] KVO 安装异常: %@", e.reason);
    }
}

- (void)axs_yincamera_install {
    if (!axs_yincamera_isSpringBoardProc()) return;

    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // 后台队列重试：SpringBoard.framework / ControlCenterUI.framework /
        // SystemStatusUI.framework 理论上在延迟 8s 安装时已加载，重试仅为覆盖极端延迟。
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            for (NSUInteger i = 0; i < 12; i++) {
                @autoreleasepool {
                    NSUInteger retryable = 0;
                    @try {
                        retryable = axs_yincamera_attemptIndicatorInstall();
                    } @catch (NSException *e) {
                        axs_yincamera_log(@"[indicator] 安装段异常: %@", e.reason);
                    }
                    if (retryable == 0) break;
                }
                [NSThread sleepForTimeInterval:2.0];
            }
            axs_yincamera_log(@"[indicator] 隐私指示器 hook 安装流程结束");
        });

        // KVO 与类加载无关，立即安装（Recorder 单例 init 不启动相机，安全）。
        [self axs_yincamera_installKVO];
    });
}

@end
