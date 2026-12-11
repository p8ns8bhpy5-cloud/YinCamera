#import "AxsYinCameraGestureHandler.h"
#import "AxsYinCameraConfig.h"
#import "AxsYinCameraRecorder.h"
#import "AxsYinCameraTrace.h"
#import "AxsYinCameraCommon.h"
#import <mach/mach_time.h>

// 双击判定窗口（秒）：对齐同机实测可用的 SneakyCam（0.65s）。
static const NSTimeInterval kDoubleTapWindow = 0.65;
// 最小间隔（秒）：两次按下短于该值视为抖动/重复上报。
static const NSTimeInterval kMinPressGap = 0.055;
// 去重窗口（秒）：三套 hook 可能对同一次物理按键都上报，窗口内同方向事件只认第一次。
static const NSTimeInterval kDedupWindow = 0.15;
// 长按默认阈值（秒）：用户可在面板自定义（longPressDuration）。
static const NSTimeInterval kDefaultLongPressDuration = 1.0;
// 长按时间允许范围（秒）。
static const NSTimeInterval kMinLongPressDuration = 0.3;
static const NSTimeInterval kMaxLongPressDuration = 3.0;
// 双击启用时，长按阈值至少比双击窗多这么多，保证快速双击不会误触发长按。
static const NSTimeInterval kLongDoubleGuard = 0.08;
// 连拍间隔（秒）：按住连拍时每张照片的间隔（串行 session 下留足采集时间）。
static const NSTimeInterval kBurstInterval = 1.2;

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
@property (nonatomic, assign) NSTimeInterval lastUpEvent;    // 最近一次 up 事件（去重）
@property (nonatomic, assign) BOOL held;                     // 当前是否按住
@property (nonatomic, assign) BOOL longFired;                // 本次按住是否已触发长按
@property (nonatomic, strong) dispatch_block_t longBlock;     // 长按定时器
@property (nonatomic, strong) dispatch_source_t burstTimer;  // 连拍定时器
@end
@implementation AxsYinCameraKeyState
- (void)cancelLong {
    if (self.longBlock) { dispatch_block_cancel(self.longBlock); self.longBlock = nil; }
}
- (void)stopBurst {
    if (self.burstTimer) {
        dispatch_source_cancel(self.burstTimer);
        self.burstTimer = nil;
    }
}
@end

@interface AxsYinCameraGestureHandler ()
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, strong) AxsYinCameraKeyState *up;
@property (nonatomic, strong) AxsYinCameraKeyState *down;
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

// 双击开关：沿用历史偏好键 useVolumeButtons（面板标签“启用音量键双击”）。
// 注意：它只控制双击，绝不能作为长按的总闸门——否则用户关掉双击后长按也会失效。
- (BOOL)axs_yincamera_doubleTapEnabled {
    return [[AxsYinCameraConfig axs_yincamera_shared]
        axs_yincamera_boolForKey:@"useVolumeButtons" defaultValue:YES];
}

// 读取某个方向的双击动作：photo / video / switchCamera / none。
- (NSString *)axs_yincamera_doubleActionForUp:(BOOL)up {
    NSString *key = up ? @"volumeUpAction" : @"volumeDownAction";
    NSString *fallback = up ? @"switchCamera" : @"video";
    NSString *action = [[AxsYinCameraConfig axs_yincamera_shared]
        axs_yincamera_stringForKey:key defaultValue:fallback];
    if (![action isKindOfClass:[NSString class]] || action.length == 0) action = fallback;
    return action;
}

// 读取某个方向的长按动作：none / photo / videoToggle / videoHold / burst / switchCamera。
- (NSString *)axs_yincamera_longActionForUp:(BOOL)up {
    NSString *key = up ? @"volumeUpLongAction" : @"volumeDownLongAction";
    NSString *fallback = up ? @"switchCamera" : @"videoToggle";
    NSString *action = [[AxsYinCameraConfig axs_yincamera_shared]
        axs_yincamera_stringForKey:key defaultValue:fallback];
    if (![action isKindOfClass:[NSString class]] || action.length == 0) action = fallback;
    return action;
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

// 双击动作分发。
- (void)axs_yincamera_fireDoubleAction:(NSString *)action {
    AxsYinCameraConfig *config = [AxsYinCameraConfig axs_yincamera_shared];
    if (![config axs_yincamera_isEnabled]) {
        axs_yincamera_log(@"[gesture] 总开关关闭，忽略双击 %@", action);
        return;
    }
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)AxsYinCameraNotifyEnsureHook, NULL, NULL, YES);

    AxsYinCameraRecorder *recorder = [AxsYinCameraRecorder axs_yincamera_sharedRecorder];
    if ([action isEqualToString:@"photo"]) {
        axs_yincamera_log(@"[gesture] 音量键双击 → 拍照");
        [recorder axs_yincamera_capturePhoto];
    } else if ([action isEqualToString:@"video"]) {
        axs_yincamera_log(@"[gesture] 音量键双击 → 录像开关");
        [recorder axs_yincamera_toggleVideo];
    } else if ([action isEqualToString:@"switchCamera"]) {
        axs_yincamera_log(@"[gesture] 音量键双击 → 切换摄像头");
        [recorder axs_yincamera_switchCamera];
    }
}

