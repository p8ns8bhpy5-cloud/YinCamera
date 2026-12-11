#import "AxsYinCameraRootListController.h"
#import "AxsYinCameraPreferences.h"
#import "AxsYinCameraCommon.h"
#import "AxsYinCameraTrace.h"
#import "AxsYinCameraSliderCell.h"
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>

@interface AxsYinCameraRootListController () <AxsYinCameraSliderCellHandler>
@end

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

#pragma mark - 振动滑条（强度/时长，按场景复用同一 cell）

// 滑条 cell 即将显示时挂接 handler，并从已保存配置刷新一次数值。
- (void)tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell
    forRowAtIndexPath:(NSIndexPath *)indexPath {
    if ([PSListController instancesRespondToSelector:_cmd]) {
        [super tableView:tableView willDisplayCell:cell forRowAtIndexPath:indexPath];
    }
    if ([cell isKindOfClass:[AxsYinCameraSliderCell class]]) {
        AxsYinCameraSliderCell *sliderCell = (AxsYinCameraSliderCell *)cell;
        sliderCell.handler = self;
        [sliderCell axs_yincamera_reloadState];
    }
}

- (double)axs_yincamera_sliderValueForSpecifier:(PSSpecifier *)specifier {
    id value = [self readPreferenceValue:specifier];
    return [value isKindOfClass:[NSNumber class]] ? [value doubleValue] : 0.0;
}

- (void)axs_yincamera_setSliderValue:(double)value specifier:(PSSpecifier *)specifier {
    double minimum = [[specifier propertyForKey:@"min"] doubleValue];
    double maximum = [[specifier propertyForKey:@"max"] doubleValue];
    if (!isfinite(minimum)) minimum = 0.0;
    if (!isfinite(maximum) || maximum <= minimum) maximum = minimum + 1.0;
    if (!isfinite(value)) value = minimum;
    value = fmax(minimum, fmin(maximum, value));

    NSString *key = [specifier propertyForKey:@"key"];
    // 强度按整数百分比存储；时长保留两位小数，避免脏值。
    if ([key hasSuffix:@"Intensity"]) {
        value = round(value);
    } else if ([key hasSuffix:@"Duration"]) {
        value = round(value * 100.0) / 100.0;
    }
    [self setPreferenceValue:@(value) specifier:specifier];
}

#pragma mark - 通知与提示

- (void)axs_yincamera_showAlertTitle:(NSString *)title message:(NSString *)message {
    if (!self.isViewLoaded || !self.view.window) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
        message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
