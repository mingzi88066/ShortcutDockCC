FINALPACKAGE = 1
THEOS_PACKAGE_SCHEME = rootless
TARGET = iphone:clang:latest:15.0
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = ShortcutDockCC

ShortcutDockCC_FILES = ShortcutDockCC.m
ShortcutDockCC_CFLAGS = -fobjc-arc
ShortcutDockCC_FRAMEWORKS = Foundation UIKit
ShortcutDockCC_LIBRARIES = sqlite3
ShortcutDockCC_LDFLAGS = -Wl,-undefined,dynamic_lookup -lsqlite3
ShortcutDockCC_INSTALL_PATH = /Library/ControlCenter/Bundles
ShortcutDockCC_RESOURCE_DIRS = ShortcutDockCC/Resources

include $(THEOS_MAKE_PATH)/bundle.mk
