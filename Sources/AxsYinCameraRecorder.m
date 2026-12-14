#import "AxsYinCameraRecorder.h"
#import "AxsYinCameraConfig.h"
#import "AxsYinCameraPreferences.h"
#import "AxsYinCameraAudioHook.h"
#import "AxsYinCameraCommon.h"
#import <UIKit/UIKit.h>
#import <Photos/Photos.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreHaptics/CoreHaptics.h>
#import <unistd.h>
#import <errno.h>
#import <sys/stat.h>

// 采集执行器（mediaserverd/cameracaptured）可能以 root 运行，产物文件与目录
// 需归还给 mobile(501:501)，否则 Filza/相册/其他 App 无法正常访问。失败无害。
static void axs_yincamera_chownToMobile(NSString *path) {
    if (path.length == 0) return;
    @try {
        chown(path.fileSystemRepresentation, 501, 501);
    } @catch (NSException *e) {
    }
}

@interface AxsYinCameraRecorder ()
@property (nonatomic, strong) dispatch_queue_t sessionQueue;
@property (nonatomic, strong) AVCaptureSession *session;
@property (nonatomic, strong) AVCaptureDeviceInput *videoInput;
@property (nonatomic, strong) AVCaptureDeviceInput *audioInput;
@property (nonatomic, strong) AVCaptureMovieFileOutput *movieOutput;
// 按强度档位分别缓存 UIKit 触觉 generator（Light/Medium/Heavy），避免跨档重建。
@property (nonatomic, strong) UIImpactFeedbackGenerator *feedbackGeneratorLight;
@property (nonatomic, strong) UIImpactFeedbackGenerator *feedbackGeneratorMedium;
@property (nonatomic, strong) UIImpactFeedbackGenerator *feedbackGeneratorHeavy;
// v5.8.4：CoreHaptics 独立触觉引擎（绕开 AudioServices 在录音会话下的抑制）。
@property (nonatomic, strong) CHHapticEngine *hapticEngine;
@property (nonatomic, assign) BOOL hapticEngineReady;

@property (atomic, assign, readwrite) BOOL axs_yincamera_isVideoRecording;
@property (nonatomic, assign) BOOL tearingDown;      // 正在主动拆除，放行 stopRunning
@property (nonatomic, strong) NSURL *currentVideoURL;
// 已完成的录像分段（仅在 delegate didFinishRecording 回调时追加，绝不预填）。
// 正常单次录像 = 1 段；中断续录才会产生多段，多段才需要合并。
@property (nonatomic, strong) NSMutableArray<NSURL *> *videoSegments;
@property (nonatomic, strong) NSURL *currentSegmentURL; // 当前正在录制的分段（delegate 回调时用于去重）
@property (nonatomic, assign) BOOL videoFinalizing;      // 收尾/合并防重入
@property (nonatomic, strong) AVCaptureSessionPreset forcedPreset; // 降级尝试时临时覆盖画质
// v5.8.2：双击“录像中临时切换摄像头”的运行时状态（绝不写偏好 cameraPosition）。
// sessionCameraPosition = 当前会话实际使用的摄像头(0后/1前)，每次开始录像时从偏好初始化；
// pendingCameraSwitch = 本次 removeInput/addInput 导致旧分段收尾，delegate 回调里需立即续录。
@property (nonatomic, assign) NSInteger sessionCameraPosition;
@property (nonatomic, assign) BOOL pendingCameraSwitch;

// 相册/文件夹二选一保存（见实现处注释）。
- (void)axs_yincamera_saveVideoToLibrary:(NSURL *)url
                              completion:(void (^)(BOOL success))completion;
- (void)axs_yincamera_performSaveVideo:(NSURL *)url
                            completion:(void (^)(BOOL success))completion;
- (void)axs_yincamera_saveToPhotosAndCleanup:(NSURL *)url
                                cleanupURLs:(NSArray<NSURL *> *)cleanupURLs;
@end

@implementation AxsYinCameraRecorder

+ (instancetype)axs_yincamera_sharedRecorder {
    static AxsYinCameraRecorder *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _sessionQueue = dispatch_queue_create("com.axs.yincamera.session", DISPATCH_QUEUE_SERIAL);
        // v13：打断结束后自动续录（对标 SneakyCam 的中断恢复机制）。
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(axs_yincamera_sessionInterruptionEnded:)
                                                     name:AVCaptureSessionInterruptionEndedNotification
                                                   object:nil];
        // 震动器不在单例创建时构造（安装可能在 SpringBoard 启动早期触发），
        // 改为首次使用时在主线程惰性创建，避免注入阶段触碰 UIKit。

        // v5.8.1：启动时清理“owner 已退出”的孤儿录像状态（注销/强杀残留），
        // 避免新进程一直误判“对端正在录像”而无法开始/停止。后台队列执行，不阻塞注入。
        dispatch_async(_sessionQueue, ^{
            @try {
                NSDictionary *st = [NSDictionary dictionaryWithContentsOfFile:AxsYinCameraStatePath];
                if ([st[AxsYinCameraStateVideo] boolValue]) {
                    pid_t owner = (pid_t)[st[AxsYinCameraStateVideoOwner] intValue];
                    BOOL alive = NO;
                    if (owner > 0) {
                        if (kill(owner, 0) == 0) alive = YES;
                        else if (errno == ESRCH) alive = NO;
                        else alive = YES;
                    }
                    if (!alive) {
                        NSMutableDictionary *clean = [st mutableCopy] ?: [NSMutableDictionary dictionary];
                        clean[AxsYinCameraStateVideo] = @NO;
                        clean[AxsYinCameraStateVideoOwner] = @(0);
                        [clean writeToFile:AxsYinCameraStatePath atomically:YES];
                        @try {
                            chmod(AxsYinCameraStatePath.fileSystemRepresentation, 0666);
                        } @catch (__unused NSException *e) {}
                    }
                }
            } @catch (__unused NSException *e) {}
        });
    }
    return self;
}

// v13：中断结束 → 续录新分段（电影输出已被系统自动收尾，会话若仍 running 直接续）。
- (void)axs_yincamera_sessionInterruptionEnded:(NSNotification *)note {
    AVCaptureSession *session = note.object;
    if (![self axs_yincamera_ownsSession:session]) return;
    dispatch_async(self.sessionQueue, ^{
        if (!self.axs_yincamera_isVideoRecording || !self.session || !self.movieOutput) return;
        if (self.movieOutput.isRecording) return;   // 已在录制，无需续
        if (!self.session.isRunning) {
            [self.session startRunning];
        }
        if (self.session.isRunning) {
            NSURL *url = [self axs_yincamera_outputURLForType:@"video" ext:@"mov"];
            // 新段只记录为“当前段”，等 delegate 真正收尾后再加入 videoSegments，
            // 避免把尚未写完的路径提前计入合并列表。
            self.currentSegmentURL = url;
            [self.movieOutput startRecordingToOutputFileURL:url recordingDelegate:self];
            [self axs_yincamera_broadcastState];
        } else {
        }
    });
}

#pragma mark - 配置读取

- (AxsYinCameraConfig *)axs_yincamera_config {
    return [AxsYinCameraConfig axs_yincamera_shared];
}

