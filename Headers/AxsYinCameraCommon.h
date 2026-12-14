#pragma once

#import <Foundation/Foundation.h>

// 跨进程共享状态文件：双进程竞争录像时区分归属、孤儿会话自愈。
static NSString *const AxsYinCameraStatePath = @"/var/mobile/Library/YinCamera.state.plist";

// 状态字典键。
static NSString *const AxsYinCameraStateVideo = @"video";
// 录像归属进程 PID：双进程竞争录像时区分本进程与对端（mediaserverd/SpringBoard）。
static NSString *const AxsYinCameraStateVideoOwner = @"videoOwner";

// 采集前保活兜底：SB 手势触发时广播，守护进程收到后立即补扫一次 FigCapture hook。
static NSString *const AxsYinCameraNotifyEnsureHook = @"com.axs.yincamera.ensureHook";

// 录像状态文件变更：SpringBoard 每次 broadcastState 写盘后 post，守护进程收到后
// 立即刷新“是否正在录像”缓存，避免在高频相机状态 hook 里反复读磁盘（省电）。
static NSString *const AxsYinCameraNotifyStateChanged = @"com.axs.yincamera.state-changed";
