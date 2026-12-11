#import "AxsYinCameraConfig.h"
#import "AxsYinCameraPreferences.h"

@interface AxsYinCameraConfig ()
@property (atomic, copy) NSDictionary *snapshot;
@property (nonatomic, strong) dispatch_queue_t reloadQueue;
@end

static void axs_yincamera_preferencesDidChange(CFNotificationCenterRef center, void *observer,
                                          CFStringRef name, const void *object, CFDictionaryRef info) {
    AxsYinCameraConfig *config = (__bridge AxsYinCameraConfig *)observer;
    dispatch_async(config.reloadQueue, ^{
        [config axs_yincamera_reload];
    });
}

@implementation AxsYinCameraConfig

+ (instancetype)axs_yincamera_shared {
    static AxsYinCameraConfig *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _reloadQueue = dispatch_queue_create("com.axs.yincamera.preferences", DISPATCH_QUEUE_SERIAL);
        [self axs_yincamera_reload];
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge const void *)self, axs_yincamera_preferencesDidChange,
            (__bridge CFStringRef)AxsYinCameraPreferencesChanged, NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
        // Close the window between the first read and observer registration.
        dispatch_async(_reloadQueue, ^{ [self axs_yincamera_reload]; });
    }
    return self;
}

- (void)axs_yincamera_reload {
    self.snapshot = axs_yincamera_readPreferences();
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:AxsYinCameraPreferencesChanged object:self];
    });
}

- (id)axs_yincamera_valueForKey:(NSString *)key defaultValue:(id)defaultValue {
    return self.snapshot[key] ?: defaultValue;
}

- (NSInteger)axs_yincamera_integerForKey:(NSString *)key defaultValue:(NSInteger)defaultValue {
    id value = [self axs_yincamera_valueForKey:key defaultValue:nil];
    if ([value isKindOfClass:[NSNumber class]]) return [value integerValue];
    return defaultValue;
}

- (BOOL)axs_yincamera_boolForKey:(NSString *)key defaultValue:(BOOL)defaultValue {
    id value = [self axs_yincamera_valueForKey:key defaultValue:nil];
    if ([value isKindOfClass:[NSNumber class]]) return [value boolValue];
    return defaultValue;
}

- (double)axs_yincamera_doubleForKey:(NSString *)key defaultValue:(double)defaultValue {
    id value = [self axs_yincamera_valueForKey:key defaultValue:nil];
    if ([value isKindOfClass:[NSNumber class]]) return [value doubleValue];
    // 面板文本输入框（PSTextFieldSpecifier）写入的是 NSString，需兼容解析。
    if ([value isKindOfClass:[NSString class]]) {
        NSString *s = [(NSString *)value stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (s.length == 0) return defaultValue;
        double d = [s doubleValue];
        // 非法输入（如纯字母）doubleValue 返回 0，此时回退默认值，避免长按时间被置 0。
        if (d <= 0) return defaultValue;
        return d;
    }
    return defaultValue;
}

- (NSString *)axs_yincamera_stringForKey:(NSString *)key defaultValue:(NSString *)defaultValue {
    id value = [self axs_yincamera_valueForKey:key defaultValue:nil];
    if ([value isKindOfClass:[NSString class]] && [(NSString *)value length] > 0) {
        return (NSString *)value;
    }
    return defaultValue;
}

- (BOOL)axs_yincamera_isEnabled {
    id value = [self axs_yincamera_valueForKey:@"enabled" defaultValue:@(NO)];
    return [value isKindOfClass:[NSNumber class]] ? [value boolValue] : NO;
}

- (void)dealloc {
    CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                            (__bridge const void *)self);
}

@end
