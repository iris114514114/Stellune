<p align="center">
  <img src="docs/brand/stellune.png" alt="星汐的浅紫色八芒星图标" width="112" height="112">
</p>

<h1 align="center">星汐 · Stellune</h1>

<p align="center">用 iPhone 控制 Windows，支持 Wi-Fi 和低功耗蓝牙（BLE）。</p>

<p align="center">
  基于 <a href="https://github.com/0xCodez/AirWand">0xCodez / AirWand</a> 二次开发 ·
  <a href="LICENSE">MIT 许可证</a>
</p>

## 从 AirWand 到星汐

星汐沿用了 AirWand 的触控板、陀螺仪指针、键盘和媒体遥控功能，主要为 iPhone 和 Windows 增加了以下功能。

- **蓝牙直连**　没有共用 Wi-Fi 时也能控制电脑。移动指令积压时会合并位移，减少停手后光标继续移动的现象。
- **触控板反馈**　点击、右键、拖拽锁定各有不同的震动。在 `Settings → Feedback` 中可选择三档力度、试震或关闭滚动反馈。
- **光标预览**　电脑回传实际光标位置。更换显示器后，手机会按当前屏幕的尺寸和缩放比例更新预览。
- **Windows 托盘**　同一个进程处理 Wi-Fi 和蓝牙。右键点击托盘图标即可管理配对和开机自启。

## 开始使用

从 [Windows 构建记录](https://github.com/iris114514114/Stellune/actions/workflows/desktop.yml) 和 [iOS 构建记录](https://github.com/iris114514114/Stellune/actions/workflows/mobile.yml) 选择对应版本的成功构建，在 **Artifacts** 中下载文件。

1. **Windows**　解压 `airwand-windows`，将 `Stellune.exe` 和 `airwand_core.dll` 放在同一目录，运行 `Stellune.exe`。
2. **iPhone**　解压 `airwand-ios`，为其中的 IPA 签名后安装。升级时请沿用原签名账号和应用标识，以便保留配对。
3. **连接**　选择 Wi-Fi 时，让两端连入同一局域网并允许本地网络访问。如果搜不到电脑，可手动输入电脑的局域网 IP。选择蓝牙时，打开两端蓝牙并允许星汐访问蓝牙。首次连接时核对两端的配对码。

## 用 Tailscale 跨网控制（实验）

1. 在 Windows 和 iPhone 安装 [Tailscale](https://tailscale.com/download)，登录并将两台设备加入同一个 Tailscale 网络。
2. 在 Windows 保持星汐运行，在 Tailscale 里查看这台电脑的 IPv4 地址，也可以在 PowerShell 运行 `tailscale ip -4`。
3. 在 iPhone 打开 Tailscale 连接，然后在星汐切换到 **Wi-Fi**，点 **Enter IP manually**，输入电脑的 Tailscale IPv4 地址并点 **Connect**。如果弹出配对请求，在电脑上核对配对码并允许。
4. 验证时可以关闭 iPhone 的 Wi-Fi，用蜂窝数据试一下移动鼠标、点击和输入文字。

两端升级后，使用 Windows 的 Tailscale IP 连接时，星汐会先尝试 WebRTC 点对点直连。直连超时后自动切回 Tailscale，由 Tailscale 选择可用线路。点击控制界面顶部的延迟区域，可以查看连接方式、往返延迟和可读取的中继地区。

如果连接失败，先确认两台设备都在 Tailscale 中在线，再检查 Windows 防火墙是否允许从 Tailscale 接口访问星汐的 TCP 和 UDP `47821`。TCP 用于配对，UDP 用于控制。

如果操控延迟偏高，在 Windows 运行 `tailscale ping <iPhone 的 Tailscale IP>`。输出里的 `via DERP` 表示经中继转发。如果多次探测仍走中继，可以让其中一端换一条网络，再测试能否直连。[Tailscale 连接类型说明](https://tailscale.com/kb/1257/connection-types)

## 源码与致谢

[手机端](mobile/) · [电脑端](desktop/) · [图标生成脚本](mobile/tool/stellune_icon.py) · [原版使用与构建说明](https://github.com/iris114514114/Stellune/blob/37d27e5746432e917451729e887d59260f5432b9/README.md)

原作是 [0xCodez 的 AirWand](https://github.com/0xCodez/AirWand)。感谢 AirWand 的所有贡献者。原作的灵感来自 Coolerwave 的 [AimMac](https://github.com/Coolerwave/AimMac)。

本项目沿用 [MIT 许可证](LICENSE)，保留原作版权声明。

Copyright (c) 2026 AirWand contributors
