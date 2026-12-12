#import "AxsYinCameraTheme.h"

// 仅用于定位面板 bundle 的空类（与 RootListController 同 bundle）。
@interface AxsYinCameraTheme : NSObject
@end
@implementation AxsYinCameraTheme
@end

UIColor *axs_yincamera_themeColor(void) {
    static UIColor *color;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        UIColor *light = [UIColor colorWithRed:0.290 green:0.482 blue:0.718 alpha:1.0]; // #4A7BB7
        UIColor *dark  = [UIColor colorWithRed:0.478 green:0.647 blue:0.839 alpha:1.0]; // #7AA5D6
        color = [UIColor colorWithDynamicProvider:^UIColor * _Nonnull(UITraitCollection *trait) {
            return trait.userInterfaceStyle == UIUserInterfaceStyleDark ? dark : light;
        }];
    });
    return color;
}

UIColor *axs_yincamera_themeTintBackground(void) {
    static UIColor *bg;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        bg = [UIColor colorWithDynamicProvider:^UIColor * _Nonnull(UITraitCollection *trait) {
            CGFloat alpha = trait.userInterfaceStyle == UIUserInterfaceStyleDark ? 0.22 : 0.12;
            return [axs_yincamera_themeColor() colorWithAlphaComponent:alpha];
        }];
    });
    return bg;
}

UIImage *axs_yincamera_appIcon(void) {
    static UIImage *icon;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSBundle *bundle = [NSBundle bundleForClass:[AxsYinCameraTheme class]];
        NSString *path = [bundle pathForResource:@"icon@3x" ofType:@"png"];
        if (!path) path = [bundle pathForResource:@"icon" ofType:@"png"];
        icon = path ? [UIImage imageWithContentsOfFile:path] : nil;
    });
    return icon;
}

UIImage *axs_yincamera_symbolImage(NSString *name, CGFloat pointSize) {
    if (name.length == 0) return nil;
    UIImageSymbolConfiguration *cfg =
        [UIImageSymbolConfiguration configurationWithPointSize:pointSize
                                                        weight:UIImageSymbolWeightMedium];
    UIImage *img = [UIImage systemImageNamed:name withConfiguration:cfg];
    return img;
}
