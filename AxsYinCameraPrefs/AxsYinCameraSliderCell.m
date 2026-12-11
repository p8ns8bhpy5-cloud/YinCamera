#import "AxsYinCameraSliderCell.h"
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
        [_slider addTarget:self action:@selector(axs_yincamera_sliderMoved:)
          forControlEvents:UIControlEventValueChanged];
        [_slider addTarget:self action:@selector(axs_yincamera_sliderCommitted:)
          forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
        [self.contentView addSubview:_slider];

        _valueLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _valueLabel.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightRegular];
        _valueLabel.textColor = [UIColor secondaryLabelColor];
        _valueLabel.textAlignment = NSTextAlignmentRight;
        _valueLabel.adjustsFontSizeToFitWidth = YES;
        _valueLabel.minimumScaleFactor = 0.6;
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
    CGFloat available = MAX(0.0, width - 32.0);
    CGFloat valueWidth = MIN(58.0, available * 0.28);
    CGFloat titleWidth = MIN(124.0, available * 0.34);
    CGFloat sliderX = 16.0 + titleWidth + 8.0;
    CGFloat valueX = MAX(sliderX, width - 16.0 - valueWidth);
    self.textLabel.frame = CGRectMake(16.0, 0, titleWidth, height);
    self.slider.frame = CGRectMake(sliderX, MAX(0.0, (height - 31.0) / 2.0),
                                  MAX(0.0, valueX - 8.0 - sliderX), 31.0);
    self.valueLabel.frame = CGRectMake(valueX, 0, valueWidth, height);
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
