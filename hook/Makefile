include $(THEOS)/makefiles/common.mk

TWEAK_NAME = WiFiEnhancer

WiFiEnhancer_FILES = WiFiEnhancer.xm $(wildcard ../autoswitch/*.m)
WiFiEnhancer_FRAMEWORKS = UIKit Security Foundation CoreFoundation
# Preferences 只为拿 PSListController/PSSpecifier 头（APNetworksController 的父类），
# 运行时该框架在设置进程里本来就已加载。
WiFiEnhancer_PRIVATE_FRAMEWORKS = MobileWiFi Preferences
WiFiEnhancer_CFLAGS = -fobjc-arc -I../autoswitch -I../autoswitch/Headers
# 原版写死 CydiaSubstrate 框架，rootless 下由 substrate 兼容层（ElleKit）提供
WiFiEnhancer_LIBRARIES = substrate

include $(THEOS_MAKE_PATH)/tweak.mk

# 自动择优切换的执行体：包内自带的独立 root 进程，不是另外再装一个插件。
# SpringBoard 进程内直接关联 WiFi 会 respring（老工程三次实证），所以决策留在 dylib，
# 真正 join 由本工具执行——直接链 MobileWiFi，持 com.apple.wifi.manager-access
# （见 ../wifienhancer.entitlements）。
TOOL_NAME = wifienhancer
wifienhancer_FILES = ../helper/main.m
wifienhancer_CFLAGS = -fobjc-arc
wifienhancer_FRAMEWORKS = Foundation CoreFoundation
wifienhancer_PRIVATE_FRAMEWORKS = MobileWiFi
# 只编 arm64：arm64e slice 在 MIG 关联回调里踩 PAC 鉴权失败（老工程 .ips 实证）
wifienhancer_ARCHS = arm64

include $(THEOS_MAKE_PATH)/tool.mk

# theos 不会自动发现 .entitlements，必须在 stage 后显式 ldid 签进去，
# 否则 WiFiManagerClientCreate 返回 NULL，扫描/关联全废。
after-stage::
	$(ECHO_NOTHING)ldid -S../wifienhancer.entitlements "$(THEOS_STAGING_DIR)/usr/bin/wifienhancer"$(ECHO_END)