- (BOOL)axs_yincamera_cfgBool:(NSString *)key def:(BOOL)def {
    return [self.axs_yincamera_config axs_yincamera_boolForKey:key defaultValue:def];
}

- (NSInteger)axs_yincamera_cfgInt:(NSString *)key def:(NSInteger)def {
    return [self.axs_yincamera_config axs_yincamera_integerForKey:key defaultValue:def];
}

- (double)axs_yincamera_cfgDouble:(NSString *)key def:(double)def {
    return [self.axs_yincamera_config axs_yincamera_doubleForKey:key defaultValue:def];
}

- (NSString *)axs_yincamera_cfgString:(NSString *)key def:(NSString *)def {
    return [self.axs_yincamera_config axs_yincamera_stringForKey:key defaultValue:def];
}

#pragma mark - 权限

- (BOOL)axs_yincamera_ensureVideoPermission {
    AVAuthorizationStatus status = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    if (status == AVAuthorizationStatusAuthorized) return YES;
    if (status == AVAuthorizationStatusDenied || status == AVAuthorizationStatusRestricted) {
        return NO;
    }
    __block BOOL granted = NO;
    dispatch_semaphore_t sema = dispatch_semaphore_create(0);
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL ok) {
        granted = ok;
        dispatch_semaphore_signal(sema);
    }];
    dispatch_semaphore_wait(sema, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    if (!granted) {
        // SpringBoard 无法可靠弹出系统权限框，回调可能永远不来。
        // 不再因此放弃：继续尝试搭建会话，让 deviceInput 的真实错误说话。
    }
    return YES;
}

- (BOOL)axs_yincamera_ensureAudioPermission {
    AVAuthorizationStatus status = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
    if (status == AVAuthorizationStatusAuthorized) return YES;
    if (status == AVAuthorizationStatusDenied || status == AVAuthorizationStatusRestricted) {
        return NO;
    }
    __block BOOL granted = NO;
    dispatch_semaphore_t sema = dispatch_semaphore_create(0);
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL ok) {
        granted = ok;
        dispatch_semaphore_signal(sema);
    }];
    dispatch_semaphore_wait(sema, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    if (!granted) {
    }
    return YES;
}

#pragma mark - 设备 / 会话搭建

- (AVCaptureDevice *)axs_yincamera_videoDeviceForPosition:(AVCaptureDevicePosition)position ultraWide:(BOOL)ultraWide {
    NSMutableArray<AVCaptureDeviceType> *types = [NSMutableArray array];
    if (position == AVCaptureDevicePositionBack) {
        if (ultraWide) [types addObject:AVCaptureDeviceTypeBuiltInUltraWideCamera];
        [types addObject:AVCaptureDeviceTypeBuiltInWideAngleCamera];
        [types addObject:AVCaptureDeviceTypeBuiltInTelephotoCamera];
    } else {
        [types addObject:AVCaptureDeviceTypeBuiltInWideAngleCamera];
    }
    AVCaptureDeviceDiscoverySession *discovery =
        [AVCaptureDeviceDiscoverySession discoverySessionWithDeviceTypes:types
                                                                mediaType:AVMediaTypeVideo
                                                                 position:position];
    // discovery 返回顺序不保证，按配置的优先级逐个匹配。
    for (AVCaptureDeviceType type in types) {
        for (AVCaptureDevice *device in discovery.devices) {
            if ([device.deviceType isEqualToString:type]) return device;
        }
    }
    return discovery.devices.firstObject;
}

- (AVCaptureSessionPreset)axs_yincamera_presetFromQuality {
    if (self.forcedPreset) return self.forcedPreset;   // 降级尝试的临时覆盖
    switch ([self axs_yincamera_cfgInt:@"videoQuality" def:0]) {
        case 1:  return AVCaptureSessionPreset1280x720;
        case 2:  return AVCaptureSessionPreset640x480;
        default: return AVCaptureSessionPresetHigh;
    }
}

// startRunning 重试（相机可能被短暂占用；重试间隔 0.5 秒，共 3 次）。
- (BOOL)axs_yincamera_tryStartRunning:(NSString *)tag {
    for (int attempt = 1; attempt <= 3; attempt++) {
        // v5.3：后台保活改由 mediaserverd/cameracaptured 守护进程内的
        // AxsYinCameraDaemonHook 在服务端完成（见 Controller 双进程分流），
        // SpringBoard 客户端不再安装已证明无效的 FigCapture 补丁。
        [self.session startRunning];
        if (self.session.isRunning) {
            // v5.8.4：startRunning 后 AVCaptureSession 可能已重新配置音频会话，
            // 这里再确保一次“录音中允许触觉”，并读回实际值供真机诊断。
            if ([tag hasPrefix:@"video"]) {
                [self axs_yincamera_ensureHapticsAllowed];
            }
            return YES;
        }
        [NSThread sleepForTimeInterval:0.5];
    }
    return NO;
}

- (void)axs_yincamera_applyFrameRateToDevice:(AVCaptureDevice *)device {
    NSInteger fps = [self axs_yincamera_cfgInt:@"videoFPS" def:0] == 1 ? 60 : 30;
    CMTime duration = CMTimeMake(1, (int32_t)fps);
    NSError *error = nil;
    if (![device lockForConfiguration:&error]) {
        return;
    }
    BOOL supported = NO;
    for (AVFrameRateRange *range in device.activeFormat.videoSupportedFrameRateRanges) {
        if (CMTimeCompare(duration, range.minFrameDuration) >= 0 &&
            CMTimeCompare(duration, range.maxFrameDuration) <= 0) {
            supported = YES;
            break;
        }
    }
    if (supported) {
        device.activeVideoMinFrameDuration = duration;
        device.activeVideoMaxFrameDuration = duration;
    }
    [device unlockForConfiguration];
}

- (void)axs_yincamera_applyTorchToDevice:(AVCaptureDevice *)device {
    if (![self axs_yincamera_cfgBool:@"torchEnabled" def:NO]) return;
    if (device.position != AVCaptureDevicePositionBack || !device.hasTorch) return;
    NSError *error = nil;
    if (![device lockForConfiguration:&error]) return;
    if ([device isTorchModeSupported:AVCaptureTorchModeOn]) {
        float level = (float)[self axs_yincamera_cfgDouble:@"torchLevel" def:0.5];
        level = MAX(0.1f, MIN(1.0f, level));
        [device setTorchModeOnWithLevel:level error:&error];
    }
    [device unlockForConfiguration];
}

- (void)axs_yincamera_disableTorchForDevice:(AVCaptureDevice *)device {
    if (!device || !device.hasTorch) return;
    @try {
        [device lockForConfiguration:nil];
        [device setTorchMode:AVCaptureTorchModeOff];
        [device unlockForConfiguration];
    } @catch (__unused NSException *e) {}
}

