#import "AxsYinCameraRecorder.h"
#import "AxsYinCameraConfig.h"
#import "AxsYinCameraPreferences.h"
#import "AxsYinCameraAudioHook.h"
#import "AxsYinCameraTrace.h"
#import "AxsYinCameraCommon.h"
#import <UIKit/UIKit.h>
#import <Photos/Photos.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreHaptics/CoreHaptics.h>
#import <unistd.h>
#import <errno.h>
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

// =============================================================================
//  隐私相机静音（v5.5 重写，多层覆盖 iOS17 真机）
//
//  旧版只在拍照前“主动调用” +[AVCaptureDevice setShutterSound:]，但 iOS17 上
//  该类方法在 SpringBoard 进程可能不存在/不生效（日志“系统无可用快门静音私有接口”）。
//  新版改为“全局 hook + 主动调用 + 声音播放拦截”三层，任一命中即可静音：
//    层1：hook AVCaptureDevice 的 +setShutterSound: / +_setShutterSound:（类方法）
//         以及实例方法，强制参数为 NO（系统任何时候想打开快门声都被改写）。
//    层2：hook AVCapturePhotoOutput 上含 shutter/sound 的私有方法（iOS 版本差异）。
//    层3：hook 快门声音播放类（CAMShutterSound / 名字含 ShutterSound 的类）的播放方法，
//         直接吞掉播放调用。
//  所有 hook 纯 runtime method_setImplementation，不链接 CydiaSubstrate。
//  全部 @try 保护，失败只写日志，绝不影响拍照。
// =============================================================================

// 已替换 IMP 的原实现表（key=类名|selector|i/c），供 bridge 转发。
static NSMutableDictionary<NSString *, NSValue *> *axs_yincamera_shutterOrigMap(void) {
    static NSMutableDictionary *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ map = [NSMutableDictionary dictionary]; });
    return map;
}

static IMP axs_yincamera_shutterLookupOrig(id self, SEL _cmd) {
    BOOL isClass = class_isMetaClass(object_getClass(self));
    Class cls = isClass ? (Class)self : object_getClass(self);
    NSString *selName = NSStringFromSelector(_cmd);
    @synchronized (axs_yincamera_shutterOrigMap()) {
        while (cls) {
            NSString *key = [NSString stringWithFormat:@"%@|%@|%c",
                             NSStringFromClass(cls), selName, isClass ? 'c' : 'i'];
            NSValue *v = axs_yincamera_shutterOrigMap()[key];
            if (v) return (IMP)v.pointerValue;
            cls = class_getSuperclass(cls);
        }
    }
    return NULL;
}

// 层1 bridge：setShutterSound: / _setShutterSound: —— 强制 NO。
static void axs_yincamera_setShutterSoundBridge(id self, SEL _cmd, BOOL enabled) {
    // 无论系统传 YES/NO，都强制 NO（仅在总开关 + photoSilent 开启时）。
    BOOL silent = YES;
    @try {
        NSDictionary *p = axs_yincamera_readPreferences();
        silent = [p[@"enabled"] boolValue] && [p[@"photoSilent"] boolValue];
    } @catch (__unused NSException *e) {}
    IMP orig = axs_yincamera_shutterLookupOrig(self, _cmd);
    if (orig) {
        ((void (*)(id, SEL, BOOL))orig)(self, _cmd, silent ? NO : enabled);
    }
}

// 层3 bridge：快门声音播放方法 —— 直接吞掉（不调原 IMP）。
// 统一三参签名以兼容带参/无参播放方法；多余参数由调用方寄存器传入，本函数不读取。
static void axs_yincamera_swallowSoundBridge(id self, SEL _cmd, id arg) {
    (void)self; (void)_cmd; (void)arg;
    // 不调用原实现，快门声不播放。
}

// 在指定类上 hook 一个方法（实例/类），返回是否成功。
static BOOL axs_yincamera_hookShutterMethod(Class cls, SEL sel, BOOL isClass, IMP bridge) {
    if (!cls || !sel) return NO;
    Method m = isClass ? class_getClassMethod(cls, sel) : class_getInstanceMethod(cls, sel);
    if (!m) return NO;
    NSString *key = [NSString stringWithFormat:@"%@|%@|%c",
                     NSStringFromClass(cls), NSStringFromSelector(sel), isClass ? 'c' : 'i'];
    if (axs_yincamera_shutterOrigMap()[key]) return YES;
    IMP orig = method_getImplementation(m);
    axs_yincamera_shutterOrigMap()[key] = [NSValue valueWithPointer:orig];
    method_setImplementation(m, bridge);
    axs_yincamera_log(@"[photo] 静音 hook 已挂接 %@ %@ %@",
                      isClass ? @"+" : @"-", NSStringFromClass(cls), NSStringFromSelector(sel));
    return YES;
}

