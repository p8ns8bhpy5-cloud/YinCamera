#import "AxsYinCameraRootListController.h"
#import "AxsYinCameraPreferences.h"
#import "AxsYinCameraCommon.h"
#import "AxsYinCameraTrace.h"
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>

@interface AxsYinCameraRootListController ()
@end

// iOS SDK 将 system() 标记为 unavailable，且不同越狱环境 killall 位置不同，
// 因此全部运行时解析，编译期不直接引用 system / 私有重启接口，避免编译失败。
static void axs_yincamera_respringNow(void) {
    typedef int (*axs_system_fn)(const char *);
    axs_system_fn systemFn = (axs_system_fn)dlsym(RTLD_DEFAULT, "system");
    if (systemFn) {
        // 短路链：先找 PATH 中的 killall，再试 rootless 与系统绝对路径，
        // 用 || 保证只在第一个可用时执行一次，避免重复 kill 到重启中的 SpringBoard。
        int rc = systemFn("killall SpringBoard 2>/dev/null || "
                          "/var/jb/usr/bin/killall SpringBoard 2>/dev/null || "
                          "/usr/bin/killall SpringBoard 2>/dev/null");
        if (rc == 0) return;
    }
    // 兜底：SpringBoardServices 私有重启接口（系统提供且可加载时）。
    void *sbs = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices",
                       RTLD_NOW);
    if (sbs) {
        typedef void (*axs_relaunch_fn)(void);
        axs_relaunch_fn relaunch = (axs_relaunch_fn)dlsym(sbs, "SBSRelaunchSpringBoard");
        if (relaunch) relaunch();
    }
}

@implementation AxsYinCameraRootListController

- (NSMutableArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [[self loadSpecifiersFromPlistName:@"AxsYinCameraRoot"
                                                  target:self] mutableCopy];
    }
    return _specifiers;
}

#pragma mark - 偏好读写（面板是唯一写入方，原子写 plist 并广播变更）

- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (key.length == 0) return nil;
    return axs_yincamera_readPreferences()[key] ?: [specifier propertyForKey:@"default"];
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (key.length == 0) return;
    NSError *error = nil;
    if (!axs_yincamera_writePreference(key, value, &error)) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"设置未保存"
            message:error.localizedDescription ?: @"请检查配置文件路径和写入权限。"
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        [self reloadSpecifiers];
    }
}

#pragma mark - Darwin 通知与日志

- (void)axs_yincamera_postNotification:(NSString *)name {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                        (__bridge CFStringRef)name, NULL, NULL, YES);
}

- (NSString *)axs_yincamera_logTail:(NSUInteger)lineCount {
    NSString *content = [NSString stringWithContentsOfFile:AxsYinCameraLogPath
                                                  encoding:NSUTF8StringEncoding error:nil];
    if (!content.length) return nil;
    NSArray<NSString *> *lines = [content componentsSeparatedByString:@"\n"];
    NSMutableArray<NSString *> *tail = [NSMutableArray array];
    for (NSInteger i = (NSInteger)lines.count - 1; i >= 0 && tail.count < lineCount; i--) {
        if (lines[i].length > 0) [tail insertObject:lines[i] atIndex:0];
    }
    return [tail componentsJoinedByString:@"\n"];
}

- (void)axs_yincamera_showAlertTitle:(NSString *)title message:(NSString *)message {
    if (!self.isViewLoaded || !self.view.window) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
        message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - 测试按钮（Darwin 通知 → SpringBoard 内 Tweak 执行）

- (void)axs_yincamera_testPhoto:(id)sender {
    [self axs_yincamera_postNotification:AxsYinCameraNotifyCapturePhoto];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        NSString *tail = [self axs_yincamera_logTail:14];
        NSString *message = tail.length
            ? [NSString stringWithFormat:@"已发送【拍照】指令，最近日志：\n\n%@\n\n照片目录：/var/mobile/Media/Camera", tail]
            : @"已发送【拍照】指令，但暂未读到日志。\n\n请依次确认：\n1. 已安装并注销/重启，插件注入 SpringBoard\n2. 已打开「启用隐相机」和「允许拍照」\n3. 用 Filza 查看 /var/mobile/Media/Camera\n4. 日志文件 /var/mobile/Library/YinCamera.log";
        [self axs_yincamera_showAlertTitle:@"测试拍照" message:message];
    });
}

- (void)axs_yincamera_testVideo:(id)sender {
    [self axs_yincamera_postNotification:AxsYinCameraNotifyToggleVideo];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        NSString *tail = [self axs_yincamera_logTail:14];
        NSString *message = tail.length
            ? [NSString stringWithFormat:@"已发送【录像开关】指令（再点一次可停止），最近日志：\n\n%@\n\n视频目录：/var/mobile/Media/Camera", tail]
            : @"已发送【录像开关】指令，但暂未读到日志。\n\n请依次确认：\n1. 已安装并注销/重启，插件注入 SpringBoard\n2. 已打开「启用隐相机」和「允许录像」\n3. 用 Filza 查看 /var/mobile/Media/Camera\n4. 日志文件 /var/mobile/Library/YinCamera.log";
        [self axs_yincamera_showAlertTitle:@"测试录像" message:message];
    });
}

- (void)axs_yincamera_runDiagnostics:(id)sender {
    // 先发心跳确认各进程存活，再发诊断（结果写入日志）。
    [self axs_yincamera_postNotification:AxsYinCameraNotifyPing];
    [self axs_yincamera_postNotification:AxsYinCameraNotifyDiagnose];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        NSString *tail = [self axs_yincamera_logTail:20];
        NSString *message = tail.length
            ? [NSString stringWithFormat:@"诊断已执行，最近日志：\n\n%@", tail]
            : @"诊断已发送，但暂未读到日志。请确认插件已注入 SpringBoard，必要时注销桌面后再试。";
        [self axs_yincamera_showAlertTitle:@"运行诊断" message:message];
    });
}

- (void)axs_yincamera_showLog:(id)sender {
    NSString *tail = [self axs_yincamera_logTail:40];
    NSString *message = tail.length
        ? [NSString stringWithFormat:@"日志尾部（最近 40 行）：\n\n%@", tail]
        : @"还没有日志文件。\n\n请先打开「启用隐相机」，点一次「测试拍照 / 测试录像」，或注销桌面后再查看。\n日志路径：/var/mobile/Library/YinCamera.log";
    [self axs_yincamera_showAlertTitle:@"查看日志" message:message];
}

#pragma mark - 维护操作

- (void)axs_yincamera_resetSettings:(id)sender {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"重置全部设置"
        message:@"将清除隐相机的所有自定义配置并恢复默认值，确定继续吗？"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"重置" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        NSString *path = axs_yincamera_preferencesPath();
        if (path.length) {
            [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        }
        NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:AxsYinCameraPreferencesDomain];
        [defaults removePersistentDomainForName:AxsYinCameraPreferencesDomain];
        [defaults synchronize];
        [self axs_yincamera_postNotification:AxsYinCameraPreferencesChanged];
        [self reloadSpecifiers];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)axs_yincamera_respring:(id)sender {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"注销桌面"
        message:@"将立即注销 SpringBoard（桌面会重启），用于让插件与设置完全生效。确定继续吗？"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"注销" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            axs_yincamera_respringNow();
        });
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
