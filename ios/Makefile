# Theos rootless tweak for iOS 16 (Dopamine)
TARGET := iphone:clang:16.5:15.0
ARCHS := arm64 arm64e
INSTALL_TARGET_PROCESSES := SpringBoard

# rootless：Dopamine 使用 rootless 布局，产物安装到 /var/jb
THEOS_PACKAGE_SCHEME := rootless

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = iOSRemote

iOSRemote_FILES = Tweak.xm
iOSRemote_CFLAGS = -fobjc-arc -fobjc-arc-exceptions
iOSRemote_FRAMEWORKS = UIKit CoreGraphics VideoToolbox CoreVideo CoreMedia ImageIO
# 允许未定义的私有符号（getScreenRenderingImage 等），运行时由 dyld 解析
iOSRemote_LDFLAGS = -Wl,-undefined,dynamic_lookup

include $(THEOS_MAKE_PATH)/tweak.mk