// 全局安装一次快门静音 hook（SpringBoard 启动后调用，幂等）。
static BOOL axs_yincamera_shutterHookInstalled = NO;
static void axs_yincamera_installShutterHooks(void) {
    if (axs_yincamera_shutterHookInstalled) return;
    axs_yincamera_shutterHookInstalled = YES;
    @try {
        // 层1：AVCaptureDevice 的快门开关（类方法 + 实例方法，含下划线私有变体）。
        Class avDevice = [AVCaptureDevice class];
        NSArray<NSString *> *shutterSels = @[@"setShutterSound:", @"_setShutterSound:"];
        for (NSString *selName in shutterSels) {
            SEL sel = NSSelectorFromString(selName);
            axs_yincamera_hookShutterMethod(avDevice, sel, YES,
                                            (IMP)axs_yincamera_setShutterSoundBridge);
            axs_yincamera_hookShutterMethod(avDevice, sel, NO,
                                            (IMP)axs_yincamera_setShutterSoundBridge);
        }

        // 层2：AVCapturePhotoOutput 上所有名字含 shutter/sound 的方法（iOS 版本差异）。
        Class photoOut = [AVCapturePhotoOutput class];
        unsigned int mcount = 0;
        Method *methods = class_copyMethodList(photoOut, &mcount);
        for (unsigned int i = 0; i < mcount; i++) {
            SEL sel = method_getName(methods[i]);
            NSString *n = NSStringFromSelector(sel).lowercaseString;
            if ([n containsString:@"shutter"] || [n containsString:@"shutterSound"]) {
                axs_yincamera_hookShutterMethod(photoOut, sel, NO,
                                                 (IMP)axs_yincamera_swallowSoundBridge);
            }
        }
        free(methods);

        // 层3：遍历已注册类，找快门声音播放类（CAMShutterSound 等），hook 其播放方法。
        unsigned int ccount = 0;
        Class *classes = objc_copyClassList(&ccount);
        NSUInteger soundHooked = 0;
        NSMutableArray<NSString *> *soundClasses = [NSMutableArray array];
        for (unsigned int i = 0; i < ccount; i++) {
            Class cls = classes[i];
            const char *cname = class_getName(cls);
            if (!cname) continue;
            NSString *cn = [NSString stringWithUTF8String:cname];
            NSString *low = cn.lowercaseString;
            BOOL isShutterSoundClass =
                ([low containsString:@"shuttersound"] ||
                 [low containsString:@"camerashutter"] ||
                 [low containsString:@"shutteraudio"] ||
                 [low containsString:@"camerasound"]);
            if (!isShutterSoundClass) continue;
            [soundClasses addObject:cn];
            unsigned int ic = 0;
            Method *ims = class_copyMethodList(cls, &ic);
            for (unsigned int j = 0; j < ic; j++) {
                SEL sel = method_getName(ims[j]);
                NSString *sn = NSStringFromSelector(sel).lowercaseString;
                // 只 hook 播放/触发类方法，避免误伤初始化。
                if ([sn containsString:@"play"] || [sn containsString:@"sound"] ||
                    [sn containsString:@"shutter"] || [sn containsString:@"playsound"]) {
                    if (axs_yincamera_hookShutterMethod(cls, sel, NO,
                                                        (IMP)axs_yincamera_swallowSoundBridge)) {
                        soundHooked++;
                    }
                }
            }
            free(ims);
        }
        free(classes);

        // 探测日志：列出 AVCaptureDevice 上所有 shutter/sound 方法，便于真机日志定位 iOS17 入口。
        NSMutableArray<NSString *> *devMethods = [NSMutableArray array];
        unsigned int dc = 0;
        Method *dms = class_copyMethodList(avDevice, &dc);
        for (unsigned int i = 0; i < dc; i++) {
            SEL sel = method_getName(dms[i]);
            NSString *n = NSStringFromSelector(sel).lowercaseString;
            if ([n containsString:@"shutter"] || [n containsString:@"sound"]) {
                [devMethods addObject:[NSString stringWithFormat:@"-%@", NSStringFromSelector(sel)]];
            }
        }
        free(dms);
        unsigned int dcc = 0;
        Method *dcms = class_copyMethodList(object_getClass(avDevice), &dcc);
        for (unsigned int i = 0; i < dcc; i++) {
            SEL sel = method_getName(dcms[i]);
            NSString *n = NSStringFromSelector(sel).lowercaseString;
            if ([n containsString:@"shutter"] || [n containsString:@"sound"]) {
                [devMethods addObject:[NSString stringWithFormat:@"+%@", NSStringFromSelector(sel)]];
            }
        }
        free(dcms);
        axs_yincamera_log(@"[photo] AVCaptureDevice 快门/声音方法: %@",
                          devMethods.count ? [devMethods componentsJoinedByString:@", "] : @"（无）");
        axs_yincamera_log(@"[photo] 快门声音类: %@（声音播放类挂接 %lu 个方法）",
                          soundClasses.count ? [soundClasses componentsJoinedByString:@", "] : @"（无）",
                          (unsigned long)soundHooked);
        axs_yincamera_log(@"[photo] 快门静音 hook 安装完成");
    } @catch (NSException *e) {
        axs_yincamera_log(@"[photo] 安装快门静音 hook 异常: %@", e.reason);
    }
}

