# ReleaseDeck 构建与预览

客户端使用 Flutter 3.16.9、Dart 3.2.6 与 [Go 本地核心](local-core.md)。构建时需将 Go 1.24–1.27 加入 PATH，预览工作流使用 1.27.x。双接口测试还需系统 C 编译器，Windows 本机 FFI 测试需兼容 cgo 的编译器。安装包内包含核心，使用者不需要安装 Go。应用标识为 `dev.releasedeck.app`。从仓库根目录执行以下命令。Python 执行器使用 POSIX 文件锁，其测试在 macOS 或 Linux 上运行。

```sh
flutter pub get
go -C core test -mod=vendor -count=1 ./...
python3 tools/prepare_core.py
flutter analyze
python3 -m venv build/transport-venv
build/transport-venv/bin/python3 -m pip install 'asyncssh>=2.20,<3' 'bcrypt>=4,<6'
RELEASEDECK_SSH_TEST_PYTHON=build/transport-venv/bin/python3 flutter test
python3 -B -m unittest discover -s test -p 'test_*.py'
go -C tools/winupdate test -count=1 ./...
```

在 macOS 或 Linux 上执行以上常规回归。Linux 另用可信的完整 JDK 17 或 21 做实际编译验收。运行前将 JAVA_HOME 指向该 JDK，设置 RELEASEDECK_TEST_JAVA 为同一启动器的绝对路径。未显式设置时跳过实际 JDK 构建测试。只运行测试内固定的合成程序，勿将示例替换为外来源码。先按上文准备本机核心及 SSH 测试环境。

~~~sh
export RELEASEDECK_TEST_JAVA="$JAVA_HOME/bin/java"
export RELEASEDECK_SSH_TEST_PYTHON="$(command -v python3)"
flutter test --no-pub --concurrency=1 test/java*_test.dart test/server_preview*_test.dart test/direct_folder_test.dart
~~~

项目包回环用真实 SSH 和 SFTP 传输两个独立编译的 JAR，本地先检查两版输出，切换后由隔离测试路由核对目标制品，再向对应版本的本机 JVM 取实际 HTTP 状态和版本响应头。错版对照应拒绝通过。回退后再次比对实际字节。没有在目标目录运行程序或调用 systemd。单独运行 `flutter test` 且未设置 `RELEASEDECK_SSH_TEST_PYTHON` 时会跳过 SSH/SFTP 回环。回环服务只监听本机，使用临时凭据和目录，覆盖上传、回退、旧确认失效和远端已保存但响应丢失的情形。Linux 另有从空配置操作真实回环服务的整条界面用例。需要离线复验时先准备相同 SDK 和锁定的 pub 缓存，执行 `dart pub get --offline --enforce-lockfile`，给分析和测试加 `--no-pub`。截图和联网下载另见[验收记录](acceptance-status.md)。

## 获取预览包

在已启用 GitHub Actions 的仓库中，打开 **Actions → ReleaseDeck previews**，手动运行工作流或选择已完成的标签构建，在该次运行页面的 **Artifacts** 下载对应文件。预览包保留 14 天，过期后可重新运行。手动执行时可选择单个平台补建，单平台任务只上传构建产物。

[构建流程](../.github/workflows/preview.yml)对主分支和拉取请求只做验证。预览标签推送或手动运行通过验证后，五个平台独立构建，逐个检查归档和关键文件。Actions 下载的外层压缩包需先解压。工作流不连接业务服务器，也不读取正式签名凭据。

先从非标签分支手动验包，`platform=all` 代表五端。可选 `preview_number` 是 1–9 位正整数，用于注入待测标识 `v版本-preview-序号`，留空则显示开发版。五端通过 `--dart-define` 传入 `RELEASEDECK_TAG` 和 `RELEASEDECK_BUILD`（提交前十位）。开发版显示 `0.1.0+2` 并以 preview-4 比较更新，不用原生版本号猜测预览序号。修改版本时需同步 `pubspec.yaml` 和 `lib/preferences.dart`。

**发布边界**　推送触发器仍仅匹配 `v*.*.*-preview.*` 的点号标签。标签主版本、次版本和修订号须与应用一致。历史连字符形式 `v0.1.0-preview-3` 可由客户端识别，但推送这种标签不会触发自动发布。只有符合点号标签条件的完整运行在验证和五端矩阵全部成功、包齐备后才能执行创建预发布版的写入任务。不会覆盖已有版本。非标签手动运行和单平台补建只保留 Actions 附件。公开包包括 Android、Linux、Windows、macOS 及 `SHA256SUMS`，iOS 模拟器包仅在 Actions 提供。

