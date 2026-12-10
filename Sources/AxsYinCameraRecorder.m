#import "AxsYinCameraRecorder.h"
#import "AxsYinCameraConfig.h"
#import "AxsYinCameraTrace.h"
#import "AxsYinCameraCommon.h"
#import <UIKit/UIKit.h>
#import <Photos/Photos.h>
#import <unistd.h>
#import <objc/message.h>

// 采集执行器（mediaserverd/cameracaptured）可能以 root 运行，产物文件与目录
// 需归还给 mobile(501:501)，否则 Filza/相册/其他 App 无法正常访问。失败无害。
static void axs_yincamera_chownToMobile(NSString *path) {
    if (path.length == 0) return;
    @try {
        chown(path.fileSystemRepresentation, 501, 501);
    } @catch (NSException *e) {
        axs_yincamera_log(@"[path] 归属修正失败 %@: %@", path, e.reason);
    }
}

// 隐私相机静音：iOS 私有快门开关（setShutterSound: / _setShutterSound:）。
// 运行时动态调用，编译期不依赖私有头；类方法优先、实例方法兜底，全部 @try 保护。
static void axs_yincamera_applySilentShutter(AVCaptureDevice *device, BOOL enabled) {
    if (!enabled) return;
    @try {
        Class cls = [AVCaptureDevice class];
        SEL classSels[] = { @selector(setShutterSound:), NSSelectorFromString(@"_setShutterSound:") };
        for (NSUInteger i = 0; i < sizeof(classSels) / sizeof(classSels[0]); i++) {
            SEL sel = classSels[i];
            if ([cls respondsToSelector:sel]) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(cls, sel, NO);
                axs_yincamera_log(@"[photo] 已通过类方法 %@ 关闭快门声", NSStringFromSelector(sel));
                return;
            }
        }
        if (device) {
            SEL instSels[] = { @selector(setShutterSound:), NSSelectorFromString(@"_setShutterSound:") };
            for (NSUInteger i = 0; i < sizeof(instSels) / sizeof(instSels[0]); i++) {
                SEL sel = instSels[i];
                if ([device respondsToSelector:sel]) {
                    ((void (*)(id, SEL, BOOL))objc_msgSend)(device, sel, NO);
                    axs_yincamera_log(@"[photo] 已通过实例方法 %@ 关闭快门声", NSStringFromSelector(sel));
                    return;
                }
            }
        }
        axs_yincamera_log(@"[photo] 系统无可用快门静音私有接口（不影响拍照本身）");
    } @catch (NSException *e) {
        axs_yincamera_log(@"[photo] 静音快门设置异常: %@", e.reason);
    }
}

@interface AxsYinCameraRecorder ()
@property (nonatomic, strong) dispatch_queue_t sessionQueue;
@property (nonatomic, strong) AVCaptureSession *session;
@property (nonatomic, strong) AVCaptureDeviceInput *videoInput;
@property (nonatomic, strong) AVCaptureDeviceInput *audioInput;
@property (nonatomic, strong) AVCapturePhotoOutput *photoOutput;
@property (nonatomic, strong) AVCaptureMovieFileOutput *movieOutput;
@property (nonatomic, strong) AVAudioRecorder *audioRecorder;
@property (nonatomic, strong) UIImpactFeedbackGenerator *feedbackGenerator;

@property (atomic, assign, readwrite) BOOL axs_yincamera_isVideoRecording;
@property (atomic, assign, readwrite) BOOL axs_yincamera_isAudioRecording;
@property (nonatomic, assign) BOOL photoTemporary;   // 当前 session 是为单次拍照临时搭建
@property (nonatomic, assign) BOOL tearingDown;      // 正在主动拆除，放行 stopRunning
@property (nonatomic, strong) NSURL *lastPhotoURL;
@property (nonatomic, strong) NSURL *currentVideoURL;
@property (nonatomic, strong) NSMutableArray<NSURL *> *videoSegments; // 录像分段（中断续录用）
@property (nonatomic, strong) AVCaptureSessionPreset forcedPreset; // 降级尝试时临时覆盖画质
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
        // 捕获并记录 AVFoundation 会话运行时错误（startRunning 静默失败时的唯一错误来源）
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(axs_yincamera_sessionRuntimeError:)
                                                     name:AVCaptureSessionRuntimeErrorNotification
                                                   object:nil];
        // v10.1 新增：会话被打断是独立于运行时错误的另一条通道，带打断原因码——
        // startRunning 静默失败但错误通知不发时，打断通知可能给出真正的系统策略原因。
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(axs_yincamera_sessionInterrupted:)
                                                     name:AVCaptureSessionWasInterruptedNotification
                                                   object:nil];
        // v13：打断结束后自动续录（对标 SneakyCam 的中断恢复机制）。
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(axs_yincamera_sessionInterruptionEnded:)
                                                     name:AVCaptureSessionInterruptionEndedNotification
                                                   object:nil];
        // 震动器不在单例创建时构造（安装可能在 SpringBoard 启动早期触发），
        // 改为首次使用时在主线程惰性创建，避免注入阶段触碰 UIKit。
    }
    return self;
}

