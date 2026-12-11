#pragma once

#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>

// =============================================================================
//  AxsYinCameraAudioHook — 快门声底层拦截（v5.6 新增）
//
//  背景：iOS17 上 +[AVCaptureDevice setShutterSound:] 在 SpringBoard 进程
//  respondsToSelector=NO（方法已移除/不暴露），纯 OC 开关无法静音。系统快门声
//  最终由 AVFoundation/Celestial 内部调用 AudioServicesPlaySystemSound 播放。
//
//  方案：用 dyld 原生 __DATA,__interpose 段全局重绑定 AudioServices 播放函数
//  （dyld 原生支持 arm64e chained fixups，不依赖 fishhook / CydiaSubstrate）。
//  拍照时间窗内吞掉快门音效；振动类 soundID 白名单放行，避免误伤触觉反馈。
//
//  线程安全：拦截函数可能在系统音频线程被调用，因此只读写 volatile 全局标志，
//  不做 ObjC 消息 / 文件 IO；被吞掉的 soundID 写入环形缓冲，由 Recorder 在
//  拍照结束后 drain 并写日志，便于真机定位真实快门 ID。
// =============================================================================

// 拍照前调用：开启一个短时间窗（约 2s），窗内非振动音效被吞。
void axs_yincamera_audioHookMarkPhotoTrigger(void);

// 拍照结束后调用：立即关闭时间窗（可选，不调则 2s 后自动过期）。
void axs_yincamera_audioHookClearWindow(void);

// 由 Recorder 在每次拍照前根据偏好设置：总开关 + photoSilent 均开启才拦截。
void axs_yincamera_audioHookSetSilentEnabled(BOOL enabled);

// 取出并清空本次拍照期间被拦截的 soundID（用于日志诊断）。
NSArray<NSNumber *> *axs_yincamera_audioHookDrainBlockedIDs(void);

// 拦截器是否已随 dylib 加载注册（__interpose 为编译期注册，加载即生效）。
BOOL axs_yincamera_audioHookIsActive(void);

// 系统级振动（不依赖 UIWindow，SpringBoard 进程可用）。
// 优先 AudioServicesPlaySystemSound(kSystemSoundID_Vibrate=4095)，
// 失败/无效时回退历史振动 ID 1352。
void axs_yincamera_playVibration(void);

// 直接调用 AudioToolbox 真实实现播放指定系统声音（绕过本 dylib 的 __interpose 重绑定，
// 避免振动调用被自身拦截链影响）。返回是否成功拿到原始函数指针并调用。
BOOL axs_yincamera_playSystemSoundDirect(SystemSoundID sid);

// 直接调用 AudioToolbox 真实实现播放系统振动（绕过本 dylib 的 __interpose 重绑定，
// 避免振动调用被自身拦截链影响）。v5.8.2 起主用 1519（同机 SneakyCam 真机验证有效），
// 4095 标准振动由调用方按需补充。返回是否成功拿到原始函数指针。
BOOL axs_yincamera_playSystemVibrationDirect(void);

// v5.8.4：直接调用 AudioToolbox 原始 PlayAlertSound（警报级，优先级高于普通系统声音），
// 绕过本 dylib 的 __interpose。返回是否成功拿到并调用原始函数。
BOOL axs_yincamera_playAlertSoundDirect(SystemSoundID sid);

// v5.8.3：显式振动模式通道（私有 AudioServicesPlaySystemSoundWithVibration）。
// 传入 VibePattern（[BOOL 是否振动, 毫秒时长, ...] 交替）与 Intensity(0~1)，
// 直接驱动 Taptic Engine，作为“录音会话抑制普通系统振动”时的强制兜底。
// 内部 dlsym 解析，拿不到符号时安全返回 NO，绝不影响其它通道。
BOOL axs_yincamera_playHapticPatternDirect(NSArray<NSNumber *> *onOffMs, double intensity);
