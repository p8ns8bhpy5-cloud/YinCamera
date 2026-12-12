#import "AxsYinCameraGestureHandler.h"
#import "AxsYinCameraConfig.h"
#import "AxsYinCameraRecorder.h"
#import "AxsYinCameraTrace.h"
#import "AxsYinCameraCommon.h"
#import <mach/mach_time.h>
#import <objc/runtime.h>

// 双击判定窗口（秒）：对齐同机实测可用的 SneakyCam（0.65s）。
static const NSTimeInterval kDoubleTapWindow = 0.65;
// 最小间隔（秒）：两次按下短于该值视为抖动/重复上报。
static const NSTimeInterval kMinPressGap = 0.055;
// 去重窗口（秒）：三套 hook 可能对同一次物理按键都上报，窗口内同方向事件只认第一次。
static const NSTimeInterval kDedupWindow = 0.15;
// 长按触发后的短冷却（秒）：防止同一次物理按住期间的重复 down 事件在刚触发后再次触发。
static const NSTimeInterval kLongRefireCooldown = 0.25;
// 长按默认阈值（秒）：用户可在面板自定义（longPressDuration）。
static const NSTimeInterval kDefaultLongPressDuration = 1.0;
// 长按时间允许范围（秒）。
static const NSTimeInterval kMinLongPressDuration = 0.3;
static const NSTimeInterval kMaxLongPressDuration = 3.0;
// 双击启用时，长按阈值至少比双击窗多这么多，保证快速双击不会误触发长按。
static const NSTimeInterval kLongDoubleGuard = 0.08;

// 单调时钟（mach_absolute_time 换算成秒），不受用户改时间/休眠影响。
static NSTimeInterval axs_yincamera_uptime(void) {
    static mach_timebase_info_data_t tb;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ mach_timebase_info(&tb); });
    uint64_t t = mach_absolute_time();
    return (NSTimeInterval)t * (NSTimeInterval)tb.numer / (NSTimeInterval)tb.denom / 1e9;
}

// 单个音量键的手势状态。
@interface AxsYinCameraKeyState : NSObject
@property (nonatomic, assign) NSTimeInterval lastPress;       // 上一次按下时间（双击判定）
@property (nonatomic, assign) NSTimeInterval lastDownEvent;   // 最近一次 down 事件（去重）
@property (nonatomic, assign) NSTimeInterval lastLongFire;  // 最近一次长按触发时间（短冷却）
@property (nonatomic, strong) dispatch_block_t longBlock;     // 长按定时器
@end
@implementation AxsYinCameraKeyState
- (void)cancelLong {
    if (self.longBlock) { dispatch_block_cancel(self.longBlock); self.longBlock = nil; }
}
// 复位一次按键序列的瞬态（不影响 lastDownEvent/lastLongFire 去重时间戳）。
- (void)resetSequence {
    [self cancelLong];
    self.lastPress = 0;
}
@end

@interface AxsYinCameraGestureHandler ()
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, strong) AxsYinCameraKeyState *up;
@property (nonatomic, strong) AxsYinCameraKeyState *down;
// 最近一次按下事件对应的硬件动作对象（SBVolumeHardwareButtonActions 实例），
// 用于长按到点时读取系统维护的 _volumeXxxIsDown 真实按住状态。
// 用 strong 持有：保证长按定时器（最长 3s）触发前实例不被释放；该对象本就是
// SpringBoard 常驻的硬件动作单例，持有无副作用。
@property (nonatomic, strong) id upActions;
@property (nonatomic, strong) id downActions;
@end

@implementation AxsYinCameraGestureHandler

+ (instancetype)axs_yincamera_sharedHandler {
    static AxsYinCameraGestureHandler *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ instance = [[self alloc] init]; });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _queue = dispatch_queue_create("com.axs.yincamera.gesture", DISPATCH_QUEUE_SERIAL);
        _up = [[AxsYinCameraKeyState alloc] init];
        _down = [[AxsYinCameraKeyState alloc] init];
    }
    return self;
}

