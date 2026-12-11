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
// 长按触发后的短冷却（秒）：防止同一次物理按住期间的重复 down 事件在刚触发后再次触发。
// 必须远小于“松开→再次按下→长按阈值”的最短耗时，避免误杀正常的第二次长按。
static const NSTimeInterval kLongRefireCooldown = 0.25;
// 长按默认阈值（秒）：用户可在面板自定义（longPressDuration）。
static const NSTimeInterval kDefaultLongPressDuration = 1.0;
// 长按时间允许范围（秒）。
static const NSTimeInterval kMinLongPressDuration = 0.3;
static const NSTimeInterval kMaxLongPressDuration = 3.0;
// 双击启用时，长按阈值至少比双击窗多这么多，保证快速双击不会误触发长按。
static const NSTimeInterval kLongDoubleGuard = 0.08;
// 连拍间隔（秒）：按住连拍时每张照片的间隔（串行 session 下留足采集时间）。
static const NSTimeInterval kBurstInterval = 1.2;
// 按住型动作的安全超时（秒）：iOS17 实测 pressUp 不命中，松开事件可能丢失，
// 用超时兜底，避免 videoHold 一直录制 / burst 一直连拍。
static const NSTimeInterval kHoldVideoTimeout = 60.0;
static const NSTimeInterval kHoldBurstTimeout = 15.0;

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
@property (nonatomic, assign) NSTimeInterval lastLongFire;  // 最近一次长按触发时间（短冷却）
@property (nonatomic, assign) BOOL held;                     // 当前是否按住（仅按住型动作使用）
@property (nonatomic, assign) BOOL longFired;                // 本次按住是否已触发长按
@property (nonatomic, strong) dispatch_block_t longBlock;     // 长按定时器
@property (nonatomic, strong) dispatch_block_t holdTimeout;  // 按住型动作超时兜底
@property (nonatomic, strong) dispatch_source_t burstTimer;  // 连拍定时器
@end
@implementation AxsYinCameraKeyState
- (void)cancelLong {
    if (self.longBlock) { dispatch_block_cancel(self.longBlock); self.longBlock = nil; }
}
- (void)cancelHoldTimeout {
    if (self.holdTimeout) { dispatch_block_cancel(self.holdTimeout); self.holdTimeout = nil; }
}
- (void)stopBurst {
    if (self.burstTimer) {
        dispatch_source_cancel(self.burstTimer);
        self.burstTimer = nil;
    }
}
// 复位一次按键序列的全部瞬态（不影响 lastDownEvent/lastLongFire 去重时间戳）。
- (void)resetSequence {
    [self cancelLong];
    [self cancelHoldTimeout];
    [self stopBurst];
    self.held = NO;
    self.longFired = NO;
    self.lastPress = 0;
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

// 双击功能固定为“切换摄像头”，这里读取它绑定到哪个键：up / down / none（默认上键）。
// 兼容旧版：若新键缺失但旧的 per-key 双击动作里有 switchCamera，则推断绑定键。
- (NSString *)axs_yincamera_doubleCameraKey {
    AxsYinCameraConfig *config = [AxsYinCameraConfig axs_yincamera_shared];
    NSString *v = [config axs_yincamera_stringForKey:@"doubleCameraKey" defaultValue:nil];
    if ([v isKindOfClass:[NSString class]] && v.length) {
        if ([v isEqualToString:@"down"]) return @"down";
        if ([v isEqualToString:@"none"]) return @"none";
        return @"up";
    }
    // 旧偏好迁移：上键双击=switchCamera → up；下键双击=switchCamera → down；否则默认 up。
    NSString *upAct = [config axs_yincamera_stringForKey:@"volumeUpAction" defaultValue:nil];
    NSString *downAct = [config axs_yincamera_stringForKey:@"volumeDownAction" defaultValue:nil];
    if ([downAct isEqualToString:@"switchCamera"] && ![upAct isEqualToString:@"switchCamera"]) {
        return @"down";
    }
    return @"up";
}

// 长按功能固定为“录像开关”，读取绑定到哪个键：up / down / none（默认下键）。
// 兼容旧版：若新键缺失但旧的 per-key 长按动作里有 videoToggle/videoHold，则推断绑定键。
- (NSString *)axs_yincamera_longVideoKey {
    AxsYinCameraConfig *config = [AxsYinCameraConfig axs_yincamera_shared];
    NSString *v = [config axs_yincamera_stringForKey:@"longVideoKey" defaultValue:nil];
    if ([v isKindOfClass:[NSString class]] && v.length) {
        if ([v isEqualToString:@"up"]) return @"up";
        if ([v isEqualToString:@"none"]) return @"none";
        return @"down";
    }
    NSString *upAct = [config axs_yincamera_stringForKey:@"volumeUpLongAction" defaultValue:nil];
    NSString *downAct = [config axs_yincamera_stringForKey:@"volumeDownLongAction" defaultValue:nil];
    if ([upAct isEqualToString:@"videoToggle"] || [upAct isEqualToString:@"videoHold"]) {
        return @"up";
    }
    return @"down";
}

- (BOOL)axs_yincamera_longPressEnabled {
    return [[AxsYinCameraConfig axs_yincamera_shared]
        axs_yincamera_boolForKey:@"longPressEnabled" defaultValue:YES];
}

// 单次触发型动作：长按到点执行一次即完成，不依赖松开事件。
// iOS17 实测 pressUp selector 不命中，这类动作必须在触发后立即复位状态，
// 否则下一次 down 会被残留的 held/longFired 挡住（表现为“第一次能开、之后再也关不掉”）。
- (BOOL)axs_yincamera_isSingleShotAction:(NSString *)action {
    return [action isEqualToString:@"videoToggle"] ||
           [action isEqualToString:@"photo"] ||
           [action isEqualToString:@"switchCamera"] ||
           [action isEqualToString:@"none"];
}

// 按住型动作（videoHold / burst）在松开时结束；若松开事件丢失，用超时兜底自动收尾。
- (void)axs_yincamera_scheduleHoldTimeoutForAction:(NSString *)action
                                               up:(BOOL)up
                                             state:(AxsYinCameraKeyState *)st {
    [st cancelHoldTimeout];
    NSTimeInterval timeout = [action isEqualToString:@"burst"] ? kHoldBurstTimeout : kHoldVideoTimeout;
    __weak typeof(self) weakSelf = self;
    __weak AxsYinCameraKeyState *weakSt = st;
    dispatch_block_t block = dispatch_block_create(0, ^{
        __strong typeof(weakSelf) self = weakSelf;
        AxsYinCameraKeyState *s = weakSt;
        if (!self || !s) return;
        if (!s.held) return;  // 已正常松开
        axs_yincamera_log(@"[gesture] 按住动作超时兜底（%@，%.0fs 未收到松开），自动结束",
                          up ? @"上键" : @"下键", timeout);
        [self axs_yincamera_fireLongEnd:action up:up state:s];
        s.held = NO;
        s.longFired = NO;
        [s stopBurst];
    });
    st.holdTimeout = block;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)),
                   self.queue, block);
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
        // 设计要点（v5.7.1 修复“第一次长按能开、之后无法关闭/双击也失效”）：
        // iOS17 实测 SBVolumeHardwareButtonActions 的 PressUp selector 不存在，
        // 松开事件永远不会到达。因此状态机必须是“down 驱动”，绝不能用 held 做永久拦截，
        // 也不能让一次长按触发后的残留状态挡住下一次 down。
        AxsYinCameraKeyState *st = up ? self.up : self.down;
        NSTimeInterval now = axs_yincamera_uptime();

        // 1) 三套 hook 对同一次物理 down 的重复上报去重（毫秒级）。
        if (now - st.lastDownEvent < kDedupWindow) return;
        // 2) 长按刚触发后的短冷却：只过滤“同一次按住期间”的异常重复 down。
        if (st.lastLongFire > 0 && now - st.lastLongFire < kLongRefireCooldown) return;
        st.lastDownEvent = now;
        st.held = YES;

        // 新模型（v5.8.0）：功能绑定按键。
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
                // （lastDownEvent 已在函数开头更新为 now，resetSequence 不动它。）
                [st resetSequence];
                [self axs_yincamera_fireDoubleAction:@"switchCamera"];
                return;
            }
            if (gap < kMinPressGap) {
                // 抖动：不刷新首次时间。
                return;
            }
        }

        // 4) 首次按下（或当前键无双击）：复位旧序列；若绑定了长按录像则挂起长按定时器。
        [st cancelLong];
        [st cancelHoldTimeout];
        [st stopBurst];
        st.longFired = NO;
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
                // 长按触发：清除双击候选，避免后续第二次按下被误判为双击。
                weakSt.lastPress = 0;
                weakSt.longFired = YES;
                weakSt.lastLongFire = axs_yincamera_uptime();
                axs_yincamera_log(@"[gesture] 长按触发（%@，阈值 %.2fs，动作 videoToggle）",
                                  weakUp ? @"上键" : @"下键", threshold);
                // 长按固定为“录像开关”（单次型）：触发即完成，立即复位，不依赖松开事件，
                // 保证下一次 down 能再次触发（修复“只能开不能关”）。
                [self axs_yincamera_fireLongStart:@"videoToggle" up:weakUp state:weakSt];
                weakSt.longFired = NO;
                weakSt.held = NO;
                [weakSt cancelLong];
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
        // 新模型下双击切摄像头 / 长按录像开关都是单次型，不依赖松开；
        // 这里仍处理 pressUp（若系统提供），仅做状态复位，兼容旧的按住型动作。
        AxsYinCameraKeyState *st = up ? self.up : self.down;
        NSTimeInterval now = axs_yincamera_uptime();
        if (now - st.lastUpEvent < kDedupWindow) return;
        st.lastUpEvent = now;

        st.held = NO;
        [st cancelLong];
        [st cancelHoldTimeout];
        if (st.longFired) {
            // 旧版按住型动作（videoHold/burst）的松开收尾；新模型不会进入此分支。
            [self axs_yincamera_fireLongEnd:@"videoHold" up:up state:st];
            st.longFired = NO;
        } else {
            [st stopBurst];
        }
        // 抬起后保留 lastPress，使“第一次按下→抬起→第二次按下”仍能构成双击。
        // （双击只看两次 down 间隔，抬起不影响。）
    });
}

@end
