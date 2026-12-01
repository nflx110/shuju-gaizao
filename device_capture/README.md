# 全端截图录屏

用于 Mac 的 USB 真机采集工具。连接设备、选择设备，即可截图、开始录屏、结束并保存或打开最新文件。输出位于桌面的 `DeviceCaptures`，文件名带平台和时间。

## 构建

需要 macOS 13 或更新版本以及 Xcode Command Line Tools。构建输出与当前 Mac 架构一致。

```sh
cd device_capture
bash build.sh
open dist/DeviceCapture.app
```

也可以用 `bash build.sh /path/to/output` 指定输出目录。

## 设备连接

| 平台 | 准备工作 | 采集方式 |
| --- | --- | --- |
| Android | 安装 Android Platform Tools，解锁并允许 USB 调试 | 通过 `adb` 截图、录屏和导出 |
| 鸿蒙 | 安装 DevEco Studio 或独立 `hdc`，解锁并允许 USB 调试 | 通过 `hdc` 截图，调用系统录屏并导出 |
| iOS / iPadOS | 解锁，连接 USB，信任 Mac，首次使用点「iOS 采集授权」 | 通过 macOS 的 USB 屏幕源采集。也可打开 QuickTime 用作备用 |

设备可同时连接，通过下拉框选择。工具一次处理一个录屏任务。Android 的系统录屏默认约三分钟后自动停止，之后仍可点「结束并保存」导出。录屏已停止但导出失败时，可以点「重新保存录屏」。

## 验证范围

鸿蒙 Pad 已实机验证截图与录屏保存。Android 已验证模拟的设备识别、截图、停录和导出流程。Android 与 iOS 的真机采集仍待验证。
