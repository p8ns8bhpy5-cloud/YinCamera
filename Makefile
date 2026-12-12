DEBUG = 0
FINALPACKAGE = 1

ARCHS = arm64 arm64e

# 与 PreferenceBundle 共享 SDK / 部署目标
include AxsYinCameraBuild.mk
include $(THEOS)/makefiles/common.mk

TWEAK_NAME = AxsYinCamera
AxsYinCamera_FILES = $(wildcard Hooks/*.xm Sources/*.m)
# -Wno-unused-*：迭代中的插件保留了若干备用方法/诊断变量，未使用不影响运行，
# 避免 Theos 默认 -Werror 把“未使用变量/函数”提升为编译失败。
AxsYinCamera_CFLAGS = -fobjc-arc -I./Headers -I./Sources -Wno-unused-variable -Wno-unused-function -Wno-unused-const-variable -Wno-unused-parameter -Wno-deprecated-declarations
AxsYinCamera_FRAMEWORKS = UIKit Foundation CoreFoundation AVFoundation AVFAudio AudioToolbox CoreHaptics CoreMedia CoreGraphics QuartzCore Photos CoreLocation

# NathanLR + ElleKit 进程内只有 libellekit，没有 CydiaSubstrate.framework。
# 全部使用运行时 method_setImplementation（不引用 MSHookMessageEx），因此不链接
# CydiaSubstrate；-undefined dynamic_lookup 让个别系统私有符号在运行时解析。
AxsYinCamera_LDFLAGS = -undefined dynamic_lookup

# 打包路径（v5.3 关键修正）：不设置 INSTALL_PATH，使用 roothide/theos 在 rootless
# scheme 下的默认目录 var/jb/Library/MobileSubstrate/DynamicLibraries/。
# 这与同机已验证可用的 K2gecamen / SneakyCam / AxsStealthCam(v22) 完全一致——
# NathanLR v2 的守护进程（mediaserverd/cameracaptured）注入走该传统 Substrate 目录；
# 若改回 /usr/lib/TweakInject，守护进程不会被注入（日志无 [MS]/[CAP] 行），后台相机失败。
# 同名 filter plist 由 Theos 自动拷到 dylib 同目录。

include $(THEOS_MAKE_PATH)/tweak.mk

# 第一步只保留设置面板；控制中心模块（CC）暂不做，避免依赖 com.opa334.ccsupport。
SUBPROJECTS += AxsYinCameraPrefs
include $(THEOS_MAKE_PATH)/aggregate.mk
