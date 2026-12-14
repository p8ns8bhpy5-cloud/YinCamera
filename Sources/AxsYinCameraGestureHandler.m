#import "AxsYinCameraGestureHandler.h"
#import "AxsYinCameraConfig.h"
#import "AxsYinCameraRecorder.h"
#import "AxsYinCameraCommon.h"
#import <mach/mach_time.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <UIKit/UIKit.h>
#import <sys/stat.h>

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
// 长按到点读到 isDown==NO 时的复查次数与间隔（秒）：覆盖锁屏久置后系统 ivar
// 延迟置位/被手势仲裁提前清零的瞬时抖动；真短按在整个复查窗内持续为 NO，仍会取消。
static const NSUInteger kIsDownRecheckCount = 4;
static const NSTimeInterval kIsDownRecheckInterval = 0.075;

#pragma mark - 手势诊断文件日志（默认开启，自动轮转，0666 供 Filza 读取）

// 仅记录音量键手势链路（down 到达 / 去重 / 定时器 / isDown / 触发），量极小。
// 串行队列保证写入顺序与线程安全；超过 256KB 时轮转保留最近 3 个文件。
static dispatch_queue_t axs_yincamera_gestureLogQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("com.axs.yincamera.gesture-log", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

void axs_yincamera_gestureLog(NSString *format, ...) {
    if (format.length == 0) return;
    va_list args;
    va_start(args, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    dispatch_async(axs_yincamera_gestureLogQueue(), ^{
        @try {
            NSFileManager *fm = [NSFileManager defaultManager];
            NSString *path = AxsYinCameraGestureLogPath;
            // 简单轮转：主文件超过 256KB 时，依次 .2->.3、.1->.2、主->.1。
            NSDictionary *attr = [fm attributesOfItemAtPath:path error:nil];
            unsigned long long size = [attr fileSize];
            if (size > 256 * 1024) {
                NSString *p3 = [path stringByAppendingString:@".3"];
                NSString *p2 = [path stringByAppendingString:@".2"];
                NSString *p1 = [path stringByAppendingString:@".1"];
                [fm removeItemAtPath:p3 error:nil];
                [fm moveItemAtPath:p2 toPath:p3 error:nil];
                [fm moveItemAtPath:p1 toPath:p2 error:nil];
                [fm moveItemAtPath:path toPath:p1 error:nil];
            }
            NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
            [fmt setDateFormat:@"MM-dd HH:mm:ss.SSS"];
            NSString *line = [NSString stringWithFormat:@"[%@] %@\n",
                              [fmt stringFromDate:[NSDate date]], msg];
            NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:path];
            if (h) {
                [h seekToEndOfFile];
                [h writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
                [h closeFile];
            } else {
                [line writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
                chmod(path.fileSystemRepresentation, 0666);
            }
        } @catch (__unused NSException *e) {}
    });
}

// 锁屏/背光状态（运行时探测私有类，失败返回 unknown，绝不影响手势）。
static NSString *axs_yincamera_lockStateDescription(void) {
    @try {
        // UIApplication 状态：锁屏黑屏时 SpringBoard 通常仍为 active/inactive。
        UIApplicationState st = [UIApplication sharedApplication].applicationState;
        NSString *appState = st == UIApplicationStateActive ? @"active"
                           : st == UIApplicationStateInactive ? @"inactive" : @"background";
        // SBBacklightController：isBacklightOn / backlightLevel（iOS17 存在）。
        NSString *backlight = @"?";
        Class blc = NSClassFromString(@"SBBacklightController");
        if (blc) {
            id ctrl = nil;
            if ([blc respondsToSelector:@selector(sharedInstance)]) {
                ctrl = [blc performSelector:@selector(sharedInstance)];
            }
            if (ctrl) {
                if ([ctrl respondsToSelector:@selector(isBacklightOn)]) {
                    BOOL on = ((BOOL (*)(id, SEL))objc_msgSend)(ctrl, @selector(isBacklightOn));
                    backlight = on ? @"on" : @"off";
                }
            }
        }
        return [NSString stringWithFormat:@"app=%@ backlight=%@", appState, backlight];
    } @catch (__unused NSException *e) {
        return @"state-unknown";
    }
}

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
// 本次长按序列对应的硬件动作对象（down 事件传入）。长按到点优先读它的 isDown ivar，
// 避免全局“最近一次 actions”在新旧 API 实例混用/锁屏重建时读到别的对象的陈旧状态。
@property (nonatomic, strong) id currentActions;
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

// v5.10.10 起面板移除“启用音量键双击”开关，双击功能固定开启；
// 不再读取历史偏好 useVolumeButtons，避免旧版本存下的 NO 把功能意外关掉。
// 若要停用双击，可在面板把“双击切换摄像头”绑定键选为“关闭（不绑定）”。
- (BOOL)axs_yincamera_doubleTapEnabled {
    return YES;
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

// v5.10.10 起面板移除“启用音量键长按”开关，长按录像固定开启；
// 不再读取历史偏好 longPressEnabled，避免旧版本存下的 NO 把功能意外关掉。
// 若要停用长按，可在面板把“长按录像开关”绑定键选为“关闭（不绑定）”。
- (BOOL)axs_yincamera_longPressEnabled {
    return YES;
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
        return;
    }
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)AxsYinCameraNotifyEnsureHook, NULL, NULL, YES);
    [[AxsYinCameraRecorder axs_yincamera_sharedRecorder] axs_yincamera_switchCamera];
}

// 长按动作：开始 / 停止录像（单次触发型，触发即复位，不依赖松开事件）。
- (void)axs_yincamera_fireVideoToggle {
    AxsYinCameraConfig *config = [AxsYinCameraConfig axs_yincamera_shared];
    if (![config axs_yincamera_isEnabled]) {
        return;
    }
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)AxsYinCameraNotifyEnsureHook, NULL, NULL, YES);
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

