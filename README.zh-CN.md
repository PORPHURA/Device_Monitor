<p align="center">
  <img src="docs/images/app-icon.png" width="104" height="104" alt="Device Monitor 应用图标">
</p>
<h1 align="center">Device Monitor</h1>

[English](README.md) · 简体中文

**Device Monitor 是一款面向 iOS 和 iPadOS 的实时性能监看工具，交互思路类似 Activity Monitor。** 你可以查看整机负载，找出占用资源的 App 和进程，也可以把常用指标放进画中画，在使用其他 App 时继续查看。

**版本** · v0.6.1（build 38）

[在 YouTube 观看 60 秒实机演示](https://youtu.be/ZQoblWhUaJM) · 内嵌英文字幕

<p align="center">
  <a href="docs/images/live-overview.jpg"><img src="docs/images/live-overview.jpg" width="48%" alt="iPad 实机概览，显示 CPU、GPU、内存、存储、网络和电池"></a>
  <a href="docs/images/gpu-details.jpg"><img src="docs/images/gpu-details.jpg" width="48%" alt="iPad 实机 GPU 详情，显示共享图形内存趋势和帧率"></a>
</p>

*实机截图 · 实时概览与 GPU 详情。视频使用较早的版本录制，当前版本新增 0.1 秒和 0.5 秒采样档位。*

## 主要功能

- **概览与资源详情**提供实时读数、指标明细和最近 60 秒的趋势。
- **进程**支持按 App 聚合或逐进程浏览。可按 CPU、内存、磁盘、网络、CPU 时间和能耗影响排序，点进单个进程可查看趋势与累计计数。CPU 利用率可按单核或整机总算力归一化显示。
- **画中画**可显示 1 至 6 项指标，允许自选内容并拖动排序。
- **采样设置**提供 **0.1、0.5、1、2、3、4、5 秒**七档，画中画跟随该设置刷新。各项读数的实际更新频率也取决于数据来源。排查问题时，可以手动采集并导出 **60 秒诊断日志**。

## 可读取的指标

| 资源 | 指标 | 获取条件 |
| --- | --- | --- |
| **CPU** | 整机和逐核利用率、核心数量，以及系统提供拓扑时的 P/E/S 核心类型。 | 本地读取 |
| **GPU 与显示** | 整机 GPU、Renderer 和 Tiler 利用率、共享图形内存占用、帧率（FPS）、屏幕最高刷新率（Hz）。 | GPU 数据和帧率来自配对诊断，屏幕最高刷新率在本地读取。 |
| **内存** | 已用与总物理内存、线驻留内存、压缩内存占用。 | 本地读取 |
| **存储** | 卷总容量与可用容量、整机读写速率（MB/s）。 | 容量在本地读取，速率优先使用本地计数，必要时回退到配对诊断。 |
| **网络** | 上下行速率（MB/s）、当前连接类型、IPv4 和 IPv6 路由支持情况。 | 本地读取 |
| **电池** | 电量、充电状态和低电量模式。扩展读数包括净充放电功率、温度、电压、电流、设计容量、满充容量、剩余容量、健康度估算和循环次数。 | 基础状态在本地读取。扩展读数取决于配对诊断和硬件支持。 |
| **系统热状态** | 设备当前的系统热状态级别。 | 本地读取 |
| **App 与进程** | CPU 利用率、累计 CPU 时间、内存占用和驻留内存、磁盘读写、网络速率和累计流量、唤醒次数、线程数、PID、进程唯一 ID、已运行时间和能耗影响。 | 使用配对诊断。网络和能耗数据由相应服务针对选定进程提供。 |

能耗影响是无单位的诊断评分，电池功率以瓦为单位。具体读数以设备和系统实际提供的数据为准。

## 实现原理

1. **本机采样。** 原生 UIKit 应用使用 Mach 计数器读取 CPU 和内存，用卷信息和可用的 IOKit 计数器读取存储，用网络接口计数器和 Network 框架读取网络状态。基础电池状态和热状态由系统接口提供。磁盘和网络速率用相邻样本的累计字节差除以时间差得出。[本机采样实现](Telemetry.m)
2. **设备端配对诊断。** App 配对后通过本地隧道连接同一台设备上的开发服务。基于 `idevice` 的 Rust 层从 Instruments Graphics 读取 GPU 利用率和图形内存，优先用 Core Animation 帧事件估算 FPS，缺少事件时使用 Graphics 返回的帧率。Sysmontap 提供进程样本和备用磁盘计数，按 PID 查询的调试仪表补充网络与能耗，Diagnostics Relay 提供扩展电池数据。[连接与采样会话](LocalDevice.m) · [诊断实现](monitor_extras.rs)
3. **趋势图与画中画。** App 合并带时间戳的读数，供概览、资源详情和进程页面绘图。画中画将所选指标绘制为视频帧并交给 AVKit，显示的文字或数值变化时才重新绘制，更新节奏跟随采样设置。[仪表盘](Dashboard.m) · [画中画](MonitorPiP.m)

## 设备要求与安装

- **当前 IPA** · v0.6.1 打包给 arm64 iPad，声明的最低部署目标为 **iPadOS 17.0**。现有实机测试环境为 **iPadOS 27 + LiveContainer**。iPhone 属于项目的 iOS 目标范围，iPhone 版 IPA 和实机验证仍待完成。
- **安装** · 按下文步骤编译 IPA，再导入 [LiveContainer](https://github.com/LiveContainer/LiveContainer)。更新时继续使用同一个 LiveContainer 数据容器，以保留设置和本机配对记录。
- **配对诊断** · GPU 利用率、进程采样和部分详细读数需要开发者模式、可用的 [LocalDevVPN](https://github.com/jkcoxson/LocalDevVPN) 本地隧道，以及对应这台 iPad 的配对记录。CPU、内存、电量等基础本地指标可在未配对时使用。

LocalDevVPN 的维护者已说明该 App 从 App Store 下架。曾经下载过的用户可以查看 App Store 的已购记录，其他安装方式见 [LocalDevVPN 项目说明](https://github.com/jkcoxson/LocalDevVPN)。

### 开启配对诊断

1. 在 iPad 上打开 **设置 → 隐私与安全性 → 开发者模式**。
2. 打开 Device Monitor 的 **设置 → 前置条件**，点击「在此 iPad 上配对」并完成系统配对，也可导入这台 iPad 已有的兼容配对文件。
3. 启动 LocalDevVPN，返回 Device Monitor，等 App 验证本机开发连接。

部分字段是否可读取决于硬件和系统。请妥善保管配对文件和原始诊断日志。

## 从源码编译

准备 [Linux 上的 Theos](https://theos.dev/docs/installation-linux)、**iPhoneOS 27 SDK**、兼容的 Clang 和 `ld64.lld`，以及 Rust、Git 和 `unzip`。

```bash
rustup target add aarch64-apple-ios
IOS_SDK_VERSION=27.0 bash build.sh
```

构建产物位于 `packages/`。工具安装在自定义路径时，可按需设置 `THEOS`、`IOS_CLANG` 和 `IOS_LINKER`。脚本会获取 [idevice v0.1.68](https://github.com/jkcoxson/idevice/tree/v0.1.68) 并应用补丁。若配置 `IDEVICE_SOURCE`，请使用该版本的独立、可写副本。

## 作者与许可

作者及维护者为 [PORPHURA](https://github.com/PORPHURA)。原创部分使用 [Device Monitor 非商业许可证](LICENSE)。按许可公开分享时须注明 PORPHURA、链接原始来源并保留许可声明。分享修改版时还须标明改动。

第三方许可及参考项目见 [第三方声明](THIRD_PARTY_NOTICES.md)。