- (void)axs_yincamera_sessionRuntimeError:(NSNotification *)note {
    AVCaptureSession *session = note.object;
    if (![self axs_yincamera_ownsSession:session]) return;   // 只关心本引擎会话
    NSError *error = note.userInfo[AVCaptureSessionErrorKey];
    if (error) {
        axs_yincamera_log(@"[session] 运行时错误: code=%ld domain=%@ desc=%@ userInfo=%@",
            (long)error.code, error.domain, error.localizedDescription, note.userInfo);
    } else {
        axs_yincamera_log(@"[session] 运行时错误通知（无 NSError）: userInfo=%@", note.userInfo);
    }
}

- (void)axs_yincamera_sessionInterrupted:(NSNotification *)note {
    AVCaptureSession *session = note.object;
    if (![self axs_yincamera_ownsSession:session]) return;
    // 常见 reason：0=无 1=视频不可用 2=音频不可用 3=视频不可恢复中断（被系统策略打断）
    // 4=音频不可恢复中断 5=其他后台应用优先占用。落日志可定位"被谁/为何打断"。
    NSNumber *reason = note.userInfo[AVCaptureSessionInterruptionReasonKey];
    axs_yincamera_log(@"[session] 会话被打断: reason=%@ userInfo=%@", reason, note.userInfo);
    if (self.axs_yincamera_isVideoRecording) {
        axs_yincamera_log(@"[video] 录像中被系统打断——分段已保留，等待中断结束自动续录");
    }
}

