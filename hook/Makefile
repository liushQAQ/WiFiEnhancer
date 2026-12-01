include $(THEOS)/makefiles/common.mk

TWEAK_NAME = WiFiEnhancer

WiFiEnhancer_FILES = WiFiEnhancer.xm $(wildcard ../autoswitch/*.m)
WiFiEnhancer_FRAMEWORKS = UIKit Security Foundation CoreFoundation CoreImage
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
# 签名必须带上 wifi.manager-access，否则 WiFiManagerClientCreate 返回 NULL，扫描/关联全废。
# 走 theos 原生的 CODESIGN_FLAGS：它在「Signing wifienhancer…」那一步生效，
# 比 after-stage 钩子可靠（聚合工程里子工程的 after-stage 不一定被触发，v2.0.0 实测漏签）。
wifienhancer_CODESIGN_FLAGS = -S$(or $(THEOS_PROJECT_DIR),..)/wifienhancer.entitlements

include $(THEOS_MAKE_PATH)/tool.mk

# 兜底：万一某个 theos 版本不吃 CODESIGN_FLAGS，这里再补一次（ldid 幂等，重复签无害）。
after-stage::
	@if [ -f "$(THEOS_STAGING_DIR)/usr/bin/wifienhancer" ]; then \
		ldid -S$(or $(THEOS_PROJECT_DIR),..)/wifienhancer.entitlements "$(THEOS_STAGING_DIR)/usr/bin/wifienhancer" && \
		echo "==> 兜底重新签名 wifienhancer (entitlements)"; \
	else \
		echo "==> 兜底签名跳过：staging 里还没有 wifienhancer"; \
	fi
