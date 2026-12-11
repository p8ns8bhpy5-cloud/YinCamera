#pragma once

#import <Preferences/PSTableCell.h>
#import <Preferences/PSSpecifier.h>
#include <math.h>

// 通用数值滑条 cell：左标题、中滑条、右数值。
// 拖动时只刷新右侧数值，松手（或 VoiceOver 调整）才通过 handler 提交，
// 多个滑条复用同一个 cell 类，靠 specifier 的 key/min/max/step/valueKind 区分。
@protocol AxsYinCameraSliderCellHandler <NSObject>
- (double)axs_yincamera_sliderValueForSpecifier:(PSSpecifier *)specifier;
- (void)axs_yincamera_setSliderValue:(double)value specifier:(PSSpecifier *)specifier;
@end

@interface AxsYinCameraSliderCell : PSTableCell
@property (nonatomic, weak) id<AxsYinCameraSliderCellHandler> handler;
- (void)axs_yincamera_reloadState;
@end