// 拍照前主动调用一次（多层兜底）：
//  1) 打开 AudioServices 底层拦截开关（DYLD_INTERPOSE，最关键，覆盖 iOS17 无 OC 开关的情况）；
//  2) 确保 OC hook 已装；
//  3) 对 AVCaptureDevice / AVCapturePhotoOutput 及运行时所有响应 setShutterSound: 的类主动置 NO。
static void axs_yincamera_applySilentShutter(AVCaptureDevice *device, BOOL enabled) {
    // 无论 enabled 与否，都先同步底层拦截开关（enabled 来自 photoSilent 偏好）。
    axs_yincamera_audioHookSetSilentEnabled(enabled);
    if (!enabled) return;
    // 先确保全局 OC hook 已装（覆盖系统后续任何设置）。
    axs_yincamera_installShutterHooks();
    @try {
        NSArray<NSString *> *classSels = @[@"setShutterSound:", @"_setShutterSound:"];
        NSMutableArray<NSString *> *hit = [NSMutableArray array];

        // 3.1 已知类：AVCaptureDevice（类+实例）、AVCapturePhotoOutput（实例）。
        NSArray<Class> *knownClasses = @[[AVCaptureDevice class], [AVCapturePhotoOutput class]];
        for (Class cls in knownClasses) {
            for (NSString *selName in classSels) {
                SEL sel = NSSelectorFromString(selName);
                if ([cls respondsToSelector:sel]) {
                    ((void (*)(id, SEL, BOOL))objc_msgSend)(cls, sel, NO);
                    [hit addObject:[NSString stringWithFormat:@"+[%@ %@]", NSStringFromClass(cls), selName]];
                }
                if ([cls isSubclassOfClass:[AVCaptureDevice class]] && device &&
                    [device respondsToSelector:sel]) {
                    ((void (*)(id, SEL, BOOL))objc_msgSend)(device, sel, NO);
                    [hit addObject:[NSString stringWithFormat:@"-[%@ %@]", NSStringFromClass(cls), selName]];
                }
            }
        }

        // 3.2 运行时全量扫描：找出所有响应 setShutterSound: / _setShutterSound: 的类，
        //     对类方法和实例方法分别尝试置 NO（iOS 版本差异下的兜底）。
        unsigned int ccount = 0;
        Class *classes = objc_copyClassList(&ccount);
        NSUInteger scanned = 0;
        for (unsigned int i = 0; i < ccount; i++) {
            Class cls = classes[i];
            const char *cn = class_getName(cls);
            if (!cn) continue;
            NSString *cname = [NSString stringWithUTF8String:cn];
            // 只看相机/AVFoundation/Celestial 相关类，避免遍历全部系统类造成卡顿。
            if (!([cname containsString:@"AVCapture"] || [cname containsString:@"Camera"] ||
                  [cname containsString:@"Celestial"] || [cname containsString:@"FigCapture"] ||
                  [cname containsString:@"Shutter"])) {
                continue;
            }
            scanned++;
            for (NSString *selName in classSels) {
                SEL sel = NSSelectorFromString(selName);
                // 类方法
                Method cm = class_getClassMethod(cls, sel);
                if (cm) {
                    Class meta = object_getClass(cls);
                    if ([meta respondsToSelector:sel]) {
                        ((void (*)(id, SEL, BOOL))objc_msgSend)(meta, sel, NO);
                        [hit addObject:[NSString stringWithFormat:@"+[%@ %@]", cname, selName]];
                    }
                }
                // 实例方法（仅当能安全创建/已有实例时不强行 alloc，避免副作用；
                // 这里只记录类层面存在，真正实例调用由 AVCaptureDevice 路径覆盖）。
            }
        }
        free(classes);

        if (hit.count) {
            axs_yincamera_log(@"[photo] 已通过 OC 开关静音: %@（扫描相机相关类 %lu 个）",
                              [hit componentsJoinedByString:@", "], (unsigned long)scanned);
        } else {
            axs_yincamera_log(@"[photo] OC 快门开关在 iOS17 不可用（扫描 %lu 个相机相关类），依赖 AudioServices 底层拦截",
                              (unsigned long)scanned);
        }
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
// v5.8.4：CoreHaptics 独立触觉引擎（绕开 AudioServices 在录音会话下的抑制）。
@property (nonatomic, strong) CHHapticEngine *hapticEngine;
@property (nonatomic, assign) BOOL hapticEngineReady;

@property (atomic, assign, readwrite) BOOL axs_yincamera_isVideoRecording;
@property (atomic, assign, readwrite) BOOL axs_yincamera_isAudioRecording;
@property (nonatomic, assign) BOOL photoTemporary;   // 当前 session 是为单次拍照临时搭建
@property (nonatomic, assign) BOOL tearingDown;      // 正在主动拆除，放行 stopRunning
@property (nonatomic, strong) NSURL *lastPhotoURL;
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

+ (void)axs_yincamera_installShutterSilence {
    // 静态函数定义在本文件上方，类方法可直接调用。
    axs_yincamera_installShutterHooks();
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
                        axs_yincamera_log(@"[video] 启动自愈：清理孤儿录像状态(owner pid=%d 已退出)", (int)owner);
                    }
                }
            } @catch (__unused NSException *e) {}
        });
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
            // 新段只记录为“当前段”，等 delegate 真正收尾后再加入 videoSegments，
            // 避免把尚未写完的路径提前计入合并列表。
            self.currentSegmentURL = url;
            [self.movieOutput startRecordingToOutputFileURL:url recordingDelegate:self];
            axs_yincamera_log(@"[video] 中断结束，续录新分段（已完成 %lu 段）: %@",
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
            // v5.8.4：startRunning 后 AVCaptureSession 可能已重新配置音频会话，
            // 这里再确保一次“录音中允许触觉”，并读回实际值供真机诊断。
            if ([tag hasPrefix:@"video"]) {
                [self axs_yincamera_ensureHapticsAllowedAndReadBack];
            }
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
    // v5.8.3 关键修复：AVAudioSession 默认 allowHapticsAndSystemSoundsDuringRecording=NO，
    // 一旦会话正在采集音频输入（录像），系统会抑制全部触感/系统声音——这正是 v5.8.2
    // “日志显示振动已调用、录像中却物理不振，停止录像后又恢复”的根因。
    // 这里在激活会话前显式打开，允许录像进行中播放触觉反馈（iOS13+，部署目标 15.0）。
    if ([session respondsToSelector:
            @selector(setAllowHapticsAndSystemSoundsDuringRecording:error:)]) {
        NSError *hapticErr = nil;
        BOOL hapticAllowed =
            [session setAllowHapticsAndSystemSoundsDuringRecording:YES error:&hapticErr];
        axs_yincamera_log(@"[audio] 允许录音中振动/系统声音=%@%@",
                          hapticAllowed ? @"YES" : @"NO",
                          hapticErr ? [NSString stringWithFormat:@" err=%@",
                                                          hapticErr.localizedDescription]
                                    : @"");
    } else {
        axs_yincamera_log(@"[audio] 当前系统不支持 allowHapticsAndSystemSoundsDuringRecording");
    }
    [session setActive:YES error:&error];
    if (error) {
        axs_yincamera_log(@"[audio] setActive 失败: %@", error.localizedDescription);
        return NO;
    }
    // 激活成功后再幂等补设一次：个别 iOS 版本要求该属性在 active 之后生效，
    // 重复设 YES 无副作用，确保录像全程触觉通道保持打开。
    if ([session respondsToSelector:
            @selector(setAllowHapticsAndSystemSoundsDuringRecording:error:)]) {
        NSError *hapticErr2 = nil;
        BOOL hapticAllowed2 =
            [session setAllowHapticsAndSystemSoundsDuringRecording:YES error:&hapticErr2];
        axs_yincamera_log(@"[audio] 激活后复核允许录音中振动=%@%@",
                          hapticAllowed2 ? @"YES" : @"NO",
                          hapticErr2 ? [NSString stringWithFormat:@" err=%@",
                                                          hapticErr2.localizedDescription]
                                    : @"");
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
    // 保存前校验：文件必须存在、非空、可读，避免 PHPhotosError 3303（资源无效/已删除）。
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDictionary *attrs = [fm attributesOfItemAtPath:url.path error:nil];
    unsigned long long size = [attrs fileSize];
    if (![fm fileExistsAtPath:url.path] || size == 0) {
        axs_yincamera_log(@"[相册] ✘ 视频源文件不存在或为空，跳过相册保存: %@ (exists=%d size=%llu)",
                          url.path, [fm fileExistsAtPath:url.path], size);
        return;
    }
    // 校验文件头是合法的 QuickTime/MP4（ftyp box），防止把损坏分段写入相册。
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:url.path];
    NSData *head = [fh readDataOfLength:12];
    [fh closeFile];
    NSString *headHex = nil;
    if (head.length >= 12) {
        const uint8_t *b = head.bytes;
        // 偏移 4..8 应为 'ftyp'
        if (b[4]=='f' && b[5]=='t' && b[6]=='y' && b[7]=='p') {
            headHex = @"ftyp-ok";
        } else {
            headHex = [NSString stringWithFormat:@"head=%@",
                       [[head subdataWithRange:NSMakeRange(0, MIN(12,head.length))] description]];
        }
    }
    axs_yincamera_log(@"[相册] 开始保存视频到相册: %@ (%llu bytes, %@)",
                      url.lastPathComponent, size, headHex ?: @"头读取失败");

    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
        [PHAssetCreationRequest creationRequestForAssetFromVideoAtFileURL:url];
    } completionHandler:^(BOOL success, NSError *error) {
        if (success) {
            axs_yincamera_log(@"[相册] ✔ 视频已保存到系统相册: %@（同时保留在 %@）",
                              url.lastPathComponent, url.path);
        } else {
            axs_yincamera_log(@"[相册] ✘ 视频保存失败 domain=%@ code=%ld desc=%@ userInfo=%@；文件仍保留在 %@，可用 Filza 查看",
                              error.domain, (long)error.code, error.localizedDescription,
                              error.userInfo, url.path);
        }
    }];
}