// v13：中断结束 → 续录新分段（电影输出已被系统自动收尾，会话若仍 running 直接续）。
- (void)axs_yincamera_sessionInterruptionEnded:(NSNotification *)note {
    AVCaptureSession *session = note.object;
    if (![self axs_yincamera_ownsSession:session]) return;
    axs_yincamera_log(@"[session] 会话中断结束");
    dispatch_async(self.sessionQueue, ^{
        if (!self.axs_yincamera_isVideoRecording || !self.session || !self.movieOutput) return;
        if (self.movieOutput.isRecording) return;   // 已在录制，无需续
        if (!self.session.isRunning) {
            [self.session startRunning];
        }
        if (self.session.isRunning) {
            NSURL *url = [self axs_yincamera_outputURLForType:@"video" ext:@"mov"];
            [self.movieOutput startRecordingToOutputFileURL:url recordingDelegate:self];
            [self.videoSegments addObject:url];
            axs_yincamera_log(@"[video] 中断结束，续录分段 %lu: %@",
                (unsigned long)self.videoSegments.count, url.path);
            [self axs_yincamera_broadcastState];
        } else {
            axs_yincamera_log(@"[video] 中断结束但会话无法重新 running，等待下次触发");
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
    axs_yincamera_log(@"[perm] 相机权限状态=%ld（0未决定 1受限 2拒绝 3已授权）", (long)status);
    if (status == AVAuthorizationStatusAuthorized) return YES;
    if (status == AVAuthorizationStatusDenied || status == AVAuthorizationStatusRestricted) {
        axs_yincamera_log(@"[perm] 相机权限被拒绝/限制，请到 设置→隐私与安全性→相机 检查");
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
        axs_yincamera_log(@"[perm] 相机权限请求 5 秒无响应，仍尝试搭建会话");
    }
    return YES;
}

- (BOOL)axs_yincamera_ensureAudioPermission {
    AVAuthorizationStatus status = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
    axs_yincamera_log(@"[perm] 麦克风权限状态=%ld", (long)status);
    if (status == AVAuthorizationStatusAuthorized) return YES;
    if (status == AVAuthorizationStatusDenied || status == AVAuthorizationStatusRestricted) {
        axs_yincamera_log(@"[perm] 麦克风权限被拒绝/限制，请到 设置→隐私与安全性→麦克风 检查");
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
        axs_yincamera_log(@"[perm] 麦克风权限请求 5 秒无响应，仍尝试激活音频会话");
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
            if (attempt > 1) axs_yincamera_log(@"[%@] 第 %d 次尝试进入 running 成功", tag, attempt);
            return YES;
        }
        axs_yincamera_log(@"[%@] startRunning 第 %d 次未进入 running（错误码见 [session] 行）", tag, attempt);
        [NSThread sleepForTimeInterval:0.5];
    }
    return NO;
}

- (void)axs_yincamera_applyFrameRateToDevice:(AVCaptureDevice *)device {
    NSInteger fps = [self axs_yincamera_cfgInt:@"videoFPS" def:0] == 1 ? 60 : 30;
    CMTime duration = CMTimeMake(1, (int32_t)fps);
    NSError *error = nil;
    if (![device lockForConfiguration:&error]) {
        axs_yincamera_log(@"[fps] lockForConfiguration 失败: %@", error.localizedDescription);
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
        if (error) axs_yincamera_log(@"[torch] 开启失败: %@", error.localizedDescription);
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
        axs_yincamera_log(@"[audio] setCategory 失败: %@", error.localizedDescription);
        return NO;
    }
    [session setActive:YES error:&error];
    if (error) {
        axs_yincamera_log(@"[audio] setActive 失败: %@", error.localizedDescription);
        return NO;
    }
    return YES;
}

- (void)axs_yincamera_deactivateAudioSessionIfIdle {
    if (self.axs_yincamera_isVideoRecording || self.axs_yincamera_isAudioRecording) return;
    [[AVAudioSession sharedInstance] setActive:NO
                                   withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                                         error:nil];
}

// 搭建视频会话。withMovie=YES 时额外加入录像输出（拍照输出始终加入，便于录像中抓拍）。
- (BOOL)axs_yincamera_setupSessionWithMovieOutput:(BOOL)withMovie recordAudio:(BOOL)recordAudio {
    AVCaptureSession *session = [[AVCaptureSession alloc] init];
    session.sessionPreset = [self axs_yincamera_presetFromQuality];

    AVCaptureDevicePosition position = [self axs_yincamera_cfgInt:@"cameraPosition" def:0] == 1
        ? AVCaptureDevicePositionFront : AVCaptureDevicePositionBack;
    BOOL ultraWide = [self axs_yincamera_cfgBool:@"ultraWide" def:NO];
    AVCaptureDevice *videoDevice = [self axs_yincamera_videoDeviceForPosition:position ultraWide:ultraWide];
    if (!videoDevice) {
        axs_yincamera_log(@"[setup] 未找到可用摄像头 position=%ld", (long)position);
        return NO;
    }

    NSError *error = nil;
    AVCaptureDeviceInput *videoInput = [AVCaptureDeviceInput deviceInputWithDevice:videoDevice error:&error];
    if (error || !videoInput) {
        axs_yincamera_log(@"[setup] 视频输入创建失败: %@", error.localizedDescription);
        return NO;
    }
    if (![session canAddInput:videoInput]) {
        axs_yincamera_log(@"[setup] 无法加入视频输入");
        return NO;
    }
    [session addInput:videoInput];
    self.videoInput = videoInput;

    self.audioInput = nil;
    if (recordAudio) {
        AVCaptureDevice *audioDevice = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeAudio];
        AVCaptureDeviceInput *audioInput = [AVCaptureDeviceInput deviceInputWithDevice:audioDevice error:&error];
        if (audioInput && [session canAddInput:audioInput]) {
            [session addInput:audioInput];
            self.audioInput = audioInput;
        } else {
            axs_yincamera_log(@"[setup] 音频输入不可用，降级为无声: %@", error.localizedDescription);
        }
    }

    AVCapturePhotoOutput *photoOutput = [[AVCapturePhotoOutput alloc] init];
    if ([session canAddOutput:photoOutput]) {
        [session addOutput:photoOutput];
        self.photoOutput = photoOutput;
    } else {
        axs_yincamera_log(@"[setup] 无法加入拍照输出");
        return NO;
    }

    self.movieOutput = nil;
    if (withMovie) {
        AVCaptureMovieFileOutput *movieOutput = [[AVCaptureMovieFileOutput alloc] init];
        if ([session canAddOutput:movieOutput]) {
            [session addOutput:movieOutput];
            self.movieOutput = movieOutput;
        } else {
            axs_yincamera_log(@"[setup] 无法加入录像输出");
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
    self.photoOutput = nil;
    self.movieOutput = nil;
    self.photoTemporary = NO;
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

    NSString *tpl = [self axs_yincamera_cfgString:@"filenameTemplate" def:@"YC-{date}-{type}"];
    if (tpl.length == 0) tpl = @"YC-{date}-{type}";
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
    // 隐私相机统一落盘到 /var/mobile/Media/Camera（与参考插件一致，便于 Filza 查看）。
    NSString *folder = [self axs_yincamera_cfgString:@"saveFolder" def:@"Camera"];
    folder = folder.lastPathComponent;  // 只取末级目录，防止路径穿越
    if (folder.length == 0) folder = @"Camera";
    NSString *directory = [@"/var/mobile/Media" stringByAppendingPathComponent:folder];

    NSError *error = nil;
    [[NSFileManager defaultManager] createDirectoryAtPath:directory
                              withIntermediateDirectories:YES attributes:nil error:&error];
    if (error) axs_yincamera_log(@"[path] 创建目录失败 %@: %@", directory, error.localizedDescription);
    axs_yincamera_chownToMobile(directory);  // 目录归属交给 mobile，便于 Filza 直接管理

    NSString *fileName = [NSString stringWithFormat:@"%@.%@", [self axs_yincamera_fileBaseNameForType:type], ext];
    return [NSURL fileURLWithPath:[directory stringByAppendingPathComponent:fileName]];
}

#pragma mark - 相册（best-effort，失败不影响文件落盘）

- (void)axs_yincamera_saveImageToLibrary:(NSURL *)url {
    if (![self axs_yincamera_cfgBool:@"saveToPhotos" def:NO]) return;
    @try {
        PHAuthorizationStatus status = [PHPhotoLibrary authorizationStatus];
        if (status == PHAuthorizationStatusNotDetermined) {
            [PHPhotoLibrary requestAuthorization:^(PHAuthorizationStatus s) {
                if (s == PHAuthorizationStatusAuthorized || s == PHAuthorizationStatusLimited) {
                    [self axs_yincamera_performSaveImage:url];
                } else {
                    axs_yincamera_log(@"[相册] 未授权，照片仅保存到文件");
                }
            }];
        } else if (status == PHAuthorizationStatusAuthorized || status == PHAuthorizationStatusLimited) {
            [self axs_yincamera_performSaveImage:url];
        } else {
            axs_yincamera_log(@"[相册] 状态 %ld，照片仅保存到文件", (long)status);
        }
    } @catch (NSException *e) {
        axs_yincamera_log(@"[相册] 保存照片异常: %@", e.reason);
    }
}

- (void)axs_yincamera_performSaveImage:(NSURL *)url {
    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
        [PHAssetCreationRequest creationRequestForAssetFromImageAtFileURL:url];
    } completionHandler:^(BOOL success, NSError *error) {
        if (success) axs_yincamera_log(@"[相册] 照片已保存: %@", url.lastPathComponent);
        else axs_yincamera_log(@"[相册] 照片保存失败: %@", error.localizedDescription);
    }];
}

- (void)axs_yincamera_saveVideoToLibrary:(NSURL *)url {
    if (![self axs_yincamera_cfgBool:@"saveToPhotos" def:NO]) return;
    @try {
        PHAuthorizationStatus status = [PHPhotoLibrary authorizationStatus];
        if (status == PHAuthorizationStatusNotDetermined) {
            [PHPhotoLibrary requestAuthorization:^(PHAuthorizationStatus s) {
                if (s == PHAuthorizationStatusAuthorized || s == PHAuthorizationStatusLimited) {
                    [self axs_yincamera_performSaveVideo:url];
                } else {
                    axs_yincamera_log(@"[相册] 未授权，视频仅保存到文件");
                }
            }];
        } else if (status == PHAuthorizationStatusAuthorized || status == PHAuthorizationStatusLimited) {
            [self axs_yincamera_performSaveVideo:url];
        } else {
            axs_yincamera_log(@"[相册] 状态 %ld，视频仅保存到文件", (long)status);
        }
    } @catch (NSException *e) {
        axs_yincamera_log(@"[相册] 保存视频异常: %@", e.reason);
    }
}

- (void)axs_yincamera_performSaveVideo:(NSURL *)url {
    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
        [PHAssetCreationRequest creationRequestForAssetFromVideoAtFileURL:url];
    } completionHandler:^(BOOL success, NSError *error) {
        if (success) axs_yincamera_log(@"[相册] 视频已保存: %@", url.lastPathComponent);
        else axs_yincamera_log(@"[相册] 视频保存失败: %@", error.localizedDescription);
    }];
}

