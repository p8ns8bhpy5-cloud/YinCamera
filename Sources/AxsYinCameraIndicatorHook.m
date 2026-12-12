#import "AxsYinCameraIndicatorHook.h"
#import "AxsYinCameraConfig.h"
#import "AxsYinCameraRecorder.h"
#import "AxsYinCameraTrace.h"
#import <objc/runtime.h>

// =============================================================================
//  录像时隐藏系统隐私指示器（iOS14+ 绿点=摄像头 / 橙点=麦克风）
//
//  iOS17 链路（依据 MTACS/iOS-17-Runtime-Headers 与 17.6.1 反汇编核对）：
//    SBSensorActivityDataProvider（核心数据源，SpringBoard）
//        ├─> SBRecordingIndicatorManager（状态机：缓存归因集合、决定显隐）
//        │      └─ _setIndicatorVisible:atLocation:
//        │             ├─ 独立窗/灵动岛：SBRecordingIndicatorViewController
//        │             └─ 状态栏：STUIStatusBarSensorActivityView（内部 portal
//        │                        投影 SBRecordingIndicatorViewController 的视图）
//        └─> SBControlCenterController → CCUISensorActivityDataProvider
//                                          （控制中心顶部“相机/麦克风”列表的纯 UI 容器）
//
//  【v5.10.6 重要修正】
//  v5.10.5 曾 hook SBSensorActivityDataProvider 的 getter 与 Manager 的
//  setIndicatorVisible: 等状态方法。实测会污染 Manager 内部缓存的“上一次活跃
//  集合”（a1[14]），导致 activityDidChange 的 isEqualToSet: 判定失效、状态机
//  停滞：录像结束后再开相机绿点不恢复、关开关也不恢复，respring 后又因系统
//  状态服务器残留归因而常亮。
//
//  本版改为【只在最终视觉层干预，绝不碰数据源与状态机】：
//    1) SBRecordingIndicatorViewController.updateIndicatorVisibility:
//       （系统自己在控制中心弹出时也是调它隐藏圆点，属安全视觉入口）
//    2) STUIStatusBarSensorActivityView / _UIStatusBarSensorActivityView 的
//       setHidden:（状态栏独立渲染路径兜底；用 class_addMethod 安全覆盖，
//       避免方法继承自 UIView 时 method_setImplementation 误改全局 UIView）
//    3) CCUISensorActivityDataProvider 的两个 getter（纯 UI 数据容器，不参与
//       系统状态机，只影响控制中心顶部列表）
//
//  所有 hook 仅在“开关开启 且 正在录像”时把视觉结果强制为隐藏，其余时刻原样
//  透传；系统状态机（数据源、Manager ivar、归因缓存）完全不被修改，因此录像
//  结束 / 关闭开关后下一次相机状态变化即可自然恢复，无需 respring。
//
//  纯 runtime method_setImplementation / class_addMethod，不引用 MSHookMessageEx、
//  不链接 substrate。所有安装与回调均 @try 容错，任何异常都退化为“不隐藏”。
// =============================================================================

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

#pragma mark - bridge

// 纯 UI 数据容器 getter：录像中把控制中心列表的活跃集合/最近对象替换为空。
// 仅用于 CCUISensorActivityDataProvider（不碰 SBSensorActivityDataProvider）。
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

// “可见性”语义 setter（updateIndicatorVisibility:）：参数 visible，录像中强制 NO。
static void axs_yincamera_indicatorVisibleBridge(id self, SEL _cmd, BOOL visible) {
    axs_yincamera_indicatorNoteHit([NSString stringWithFormat:@"%@.%@",
                                    NSStringFromClass(object_getClass(self)),
                                    NSStringFromSelector(_cmd)]);
    IMP orig = axs_yincamera_lookupIndicatorOrig(self, _cmd);
    if (axs_yincamera_indicatorSuppressed()) visible = NO;
    if (orig) ((void (*)(id, SEL, BOOL))orig)(self, _cmd, visible);
}

// “隐藏”语义 setter（UIView setHidden:）：参数 hidden，录像中强制 YES。
static void axs_yincamera_indicatorHiddenBridge(id self, SEL _cmd, BOOL hidden) {
    axs_yincamera_indicatorNoteHit([NSString stringWithFormat:@"%@.%@",
                                    NSStringFromClass(object_getClass(self)),
                                    NSStringFromSelector(_cmd)]);
    IMP orig = axs_yincamera_lookupIndicatorOrig(self, _cmd);
    if (axs_yincamera_indicatorSuppressed()) hidden = YES;
    if (orig) ((void (*)(id, SEL, BOOL))orig)(self, _cmd, hidden);
}

#pragma mark - 目标清单与安装

typedef NS_ENUM(NSInteger, AxsIndicatorHookKind) {
    AxsIndicatorHookObjectGetter = 0,  // 返回空集合/nil
    AxsIndicatorHookVisible = 1,        // visible 参数，强制 NO
    AxsIndicatorHookHidden = 2,         // hidden 参数，强制 YES
};

static NSArray<NSDictionary *> *axs_yincamera_indicatorTargets(void) {
    static NSArray *targets;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        targets = @[
            // 1) 圆点视图（独立窗 / 状态栏 portal / 灵动岛 portal 共用的最终渲染入口）
            @{@"cls": @"SBRecordingIndicatorViewController",
              @"sel": @"updateIndicatorVisibility:", @"kind": @(AxsIndicatorHookVisible)},
            @{@"cls": @"SBRecordingIndicatorViewController",
              @"sel": @"updateIndicatorVisibilityWithFastFadeAnimation:", @"kind": @(AxsIndicatorHookVisible)},

            // 2) 状态栏传感器圆点容器（SystemStatusUI，iOS17 新状态栏）。
            //    setHidden: 继承自 UIView，安装时用 class_addMethod 安全覆盖，避免改全局 UIView。
            @{@"cls": @"STUIStatusBarSensorActivityView",
              @"sel": @"setHidden:", @"kind": @(AxsIndicatorHookHidden)},
            //    旧 UIKit 状态栏路径兜底（类存在才挂）。
            @{@"cls": @"_UIStatusBarSensorActivityView",
              @"sel": @"setHidden:", @"kind": @(AxsIndicatorHookHidden)},

            // 3) 控制中心顶部“相机/麦克风”列表的纯 UI 数据容器（ControlCenterUI.framework）
            @{@"cls": @"CCUISensorActivityDataProvider",
              @"sel": @"activeSensorActivityData", @"kind": @(AxsIndicatorHookObjectGetter)},
            @{@"cls": @"CCUISensorActivityDataProvider",
              @"sel": @"mostRecentSensorActivityData", @"kind": @(AxsIndicatorHookObjectGetter)},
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
        IMP bridge = (kind == AxsIndicatorHookObjectGetter)
            ? (IMP)axs_yincamera_indicatorObjectGetterBridge
            : (kind == AxsIndicatorHookVisible)
                ? (IMP)axs_yincamera_indicatorVisibleBridge
                : (IMP)axs_yincamera_indicatorHiddenBridge;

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

@implementation AxsYinCameraIndicatorHook

+ (instancetype)axs_yincamera_shared {
    static AxsYinCameraIndicatorHook *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ instance = [[self alloc] init]; });
    return instance;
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
    });
}

@end