- (BOOL)axs_yincamera_activateAudioSessionForRecording:(BOOL)record {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSString *category = record ? AVAudioSessionCategoryPlayAndRecord : AVAudioSessionCategoryRecord;
    NSUInteger options = AVAudioSessionCategoryOptionAllowBluetooth;
    if ([self axs_yincamera_cfgBool:@"mixWithOthers" def:YES]) {
        options |= AVAudioSessionCategoryOptionMixWithOthers;
    }
    if (record) options |= AVAudioSessionCategoryOptionDefaultToSpeaker;
    NSError *error = nil;
    [session setCategory:category withOptions:options error:&error];
    if (error) {
        return NO;
    }
    // v5.8.3 关键修复：AVAudioSession 默认 allowHapticsAndSystemSoundsDuringRecording=NO，
    // 一旦会话正在采集音频输入（录像），系统会抑制全部触感/系统声音——这正是 v5.8.2
    // “日志显示振动已调用、录像中却物理不振，停止录像后又恢复”的根因。
    // 这里在激活会话前显式打开，允许录像进行中播放触觉反馈（iOS13+，部署目标 15.0）。
    if ([session respondsToSelector:
            @selector(setAllowHapticsAndSystemSoundsDuringRecording:error:)]) {
        [session setAllowHapticsAndSystemSoundsDuringRecording:YES error:NULL];
    }
    [session setActive:YES error:&error];
    if (error) {
        return NO;
    }
    // 激活成功后再幂等补设一次：个别 iOS 版本要求该属性在 active 之后生效，
    // 重复设 YES 无副作用，确保录像全程触觉通道保持打开。
    if ([session respondsToSelector:
            @selector(setAllowHapticsAndSystemSoundsDuringRecording:error:)]) {
        [session setAllowHapticsAndSystemSoundsDuringRecording:YES error:NULL];
    }
    return YES;
}

- (void)axs_yincamera_deactivateAudioSessionIfIdle {
    if (self.axs_yincamera_isVideoRecording) return;
    [[AVAudioSession sharedInstance] setActive:NO
                                   withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                                         error:nil];
}

// 搭建视频会话。withMovie=YES 时额外加入录像输出。
- (BOOL)axs_yincamera_setupSessionWithMovieOutput:(BOOL)withMovie recordAudio:(BOOL)recordAudio {
    AVCaptureSession *session = [[AVCaptureSession alloc] init];
    session.sessionPreset = [self axs_yincamera_presetFromQuality];

    AVCaptureDevicePosition position = [self axs_yincamera_cfgInt:@"cameraPosition" def:0] == 1
        ? AVCaptureDevicePositionFront : AVCaptureDevicePositionBack;
    BOOL ultraWide = [self axs_yincamera_cfgBool:@"ultraWide" def:NO];
    AVCaptureDevice *videoDevice = [self axs_yincamera_videoDeviceForPosition:position ultraWide:ultraWide];
    if (!videoDevice) {
        return NO;
    }

    NSError *error = nil;
    AVCaptureDeviceInput *videoInput = [AVCaptureDeviceInput deviceInputWithDevice:videoDevice error:&error];
    if (error || !videoInput) {
        return NO;
    }
    if (![session canAddInput:videoInput]) {
        return NO;
    }
    [session addInput:videoInput];
    self.videoInput = videoInput;
    // 会话实际摄像头位置以偏好为初始值；录像中双击只临时翻转本字段，不回写偏好。
    self.sessionCameraPosition = (position == AVCaptureDevicePositionFront) ? 1 : 0;
    self.pendingCameraSwitch = NO;

    self.audioInput = nil;
    if (recordAudio) {
        AVCaptureDevice *audioDevice = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeAudio];
        AVCaptureDeviceInput *audioInput = [AVCaptureDeviceInput deviceInputWithDevice:audioDevice error:&error];
        if (audioInput && [session canAddInput:audioInput]) {
            [session addInput:audioInput];
            self.audioInput = audioInput;
        } else {
        }
    }

    self.movieOutput = nil;
    if (withMovie) {
        AVCaptureMovieFileOutput *movieOutput = [[AVCaptureMovieFileOutput alloc] init];
        if ([session canAddOutput:movieOutput]) {
            [session addOutput:movieOutput];
            self.movieOutput = movieOutput;
        } else {
            return NO;
        }
    }

    [self axs_yincamera_applyFrameRateToDevice:videoDevice];
    [self axs_yincamera_applyTorchToDevice:videoDevice];
    if (recordAudio) [self axs_yincamera_activateAudioSessionForRecording:YES];

    self.session = session;
    return YES;
}

- (void)axs_yincamera_teardownSession {
    self.tearingDown = YES;
    @try {
        if (self.movieOutput.isRecording) [self.movieOutput stopRecording];
        if (self.session.isRunning) [self.session stopRunning];
        [self axs_yincamera_disableTorchForDevice:self.videoInput.device];
    } @catch (__unused NSException *e) {}
    self.session = nil;
    self.videoInput = nil;
    self.audioInput = nil;
    self.movieOutput = nil;
    // 复位录像收尾状态，保证下一次录像从干净状态开始（finalize 各出口已自行置 NO，
    // 这里兜底处理异常路径下可能残留的 YES，避免“收尾已在进行”挡住下次录像）。
    self.videoFinalizing = NO;
    self.videoSegments = nil;
    self.currentSegmentURL = nil;
    self.pendingCameraSwitch = NO;
    self.sessionCameraPosition = 0;
    self.tearingDown = NO;
    [self axs_yincamera_deactivateAudioSessionIfIdle];
}

#pragma mark - 落盘路径

- (NSString *)axs_yincamera_fileBaseNameForType:(NSString *)type {
    NSDate *now = [NSDate date];
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.dateFormat = @"yyyyMMdd";
    NSString *date = [formatter stringFromDate:now];
    formatter.dateFormat = @"HHmmssSSS";
    NSString *time = [formatter stringFromDate:now];

    // v5.5：默认模板必须带 {time}（HHmmssSSS 毫秒），保证每次录像文件名唯一。
    // 旧默认 YC-{date}-{type} 只精确到天，同一天多次录像同名互相覆盖，且会让
    // 合并导出路径与输入路径相同而失败（status=4 无法存储）。
    NSString *tpl = [self axs_yincamera_cfgString:@"filenameTemplate" def:@"YC-{date}-{time}-{type}"];
    if (tpl.length == 0) tpl = @"YC-{date}-{time}-{type}";
    NSString *base = tpl;
    base = [base stringByReplacingOccurrencesOfString:@"{date}" withString:date];
    base = [base stringByReplacingOccurrencesOfString:@"{time}" withString:time];
    base = [base stringByReplacingOccurrencesOfString:@"{type}" withString:type];
    base = [base stringByReplacingOccurrencesOfString:@"{seq}" withString:time];

    NSCharacterSet *illegal = [NSCharacterSet characterSetWithCharactersInString:@"/:\\?%*|\"<>"];
    base = [[base componentsSeparatedByCharactersInSet:illegal] componentsJoinedByString:@"_"];
    if (base.length == 0) base = [NSString stringWithFormat:@"YC-%@-%@", date, type];
    return base;
}

