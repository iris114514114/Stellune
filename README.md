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

星汐把 iPhone 变成 Windows 的无线触控板、键盘和遥控器。用 Wi-Fi 连上后，还可以一边看电脑桌面，一边移动鼠标和输入。用蓝牙时，可以在没有共用 Wi-Fi 的情况下操作电脑。两台设备不在同一个地方时，可以通过 Tailscale 连接。

## 下载安装

当前源码为 [1.0.4 b11 预览版](docs/1.0.4-b11.md)，改进了放大镜光标和液态玻璃动效。下表列出的是已发布的正式版安装包。

在发布页的 **Assets** 下下载两端的文件。 [星汐 1.0.4 正式版](https://github.com/iris114514114/Stellune/releases/tag/1.0.4)

| 设备 | 下载文件 | 要求 |
| --- | --- | --- |
| Windows | `Stellune-1.0.4-Windows-x64.zip` | Windows x64。蓝牙模式需要支持 BLE 的蓝牙适配器 |
| iPhone | `Stellune-1.0.4-b6-iOS-unsigned.ipa` | iOS 15.0 或以上，需要侧载签名。灵动岛需要支持该功能的机型 |

### Windows

1. 将 ZIP 完整解压到一个固定目录，比如「文档」下的 `Stellune` 文件夹。
2. 双击运行 `Stellune.exe`。保持 `airwand_core.dll` 和主程序在同一目录。
3. 在任务栏右下角的通知区域找到星汐图标。使用家庭或办公 Wi-Fi 时，如果 Windows 弹出防火墙提示，可允许星汐访问专用网络。
4. 需要登录后自动启动时，右键点击托盘图标，勾选 **开机自启 / Start at sign-in**。
5. 升级时先从托盘退出旧版，再将新版主程序和 DLL 一起更新到原目录。若改了目录，在新版托盘菜单中重新开启自启。

### iPhone

1. 下载未签名的 IPA，使用 iLoader 等侧载工具为它签名并安装。
2. 覆盖升级时使用原来的签名账号和应用标识 `app.airwand`。保留原 App 和配对数据。
3. 免费 Apple ID 通常需要每 7 天续签。以后可以在星汐的 **Settings → Language** 中切换简体中文和英文。

## 首次连接

### Wi-Fi

1. 让 iPhone 和 Windows 加入同一个局域网，保持 Windows 已登录并运行星汐。
2. 在 iPhone 打开星汐，选择 **Wi-Fi**，允许访问本地网络。
3. 在设备列表选择电脑。如果搜不到，在 Windows 上运行 `ipconfig` 查看当前网络的 IPv4 地址，再回到星汐点 **Enter IP manually / 手动输入 IP**，填入地址并连接。
4. 首次连接时，核对手机和电脑显示的配对码，两端一致后在 Windows 点击 **Yes**。下次可从设备列表直接连接。

### 蓝牙

1. 打开两台设备的蓝牙，在 iPhone 的星汐里选择 **Bluetooth / 蓝牙** 并授予访问权限。
2. 从列表选择 Windows 电脑，按提示核对配对码并在 Windows 允许连接。

蓝牙支持鼠标、键盘和媒体控制。实时桌面需要切到 Wi-Fi 模式，可用局域网或 Tailscale。

## 日常操作

| 手势或入口 | 操作 |
| --- | --- |
| 单指滑动、点按 | 移动鼠标、左键点击 |
| 双指点按 | 右键点击 |
| 双指滑动 | 滚动页面，抬手后可惯性滚动 |
| 双指捏合或张开 | 在支持缩放的应用里缩小或放大 |
| 在触控板按住后移动 | 拖动项目。抬手后可继续调整，再点一下放下 |
| 陀螺仪、键盘、媒体模式 | 用手机转动控制指针、输入文字、播放或暂停、调整音量 |

触控板震动可在 **Settings → Feedback** 中调节。播放器根据 Windows 回传的媒体状态更新图标。支持灵动岛的 iPhone 可查看连接状态，长按展开后可手动重连。

## 查看实时桌面和使用放大镜

1. 用 Wi-Fi 模式连接电脑后，点一下首页的桌面预览卡片开始播放，再点一下停止。
2. 长按预览卡片进入大屏。如果小窗正在播放，大屏会接着显示。
3. 竖屏时，画面在上方，按桌面比例显示，余下的空间留给触控板。可用工具栏按钮切换到键盘，或旋转到横屏，把触控板移到右边。
4. 点工具栏的**放大镜**，画面会以鼠标附近为中心放大 2 倍。用触控板移动鼠标即可查看不同位置，再点一次恢复全图。
5. 点**显示桌面**可发送 `Win+D`。点关闭按钮回到首页。

两端均使用 b11 时，普通大屏和放大镜共用固定大小的光标。普通大屏最高 60 帧/秒，放大镜最高 30 帧/秒。网络持续拥堵时会自动降帧，连接稳定后逐档恢复。Windows 收到手机的播放请求才采集桌面，并针对 HDR 显示器调整视频亮度。点按顶部延迟区域可查看连接方式等网络详情。

## 在不同网络之间连接

1. 在 Windows 和 iPhone 安装 Tailscale，并将两台设备加入同一个 Tailscale 网络。[下载 Tailscale](https://tailscale.com/download)
2. 让 Windows 登录并保持星汐和 Tailscale 运行。在 Windows 的 Tailscale 中查看本机 IPv4 地址，也可以运行 `tailscale ip -4`。
3. 打开 iPhone 的 Tailscale。在星汐中选择 **Wi-Fi**，点手动输入 IP，填入上一步的 Tailscale IPv4 地址。
4. 连上后可以切到蜂窝数据验证鼠标操作和实时桌面。

跨网控制属于实验功能。使用 Tailscale 地址连接时，星汐会先尝试 WebRTC 点对点传输控制指令，超时后回退到 Tailscale。桌面视频仍走 TCP。Tailscale 会根据网络条件选择点对点或中继线路。

## 常见问题

| 现象 | 检查方法 |
| --- | --- |
| Windows 双击没有窗口 | 星汐运行在任务栏通知区域。确认程序已完整解压，且 DLL 与主程序在一起 |
| 同一 Wi-Fi 下找不到电脑 | 检查 iPhone 的本地网络权限，再试手动输入电脑 IPv4。访客 Wi-Fi 可能隔离设备 |
| 跨网连不上 | 确认两台设备都在同一个 Tailscale 网络中在线，Windows 防火墙允许从对应接口访问 TCP 和 UDP `47821` |
| 跨网延迟偏高 | 在 Windows 运行 `tailscale ping <iPhone 的 Tailscale IP>`。`via DERP` 表示当前经中继转发。[Tailscale 连接类型说明](https://tailscale.com/kb/1257/connection-types) |
| 能操控但没有视频 | 检查是否处于 Wi-Fi 模式，两端是否支持实时桌面，电脑桌面是否处于可用状态。再点一下关闭预览并重新打开 |
| iPhone 提示无法验证或打开 App | 检查侧载签名是否已过期，用原账号重新签名安装 |

## 源码与致谢

[手机端源码](mobile/) · [Windows 端源码](desktop/) · [Windows 构建记录](https://github.com/iris114514114/Stellune/actions/workflows/desktop.yml) · [iOS 构建记录](https://github.com/iris114514114/Stellune/actions/workflows/mobile.yml)

星汐基于 [0xCodez 的 AirWand](https://github.com/0xCodez/AirWand) 开发，感谢 AirWand 的所有贡献者。AirWand 的灵感来自 Coolerwave 的 [AimMac](https://github.com/Coolerwave/AimMac)。

本项目沿用 [MIT 许可证](LICENSE)，保留原作版权声明。

Copyright (c) 2026 AirWand contributors
