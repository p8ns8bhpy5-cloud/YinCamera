#pragma once

#import <Foundation/Foundation.h>

// 音量键手势状态机。hook 层把物理按下归一化后喂给本类，
// 本类按面板配置判定「双击切换摄像头」与「长按录像开关」并转发给 Recorder；
// 不直接接触任何私有类。
//
// 纯 down 驱动：iOS17 实测松开（PressUp）selector 不命中，因此长按到点触发一次
// 即复位，不依赖抬起事件，保证下一次按下仍能再次触发（开始/停止可反复切换）。
@interface AxsYinCameraGestureHandler : NSObject

+ (instancetype)axs_yincamera_sharedHandler;

// 物理按下（hook 层对三套 API 归一化后调用，内部做去重）。
- (void)axs_yincamera_pressVolumeUp;
- (void)axs_yincamera_pressVolumeDown;

@end
