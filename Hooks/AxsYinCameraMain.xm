// =============================================================================
//  AxsYinCameraMain.xm — 隐相机入口（rootless / roothide，双进程注入）
//
//  同一 dylib 经 AxsYinCamera.plist 的 Filter 注入两类进程：
//    - SpringBoard：音量键手势 + AVCaptureSession 采集（延迟 8s，等桌面启动完成）；
//    - mediaserverd / cameracaptured / Celestial / replayd：服务端 FigCapture
//      保活 hook（延迟 1s，尽早拦截后台撤销）。
//
//  %ctor 只做一件事：把安装动作调度到后台队列，绝不在 dyld 加载瞬间做
//  runtime swizzle / UIKit 对象创建。所有 hook 由 Controller 分段执行、逐段
//  @try 容错，任一段失败只丢该段功能并写日志，不影响宿主进程。
//
//  本文件只使用 Logos 的 %ctor，不使用 %hook；dylib 不引用 MSHookMessageEx、
//  不链接 CydiaSubstrate，可在 NathanLR + ElleKit 正常注入。
// =============================================================================

#import <UIKit/UIKit.h>
#import "AxsYinCameraController.h"
#import "AxsYinCameraTrace.h"
#import <unistd.h>

%ctor {
    @autoreleasepool {
        // 早期标记：dylib 一被加载（尚未执行任何安装逻辑）就立即写日志。
        // 作用：下一条日志即可分辨“守护进程未被注入”（无 [MS] [ctor] 行）
        // 与“注入了但安装阶段崩溃”（有 [ctor] 行、无 [install] 行）。
        axs_yincamera_log(@"[ctor] dylib 已加载 pid=%d uid=%d", (int)getpid(), (int)getuid());

        BOOL isSpringBoard = axs_yincamera_isSpringBoardProc();
        int64_t delayNs = (int64_t)((isSpringBoard ? 8.0 : 1.0) * NSEC_PER_SEC);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delayNs),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            [AxsYinCameraController axs_yincamera_install];
        });
    }
}