// 双击开关：沿用偏好键 useVolumeButtons（面板标签“启用音量键双击”）。
// 它只控制双击，绝不能作为长按的总闸门——否则关掉双击后长按也会失效。
- (BOOL)axs_yincamera_doubleTapEnabled {
    return [[AxsYinCameraConfig axs_yincamera_shared]
        axs_yincamera_boolForKey:@"useVolumeButtons" defaultValue:YES];
}

// 双击功能固定为“切换摄像头”，读取绑定键：up / down / none（默认上键）。
- (NSString *)axs_yincamera_doubleCameraKey {
    NSString *v = [[AxsYinCameraConfig axs_yincamera_shared]
        axs_yincamera_stringForKey:@"doubleCameraKey" defaultValue:nil];
    if ([v isKindOfClass:[NSString class]] && v.length) {
        if ([v isEqualToString:@"down"]) return @"down";
        if ([v isEqualToString:@"none"]) return @"none";
        return @"up";
    }
    return @"up";
}

// 长按功能固定为“录像开关”，读取绑定键：up / down / none（默认下键）。
- (NSString *)axs_yincamera_longVideoKey {
    NSString *v = [[AxsYinCameraConfig axs_yincamera_shared]
        axs_yincamera_stringForKey:@"longVideoKey" defaultValue:nil];
    if ([v isKindOfClass:[NSString class]] && v.length) {
        if ([v isEqualToString:@"up"]) return @"up";
        if ([v isEqualToString:@"none"]) return @"none";
        return @"down";
    }
    return @"down";
}

- (BOOL)axs_yincamera_longPressEnabled {
    return [[AxsYinCameraConfig axs_yincamera_shared]
        axs_yincamera_boolForKey:@"longPressEnabled" defaultValue:YES];
}

// 长按触发秒数（用户自定义，clamp 到合法区间）。
- (NSTimeInterval)axs_yincamera_longPressDuration {
    double d = [[AxsYinCameraConfig axs_yincamera_shared]
        axs_yincamera_doubleForKey:@"longPressDuration"
                             defaultValue:kDefaultLongPressDuration];
    if (d < kMinLongPressDuration) d = kMinLongPressDuration;
    if (d > kMaxLongPressDuration) d = kMaxLongPressDuration;
    return (NSTimeInterval)d;
}

// 实际生效的长按阈值：若双击处于启用状态，强制比双击窗略大，避免快速双击误触长按。
- (NSTimeInterval)axs_yincamera_effectiveLongThresholdWithDoubleActive:(BOOL)doubleActive {
    NSTimeInterval d = [self axs_yincamera_longPressDuration];
    if (doubleActive) {
        NSTimeInterval guard = kDoubleTapWindow + kLongDoubleGuard;
        if (d < guard) d = guard;
    }
    return d;
}

// 双击动作：录像中临时切换前后摄像头（非录像时 Recorder 内部静默忽略）。
- (void)axs_yincamera_fireSwitchCamera {
    AxsYinCameraConfig *config = [AxsYinCameraConfig axs_yincamera_shared];
    if (![config axs_yincamera_isEnabled]) {
        axs_yincamera_log(@"[gesture] 总开关关闭，忽略双击切换摄像头");
        return;
    }
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)AxsYinCameraNotifyEnsureHook, NULL, NULL, YES);
    axs_yincamera_log(@"[gesture] 音量键双击 → 切换摄像头");
    [[AxsYinCameraRecorder axs_yincamera_sharedRecorder] axs_yincamera_switchCamera];
}

// 长按动作：开始 / 停止录像（单次触发型，触发即复位，不依赖松开事件）。
- (void)axs_yincamera_fireVideoToggle {
    AxsYinCameraConfig *config = [AxsYinCameraConfig axs_yincamera_shared];
    if (![config axs_yincamera_isEnabled]) {
        axs_yincamera_log(@"[gesture] 总开关关闭，忽略长按录像开关");
        return;
    }
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)AxsYinCameraNotifyEnsureHook, NULL, NULL, YES);
    axs_yincamera_log(@"[gesture] 音量键长按 → 录像开关");
    [[AxsYinCameraRecorder axs_yincamera_sharedRecorder] axs_yincamera_toggleVideo];
}

#pragma mark - 按下

- (void)axs_yincamera_pressVolumeUpWithActions:(id)actions {
    [self axs_yincamera_handlePressUp:YES actions:actions];
}
- (void)axs_yincamera_pressVolumeDownWithActions:(id)actions {
    [self axs_yincamera_handlePressUp:NO actions:actions];
}

