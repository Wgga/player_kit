# player_kit_example

`player_kit` 的三端示例：默认播网络视频，可切换长缓冲、循环、倍速与混音。

## 运行

```bash
cd example
flutter pub get
flutter run            # 设备已连接时自动选择
flutter run -d <device>
```

- Android：`minSdk 24`，已在 `AndroidManifest.xml` 声明 `INTERNET` 权限。
- iOS：`15.0+`，`Info.plist` 已开启 `NSAllowsLocalNetworking`（KTV 本地代理需要）。
- OHOS：`module.json5` 已声明 `ohos.permission.INTERNET`，构建前需在 DevEco Studio 配置签名。

本地文件播放请改用 `PlayerKitController.file()` 传沙箱绝对路径；`PlayerKitController.asset()`
只支持 OHOS 的 rawfile，资源需放在 `ohos/entry/src/main/resources/rawfile/`。
