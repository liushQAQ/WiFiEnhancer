include $(THEOS)/makefiles/common.mk

TWEAK_NAME = SVPFix

SVPFix_FILES = Tweak.xm
SVPFix_FRAMEWORKS = Foundation
SVPFix_CFLAGS = -fobjc-arc
# 崩溃设备 iPhone15,3 是 arm64e；theos 默认会编 armv7，显式钉死双架构
SVPFix_ARCHS = arm64 arm64e
# rootless 下 substrate 兼容层由 ElleKit 提供（与 WiFiEnhancer hook 同一套）
SVPFix_LIBRARIES = substrate

include $(THEOS_MAKE_PATH)/tweak.mk
