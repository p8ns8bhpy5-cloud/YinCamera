#pragma once

#import <Foundation/Foundation.h>

// =============================================================================
//  AxsYinCameraDaemonHook —— 相机守护进程（mediaserverd / cameracaptured /
//  Celestial / replayd）内的“服务端保活”hook。
//
//  背景（Jamf 公开研究 + 同机 SneakyCam/K2gecamen 实证）：
//  客户端进程（这里是 SpringBoard）切到后台/锁屏时，mediaserverd 会收到
//  FigCaptureClientSessionMonitor 的状态更新并撤销该客户端的相机访问，
//  表现为 AVCaptureSession 被 reason=1（VideoDeviceNotAvailableInBackground）
//  打断、startRunning 静默失败。撤销决策发生在 mediaserverd 服务端，因此
//  必须把 hook 装进守护进程，而不是只装在 SpringBoard 客户端。
//
//  做法（原创实现，纯 runtime method_setImplementation，不链接 CydiaSubstrate）：
//   - hook -[FigCaptureClientSessionMonitor _updateClientStateCondition:newValue:]
//     （以及 SessionMonitorClient / ApplicationStateMonitorClient 等同族类），
//     在总开关开启、且客户端是 SpringBoard（或无法识别客户端）时吞掉状态上报，
//     让 mediaserverd 不知道采集端进入后台，从而不撤销相机；
//   - hook hasBackgroundCameraAccess 强置 YES；
//   - 私有类随 Celestial 惰性加载，故安装后按 1/3/8/15/30 秒幂等重试，
//     并在每次收到采集通知时由 Controller 触发一次 rescan 兜底。
// =============================================================================

@interface AxsYinCameraDaemonHook : NSObject

+ (instancetype)axs_yincamera_shared;

// 守护进程启动后调用一次：立即扫描安装，并安排惰性加载重试。幂等。
- (void)axs_yincamera_install;

// 立即重新扫描/补装（采集前通知触发，兜底 Celestial 延迟加载）。幂等。
- (void)axs_yincamera_rescan;

// 守护进程侧诊断：进程身份、总开关、扫描到的 FigCapture 类、hook 命中计数。
- (void)axs_yincamera_runDiagnostics;

@end
