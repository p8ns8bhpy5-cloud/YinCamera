#import "AxsYinCameraRootListController.h"
#import "AxsYinCameraPreferences.h"
#import "AxsYinCameraCommon.h"
#import "AxsYinCameraSliderCell.h"
#import "AxsYinCameraTheme.h"
#import "AxsYinCameraHeaderView.h"
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>

@interface AxsYinCameraRootListController () <AxsYinCameraSliderCellHandler>
@property (nonatomic, strong) AxsYinCameraHeaderView *axs_headerView;
// “在 Filza 中打开录像文件夹”行：仅在“保存到系统相册”关闭（文件落文件夹）时显示。
@property (nonatomic, strong) PSSpecifier *axs_filzaSpecifier;
- (BOOL)axs_yincamera_saveToPhotosEnabled;
- (void)axs_yincamera_syncFilzaRowAnimated:(BOOL)animated;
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

#pragma mark - 品牌头部与主题

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"摄隐";
    self.view.tintColor = axs_yincamera_themeColor();
    self.table.tintColor = axs_yincamera_themeColor();
    [self axs_yincamera_installHeader];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 每次进入面板都对齐一次 Filza 行（此时 table 已完成首次加载，增删行安全），
    // 覆盖从其他入口改动“保存到相册”的情况；无动画，避免首屏闪动。
    [self axs_yincamera_syncFilzaRowAnimated:NO];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self axs_yincamera_syncHeaderWidth];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self axs_yincamera_syncHeaderWidth];
}

- (void)axs_yincamera_installHeader {
    if (!self.table) return;
    CGFloat width = self.table.bounds.size.width;
    if (width <= 0) width = [UIScreen mainScreen].bounds.size.width;
    CGFloat height = [AxsYinCameraHeaderView axs_yincamera_preferredHeight];
    AxsYinCameraHeaderView *header =
        [[AxsYinCameraHeaderView alloc] initWithFrame:CGRectMake(0, 0, width, height)];
    self.axs_headerView = header;
    self.table.tableHeaderView = header;
}

- (void)axs_yincamera_syncHeaderWidth {
    if (!self.table) return;
    if (!self.axs_headerView) {
        [self axs_yincamera_installHeader];
        return;
    }
    CGFloat width = CGRectGetWidth(self.table.bounds);
    if (width <= 0) return;
    BOOL needsAttach = (self.table.tableHeaderView != self.axs_headerView);
    BOOL widthChanged = fabs(self.axs_headerView.bounds.size.width - width) > 0.5;
    if (needsAttach || widthChanged) {
        CGRect frame = self.axs_headerView.frame;
        frame.size.width = width;
        frame.size.height = [AxsYinCameraHeaderView axs_yincamera_preferredHeight];
        self.axs_headerView.frame = frame;
        // 重新赋值以让 table 按新宽度重算 header 高度与 contentSize。
        self.table.tableHeaderView = self.axs_headerView;
    }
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

    // 弹窗标题用 plist 原始 label，避免被“标签：当前值”的展示名污染。
    NSString *sheetTitle = [spec propertyForKey:@"label"];
    if (sheetTitle.length == 0) sheetTitle = spec.name ?: @"请选择";

    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:sheetTitle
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
    // 长按触发时间统一返回字符串：旧版本可能存成 NSNumber，滑条/文本都按字符串解析。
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
        return;
    }

    // “保存到系统相册”切换后，联动显示/隐藏 Filza 录像文件夹入口。
    if ([key isEqualToString:@"saveToPhotos"]) {
        [self axs_yincamera_syncFilzaRowAnimated:YES];
    }
}

#pragma mark - Filza 入口随“保存到相册”开关联动显隐

// 读取“保存到系统相册”当前值（优先用已加载 specifier 的默认值兜底）。
- (BOOL)axs_yincamera_saveToPhotosEnabled {
    PSSpecifier *saveSpec = nil;
    for (PSSpecifier *s in self.specifiers) {
        if ([[s propertyForKey:@"key"] isEqualToString:@"saveToPhotos"]) {
            saveSpec = s;
            break;
        }
    }
    id value = saveSpec ? [self readPreferenceValue:saveSpec]
                        : axs_yincamera_readPreferences()[@"saveToPhotos"];
    if (value == nil) value = @NO;
    return [value boolValue];
}

