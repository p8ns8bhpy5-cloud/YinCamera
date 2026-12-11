#import "AxsYinCameraAudioHook.h"
#import "AxsYinCameraTrace.h"
#import <dlfcn.h>
#import <mach/mach_time.h>

// -----------------------------------------------------------------------------
//  极简 DYLD_INTERPOSE 宏（不依赖 SDK 里的 dyld-interposing.h，避免 SDK 差异）。
//  原理：在 __DATA,__interpose 段放 {replacement, replacee}，dyld 加载本镜像时
//  会把进程内所有镜像对 replacee 符号的绑定重定向到 replacement（原生支持
//  arm64e chained fixups）。
// -----------------------------------------------------------------------------
#define AXS_DYLD_INTERPOSE(_replacement, _replacee)                                       \
    __attribute__((used)) static struct {                                                 \
        const void *replacement;                                                          \
        const void *replacee;                                                             \
    } _axs_interpose_##_replacee __attribute__((section("__DATA,__interpose"))) = {      \
        (const void *)(unsigned long)&_replacement,                                       \
        (const void *)(unsigned long)&_replacee                                           \
    };

// 单调时钟（纳秒），与 GestureHandler 一致，不受墙钟/休眠影响。
static int64_t axs_audio_now_ns(void) {
    static mach_timebase_info_data_t tb;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ mach_timebase_info(&tb); });
    uint64_t t = mach_absolute_time();
    return (int64_t)t * (int64_t)tb.numer / (int64_t)tb.denom;
}

// 拍照时间窗：触发后 2.0s 内视为“拍照瞬间”，覆盖快门声播放（通常在曝光前后）。
static const int64_t kAxSPhotoWindowNs = 2 * NSEC_PER_SEC;

// 振动类 soundID 白名单：这些即使在拍照窗内也放行，保证触觉反馈不被误吞。
// 4095 = kSystemSoundID_Vibrate；1352/1519 为历史/反馈振动 ID（SneakyCam 用 1519）。
static BOOL axs_audio_isVibrationID(SystemSoundID sid) {
    return sid == 4095 || sid == 1352 || sid == 1519 || sid == 1306;
}

static volatile int g_axs_silentEnabled = 0;
static volatile int64_t g_axs_photoTriggerNs = 0;

// 被吞掉的 soundID 环形缓冲（音频线程只做对齐 32 位写，无需加锁）。
#define kAxSBlockedCap 16
static volatile uint32_t g_axs_blockedIDs[kAxSBlockedCap];
static volatile int g_axs_blockedCount = 0;

// 原始函数指针（dlsym RTLD_NEXT 取 AudioToolbox 真实实现，避免递归）。
typedef void (*AxS_PlaySystemSoundFn)(SystemSoundID);
typedef OSStatus (*AxS_PlaySystemSoundWithVibrationFn)(SystemSoundID, void *, CFDictionaryRef);
static AxS_PlaySystemSoundFn g_axs_origPlaySystemSound = NULL;
static AxS_PlaySystemSoundFn g_axs_origPlayAlertSound = NULL;
static AxS_PlaySystemSoundWithVibrationFn g_axs_origPlaySystemSoundWithVibration = NULL;
static dispatch_once_t g_axs_origOnce;

static void axs_audio_ensureOrig(void) {
    dispatch_once(&g_axs_origOnce, ^{
        g_axs_origPlaySystemSound =
            (AxS_PlaySystemSoundFn)dlsym(RTLD_NEXT, "AudioServicesPlaySystemSound");
        g_axs_origPlayAlertSound =
            (AxS_PlaySystemSoundFn)dlsym(RTLD_NEXT, "AudioServicesPlayAlertSound");
        // 私有但长期稳定的显式振动入口；RTLD_NEXT 取不到时再用 RTLD_DEFAULT 兜底。
        g_axs_origPlaySystemSoundWithVibration =
            (AxS_PlaySystemSoundWithVibrationFn)dlsym(RTLD_NEXT,
                                                       "AudioServicesPlaySystemSoundWithVibration");
        if (!g_axs_origPlaySystemSoundWithVibration) {
            g_axs_origPlaySystemSoundWithVibration =
                (AxS_PlaySystemSoundWithVibrationFn)dlsym(RTLD_DEFAULT,
                                                           "AudioServicesPlaySystemSoundWithVibration");
        }
        axs_yincamera_log(@"[photo] AudioServices 原函数解析: SystemSound=%p AlertSound=%p WithVibration=%p",
                          (void *)g_axs_origPlaySystemSound, (void *)g_axs_origPlayAlertSound,
                          (void *)g_axs_origPlaySystemSoundWithVibration);
    });
}

