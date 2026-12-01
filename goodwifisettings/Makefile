include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = GoodWiFiSettings

GoodWiFiSettings_FILES = GoodWiFiSettingsController.mm
GoodWiFiSettings_INSTALL_PATH = /Library/PreferenceBundles
# iOS 16 已移除 Twitter.framework；面板不再用 Social/Twitter 分享，只留实际依赖
GoodWiFiSettings_FRAMEWORKS = UIKit QuartzCore CoreGraphics MessageUI
GoodWiFiSettings_PRIVATE_FRAMEWORKS = Preferences
GoodWiFiSettings_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/bundle.mk