// 判断对象是否提供系统维护的“该键是否按住”状态（SBVolumeHardwareButtonActions 的
// _volumeIncreaseIsDown / _volumeDecreaseIsDown ivar，iOS16/17 均存在）。
- (BOOL)axs_yincamera_actionsProvidesIsDown:(id)actions up:(BOOL)up {
    if (!actions) return NO;
    const char *ivarName = up ? "_volumeIncreaseIsDown" : "_volumeDecreaseIsDown";
    Class cls = object_getClass(actions);
    while (cls) {
        if (class_getInstanceVariable(cls, ivarName)) return YES;
        cls = class_getSuperclass(cls);
    }
    return NO;
}

// 记录最近一次事件的硬件动作对象。新 API（带 isDown ivar）实例总是优先覆盖；
// 旧 API 兜底对象（SBVolumeControl/VolumeControl，无该 ivar）仅在尚无有效实例时兜底，
// 避免三套 hook 上报顺序不同而把有效实例覆盖成读不到状态的对象。
- (void)axs_yincamera_rememberActions:(id)actions up:(BOOL)up {
    if (!actions) return;
    if ([self axs_yincamera_actionsProvidesIsDown:actions up:up]) {
        if (up) self.upActions = actions; else self.downActions = actions;
    } else {
        if (up && !self.upActions) self.upActions = actions;
        if (!up && !self.downActions) self.downActions = actions;
    }
}

// 长按到点时读取系统真实按住状态。
// 返回 YES 表示“仍按住”或“无法确定（乐观放行，保持旧版长按可用）”；
// 仅当明确读到 isDown == NO（用户已松开，即短按）时返回 NO，用于取消误触发。
- (BOOL)axs_yincamera_isKeyStillDown:(BOOL)up {
    id actions = up ? self.upActions : self.downActions;
    if (!actions) return YES;  // 无实例：未知，乐观放行，避免长按失效

    const char *ivarName = up ? "_volumeIncreaseIsDown" : "_volumeDecreaseIsDown";
    Ivar ivar = NULL;
    Class cls = object_getClass(actions);
    while (cls) {
        ivar = class_getInstanceVariable(cls, ivarName);
        if (ivar) break;
        cls = class_getSuperclass(cls);
    }
    if (ivar) {
        ptrdiff_t offset = ivar_getOffset(ivar);
        const unsigned char *base = (const unsigned char *)(__bridge void *)actions;
        unsigned char raw = *(const volatile unsigned char *)(base + offset);
        return raw != 0;
    }

    // ivar 找不到时用 KVC 兜底（KVC 会按 getter/ivar 顺序解析）。
    @try {
        NSString *key = up ? @"volumeIncreaseIsDown" : @"volumeDecreaseIsDown";
        id value = [actions valueForKey:key];
        if ([value isKindOfClass:[NSNumber class]]) return [value boolValue];
    } @catch (__unused NSException *e) {}

    // 仍无法确定（例如真机只走了旧 API 兜底对象）：仅记录一次，随后乐观放行，
    // 保持旧版长按可用，避免因读取失败导致核心录像功能失效。
    static BOOL s_didLogIsDownFallback = NO;
    if (!s_didLogIsDownFallback) {
        s_didLogIsDownFallback = YES;
        axs_yincamera_log(@"[gesture] 警告：未能读取系统按住状态(_volumeXxxIsDown)，短按识别降级为旧逻辑");
    }
    return YES;
}

