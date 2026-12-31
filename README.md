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

## 源码与致谢

[手机端](mobile/) · [电脑端](desktop/) · [图标生成脚本](mobile/tool/stellune_icon.py) · [原版使用与构建说明](https://github.com/iris114514114/Stellune/blob/37d27e5746432e917451729e887d59260f5432b9/README.md)

原作是 [0xCodez 的 AirWand](https://github.com/0xCodez/AirWand)。感谢 AirWand 的所有贡献者。原作的灵感来自 Coolerwave 的 [AimMac](https://github.com/Coolerwave/AimMac)。

本项目沿用 [MIT 许可证](LICENSE)，保留原作版权声明。

Copyright (c) 2026 AirWand contributors
