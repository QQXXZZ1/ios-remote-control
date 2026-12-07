// iOSRemote — 阶段一：单向投屏（屏幕采集 → H.264 编码 → TCP 推流）
//
// 注入进程：SpringBoard（rootless，Dopamine / ElleKit）
// 采集方式：_SBMainScreenScreenshotProvider（系统截图 Provider）
//   关键经验（多轮真机验证）：
//   1. IOMobileFramebuffer 在 iOS 15.4+ 被 PPL 保护，GetLayerDefaultSurface 返回
//      e00002bc（连 backboardd 也读不了），此路不通。
//   2. 截图 Provider 在「稳定+解锁」的 SpringBoard 上可稳定出 30fps 视频流（opainject 实测）。
//   3. 正式加载时 SpringBoard 处于锁屏状态，此时调用截图 Provider 会异常（0 IDR/被终止）。
//      → 解决：用 SBLockScreenManager isUILocked 检测，锁屏时不采集。

#import <UIKit/UIKit.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <pthread.h>
#import <string.h>
#import <dlfcn.h>
#import <stdio.h>
#import <errno.h>

// 私有截图 Provider 类声明：仅用于编译期类型检查
@interface _SBMainScreenScreenshotProvider : NSObject
- (UIImage *)captureScreenshot;
@end

// 锁屏管理类声明（用接口声明让编译器生成正确的 arm64e PAC 调用，
// 避免 objc_msgSend 手动 cast 的 PAC 崩溃）
@interface SBLockScreenManager : NSObject
+ (instancetype)sharedInstance;
- (BOOL)isUILocked;
@end

// MARK: - 全局状态

static Class g_screenshotProviderClass = NULL;
static VTCompressionSessionRef g_vtSession = NULL;
static int g_videoServerFd = -1;
static int g_videoClientFd = -1;
static volatile int g_running = 1;
static NSData *g_sps = nil;
static NSData *g_pps = nil;
static int64_t g_frameIdx = 0;

static void diagWrite(const char *msg);

// MARK: - 工具函数

static void sendAll(int fd, const void *buf, size_t len) {
    if (fd < 0) return;
    const uint8_t *p = (const uint8_t *)buf;
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = send(fd, p + sent, len - sent, 0);
        if (n <= 0) { close(fd); g_videoClientFd = -1; return; }
        sent += (size_t)n;
    }
}

// 锁屏检测：类方法 sharedInstance 用 objc_msgSend（返回 id 安全），
// 实例方法 isUILocked 用接口声明（编译器生成正确的 arm64e PAC 调用）
static BOOL isDeviceUnlocked(void) {
    Class cls = objc_getClass("SBLockScreenManager");
    if (!cls) return YES;
    id mgr = ((id (*)(id, SEL))objc_msgSend)(cls, sel_registerName("sharedInstance"));
    if (!mgr) return YES;
    return ![(SBLockScreenManager *)mgr isUILocked];
}

// MARK: - 屏幕采集（截图 Provider）

static CVPixelBufferRef captureScreen(void) {
    if (!g_screenshotProviderClass) return NULL;

    _SBMainScreenScreenshotProvider *provider = [[g_screenshotProviderClass alloc] init];
    if (!provider || ![provider respondsToSelector:@selector(captureScreenshot)]) return NULL;
    UIImage *img = [provider captureScreenshot];
    if (!img) return NULL;

    CGImageRef cg = img.CGImage;
    size_t w = CGImageGetWidth(cg);
    size_t h = CGImageGetHeight(cg);
    if (w == 0 || h == 0) return NULL;

    CVPixelBufferRef pb = NULL;
    CVReturn r = CVPixelBufferCreate(kCFAllocatorDefault, w, h,
                                     kCVPixelFormatType_32BGRA, NULL, &pb);
    if (r != kCVReturnSuccess) return NULL;

    CVPixelBufferLockBaseAddress(pb, 0);
    void *base = CVPixelBufferGetBaseAddress(pb);
    size_t bpr = CVPixelBufferGetBytesPerRow(pb);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(base, w, h, 8, bpr, cs,
        kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    if (ctx) {
        CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), cg);
        CGContextRelease(ctx);
    }
    CGColorSpaceRelease(cs);
    CVPixelBufferUnlockBaseAddress(pb, 0);
    return pb;
}

// MARK: - VideoToolbox 编码

