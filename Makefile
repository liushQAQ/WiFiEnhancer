DEBUG ?= 0
FINALPACKAGE ?= 1

# iOS 16  Dopamine 越狱 = rootless 环境，只需 arm64 + arm64e
ARCHS = arm64 arm64e
TARGET = iphone:clang:16.5:15.0

include $(THEOS)/makefiles/common.mk

SUBPROJECTS += goodwifihook
SUBPROJECTS += goodwifisettings

include $(THEOS_MAKE_PATH)/aggregate.mk
