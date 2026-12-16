export THEOS_PACKAGE_SCHEME = rootless
TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e
INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = Palets
# Оконный менеджер вынесен в отдельный модуль, Tweak.x остаётся тонким
Palets_FILES = Tweak.x PLWindowManager.m
Palets_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
Palets_FRAMEWORKS = UIKit CoreMotion

include $(THEOS_MAKE_PATH)/tweak.mk
SUBPROJECTS += paletsprefs
include $(THEOS_MAKE_PATH)/aggregate.mk