归档检查覆盖目标架构、启动器、引擎、应用代码及内嵌执行器一致性。Windows 另在带空格和中文的目录重新解压，启动并等待 Flutter 首帧后主窗口可响应，再关闭测试进程。原生检查结果见对应 [Actions 运行记录](https://github.com/fz51/ReleaseDeck/actions/workflows/preview.yml)。

从预发布版下载文件后，可在 macOS 或 Linux 上执行 `shasum -a 256 文件名`，在 Windows 上执行 `Get-FileHash 文件名 -Algorithm SHA256`，与同次发布的 `SHA256SUMS` 对照。

| 目标 | 预览包 | 使用方法 |
| --- | --- | --- |
| Android | `ReleaseDeck-android-preview.apk` | 使用测试设备安装。预览包采用临时调试签名 |
| macOS | `ReleaseDeck-macos.zip` | 解压后保留完整的 `ReleaseDeck.app`。未使用 Developer ID 签名和公证 |
| Windows x64 | `ReleaseDeck-windows-x64.zip` | 完整解压后运行 `ReleaseDeck.exe`，保留同目录的 `ReleaseDeckCore.exe`、`ReleaseDeckUpdate.exe`、DLL 和 `data` |
| Linux x64 | `ReleaseDeck-linux-x64.tar.gz` | 解压后运行 `./bundle/releasedeck`，保留 `ReleaseDeckCore`、`lib` 和 `data` |
| iOS 模拟器 | `ReleaseDeck-ios-simulator.zip` | 在 Mac 打开 Xcode 的 Simulator，将解压出的 `Runner.app` 拖入已启动的兼容模拟器。该包无法安装到 iPhone 真机 |

## 应用更新和安装边界

在设置中的「应用与更新」检查版本。Windows 还会区分更新助手不可用、缺少可信发布配置和缺少同版签名附件。下载成功后可在当前会话「复核本地包」，无需重新联网。文件删除、长度变化、链接或等长替换导致摘要不符时撤销安装入口，保留本机已有文件，需重新下载到未占用位置。重新检查版本会使原下载的安装授权失效。

安装前会在用户确认后和取回签名后分别复验下载绑定。最终仍由助手在同一份内存快照上验证发布者签名并解包。这些检查按操作触发。客户端不在后台持续监视下载目录。

客户端默认在启动后向 GitHub 公开 releases 列表查询一次。距离上次尝试不足 24 小时跳过，手动检查可随时重试。可在设置关闭自动检查。请求不包含项目、主机、指纹或认证信息。比较正式版和带 `preview.`、`preview-` 的数字标签，排除草稿和来源不符的记录。查询失败、限流、超时、取消均在设置中显示。限流会提示等待时间并暂停重复请求，读取列表时遇到瞬时故障至多重试一次。

- Windows x64、Linux x64 在有新版本时可选择空目录下载。客户端限制 GitHub HTTPS 附件来源、重定向目标及文件大小，核对同版本的 `SHA256SUMS` 和 API 提供的可用摘要。先写临时文件，再校验实际落盘数据。取消、校验失败或文件重名时不替换现有包。
- Mac 通过 [Sparkle 原生更新](macos-update.md)核对签名清单和压缩包，可选退出安装。未公证、未内置更新公钥的开发包无法自动安装，需要先手动安装可信首版。
- Android 预览签名可能随构建变化，iOS 仅支持模拟器。这些平台提供发布页地址及安装说明，尚无端内校验下载。
- 校验值与包在同一发行渠道，不能证明独立的发布者身份。Windows 便携包未做 Authenticode 签名。新增的[更新助手](windows-update.md)需要独立固定发布公钥和同版本签名附件，当前未建立该信任链，**自动安装保持关闭**。preview-3 和更早的旧版没有更新入口，首次升级请手动下载。
- Windows 验收请在隔离账号下确认匹配的 VC++ x64 运行库，备份本机应用配置，关闭客户端，保留旧目录，解压新包到独立目录。以同一系统账号启动，检查旧项目、指纹和偏好是否保留，再重启并重新认证。若系统拦截软件，请停止并核对来源。不要关闭系统保护、强制卸载或删除旧数据。
- 启用自动安装前需要稳定发布者身份、对签名和版本的独立校验、可信安装或替换流程、失败可恢复的配置迁移。在同一原生系统用旧版配置验证升级、篡改拒绝、降级拒绝和失败恢复后再开放此能力。

## 本机构建

### Android

使用 JDK 17、Android SDK Platform 34 和 NDK 23.1.7779620。Android 最低 API 21，Gradle 在合并原生库前构建对应 ABI 的 Go 核心。若本机装有多个 JDK，用 `flutter doctor -v` 核对 Flutter 实际使用的 Java。脚手架采用 Gradle 7.5，工作流会显式选择 JDK 17。

```sh
flutter build apk --release
```

产物位于 `build/app/outputs/flutter-apk/app-release.apk`。[Gradle 配置](../android/app/build.gradle)将 release 构建也设为调试签名，只适用于内部预览。不同机器或不同 CI 运行生成的签名可能不一致，导致 APK 无法覆盖安装。卸载会删除本地项目配置，请先确认数据已另行保留。

正式发布前请确认应用标识归属，在独立签名环境配置长期发布密钥和版本号，移除调试签名绑定。不要把密钥库、密码或签名配置文件提交到仓库。

### macOS 和 iOS

macOS 最低 13.0，iOS 最低 12.0。Xcode 按选定架构执行 `scripts/build_apple_core.sh` 并静态链接 Go。若桌面启动 Xcode 时缺少 PATH，请设置 `RELEASEDECK_GO` 指向本机可信的 Go 编译器。

使用 macOS、Xcode 和 CocoaPods。两个命令分别构建桌面应用和 iOS 模拟器应用。

```sh
flutter build macos --release
flutter build ios --debug --simulator
```

桌面应用位于 `build/macos/Build/Products/Release/ReleaseDeck.app`。发布构建保留沙箱，仅允许主动联网和只读访问用户选中的文件。访问内网服务器时，系统可能要求授权本地网络。

模拟器产物位于 `build/ios/iphonesimulator/Runner.app`。如需真机调试，在 Xcode 打开 `ios/Runner.xcworkspace`，为 Runner 配置自己的开发团队和可用的应用标识，选择已配对的设备运行。对外分发需另行完成签名与分发配置。

### Windows

在 Windows 安装 Visual Studio 2022 的“使用 C++ 的桌面开发”工作负载和 Windows SDK，然后执行 `flutter build windows --release`。使用 Go 1.24+ 在项目根目录执行 `go -C tools/winupdate build -trimpath -o ../../build/windows/x64/runner/Release/ReleaseDeckUpdate.exe .`，保留整个 `build/windows/x64/runner/Release/` 目录。本地无版本标签的开发构建会拒绝自动安装。在其他电脑运行时需要匹配架构的 Microsoft Visual C++ 运行库。

### Linux

以下命令适用于 Ubuntu 22.04 x64。桌面文件选择器使用 `file_picker` 6.1.1，运行环境需提供 `zenity`、`qarma` 或 `kdialog` 中的一种。

```sh
sudo apt-get install clang cmake ninja-build pkg-config libgtk-3-dev zenity
flutter build linux --release
./build/linux/x64/release/bundle/releasedeck
```

保留整个 `build/linux/x64/release/bundle/` 目录。目标电脑需要 GTK 3 和与构建环境兼容的系统运行库。

## 核心依赖与开源许可

Go 核心固定使用 golang.org/x/crypto v0.48.0 的 NaCl SecretBox，与现有直传网络帧兼容。golang.org/x/sys v0.41.0 为间接依赖。锁文件在 core/go.mod 和 core/go.sum，随源码保留 core/vendor 的上游源文件、LICENSE 和 PATENTS。Go 工具链与这两个模块使用相同的 BSD 许可，安装包在 assets/go-LICENSE.txt 中保留全文，可从「设置 → 设备与终端 → Go 组件许可」查看。

构建阶段通过 `-mod=vendor` 只读随仓库的依赖，不需要下载。维护依赖时，在受信环境使用 Go 官方代理与校验和数据库核对模块。不要手工修改 vendor 中的算法。以下是维护者核验步骤，最后一行应无差异。

~~~sh
work=$(mktemp -d)
GOPROXY=https://proxy.golang.org GOSUMDB=sum.golang.org GOWORK=off go -C core mod download
go -C core mod verify
GOPROXY=off GOWORK=off go -C core mod vendor -o "$work/vendor"
diff -qr core/vendor "$work/vendor"
~~~

Windows 和 Linux 只随包提供同目录的独立进程。Android 归档检查要求各 ABI 的动态符号，Apple 静态链接要求所有切片保留 RDHandle、RDTransform。这些检查不能代替对应平台实际启动和运行测试。
