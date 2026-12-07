// iOSRemote — 阶段一：单向投屏（屏幕采集 → H.264 编码 → TCP 推流）
//
// 注入进程：backboardd（rootless，Dopamine / ElleKit）
// 采集方式：IOMobileFramebuffer + IOSurface 直读硬件 framebuffer。
//   backboardd 是图形后台服务，拥有 com.apple.private.graphics.framebuffer-read
//   entitlement，可直接读主屏 framebuffer；SpringBoard 无此权限，其截图 Provider
//   在正式加载下不稳定（实测 0 IDR 且导致 SpringBoard 被系统终止）。

#import <UIKit/UIKit.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>
#import <IOKit/IOKitLib.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <pthread.h>
#import <string.h>
#import <dlfcn.h>
#import <stdio.h>
#import <errno.h>

// IOSurface：SDK 缺 IOSurface.h（半私有框架），手动声明类型与函数。
// 函数符号由 IOSurface.framework 提供（Makefile 已链接）。
typedef struct __IOSurface *IOSurfaceRef;
size_t IOSurfaceGetWidth(IOSurfaceRef buffer);
size_t IOSurfaceGetHeight(IOSurfaceRef buffer);
size_t IOSurfaceGetBytesPerRow(IOSurfaceRef buffer);
uint32_t IOSurfaceGetPixelFormat(IOSurfaceRef buffer);
void *IOSurfaceGetBaseAddress(IOSurfaceRef buffer);
uint32_t IOSurfaceGetID(IOSurfaceRef buffer);

// 私有 API：IOMobileFramebuffer（运行时 dlsym 解析，避免 dlopen 符号缺失被拒载）
typedef struct __IOMobileFramebuffer *IOMobileFramebufferConnection;
typedef kern_return_t IOMobileFramebufferReturn;

// MARK: - 全局状态

static void *g_iomfbHandle = NULL;
static IOMobileFramebufferConnection g_fbConn = NULL;
static IOSurfaceRef g_fbSurface = NULL;

static VTCompressionSessionRef g_vtSession = NULL;
static int g_videoServerFd = -1;
static int g_videoClientFd = -1;
static volatile int g_running = 1;
static NSData *g_sps = nil;
static NSData *g_pps = nil;
static int64_t g_frameIdx = 0;

// 诊断日志前向声明（定义在文件末尾）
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

// MARK: - framebuffer 采集（IOMobileFramebuffer + IOSurface）

static int initFramebuffer(void) {
    if (g_fbSurface) return 0;

    g_iomfbHandle = dlopen(
        "/System/Library/PrivateFrameworks/IOMobileFramebuffer.framework/IOMobileFramebuffer",
        RTLD_LAZY);
    if (!g_iomfbHandle) {
        diagWrite("fb: dlopen IOMobileFramebuffer failed");
        return -1;
    }

    IOMobileFramebufferReturn (*GetMainDisplay)(IOMobileFramebufferConnection *) =
        (IOMobileFramebufferReturn (*)(IOMobileFramebufferConnection *))
            dlsym(g_iomfbHandle, "IOMobileFramebufferGetMainDisplay");
    IOMobileFramebufferReturn (*GetLayerDefaultSurface)(IOMobileFramebufferConnection, int, IOSurfaceRef *) =
        (IOMobileFramebufferReturn (*)(IOMobileFramebufferConnection, int, IOSurfaceRef *))
            dlsym(g_iomfbHandle, "IOMobileFramebufferGetLayerDefaultSurface");

    if (!GetMainDisplay || !GetLayerDefaultSurface) {
        diagWrite("fb: dlsym GetMainDisplay/GetLayerDefaultSurface failed");
        return -2;
    }

    IOMobileFramebufferReturn r = GetMainDisplay(&g_fbConn);
    if (r != 0 || !g_fbConn) {
        char buf[96];
        snprintf(buf, sizeof(buf), "fb: GetMainDisplay=%x", (unsigned)r);
        diagWrite(buf);
        return -3;
    }

    r = GetLayerDefaultSurface(g_fbConn, 0, &g_fbSurface);
    if (r != 0 || !g_fbSurface) {
        char buf[96];
        snprintf(buf, sizeof(buf), "fb: GetLayerDefaultSurface=%x", (unsigned)r);
        diagWrite(buf);
        return -4;
    }

    char buf[192];
    snprintf(buf, sizeof(buf), "fb: OK %zux%zu bpr=%zu fmt=0x%x id=%u",
             IOSurfaceGetWidth(g_fbSurface), IOSurfaceGetHeight(g_fbSurface),
             IOSurfaceGetBytesPerRow(g_fbSurface), IOSurfaceGetPixelFormat(g_fbSurface),
             IOSurfaceGetID(g_fbSurface));
    diagWrite(buf);
    return 0;
}

static CVPixelBufferRef captureScreen(void) {
    if (!g_fbSurface && initFramebuffer() != 0) return NULL;

    // 直接引用 framebuffer 的 IOSurface，避免逐帧 memcpy（framebuffer 为持久 surface）
    CVPixelBufferRef pb = NULL;
    CVReturn r = CVPixelBufferCreateWithIOSurface(NULL, g_fbSurface, NULL, &pb);
    if (r != kCVReturnSuccess || !pb) {
        // 降级：手动按 BGRA 封装 base address
        uint32_t w = IOSurfaceGetWidth(g_fbSurface);
        uint32_t h = IOSurfaceGetHeight(g_fbSurface);
        void *base = IOSurfaceGetBaseAddress(g_fbSurface);
        size_t bpr = IOSurfaceGetBytesPerRow(g_fbSurface);
        if (!base) return NULL;
        CVPixelBufferCreateWithBytes(NULL, w, h, kCVPixelFormatType_32BGRA,
                                     base, bpr, NULL, NULL, NULL, &pb);
    }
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
    // 延迟启动：backboardd 启动早期 framebuffer 尚未完全就绪，等待数秒
    sleep(5);

    // 先测 framebuffer 读取权限（不依赖 socket，backboardd 沙盒禁 socket 也能测到）
    {
        int fbr = initFramebuffer();
        char buf[64];
        snprintf(buf, sizeof(buf), "fb: initFramebuffer result=%d", fbr);
        diagWrite(buf);
    }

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
        while (g_running && g_videoClientFd == client) {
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

// 诊断日志：纯 C 写文件，避免 ObjC/block 在 arm64e 下可能的 PAC 崩溃。
// backboardd 沙盒限制写路径，故同时尝试多个候选路径，哪个能写算哪个。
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
    diagWrite("ctor: start (backboardd)");
    startServers();
    diagWrite("ctor: done");
}
