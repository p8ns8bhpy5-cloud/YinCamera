include ../AxsYinCameraBuild.mk
include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = AxsYinCameraPrefs
AxsYinCameraPrefs_FILES = $(wildcard *.m)
AxsYinCameraPrefs_CFLAGS = -fobjc-arc -I../Sources -I../Headers -Wno-unused-variable -Wno-unused-function -Wno-unused-const-variable
AxsYinCameraPrefs_FRAMEWORKS = UIKit Foundation CoreFoundation
AxsYinCameraPrefs_PRIVATE_FRAMEWORKS = Preferences
AxsYinCameraPrefs_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS_MAKE_PATH)/bundle.mk
