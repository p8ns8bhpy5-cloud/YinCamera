#pragma once

#import <Foundation/Foundation.h>

// 插件安装入口：在被注入进程启动时调用一次。
//  - SpringBoard：音量键手势 + AVCaptureSession 采集（拍照/录像）；
//  - mediaserverd/cameracaptured/replayd：服务端 FigCapture 保活 hook
//    （见 AxsYinCameraDaemonHook），阻止后台/锁屏时相机被系统撤销。
@interface AxsYinCameraController : NSObject

+ (void)axs_yincamera_install;

@end