#pragma mark - 反馈 / 状态广播

- (void)axs_yincamera_fireHaptic {
    if (![self axs_yincamera_cfgBool:@"hapticFeedback" def:YES]) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.feedbackGenerator) {
            self.feedbackGenerator = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleHeavy];
        }
        [self.feedbackGenerator prepare];
        [self.feedbackGenerator impactOccurred];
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
    state[AxsYinCameraStateAudio] = @(self.axs_yincamera_isAudioRecording);
    [state writeToFile:AxsYinCameraStatePath atomically:YES];
    // Darwin 通知不携带 userInfo，CC 模块收到后读取状态文件。
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)AxsYinCameraNotifyState, NULL, NULL, YES);
}

#pragma mark - 录像

- (void)axs_yincamera_startVideo {
    dispatch_async(self.sessionQueue, ^{
        [self axs_yincamera_innerStartVideo];
    });
}

- (void)axs_yincamera_stopVideo {
    dispatch_async(self.sessionQueue, ^{
        [self axs_yincamera_innerStopVideo];
    });
}

- (void)axs_yincamera_toggleVideo {
    if (self.axs_yincamera_isVideoRecording) [self axs_yincamera_stopVideo];
    else [self axs_yincamera_startVideo];
}

- (void)axs_yincamera_innerStartVideo {
    if (self.axs_yincamera_isVideoRecording) {
        axs_yincamera_log(@"[video] 已在录制，忽略重复启动");
        return;
    }
    // 双进程竞争让路：对端（mediaserverd 或 SpringBoard）已在录像时本进程不重复录。
    NSDictionary *existingState = [NSDictionary dictionaryWithContentsOfFile:AxsYinCameraStatePath];
    if ([existingState[AxsYinCameraStateVideo] boolValue] &&
        [existingState[AxsYinCameraStateVideoOwner] intValue] != (int)getpid()) {
        axs_yincamera_log(@"[video] 对端进程(pid=%d)正在录像，本进程让路",
            [existingState[AxsYinCameraStateVideoOwner] intValue]);
        return;
    }
    if (![self axs_yincamera_cfgBool:@"recordVideo" def:YES]) {
        axs_yincamera_log(@"[video] 录像功能已在设置中关闭");
        [self axs_yincamera_broadcastState];
        return;
    }
    if (![self axs_yincamera_ensureVideoPermission]) {
        [self axs_yincamera_broadcastState];
        return;
    }

    // 配置回显：确认面板改动确实生效（排查"设置没效果"）。
    axs_yincamera_log(@"[video] 配置: pos=%ld quality=%ld fps=%ld recordAudio=%d ultraWide=%d torch=%d",
        (long)[self axs_yincamera_cfgInt:@"cameraPosition" def:0],
        (long)[self axs_yincamera_cfgInt:@"videoQuality" def:0],
        (long)[self axs_yincamera_cfgInt:@"videoFPS" def:0],
        (int)[self axs_yincamera_cfgBool:@"recordAudio" def:YES],
        (int)[self axs_yincamera_cfgBool:@"ultraWide" def:NO],
        (int)[self axs_yincamera_cfgBool:@"torchEnabled" def:NO]);

    BOOL recordAudio = [self axs_yincamera_cfgBool:@"recordAudio" def:YES];
    if (recordAudio && ![self axs_yincamera_ensureAudioPermission]) recordAudio = NO;

    if (![self axs_yincamera_setupSessionWithMovieOutput:YES recordAudio:recordAudio]) {
        [self axs_yincamera_broadcastState];
        return;
    }

    // 启动降级矩阵：常规 → 去麦克风 → 中画质，逐级排查系统拒绝原因。
    BOOL started = [self axs_yincamera_tryStartRunning:@"video"];
    if (!started) {
        axs_yincamera_log(@"[video] 常规启动失败，降级尝试 1：去掉音频输入");
        [self axs_yincamera_teardownSession];
        if ([self axs_yincamera_setupSessionWithMovieOutput:YES recordAudio:NO]) {
            started = [self axs_yincamera_tryStartRunning:@"video-无音频"];
        }
    }
    if (!started) {
        axs_yincamera_log(@"[video] 降级尝试 2：中画质 + 无音频");
        [self axs_yincamera_teardownSession];
        self.forcedPreset = AVCaptureSessionPresetMedium;
        if ([self axs_yincamera_setupSessionWithMovieOutput:YES recordAudio:NO]) {
            started = [self axs_yincamera_tryStartRunning:@"video-中画质"];
        }
        self.forcedPreset = nil;
    }
    if (!started) {
        axs_yincamera_log(@"[video] 所有启动方式均被拒绝，会话无法运行（见上方 [session] 运行时错误码）");
        [self axs_yincamera_teardownSession];
        [self axs_yincamera_broadcastState];
        return;
    }

    NSURL *url = [self axs_yincamera_outputURLForType:@"video" ext:@"mov"];
    self.currentVideoURL = url;
    self.videoSegments = [NSMutableArray arrayWithObject:url];
    [self.movieOutput startRecordingToOutputFileURL:url recordingDelegate:self];
    self.axs_yincamera_isVideoRecording = YES;
    axs_yincamera_log(@"[video] 开始录制: %@", url.path);
    [self axs_yincamera_fireHaptic];
    [self axs_yincamera_broadcastState];
}