- (NSURL *)axs_yincamera_outputURLForType:(NSString *)type ext:(NSString *)ext {
    // 录像统一落盘到 /var/mobile/Media/Camera（与参考插件一致，便于 Filza 查看）。
    NSString *folder = [self axs_yincamera_cfgString:@"saveFolder" def:@"Camera"];
    folder = folder.lastPathComponent;  // 只取末级目录，防止路径穿越
    if (folder.length == 0) folder = @"Camera";
    NSString *directory = [@"/var/mobile/Media" stringByAppendingPathComponent:folder];

    NSError *error = nil;
    [[NSFileManager defaultManager] createDirectoryAtPath:directory
                              withIntermediateDirectories:YES attributes:nil error:&error];
    axs_yincamera_chownToMobile(directory);  // 目录归属交给 mobile，便于 Filza 直接管理

    NSString *fileName = [NSString stringWithFormat:@"%@.%@", [self axs_yincamera_fileBaseNameForType:type], ext];
    return [NSURL fileURLWithPath:[directory stringByAppendingPathComponent:fileName]];
}

#pragma mark - 相册（best-effort，失败不影响文件落盘）

// 保存到系统相册。completion 在相册写入结束后回调（success=是否成功）；
// 未开启 saveToPhotos 时直接回调 NO（调用方据此走“仅文件夹”分支，不做清理）。
- (void)axs_yincamera_saveVideoToLibrary:(NSURL *)url
                              completion:(void (^)(BOOL success))completion {
    if (![self axs_yincamera_cfgBool:@"saveToPhotos" def:NO]) {
        if (completion) completion(NO);
        return;
    }
    @try {
        PHAuthorizationStatus status = [PHPhotoLibrary authorizationStatus];
        if (status == PHAuthorizationStatusNotDetermined) {
            [PHPhotoLibrary requestAuthorization:^(PHAuthorizationStatus s) {
                if (s == PHAuthorizationStatusAuthorized || s == PHAuthorizationStatusLimited) {
                    [self axs_yincamera_performSaveVideo:url completion:completion];
                } else {
                    if (completion) completion(NO);
                }
            }];
        } else if (status == PHAuthorizationStatusAuthorized || status == PHAuthorizationStatusLimited) {
            [self axs_yincamera_performSaveVideo:url completion:completion];
        } else {
            if (completion) completion(NO);
        }
    } @catch (__unused NSException *e) {
        if (completion) completion(NO);
    }
}

- (void)axs_yincamera_performSaveVideo:(NSURL *)url
                            completion:(void (^)(BOOL success))completion {
    // 保存前校验：文件必须存在、非空、可读，避免 PHPhotosError 3303（资源无效/已删除）。
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDictionary *attrs = [fm attributesOfItemAtPath:url.path error:nil];
    unsigned long long size = [attrs fileSize];
    if (![fm fileExistsAtPath:url.path] || size == 0) {
        if (completion) completion(NO);
        return;
    }
    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
        [PHAssetCreationRequest creationRequestForAssetFromVideoAtFileURL:url];
    } completionHandler:^(BOOL success, NSError *error) {
        if (completion) completion(success);
    }];
}

// 相册模式（saveToPhotos=YES）专用：把视频存入系统相册，确认成功后删除本次录像在
// /var/mobile/Media/Camera 下的全部产物（主文件 + 多段碎片 + 合并临时文件），实现
// “只留相册、文件夹不留文件”。必须在 success 回调里删：creationRequest 是异步复制，
// 提前删除源文件会触发 PHPhotosError 3303。保存失败/未授权时不删，保留文件夹文件兜底，
// 避免丢视频（正常成功路径下文件夹最终为空）。
- (void)axs_yincamera_saveToPhotosAndCleanup:(NSURL *)url
                                cleanupURLs:(NSArray<NSURL *> *)cleanupURLs {
    [self axs_yincamera_saveVideoToLibrary:url completion:^(BOOL success) {
        if (!success) return;  // 失败保留源文件，用户仍可在 Filza 取回
        NSFileManager *fm = [NSFileManager defaultManager];
        for (NSURL *u in cleanupURLs) {
            if (u) [fm removeItemAtURL:u error:nil];
        }
    }];
}

#pragma mark - 反馈 / 状态广播

// v5.8.4：在振动前一刻强制打开“录音中允许触觉/系统声音”。
// AVCaptureSession startRunning 可能重新配置音频会话、把该属性重置为默认 NO，
// 因此不能只在 setupSession 时设一次；每次振动前都确保为 YES。
- (void)axs_yincamera_ensureHapticsAllowed {
    AVAudioSession *s = [AVAudioSession sharedInstance];
    if (![s respondsToSelector:@selector(setAllowHapticsAndSystemSoundsDuringRecording:error:)]) {
        return;
    }
    [s setAllowHapticsAndSystemSoundsDuringRecording:YES error:NULL];
}

// v5.8.4：CoreHaptics 独立引擎通道。它走系统 haptic server，不经过 AudioServices
// 的“录音抑制系统声音”策略，也不依赖 UIWindowScene，作为录像中强制振动的主力候选。
- (BOOL)axs_yincamera_playCoreHapticWithIntensity:(double)intensity sharpness:(double)sharpness duration:(NSTimeInterval)duration {
    @try {
        if (!self.hapticEngine) {
            NSError *initErr = nil;
            // 绑定当前音频会话，使引擎与录像会话共享中断/路由状态。
            CHHapticEngine *engine =
                [[CHHapticEngine alloc] initWithAudioSession:[AVAudioSession sharedInstance]
                                                       error:&initErr];
            if (!engine || initErr) {
                return NO;
            }
            // 不设置 playsAudioOnly（iOS16+，部署目标 15.0）；默认 NO 即播放触觉。
            __weak typeof(self) weakSelf = self;
            engine.resetHandler = ^{
                weakSelf.hapticEngineReady = NO;
                weakSelf.hapticEngine = nil;
            };
            self.hapticEngine = engine;
        }
        NSError *startErr = nil;
        if (!self.hapticEngineReady) {
            BOOL started = [self.hapticEngine startAndReturnError:&startErr];
            if (!started || startErr) {
                return NO;
            }
            self.hapticEngineReady = YES;
        }
        // 一次瞬态触觉：强度/锐度/时长由当前场景滑条决定（录像默认 1.0/0.9/0.18）。
        CHHapticEventParameter *intensityParam =
            [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity
                                                        value:intensity];
        CHHapticEventParameter *sharpnessParam =
            [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness
                                                            value:sharpness];
        CHHapticEvent *event =
            [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticTransient
                                          parameters:@[intensityParam, sharpnessParam]
                                        relativeTime:0.0
                                            duration:duration];
        NSError *patErr = nil;
        CHHapticPattern *pattern = [[CHHapticPattern alloc] initWithEvents:@[event]
                                                              parameters:@[]
                                                                   error:&patErr];
        if (!pattern || patErr) {
            return NO;
        }
        NSError *playerErr = nil;
        id<CHHapticPatternPlayer> player =
            [self.hapticEngine createPlayerWithPattern:pattern error:&playerErr];
        if (!player || playerErr) {
            return NO;
        }
        NSError *playErr = nil;
        BOOL played = [player startAtTime:0.0 error:&playErr];
        if (!played || playErr) {
            return NO;
        }
        return YES;
    } @catch (NSException *e) {
        return NO;
    }
}

