#pragma once

#import <Foundation/Foundation.h>

// 插件安装入口：在被注入进程（SpringBoard）启动时调用一次。
// 负责加载配置、注册外部触发 Darwin 通知、挂接 AVCaptureSession 防断流、
// 运行时探测并挂接音量键候选方法。
@interface AxsYinCameraController : NSObject

+ (void)axs_yincamera_install;

@end

// 相机策略补丁（v12）：hook Celestial 私有监控类吞掉后台状态上报 +
// ReplayKit hasBackgroundCameraAccess=YES。私有类惰性加载，此函数可反复调用
// （每个补丁点独立记录命中状态，全部命中后自动跳过）。Recorder 在每次
// 建会话/收到打断时调用，保证会话 startRunning 前补丁就位。
void axs_yincamera_installPolicyPatch(void);