- (void)axs_yincamera_innerStopVideo {
    if (!self.axs_yincamera_isVideoRecording) {
        axs_yincamera_log(@"[video] 当前未在录制，忽略停止");
        return;
    }
    self.axs_yincamera_isVideoRecording = NO;
    [self axs_yincamera_disableTorchForDevice:self.videoInput.device];
    if (self.movieOutput.isRecording) {
        [self.movieOutput stopRecording];
    } else if (self.videoSegments.count > 0) {
        // 录像曾被系统打断、输出已自动收尾（不会再有 delegate 回调）：直接分段收尾。
        axs_yincamera_log(@"[video] 停止请求到达时无活动录制，直接收尾 %lu 个分段",
            (unsigned long)self.videoSegments.count);
        dispatch_async(self.sessionQueue, ^{
            [self axs_yincamera_finalizeVideoSegments];
        });
        [self axs_yincamera_fireHaptic];
        [self axs_yincamera_broadcastState];
        return;
    }
    axs_yincamera_log(@"[video] 停止录制，等待文件收尾");
    [self axs_yincamera_fireHaptic];
    [self axs_yincamera_broadcastState];
    // 兜底：若 delegate 因异常未回调，5 秒后强制拆除会话。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), self.sessionQueue, ^{
        if (self.session) [self axs_yincamera_teardownSession];
    });
}

#pragma mark - 拍照

- (void)axs_yincamera_capturePhoto {
    dispatch_async(self.sessionQueue, ^{
        [self axs_yincamera_innerCapturePhoto];
    });
}

- (void)axs_yincamera_innerCapturePhoto {
    if (![self axs_yincamera_cfgBool:@"recordPhoto" def:YES]) {
        axs_yincamera_log(@"[photo] 拍照功能已在设置中关闭");
        return;
    }
    if (![self axs_yincamera_ensureVideoPermission]) return;

    axs_yincamera_log(@"[photo] 配置: pos=%ld ultraWide=%d",
        (long)[self axs_yincamera_cfgInt:@"cameraPosition" def:0],
        (int)[self axs_yincamera_cfgBool:@"ultraWide" def:NO]);

    if (self.axs_yincamera_isVideoRecording && self.photoOutput) {
        // 录像中复用当前 session 的拍照输出。
        [self axs_yincamera_capturePhotoNow];
        return;
    }

    // 非录像状态：临时搭建一个仅拍照的 session。
    if (self.session) [self axs_yincamera_teardownSession];
    if (![self axs_yincamera_setupSessionWithMovieOutput:NO recordAudio:NO]) return;
    BOOL started = [self axs_yincamera_tryStartRunning:@"photo"];
    if (!started) {
        axs_yincamera_log(@"[photo] 降级尝试：中画质重建会话");
        [self axs_yincamera_teardownSession];
        self.forcedPreset = AVCaptureSessionPresetMedium;
        if ([self axs_yincamera_setupSessionWithMovieOutput:NO recordAudio:NO]) {
            started = [self axs_yincamera_tryStartRunning:@"photo-中画质"];
        }
        self.forcedPreset = nil;
    }
    if (!started) {
        axs_yincamera_log(@"[photo] 所有启动方式均被拒绝（见上方 [session] 运行时错误码）");
        [self axs_yincamera_teardownSession];
        return;
    }
    self.photoTemporary = YES;
    [self axs_yincamera_capturePhotoNow];
}