// 长按“开始”动作分发（按下达到阈值时）。
- (void)axs_yincamera_fireLongStart:(NSString *)action up:(BOOL)up state:(AxsYinCameraKeyState *)st {
    AxsYinCameraConfig *config = [AxsYinCameraConfig axs_yincamera_shared];
    if (![config axs_yincamera_isEnabled]) {
        axs_yincamera_log(@"[gesture] 总开关关闭，忽略长按 %@", action);
        return;
    }
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)AxsYinCameraNotifyEnsureHook, NULL, NULL, YES);

    AxsYinCameraRecorder *recorder = [AxsYinCameraRecorder axs_yincamera_sharedRecorder];
    if ([action isEqualToString:@"photo"]) {
        axs_yincamera_log(@"[gesture] 音量键长按 → 单次拍照（%@）", up ? @"上" : @"下");
        [recorder axs_yincamera_capturePhoto];
    } else if ([action isEqualToString:@"videoToggle"]) {
        axs_yincamera_log(@"[gesture] 音量键长按 → 录像开关（%@）", up ? @"上" : @"下");
        [recorder axs_yincamera_toggleVideo];
    } else if ([action isEqualToString:@"videoHold"]) {
        axs_yincamera_log(@"[gesture] 音量键长按 → 按住录像开始（%@，松开停止）", up ? @"上" : @"下");
        [recorder axs_yincamera_startVideo];
    } else if ([action isEqualToString:@"switchCamera"]) {
        axs_yincamera_log(@"[gesture] 音量键长按 → 切换摄像头（%@）", up ? @"上" : @"下");
        [recorder axs_yincamera_switchCamera];
    } else if ([action isEqualToString:@"burst"]) {
        axs_yincamera_log(@"[gesture] 音量键长按 → 按住连拍开始（%@，间隔 %.1fs，松开停止）",
                          up ? @"上" : @"下", kBurstInterval);
        // 立即拍第一张，随后按间隔连拍。
        [recorder axs_yincamera_capturePhoto];
        [st stopBurst];
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.queue);
        dispatch_source_set_timer(timer,
                                 dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kBurstInterval * NSEC_PER_SEC)),
                                 (uint64_t)(kBurstInterval * NSEC_PER_SEC),
                                 (uint64_t)(0.1 * NSEC_PER_SEC));
        __weak typeof(self) weakSelf = self;
        dispatch_source_set_event_handler(timer, ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!st.held) { [st stopBurst]; return; }
            axs_yincamera_log(@"[gesture] 连拍 → 拍照");
            [[AxsYinCameraRecorder axs_yincamera_sharedRecorder] axs_yincamera_capturePhoto];
        });
        st.burstTimer = timer;
        dispatch_resume(timer);
    }
}

// 长按“结束”动作分发（抬起时）。
- (void)axs_yincamera_fireLongEnd:(NSString *)action up:(BOOL)up state:(AxsYinCameraKeyState *)st {
    if ([action isEqualToString:@"videoHold"]) {
        axs_yincamera_log(@"[gesture] 音量键松开 → 按住录像停止（%@）", up ? @"上" : @"下");
        [[AxsYinCameraRecorder axs_yincamera_sharedRecorder] axs_yincamera_stopVideo];
    } else if ([action isEqualToString:@"burst"]) {
        axs_yincamera_log(@"[gesture] 音量键松开 → 连拍停止（%@）", up ? @"上" : @"下");
        [st stopBurst];
    }
}

#pragma mark - 按下 / 抬起

- (void)axs_yincamera_pressVolumeUp {
    [self axs_yincamera_handlePressUp:YES];
}
- (void)axs_yincamera_pressVolumeDown {
    [self axs_yincamera_handlePressUp:NO];
}
- (void)axs_yincamera_releaseVolumeUp {
    [self axs_yincamera_handleReleaseUp:YES];
}
- (void)axs_yincamera_releaseVolumeDown {
    [self axs_yincamera_handleReleaseUp:NO];
}