#pragma mark - 反馈 / 状态广播

// v5.8.4：在振动前一刻强制打开“录音中允许触觉/系统声音”，并读回实际值。
// AVCaptureSession startRunning 可能重新配置音频会话、把该属性重置为默认 NO，
// 因此不能只在 setupSession 时设一次；每次振动前都确保为 YES。
- (BOOL)axs_yincamera_ensureHapticsAllowedAndReadBack {
    AVAudioSession *s = [AVAudioSession sharedInstance];
    if (![s respondsToSelector:@selector(setAllowHapticsAndSystemSoundsDuringRecording:error:)]) {
        return NO;
    }
    NSError *err = nil;
    BOOL setOk = [s setAllowHapticsAndSystemSoundsDuringRecording:YES error:&err];
    BOOL readBack = s.allowHapticsAndSystemSoundsDuringRecording;
    axs_yincamera_log(@"[haptic] 录音触觉开关 set=%@ 读回=%@%@",
                      setOk ? @"YES" : @"NO",
                      readBack ? @"YES" : @"NO",
                      err ? [NSString stringWithFormat:@" err=%@", err.localizedDescription] : @"");
    return readBack;
}

// v5.8.4：CoreHaptics 独立引擎通道。它走系统 haptic server，不经过 AudioServices
// 的“录音抑制系统声音”策略，也不依赖 UIWindowScene，作为录像中强制振动的主力候选。
- (BOOL)axs_yincamera_playCoreHaptic {
    @try {
        if (!self.hapticEngine) {
            NSError *initErr = nil;
            // 绑定当前音频会话，使引擎与录像会话共享中断/路由状态。
            CHHapticEngine *engine =
                [[CHHapticEngine alloc] initWithAudioSession:[AVAudioSession sharedInstance]
                                                       error:&initErr];
            if (!engine || initErr) {
                axs_yincamera_log(@"[haptic] CoreHaptics 引擎创建失败: %@",
                                  initErr.localizedDescription);
                return NO;
            }
            // 不设置 playsAudioOnly（iOS16+，部署目标 15.0）；默认 NO 即播放触觉。
            __weak typeof(self) weakSelf = self;
            engine.resetHandler = ^{
                axs_yincamera_log(@"[haptic] CoreHaptics 引擎被系统重置，将在下次振动时重建");
                weakSelf.hapticEngineReady = NO;
                weakSelf.hapticEngine = nil;
            };
            self.hapticEngine = engine;
        }
        NSError *startErr = nil;
        if (!self.hapticEngineReady) {
            BOOL started = [self.hapticEngine startAndReturnError:&startErr];
            if (!started || startErr) {
                axs_yincamera_log(@"[haptic] CoreHaptics 启动失败: %@",
                                  startErr.localizedDescription);
                return NO;
            }
            self.hapticEngineReady = YES;
        }
        // 一次重型瞬态触觉：强度 1.0、锐度 0.9、时长 0.18s。
        CHHapticEventParameter *intensity =
            [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity
                                                        value:1.0];
        CHHapticEventParameter *sharpness =
            [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness
                                                            value:0.9];
        CHHapticEvent *event =
            [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticTransient
                                          parameters:@[intensity, sharpness]
                                        relativeTime:0.0
                                            duration:0.18];
        NSError *patErr = nil;
        CHHapticPattern *pattern = [[CHHapticPattern alloc] initWithEvents:@[event]
                                                              parameters:@[]
                                                                   error:&patErr];
        if (!pattern || patErr) {
            axs_yincamera_log(@"[haptic] CoreHaptics 模式创建失败: %@", patErr.localizedDescription);
            return NO;
        }
        NSError *playerErr = nil;
        id<CHHapticPatternPlayer> player =
            [self.hapticEngine createPlayerWithPattern:pattern error:&playerErr];
        if (!player || playerErr) {
            axs_yincamera_log(@"[haptic] CoreHaptics 播放器创建失败: %@", playerErr.localizedDescription);
            return NO;
        }
        NSError *playErr = nil;
        BOOL played = [player startAtTime:0.0 error:&playErr];
        if (!played || playErr) {
            axs_yincamera_log(@"[haptic] CoreHaptics 播放失败: %@", playErr.localizedDescription);
            return NO;
        }
        axs_yincamera_log(@"[haptic] CoreHaptics 重型瞬态已播放");
        return YES;
    } @catch (NSException *e) {
        axs_yincamera_log(@"[haptic] CoreHaptics 异常: %@", e.reason);
        return NO;
    }
}

