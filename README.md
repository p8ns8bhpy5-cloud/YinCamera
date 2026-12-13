# 摄隐 YinCamera（com.axs.yincamera）

iOS 16 / iOS 17 越狱隐私相机插件：后台录像、音量键手势、自定义振动、状态栏绿点/橙点隐藏、
相册/文件夹二选一保存、Filza 一键直达录像目录。

- 适用环境（同一 deb，rootless + ElleKit，安装路径 `/var/jb/Library/MobileSubstrate/DynamicLibraries/`）：
  - iOS 17.0 / NathanLR 越狱（iPhone 13 刘海屏，已真机验证）；
  - iOS 16.x / 多巴胺 Dopamine 越狱（iOS 16.0–16.6.1，按设备芯片有版本矩阵限制，见下）。
- 最新版本：**5.10.13**（兼容 iOS16 Dopamine：iOS16 后台保活改由 `FigCaptureClientSessionMonitorClient.hasBackgroundCameraAccess` 承担，新增 dyld 事件驱动补扫；延续 5.10.12 的系统相机绿点门控修复。CI 构建号见 Releases）
- Dopamine 设备矩阵提醒：A12+ 不支持 iOS 16.6–16.6.1；A15–A16/M2（含 iPhone 13）不支持 iOS 16.5.1–16.6，iPhone 13 用 Dopamine 需 iOS 16.0–16.5。Dopamine 需在 Sileo 先装 ElleKit 与 PreferenceLoader。
- 偏好域：`com.axs.yincamera`
- 录像目录：`/var/mobile/Media/Camera`
- 偏好 plist：`/var/mobile/Library/Preferences/com.axs.yincamera.plist`
- 状态文件：`/var/mobile/Library/YinCamera.state.plist`（双进程 owner 互斥）

## 构建

使用 Theos（rootless，`THEOS_PACKAGE_SCHEME=rootless`），在工程根目录：

```sh
make package FINALPACKAGE=1
```

或直接推送到 GitHub，由 `.github/workflows/build.yml` 自动构建并上传 artifact。
产物为 `com.axs.yincamera_<version>-<run>_iphoneos-arm64.deb`。

## 安装路径（rootless 硬约束，勿改回 TweakInject）

- Tweak dylib + filter：`/var/jb/Library/MobileSubstrate/DynamicLibraries/`
  （`AxsYinCamera.dylib` / `AxsYinCamera.plist`）
- 设置面板：`/var/jb/Library/PreferenceBundles/AxsYinCameraPrefs.bundle/`
- PreferenceLoader 入口：`/var/jb/Library/PreferenceLoader/Preferences/AxsYinCameraPrefs.plist`

> 本机为 NathanLR + ElleKit，进程内只有 libellekit：**不要强链接 CydiaSubstrate**，
> 保持 `-undefined dynamic_lookup` + 纯 runtime `method_setImplementation` /
> `class_addMethod`。改回 `/var/jb/usr/lib/TweakInject` 会导致 mediaserverd /
> cameracaptured 零注入。

## 目录结构

```
Makefile / control / tweak.json        Theos 工程与包元数据
Hooks/AxsYinCameraMain.xm             %ctor 注入入口（按进程决定延迟）
Sources/
  AxsYinCameraRecorder.*              录像引擎（AVCaptureSession/MovieFileOutput、
                                       分段、中断续录、合并、相册/文件夹保存）
  AxsYinCameraGestureHandler.*        音量键长按/双击手势、按住检测、KVC 兜底
  AxsYinCameraController.*             音量键 hook 与手势分发
  AxsYinCameraDaemonHook.*             mediaserverd/cameracaptured/replayd 保活 hook
  AxsYinCameraIndicatorHook.*         状态栏绿点/橙点隐藏（被动 hook + 延迟补应用）
  AxsYinCameraAudioHook.*             振动底层（dlsym 直调）
  AxsYinCameraConfig.* / Preferences.*  偏好读取与默认值
  AxsYinCameraTrace.h                  进程判定（日志系统已在 5.10.10 移除）
AxsYinCameraPrefs/                     PreferenceLoader 设置面板（含自定义滑条 cell）
  Resources/AxsYinCameraRoot.plist     面板结构（3 组 17 项）
  AxsYinCameraRootListController.m     面板逻辑、选择器、Filza 直达、行联动显隐
scripts/postinst                      安装后脚本（不主动 killall SpringBoard）
```

## 保存行为（5.10.11 起二选一）

- `saveToPhotos = NO`（默认）：仅落盘 `/var/mobile/Media/Camera`，Filza 可见，
  面板显示「在 Filza 中打开录像文件夹」。
- `saveToPhotos = YES`：存入系统相册，相册写入成功后删除本次录像在 Camera 下的
  全部产物（单段主文件 / 多段碎片 / 合并临时文件），文件夹最终为空，面板隐藏 Filza 入口。
  相册保存失败或未授权时保留文件夹文件兜底，避免丢视频。

## iOS16 Dopamine 真机诊断（可选，默认关闭）

Dopamine 上 `mediaserverd` / `cameracaptured` 等守护进程是否被注入、iOS16 的
`FigCaptureClientSessionMonitorClient.hasBackgroundCameraAccess` 是否命中，是 iOS16
后台/锁屏保活的关键。DaemonHook 内置**默认关闭**的诊断日志（不写文件、不影响行为）：

1. 用 Filza 打开 `/var/mobile/Library/Preferences/com.axs.yincamera.plist`，新增布尔键
   `daemonDebug = true`（或用 `plutil -replace daemonDebug -bool YES <plist>`）。
2. 注销/重启 SpringBoard 后，守护进程会在下次 rescan（最多 30s 或相机框架加载时）刷新开关；
   若要看到进程启动瞬间的 `install 开始` 日志，可在终端执行 `killall mediaserverd`
   （系统会自动拉起）后再操作一次相机。
3. 用 Mac 控制台（Console.app，选设备，搜索 `YinCameraDaemon`）或终端
   `log stream --predicate 'eventMessage CONTAINS "YinCameraDaemon"'` 查看。
4. 关键行含义：
   - `install 开始 pid=… proc=mediaserverd`：**守护进程注入成功**（若只有 SpringBoard 行、
     没有 mediaserverd/cameracaptured 行，说明 Dopamine 未注入该守护进程，需检查越狱注入设置）。
   - `hook 安装 …FigCaptureClientSessionMonitorClient|hasBackgroundCameraAccess|i`：iOS16 核心 hook 已挂上。
   - `rescan 完成：FigCapture 类 N 个，累计已挂 hook M 个`：N=0 说明 CMCapture 类尚未加载/未注入。
   - `client 决策 enabled=1 kind=0/1/2 class=…`：kind 0=插件采集端(Ours)、1=明确其它 App(Other)、
     2=未知(Unknown)；系统相机应稳定为 kind=1 并透传，这是绿点不残留的保证。
5. 排查完把 `daemonDebug` 改回 `false`（或删除该键）即可。

## 备注

- 主日志文件 `YinCamera.log` 已于 5.10.10 移除；5.10.13 起 DaemonHook 另设默认关闭的
  `daemonDebug` 系统日志（见上节，走 NSLog/统一日志，不落地文件）。
- 真机踩坑换来的稳定性兜底（手势按住检测、录像降级矩阵、6s 超时、孤儿 owner 接管、
  中断分段续录、合并失败降级、绿点延迟补应用等）均保留，改动前请先通读对应注释。