// 按场景触发振动。event 取值：
//   video = 长按开始/停止录像（开始与停止共用同一组配置）
//   front = 录像中双击切到前置摄像头
//   back  = 录像中双击切到后置摄像头
// 每个场景独立配置强度(0~100%)与时长(秒)。强度为 0 表示该场景完全不振动；
// 强度 >=90% 时叠加无法调参的系统强振动通道，低强度档只走可调的
// CoreHaptics / UIKit / 显式模式，让“轻重长短”真实生效；
// 低强度档若 CoreHaptics 失败，再用 1519 兜底，保证至少有一次反馈。
- (void)axs_yincamera_fireHapticForEvent:(NSString *)event {
    NSString *intensityKey;
    NSString *durationKey;
    NSInteger defaultIntensity;
    double defaultDuration;
    if ([event isEqualToString:@"front"]) {
        intensityKey = @"hapticFrontIntensity";
        durationKey = @"hapticFrontDuration";
        defaultIntensity = 50;
        defaultDuration = 0.10;
    } else if ([event isEqualToString:@"back"]) {
        intensityKey = @"hapticBackIntensity";
        durationKey = @"hapticBackDuration";
        defaultIntensity = 95;
        defaultDuration = 0.25;
    } else {
        // video：长按开始/停止共用同一组振动。
        intensityKey = @"hapticVideoIntensity";
        durationKey = @"hapticVideoDuration";
        defaultIntensity = 100;
        defaultDuration = 0.18;
    }

    NSInteger intensityPercent = [self axs_yincamera_cfgInt:intensityKey def:defaultIntensity];
    double duration = [self axs_yincamera_cfgDouble:durationKey def:defaultDuration];
    if (intensityPercent < 0) intensityPercent = 0;
    if (intensityPercent > 100) intensityPercent = 100;
    if (duration < 0.05) duration = 0.05;
    if (duration > 0.60) duration = 0.60;
    // 强度拖到 0：该场景完全静默（替代已移除的全局振动开关，可按场景单独关闭）。
    if (intensityPercent <= 0) {
        return;
    }
    double intensity = (double)intensityPercent / 100.0;
    // 锐度随强度联动：轻档柔和、重档锐利（0.35~0.95）。
    double sharpness = 0.35 + 0.60 * intensity;
    BOOL strongChannel = (intensityPercent >= 90);

    // 统一在主线程触发全部触觉（SpringBoard 主线程持有完整 haptic engine 与音频服务连接）。
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            [self axs_yincamera_ensureHapticsAllowed];

            // UIKit 触觉：按强度映射 Light/Medium/Heavy，按样式复用长期 generator 并预热。
            UIImpactFeedbackStyle style;
            if (intensity < 0.34) {
                style = UIImpactFeedbackStyleLight;
            } else if (intensity < 0.67) {
                style = UIImpactFeedbackStyleMedium;
            } else {
                style = UIImpactFeedbackStyleHeavy;
            }
            // 按样式分别缓存 generator（不读取未在 SDK 头暴露的 style 属性），
            // 强度跨档时切换到对应样式实例并预热。
            UIImpactFeedbackGenerator *gen = nil;
            switch (style) {
                case UIImpactFeedbackStyleLight:
                    if (!self.feedbackGeneratorLight) {
                        self.feedbackGeneratorLight =
                            [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
                    }
                    gen = self.feedbackGeneratorLight;
                    break;
                case UIImpactFeedbackStyleMedium:
                    if (!self.feedbackGeneratorMedium) {
                        self.feedbackGeneratorMedium =
                            [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
                    }
                    gen = self.feedbackGeneratorMedium;
                    break;
                case UIImpactFeedbackStyleHeavy:
                default:
                    if (!self.feedbackGeneratorHeavy) {
                        self.feedbackGeneratorHeavy =
                            [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleHeavy];
                    }
                    gen = self.feedbackGeneratorHeavy;
                    break;
            }
            [gen prepare];
            [gen impactOccurred];

            // CoreHaptics 独立引擎（v5.8.4 真机验证主力通道），参数随场景滑条。
            BOOL okCore = [self axs_yincamera_playCoreHapticWithIntensity:intensity
                                                               sharpness:sharpness
                                                                duration:duration];

            // 显式振动模式（私有入口），强度/时长同样可调。
            BOOL okPattern = axs_yincamera_playHapticPatternDirect(@[@(duration * 1000.0)], intensity);

            // 固定系统强振动（1519/Alert/4095 无法调参）：仅高强度档叠加，避免覆盖轻/中手感；
            // 低强度档仅在 CoreHaptics 失败时用 1519 兜底。
            BOOL ok1519 = NO;
            BOOL okAlert = NO;
            if (strongChannel) {
                ok1519 = axs_yincamera_playSystemSoundDirect(1519);
                okAlert = axs_yincamera_playAlertSoundDirect(1519);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    axs_yincamera_playSystemSoundDirect(4095);
                });
            } else if (!okCore) {
                ok1519 = axs_yincamera_playSystemSoundDirect(1519);
            }

            if (!okCore || !okPattern || (strongChannel && (!ok1519 || !okAlert))) {
            }
        } @catch (NSException *e) {
        }
    });
}

- (void)axs_yincamera_broadcastState {
    // v10 双进程竞争：状态文件带录像归属 PID。
    // 本进程停止录像时只清自己拥有的录像位，绝不抹掉对端（守护进程）正在录制的状态。
    NSMutableDictionary *state =
        [[NSDictionary dictionaryWithContentsOfFile:AxsYinCameraStatePath] mutableCopy];
    if (!state) state = [NSMutableDictionary dictionary];
    int myPid = (int)getpid();
    if (self.axs_yincamera_isVideoRecording) {
        state[AxsYinCameraStateVideo] = @YES;
        state[AxsYinCameraStateVideoOwner] = @(myPid);
    } else {
        if ([state[AxsYinCameraStateVideoOwner] intValue] == myPid) {
            state[AxsYinCameraStateVideo] = @NO;
        }
    }
    [state writeToFile:AxsYinCameraStatePath atomically:YES];
    // 原子写入经临时文件 rename，最终权限可能受 umask 影响；显式放开为 0666，
    // 保证 mediaserverd/cameracaptured 等不同用户的守护进程都能读到录像状态。
    @try {
        chmod(AxsYinCameraStatePath.fileSystemRepresentation, 0666);
    } @catch (__unused NSException *e) {}
    // 通知守护进程即时刷新录像状态缓存（省电：避免其在高频 hook 里轮询读盘）。
    @try {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge CFStringRef)AxsYinCameraNotifyStateChanged, NULL, NULL, TRUE);
    } @catch (__unused NSException *e) {}
}

#pragma mark - 录像

- (void)axs_yincamera_toggleVideo {
    // 统一串行到 sessionQueue 后再判断录制状态，避免手势线程与采集线程跨线程读写
    // isVideoRecording 产生竞态（快速反复长按切换时可能误判“该开还是该关”）。
    dispatch_async(self.sessionQueue, ^{
        if (self.axs_yincamera_isVideoRecording) {
            [self axs_yincamera_innerStopVideo];
        } else {
            [self axs_yincamera_innerStartVideo];
        }
    });
}

