#import "AxsYinCameraSliderCell.h"
#import "AxsYinCameraTheme.h"
#import <UIKit/UIKit.h>

@interface AxsYinCameraSliderCell ()
@property (nonatomic, strong) UISlider *slider;
@property (nonatomic, strong) UILabel *valueLabel;
@end

@implementation AxsYinCameraSliderCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)identifier
                    specifier:(PSSpecifier *)specifier {
    self = [super initWithStyle:UITableViewCellStyleDefault reuseIdentifier:identifier specifier:specifier];
    if (self) {
        _slider = [[UISlider alloc] initWithFrame:CGRectZero];
        _slider.minimumTrackTintColor = axs_yincamera_themeColor();
        _slider.maximumTrackTintColor = [UIColor systemFillColor];
        [_slider addTarget:self action:@selector(axs_yincamera_sliderMoved:)
          forControlEvents:UIControlEventValueChanged];
        [_slider addTarget:self action:@selector(axs_yincamera_sliderCommitted:)
          forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
        [self.contentView addSubview:_slider];

        _valueLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _valueLabel.font = [UIFont monospacedDigitSystemFontOfSize:13.0 weight:UIFontWeightSemibold];
        _valueLabel.textColor = axs_yincamera_themeColor();
        _valueLabel.backgroundColor = axs_yincamera_themeTintBackground();
        _valueLabel.textAlignment = NSTextAlignmentCenter;
        _valueLabel.layer.cornerRadius = 9.0;
        _valueLabel.layer.masksToBounds = YES;
        _valueLabel.adjustsFontSizeToFitWidth = YES;
        _valueLabel.minimumScaleFactor = 0.7;
        [self.contentView addSubview:_valueLabel];

        self.textLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        [self axs_yincamera_reloadState];
    }
    return self;
}

- (void)refreshCellContentsWithSpecifier:(PSSpecifier *)specifier {
    [super refreshCellContentsWithSpecifier:specifier];
    [self axs_yincamera_reloadState];
}

- (void)prepareForReuse {
    [super prepareForReuse];
    self.handler = nil;
}

- (void)layoutSubviews {
    [super layoutSubviews];

    CGFloat width = CGRectGetWidth(self.contentView.bounds);
    CGFloat height = CGRectGetHeight(self.contentView.bounds);
    if (width <= 0 || height <= 0) return;

    // 若控制器给 cell.imageView 设置了 SF 图标，显式固定图标位置，标题从图标右侧开始。
    CGFloat iconSize = 24.0;
    CGFloat iconX = 16.0;
    CGFloat titleX = 16.0;
    if (self.imageView.image) {
        self.imageView.frame = CGRectMake(iconX, (height - iconSize) / 2.0, iconSize, iconSize);
        titleX = iconX + iconSize + 8.0;
    }

    CGFloat valueW = 56.0;
    CGFloat valueH = 22.0;
    CGFloat gap = 10.0;
    CGFloat titleMaxW = 118.0;

    CGSize titleSize = [self.textLabel sizeThatFits:CGSizeMake(titleMaxW, height)];
    CGFloat titleW = MIN(MAX(titleSize.width, 0.0), titleMaxW);

    CGFloat valueX = width - 16.0 - valueW;
    CGFloat sliderX = titleX + titleW + gap;
    CGFloat sliderW = MAX(0.0, valueX - gap - sliderX);

    self.textLabel.frame = CGRectMake(titleX, 0, titleW, height);
    self.valueLabel.frame = CGRectMake(valueX, (height - valueH) / 2.0, valueW, valueH);
    self.valueLabel.layer.cornerRadius = valueH / 2.0;
    self.slider.frame = CGRectMake(sliderX, (height - 31.0) / 2.0, sliderW, 31.0);
}

- (double)axs_yincamera_step {
    double step = [[self.specifier propertyForKey:@"step"] doubleValue];
    return (step > 0.0) ? step : 0.0;
}

- (double)axs_yincamera_snap:(double)value {
    double step = [self axs_yincamera_step];
    if (step <= 0.0) return value;
    return round(value / step) * step;
}

- (void)axs_yincamera_reloadState {
    self.textLabel.text = self.specifier.name ?: @"";
    self.slider.accessibilityLabel = self.textLabel.text;

    double minimum = [[self.specifier propertyForKey:@"min"] doubleValue];
    double maximum = [[self.specifier propertyForKey:@"max"] doubleValue];
    if (!isfinite(minimum)) minimum = 0.0;
    if (!isfinite(maximum) || maximum <= minimum) maximum = minimum + 1.0;
    self.slider.minimumValue = minimum;
    self.slider.maximumValue = maximum;

    id initial = [self.specifier propertyForKey:@"default"];
    double value = self.handler ? [self.handler axs_yincamera_sliderValueForSpecifier:self.specifier]
                               : [initial doubleValue];
    if (!isfinite(value)) value = minimum;
    value = fmax(minimum, fmin(maximum, value));
    value = [self axs_yincamera_snap:value];
    self.slider.value = value;
    [self axs_yincamera_updateLabel];
}

- (void)axs_yincamera_updateLabel {
    NSString *kind = [self.specifier propertyForKey:@"valueKind"];
    double v = self.slider.value;
    NSString *value;
    if ([kind isEqualToString:@"percent"]) {
        value = [NSString stringWithFormat:@"%.0f%%", v];
    } else if ([kind isEqualToString:@"seconds"]) {
        value = [NSString stringWithFormat:@"%.2fs", v];
    } else {
        value = [NSString stringWithFormat:@"%.1f", v];
    }
    self.valueLabel.text = value;
    self.slider.accessibilityValue = value;
}

- (void)axs_yincamera_sliderMoved:(UISlider *)sender {
    double snapped = [self axs_yincamera_snap:sender.value];
    if (snapped != sender.value) sender.value = snapped;
    [self axs_yincamera_updateLabel];
    // VoiceOver 调整不一定产生触摸结束事件，直接提交。
    if (UIAccessibilityIsVoiceOverRunning()) {
        [self axs_yincamera_sliderCommitted:sender];
    }
}

- (void)axs_yincamera_sliderCommitted:(UISlider *)sender {
    double value = [self axs_yincamera_snap:sender.value];
    sender.value = value;
    [self axs_yincamera_updateLabel];
    [self.handler axs_yincamera_setSliderValue:value specifier:self.specifier];
    // 提交后从存储回读，确保滑条位置/数值与实际保存值（夹紧、取整）一致。
    [self axs_yincamera_reloadState];
}

@end