- (void)axs_yincamera_capturePhotoNow {
    if (!self.photoOutput) {
        axs_yincamera_log(@"[photo] photoOutput 不存在");
        return;
    }
    self.lastPhotoURL = [self axs_yincamera_outputURLForType:@"photo" ext:@"jpg"];
    AVCapturePhotoSettings *settings = [AVCapturePhotoSettings photoSettings];
    settings.flashMode = AVCaptureFlashModeOff;
    // 质量优先级是单次拍照设置 AVCapturePhotoSettings 的属性；
    // AVCapturePhotoOutput 上对应的是 maxPhotoQualityPrioritization（能力上限），勿混淆。
    if ([settings respondsToSelector:@selector(setPhotoQualityPrioritization:)]) {
        settings.photoQualityPrioritization = AVCapturePhotoQualityPrioritizationBalanced;
    }
    // 拍照前应用静音快门（photoSilent 默认开启）。
    axs_yincamera_applySilentShutter(self.videoInput.device,
                                     [self axs_yincamera_cfgBool:@"photoSilent" def:YES]);
    [self.photoOutput capturePhotoWithSettings:settings delegate:self];
    axs_yincamera_log(@"[photo] 触发拍照: %@", self.lastPhotoURL.path);
    // 兜底：若 delegate 因异常始终不回调，10 秒后强制拆除临时会话，避免相机被长期占用。
    if (self.photoTemporary) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), self.sessionQueue, ^{
            if (self.photoTemporary && self.session) {
                axs_yincamera_log(@"[photo] 拍照回调超时，强制拆除临时会话");
                [self axs_yincamera_teardownSession];
            }
        });
    }
}

#pragma mark - 纯录音

- (void)axs_yincamera_startAudio {
    dispatch_async(self.sessionQueue, ^{
        [self axs_yincamera_innerStartAudio];
    });
}

- (void)axs_yincamera_stopAudio {
    dispatch_async(self.sessionQueue, ^{
        [self axs_yincamera_innerStopAudio];
    });
}

- (void)axs_yincamera_toggleAudio {
    if (self.axs_yincamera_isAudioRecording) [self axs_yincamera_stopAudio];
    else [self axs_yincamera_startAudio];
}

- (void)axs_yincamera_innerStartAudio {
    if (self.axs_yincamera_isAudioRecording) {
        axs_yincamera_log(@"[audio] 已在录音，忽略重复启动");
        return;
    }
    if (![self axs_yincamera_ensureAudioPermission]) {
        [self axs_yincamera_broadcastState];
        return;
    }
    if (![self axs_yincamera_activateAudioSessionForRecording:YES]) {
        [self axs_yincamera_broadcastState];
        return;
    }

    NSURL *url = [self axs_yincamera_outputURLForType:@"audio" ext:@"m4a"];
    NSError *error = nil;
    NSDictionary *settings = @{
        AVFormatIDKey: @(kAudioFormatMPEG4AAC),
        AVSampleRateKey: @44100.0,
        AVNumberOfChannelsKey: @2,
        AVEncoderAudioQualityKey: @(AVAudioQualityHigh),
        AVEncoderBitRateKey: @128000,
    };
    AVAudioRecorder *recorder = [[AVAudioRecorder alloc] initWithURL:url settings:settings error:&error];
    if (error || !recorder) {
        axs_yincamera_log(@"[audio] 创建录音器失败: %@", error.localizedDescription);
        [self axs_yincamera_broadcastState];
        return;
    }
    recorder.delegate = self;
    [recorder prepareToRecord];
    if (![recorder record]) {
        axs_yincamera_log(@"[audio] record 启动失败");
        [self axs_yincamera_broadcastState];
        return;
    }
    self.audioRecorder = recorder;
    self.axs_yincamera_isAudioRecording = YES;
    axs_yincamera_log(@"[audio] 开始录音: %@", url.path);
    [self axs_yincamera_fireHaptic];
    [self axs_yincamera_broadcastState];
}

- (void)axs_yincamera_innerStopAudio {
    if (!self.axs_yincamera_isAudioRecording) {
        axs_yincamera_log(@"[audio] 当前未在录音，忽略停止");
        return;
    }
    self.axs_yincamera_isAudioRecording = NO;
    [self.audioRecorder stop];
    axs_yincamera_log(@"[audio] 停止录音");
    [self axs_yincamera_fireHaptic];
    [self axs_yincamera_broadcastState];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC), self.sessionQueue, ^{
        self.audioRecorder = nil;
        [self axs_yincamera_deactivateAudioSessionIfIdle];
    });
}

#pragma mark - stopRunning 拦截判断

- (BOOL)axs_yincamera_ownsSession:(AVCaptureSession *)session {
    return session != nil && session == self.session;
}

- (BOOL)axs_yincamera_shouldBlockStopRunningForSession:(AVCaptureSession *)session {
    if (session != self.session) return NO;          // 非本引擎会话，放行（不影响系统相机等）
    if (self.tearingDown) return NO;                  // 本引擎主动拆除，放行
    if (![self axs_yincamera_cfgBool:@"lockScreenRecord" def:YES]) return NO;
    return self.axs_yincamera_isVideoRecording || self.photoTemporary;
}

#pragma mark - AVCapturePhotoCaptureDelegate

