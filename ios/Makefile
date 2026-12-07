# Theos rootless tweak for iOS 16 (Dopamine)
TARGET := iphone:clang:16.5:15.0
# A15 芯片上 backboardd 是 arm64e 进程，只接受 arm64e dylib。
ARCHS := arm64 arm64e
# 注入 backboardd（图形后台服务，拥有 framebuffer-read entitlement），
# 屏幕采集 + 触摸注入都在此进程。SpringBoard 无 framebuffer 权限，截图 Provider 不稳定。
INSTALL_TARGET_PROCESSES := backboardd

# rootless：Dopamine 使用 rootless 布局，产物安装到 /var/jb
THEOS_PACKAGE_SCHEME := rootless

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = iOSRemote

iOSRemote_FILES = Tweak.xm
iOSRemote_CFLAGS = -fobjc-arc -fobjc-arc-exceptions
iOSRemote_FRAMEWORKS = UIKit CoreGraphics VideoToolbox CoreVideo CoreMedia ImageIO IOSurface IOKit
# 允许未定义的私有符号（IOMobileFramebuffer 等），运行时由 dlsym 解析
iOSRemote_LDFLAGS = -Wl,-undefined,dynamic_lookup

include $(THEOS_MAKE_PATH)/tweak.mk
