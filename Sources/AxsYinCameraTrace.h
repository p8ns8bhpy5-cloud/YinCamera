#pragma once

#import <Foundation/Foundation.h>

// 统一文件日志：/var/mobile/Library/YinCamera.log
// 真机排查注入、权限、session 搭建、落盘、CC 通知时使用。
// 每个 import 本头的 .m 各自持有一份 static inline 副本，不会产生重复符号。
// 写入走进程内串行队列，避免多线程并发写导致的行交错（此前出现 success=1 串行进别的行）。

static NSString *const AxsYinCameraLogPath = @"/var/mobile/Library/YinCamera.log";

static inline dispatch_queue_t axs_yincamera_logQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("com.axs.yincamera.log", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

// 进程角色标签：SpringBoard=[SB]，采集守护进程（mediaserverd/cameracaptured）=[MS]。
// 双进程都会写同一份日志，行前缀用于区分来源——排查"守护进程是否被注入"的关键。
static inline NSString *axs_yincamera_procTag(void) {
    static NSString *tag;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        tag = NSClassFromString(@"SpringBoard") ? @"SB" : @"MS";
    });
    return tag;
}

static inline void axs_yincamera_log(NSString *format, ...) {
    if (!format.length) return;
    va_list ap;
    va_start(ap, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:ap];
    va_end(ap);

    NSString *line = [NSString stringWithFormat:@"%@ [%@] %@\n",
                      [NSDate date].description, axs_yincamera_procTag(), message];
    dispatch_async(axs_yincamera_logQueue(), ^{
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:AxsYinCameraLogPath];
        if (!handle) {
            [data writeToFile:AxsYinCameraLogPath atomically:NO];
            return;
        }
        @try {
            [handle seekToEndOfFile];
            [handle writeData:data];
        } @catch (__unused NSException *e) {
        }
        [handle closeFile];
    });
}