- (void)captureOutput:(AVCapturePhotoOutput *)output
didFinishProcessingPhoto:(AVCapturePhoto *)photo
                error:(NSError *)error {
    if (error) {
        axs_yincamera_log(@"[photo] 拍照失败: %@", error.localizedDescription);
        // 临时拍照会话失败时也要拆除，否则相机持续占用、指示灯常亮。
        if (self.photoTemporary) {
            dispatch_async(self.sessionQueue, ^{
                [self axs_yincamera_teardownSession];
            });
        }
        return;
    }
    NSData *data = [photo fileDataRepresentation];
    NSURL *url = self.lastPhotoURL;
    if (!url) url = [self axs_yincamera_outputURLForType:@"photo" ext:@"jpg"];
    if (data) {
        [data writeToURL:url atomically:YES];
        // 采集在 SpringBoard(mobile) 内执行，通常本就是 mobile 属主；
        // 仍统一归还 501:501，兼容个别以 root 上下文运行的注入场景。
        axs_yincamera_chownToMobile(url.path);
        axs_yincamera_log(@"[photo] 已保存: %@ (%lu bytes)", url.path, (unsigned long)data.length);
        [self axs_yincamera_saveImageToLibrary:url];
    } else {
        axs_yincamera_log(@"[photo] 照片数据为空");
    }
    [self axs_yincamera_fireHaptic];
    if (self.photoTemporary) {
        dispatch_async(self.sessionQueue, ^{
            [self axs_yincamera_teardownSession];
        });
    }
}

#pragma mark - AVCaptureFileOutputRecordingDelegate

- (void)captureOutput:(AVCaptureFileOutput *)output
didFinishRecordingToOutputFileAtURL:(NSURL *)outputFileURL
      fromConnections:(NSArray<AVCaptureConnection *> *)connections
                error:(NSError *)error {
    if (error) {
        axs_yincamera_log(@"[video] 录制结束带错误: %@", error.localizedDescription);
    }
    axs_yincamera_chownToMobile(outputFileURL.path);
    axs_yincamera_log(@"[video] 文件已完成: %@", outputFileURL.path);

    if (self.axs_yincamera_isVideoRecording) {
        // 录像期望仍在 → 这是系统打断导致的自动收尾：保留分段，等中断结束续录。
        if (!self.videoSegments) self.videoSegments = [NSMutableArray array];
        [self.videoSegments addObject:outputFileURL];
        axs_yincamera_log(@"[video] 分段已保留（共 %lu 段），等待中断结束后续录",
            (unsigned long)self.videoSegments.count);
        return;  // 不拆会话：续录还要用
    }
    [self.videoSegments addObject:outputFileURL];
    dispatch_async(self.sessionQueue, ^{
        [self axs_yincamera_finalizeVideoSegments];
    });
}

// v13：收尾——单段直接入库；多段用 AVMutableComposition 直通合并后再入库
// （对标 SneakyCam 的 mergeVideoSegments：Passthrough 不重编码、无损拼接）。
- (void)axs_yincamera_finalizeVideoSegments {
    NSArray<NSURL *> *segments = self.videoSegments ?: @[];
    self.videoSegments = nil;
    NSURL *first = segments.firstObject;

    if (segments.count <= 1) {
        if (first) {
            axs_yincamera_log(@"[video] 单段收尾: %@", first.path);
            [self axs_yincamera_saveVideoToLibrary:first];
        }
        [self axs_yincamera_teardownSession];
        return;
    }

    axs_yincamera_log(@"[video] 开始合并 %lu 个分段（直通、不重编码）",
        (unsigned long)segments.count);
    AVMutableComposition *composition = [AVMutableComposition composition];
    for (NSString *mediaType in @[AVMediaTypeVideo, AVMediaTypeAudio]) {
        AVMutableCompositionTrack *track =
            [composition addMutableTrackWithMediaType:mediaType
                                     preferredTrackID:kCMPersistentTrackID_Invalid];
        if (!track) continue;
        CMTime cursor = kCMTimeZero;
        for (NSURL *seg in segments) {
            AVURLAsset *asset = [AVURLAsset URLAssetWithURL:seg options:nil];
            NSArray<AVAssetTrack *> *assetTracks = [asset tracksWithMediaType:mediaType];
            if (assetTracks.count == 0) continue;
            NSError *insertError = nil;
            BOOL ok = [track insertTimeRange:CMTimeRangeMake(kCMTimeZero, asset.duration)
                                     ofTrack:assetTracks.firstObject
                                      atTime:cursor
                                       error:&insertError];
            if (!ok) {
                axs_yincamera_log(@"[video] 分段 %@ 的%@轨插入失败: %@",
                    seg.lastPathComponent, mediaType, insertError.localizedDescription);
            }
            cursor = CMTimeAdd(cursor, asset.duration);
        }
    }

    NSURL *mergedURL = [self axs_yincamera_outputURLForType:@"video" ext:@"mov"];
    AVAssetExportSession *exporter =
        [AVAssetExportSession exportSessionWithAsset:composition
                                          presetName:AVAssetExportPresetPassthrough];
    if (!exporter) {
        axs_yincamera_log(@"[video] ✘ 创建导出会话失败，降级保存首段");
        [self axs_yincamera_saveVideoToLibrary:first];
        [self axs_yincamera_teardownSession];
        return;
    }
    exporter.outputURL = mergedURL;
    exporter.outputFileType = AVFileTypeQuickTimeMovie;
    __weak typeof(self) weakSelf = self;
    [exporter exportAsynchronouslyWithCompletionHandler:^{
        __strong typeof(weakSelf) self = weakSelf;
        dispatch_async(self.sessionQueue, ^{
            if (exporter.status == AVAssetExportSessionStatusCompleted) {
                axs_yincamera_chownToMobile(mergedURL.path);
                axs_yincamera_log(@"[video] ✔ 分段合并完成: %@ (%lu bytes)",
                    mergedURL.path, (unsigned long)[[NSFileManager defaultManager]
                        attributesOfItemAtPath:mergedURL.path error:nil].fileSize);
                [self axs_yincamera_saveVideoToLibrary:mergedURL];
            } else {
                axs_yincamera_log(@"[video] ✘ 分段合并失败 status=%ld error=%@，降级保存首段",
                    (long)exporter.status, exporter.error.localizedDescription);
                [self axs_yincamera_saveVideoToLibrary:first];
            }
            NSFileManager *fm = [NSFileManager defaultManager];
            for (NSURL *seg in segments) {
                [fm removeItemAtURL:seg error:nil];
            }
            [self axs_yincamera_teardownSession];
        });
    }];
}