// 录像中临时切换前后摄像头（v5.8.2 语义修正）：
//  - 只在“正在录像”时作用于当前 AVCaptureSession，热切换 videoInput；
//  - 绝不写偏好 cameraPosition——设置面板里的摄像头选择始终是“下次开始录像”的默认值，
//    双击切换只影响当前这一段录像，停止后下次开始仍按面板选择；
//  - 基于会话实际位置 sessionCameraPosition 翻转，录像中反复双击可在前/后之间来回切；
//  - removeInput 会让 MovieFileOutput 结束当前分段，delegate 回调里据 pendingCameraSwitch
//    立即用新摄像头续录下一段，最终由分段合并成一个连续视频。
- (void)axs_yincamera_switchCamera {
    dispatch_async(self.sessionQueue, ^{
        @try {
            BOOL recording = self.axs_yincamera_isVideoRecording;
            AVCaptureSession *session = self.session;
            AVCaptureDeviceInput *oldInput = self.videoInput;

            // 非录像中：不切换、不写偏好、不振动（v5.8.3 按用户要求静默忽略）。
            // 避免双击改动设置面板里的默认摄像头，也避免“没在录像却振一下”的多余反馈。
            if (!recording || !session || !oldInput || !self.movieOutput) {
                return;
            }

            NSInteger cur = self.sessionCameraPosition;
            NSInteger next = (cur == 1) ? 0 : 1;
            AVCaptureDevicePosition pos = (next == 1) ? AVCaptureDevicePositionFront
                                                      : AVCaptureDevicePositionBack;
            BOOL ultraWide = [self axs_yincamera_cfgBool:@"ultraWide" def:NO];

            AVCaptureDevice *newDevice =
                [self axs_yincamera_videoDeviceForPosition:pos ultraWide:ultraWide];
            if (!newDevice) {
                [self axs_yincamera_fireHapticForEvent:@"video"];
                return;
            }

            NSError *inputErr = nil;
            AVCaptureDeviceInput *newInput =
                [AVCaptureDeviceInput deviceInputWithDevice:newDevice error:&inputErr];
            if (!newInput || inputErr) {
                [self axs_yincamera_fireHapticForEvent:@"video"];
                return;
            }

            // 标记“切换分段待续录”：旧分段在 delegate 回调里收尾后立即续录。
            self.pendingCameraSwitch = YES;

            [session beginConfiguration];
            [session removeInput:oldInput];
            if ([session canAddInput:newInput]) {
                [session addInput:newInput];
                self.videoInput = newInput;
                self.sessionCameraPosition = next;
                [session commitConfiguration];
                [self axs_yincamera_applyFrameRateToDevice:newDevice];
                [self axs_yincamera_applyTorchToDevice:newDevice];
                // 切换成功：按实际切到的前/后摄像头触发对应振动模式（盲操作区分方向）。
                [self axs_yincamera_fireHapticForEvent:(next == 1 ? @"front" : @"back")];
            } else {
                // 无法加入新输入：回滚旧输入，清除待续录标志，保证会话仍可用。
                [session addInput:oldInput];
                [session commitConfiguration];
                self.pendingCameraSwitch = NO;
                [self axs_yincamera_fireHapticForEvent:@"video"];
            }
        } @catch (NSException *e) {
            self.pendingCameraSwitch = NO;
            [self axs_yincamera_fireHapticForEvent:@"video"];
        }
    });
}

// 摄像头热切换后，旧分段已在 delegate 收尾，立即用当前（新）摄像头续录下一段，
// 让录像在切换前后保持连续（最终多段无损合并为一个文件）。
- (void)axs_yincamera_continueRecordingAfterCameraSwitch {
    if (!self.axs_yincamera_isVideoRecording || !self.session || !self.movieOutput) {
        return;
    }
    if (self.movieOutput.isRecording) {
        return;
    }
    if (!self.session.isRunning) {
        [self.session startRunning];
    }
    if (self.session.isRunning && self.movieOutput.connections.count > 0) {
        NSURL *url = [self axs_yincamera_outputURLForType:@"video" ext:@"mov"];
        self.currentSegmentURL = url;
        [self.movieOutput startRecordingToOutputFileURL:url recordingDelegate:self];
        [self axs_yincamera_broadcastState];
    } else {
        // 新 input 到 movieOutput 的连接可能尚未就绪，0.15s 后在串行队列重试一次。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                       self.sessionQueue, ^{
            if (!self.axs_yincamera_isVideoRecording || !self.movieOutput) return;
            if (self.movieOutput.isRecording) return;
            if (!self.session.isRunning) [self.session startRunning];
            if (self.session.isRunning && self.movieOutput.connections.count > 0) {
                NSURL *url = [self axs_yincamera_outputURLForType:@"video" ext:@"mov"];
                self.currentSegmentURL = url;
                [self.movieOutput startRecordingToOutputFileURL:url recordingDelegate:self];
                [self axs_yincamera_broadcastState];
            } else {
            }
        });
    }
}

