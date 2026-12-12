# ReleaseDeck 构建与预览

客户端使用 Flutter 3.16.9 和 Dart 3.2.6，应用标识为 `dev.releasedeck.app`。从仓库根目录执行以下命令。Python 执行器使用 POSIX 文件锁，其测试在 macOS 或 Linux 上运行。

```sh
flutter pub get
flutter analyze
python3 -m venv build/transport-venv
build/transport-venv/bin/python3 -m pip install 'asyncssh>=2.20,<3' 'bcrypt>=4,<6'
RELEASEDECK_SSH_TEST_PYTHON=build/transport-venv/bin/python3 flutter test
python3 -B -m unittest discover -s test -p 'test_*.py'
```

在 macOS 或 Linux 上执行以上完整回归。单独运行 `flutter test` 且未设置 `RELEASEDECK_SSH_TEST_PYTHON` 时会跳过 SSH/SFTP 回环。回环服务只监听本机，使用临时凭据和目录，覆盖上传、回退、旧确认失效和远端已保存但响应丢失的情形。

## 获取预览包

在已启用 GitHub Actions 的仓库中，打开 **Actions → ReleaseDeck previews**，手动运行工作流或选择已完成的标签构建，在该次运行页面的 **Artifacts** 下载对应文件。预览包保留 14 天，过期后可重新运行。手动执行时可选择单个平台补建，单平台任务只上传构建产物。

[构建流程](../.github/workflows/preview.yml)对主分支和拉取请求只做验证。预览标签推送或手动运行通过验证后，五个平台独立构建，逐个检查归档和关键文件。Actions 下载的外层压缩包需先解压。工作流不连接业务服务器，也不读取正式签名凭据。

推送匹配 `v*.*.*-preview.*` 的标签（例如 `v0.1.0-preview.1`）会自动创建 GitHub 预发布版。如首次启用流程时标签事件没有触发，可对包含该工作流的预览标签手动运行，已有发布不会被覆盖。只有发布任务拥有仓库内容写权限。部分平台构建失败时，仍会发布成功并通过检查的 Android、Linux、Windows 或 macOS 包及 `SHA256SUMS`，iOS 模拟器包仅在 Actions 提供。若项目验证失败、流程被取消或没有可发布的包，则不发布。归档检查无法代替真机运行测试。

从预发布版下载文件后，可在 macOS 或 Linux 上执行 `shasum -a 256 文件名`，在 Windows 上执行 `Get-FileHash 文件名 -Algorithm SHA256`，与同次发布的 `SHA256SUMS` 对照。

| 目标 | 预览包 | 使用方法 |
| --- | --- | --- |
| Android | `ReleaseDeck-android-preview.apk` | 使用测试设备安装。预览包采用临时调试签名 |
| macOS | `ReleaseDeck-macos.zip` | 解压后保留完整的 `ReleaseDeck.app`。未使用 Developer ID 签名和公证 |
| Windows x64 | `ReleaseDeck-windows-x64.zip` | 完整解压后运行 `ReleaseDeck.exe`，保留同目录 DLL 和 `data` |
| Linux x64 | `ReleaseDeck-linux-x64.tar.gz` | 解压后运行 `./bundle/releasedeck`，保留 `lib` 和 `data` |
| iOS 模拟器 | `ReleaseDeck-ios-simulator.zip` | 在 Mac 打开 Xcode 的 Simulator，将解压出的 `Runner.app` 拖入已启动的兼容模拟器。该包无法安装到 iPhone 真机 |

## 本机构建

### Android

使用 JDK 17 和 Android SDK Platform 34。若本机装有多个 JDK，用 `flutter doctor -v` 核对 Flutter 实际使用的 Java。脚手架采用 Gradle 7.5，工作流会显式选择 JDK 17。

```sh
flutter build apk --release
```

产物位于 `build/app/outputs/flutter-apk/app-release.apk`。[Gradle 配置](../android/app/build.gradle)将 release 构建也设为调试签名，只适用于内部预览。不同机器或不同 CI 运行生成的签名可能不一致，导致 APK 无法覆盖安装。卸载会删除本地项目配置，请先确认数据已另行保留。

正式发布前请确认应用标识归属，在独立签名环境配置长期发布密钥和版本号，移除调试签名绑定。不要把密钥库、密码或签名配置文件提交到仓库。

### macOS 和 iOS

使用 macOS、Xcode 和 CocoaPods。两个命令分别构建桌面应用和 iOS 模拟器应用。

```sh
flutter build macos --release
flutter build ios --debug --simulator
```

桌面应用位于 `build/macos/Build/Products/Release/ReleaseDeck.app`。发布构建保留沙箱，仅允许主动联网和只读访问用户选中的文件。访问内网服务器时，系统可能要求授权本地网络。

模拟器产物位于 `build/ios/iphonesimulator/Runner.app`。如需真机调试，在 Xcode 打开 `ios/Runner.xcworkspace`，为 Runner 配置自己的开发团队和可用的应用标识，选择已配对的设备运行。对外分发需另行完成签名与分发配置。

### Windows

在 Windows 安装 Visual Studio 2022 的“使用 C++ 的桌面开发”工作负载和 Windows SDK，然后执行 `flutter build windows --release`。使用整个 `build/windows/x64/runner/Release/` 目录。在其他电脑运行时需要匹配架构的 Microsoft Visual C++ 运行库。

### Linux

以下命令适用于 Ubuntu 22.04 x64。桌面文件选择器使用 `file_picker` 6.1.1，运行环境需提供 `zenity`、`qarma` 或 `kdialog` 中的一种。

```sh
sudo apt-get install clang cmake ninja-build pkg-config libgtk-3-dev zenity
flutter build linux --release
./build/linux/x64/release/bundle/releasedeck
```

保留整个 `build/linux/x64/release/bundle/` 目录。目标电脑需要 GTK 3 和与构建环境兼容的系统运行库。
