#pragma once

#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <unistd.h>

// 进程角色判定（v5.10.10 起运行时文件日志已整体移除，本头仅保留注入进程识别）。

// 进程名（getprogname 最可靠，NSProcessInfo 兜底）。
static inline NSString *axs_yincamera_processName(void) {
    const char *p = getprogname();
    if (p && *p) return [NSString stringWithUTF8String:p];
    NSString *n = [[NSProcessInfo processInfo] processName];
    return n.length ? n : @"unknown";
}

// SpringBoard（采集 + 音量键手势所在进程）。
static inline BOOL axs_yincamera_isSpringBoardProc(void) {
    NSString *n = axs_yincamera_processName();
    if ([n isEqualToString:@"SpringBoard"] ||
        [n isEqualToString:@"com.apple.springboard"]) {
        return YES;
    }
    // 明确是相机/媒体守护进程时绝不是 SpringBoard：直接 NO，避免回退的类探测
    // 在守护进程里误判角色，导致漏装服务端 DaemonHook。
    if ([n isEqualToString:@"mediaserverd"] ||
        [n isEqualToString:@"cameracaptured"] ||
        [n isEqualToString:@"com.apple.Celestial"] ||
        [n isEqualToString:@"replayd"]) {
        return NO;
    }
    return NSClassFromString(@"SpringBoard") != nil;
}

// 相机相关守护进程（服务端保活 hook 所在进程）。
static inline BOOL axs_yincamera_isDaemonProc(void) {
    NSString *n = axs_yincamera_processName();
    return [n isEqualToString:@"mediaserverd"] ||
           [n isEqualToString:@"cameracaptured"] ||
           [n isEqualToString:@"com.apple.Celestial"] ||
           [n isEqualToString:@"replayd"];
}