// 读取指定 actions 对象的系统“该键是否按住”状态。
// 返回：1=明确按住；0=明确松开；-1=无法确定（无 ivar/无 KVC）。
// 优先用本次 down 事件绑定的对象；为空时回退全局最近一次 actions。
- (NSInteger)axs_yincamera_readIsDownFromActions:(id)actions up:(BOOL)up rawValue:(unsigned char *)rawOut {
    id target = actions ?: (up ? self.upActions : self.downActions);
    if (!target) return -1;

    const char *ivarName = up ? "_volumeIncreaseIsDown" : "_volumeDecreaseIsDown";
    Ivar ivar = NULL;
    Class cls = object_getClass(target);
    while (cls) {
        ivar = class_getInstanceVariable(cls, ivarName);
        if (ivar) break;
        cls = class_getSuperclass(cls);
    }
    if (ivar) {
        ptrdiff_t offset = ivar_getOffset(ivar);
        const unsigned char *base = (const unsigned char *)(__bridge void *)target;
        unsigned char raw = *(const volatile unsigned char *)(base + offset);
        if (rawOut) *rawOut = raw;
        return raw != 0 ? 1 : 0;
    }

    // ivar 找不到时用 KVC 兜底（KVC 会按 getter/ivar 顺序解析）。
    @try {
        NSString *key = up ? @"volumeIncreaseIsDown" : @"volumeDecreaseIsDown";
        id value = [target valueForKey:key];
        if ([value isKindOfClass:[NSNumber class]]) {
            BOOL b = [value boolValue];
            if (rawOut) *rawOut = b ? 1 : 0;
            return b ? 1 : 0;
        }
    } @catch (__unused NSException *e) {}

    return -1;
}

// 长按到点时读取系统真实按住状态（兼容旧调用：无法确定时乐观放行）。
- (BOOL)axs_yincamera_isKeyStillDown:(BOOL)up {
    NSInteger r = [self axs_yincamera_readIsDownFromActions:nil up:up rawValue:NULL];
    if (r < 0) return YES;  // 无实例/读不到：未知，乐观放行，避免长按失效
    return r == 1;
}

