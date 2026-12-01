include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = WiFiEnhancer

WiFiEnhancer_FILES = WiFiEnhancerSettingsController.mm
WiFiEnhancer_INSTALL_PATH = /Library/PreferenceBundles
# iOS 16 已移除 Twitter.framework；面板不再用 Social/Twitter 分享，只留实际依赖
WiFiEnhancer_FRAMEWORKS = UIKit QuartzCore CoreGraphics MessageUI
WiFiEnhancer_PRIVATE_FRAMEWORKS = Preferences
WiFiEnhancer_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/bundle.mk
