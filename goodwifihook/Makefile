include $(THEOS)/makefiles/common.mk

TWEAK_NAME = GoodWiFi

GoodWiFi_FILES = GoodWiFi.xm
GoodWiFi_FRAMEWORKS = UIKit Security
# Preferences 只为拿 PSListController/PSSpecifier 头（APNetworksController 的父类），
# 运行时该框架在设置进程里本来就已加载。
GoodWiFi_PRIVATE_FRAMEWORKS = MobileWiFi Preferences
GoodWiFi_CFLAGS = -fobjc-arc
# 原版写死 CydiaSubstrate 框架，rootless 下由 substrate 兼容层（ElleKit）提供
GoodWiFi_LIBRARIES = substrate

include $(THEOS_MAKE_PATH)/tweak.mk