- (void)axs_yincamera_fireHaptic {
    if (![self axs_yincamera_cfgBool:@"hapticFeedback" def:YES]) {
        axs_yincamera_log(@"[haptic] 跳过：hapticFeedback=NO");
        return;
    }
    // v5.8.2：统一在【主线程】触发全部触觉。SpringBoard 主线程持有完整的 haptic engine
    // 与音频服务连接；旧版在后台 sessionQueue 直接调 AudioServices、且 UIKit generator
    // 每次新建后立即 impact（预热未完成），真机表现为“日志显示已调用但没有振动”。
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            // 0) 诊断：确认主线程 block 确实执行，并记录 App 前后台状态（区分后台/锁屏抑制）。
            UIApplicationState appState = [UIApplication sharedApplication].applicationState;
            NSString *stateStr = appState == UIApplicationStateActive ? @"Active前台"
                                : appState == UIApplicationStateInactive ? @"Inactive过渡"
                                : @"Background后台";
            axs_yincamera_log(@"[haptic] 主线程触觉block执行 appState=%@ 录像中=%d",
                              stateStr, (int)self.axs_yincamera_isVideoRecording);

            // 1) 振动前一刻强制打开录音触觉开关并读回（排除 AVCaptureSession 重置）。
            [self axs_yincamera_ensureHapticsAllowedAndReadBack];

            // 2) UIKit 重型触觉：复用长期 generator（首次在主线程创建并 prepare 预热）。
            UIImpactFeedbackGenerator *gen = self.feedbackGenerator;
            if (!gen) {
                gen = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleHeavy];
                self.feedbackGenerator = gen;
            }
            [gen prepare];
            [gen impactOccurred];

            // 3) CoreHaptics 独立引擎通道（v5.8.4 主力，绕开 AudioServices 录音抑制）。
            BOOL okCore = [self axs_yincamera_playCoreHaptic];

            // 4) 系统级振动 1519（同机 SneakyCam 验证 ID），直调原始实现绕过自身 interpose。
            BOOL ok1519 = axs_yincamera_playSystemSoundDirect(1519);

            // 5) 警报级通道 PlayAlertSound(1519)，优先级高于普通系统声音。
            BOOL okAlert = axs_yincamera_playAlertSoundDirect(1519);

            // 6) 显式振动模式字典（私有入口，作为额外兜底）。
            BOOL okPattern = axs_yincamera_playHapticPatternDirect(@[@120.0], 1.0);

            // 7) 0.08s 后补一次标准振动 4095，系统会合并为一次强反馈。
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                axs_yincamera_playSystemSoundDirect(4095);
            });

            axs_yincamera_log(@"[haptic] 触发完成 UIKit=已派发 CoreHaptics=%@ 1519=%@ Alert=%@ 显式模式=%@",
                             okCore ? @"成功" : @"失败",
                             ok1519 ? @"已调用" : @"失败",
                             okAlert ? @"已调用" : @"失败",
                             okPattern ? @"已调用" : @"失败");
        } @catch (NSException *e) {
            axs_yincamera_log(@"[haptic] 主线程触觉异常: %@", e.reason);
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
                axs_yincamera_log(@"[camera] 双击切换仅在录像进行中生效（录像中=%d），非录像静默忽略、不振动、不改设置",
                                  (int)recording);
                return;
            }

            NSInteger cur = self.sessionCameraPosition;
            NSInteger next = (cur == 1) ? 0 : 1;
            AVCaptureDevicePosition pos = (next == 1) ? AVCaptureDevicePositionFront
                                                      : AVCaptureDevicePositionBack;
            BOOL ultraWide = [self axs_yincamera_cfgBool:@"ultraWide" def:NO];
            axs_yincamera_log(@"[camera] 录像中热切换 → %@（会话 %ld→%ld，仅当前录像，不写偏好）",
                              pos == AVCaptureDevicePositionFront ? @"前置" : @"后置",
                              (long)cur, (long)next);

            AVCaptureDevice *newDevice =
                [self axs_yincamera_videoDeviceForPosition:pos ultraWide:ultraWide];
            if (!newDevice) {
                axs_yincamera_log(@"[camera] 未找到目标摄像头，切换取消");
                [self axs_yincamera_fireHaptic];
                return;
            }

            NSError *inputErr = nil;
            AVCaptureDeviceInput *newInput =
                [AVCaptureDeviceInput deviceInputWithDevice:newDevice error:&inputErr];
            if (!newInput || inputErr) {
                axs_yincamera_log(@"[camera] 新视频输入创建失败: %@", inputErr.localizedDescription);
                [self axs_yincamera_fireHaptic];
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
                axs_yincamera_log(@"[camera] ✔ 热切换配置完成，当前=%@，旧分段收尾后立即续录",
                                  pos == AVCaptureDevicePositionFront ? @"前置" : @"后置");
            } else {
                // 无法加入新输入：回滚旧输入，清除待续录标志，保证会话仍可用。
                [session addInput:oldInput];
                [session commitConfiguration];
                self.pendingCameraSwitch = NO;
                axs_yincamera_log(@"[camera] 无法加入新输入，已回滚到原摄像头");
            }
            [self axs_yincamera_fireHaptic];
        } @catch (NSException *e) {
            self.pendingCameraSwitch = NO;
            axs_yincamera_log(@"[camera] 切换异常: %@", e.reason);
            [self axs_yincamera_fireHaptic];
        }
    });
}

