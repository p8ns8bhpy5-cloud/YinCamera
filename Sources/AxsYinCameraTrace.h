#pragma once

#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <unistd.h>
#import <stdlib.h>
#import <fcntl.h>
#import <sys/stat.h>
#import <string.h>

// 统一文件日志：/var/mobile/Library/YinCamera.log
// 双进程（SpringBoard=mobile uid501，mediaserverd/cameracaptured=root uid0）
// 会写同一份日志，因此：
//  1) 用 POSIX open(O_APPEND) + write，保证多进程并发追加不互相覆盖、行尽量不交错；
//  2) 文件首次创建时 chmod 666 并 chown 给 mobile(501)，避免 root 守护进程先建文件后
//     SpringBoard 因无写权限而走“覆盖写”，把守护进程日志冲掉。
// 每个 import 本头的 .m 各自持有一份 static inline 副本，不会产生重复符号。

static NSString *const AxsYinCameraLogPath = @"/var/mobile/Library/YinCamera.log";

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

// 进程角色标签：SB=SpringBoard，MS=mediaserverd，CAP=cameracaptured，
// CEL=Celestial，RPL=replayd，其它直接用进程名。
static inline NSString *axs_yincamera_procTag(void) {
    static NSString *tag;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *n = axs_yincamera_processName();
        if ([n isEqualToString:@"SpringBoard"] ||
            [n isEqualToString:@"com.apple.springboard"]) {
            tag = @"SB";
        } else if ([n isEqualToString:@"mediaserverd"]) {
            tag = @"MS";
        } else if ([n isEqualToString:@"cameracaptured"]) {
            tag = @"CAP";
        } else if ([n isEqualToString:@"com.apple.Celestial"]) {
            tag = @"CEL";
        } else if ([n isEqualToString:@"replayd"]) {
            tag = @"RPL";
        } else {
            tag = n.length ? n : @"??";
        }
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

    const char *path = AxsYinCameraLogPath.fileSystemRepresentation;
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0666);
    if (fd < 0) {
        // 极端情况下（目录尚未就绪）退回 NSData 原子写，至少留下本次日志。
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        [data writeToFile:AxsYinCameraLogPath atomically:YES];
        return;
    }

    // 修正权限/归属：root 守护进程创建的文件要交给 mobile，且全局可写，
    // 否则 SpringBoard(mobile) 后续无法追加。稳态下 fstat 命中、几乎无开销。
    struct stat st;
    if (fstat(fd, &st) == 0) {
        if ((st.st_mode & 0777) != 0666) {
            fchmod(fd, 0666);
        }
        if (getuid() == 0 && st.st_uid != 501) {
            fchown(fd, 501, 501);
        }
    }

    const char *bytes = line.UTF8String;
    size_t total = strlen(bytes);
    size_t off = 0;
    while (off < total) {
        ssize_t w = write(fd, bytes + off, total - off);
        if (w <= 0) break;
        off += (size_t)w;
    }
    close(fd);
}
