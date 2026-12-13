TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = PaletsPrefs

PaletsPrefs_FILES = EPRootListController.m
PaletsPrefs_FRAMEWORKS = UIKit
PaletsPrefs_LDFLAGS = -undefined dynamic_lookup
PaletsPrefs_INSTALL_PATH = /Library/PreferenceBundles
PaletsPrefs_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/bundle.mk