// 摄像头热切换后，旧分段已在 delegate 收尾，立即用当前（新）摄像头续录下一段，
// 让录像在切换前后保持连续（最终多段无损合并为一个文件）。
- (void)axs_yincamera_continueRecordingAfterCameraSwitch {
    if (!self.axs_yincamera_isVideoRecording || !self.session || !self.movieOutput) {
        axs_yincamera_log(@"[camera] 切换续录条件不满足（录像中=%d），放弃续录",
                          (int)self.axs_yincamera_isVideoRecording);
        return;
    }
    if (self.movieOutput.isRecording) {
        axs_yincamera_log(@"[camera] 切换后输出已在录制，无需重复续录");
        return;
    }
    if (!self.session.isRunning) {
        [self.session startRunning];
    }
    if (self.session.isRunning && self.movieOutput.connections.count > 0) {
        NSURL *url = [self axs_yincamera_outputURLForType:@"video" ext:@"mov"];
        self.currentSegmentURL = url;
        [self.movieOutput startRecordingToOutputFileURL:url recordingDelegate:self];
        axs_yincamera_log(@"[camera] 切换后立即续录新分段（已完成 %lu 段，当前=%@）: %@",
                          (unsigned long)self.videoSegments.count,
                          self.sessionCameraPosition == 1 ? @"前置" : @"后置",
                          url.path);
        [self axs_yincamera_broadcastState];
    } else {
        // 新 input 到 movieOutput 的连接可能尚未就绪，0.15s 后在串行队列重试一次。
        axs_yincamera_log(@"[camera] 切换后连接尚未就绪，0.15s 后重试续录");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                       self.sessionQueue, ^{
            if (!self.axs_yincamera_isVideoRecording || !self.movieOutput) return;
            if (self.movieOutput.isRecording) return;
            if (!self.session.isRunning) [self.session startRunning];
            if (self.session.isRunning && self.movieOutput.connections.count > 0) {
                NSURL *url = [self axs_yincamera_outputURLForType:@"video" ext:@"mov"];
                self.currentSegmentURL = url;
                [self.movieOutput startRecordingToOutputFileURL:url recordingDelegate:self];
                axs_yincamera_log(@"[camera] 切换后重试续录成功（已完成 %lu 段，当前=%@）",
                                  (unsigned long)self.videoSegments.count,
                                  self.sessionCameraPosition == 1 ? @"前置" : @"后置");
                [self axs_yincamera_broadcastState];
            } else {
                axs_yincamera_log(@"[camera] 切换后重试仍无连接，分段将在停止时合并收尾");
            }
        });
    }
}

