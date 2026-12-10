// =============================================================================
//  AxsYinCameraMain.xm — 隐相机（SpringBoard 注入，rootless / roothide）
//
//  加固版注入策略（对标成熟后台拍摄插件的通用架构，代码原创）：
//  - %ctor 只做一件事：把安装动作调度到 SpringBoard 启动完成之后的后台队列，
//    绝不在 dyld 加载瞬间做 runtime swizzle / UIKit 对象创建。
//  - 所有 hook 步骤由 Controller 分段执行、逐段 @try 容错，任一段失败只丢
//    该段功能并写日志，不影响 SpringBoard 继续启动。
//  - 本文件只使用 Logos 的 %ctor，不使用 %hook；dylib 不引用 MSHookMessageEx、
//    不链接 CydiaSubstrate，可在 NathanLR + ElleKit 正常注入。
// =============================================================================

#import <UIKit/UIKit.h>
#import "AxsYinCameraController.h"
#import "AxsYinCameraTrace.h"
#import <unistd.h>

%ctor {
    @autoreleasepool {
        // v10 早期标记：dylib 一被加载（尚未执行任何安装逻辑）就立即写日志。
        // 作用：下一条日志即可分辨"守护进程未被 ElleKit 注入"（无 [MS] [ctor] 行）
        // 与"注入了但安装阶段崩溃"（有 [ctor] 行、无 [install] 行）。
        axs_yincamera_log(@"[ctor] dylib 已加载 pid=%d uid=%d", (int)getpid(), (int)getuid());
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            [AxsYinCameraController axs_yincamera_install];
        });
    }
}