// 对齐 Filza 行：关闭相册（文件落 Camera 文件夹）→ 显示；开启相册（文件夹不留文件）→ 隐藏。
- (void)axs_yincamera_syncFilzaRowAnimated:(BOOL)animated {
    // 每次都从当前数组按 key 重新查找，兼容 reloadSpecifiers 重建数组的情况；
    // 数组里已移除时回退到缓存的 specifier 模板（用于重新 insert）。
    PSSpecifier *filza = nil;
    for (PSSpecifier *s in self.specifiers) {
        if ([[s propertyForKey:@"key"] isEqualToString:@"filzaCameraFolder"]) {
            filza = s;
            break;
        }
    }
    if (!filza) filza = self.axs_filzaSpecifier;
    if (!filza) return;
    self.axs_filzaSpecifier = filza;

    BOOL shouldShow = ![self axs_yincamera_saveToPhotosEnabled];
    BOOL currentlyShown = [self.specifiers containsObject:filza];
    if (shouldShow && !currentlyShown) {
        PSSpecifier *anchor = nil;
        for (PSSpecifier *s in self.specifiers) {
            if ([[s propertyForKey:@"key"] isEqualToString:@"saveToPhotos"]) {
                anchor = s;
                break;
            }
        }
        if (anchor) {
            [self insertSpecifier:filza afterSpecifier:anchor animated:animated];
        } else {
            [self addSpecifier:filza animated:animated];
        }
    } else if (!shouldShow && currentlyShown) {
        [self removeSpecifier:filza animated:animated];
    }
}

#pragma mark - 振动滑条（强度/时长，按场景复用同一 cell）

// 滑条 cell 即将显示时挂接 handler，并从已保存配置刷新一次数值；同时统一主题与图标。
- (void)tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell
    forRowAtIndexPath:(NSIndexPath *)indexPath {
    if ([PSListController instancesRespondToSelector:_cmd]) {
        [super tableView:tableView willDisplayCell:cell forRowAtIndexPath:indexPath];
    }
    PSSpecifier *specifier = [self specifierAtIndexPath:indexPath];
    if (!specifier) return;

    if ([cell isKindOfClass:[AxsYinCameraSliderCell class]]) {
        AxsYinCameraSliderCell *sliderCell = (AxsYinCameraSliderCell *)cell;
        sliderCell.handler = self;
        [sliderCell axs_yincamera_reloadState];
    }

    [self axs_yincamera_applyThemeToCell:cell specifier:specifier];
}