- (void)axs_yincamera_innerStartVideo {
    if (self.axs_yincamera_isVideoRecording) {
        return;
    }
    // 双进程竞争让路：对端（mediaserverd 或 SpringBoard）已在录像时本进程不重复录。
    // v5.8.1：让路前必须确认 owner 进程仍存活。SpringBoard 被注销/强杀（postinst 用
    // killall -9）时来不及写 video=NO，状态文件会残留 video=YES+旧 pid，导致新进程每次
    // 都“让路”、既不能开始也不能停止（表现为长按/测试按钮都不录像，必须注销）。
    NSDictionary *existingState = [NSDictionary dictionaryWithContentsOfFile:AxsYinCameraStatePath];
    pid_t myPid = getpid();
    pid_t ownerPid = (pid_t)[existingState[AxsYinCameraStateVideoOwner] intValue];
    if ([existingState[AxsYinCameraStateVideo] boolValue] && ownerPid != myPid) {
        BOOL ownerAlive = NO;
        if (ownerPid > 0) {
            if (kill(ownerPid, 0) == 0) {
                ownerAlive = YES;  // 进程存在且可发信号
            } else if (errno == ESRCH) {
                ownerAlive = NO;   // 进程不存在 → 孤儿状态
            } else {
                ownerAlive = YES;  // EPERM 等：保守视为存活，避免误判抢占
            }
        }
        if (ownerAlive) {
            return;
        }
        // owner 已退出：清理孤儿录像状态，本进程接管，避免死锁。
        NSMutableDictionary *cleanState = [existingState mutableCopy] ?: [NSMutableDictionary dictionary];
        cleanState[AxsYinCameraStateVideo] = @NO;
        cleanState[AxsYinCameraStateVideoOwner] = @(0);
        [cleanState writeToFile:AxsYinCameraStatePath atomically:YES];
        @try {
            chmod(AxsYinCameraStatePath.fileSystemRepresentation, 0666);
        } @catch (__unused NSException *e) {}
    }
    if (![self axs_yincamera_cfgBool:@"recordVideo" def:YES]) {
        [self axs_yincamera_broadcastState];
        return;
    }
    if (![self axs_yincamera_ensureVideoPermission]) {
        [self axs_yincamera_broadcastState];
        return;
    }

    // 配置回显：确认面板改动确实生效（排查"设置没效果"）。

    BOOL recordAudio = [self axs_yincamera_cfgBool:@"recordAudio" def:YES];
    if (recordAudio && ![self axs_yincamera_ensureAudioPermission]) recordAudio = NO;

    if (![self axs_yincamera_setupSessionWithMovieOutput:YES recordAudio:recordAudio]) {
        [self axs_yincamera_broadcastState];
        return;
    }

    // 启动降级矩阵：常规 → 去麦克风 → 中画质，逐级排查系统拒绝原因。
    BOOL started = [self axs_yincamera_tryStartRunning:@"video"];
    if (!started) {
        [self axs_yincamera_teardownSession];
        if ([self axs_yincamera_setupSessionWithMovieOutput:YES recordAudio:NO]) {
            started = [self axs_yincamera_tryStartRunning:@"video-无音频"];
        }
    }
    if (!started) {
        [self axs_yincamera_teardownSession];
        self.forcedPreset = AVCaptureSessionPresetMedium;
        if ([self axs_yincamera_setupSessionWithMovieOutput:YES recordAudio:NO]) {
            started = [self axs_yincamera_tryStartRunning:@"video-中画质"];
        }
        self.forcedPreset = nil;
    }
    if (!started) {
        [self axs_yincamera_teardownSession];
        [self axs_yincamera_broadcastState];
        return;
    }

    NSURL *url = [self axs_yincamera_outputURLForType:@"video" ext:@"mov"];
    self.currentVideoURL = url;
    self.currentSegmentURL = url;
    // 关键修复：segments 初始为空，只在 delegate 回调确认文件写完后追加，
    // 避免“预填 url + 回调再 add 同一 url”把单次录像误判成 2 段自合并。
    self.videoSegments = [NSMutableArray array];
    self.videoFinalizing = NO;
    [self.movieOutput startRecordingToOutputFileURL:url recordingDelegate:self];
    self.axs_yincamera_isVideoRecording = YES;
    [self axs_yincamera_fireHapticForEvent:@"video"];
    [self axs_yincamera_broadcastState];
}

- (void)axs_yincamera_innerStopVideo {
    if (!self.axs_yincamera_isVideoRecording) {
        // 可能是中断已自动收尾、delegate 尚未 finalize：若已有完成分段，补一次收尾。
        if (self.videoSegments.count > 0 && !self.videoFinalizing) {
            [self axs_yincamera_finalizeVideoSegments];
        } else {
        }
        return;
    }
    self.axs_yincamera_isVideoRecording = NO;
    // 用户主动停止：清除可能挂起的“切换续录”标志，避免延迟回调误续录。
    self.pendingCameraSwitch = NO;
    [self axs_yincamera_disableTorchForDevice:self.videoInput.device];

    if (self.movieOutput.isRecording) {
        // 正常路径：stopRecording 后 delegate didFinishRecording 会回调并 finalize。
        [self.movieOutput stopRecording];
    } else {
        // 录像曾被系统打断、输出已自动收尾（delegate 可能已回调或即将回调）。
        // 稍等一个 runloop 让 delegate 把最后一段加入，再统一收尾，避免漏段/重复。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                       self.sessionQueue, ^{
            if (!self.videoFinalizing) [self axs_yincamera_finalizeVideoSegments];
        });
    }
    [self axs_yincamera_fireHapticForEvent:@"video"];
    [self axs_yincamera_broadcastState];

    // 兜底：若 delegate 因异常未回调，6 秒后强制收尾并拆除会话，避免状态卡死。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 6 * NSEC_PER_SEC), self.sessionQueue, ^{
        // 正在异步合并/保存时绝不能拆会话，否则会打断导出与相册写入。
        if (self.videoFinalizing) {
            return;
        }
        if (self.axs_yincamera_isVideoRecording == NO && self.videoSegments.count > 0) {
            [self axs_yincamera_finalizeVideoSegments];
        } else if (self.session && self.videoSegments.count == 0) {
            // 无任何分段（录制即失败/被系统完全打断），安全拆除，避免相机长期占用。
            [self axs_yincamera_teardownSession];
        }
    });
}

#pragma mark - 会话归属

- (BOOL)axs_yincamera_ownsSession:(AVCaptureSession *)session {
    return session != nil && session == self.session;
}

#pragma mark - AVCaptureFileOutputRecordingDelegate

- (void)captureOutput:(AVCaptureFileOutput *)output
didFinishRecordingToOutputFileAtURL:(NSURL *)outputFileURL
      fromConnections:(NSArray<AVCaptureConnection *> *)connections
                error:(NSError *)error {
    if (error) {
        // 中断自动收尾时系统常带 “已停止录制” 错误，属正常；真正的写入失败会在下面按文件大小甄别。
    }
    axs_yincamera_chownToMobile(outputFileURL.path);

    // 校验文件确实存在且非空：AVCaptureMovieFileOutput 在被打断时可能产出 0 字节文件。
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:outputFileURL.path error:nil];
    unsigned long long fileSize = [attrs fileSize];

    // 分段追加与“续录/等待/收尾”决策统一放到串行 sessionQueue，避免与
    // start/stop/switch 跨线程竞态（delegate 默认在主队列回调）。
    dispatch_async(self.sessionQueue, ^{
        // 去重：同一 URL 不重复计入（旧版预填 + 回调 add 导致单段被当 2 段合并）。
        if (!self.videoSegments) self.videoSegments = [NSMutableArray array];
        BOOL already = NO;
        for (NSURL *u in self.videoSegments) {
            if ([u.path isEqualToString:outputFileURL.path]) { already = YES; break; }
        }
        if (!already && fileSize > 0) {
            [self.videoSegments addObject:outputFileURL];
        } else if (fileSize == 0) {
        }

        if (self.pendingCameraSwitch && self.axs_yincamera_isVideoRecording) {
            // 摄像头热切换导致的分段结束：立即用新摄像头续录，保持连续录制。
            self.pendingCameraSwitch = NO;
            [self axs_yincamera_continueRecordingAfterCameraSwitch];
            return;
        }

        if (self.axs_yincamera_isVideoRecording) {
            // 录像期望仍在 → 系统打断导致的自动收尾：保留分段，等中断结束续录，不拆会话。
            return;
        }

        // 用户主动停止（isVideoRecording 已在 innerStopVideo 置 NO）→ 统一收尾。
        [self axs_yincamera_finalizeVideoSegments];
    });
}

