<p align="center">
  <img src="docs/brand/stellune.png" alt="星汐的浅紫色八芒星图标" width="112" height="112">
</p>

<h1 align="center">星汐 · Stellune</h1>

<p align="center">用 iPhone 看见并控制 Windows 桌面。免费开源，支持 Wi-Fi、蓝牙和 Tailscale 跨网连接。</p>

<p align="center">
  <a href="https://github.com/iris114514114/Stellune/releases">下载安装</a> ·
  <a href="LICENSE">MIT 许可证</a> ·
  <a href="https://github.com/0xCodez/AirWand">原始项目 AirWand</a>
</p>

## 能做什么

- **实时桌面**　用 Wi-Fi 连接后，点按首页预览即可开始或停止视频。长按进入大屏，正在播放的画面可以继续看。大屏模式最高 60 帧/秒，实际帧率取决于设备和网络。Windows 在手机请求视频时开始采集，并针对 HDR 桌面调整预览亮度。
- **大屏操控**　竖屏可在画面下方切换触控板与键盘，横屏时触控板在右侧。工具栏可切换方向、一键显示 Windows 桌面，或用放大镜跟随鼠标，将附近画面放大 2 倍。
- **触控板与遥控**　支持多指手势、惯性滚动、陀螺仪指针、键盘和媒体控制。触控板支持三档震动反馈。播放器显示 Windows 回传的播放状态，并提供音量加减按钮。
- **连接状态**　App 可切换简体中文和英文。支持灵动岛的 iPhone 可查看连接状态，长按展开后可手动重连。Windows 托盘可管理配对与登录后自动启动。

## 安装与配对

1. **Windows**　从发布页下载 Windows x64 ZIP 并解压，运行 `Stellune.exe`。主程序和 `airwand_core.dll` 需要留在同一个目录。需要登录后自动启动时，在星汐托盘菜单中开启。
2. **iPhone**　下载未签名的 IPA，用 iLoader 等侧载工具签名安装。覆盖升级时沿用原签名账号及应用标识 `app.airwand`，以保留配对。
3. **首次配对**　让两端连接同一局域网，允许 iPhone 上的本地网络访问权限，然后选中电脑。搜索不到时可手动输入电脑 IP。使用蓝牙时，打开两端的蓝牙并授予 App 权限。首次连接时核对两端显示的配对码。

蓝牙模式可操作鼠标、键盘和媒体。实时桌面需要 Wi-Fi 模式，也可通过 Tailscale 网络使用。

## 跨网连接（实验）

1. 在 Windows 和 iPhone 安装 [Tailscale](https://tailscale.com/download)，让两台设备加入同一个 Tailscale 网络。
2. 在 Windows 运行星汐。在 Tailscale 中找到这台电脑的 IPv4 地址，也可以在 PowerShell 中运行 `tailscale ip -4`。
3. 在 iPhone 打开 Tailscale，在星汐中选择 Wi-Fi，手动输入这个 IPv4 地址并连接。可以切到蜂窝网络验证。

使用 Tailscale 地址连接时，星汐会优先尝试用 WebRTC 直连控制，超时后回退到 Tailscale。能否直连取决于两端网络。视频沿用 Wi-Fi 模式的 TCP 连接。点按延迟区域可以查看网络详情。

连接失败时，先确认两端在 Tailscale 中在线，再检查 Windows 防火墙是否允许通过 Tailscale 接口访问星汐的 TCP 和 UDP `47821`。如果延迟偏高，可在 Windows 运行 `tailscale ping <iPhone 的 Tailscale IP>`。输出中的 `via DERP` 表示当前经中继转发。[Tailscale 连接类型说明](https://tailscale.com/kb/1257/connection-types)

## 源码与致谢

[手机端源码](mobile/) · [Windows 端源码](desktop/) · [Windows 构建记录](https://github.com/iris114514114/Stellune/actions/workflows/desktop.yml) · [iOS 构建记录](https://github.com/iris114514114/Stellune/actions/workflows/mobile.yml)

星汐基于 [0xCodez 的 AirWand](https://github.com/0xCodez/AirWand) 开发，感谢 AirWand 的所有贡献者。AirWand 的灵感来自 Coolerwave 的 [AimMac](https://github.com/Coolerwave/AimMac)。

本项目沿用 [MIT 许可证](LICENSE)，保留原作版权声明。

Copyright (c) 2026 AirWand contributors
