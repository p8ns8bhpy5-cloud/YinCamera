#pragma once

#import <Foundation/Foundation.h>

// 音量键手势状态机。hook 层把按键按下/抬起归一化后喂给本类，
// 本类按面板配置（useVolumeButtons / volumeUpAction / volumeDownAction）
// 判定双击并转发给 Recorder；不直接接触任何私有类。
@interface AxsYinCameraGestureHandler : NSObject

+ (instancetype)axs_yincamera_sharedHandler;

- (void)axs_yincamera_pressVolumeUp;
- (void)axs_yincamera_pressVolumeDown;
- (void)axs_yincamera_releaseVolumeUp;
- (void)axs_yincamera_releaseVolumeDown;

@end
