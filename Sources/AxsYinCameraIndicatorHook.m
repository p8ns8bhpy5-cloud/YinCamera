#import "AxsYinCameraIndicatorHook.h"
#import "AxsYinCameraConfig.h"
#import "AxsYinCameraRecorder.h"
#import "AxsYinCameraTrace.h"
#import <objc/runtime.h>

// =============================================================================
//  录像时隐藏系统隐私指示器（iOS14+ 绿点=摄像头 / 橙点=麦克风）
//
//  iOS17 链路（依据 MTACS/iOS-17-Runtime-Headers 与 17.6.1 反汇编核对）：
//    SBSensorActivityDataProvider（数据源，SpringBoard）
//        ├─> SBRecordingIndicatorManager（状态栏/灵动岛/独立窗圆点）
//        │      └─ _setIndicatorVisible:atLocation: → SBRecordingIndicatorViewController
//        └─> SBControlCenterController → CCUISensorActivityDataProvider（控制中心顶部列表）
//
//  本模块三层防御，仅在“开关开启 且 正在录像”时干预，其余时刻原样透传：
//    1) 数据源 getter：录像中返回空集合/nil，从源头让圆点与控制中心列表都无数据；
//    2) CCUISensorActivityDataProvider getter：控制中心顶部“相机/麦克风”列表兜底；
//    3) SBRecordingIndicatorManager / ViewController 可见性方法：强制 NO，视觉兜底。
//
//  纯 runtime method_setImplementation，不引用 MSHookMessageEx、不链接 substrate。
//  所有 hook 安装与回调均 @try 容错，任何异常都退化为“不隐藏”，绝不影响 SpringBoard。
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

#pragma mark - bridge

// 对象 getter：录像中把“活跃传感器归因集合/最近归因对象”替换为空，不污染系统内部状态。
static id axs_yincamera_indicatorObjectGetterBridge(id self, SEL _cmd) {
    IMP orig = axs_yincamera_lookupIndicatorOrig(self, _cmd);
    id real = orig ? ((id (*)(id, SEL))orig)(self, _cmd) : nil;
    if (axs_yincamera_indicatorSuppressed()) {
        NSString *sel = NSStringFromSelector(_cmd);
        // “最近一个”是单个对象（SBSensorActivityAttribution / CCUISensorActivityData），返回 nil；
        // 其余活跃集合 getter 返回空 NSSet。
        if ([sel containsString:@"mostRecent"]) return nil;
        return [NSSet set];
    }
    return real;
}

// 可见性 setter：录像中强制 visible=NO（覆盖状态栏聚合器/灵动岛/独立窗各位置）。
static void axs_yincamera_indicatorVisibilityBridge(id self, SEL _cmd, BOOL visible) {
    IMP orig = axs_yincamera_lookupIndicatorOrig(self, _cmd);
    if (axs_yincamera_indicatorSuppressed()) visible = NO;
    if (orig) ((void (*)(id, SEL, BOOL))orig)(self, _cmd, visible);
}

#pragma mark - 目标清单与安装

typedef NS_ENUM(NSInteger, AxsIndicatorHookKind) {
    AxsIndicatorHookObjectGetter = 0,
    AxsIndicatorHookVisibility = 1,
};

static NSArray<NSDictionary *> *axs_yincamera_indicatorTargets(void) {
    static NSArray *targets;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        targets = @[
            // 1) 数据源 SBSensorActivityDataProvider（SpringBoard.framework）
            @{@"cls": @"SBSensorActivityDataProvider",
              @"sel": @"activeCameraAndMicrophoneActivityAttributions", @"kind": @(AxsIndicatorHookObjectGetter)},
            @{@"cls": @"SBSensorActivityDataProvider",
              @"sel": @"activeSensorActivityAttributions", @"kind": @(AxsIndicatorHookObjectGetter)},
            @{@"cls": @"SBSensorActivityDataProvider",
              @"sel": @"activeAndRecentSensorActivityAttributions", @"kind": @(AxsIndicatorHookObjectGetter)},
            @{@"cls": @"SBSensorActivityDataProvider",
              @"sel": @"mostRecentCameraAndMicrophoneSensorActivityAttribution", @"kind": @(AxsIndicatorHookObjectGetter)},

            // 2) 控制中心顶部列表数据容器（ControlCenterUI.framework）
            @{@"cls": @"CCUISensorActivityDataProvider",
              @"sel": @"activeSensorActivityData", @"kind": @(AxsIndicatorHookObjectGetter)},
            @{@"cls": @"CCUISensorActivityDataProvider",
              @"sel": @"mostRecentSensorActivityData", @"kind": @(AxsIndicatorHookObjectGetter)},

            // 3a) UI 管理器：所有位置的可见性分发入口（含状态栏聚合器路径）
            @{@"cls": @"SBRecordingIndicatorManager",
              @"sel": @"setIndicatorVisible:", @"kind": @(AxsIndicatorHookVisibility)},
            @{@"cls": @"SBRecordingIndicatorManager",
              @"sel": @"setIndicatorVisibleAtStatusBarLocation:", @"kind": @(AxsIndicatorHookVisibility)},
            @{@"cls": @"SBRecordingIndicatorManager",
              @"sel": @"_setIndicatorVisible:atLocation:", @"kind": @(AxsIndicatorHookVisibility)},

            // 3b) 圆点视图：直接渲染入口兜底
            @{@"cls": @"SBRecordingIndicatorViewController",
              @"sel": @"updateIndicatorVisibility:", @"kind": @(AxsIndicatorHookVisibility)},
            @{@"cls": @"SBRecordingIndicatorViewController",
              @"sel": @"updateIndicatorVisibilityWithFastFadeAnimation:", @"kind": @(AxsIndicatorHookVisibility)},
        ];
    });
    return targets;
}

static BOOL axs_yincamera_hookIndicatorOne(Class cls, SEL sel, AxsIndicatorHookKind kind) {
    if (!cls || !sel) return NO;
    Method method = class_getInstanceMethod(cls, sel);
    if (!method) return NO;

    NSString *key = [NSString stringWithFormat:@"%@|%@", NSStringFromClass(cls), NSStringFromSelector(sel)];
    NSMutableDictionary *map = axs_yincamera_indicatorOrigMap();
    @synchronized (map) {
        if (map[key]) return YES;  // 已安装
        IMP orig = method_getImplementation(method);
        map[key] = [NSValue valueWithPointer:orig];
        IMP bridge = (kind == AxsIndicatorHookObjectGetter)
            ? (IMP)axs_yincamera_indicatorObjectGetterBridge
            : (IMP)axs_yincamera_indicatorVisibilityBridge;
        method_setImplementation(method, bridge);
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
        // 后台队列重试：SpringBoard.framework / ControlCenterUI.framework 理论上在
        // 延迟 8s 安装时已加载，重试仅为覆盖极端的延迟加载场景。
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