static void vtCallback(void *ctx, void *srcFrameRefCon, OSStatus status,
                       VTEncodeInfoFlags infoFlags, CMSampleBufferRef sampleBuffer) {
    if (status != noErr || !sampleBuffer) return;

    CFArrayRef attach = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, true);
    CFDictionaryRef att = (CFDictionaryRef)CFArrayGetValueAtIndex(attach, 0);
    bool keyframe = !CFDictionaryContainsValue(att, kCMSampleAttachmentKey_NotSync);

    if (keyframe) {
        CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sampleBuffer);
        const uint8_t *sps = NULL, *pps = NULL;
        size_t spsLen = 0, ppsLen = 0, spsCnt = 0, ppsCnt = 0;
        if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, 0, &sps, &spsLen, &spsCnt, NULL) == noErr) {
            g_sps = [NSData dataWithBytes:sps length:spsLen];
        }
        if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, 1, &pps, &ppsLen, &ppsCnt, NULL) == noErr) {
            g_pps = [NSData dataWithBytes:pps length:ppsLen];
        }
        if (g_sps && g_pps) {
            const uint8_t sc[] = {0,0,0,1};
            sendAll(g_videoClientFd, sc, 4); sendAll(g_videoClientFd, g_sps.bytes, g_sps.length);
            sendAll(g_videoClientFd, sc, 4); sendAll(g_videoClientFd, g_pps.bytes, g_pps.length);
        }
    }

    CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sampleBuffer);
    if (!bb) return;
    size_t total = CMBlockBufferGetDataLength(bb);
    uint8_t *data = (uint8_t *)malloc(total);
    if (!data) return;
    if (CMBlockBufferCopyDataBytes(bb, 0, total, data) != kCMBlockBufferNoErr) { free(data); return; }

    const uint8_t sc[] = {0,0,0,1};
    size_t off = 0;
    while (off + 4 <= total) {
        uint32_t nalen = ((uint32_t)data[off] << 24) | ((uint32_t)data[off+1] << 16)
                       | ((uint32_t)data[off+2] << 8) | (uint32_t)data[off+3];
        off += 4;
        if (off + nalen > total) break;
        sendAll(g_videoClientFd, sc, 4);
        sendAll(g_videoClientFd, data + off, nalen);
        off += nalen;
    }
    free(data);
}

static void setupVT(int width, int height) {
    if (g_vtSession) return;
    VTCompressionSessionCreate(NULL, width, height, kCMVideoCodecType_H264,
                               NULL, NULL, NULL, &vtCallback, NULL, &g_vtSession);
    if (!g_vtSession) return;
    VTSessionSetProperty(g_vtSession, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    VTSessionSetProperty(g_vtSession, kVTCompressionPropertyKey_ProfileLevel,
                         kVTProfileLevel_H264_High_AutoLevel);
    VTSessionSetProperty(g_vtSession, kVTCompressionPropertyKey_ExpectedFrameRate,
                         (__bridge CFTypeRef)@15);
    VTSessionSetProperty(g_vtSession, kVTCompressionPropertyKey_AverageBitRate,
                         (__bridge CFTypeRef)@(8 * 1000 * 1000));
    VTCompressionSessionPrepareToEncodeFrames(g_vtSession);
    diagWrite("vt: session created");
}

// MARK: - 视频推流线程（端口 61001）

static void *videoLoop(void *arg) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return NULL;
    int yes = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(61001);
    addr.sin_addr.s_addr = INADDR_ANY;
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0 || listen(fd, 1) < 0) {
        char buf[128];
        snprintf(buf, sizeof(buf), "videoLoop: bind 61001 FAILED errno=%d (%s)",
                 errno, strerror(errno));
        diagWrite(buf);
        close(fd); return NULL;
    }
    g_videoServerFd = fd;
    diagWrite("videoLoop: bind 61001 OK");

    while (g_running) {
        int client = accept(fd, NULL, NULL);
        if (client < 0) continue;
        g_videoClientFd = client;
        diagWrite("video: client connected");

        int loopCount = 0, lockCount = 0, nilCount = 0, okCount = 0;
        while (g_running && g_videoClientFd == client) {
            loopCount++;
            // 锁屏时不采集（截图 Provider 在锁屏状态会异常）
            BOOL unlocked = isDeviceUnlocked();
            if (!unlocked) {
                lockCount++;
                if (lockCount == 1 || lockCount % 20 == 0) {
                    char buf[64];
                    snprintf(buf, sizeof(buf), "video: LOCKED (count=%d)", lockCount);
                    diagWrite(buf);
                }
                usleep(500 * 1000);
                continue;
            }
            @autoreleasepool {
                CVPixelBufferRef pb = captureScreen();
                if (!pb) {
                    nilCount++;
                } else {
                    okCount++;
                    if (okCount == 1) {
                        char buf[128];
                        snprintf(buf, sizeof(buf), "video: first frame %dx%d",
                                 (int)CVPixelBufferGetWidth(pb), (int)CVPixelBufferGetHeight(pb));
                        diagWrite(buf);
                    }
                    if (!g_vtSession) {
                        setupVT((int)CVPixelBufferGetWidth(pb), (int)CVPixelBufferGetHeight(pb));
                    }
                    if (g_vtSession) {
                        CMTime pts = CMTimeMake(g_frameIdx++, 15);
                        VTCompressionSessionEncodeFrame(g_vtSession, pb, pts, kCMTimeInvalid, NULL, NULL, NULL);
                    }
                    CVPixelBufferRelease(pb);
                }
            }
            // 每 30 次循环（约 2 秒）节流写诊断
            if (loopCount % 30 == 0) {
                char buf[128];
                snprintf(buf, sizeof(buf), "video: loop=%d locked=%d nil=%d ok=%d",
                         loopCount, lockCount, nilCount, okCount);
                diagWrite(buf);
            }
            usleep(1000 * 1000 / 15);  // ~15fps
        }
        diagWrite("video: client disconnected");
    }
    return NULL;
}

