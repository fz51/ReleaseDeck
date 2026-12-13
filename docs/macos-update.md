# macOS 更新与签名发行

## 使用方式

旧版和当前 Actions 开发包没有可信更新公钥，需要一次手动安装已签名、公证并内置发行公钥的首版。保留现有配置、钥匙串与旧应用，关闭旧进程后把完整的新版 ReleaseDeck.app 放在可写的应用目录。不要在磁盘映像里直接运行。遇到系统拦截请停止，不要移除隔离属性或关闭系统保护。

在「设置与更新 → 应用与更新」选择以下方式。

- 手动点击「检查更新」，选择「下载并在退出时更新」并确认。更新就绪后可以「安装并重启」，也可以等正常退出。未保存的设置请先保存。
- 在受信任版本中开启「启动时自动检查更新」和「退出时自动安装 Mac 更新」并保存。每天最多一次，沿用前台复查选项。自动检查通过后下载并验证。自动流程不会请求重启。新的安装偏好作用于下一次自动检查。
- 「取消本次更新」会停止当前下载或撤销已准备的安装。解包、验签中不能取消，请等到就绪再操作。关闭未来的自动检查开关不撤销已经授权的本次安装。远程会话或直传标签未结束时，应用不提供立即重启。
- 安装只替换应用包，项目、配置和凭据留在原来位置。下载或签名失败时保留原应用。Sparkle 优先原子交换，必要时按框架的替换失败恢复流程尝试还原。没有新版启动后崩溃自动降版机制。启动失败时保留应用数据，核验后手动恢复已保存的可信旧应用。不要从未知地址重装。

## 发行人的本地签名流程

分支流水线仅做无发行凭据的验收。正式发行在持有现有 Developer ID Application 身份、公证权限及 Sparkle Ed25519 钥匙串项的受控 Mac 操作。下面的命令不创建私钥、不写仓库密钥、不上传到 GitHub。不要把私钥、钥匙串导出或 Apple 口令放入命令、仓库或聊天。

1. 从 `macos/Sparkle.podspec.json` 指定的上游下载 2.10.1 分发包，逐字核对 SHA-256 后解包。使用其中的 `bin/sign_update`。先核实当前分支通过五端构建和独立 mac-update 作业。在一次性干净 checkout 中构建。用已批准的公钥填入 SUPublicEDKey，不从网络更新公钥。RDReleaseTag 必须与 Dart 的 RELEASEDECK_TAG 一致。原生 BUILD 为严格增长的 1–9 位整数，不能对每个预览版沿用 pubspec 默认的 2。
2. 使用已有的签名导出配置，按嵌套代码由内到外签名，保留 Sparkle 服务的原有权限、Release.entitlements 和强化运行时。不要使用深度递归签名。可按 [Sparkle 沙箱指南](https://sparkle-project.org/documentation/sandboxing/)检查 XPC 服务。按 Apple 流程公证并将票据装订到最终应用。工具会检查公证、系统评估和签名。签名后不要再修改 Info.plist。
3. 在发行者的钥匙串里使用既有账号对 ZIP 和 XML 签名。脚本检查签名是否与应用内公钥匹配，输出目录必须不存在。以下环境变量仅代表公开版本、构建号、路径、公钥和钥匙串条目标识。

```sh
/usr/libexec/PlistBuddy -c "Add :SUPublicEDKey string $PUBLIC_KEY" macos/Runner/Info.plist
/usr/libexec/PlistBuddy -c "Add :RDReleaseTag string $TAG" macos/Runner/Info.plist
flutter build macos --release --build-number="$BUILD" --dart-define="RELEASEDECK_TAG=$TAG" --dart-define="RELEASEDECK_BUILD=$(git rev-parse --short=10 HEAD)"
# 完成签名、公证和装订后，APP 指向最终 ReleaseDeck.app
python3 tools/mac_feed.py "$APP" "$TAG" "$OUT" --previous-build "$PREVIOUS" --sign-update "$SPARKLE/bin/sign_update" --account "$KEYCHAIN_ACCOUNT"
```

4. 在受控分发中实测两版、用户配置和取消。经正式发布复核后，新的 GitHub Release 应同时提供 `ReleaseDeck-macos.zip`、`ReleaseDeck-macos.xml` 和合并其他平台后的 `SHA256SUMS`。不能改写 XML、重打 ZIP、复用旧标签或把未公证的流水线包替代签名包。当前预览发布作业不会产生或发布可信 XML。
5. 通过 TLS 获取指定仓库同标签的唯一清单和应用。SHA256SUMS 出现在发行元数据是完整发行的前置条件，Mac 实际下载的信任依据是签名 XML、包的 Ed25519 签名和原生安装校验。拒绝签名失效后的降级解析、其他渠道、PKG、增量包、版本倒退、大小不符或构建号不增长。未启用任何测试密钥回退。Windows 的更新助手、Authenticode 与 Apple 的签名和公证各自独立。

## 隔离验收

在非 root 的 macOS 账户执行 `python3 -B tools/mac_update_e2e.py`。程序校验固定的 Sparkle 下载物，编译构建号 41 和 42 的两个独立测试应用，使用随机 bundle ID、回环 HTTP 端点和进程内一次性 Ed25519 密钥。测试宿主替换发布资格和来源，先验证生产入口拒绝测试宿主，再使用同一份原生驱动和真实 XPC。核对低版本、篡改清单、等长篡改包、主动重启、正常退出、取消和偏好保留。不会生成可分发的测试包。该流程不能代替正式 Developer ID、公证及真正发行应用跨版验收。
