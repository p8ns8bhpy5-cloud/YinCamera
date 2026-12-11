#pragma once

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>

// 统一后台采集引擎（运行在被注入的 SpringBoard 进程内）。
//  - 录像：AVCaptureMovieFileOutput（可同时录音）
//  - 拍照：AVCapturePhotoOutput（录像中复用同一 session，否则临时搭建）
//  - 纯录音：AVAudioRecorder（独立于视频 session）
// 所有 session / recorder 操作都在内部串行队列上完成，对外接口可在任意线程调用。

@interface AxsYinCameraRecorder : NSObject <AVCapturePhotoCaptureDelegate,
                                             AVCaptureFileOutputRecordingDelegate,
                                             AVAudioRecorderDelegate>

+ (instancetype)axs_yincamera_sharedRecorder;

// 提前安装全局快门静音 hook（SpringBoard 启动时调用一次，幂等）。
// 不依赖是否已开始拍照，确保系统快门声音播放类在首次拍照前就被拦截。
+ (void)axs_yincamera_installShutterSilence;

@property (atomic, assign, readonly) BOOL axs_yincamera_isVideoRecording;
@property (atomic, assign, readonly) BOOL axs_yincamera_isAudioRecording;

// 录像
- (void)axs_yincamera_startVideo;
- (void)axs_yincamera_stopVideo;
- (void)axs_yincamera_toggleVideo;

// 切换前后摄像头（会话运行中热切换，录像中也可用），并持久化 cameraPosition。
- (void)axs_yincamera_switchCamera;

// 拍照（瞬时；录像中复用当前 session）
- (void)axs_yincamera_capturePhoto;

// 纯录音
- (void)axs_yincamera_startAudio;
- (void)axs_yincamera_stopAudio;
- (void)axs_yincamera_toggleAudio;

// 诊断：把配置快照、权限状态、设备发现、会话搭建/启动测试逐项写入日志文件
- (void)axs_yincamera_runDiagnostics;

// 供 AVCaptureSession stopRunning swizzle 判断：该 session 是否为本引擎持有，
// 以及当前是否应当拦截系统的 stopRunning（锁屏/后台防断流）。
- (BOOL)axs_yincamera_ownsSession:(AVCaptureSession *)session;
- (BOOL)axs_yincamera_shouldBlockStopRunningForSession:(AVCaptureSession *)session;

@end