- (void)axs_yincamera_innerStartVideo {
    if (self.axs_yincamera_isVideoRecording) {
        axs_yincamera_log(@"[video] 已在录制，忽略重复启动");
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
            axs_yincamera_log(@"[video] 对端进程(pid=%d)正在录像，本进程让路", (int)ownerPid);
            return;
        }
        // owner 已退出：清理孤儿录像状态，本进程接管，避免死锁。
        axs_yincamera_log(@"[video] 检测到孤儿录像状态(owner pid=%d 已退出)，清理并由本进程(pid=%d)接管",
                          (int)ownerPid, (int)myPid);
        NSMutableDictionary *cleanState = [existingState mutableCopy] ?: [NSMutableDictionary dictionary];
        cleanState[AxsYinCameraStateVideo] = @NO;
        cleanState[AxsYinCameraStateVideoOwner] = @(0);
        [cleanState writeToFile:AxsYinCameraStatePath atomically:YES];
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
    self.currentSegmentURL = url;
    // 关键修复：segments 初始为空，只在 delegate 回调确认文件写完后追加，
    // 避免“预填 url + 回调再 add 同一 url”把单次录像误判成 2 段自合并。
    self.videoSegments = [NSMutableArray array];
    self.videoFinalizing = NO;
    [self.movieOutput startRecordingToOutputFileURL:url recordingDelegate:self];
    self.axs_yincamera_isVideoRecording = YES;
    axs_yincamera_log(@"[video] 开始录制: %@", url.path);
    [self axs_yincamera_fireHaptic];
    [self axs_yincamera_broadcastState];
}

