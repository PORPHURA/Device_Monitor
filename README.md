<p align="center">
  <img src="docs/images/app-icon.png" width="104" height="104" alt="Device Monitor app icon">
</p>
<h1 align="center">Device Monitor</h1>

English · [简体中文](README.zh-CN.md)

**Device Monitor is an Activity Monitor–style performance monitor for iOS and iPadOS.** See how hard the device is working, find which apps and processes are using resources, and keep the readings you care about visible in Picture in Picture.

**Version** · v0.6.1 (build 38)

[Watch the 60-second device demo on YouTube](https://youtu.be/ZQoblWhUaJM) · English on-screen captions

<p align="center">
  <a href="docs/images/live-overview.jpg"><img src="docs/images/live-overview.jpg" width="48%" alt="Live Overview on iPad showing CPU, GPU, memory, storage, network, and battery"></a>
  <a href="docs/images/gpu-details.jpg"><img src="docs/images/gpu-details.jpg" width="48%" alt="GPU details on iPad showing a shared graphics memory trend and frame-rate readings"></a>
</p>

*On-device captures · Live Overview and GPU details. The demo uses an earlier build. The current release adds 0.1 s and 0.5 s sampling.*

## What you can do

- **Overview and Resources** show live readings, detailed breakdowns, and trends over the last 60 seconds.
- **Processes** groups activity by app or lists individual processes. Sort by CPU usage, memory, disk, network, CPU time, or Energy Impact, then open a process to inspect its trends and counters. CPU usage can be shown relative to one core or to the device's total CPU capacity.
- **Picture in Picture** keeps one to six metrics on screen while you use another app. Choose the metrics and drag to reorder them.
- **Sampling controls** offer **0.1, 0.5, 1, 2, 3, 4, and 5 seconds**. PiP follows the selected interval. Actual update rates also depend on the source. For troubleshooting, capture and export a **60-second diagnostic log**.

## Available metrics

| Resource | Readings | Availability |
| --- | --- | --- |
| **CPU** | Device and per-core utilization, core count, and P/E/S core types where the system exposes the topology. | Local |
| **GPU and display** | Device-wide GPU, renderer, and tiler utilization, shared graphics memory, frame rate in FPS, and maximum display refresh rate in Hz. | GPU readings and FPS use paired diagnostics. The display refresh limit is read locally. |
| **Memory** | Used and total physical memory, wired memory, and compressed memory. | Local |
| **Storage** | Total and available volume capacity, and device-wide read and write speeds in MB/s. | Capacity is local. Read and write speeds use local counters where available, with paired diagnostics as a fallback. |
| **Network** | Upload and download speeds in MB/s, the active connection type, and IPv4/IPv6 route support. | Local |
| **Battery** | Charge percentage, charging state, and Low Power Mode. Extended readings include net charge/discharge power, temperature, voltage, current, design capacity, full-charge capacity, remaining capacity, estimated health, and cycle count. | Basic status is local. Extended readings depend on paired diagnostics and hardware support. |
| **Thermal state** | System thermal state. | Local |
| **Apps and processes** | CPU usage, cumulative CPU time, memory footprint, resident memory, disk I/O, network speeds and totals, wakeups, threads, PID, process unique ID, uptime, and Energy Impact. | Paired diagnostics. Network and energy counters are available for selected processes when the corresponding service reports them. |

Energy Impact is a unitless diagnostic score. Battery power is shown in watts. Values that the OS or hardware does not report can be unavailable.

## How it works

1. **Local sampling.** The native UIKit app uses Mach counters for CPU and memory, volume metadata and available IOKit counters for storage, and interface counters plus Network framework for network activity. System interfaces supply basic battery and thermal readings. Read/write and upload/download speeds come from changes in cumulative byte counters over the elapsed time. [Local telemetry implementation](Telemetry.m)
2. **On-device developer diagnostics.** After pairing, the app uses a local tunnel to connect to developer services on the same device. A Rust layer built on `idevice` reads GPU utilization and graphics memory from Instruments Graphics. It estimates FPS from Core Animation frame events when available and falls back to the Graphics FPS counter. Sysmontap supplies process snapshots and fallback disk counts, per-PID debug gauges supply network and energy data, and Diagnostics Relay supplies extended battery readings. [Connection and Instruments session](LocalDevice.m) · [Diagnostics implementation](monitor_extras.rs)
3. **Live charts and PiP.** The app combines the readings into timestamped snapshots for the dashboard and process views. For PiP, it draws the selected readings as video frames and hands them to AVKit. Visible numbers are redrawn when they change, and the update cadence follows the sampling setting. [Dashboard](Dashboard.m) · [Picture in Picture](MonitorPiP.m)

## Requirements and installation

- **Current IPA** · v0.6.1 is packaged for arm64 iPad and declares **iPadOS 17.0** as its minimum deployment target. Device testing to date has used **iPadOS 27 with LiveContainer**. iPhone is part of the iOS target scope, and an iPhone IPA and device testing are still pending.
- **Installation** · Build the IPA using the steps below, then import it into [LiveContainer](https://github.com/LiveContainer/LiveContainer). Keep using the same LiveContainer data container across updates to retain your settings and local pairing record.
- **Paired diagnostics** · GPU utilization, process sampling, and some other detailed readings require Developer Mode, a working [LocalDevVPN](https://github.com/jkcoxson/LocalDevVPN) tunnel, and a pairing record for this iPad. Basic local metrics such as CPU, memory, and battery level are available without pairing.

LocalDevVPN's maintainer reports that the app was removed from the App Store. If you previously downloaded it, check your App Store purchase history. See the [upstream installation notes](https://github.com/jkcoxson/LocalDevVPN) for current options.

### Enable paired diagnostics

1. On the iPad, enable **Settings → Privacy & Security → Developer Mode**.
2. In Device Monitor, open **Settings → Prerequisites**. Start **Pair on this iPad** and complete the system pairing prompt, or import an existing compatible pairing file for that iPad.
3. Start LocalDevVPN and return to Device Monitor. Wait for the app to verify the local developer connection.

If a field is unavailable, it may depend on what the current iPad and OS expose. Keep pairing files and raw diagnostic exports private.

## Build from source

Prepare [Theos on Linux](https://theos.dev/docs/installation-linux), the **iPhoneOS 27 SDK** with compatible Clang and `ld64.lld`, Rust, Git, and `unzip`.

```bash
rustup target add aarch64-apple-ios
IOS_SDK_VERSION=27.0 bash build.sh
```

The IPA is written to `packages/`. If your tools are installed in custom locations, set `THEOS`, `IOS_CLANG`, and `IOS_LINKER` as needed. The script fetches [idevice v0.1.68](https://github.com/jkcoxson/idevice/tree/v0.1.68) and applies the local patches. If you set `IDEVICE_SOURCE`, use a dedicated writable checkout of that version.

## Author and license

Maintained by [PORPHURA](https://github.com/PORPHURA). Original project materials are covered by the [Device Monitor Noncommercial License](LICENSE). Credit PORPHURA and link to the source when sharing material under the license, and identify changes in modified versions.

See [third-party notices](THIRD_PARTY_NOTICES.md) for the separate idevice license and project references.