- (void)axs_yincamera_handlePressUp:(BOOL)up actions:(id)actions {
    dispatch_async(self.queue, ^{
        // 设计要点：iOS17 实测 PressUp selector 不命中，且 hook 内部 Up 方法会导致
        // SpringBoard 注销，因此状态机必须是“down 驱动”，绝不能用 held 做永久拦截，
        // 也不能让一次长按触发后的残留状态挡住下一次 down（否则表现为“第一次能开、
        // 之后再也关不掉”）。短按误触发则在长按到点时用系统 isDown 状态拦截。
        // 先记录/优选硬件动作实例（在去重之前，确保新 API 实例不被重复上报漏掉）。
        [self axs_yincamera_rememberActions:actions up:up];

        AxsYinCameraKeyState *st = up ? self.up : self.down;
        NSTimeInterval now = axs_yincamera_uptime();

        // 1) 三套 hook 对同一次物理 down 的重复上报去重（毫秒级）。
        if (now - st.lastDownEvent < kDedupWindow) return;
        // 2) 长按刚触发后的短冷却：只过滤“同一次按住期间”的异常重复 down。
        if (st.lastLongFire > 0 && now - st.lastLongFire < kLongRefireCooldown) return;
        st.lastDownEvent = now;

        // 功能绑定按键：
        //   双击 = 切换摄像头，绑定 doubleCameraKey（up/down/none，默认上键）；
        //   长按 = 录像开关，绑定 longVideoKey（up/down/none，默认下键）。
        // 同一个键若同时绑定了双击和长按，则复用双击/长按互斥状态机。
        NSString *keyName = up ? @"up" : @"down";
        BOOL doubleOnThisKey = [self axs_yincamera_doubleTapEnabled] &&
                               [[self axs_yincamera_doubleCameraKey] isEqualToString:keyName];
        BOOL longOnThisKey = [self axs_yincamera_longPressEnabled] &&
                             [[self axs_yincamera_longVideoKey] isEqualToString:keyName];

        // 3) 仅当当前键绑定了“双击切摄像头”时做双击判定。
        if (doubleOnThisKey) {
            NSTimeInterval gap = now - st.lastPress;
            BOOL isDouble = (st.lastPress > 0 && gap >= kMinPressGap && gap <= kDoubleTapWindow);
            if (isDouble) {
                // 第二次按下：取消可能已挂起的长按定时器，触发双击切摄像头，并彻底复位本次序列。
                [st resetSequence];
                [self axs_yincamera_fireSwitchCamera];
                return;
            }
            if (gap < kMinPressGap) {
                // 抖动：不刷新首次时间。
                return;
            }
        }

        // 4) 首次按下（或当前键无双击）：复位旧序列；若绑定了长按录像则挂起长按定时器。
        [st cancelLong];
        st.lastPress = now;

        if (longOnThisKey) {
            // 若同一键也绑定了双击，阈值自动抬高到双击窗之上，避免快速双击误触长按。
            NSTimeInterval threshold = [self axs_yincamera_effectiveLongThresholdWithDoubleActive:doubleOnThisKey];
            __weak typeof(self) weakSelf = self;
            AxsYinCameraKeyState *weakSt = st;
            BOOL weakUp = up;
            dispatch_block_t block = dispatch_block_create(0, ^{
                __strong typeof(weakSelf) self = weakSelf;
                if (!self) return;
                // 若期间已被双击取消（lastPress 被清零），不再触发长按。
                if (weakSt.lastPress == 0) return;
                // 关键：到点时确认物理键仍按住。若系统 isDown 已为 NO，说明用户在阈值内
                // 松开（短按），取消本次长按，避免“短按一下绑定键后残留定时器误触发”，
                // 也避免按另一个键时被这个残留定时器误触发。
                if (![self axs_yincamera_isKeyStillDown:weakUp]) {
                    axs_yincamera_log(@"[gesture] 长按到点但%@已松开，判定短按，取消触发（阈值 %.2fs）",
                                      weakUp ? @"上键" : @"下键", threshold);
                    weakSt.lastPress = 0;
                    [weakSt cancelLong];
                    return;
                }
                // 长按触发：清除双击候选，避免后续第二次按下被误判为双击。
                weakSt.lastPress = 0;
                weakSt.lastLongFire = axs_yincamera_uptime();
                axs_yincamera_log(@"[gesture] 长按触发（%@，阈值 %.2fs，录像开关）",
                                  weakUp ? @"上键" : @"下键", threshold);
                // 长按固定为“录像开关”（单次型）：触发即完成，立即复位，不依赖松开事件，
                // 保证下一次 down 能再次触发（修复“只能开不能关”）。
                [self axs_yincamera_fireVideoToggle];
                [weakSt cancelLong];
            });
            st.longBlock = block;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(threshold * NSEC_PER_SEC)),
                           self.queue, block);
        }
    });
}

@end
