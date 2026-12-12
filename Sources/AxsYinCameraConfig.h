#pragma once

#import <Foundation/Foundation.h>

@interface AxsYinCameraConfig : NSObject

+ (instancetype)axs_yincamera_shared;

- (BOOL)axs_yincamera_isEnabled;
- (id)axs_yincamera_valueForKey:(NSString *)key defaultValue:(id)defaultValue;
- (NSInteger)axs_yincamera_integerForKey:(NSString *)key defaultValue:(NSInteger)defaultValue;
- (BOOL)axs_yincamera_boolForKey:(NSString *)key defaultValue:(BOOL)defaultValue;
- (double)axs_yincamera_doubleForKey:(NSString *)key defaultValue:(double)defaultValue;
- (NSString *)axs_yincamera_stringForKey:(NSString *)key defaultValue:(NSString *)defaultValue;
- (void)axs_yincamera_reload;

@end

// 配置键约定（面板与采集引擎共用同一套键名；面板是唯一写入方）。
//
// enabled            BOOL    总开关（默认 NO）
// saveToPhotos       BOOL    保存位置二选一（默认 NO）：
//                            NO  = 仅落盘 /var/mobile/Media/Camera（Filza 可见，面板显示 Filza 入口）；
//                            YES = 仅存系统相册，相册写入成功后删除 Camera 下本次产物（文件夹不留），
//                                  保存失败/未授权时保留文件夹文件兜底。
// cameraPosition     0/1     0 后置（默认） / 1 前置；下次录像的默认摄像头，
//                            录像中双击临时切换不会改写该值
// useVolumeButtons   BOOL    【v5.10.10 起面板移除开关，代码固定 YES】双击切摄像头；旧持久化值忽略，停用请把 doubleCameraKey 设为 none
// doubleCameraKey    string  双击“切换摄像头”绑定键：up（默认）/ down / none
// longPressEnabled   BOOL    【v5.10.10 起面板移除开关，代码固定 YES】长按录像；旧持久化值忽略，停用请把 longVideoKey 设为 none
// longPressDuration  double  长按触发秒数，面板文本输入，clamp 0.3~3.0（默认 1.0）
// longVideoKey       string  长按“录像开关”绑定键：down（默认）/ up / none
// 振动按场景独立配置（面板已无全局开关；某场景强度设为 0 即该场景静默）。
// hapticVideoIntensity  0~100 录像开关(长按开始/停止)振动强度百分比（默认 100）
// hapticVideoDuration   0.05~0.60 录像开关振动时长秒（默认 0.18）
// hapticFrontIntensity  0~100 录像中双击切到前置的振动强度（默认 50）
// hapticFrontDuration   0.05~0.60 切到前置振动时长秒（默认 0.10）
// hapticBackIntensity   0~100 录像中双击切到后置的振动强度（默认 95）
// hapticBackDuration    0.05~0.60 切到后置振动时长秒（默认 0.25）
// 强度 >=90% 时叠加系统强振动通道；低强度档走可调 CoreHaptics/UIKit/显式模式。
// hidePrivacyIndicator BOOL 录像时隐藏状态栏绿点/橙点及控制中心相机/麦克风提示（默认 YES）
// lockScreenRecord   BOOL    锁屏/后台持续录制（代码默认 YES，面板不暴露开关）
//
// 以下高级键面板不暴露，代码保留默认值：
// recordVideo        BOOL    允许录像（默认 YES）
// recordAudio        BOOL    视频同时录音（默认 YES）
// ultraWide          BOOL    后置优先超广角（默认 NO）
// videoQuality       0/1/2   0 高清（默认） / 1 中等 / 2 低清
// videoFPS           0/1     0 30fps（默认） / 1 60fps
// mixWithOthers      BOOL    与其他 App 混音（默认 YES）
// saveFolder         string  /var/mobile/Media/ 下的保存目录名（默认 Camera）
// filenameTemplate   string  文件名模板，支持 {date}/{time}/{type}/{seq}（默认 YC-{date}-{time}-{type}）
// torchEnabled       BOOL    录像时开启手电筒（默认 NO）
// torchLevel         double  手电筒亮度 0.1~1.0（默认 0.5）