// 收尾：单段直接入库；多段（仅中断续录产生）用 AVMutableComposition 直通合并后入库。
// v5.5 修复要点：
//  1) segments 已在 delegate 去重，这里再过滤“存在且非空”的有效段；
//  2) 合并输出到 NSTemporaryDirectory 下的独立临时文件，绝不能与输入段同路径
//     （旧版输出路径==输入路径，AVAssetExportSession 无法覆盖正在读取的文件，status=4）；
//  3) 合并成功后再 move 到 /var/mobile/Media/Camera 的唯一最终文件名；
//  4) 任何情况下都不提前删除源分段——相册保存是异步的，旧版“先删后存”导致
//     PHPhotosError 3303（资源已不存在）。原始分段保留在目录，便于 Filza 查找。
- (void)axs_yincamera_finalizeVideoSegments {
    if (self.videoFinalizing) {
        return;
    }
    self.videoFinalizing = YES;

    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSURL *> *valid = [NSMutableArray array];
    for (NSURL *u in (self.videoSegments ?: @[])) {
        NSDictionary *a = [fm attributesOfItemAtPath:u.path error:nil];
        if (a && [a fileSize] > 0) {
            [valid addObject:u];
        }
    }
    self.videoSegments = nil;
    self.currentSegmentURL = nil;

    if (valid.count == 0) {
        self.videoFinalizing = NO;
        [self axs_yincamera_teardownSession];
        return;
    }

    // 本次录像的保存模式与产物清单：
    //  photoMode=YES（开“保存到系统相册”）→ 相册成功后删除下列全部文件，Camera 文件夹不留；
    //  photoMode=NO（默认，仅文件夹）→ 不存相册、不删除，文件保留在 Camera。
    BOOL photoMode = [self axs_yincamera_cfgBool:@"saveToPhotos" def:NO];
    NSMutableArray<NSURL *> *cleanupURLs = [NSMutableArray arrayWithArray:valid];

    // 单段：这是最常见的正常录像路径，直接保存，不做任何合并（避免自合并失败）。
    if (valid.count == 1) {
        NSURL *finalURL = valid.firstObject;
        axs_yincamera_chownToMobile(finalURL.path);
        self.currentVideoURL = finalURL;
        if (photoMode) {
            [self axs_yincamera_saveToPhotosAndCleanup:finalURL cleanupURLs:cleanupURLs];
        } else {
            [self axs_yincamera_saveVideoToLibrary:finalURL completion:nil];
        }
        self.videoFinalizing = NO;
        [self axs_yincamera_teardownSession];
        return;
    }

    // 多段：仅中断续录才会走到。直通合并（不重编码、无损拼接）。
    AVMutableComposition *composition = [AVMutableComposition composition];
    for (NSString *mediaType in @[AVMediaTypeVideo, AVMediaTypeAudio]) {
        AVMutableCompositionTrack *track =
            [composition addMutableTrackWithMediaType:mediaType
                                     preferredTrackID:kCMPersistentTrackID_Invalid];
        if (!track) continue;
        CMTime cursor = kCMTimeZero;
        for (NSURL *seg in valid) {
            AVURLAsset *asset = [AVURLAsset URLAssetWithURL:seg options:nil];
            NSArray<AVAssetTrack *> *assetTracks = [asset tracksWithMediaType:mediaType];
            if (assetTracks.count == 0) continue;
            NSError *insertError = nil;
            BOOL ok = [track insertTimeRange:CMTimeRangeMake(kCMTimeZero, asset.duration)
                                     ofTrack:assetTracks.firstObject
                                      atTime:cursor
                                       error:&insertError];
            if (!ok) {
            }
            cursor = CMTimeAdd(cursor, asset.duration);
        }
    }

    // 独立临时输出路径：与所有输入段不同，避免导出时读写同一文件。
    NSString *tmpDir = NSTemporaryDirectory();
    NSString *tmpName = [NSString stringWithFormat:@"YC-merge-%@.mov", NSUUID.UUID.UUIDString];
    NSURL *tmpURL = [NSURL fileURLWithPath:[tmpDir stringByAppendingPathComponent:tmpName]];
    // 最终产物路径（唯一文件名，带毫秒时间戳）。
    NSURL *finalURL = [self axs_yincamera_outputURLForType:@"video" ext:@"mov"];
    // 合并临时文件与最终产物也纳入“相册成功后清理”清单（文件夹模式下不删，保持原行为）。
    [cleanupURLs addObject:tmpURL];
    [cleanupURLs addObject:finalURL];

    AVAssetExportSession *exporter =
        [AVAssetExportSession exportSessionWithAsset:composition
                                          presetName:AVAssetExportPresetPassthrough];
    if (!exporter) {
        if (photoMode) {
            [self axs_yincamera_saveToPhotosAndCleanup:valid.firstObject cleanupURLs:cleanupURLs];
        } else {
            [self axs_yincamera_saveVideoToLibrary:valid.firstObject completion:nil];
        }
        self.videoFinalizing = NO;
        [self axs_yincamera_teardownSession];
        return;
    }
    exporter.outputURL = tmpURL;
    exporter.outputFileType = AVFileTypeQuickTimeMovie;
    exporter.shouldOptimizeForNetworkUse = NO;
    __weak typeof(self) weakSelf = self;
    [exporter exportAsynchronouslyWithCompletionHandler:^{
        __strong typeof(weakSelf) self = weakSelf;
        dispatch_async(self.sessionQueue, ^{
            NSFileManager *fm2 = [NSFileManager defaultManager];
            if (exporter.status == AVAssetExportSessionStatusCompleted &&
                [fm2 fileExistsAtPath:tmpURL.path]) {
                NSError *moveError = nil;
                // 若最终路径已存在（极小概率同毫秒），先移除再移动。
                if ([fm2 fileExistsAtPath:finalURL.path]) [fm2 removeItemAtURL:finalURL error:nil];
                BOOL moved = [fm2 moveItemAtURL:tmpURL toURL:finalURL error:&moveError];
                if (moved) {
                    axs_yincamera_chownToMobile(finalURL.path);
                    self.currentVideoURL = finalURL;
                    if (photoMode) {
                        [self axs_yincamera_saveToPhotosAndCleanup:finalURL cleanupURLs:cleanupURLs];
                    } else {
                        [self axs_yincamera_saveVideoToLibrary:finalURL completion:nil];
                    }
                } else {
                    // move 失败：相册模式保存 tmpURL，成功后由 cleanup 统一删除（不能在此立即删，
                    // 否则相册异步复制尚未完成会触发 3303）；文件夹模式不存相册，可立即清理 tmp。
                    if (photoMode) {
                        [self axs_yincamera_saveToPhotosAndCleanup:tmpURL cleanupURLs:cleanupURLs];
                    } else {
                        [self axs_yincamera_saveVideoToLibrary:tmpURL completion:nil];
                        [fm2 removeItemAtURL:tmpURL error:nil];
                    }
                }
            } else {
                if (photoMode) {
                    [self axs_yincamera_saveToPhotosAndCleanup:valid.firstObject cleanupURLs:cleanupURLs];
                } else {
                    [self axs_yincamera_saveVideoToLibrary:valid.firstObject completion:nil];
                }
            }
            // 文件夹模式：合并成功时 tmpURL 已被 move 走（此处删除为 no-op）；导出失败时清理残留。
            // 相册模式：tmpURL 已纳入 cleanupURLs，等相册 success 回调后统一删除，避免竞态。
            if (!photoMode) {
                [fm2 removeItemAtURL:tmpURL error:nil];
            }
            self.videoFinalizing = NO;
            [self axs_yincamera_teardownSession];
        });
    }];
}

@end