// 核心判定：是否应吞掉本次系统声音。
static BOOL axs_audio_shouldBlock(SystemSoundID sid) {
    if (!g_axs_silentEnabled) return NO;
    int64_t trig = g_axs_photoTriggerNs;
    if (trig == 0) return NO;
    if (axs_audio_now_ns() - trig > kAxSPhotoWindowNs) return NO;
    if (axs_audio_isVibrationID(sid)) return NO;  // 振动放行
    return YES;
}

static void axs_audio_recordBlocked(SystemSoundID sid) {
    int idx = g_axs_blockedCount % kAxSBlockedCap;
    g_axs_blockedIDs[idx] = (uint32_t)sid;
    g_axs_blockedCount++;
}

// replacement：签名必须与 AudioServicesPlaySystemSound 完全一致。
static void axs_PlaySystemSound(SystemSoundID sid) {
    if (axs_audio_shouldBlock(sid)) {
        axs_audio_recordBlocked(sid);
        return;  // 吞掉快门声，不调用原实现
    }
    axs_audio_ensureOrig();
    if (g_axs_origPlaySystemSound) {
        g_axs_origPlaySystemSound(sid);
    }
}

static void axs_PlayAlertSound(SystemSoundID sid) {
    if (axs_audio_shouldBlock(sid)) {
        axs_audio_recordBlocked(sid);
        return;
    }
    axs_audio_ensureOrig();
    if (g_axs_origPlayAlertSound) {
        g_axs_origPlayAlertSound(sid);
    } else if (g_axs_origPlaySystemSound) {
        g_axs_origPlaySystemSound(sid);
    }
}

AXS_DYLD_INTERPOSE(axs_PlaySystemSound, AudioServicesPlaySystemSound)
AXS_DYLD_INTERPOSE(axs_PlayAlertSound, AudioServicesPlayAlertSound)

#pragma mark - 对外接口

void axs_yincamera_audioHookMarkPhotoTrigger(void) {
    g_axs_photoTriggerNs = axs_audio_now_ns();
}

void axs_yincamera_audioHookClearWindow(void) {
    g_axs_photoTriggerNs = 0;
}

void axs_yincamera_audioHookSetSilentEnabled(BOOL enabled) {
    g_axs_silentEnabled = enabled ? 1 : 0;
}

NSArray<NSNumber *> *axs_yincamera_audioHookDrainBlockedIDs(void) {
    int total = g_axs_blockedCount;
    int n = total < kAxSBlockedCap ? total : kAxSBlockedCap;
    NSMutableArray<NSNumber *> *out = [NSMutableArray arrayWithCapacity:n];
    int start = total - n;  // 环形缓冲里最早的有效项
    for (int i = 0; i < n; i++) {
        int idx = (start + i) % kAxSBlockedCap;
        [out addObject:@(g_axs_blockedIDs[idx])];
    }
    g_axs_blockedCount = 0;
    return out;
}

BOOL axs_yincamera_audioHookIsActive(void) {
    // __interpose 段在镜像加载时由 dyld 注册；本函数被调用即说明 dylib 已加载。
    return YES;
}

void axs_yincamera_playVibration(void) {
    // 系统级振动，不依赖 UIWindow / 前台 App，SpringBoard 进程可靠。
    // 4095 为标准 kSystemSoundID_Vibrate；若该 ID 在个别系统无效，回退 1352。
    @try {
        AudioServicesPlaySystemSound(4095);
        // 1352 作为补充振动（部分 iOS 版本 4095 不振、1352 振）。
        // 两者间隔极短，系统会合并为一次触觉反馈，不会振两次。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @try { AudioServicesPlaySystemSound(1352); } @catch (__unused NSException *e) {}
        });
    } @catch (__unused NSException *e) {}
}

