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
        [self axs_yincamera_refreshChoiceTitles];
    }
    return _specifiers;
}

#pragma mark - 选择类设置（actionSheet，替代会闪退的 PSLinkListCell 子列表）

// 各 choiceKind 的可选项：@[ @[显示名, 存储值], ... ]。
- (NSArray<NSArray *> *)axs_yincamera_choicesForKind:(NSString *)kind {
    if ([kind isEqualToString:@"camera"]) {
        return @[@[@"后置摄像头", @0], @[@"前置摄像头", @1]];
    }
    // 双击“切换摄像头”绑定到哪个音量键。
    if ([kind isEqualToString:@"doubleCameraKey"]) {
        return @[@[@"音量上键", @"up"],
                 @[@"音量下键", @"down"],
                 @[@"关闭（不绑定）", @"none"]];
    }
    // 长按“录像开关”绑定到哪个音量键。
    if ([kind isEqualToString:@"longVideoKey"]) {
        return @[@[@"音量上键", @"up"],
                 @[@"音量下键", @"down"],
                 @[@"关闭（不绑定）", @"none"]];
    }
    return @[];
}

- (NSString *)axs_yincamera_displayNameForKind:(NSString *)kind value:(id)value {
    for (NSArray *pair in [self axs_yincamera_choicesForKind:kind]) {
        id stored = pair[1];
        if ([stored isKindOfClass:[NSNumber class]] && [value isKindOfClass:[NSNumber class]]) {
            if ([stored intValue] == [value intValue]) return pair[0];
        } else if ([stored isEqual:value]) {
            return pair[0];
        }
    }
    return [NSString stringWithFormat:@"%@", value];
}

// 遍历 specifiers，把选择按钮的标题更新为“标签：当前值”。
- (void)axs_yincamera_refreshChoiceTitles {
    NSDictionary *prefs = axs_yincamera_readPreferences();
    for (PSSpecifier *spec in _specifiers) {
        NSString *kind = [spec propertyForKey:@"choiceKind"];
        if (kind.length == 0) continue;
        NSString *key = [spec propertyForKey:@"key"];
        id value = prefs[key] ?: [spec propertyForKey:@"default"];
        NSString *display = [self axs_yincamera_displayNameForKind:kind value:value];
        NSString *base = [spec propertyForKey:@"label"] ?: spec.name ?: @"";
        // 去掉旧的“：xxx”后缀，避免重复追加。
        NSRange colon = [base rangeOfString:@"："];
        if (colon.location != NSNotFound) base = [base substringToIndex:colon.location];
        [spec setName:[NSString stringWithFormat:@"%@：%@", base, display]];
    }
}

// 点击选择按钮：弹出 actionSheet，选择后写偏好并刷新标题。
- (void)axs_yincamera_chooseValue:(PSSpecifier *)spec {
    NSString *kind = [spec propertyForKey:@"choiceKind"];
    NSString *key = [spec propertyForKey:@"key"];
    NSArray<NSArray *> *choices = [self axs_yincamera_choicesForKind:kind];
    if (kind.length == 0 || key.length == 0 || choices.count == 0) return;

    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:spec.name
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    // iPad 适配：actionSheet 需要 popover 锚点，否则崩溃。
    if (sheet.popoverPresentationController) {
        sheet.popoverPresentationController.sourceView = self.view;
        sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds),
                                                                   CGRectGetMidY(self.view.bounds), 1, 1);
        sheet.popoverPresentationController.permittedArrowDirections = 0;
    }
    for (NSArray *pair in choices) {
        NSString *title = pair[0];
        id stored = pair[1];
        UIAlertAction *action = [UIAlertAction actionWithTitle:title
                                                         style:UIAlertActionStyleDefault
                                                       handler:^(UIAlertAction *a) {
            NSError *error = nil;
            if (!axs_yincamera_writePreference(key, stored, &error)) {
                [self axs_yincamera_showAlertTitle:@"设置未保存"
                                            message:error.localizedDescription ?: @"请检查配置文件路径和写入权限。"];
                return;
            }
            [self axs_yincamera_refreshChoiceTitles];
            [self reloadSpecifiers];
            // 通知 SpringBoard 立即重载配置（音量键动作/摄像头等）。
            CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                                (__bridge CFStringRef)AxsYinCameraPreferencesChanged,
                                                NULL, NULL, YES);
        }];
        [sheet addAction:action];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:sheet animated:YES completion:nil];
}

#pragma mark - 偏好读写（面板是唯一写入方，原子写 plist 并广播变更）

- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (key.length == 0) return nil;
    id value = axs_yincamera_readPreferences()[key] ?: [specifier propertyForKey:@"default"];
    // 文本输入框（PSEditTextCell）要求 NSString：旧版本可能把秒数存成 NSNumber，
    // 直接返回会让 textField 绑定异常、表现为“能看到值但无法编辑”，这里统一转成字符串。
    if ([key isEqualToString:@"longPressDuration"]) {
        if ([value isKindOfClass:[NSNumber class]]) {
            return [(NSNumber *)value stringValue];
        }
        if ([value isKindOfClass:[NSString class]]) {
            return value;
        }
        return @"1.0";
    }
    return value;
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (key.length == 0) return;

    // 长按触发时间：规范化为 0.3~3.0 秒的字符串，非法输入回退 1.0，避免脏值导致手势异常。
    if ([key isEqualToString:@"longPressDuration"]) {
        NSString *raw = [value isKindOfClass:[NSString class]] ? (NSString *)value
                                                               : [NSString stringWithFormat:@"%@", value];
        NSString *trimmed = [raw stringByTrimmingCharactersInSet:
                             [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        double d = trimmed.doubleValue;
        if (trimmed.length == 0 || d <= 0) d = 1.0;
        if (d < 0.3) d = 0.3;
        if (d > 3.0) d = 3.0;
        value = [NSString stringWithFormat:@"%.2f", d];
    }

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

#pragma mark - 通知与提示

- (void)axs_yincamera_postNotification:(NSString *)name {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                        (__bridge CFStringRef)name, NULL, NULL, YES);
}

- (void)axs_yincamera_showAlertTitle:(NSString *)title message:(NSString *)message {
    if (!self.isViewLoaded || !self.view.window) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
        message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - 维护操作

- (void)axs_yincamera_resetSettings:(id)sender {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"重置全部设置"
        message:@"将清除隐录的所有自定义配置并恢复默认值，确定继续吗？"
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
