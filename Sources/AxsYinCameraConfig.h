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
// recordPhoto        BOOL    允许拍照（默认 YES）
// recordVideo        BOOL    允许录像（默认 YES）
// recordAudio        BOOL    视频同时录音（默认 YES）
// photoSilent        BOOL    拍照静音，动态调用私有 setShutterSound:（默认 YES）
// saveToPhotos       BOOL    同时写入系统相册（默认 NO，仅落盘 /var/mobile/Media/Camera）
// cameraPosition     0/1     0 后置（默认） / 1 前置
// useVolumeButtons   BOOL    启用音量键双击（默认 YES；只控制双击，不影响长按）
// volumeUpAction     string  上键双击动作：switchCamera（默认）/ photo / video / none
// volumeDownAction   string  下键双击动作：video（默认）/ photo / switchCamera / none
// longPressEnabled   BOOL    启用音量键长按（默认 YES）
// longPressDuration  double  长按触发秒数，面板文本输入，clamp 0.3~3.0（默认 1.0）
// volumeUpLongAction string  上键长按：switchCamera（默认）/ none / photo / videoToggle / videoHold / burst
// volumeDownLongAction string 下键长按：videoToggle（默认）/ videoHold / photo / burst / switchCamera / none
// hapticFeedback     BOOL    启停震动反馈（默认 YES）
// hapticStyle         string  振动强度：light / medium（默认）/ heavy
// lockScreenRecord   BOOL    锁屏/后台持续录制（默认 YES，拦截 stopRunning）
//
// 以下为高级键，面板暂不暴露，代码保留默认值：
// ultraWide          BOOL    后置优先超广角（默认 NO）
// videoQuality       0/1/2   0 高清（默认） / 1 中等 / 2 低清
// videoFPS           0/1     0 30fps（默认） / 1 60fps
// audioOnly          BOOL    纯录音模式（独立 AVAudioRecorder，默认 NO）
// mixWithOthers      BOOL    与其他 App 混音（默认 YES）
// saveFolder         string  /var/mobile/Media/ 下的保存目录名（默认 Camera）
// filenameTemplate   string  文件名模板，支持 {date}/{time}/{type}/{seq}（默认 YC-{date}-{type}）
// torchEnabled       BOOL    录像/拍照时开启手电筒（默认 NO）
// torchLevel         double  手电筒亮度 0.1~1.0（默认 0.5）
// locationEnabled    BOOL    写入拍摄位置（默认 NO，best-effort）