BOOL axs_yincamera_playSystemSoundDirect(SystemSoundID sid) {
    // 确保拿到 AudioToolbox 真实实现（RTLD_NEXT 在 interpose 上下文由 dyld 特殊处理，
    // 返回被重绑定符号的原始实现）。
    axs_audio_ensureOrig();
    if (g_axs_origPlaySystemSound) {
        @try {
            g_axs_origPlaySystemSound(sid);
            return YES;
        } @catch (__unused NSException *e) {
            return NO;
        }
    }
    // 兜底：直接走动态绑定（若 __interpose 未生效，这就是真实函数）。
    @try {
        AudioServicesPlaySystemSound(sid);
        return YES;
    } @catch (__unused NSException *e) {
        return NO;
    }
}

BOOL axs_yincamera_playSystemVibrationDirect(void) {
    // v5.8.2：主用 1519（同机 SneakyCam 在 iOS17/SpringBoard 真机验证可触发振动），
    // 旧版只用 4095(kSystemSoundID_Vibrate) 在部分 SpringBoard 场景不产生物理振动。
    return axs_yincamera_playSystemSoundDirect(1519);
}

BOOL axs_yincamera_playAlertSoundDirect(SystemSoundID sid) {
    // v5.8.4：警报级系统声音直调。PlayAlertSound 走更高优先级的警报通道，
    // 在录音会话抑制普通 PlaySystemSound 触觉时，作为额外的强制反馈通道。
    axs_audio_ensureOrig();
    if (g_axs_origPlayAlertSound) {
        @try {
            g_axs_origPlayAlertSound(sid);
            return YES;
        } @catch (__unused NSException *e) {
            return NO;
        }
    }
    @try {
        AudioServicesPlayAlertSound(sid);
        return YES;
    } @catch (__unused NSException *e) {
        return NO;
    }
}

BOOL axs_yincamera_playHapticPatternDirect(NSArray<NSNumber *> *onOffMs, double intensity) {
    // v5.8.3：显式振动模式。VibePattern 为 [BOOL 是否振动, 毫秒时长, ...] 交替序列。
    // 该入口直接携带振动模式字典，作为录音会话抑制普通系统声音时的强制兜底通道。
    if (!onOffMs || onOffMs.count == 0) return NO;
    axs_audio_ensureOrig();
    if (!g_axs_origPlaySystemSoundWithVibration) {
        axs_yincamera_log(@"[haptic] 显式振动通道不可用（符号未解析到）");
        return NO;
    }
    @try {
        NSMutableArray *pattern = [NSMutableArray arrayWithCapacity:onOffMs.count * 2];
        for (NSUInteger i = 0; i < onOffMs.count; i++) {
            BOOL on = (i % 2 == 0);  // 偶数位=振动，奇数位=停顿
            double ms = [onOffMs[i] doubleValue];
            if (ms <= 0) ms = on ? 120.0 : 40.0;
            [pattern addObject:@(on)];
            [pattern addObject:@(ms)];
        }
        double level = intensity;
        if (level <= 0) level = 1.0;
        if (level > 1.0) level = 1.0;
        NSDictionary *vibe = @{@"VibePattern": pattern,
                               @"Intensity": @(level)};
        OSStatus st = g_axs_origPlaySystemSoundWithVibration(
            kSystemSoundID_Vibrate, NULL, (__bridge CFDictionaryRef)vibe);
        axs_yincamera_log(@"[haptic] 显式振动模式已调用 status=%d 强度=%.2f 段数=%lu",
                          (int)st, level, (unsigned long)onOffMs.count);
        return (st == noErr);
    } @catch (NSException *e) {
        axs_yincamera_log(@"[haptic] 显式振动模式异常: %@", e.reason);
        return NO;
    }
}
