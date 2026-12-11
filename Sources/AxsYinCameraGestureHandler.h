#pragma once

#import <Foundation/Foundation.h>

// 音量键手势状态机。hook 层把按键按下/抬起归一化后喂给本类，
// 本类按面板配置判定「双击」与「长按」并转发给 Recorder；不直接接触任何私有类。
//
// 手势模型（v5.6）：
//   双击：两次按下间隔 <= kDoubleTapWindow(0.65s)，触发双击动作（photo/video/none）。
//   长按：单次按住超过 kLongPressThreshold(0.70s，略大于双击窗，避免与双击冲突)，
//         触发长按动作；若动作是 videoHold/burst，则在抬起时结束。
@interface AxsYinCameraGestureHandler : NSObject

+ (instancetype)axs_yincamera_sharedHandler;

// 物理按下 / 抬起（hook 层对三套 API 归一化后调用，内部做去重）。
- (void)axs_yincamera_pressVolumeUp;
- (void)axs_yincamera_pressVolumeDown;
- (void)axs_yincamera_releaseVolumeUp;
- (void)axs_yincamera_releaseVolumeDown;

@end
