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
//  做法（纯 runtime method_setImplementation，不链接 CydiaSubstrate，兼容
//  NathanLR+ElleKit(iOS17) 与 Dopamine+ElleKit(iOS16)）：
//   - hook -[FigCaptureClientSessionMonitor _updateClientStateCondition:newValue:]
//     （以及 SessionMonitorClient / ApplicationStateMonitorClient 等同族类），
//     在总开关开启、且客户端是 SpringBoard（或无法识别客户端）时吞掉状态上报，
//     让 mediaserverd 不知道采集端进入后台，从而不撤销相机。
//     该 selector 仅 iOS15 及更早 / iOS17+ 存在；iOS16 状态机移除了它，运行时
//     “存在才挂”，自动跳过。
//   - hook hasBackgroundCameraAccess 强置 YES——这是 iOS16 后台保活的核心 hook 点
//     （iOS16 在 FigCaptureClientSessionMonitorClient，iOS17+ 在
//     FigCaptureClientApplicationStateMonitorClient，均在 FigCapture 扫描范围内）；
//   - hook deviceLocked / setDeviceLocked: 让服务端认为设备未锁定，覆盖锁屏场景
//     （iOS16 若无此二 selector 则自动跳过）；
//   - 私有类随 Celestial/CMCapture 惰性加载：安装后立即扫描 + 1/3/8/15/30 秒幂等
//     重试，并注册 _dyld_register_func_for_add_image 事件驱动补扫；每次收到采集
//     通知时由 Controller 再触发一次 rescan 兜底。
//
//  跨版本身份门控（v5.10.12 起，不可回退）：所有 bridge 都先按 applicationID 精确
//  分类——明确 com.apple.springboard 采集端才干预；明确的其它 App（含系统相机
//  com.apple.camera）一律透传原 IMP；身份未知仅在插件确实录像时保守干预，否则
//  fail-open 透传。绝不能对所有客户端强返后台权限，否则系统相机切后台不释放相机、
//  状态栏绿点常亮（v5.10.12 修复的回归）。
// =============================================================================

@interface AxsYinCameraDaemonHook : NSObject

+ (instancetype)axs_yincamera_shared;

// 守护进程启动后调用一次：立即扫描安装，并安排惰性加载重试。幂等。
- (void)axs_yincamera_install;

// 立即重新扫描/补装（采集前通知触发，兜底 Celestial 延迟加载）。幂等。
- (void)axs_yincamera_rescan;

@end