- (void)axs_yincamera_innerStopVideo {
    if (!self.axs_yincamera_isVideoRecording) {
        // 可能是中断已自动收尾、delegate 尚未 finalize：若已有完成分段，补一次收尾。
        if (self.videoSegments.count > 0 && !self.videoFinalizing) {
            axs_yincamera_log(@"[video] 停止时状态已为非录制，补收尾 %lu 个分段",
                (unsigned long)self.videoSegments.count);
            [self axs_yincamera_finalizeVideoSegments];
        } else {
            axs_yincamera_log(@"[video] 当前未在录制，忽略停止");
        }
        return;
    }
    self.axs_yincamera_isVideoRecording = NO;
    // 用户主动停止：清除可能挂起的“切换续录”标志，避免延迟回调误续录。
    self.pendingCameraSwitch = NO;
    [self axs_yincamera_disableTorchForDevice:self.videoInput.device];

    if (self.movieOutput.isRecording) {
        // 正常路径：stopRecording 后 delegate didFinishRecording 会回调并 finalize。
        axs_yincamera_log(@"[video] 停止录制，等待文件收尾");
        [self.movieOutput stopRecording];
    } else {
        // 录像曾被系统打断、输出已自动收尾（delegate 可能已回调或即将回调）。
        // 稍等一个 runloop 让 delegate 把最后一段加入，再统一收尾，避免漏段/重复。
        axs_yincamera_log(@"[video] 停止请求到达时无活动录制，准备收尾已完成分段");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                       self.sessionQueue, ^{
            if (!self.videoFinalizing) [self axs_yincamera_finalizeVideoSegments];
        });
    }
    [self axs_yincamera_fireHaptic];
    [self axs_yincamera_broadcastState];

    // 兜底：若 delegate 因异常未回调，6 秒后强制收尾并拆除会话，避免状态卡死。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 6 * NSEC_PER_SEC), self.sessionQueue, ^{
        // 正在异步合并/保存时绝不能拆会话，否则会打断导出与相册写入。
        if (self.videoFinalizing) {
            axs_yincamera_log(@"[video] 兜底定时器：收尾进行中，跳过拆除");
            return;
        }
        if (self.axs_yincamera_isVideoRecording == NO && self.videoSegments.count > 0) {
            axs_yincamera_log(@"[video] 兜底定时器触发，强制收尾");
            [self axs_yincamera_finalizeVideoSegments];
        } else if (self.session && self.videoSegments.count == 0) {
            // 无任何分段（录制即失败/被系统完全打断），安全拆除，避免相机长期占用。
            axs_yincamera_log(@"[video] 兜底定时器：无分段，安全拆除会话");
            [self axs_yincamera_teardownSession];
        }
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
    BOOL silent = [self axs_yincamera_cfgBool:@"photoSilent" def:YES];
    axs_yincamera_applySilentShutter(self.videoInput.device, silent);
    // 开启底层 AudioServices 拦截时间窗（必须在 capturePhoto 之前，快门声在曝光瞬间播放）。
    if (silent) axs_yincamera_audioHookMarkPhotoTrigger();
    [self.photoOutput capturePhotoWithSettings:settings delegate:self];
    axs_yincamera_log(@"[photo] 触发拍照: %@（静音=%d）", self.lastPhotoURL.path, silent);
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
    // 快门声通常在曝光瞬间（delegate 回调前）播放；延迟 0.6s 再汇总本次拦截到的 soundID，
    // 既保证日志完整，又能在真机上确认 AudioServices 拦截是否命中。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        NSArray<NSNumber *> *blocked = axs_yincamera_audioHookDrainBlockedIDs();
        if (blocked.count) {
            axs_yincamera_log(@"[photo] ✔ AudioServices 已拦截快门音效 soundID=%@（共 %lu 次，已静音）",
                              [blocked componentsJoinedByString:@","], (unsigned long)blocked.count);
        } else {
            axs_yincamera_log(@"[photo] AudioServices 本次未拦截到音效（若仍有声，说明快门声不走 AudioServices，需补 OC 类 hook）");
        }
        axs_yincamera_audioHookClearWindow();
    });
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
        // 中断自动收尾时系统常带 “已停止录制” 错误，属正常；真正的写入失败会在下面按文件大小甄别。
        axs_yincamera_log(@"[video] 录制结束回调 error=%@（若为“已停止录制”通常是中断/主动停止的正常收尾）",
                          error.localizedDescription);
    }
    axs_yincamera_chownToMobile(outputFileURL.path);

    // 校验文件确实存在且非空：AVCaptureMovieFileOutput 在被打断时可能产出 0 字节文件。
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:outputFileURL.path error:nil];
    unsigned long long fileSize = [attrs fileSize];
    axs_yincamera_log(@"[video] 文件已完成: %@ (%llu bytes)", outputFileURL.path, fileSize);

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
            axs_yincamera_log(@"[video] ⚠ 跳过 0 字节分段: %@", outputFileURL.path);
        }

        if (self.pendingCameraSwitch && self.axs_yincamera_isVideoRecording) {
            // 摄像头热切换导致的分段结束：立即用新摄像头续录，保持连续录制。
            self.pendingCameraSwitch = NO;
            [self axs_yincamera_continueRecordingAfterCameraSwitch];
            return;
        }

        if (self.axs_yincamera_isVideoRecording) {
            // 录像期望仍在 → 系统打断导致的自动收尾：保留分段，等中断结束续录，不拆会话。
            axs_yincamera_log(@"[video] 中断自动收尾，已保留 %lu 个有效分段，等待续录",
                (unsigned long)self.videoSegments.count);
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
        axs_yincamera_log(@"[video] 收尾已在进行，忽略重复调用");
        return;
    }
    self.videoFinalizing = YES;

    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSURL *> *valid = [NSMutableArray array];
    for (NSURL *u in (self.videoSegments ?: @[])) {
        NSDictionary *a = [fm attributesOfItemAtPath:u.path error:nil];
        if (a && [a fileSize] > 0) {
            [valid addObject:u];
        } else {
            axs_yincamera_log(@"[video] 丢弃无效/空分段: %@", u.path);
        }
    }
    self.videoSegments = nil;
    self.currentSegmentURL = nil;

    if (valid.count == 0) {
        axs_yincamera_log(@"[video] ✘ 没有任何有效录像分段可保存（可能录制被系统完全打断）");
        self.videoFinalizing = NO;
        [self axs_yincamera_teardownSession];
        return;
    }

    // 单段：这是最常见的正常录像路径，直接保存，不做任何合并（避免自合并失败）。
    if (valid.count == 1) {
        NSURL *finalURL = valid.firstObject;
        axs_yincamera_chownToMobile(finalURL.path);
        NSDictionary *a = [fm attributesOfItemAtPath:finalURL.path error:nil];
        axs_yincamera_log(@"[video] ✔ 单段录像完成: %@ (%llu bytes)，开始保存到相册/文件",
            finalURL.path, (unsigned long long)[a fileSize]);
        self.currentVideoURL = finalURL;
        [self axs_yincamera_saveVideoToLibrary:finalURL];
        self.videoFinalizing = NO;
        [self axs_yincamera_teardownSession];
        return;
    }

    // 多段：仅中断续录才会走到。直通合并（不重编码、无损拼接）。
    axs_yincamera_log(@"[video] 开始合并 %lu 个有效分段（直通、不重编码）", (unsigned long)valid.count);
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
                axs_yincamera_log(@"[video] 分段 %@ 的%@轨插入失败: %@",
                    seg.lastPathComponent, mediaType, insertError.localizedDescription);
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

    AVAssetExportSession *exporter =
        [AVAssetExportSession exportSessionWithAsset:composition
                                          presetName:AVAssetExportPresetPassthrough];
    if (!exporter) {
        axs_yincamera_log(@"[video] ✘ 创建导出会话失败，降级保存首个有效分段（不删除任何源文件）");
        [self axs_yincamera_saveVideoToLibrary:valid.firstObject];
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
                    NSDictionary *a = [fm2 attributesOfItemAtPath:finalURL.path error:nil];
                    axs_yincamera_log(@"[video] ✔ 多段合并完成: %@ (%llu bytes)",
                        finalURL.path, (unsigned long long)[a fileSize]);
                    self.currentVideoURL = finalURL;
                    [self axs_yincamera_saveVideoToLibrary:finalURL];
                } else {
                    axs_yincamera_log(@"[video] ✘ 合并成功但移动到最终目录失败: %@，改用临时文件入库",
                        moveError.localizedDescription);
                    [self axs_yincamera_saveVideoToLibrary:tmpURL];
                }
            } else {
                axs_yincamera_log(@"[video] ✘ 分段合并失败 status=%ld error=%@，降级保存首个有效分段（保留全部源文件）",
                    (long)exporter.status, exporter.error.localizedDescription);
                [self axs_yincamera_saveVideoToLibrary:valid.firstObject];
            }
            // 仅清理临时合并文件；原始分段一律保留，避免异步相册保存竞态与用户数据丢失。
            [fm2 removeItemAtURL:tmpURL error:nil];
            self.videoFinalizing = NO;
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
    axs_yincamera_log(@"[diag] cameraPosition(面板默认)=%ld sessionCameraPosition(当前会话)=%ld ultraWide=%d videoQuality=%ld videoFPS=%ld",
        (long)[self axs_yincamera_cfgInt:@"cameraPosition" def:0],
        (long)self.sessionCameraPosition,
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
