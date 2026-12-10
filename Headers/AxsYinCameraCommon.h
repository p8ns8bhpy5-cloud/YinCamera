#pragma once

#import <Foundation/Foundation.h>

// 主 dylib（SpringBoard 进程）与控制中心 CC bundle（ControlCenter 进程）之间
// 的跨进程 Darwin 通知名。Darwin 通知不携带 userInfo，状态一律走状态文件。

static NSString *const AxsYinCameraNotifyToggleVideo  = @"com.axs.yincamera.toggleVideo";
static NSString *const AxsYinCameraNotifyStartVideo   = @"com.axs.yincamera.startVideo";
static NSString *const AxsYinCameraNotifyStopVideo    = @"com.axs.yincamera.stopVideo";
static NSString *const AxsYinCameraNotifyCapturePhoto = @"com.axs.yincamera.capturePhoto";
static NSString *const AxsYinCameraNotifyToggleAudio  = @"com.axs.yincamera.toggleAudio";
static NSString *const AxsYinCameraNotifyStartAudio   = @"com.axs.yincamera.startAudio";
static NSString *const AxsYinCameraNotifyStopAudio     = @"com.axs.yincamera.stopAudio";
static NSString *const AxsYinCameraNotifyDiagnose      = @"com.axs.yincamera.diagnose";
static NSString *const AxsYinCameraNotifyPing          = @"com.axs.yincamera.ping";
static NSString *const AxsYinCameraNotifyState         = @"com.axs.yincamera.state";
// 采集前保活兜底：SB 手势/面板触发时广播，守护进程收到后立即补扫一次 FigCapture hook。
static NSString *const AxsYinCameraNotifyEnsureHook    = @"com.axs.yincamera.ensureHook";

// 跨进程共享状态文件（CC 模块启动时读取初始状态，主 dylib 状态变化时覆写）。
static NSString *const AxsYinCameraStatePath = @"/var/mobile/Library/YinCamera.state.plist";

// 状态字典键。
static NSString *const AxsYinCameraStateVideo = @"video";
static NSString *const AxsYinCameraStateAudio = @"audio";
// 录像归属进程 PID：双进程竞争录像时区分本进程与对端（mediaserverd/SpringBoard）。
static NSString *const AxsYinCameraStateVideoOwner = @"videoOwner";
