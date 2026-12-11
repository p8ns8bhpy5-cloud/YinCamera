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
// saveToPhotos       BOOL    保存到系统相册（默认 NO；关闭时仅落盘 /var/mobile/Media/Camera）
// cameraPosition     0/1     0 后置（默认） / 1 前置；下次录像的默认摄像头，
//                            录像中双击临时切换不会改写该值
// useVolumeButtons   BOOL    启用音量键双击（默认 YES；只控制双击，不影响长按）
// doubleCameraKey    string  双击“切换摄像头”绑定键：up（默认）/ down / none
// longPressEnabled   BOOL    启用音量键长按（默认 YES）
// longPressDuration  double  长按触发秒数，面板文本输入，clamp 0.3~3.0（默认 1.0）
// longVideoKey       string  长按“录像开关”绑定键：down（默认）/ up / none
// hapticFeedback     BOOL    启停振动反馈（默认 YES，固定强振动）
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
