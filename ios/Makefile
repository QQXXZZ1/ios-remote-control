# Theos rootless tweak for iOS 16 (Dopamine)
TARGET := iphone:clang:16.5:15.0
# A15 芯片上 SpringBoard 是 arm64e 进程，只接受 arm64e dylib。
ARCHS := arm64 arm64e
# 注入 SpringBoard：截图 Provider + VideoToolbox 编码 + TCP 推流。
# （backboardd 沙盒禁 socket；IOMobileFramebuffer 被 PPL 保护，均不可用）
INSTALL_TARGET_PROCESSES := SpringBoard

# rootless：Dopamine 使用 rootless 布局，产物安装到 /var/jb
THEOS_PACKAGE_SCHEME := rootless

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = iOSRemote

iOSRemote_FILES = Tweak.xm
iOSRemote_CFLAGS = -fobjc-arc -fobjc-arc-exceptions
iOSRemote_FRAMEWORKS = UIKit CoreGraphics VideoToolbox CoreVideo CoreMedia ImageIO
# 允许未定义的私有符号，运行时由 dlsym/objc_getClass 解析
iOSRemote_LDFLAGS = -Wl,-undefined,dynamic_lookup

include $(THEOS_MAKE_PATH)/tweak.mk