// MARK: - 控制通道（阶段二占位，端口 61000）

static void *controlLoop(void *arg) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    int yes = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(61000);
    addr.sin_addr.s_addr = INADDR_ANY;
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0 || listen(fd, 1) < 0) {
        char buf[128];
        snprintf(buf, sizeof(buf), "controlLoop: bind 61000 FAILED errno=%d (%s)",
                 errno, strerror(errno));
        diagWrite(buf);
        close(fd); return NULL;
    }
    diagWrite("controlLoop: bind 61000 OK");
    while (g_running) {
        int c = accept(fd, NULL, NULL);
        if (c < 0) continue;
        char buf[4096];
        ssize_t n;
        while (g_running && (n = recv(c, buf, sizeof(buf) - 1, 0)) > 0) {
            buf[n] = '\0';
            // TODO 阶段二：解析 JSON 指令，调用 IOHIDEvent 合成触摸
            // 注意：绝不能在裸 pthread 线程里调用 NSLog/ObjC，arm64e 的 PAC 下会 SIGBUS 崩溃
        }
        close(c);
    }
    close(fd);
    return NULL;
}

// MARK: - 启动

// 诊断日志：纯 C 写文件，避免 ObjC/block 在 arm64e 下可能的 PAC 崩溃
static void diagWrite(const char *msg) {
    const char *paths[] = {
        "/var/jb/var/mobile/iosremote_diag.txt",
        "/var/jb/var/tmp/iosremote_diag.txt",
        "/tmp/iosremote_diag.txt",
        "/var/tmp/iosremote_diag.txt",
        NULL
    };
    for (int i = 0; paths[i]; i++) {
        FILE *f = fopen(paths[i], "a");
        if (f) {
            fprintf(f, "%s\n", msg);
            fclose(f);
        }
    }
}

static void startServers(void) {
    diagWrite("startServers: enter");
    pthread_t t1, t2;
    pthread_create(&t1, NULL, videoLoop, NULL);
    diagWrite("startServers: videoLoop thread created");
    pthread_create(&t2, NULL, controlLoop, NULL);
    diagWrite("startServers: controlLoop thread created");
}

%ctor {
    diagWrite("ctor: start (springboard)");
    g_screenshotProviderClass = objc_getClass("_SBMainScreenScreenshotProvider");
    {
        char buf[96];
        snprintf(buf, sizeof(buf), "ctor: screenshotProvider=%s",
                 g_screenshotProviderClass ? "yes" : "no");
        diagWrite(buf);
    }
    // 注意：不要在 %ctor 里调用 SBLockScreenManager sharedInstance，
    // 启动早期其内部 dispatch_once 初始化会抛 C++ 异常导致 SIGABRT。
    // 锁屏检测放在 videoLoop（客户端连接后）延迟调用。
    startServers();
    diagWrite("ctor: done");
}
