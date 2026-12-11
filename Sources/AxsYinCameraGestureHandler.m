#import "AxsYinCameraGestureHandler.h"
#import "AxsYinCameraConfig.h"
#import "AxsYinCameraRecorder.h"
#import "AxsYinCameraTrace.h"
#import "AxsYinCameraCommon.h"
#import <mach/mach_time.h>

// 双击判定窗口（秒）：对齐同机实测可用的 SneakyCam（反汇编其 0x8fa8 判定函数，
// 最大双击间隔常量 0.65s；其内部另有 0.055/0.07s 的最小间隔过滤抖动）。
// 取 0.65s 比旧版 0.40s 更宽松，快速双击更容易被识别，避免“按快了没反应”。
static const NSTimeInterval kDoubleTapWindow = 0.65;
// 最小间隔（秒）：两次按下短于该值视为抖动/重复上报，忽略。
static const NSTimeInterval kMinPressGap = 0.055;
// 去重窗口（秒）：SBVolumeHardwareButtonActions / SBVolumeControl / VolumeControl
// 三套 hook 可能对同一次物理按键都上报，窗口内同方向事件只认第一次，避免触发两次。
static const NSTimeInterval kDedupWindow = 0.15;

// 单调时钟（mach_absolute_time 换算成秒），不受用户改时间/休眠影响，
// 比 NSDate 墙钟更适合做按键间隔判定（SneakyCam 同样使用 systemUptime）。
static NSTimeInterval axs_yincamera_uptime(void) {
    static mach_timebase_info_data_t tb;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ mach_timebase_info(&tb); });
    uint64_t t = mach_absolute_time();
    return (NSTimeInterval)t * (NSTimeInterval)tb.numer / (NSTimeInterval)tb.denom / 1e9;
}

@interface AxsYinCameraGestureHandler ()
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, assign) NSTimeInterval lastUpPress;
@property (nonatomic, assign) NSTimeInterval lastDownPress;
@property (nonatomic, assign) NSTimeInterval lastUpEvent;
@property (nonatomic, assign) NSTimeInterval lastDownEvent;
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
    }
    return self;
}

- (BOOL)axs_yincamera_volumeEnabled {
    return [[AxsYinCameraConfig axs_yincamera_shared]
        axs_yincamera_boolForKey:@"useVolumeButtons" defaultValue:YES];
}

// 读取某个方向的动作：photo / video / none。
- (NSString *)axs_yincamera_actionForUp:(BOOL)up {
    NSString *key = up ? @"volumeUpAction" : @"volumeDownAction";
    NSString *fallback = up ? @"photo" : @"video";
    NSString *action = [[AxsYinCameraConfig axs_yincamera_shared]
        axs_yincamera_stringForKey:key defaultValue:fallback];
    if (![action isKindOfClass:[NSString class]] || action.length == 0) {
        action = fallback;
    }
    return action;
}

- (void)axs_yincamera_fireAction:(NSString *)action {
    AxsYinCameraConfig *config = [AxsYinCameraConfig axs_yincamera_shared];
    if (![config axs_yincamera_isEnabled]) {
        axs_yincamera_log(@"[gesture] 总开关关闭，忽略触发 %@", action);
        return;
    }
    // 通知守护进程在采集开始前补扫一次服务端 FigCapture hook（兜底惰性加载）。
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)AxsYinCameraNotifyEnsureHook, NULL, NULL, YES);

    if ([action isEqualToString:@"photo"]) {
        axs_yincamera_log(@"[gesture] 音量键双击 → 拍照");
        [[AxsYinCameraRecorder axs_yincamera_sharedRecorder] axs_yincamera_capturePhoto];
    } else if ([action isEqualToString:@"video"]) {
        axs_yincamera_log(@"[gesture] 音量键双击 → 录像开关");
        [[AxsYinCameraRecorder axs_yincamera_sharedRecorder] axs_yincamera_toggleVideo];
    }
}

- (void)axs_yincamera_pressVolumeUp {
    dispatch_async(self.queue, ^{
        if (![self axs_yincamera_volumeEnabled]) return;
        NSTimeInterval now = axs_yincamera_uptime();
        // 三套 hook 可能对同一次物理按键重复上报，短窗口去重。
        if (now - self.lastUpEvent < kDedupWindow) return;
        self.lastUpEvent = now;

        NSString *action = [self axs_yincamera_actionForUp:YES];
        if ([action isEqualToString:@"none"]) return;

        NSTimeInterval gap = now - self.lastUpPress;
        if (self.lastUpPress > 0 && gap >= kMinPressGap && gap <= kDoubleTapWindow) {
            self.lastUpPress = 0;
            [self axs_yincamera_fireAction:action];
        } else if (gap < kMinPressGap) {
            // 抖动：不刷新首次时间，避免把抖动当成第一次。
        } else {
            self.lastUpPress = now;
        }
    });
}

- (void)axs_yincamera_pressVolumeDown {
    dispatch_async(self.queue, ^{
        if (![self axs_yincamera_volumeEnabled]) return;
        NSTimeInterval now = axs_yincamera_uptime();
        if (now - self.lastDownEvent < kDedupWindow) return;
        self.lastDownEvent = now;

        NSString *action = [self axs_yincamera_actionForUp:NO];
        if ([action isEqualToString:@"none"]) return;

        NSTimeInterval gap = now - self.lastDownPress;
        if (self.lastDownPress > 0 && gap >= kMinPressGap && gap <= kDoubleTapWindow) {
            self.lastDownPress = 0;
            [self axs_yincamera_fireAction:action];
        } else if (gap < kMinPressGap) {
            // 抖动：忽略。
        } else {
            self.lastDownPress = now;
        }
    });
}

// 双击只依据按下事件，抬起无需处理（保留接口供 hook 层统一调用）。
- (void)axs_yincamera_releaseVolumeUp {}
- (void)axs_yincamera_releaseVolumeDown {}

@end