- (void)axs_yincamera_handlePressUp:(BOOL)up actions:(id)actions {
    dispatch_async(self.queue, ^{
        // 设计要点：iOS17 实测 PressUp selector 不命中，且 hook 内部 Up 方法会导致
        // SpringBoard 注销，因此状态机必须是“down 驱动”，绝不能用 held 做永久拦截，
        // 也不能让一次长按触发后的残留状态挡住下一次 down（否则表现为“第一次能开、
        // 之后再也关不掉”）。短按误触发则在长按到点时用系统 isDown 状态拦截。
        NSString *keyName = up ? @"up" : @"down";
        NSString *actionsClass = actions ? NSStringFromClass([actions class]) : @"nil";
        NSString *lockState = axs_yincamera_lockStateDescription();

        // 先记录/优选硬件动作实例（在去重之前，确保新 API 实例不被重复上报漏掉）。
        [self axs_yincamera_rememberActions:actions up:up];

        AxsYinCameraKeyState *st = up ? self.up : self.down;
        NSTimeInterval now = axs_yincamera_uptime();

        // 1) 三套 hook 对同一次物理 down 的重复上报去重（毫秒级）。
        //    防御：长时间锁屏睡眠后 mach 时钟/调度可能出现跳变，差值为负时绝不能判成
        //    “重复事件”而丢弃第一次 down（否则表现为锁屏久置后首次长按无反应、按几下
        //    让时间戳追上后才恢复）。仅当差值为非负且落在窗口内才去重。
        NSTimeInterval sinceLastDown = now - st.lastDownEvent;
        if (st.lastDownEvent > 0 && sinceLastDown >= 0 && sinceLastDown < kDedupWindow) {
            axs_yincamera_gestureLog(@"[down] %@ 去重丢弃 sinceLastDown=%.4f actions=%@ %@",
                                     keyName, sinceLastDown, actionsClass, lockState);
            return;
        }
        // 2) 长按刚触发后的短冷却：只过滤“同一次按住期间”的异常重复 down。
        NSTimeInterval sinceFire = st.lastLongFire > 0 ? now - st.lastLongFire : -1;
        if (st.lastLongFire > 0 && sinceFire >= 0 && sinceFire < kLongRefireCooldown) {
            axs_yincamera_gestureLog(@"[down] %@ 冷却丢弃 sinceFire=%.4f actions=%@",
                                     keyName, sinceFire, actionsClass);
            return;
        }
        st.lastDownEvent = now;

        // 功能绑定按键：
        //   双击 = 切换摄像头，绑定 doubleCameraKey（up/down/none，默认上键）；
        //   长按 = 录像开关，绑定 longVideoKey（up/down/none，默认下键）。
        // 同一个键若同时绑定了双击和长按，则复用双击/长按互斥状态机。
        BOOL doubleOnThisKey = [self axs_yincamera_doubleTapEnabled] &&
                               [[self axs_yincamera_doubleCameraKey] isEqualToString:keyName];
        BOOL longOnThisKey = [self axs_yincamera_longPressEnabled] &&
                             [[self axs_yincamera_longVideoKey] isEqualToString:keyName];

        // 记录 down 时刻系统 isDown 原始值（诊断冷启动 ivar 状态）。
        unsigned char downRaw = 0;
        NSInteger downIsDown = [self axs_yincamera_readIsDownFromActions:actions up:up rawValue:&downRaw];
        axs_yincamera_gestureLog(@"[down] %@ 到达 actions=%@ isDown=%ld(raw=%u) double=%d long=%d %@",
                                 keyName, actionsClass, (long)downIsDown, downRaw,
                                 doubleOnThisKey, longOnThisKey, lockState);

        // 3) 仅当当前键绑定了“双击切摄像头”时做双击判定。
        if (doubleOnThisKey) {
            NSTimeInterval gap = now - st.lastPress;
            BOOL isDouble = (st.lastPress > 0 && gap >= kMinPressGap && gap <= kDoubleTapWindow);
            if (isDouble) {
                // 第二次按下：取消可能已挂起的长按定时器，触发双击切摄像头，并彻底复位本次序列。
                [st resetSequence];
                axs_yincamera_gestureLog(@"[double] %@ 判定双击，触发切摄像头 gap=%.3f", keyName, gap);
                [self axs_yincamera_fireSwitchCamera];
                return;
            }
            if (gap >= 0 && gap < kMinPressGap) {
                // 抖动：不刷新首次时间。
                return;
            }
        }

        // 4) 首次按下（或当前键无双击）：复位旧序列；若绑定了长按录像则挂起长按定时器。
        [st cancelLong];
        st.lastPress = now;
        // 绑定本次 down 的 actions 实例，长按到点优先读它，避免全局对象串用。
        st.currentActions = actions;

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
                if (weakSt.lastPress == 0) {
                    axs_yincamera_gestureLog(@"[long] %@ 到点但 lastPress=0（已被双击取消），跳过", keyName);
                    return;
                }

                // 关键：到点时确认物理键仍按住。若系统 isDown 已为 NO，说明用户在阈值内
                // 松开（短按），取消本次长按，避免“短按一下绑定键后残留定时器误触发”，
                // 也避免按另一个键时被这个残留定时器误触发。
                //
                // 锁屏久置冷启动时，系统手势仲裁/音频子系统唤醒可能让 _volumeXxxIsDown
                // 出现瞬时清零或延迟置位。这里在首次读到 NO 后做短间隔复查：只要复查窗内
                // 任一时刻恢复为 YES（仍按住），就正常触发；真短按在整个复查窗内持续 NO，
                // 仍会被取消，不回归 v5.10.3 修复的短按误触发。
                unsigned char raw0 = 0;
                NSInteger state0 = [self axs_yincamera_readIsDownFromActions:weakSt.currentActions
                                                                         up:weakUp rawValue:&raw0];
                BOOL stillDown = (state0 == 1);
                if (state0 < 0) {
                    // 读不到 ivar（旧 API 兜底对象）：保持旧版“无法确定即乐观放行”。
                    stillDown = YES;
                }
                if (!stillDown) {
                    for (NSUInteger i = 0; i < kIsDownRecheckCount; i++) {
                        [NSThread sleepForTimeInterval:kIsDownRecheckInterval];
                        unsigned char rawR = 0;
                        NSInteger stateR = [self axs_yincamera_readIsDownFromActions:weakSt.currentActions
                                                                                 up:weakUp rawValue:&rawR];
                        axs_yincamera_gestureLog(@"[long] %@ 复查%lu isDown=%ld(raw=%u)",
                                                 keyName, (unsigned long)(i + 1), (long)stateR, rawR);
                        if (stateR == 1) { stillDown = YES; break; }
                        if (stateR < 0) { stillDown = YES; break; }  // 读不到则乐观放行
                    }
                }

                if (!stillDown) {
                    weakSt.lastPress = 0;
                    [weakSt cancelLong];
                    axs_yincamera_gestureLog(@"[long] %@ 到点判定已松开（短按），取消触发", keyName);
                    return;
                }

                // 长按触发：清除双击候选，避免后续第二次按下被误判为双击。
                weakSt.lastPress = 0;
                weakSt.lastLongFire = axs_yincamera_uptime();
                // 长按固定为“录像开关”（单次型）：触发即完成，立即复位，不依赖松开事件，
                // 保证下一次 down 能再次触发（修复“只能开不能关”）。
                axs_yincamera_gestureLog(@"[long] %@ 触发录像开关 threshold=%.3f %@",
                                         keyName, threshold, axs_yincamera_lockStateDescription());
                [self axs_yincamera_fireVideoToggle];
                [weakSt cancelLong];
            });
            st.longBlock = block;
            axs_yincamera_gestureLog(@"[long] %@ 挂起长按定时器 threshold=%.3f actions=%@ %@",
                                     keyName, threshold, actionsClass, lockState);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(threshold * NSEC_PER_SEC)),
                           self.queue, block);
        }
    });
}

@end