#pragma mark - AVAudioRecorderDelegate

- (void)audioRecorderDidFinishRecording:(AVAudioRecorder *)recorder successfully:(BOOL)flag {
    axs_yincamera_log(@"[audio] 录音完成 success=%d", flag);
}

#pragma mark - 诊断（结果全部写入 /var/mobile/Library/YinCamera.log）

- (void)axs_yincamera_runDiagnostics {
    dispatch_async(self.sessionQueue, ^{
        [self axs_yincamera_innerRunDiagnostics];
    });
}

- (void)axs_yincamera_innerRunDiagnostics {
    axs_yincamera_log(@"========== 诊断开始 ==========");
    axs_yincamera_log(@"[diag] enabled=%d", (int)[self axs_yincamera_cfgBool:@"enabled" def:NO]);
    axs_yincamera_log(@"[diag] cameraPosition=%ld ultraWide=%d videoQuality=%ld videoFPS=%ld",
        (long)[self axs_yincamera_cfgInt:@"cameraPosition" def:0],
        (int)[self axs_yincamera_cfgBool:@"ultraWide" def:NO],
        (long)[self axs_yincamera_cfgInt:@"videoQuality" def:0],
        (long)[self axs_yincamera_cfgInt:@"videoFPS" def:0]);
    axs_yincamera_log(@"[diag] recordVideo=%d recordPhoto=%d recordAudio=%d audioOnly=%d lockScreenRecord=%d saveToPhotos=%d",
        (int)[self axs_yincamera_cfgBool:@"recordVideo" def:YES],
        (int)[self axs_yincamera_cfgBool:@"recordPhoto" def:YES],
        (int)[self axs_yincamera_cfgBool:@"recordAudio" def:YES],
        (int)[self axs_yincamera_cfgBool:@"audioOnly" def:NO],
        (int)[self axs_yincamera_cfgBool:@"lockScreenRecord" def:YES],
        (int)[self axs_yincamera_cfgBool:@"saveToPhotos" def:NO]);
    axs_yincamera_log(@"[diag] 当前状态: isVideoRecording=%d isAudioRecording=%d session=%@",
        (int)self.axs_yincamera_isVideoRecording,
        (int)self.axs_yincamera_isAudioRecording,
        self.session ? @"存在" : @"无");

    axs_yincamera_log(@"[diag] 相机权限状态=%ld（0未决定 1受限 2拒绝 3已授权）",
        (long)[AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo]);
    axs_yincamera_log(@"[diag] 麦克风权限状态=%ld",
        (long)[AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio]);

    AVCaptureDevice *back = [self axs_yincamera_videoDeviceForPosition:AVCaptureDevicePositionBack ultraWide:NO];
    AVCaptureDevice *front = [self axs_yincamera_videoDeviceForPosition:AVCaptureDevicePositionFront ultraWide:NO];
    AVCaptureDevice *mic = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeAudio];
    axs_yincamera_log(@"[diag] 设备发现: 后置=%@ 前置=%@ 麦克风=%@",
        back.uniqueID ?: @"无", front.uniqueID ?: @"无", mic.uniqueID ?: @"无");

    // 录像形态会话搭建 + 启动测试（完整走一遍视频链路，含降级矩阵，输出逐项结果）。
    if ([self axs_yincamera_setupSessionWithMovieOutput:YES recordAudio:YES]) {
        BOOL running = [self axs_yincamera_tryStartRunning:@"diag"];
        axs_yincamera_log(@"[diag] startRunning 结果 isRunning=%d", (int)running);
        if (running) {
            axs_yincamera_log(@"[diag] ✔ 相机会话可正常启动 → 录像/拍照链路本身可用");
        } else {
            axs_yincamera_log(@"[diag] ✘ 会话无法进入 running（相机策略/权限/占用问题，错误码见上方 [session] 行）");
        }
        self.tearingDown = YES;
        [self.session stopRunning];
        self.session = nil;
        self.videoInput = nil;
        self.audioInput = nil;
        self.photoOutput = nil;
        self.movieOutput = nil;
        self.tearingDown = NO;
        [self axs_yincamera_deactivateAudioSessionIfIdle];
    } else {
        axs_yincamera_log(@"[diag] ✘ 会话搭建失败（见上方 [setup] 行的具体原因）");
    }
    axs_yincamera_log(@"========== 诊断结束（请把本文件完整发给开发者）==========");
}

@end
