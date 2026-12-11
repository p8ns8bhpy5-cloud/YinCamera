#pragma once

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>

// 统一录像采集引擎（运行在被注入的 SpringBoard 进程内）。
// 录像：AVCaptureMovieFileOutput（可同时录音），支持分段录制、结束合并、
// 相册/文件夹保存，以及录像过程中热切换前后摄像头。
// 所有 session / recorder 操作都在内部串行队列上完成，对外接口可在任意线程调用。

@interface AxsYinCameraRecorder : NSObject <AVCaptureFileOutputRecordingDelegate>

+ (instancetype)axs_yincamera_sharedRecorder;

@property (atomic, assign, readonly) BOOL axs_yincamera_isVideoRecording;

// 录像开关：开始 / 停止（内部做双进程 owner 互斥与孤儿会话自愈）。
- (void)axs_yincamera_startVideo;
- (void)axs_yincamera_stopVideo;
- (void)axs_yincamera_toggleVideo;

// 切换前后摄像头（会话运行中热切换，录像中也可用；仅临时翻转当前会话，不修改偏好默认摄像头）。
- (void)axs_yincamera_switchCamera;

// 供双进程 owner 机制判断某个 AVCaptureSession 是否为本引擎持有。
- (BOOL)axs_yincamera_ownsSession:(AVCaptureSession *)session;

@end
