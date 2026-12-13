TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e
include $(THEOS)/makefiles/common.mk
BUNDLE_NAME = EdgePanelPrefs
EdgePanelPrefs_FILES = EPRootListController.m
EdgePanelPrefs_FRAMEWORKS = UIKit
EdgePanelPrefs_LDFLAGS = -Wl,-undefined,dynamic_lookup
EdgePanelPrefs_INSTALL_PATH = /Library/PreferenceBundles
EdgePanelPrefs_CFLAGS = -fobjc-arc
include $(THEOS_MAKE_PATH)/bundle.mk
