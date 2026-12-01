include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = WiFiEnhancer

# 面板进程不依赖 tweak dylib：日志、配置读取、崩溃采集直接共用同一份源码编进来
# （与老工程 v5.4.3 同一做法：面板本体自带实现，不赌宿主进程里有没有这个类）。
WiFiEnhancer_FILES = $(wildcard *.mm) $(wildcard *.m) \
	../autoswitch/WiFiEnhancerConfig.m \
	../autoswitch/WiFiEnhancerLog.m \
	../autoswitch/WiFiEnhancerCrashCollector.m \
	../autoswitch/WiFiEnhancerQR.m
WiFiEnhancer_INSTALL_PATH = /Library/PreferenceBundles
# iOS 16 已移除 Twitter.framework；面板不再用 Social/Twitter 分享，只留实际依赖
# CoreImage：二维码生成（CIQRCodeGenerator）
WiFiEnhancer_FRAMEWORKS = UIKit QuartzCore CoreGraphics MessageUI CoreImage
WiFiEnhancer_PRIVATE_FRAMEWORKS = Preferences
WiFiEnhancer_CFLAGS = -fobjc-arc -I../autoswitch -I../autoswitch/Headers

include $(THEOS_MAKE_PATH)/bundle.mk
