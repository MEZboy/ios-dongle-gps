# DongleGPS

极简开源 iOS `ExternalAccessory` 外设 GPS 控制与协议探测 App（兼容 iOS 16.0 – iOS 27+），用于配合手头的 Lightning MFi 定位尾插工作：

- **`com.gpsmock.gps`（Phantom GPS / `gpsmock.com`）**：1 Hz 发送正确 UTC 时间的 `$GPGGA` / `$GPRMC`（严格分包 `< 128 B`、间隔 `80 ms`），支持地图选点、WGS-84 / GCJ-02 转换、收藏点与后台保活。
- **`com.ggdw.protocol`（GG888）**：提供实时 `EASession` 读写与 Hex / ASCII 协议探测控制台，便于实测改坐标指令格式。
- **实时闭环验收**：内置 `CoreLocation` 实时读取栏，直接显示 `horizontalAccuracy` 与 `CLLocationSourceInformation.isProducedByAccessory`（一眼分辨系统是否已采信外设源）。

## 云端编译（GitHub Actions）

推送到 `main` 分支（或在 Actions 页点击 `Run workflow`）后，`.github/workflows/build-ipa.yml` 会在 `macos-15` Runner 上通过 `XcodeGen + xcodebuild` 自动编译并产出未签名 `DongleGPS-unsigned.ipa`：

- **TrollStore 设备（如 iOS 16.6.1）**：下载 `.ipa` 直接分享给 TrollStore 永久安装。
- **SideStore 设备（如 iOS 27.0.1）**：下载 `.ipa` 分享给 SideStore 签名安装（免费 Apple ID 可配合「快捷指令 + LocalDevVPN」每周自动续签）。
