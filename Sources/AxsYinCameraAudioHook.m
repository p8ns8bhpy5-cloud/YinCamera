#import "AxsYinCameraAudioHook.h"
#import "AxsYinCameraTrace.h"
#import <dlfcn.h>

// 直接解析 AudioToolbox 真实实现，避免本镜像内任何重绑定影响振动调用。
typedef void (*AxS_PlaySystemSoundFn)(SystemSoundID);
typedef OSStatus (*AxS_PlaySystemSoundWithVibrationFn)(SystemSoundID, void *, CFDictionaryRef);
static AxS_PlaySystemSoundFn g_axs_origPlaySystemSound = NULL;
static AxS_PlaySystemSoundFn g_axs_origPlayAlertSound = NULL;
static AxS_PlaySystemSoundWithVibrationFn g_axs_origPlaySystemSoundWithVibration = NULL;
static dispatch_once_t g_axs_origOnce;

static void axs_yincamera_ensureAudioOrig(void) {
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
        axs_yincamera_log(@"[haptic] AudioServices 原函数解析: SystemSound=%p AlertSound=%p WithVibration=%p",
                          (void *)g_axs_origPlaySystemSound, (void *)g_axs_origPlayAlertSound,
                          (void *)g_axs_origPlaySystemSoundWithVibration);
    });
}

BOOL axs_yincamera_playSystemSoundDirect(SystemSoundID sid) {
    axs_yincamera_ensureAudioOrig();
    if (g_axs_origPlaySystemSound) {
        @try {
            g_axs_origPlaySystemSound(sid);
            return YES;
        } @catch (__unused NSException *e) {
            return NO;
        }
    }
    // 兜底：直接走动态绑定。
    @try {
        AudioServicesPlaySystemSound(sid);
        return YES;
    } @catch (__unused NSException *e) {
        return NO;
    }
}

BOOL axs_yincamera_playAlertSoundDirect(SystemSoundID sid) {
    axs_yincamera_ensureAudioOrig();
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
    // VibePattern 为 [BOOL 是否振动, 毫秒时长, ...] 交替序列。
    if (!onOffMs || onOffMs.count == 0) return NO;
    axs_yincamera_ensureAudioOrig();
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
        return (st == noErr);
    } @catch (NSException *e) {
        axs_yincamera_log(@"[haptic] 显式振动模式异常: %@", e.reason);
        return NO;
    }
}
