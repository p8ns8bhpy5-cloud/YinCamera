#pragma once

#import <Foundation/Foundation.h>

// 录像时隐藏系统隐私指示器（iOS14+ 状态栏绿点=摄像头 / 橙点=麦克风，
// 以及控制中心顶部“正在使用相机/麦克风”提示）。
//
// 仅在 SpringBoard 进程安装；纯 runtime method_setImplementation，不链接
// CydiaSubstrate。三层防御，任一层命中即可隐藏，全部失败也不影响宿主：
//   1) SBSensorActivityDataProvider 数据源 getter（状态栏圆点 + 控制中心的共同源头）；
//   2) CCUISensorActivityDataProvider 控制中心数据 getter（控制中心顶部列表兜底）；
//   3) SBRecordingIndicatorViewController 圆点视图可见性（状态栏/灵动岛/独立窗视觉兜底）。
//
// 只在“偏好开关开启 且 本插件正在录像”时干预；其余时刻所有 hook 原样透传。
@interface AxsYinCameraIndicatorHook : NSObject

+ (instancetype)axs_yincamera_shared;

// 幂等安装（内部带类延迟加载重试）。仅 SpringBoard 进程有效。
- (void)axs_yincamera_install;

@end
