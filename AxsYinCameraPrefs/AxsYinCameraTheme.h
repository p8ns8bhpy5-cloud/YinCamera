#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// 面板统一视觉主题：与浅色蓝白图标协调，自动适配深色模式。
// 所有新增 helper 均带插件前缀，避免与其他 tweak 的面板符号冲突。

// 主题色（浅色 #4A7BB7 / 深色 #7AA5D6）。
UIColor *axs_yincamera_themeColor(void);

// 主题色的低透明度底色，用于数值胶囊、轻量点缀。
UIColor *axs_yincamera_themeTintBackground(void);

// 面板 bundle 内的插件图标（icon@3x.png）。
UIImage *_Nullable axs_yincamera_appIcon(void);

// 统一规格的 SF Symbol 图标（调用方自行设置 tintColor）；系统不支持时返回 nil。
UIImage *_Nullable axs_yincamera_symbolImage(NSString *name, CGFloat pointSize);

NS_ASSUME_NONNULL_END
