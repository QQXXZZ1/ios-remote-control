// iOSRemote — 阶段一：单向投屏（屏幕采集 → H.264 编码 → TCP 推流）
//
// 注入进程：SpringBoard（rootless，Dopamine / ElleKit）
// 说明：本文件为第一版实现，未经真机编译验证，需在 WSL2+Theos 下编译并反复迭代。
// 关键私有 API：getScreenRenderingImage()（截取整屏，需在 SpringBoard 上下文调用）

#import <UIKit/UIKit.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <pthread.h>
#import <string.h>
#import <dispatch/dispatch.h>
#import <dlfcn.h>
#import <objc/runtime.h>
#import <stdio.h>

// 私有 API：getScreenRenderingImage 是 SpringBoard 上下文导出的 C 符号。
// 不能直接 extern 声明——那样 dlopen(RTLD_NOW) 时会因
// "symbol not found in flat namespace '_getScreenRenderingImage'" 而拒绝加载整个 dylib。
// 必须用 dlsym 在运行时惰性解析（查不到就返回 NULL，走截图 Provider 兜底）。

typedef UIImage *(*GetScreenRenderingImageFn)(void);

// 私有截图 Provider 类声明：仅用于编译期类型检查（运行时用 objc_getClass 取真实类），
// 避免 performSelector 触发 -Warc-performSelector-leaks（Theos 默认 -Werror 会当错误）。
@interface _SBMainScreenScreenshotProvider : NSObject
- (UIImage *)captureScreenshot;
@end

// MARK: - 全局状态

static GetScreenRenderingImageFn g_getScreenRenderingImage = NULL;
static Class g_screenshotProviderClass = NULL;
static VTCompressionSessionRef g_vtSession = NULL;
static int g_videoServerFd = -1;
static int g_videoClientFd = -1;
static volatile int g_running = 1;
static NSData *g_sps = nil;
static NSData *g_pps = nil;
static int64_t g_frameIdx = 0;

// 诊断日志前向声明（定义在文件末尾，供 videoLoop/controlLoop 使用）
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

// MARK: - 屏幕采集

static UIImage *captureScreenImage(void) {
    // 优先 getScreenRenderingImage（直接读屏，性能最好）
    if (g_getScreenRenderingImage) {
        UIImage *img = g_getScreenRenderingImage();
        if (img) return img;
    }
    // 兜底：系统截图 Provider（_SBMainScreenScreenshotProvider captureScreenshot）
    if (g_screenshotProviderClass) {
        _SBMainScreenScreenshotProvider *provider = [[g_screenshotProviderClass alloc] init];
        if (provider && [provider respondsToSelector:@selector(captureScreenshot)]) {
            UIImage *img = [provider captureScreenshot];
            if (img) return img;
        }
    }
    return NULL;
}

static CVPixelBufferRef captureScreen(void) {
    UIImage *img = captureScreenImage();
    if (!img) return NULL;

    CGImageRef cg = img.CGImage;
    size_t w = CGImageGetWidth(cg);
    size_t h = CGImageGetHeight(cg);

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

    // 判断是否关键帧
    CFArrayRef attach = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, true);
    CFDictionaryRef att = (CFDictionaryRef)CFArrayGetValueAtIndex(attach, 0);
    bool keyframe = !CFDictionaryContainsValue(att, kCMSampleAttachmentKey_NotSync);

    // 关键帧：提取 SPS/PPS，缓存起来，供新客户端接入时先发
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
        // 新接入的客户端：先推 SPS/PPS 再推 IDR
        if (g_sps && g_pps) {
            const uint8_t sc[] = {0,0,0,1};
            sendAll(g_videoClientFd, sc, 4); sendAll(g_videoClientFd, g_sps.bytes, g_sps.length);
            sendAll(g_videoClientFd, sc, 4); sendAll(g_videoClientFd, g_pps.bytes, g_pps.length);
        }
    }

    // 取出编码后数据（AVCC：4 字节长度前缀 + NAL），转 Annex-B 发送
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
                         (__bridge CFTypeRef)@30);
    VTSessionSetProperty(g_vtSession, kVTCompressionPropertyKey_AverageBitRate,
                         (__bridge CFTypeRef)@(8 * 1000 * 1000));
    VTCompressionSessionPrepareToEncodeFrames(g_vtSession);
}

// MARK: - 视频推流线程（端口 61001）

static void *videoLoop(void *arg) {
    // 延迟启动：SpringBoard 启动早期（锁屏/初始化期间）截图 Provider 未就绪，
    // 裸线程调用会触发系统保护导致 SpringBoard 被终止（无 crash log）。
    // 等待数秒让 SpringBoard 完成初始化，再开始绑定端口。
    sleep(5);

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
        close(fd); return NULL;
    }
    g_videoServerFd = fd;
    diagWrite("videoLoop: bind 61001 OK");

    while (g_running) {
        // 阻塞等客户端；单客户端足够（局域网自用）
        int client = accept(fd, NULL, NULL);
        if (client < 0) continue;
        g_videoClientFd = client;
        // 首个关键帧后 vtCallback 会自动补发 SPS/PPS/IDR
        while (g_running && g_videoClientFd == client) {
            // autoreleasepool：captureScreenshot 返回 autorelease 的 UIImage，
            // 裸 pthread 线程没有顶层 pool，必须手动包裹，否则内存累积导致被系统杀
            @autoreleasepool {
                CVPixelBufferRef pb = captureScreen();
                if (pb) {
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
            usleep(1000 * 1000 / 15);  // ~15fps，降低内存与 CPU 压力
        }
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
            // 参考开源项目 simulatetouch（注入 backboardd，用 IOHIDEventSystemClient 注入事件）
            // 注意：绝不能在裸 pthread 线程里调用 NSLog/ObjC 运行时，arm64e 的 PAC 下会 SIGBUS 崩溃
        }
        close(c);
    }
    close(fd);
    return NULL;
}

// MARK: - 启动

// 诊断日志：纯 C 写文件，避免 ObjC/block 在 arm64e 下可能的 PAC 崩溃
static void diagWrite(const char *msg) {
    FILE *f = fopen("/var/jb/var/mobile/iosremote_diag.txt", "a");
    if (f) {
        fprintf(f, "%s\n", msg);
        fclose(f);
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
    diagWrite("ctor: start");

    // 运行时惰性解析私有符号，避免 dlopen 因符号缺失被拒载
    g_getScreenRenderingImage = (GetScreenRenderingImageFn)dlsym(RTLD_DEFAULT, "getScreenRenderingImage");
    if (!g_getScreenRenderingImage) {
        g_getScreenRenderingImage = (GetScreenRenderingImageFn)dlsym(RTLD_MAIN_ONLY, "getScreenRenderingImage");
    }
    g_screenshotProviderClass = objc_getClass("_SBMainScreenScreenshotProvider");

    char buf[160];
    snprintf(buf, sizeof(buf), "ctor: gsri=%p provider=%s",
             (void *)g_getScreenRenderingImage, g_screenshotProviderClass ? "yes" : "no");
    diagWrite(buf);

    // 直接启动服务线程（pthread_create 非阻塞，无需 block/dispatch）
    startServers();
    diagWrite("ctor: done");
}