- (void)axs_yincamera_handlePressUp:(BOOL)up {
    dispatch_async(self.queue, ^{
        // 注意：这里不能用“音量键总开关”提前 return，否则关闭双击会连带禁用长按。
        // 双击与长按各自按独立开关判定（见下方 doubleActive / longEnabled）。
        AxsYinCameraKeyState *st = up ? self.up : self.down;
        NSTimeInterval now = axs_yincamera_uptime();
        // 三套 hook 重复上报去重。
        if (now - st.lastDownEvent < kDedupWindow) return;
        st.lastDownEvent = now;
        // 已处于按住状态时忽略重复 down（硬件重复/多 hook 上报），
        // 避免重置长按定时器或在一次按住中重复触发。
        if (st.held) return;
        st.held = YES;

        NSString *doubleAction = [self axs_yincamera_doubleActionForUp:up];
        NSString *longAction = [self axs_yincamera_longActionForUp:up];
        BOOL longEnabled = [self axs_yincamera_longPressEnabled] &&
                           ![longAction isEqualToString:@"none"];
        // 双击是否真正生效：独立开关打开且动作不是“无动作”。
        BOOL doubleActive = [self axs_yincamera_doubleTapEnabled] &&
                            ![doubleAction isEqualToString:@"none"];

        // 仅在双击生效时做双击判定；双击关闭/无动作时，每次按下都直接挂长按，
        // 避免“关了双击后第二次按下被误判为双击而不挂长按”。
        if (doubleActive) {
            NSTimeInterval gap = now - st.lastPress;
            BOOL isDouble = (st.lastPress > 0 && gap >= kMinPressGap && gap <= kDoubleTapWindow);
            if (isDouble) {
                // 第二次按下：取消可能已挂起的长按定时器，触发双击。
                [st cancelLong];
                [st stopBurst];
                st.longFired = NO;
                st.lastPress = 0;
                [self axs_yincamera_fireDoubleAction:doubleAction];
                return;
            }
            if (gap < kMinPressGap) {
                // 抖动：不刷新首次时间。
                return;
            }
        }

        st.lastPress = now;

        // 首次按下（或双击关闭时的每次按下）：挂起长按定时器。
        [st cancelLong];
        if (longEnabled) {
            NSTimeInterval threshold = [self axs_yincamera_effectiveLongThresholdWithDoubleActive:doubleActive];
            __weak typeof(self) weakSelf = self;
            AxsYinCameraKeyState *weakSt = st;
            NSString *weakAction = longAction;
            BOOL weakUp = up;
            dispatch_block_t block = dispatch_block_create(0, ^{
                __strong typeof(weakSelf) self = weakSelf;
                if (!self) return;
                if (!weakSt.held) return;  // 已抬起
                // 若期间已被双击取消（lastPress 被清零），不再触发长按。
                if (weakSt.lastPress == 0) return;
                // 长按触发：清除双击候选，避免后续第二次按下被误判为双击。
                weakSt.lastPress = 0;
                weakSt.longFired = YES;
                axs_yincamera_log(@"[gesture] 长按触发（%@，阈值 %.2fs，动作 %@）",
                                  weakUp ? @"上键" : @"下键", threshold, weakAction);
                [self axs_yincamera_fireLongStart:weakAction up:weakUp state:weakSt];
            });
            st.longBlock = block;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(threshold * NSEC_PER_SEC)),
                           self.queue, block);
        }
    });
}

- (void)axs_yincamera_handleReleaseUp:(BOOL)up {
    dispatch_async(self.queue, ^{
        // 抬起事件始终处理：即使双击开关关闭，也要保证“按住录像/连拍”能在松开时停止。
        AxsYinCameraKeyState *st = up ? self.up : self.down;
        NSTimeInterval now = axs_yincamera_uptime();
        if (now - st.lastUpEvent < kDedupWindow) return;
        st.lastUpEvent = now;

        st.held = NO;
        [st cancelLong];

        // 长按已触发：抬起时结束 videoHold / burst。
        if (st.longFired) {
            NSString *longAction = [self axs_yincamera_longActionForUp:up];
            [self axs_yincamera_fireLongEnd:longAction up:up state:st];
            st.longFired = NO;
        } else {
            [st stopBurst];
        }
        // 抬起后保留 lastPress，使“第一次按下→抬起→第二次按下”仍能构成双击。
        // （双击只看两次 down 间隔，抬起不影响。）
    });
}

@end
