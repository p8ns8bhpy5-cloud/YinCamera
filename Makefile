DEBUG = 0
FINALPACKAGE = 1

ARCHS = arm64 arm64e

# 与 PreferenceBundle 共享 SDK / 部署目标
include AxsYinCameraBuild.mk
include $(THEOS)/makefiles/common.mk

TWEAK_NAME = AxsYinCamera
AxsYinCamera_FILES = $(wildcard Hooks/*.xm Sources/*.m)
AxsYinCamera_CFLAGS = -fobjc-arc -I./Headers -I./Sources
AxsYinCamera_FRAMEWORKS = UIKit Foundation CoreFoundation AVFoundation AVFAudio AudioToolbox CoreMedia CoreGraphics QuartzCore Photos CoreLocation

# NathanLR + ElleKit 进程内只有 libellekit，没有 CydiaSubstrate.framework。
# 全部使用运行时 method_setImplementation（不引用 MSHookMessageEx），因此不链接
# CydiaSubstrate；-undefined dynamic_lookup 让个别系统私有符号在运行时解析。
AxsYinCamera_LDFLAGS = -undefined dynamic_lookup

# 真机硬约束：tweak 必须安装到 /var/jb/usr/lib/TweakInject（NathanLR + ElleKit 只扫描该目录）。
# rootless 下 Theos 会把该路径拼到 THEOS_PACKAGE_INSTALL_PREFIX(/var/jb) 之后，
# 最终 deb 内即为 var/jb/usr/lib/TweakInject/AxsYinCamera.dylib（同名 filter plist 一并拷入）。
AxsYinCamera_INSTALL_PATH = /usr/lib/TweakInject

include $(THEOS_MAKE_PATH)/tweak.mk

# 第一步只保留设置面板；控制中心模块（CC）暂不做，避免依赖 com.opa334.ccsupport。
SUBPROJECTS += AxsYinCameraPrefs
include $(THEOS_MAKE_PATH)/aggregate.mk
