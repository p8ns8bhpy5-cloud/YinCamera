#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// 设置页顶部品牌卡片：图标 + 名称 + 版本胶囊 + 两行简介。
// 作为 PSListController 的 tableHeaderView 使用，宽度随 table 自适应。
@interface AxsYinCameraHeaderView : UIView

// 卡片在 tableHeaderView 中占用的总高度（含上下间距）。
+ (CGFloat)axs_yincamera_preferredHeight;

@end

NS_ASSUME_NONNULL_END
