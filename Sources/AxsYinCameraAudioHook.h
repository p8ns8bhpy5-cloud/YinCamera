#pragma once

#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>

// =============================================================================
//  AxsYinCameraAudioHook — 系统声音 / 触觉的直接调用通道
//
//  通过 dlsym 解析 AudioToolbox 真实实现，不依赖 UIWindow / 前台 App，
//  在 SpringBoard 进程以及录像录音会话下都可尝试触发振动。
//  所有入口均为 best-effort：符号缺失或调用失败时安全返回 NO，绝不影响录像。
// =============================================================================

// 直接播放指定系统声音 ID（如 1519 振动），返回是否成功拿到并调用原始函数。
BOOL axs_yincamera_playSystemSoundDirect(SystemSoundID sid);

// 直接播放警报级系统声音（PlayAlertSound 优先级高于普通系统声音）。
BOOL axs_yincamera_playAlertSoundDirect(SystemSoundID sid);

// 显式振动模式（私有 AudioServicesPlaySystemSoundWithVibration）。
// 传入 VibePattern（[BOOL 是否振动, 毫秒时长, ...] 交替）与 Intensity(0~1)，
// 直接驱动 Taptic Engine，作为录音会话抑制普通系统振动时的强制兜底。
BOOL axs_yincamera_playHapticPatternDirect(NSArray<NSNumber *> *onOffMs, double intensity);
