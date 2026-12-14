#pragma once

#import <Foundation/Foundation.h>

// 音量键手势状态机。hook 层把物理按下归一化后喂给本类，
// 本类按面板配置判定「双击切换摄像头」与「长按录像开关」并转发给 Recorder；
// 不直接接触任何私有类。
//
// 纯 down 驱动：iOS17 实测松开（PressUp）selector 不命中，且 hook 内部 Up 方法会
// 导致 SpringBoard 注销，因此不 hook 任何抬起方法。长按到点时改为读取系统
// SBVolumeHardwareButtonActions 维护的 _volumeXxxIsDown 真实按住状态：仍按住才触发，
// 已松开（短按）则取消，避免“短按一下绑定键、再按别的键”残留定时器误触发。
@interface AxsYinCameraGestureHandler : NSObject

+ (instancetype)axs_yincamera_sharedHandler;

// 物理按下（hook 层对三套 API 归一化后调用，内部做去重）。
// actions 为触发本次事件的对象（通常是 SBVolumeHardwareButtonActions 实例），
// 用于读取系统维护的真实按住状态；旧 API 兜底对象可能不含该 ivar，传 nil 亦可。
- (void)axs_yincamera_pressVolumeUpWithActions:(id)actions;
- (void)axs_yincamera_pressVolumeDownWithActions:(id)actions;

@end

// 音量键手势链路诊断日志（写 /var/mobile/Library/YinCamera.gesture.log，自动轮转）。
// Controller 的 hook bridge 与 GestureHandler 状态机共用同一串行队列。
void axs_yincamera_gestureLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