- (void)axs_yincamera_applyThemeToCell:(UITableViewCell *)cell specifier:(PSSpecifier *)specifier {
    NSString *prefKey = [specifier propertyForKey:@"key"];

    // 开关统一为主题色（UISwitch 可能挂在 accessoryView 或 contentView）。
    for (UIView *sub in [self axs_yincamera_allSubviewsOfView:cell]) {
        if ([sub isKindOfClass:[UISwitch class]]) {
            ((UISwitch *)sub).onTintColor = axs_yincamera_themeColor();
        }
    }

    // 左侧 SF Symbol 图标；分组标题（无 key）保持系统原样。
    NSString *symbol = prefKey.length ? [self axs_yincamera_symbolNameForKey:prefKey] : nil;
    if (symbol.length) {
        UIImage *image = axs_yincamera_symbolImage(symbol, 18.0);
        if (image) {
            cell.imageView.image = [image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
            cell.imageView.tintColor = axs_yincamera_themeColor();
            cell.imageView.contentMode = UIViewContentModeScaleAspectFit;
        }
    } else {
        cell.imageView.image = nil;
    }
}

- (NSArray<UIView *> *)axs_yincamera_allSubviewsOfView:(UIView *)view {
    NSMutableArray<UIView *> *result = [NSMutableArray array];
    for (UIView *sub in view.subviews) {
        [result addObject:sub];
        [result addObjectsFromArray:[self axs_yincamera_allSubviewsOfView:sub]];
    }
    return result;
}

- (NSString *)axs_yincamera_symbolNameForKey:(NSString *)key {
    static NSDictionary<NSString *, NSString *> *map;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        map = @{
            @"enabled": @"power.circle.fill",
            @"cameraPosition": @"camera.fill",
            @"longVideoKey": @"record.circle.fill",
            @"longPressDuration": @"timer",
            @"hapticVideoIntensity": @"waveform",
            @"hapticVideoDuration": @"clock",
            @"doubleCameraKey": @"arrow.up.arrow.down.circle.fill",
            @"hapticFrontIntensity": @"waveform",
            @"hapticFrontDuration": @"clock",
            @"hapticBackIntensity": @"waveform",
            @"hapticBackDuration": @"clock",
            @"hidePrivacyIndicator": @"eye.slash.fill",
            @"saveToPhotos": @"photo.on.rectangle",
            @"filzaCameraFolder": @"folder.fill",
        };
    });
    return map[key];
}

- (double)axs_yincamera_sliderValueForSpecifier:(PSSpecifier *)specifier {
    id value = [self readPreferenceValue:specifier];
    if ([value isKindOfClass:[NSNumber class]]) return [value doubleValue];
    // longPressDuration 经 readPreferenceValue 统一返回 NSString，这里兼容字符串。
    if ([value isKindOfClass:[NSString class]]) return [(NSString *)value doubleValue];
    return 0.0;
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

#pragma mark - Filza 直达（替代路径文字说明）

// 点击“在 Filza 中打开…”按钮：用 Filza 官方 URL scheme 直达指定目录/文件。
// 官方格式：filza://view/<绝对路径>（等价 filza://<绝对路径>）。
- (void)axs_yincamera_openFilza:(PSSpecifier *)specifier {
    NSString *path = [specifier propertyForKey:@"filzaPath"];
    if (path.length == 0) return;

    // 录像目录在首次录像前可能尚未创建，跳转前尝试补齐（设置进程以 mobile 运行，可写 Media）。
    if ([path isEqualToString:@"/var/mobile/Media/Camera"]) {
        [[NSFileManager defaultManager] createDirectoryAtPath:path
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
    }

    // 官方示例 filza://view/Applications/Filza.app：view 后直接跟“不带前导斜杠”的路径，
    // 因此先去掉绝对路径开头的 “/”，避免拼出 filza://view//var/... 双斜杠。
    NSString *relative = [path hasPrefix:@"/"] ? [path substringFromIndex:1] : path;
    NSString *encoded = [relative stringByAddingPercentEncodingWithAllowedCharacters:
                         [NSCharacterSet URLPathAllowedCharacterSet]] ?: relative;
    NSArray<NSString *> *candidates = @[
        [NSString stringWithFormat:@"filza://view/%@", encoded],
        [NSString stringWithFormat:@"filza://%@", encoded],
    ];
    [self axs_yincamera_openFilzaURLs:candidates index:0];
}

// 依次尝试两种 scheme 写法；都无法打开（通常是未安装 Filza）时弹提示。
- (void)axs_yincamera_openFilzaURLs:(NSArray<NSString *> *)urls index:(NSUInteger)index {
    if (index >= urls.count) {
        [self axs_yincamera_showAlertTitle:@"无法打开 Filza"
                                    message:@"未检测到 Filza，或该路径无法访问。请确认已安装 Filza 后重试。"];
        return;
    }
    NSURL *url = [NSURL URLWithString:urls[index]];
    if (!url) {
        [self axs_yincamera_openFilzaURLs:urls index:index + 1];
        return;
    }
    [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:^(BOOL success) {
        if (!success) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self axs_yincamera_openFilzaURLs:urls index:index + 1];
            });
        }
    }];
}

@end
