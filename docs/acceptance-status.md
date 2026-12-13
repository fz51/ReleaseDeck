# ReleaseDeck 历史验收记录 · 243086a

> 下文保留当时的验收结论。后续已发布 [preview-4](https://github.com/fz51/ReleaseDeck/releases/tag/v0.1.0-preview-4)。此后的项目级开发与未满足项见[当前审查范围](project-release.md)。

**已验证的代码基线为 `243086a`。** 隔离 Linux 上已跑通从空工作区到发版、故障恢复、日志和回退的路径。下表记录这次验收。当时的 Windows 更新助手隔离测试单独列出。构建结果见 [GitHub Actions](https://github.com/fz51/ReleaseDeck/actions/workflows/preview.yml)，可下载版本见 [GitHub Releases](https://github.com/fz51/ReleaseDeck/releases)。

## 基线和承诺

- [历史版本 v0.1.0-preview-3](https://github.com/fz51/ReleaseDeck/releases/tag/v0.1.0-preview-3) 对应 `9f1b1cc`，源码树与 `cc3039a` 相同。它已经包含操作修订校验和响应丢失后的查询。该基线干净副本复测 Python 21 项、Flutter 15 项通过，静态分析通过。
- preview-3 已有多项目和多环境、同名服务制品复用、SSH/SFTP、单服务发布、日志和回退。该版缺少设置和客户端更新入口，断线请求只保留在会话内。
- 对照 [README](../README.md)、[接续要求](handoff.md)、[首次验收](acceptance.md)、[执行器约束](runner.md) 和[构建流程](build.md)。仓库未发现另行确认的产品规格。账号与多端同步属于后续需求。目前可在另一客户端重建目标读取远端记录，配置和凭据不经云端同步。
- 电脑关机后，手机可通过自己的网络直接连接目标主机，独立查询状态或回退主机上已有的版本。手机须有相应目标配置、认证方式及访问权限。发布新版本还需在手机上选取可读取的制品。

## 按任务验收

| 任务 | 实际操作和验收结果 | 覆盖与边界 |
| --- | --- | --- |
| 首次打开 | 空状态新建项目，默认开发、测试、灰度、生产。创建两个 website 目标。模板只带入服务名和连接信息 | [Linux 工作台](../test/workbench_integration_test.dart)用临时空目录和真实 Linux 偏好插件。系统选文件弹窗由测试提供 ZIP 路径 |
| 日常工作台 | 桌面侧栏或手机抽屉切换项目，环境、服务、版本、探测状态、前一版本、最近执行、待核对入口可见。展开历史看编号和摘要。切换目标不沿用旧状态 | [界面](../test/widget_test.dart)、[恢复](../test/recovery_test.dart)、[渲染](../test/render_workbench.dart)。已测桌面、窄屏和大字体场景。仍需原生系统缩放与键盘实测 |
| 防误操作 | 灰度和生产重新创建、读旧配置仍需输入环境名。旧版本确认或过期修订会被拒绝。移除配置前提示受影响的本机请求 | [界面](../test/widget_test.dart)、[恢复](../test/recovery_test.dart)。这是操作确认，不具备角色授权或多方审批 |
| 设置 | 保存主题立即生效，默认项目、环境、服务重启后定位。每次认证或 2/5/10 分钟缓存，修改时清空旧凭据。保存失败保留编辑状态，损坏偏好暂停缓存和自动检查 | [偏好与快捷键](../test/preferences_test.dart)重建偏好实例，覆盖 F5、Ctrl/Cmd 加逗号、弹窗和操作中禁用。未做 Windows 原生升级迁移 |
| 连接和持久化 | SSH 密码、私钥、首次核对主机指纹和变更拒绝。跨会话只保留连接配置、信任信息、请求和偏好，不保存认证秘密。上传同一份数据时核对 SHA-256 | [传输测试](../test/transport_test.dart)及工作台磁盘检查。dartssh2 2.8.2 给出 MD5 格式主机指纹，仍需独立核实 |
| 双环境和并发 | 两个独立回环站点，开发成功发布 v1、v2。开发变更中同目标回退被锁定，测试仍可独立发布 v2。在 v2 → v1 → v2 后拒绝旧确认 | 不同 SSH 会话模拟两个客户端。[真实协议回归](../test/transport_test.dart)已测，并非两台物理设备 |
| 健康检查与回退 | 用带 v1 内容标记的 ZIP 以 v3 发布，站点发现版本与链接不符，持续返回 503。恢复 v2 重新得到 200。开发手动回退 v1 后测试仍是 v2。页面、链接、历史和摘要分别验证 | [工作台回归](../test/workbench_integration_test.dart)和[执行器](../test/test_runner.py)。HTTP 使用真实 GET，systemd 仅模拟。无探测时只显示文件状态 |
| 异常恢复 | 完整地址摘要约束 HTTP 校验。恢复前复查旧文件。恢复异常保留 pending。提交前先保存编号，断线或重启后按编号重新查，未确定前阻止重发 | 真实 SSH 回环模拟响应丢失。界面以受控断线重建应用。人工核对只解除已独立确认的本机锁，无法解除远端 pending |
| 日志 | 已验文件日志、发布记录、筛选和切换隔离。截断首行不完整时丢弃，常见口令和令牌遮盖，拒绝错误单元的日志 | 每次最多尾部 64 KiB 内 200 行。单元日志用模拟测试。任意业务文本无法保证全部脱敏，源头仍须禁写秘密 |
| 检查与下载 | 启动时按 24 小时节流，可禁用或手动重试。保留上次新版提醒，重新核验后才可下载。校验来源、大小、同版本清单与摘要，覆盖取消、限流、损坏和重名 | [更新逻辑](../test/updates_test.dart)、[更新界面](../test/update_panel_test.dart)。已真实下载 preview-3 的 Windows 和 Linux 包。在线列表曾返回限流，复验下载使用已获取的官方发布记录 |
| 安装和升级 | Windows、Linux x64 可选择目录下载并核对摘要。macOS 沙箱只允许读取用户选中的文件，Mac 和移动端提供发行指引 | 从旧版首次迁移须手动进行。尚未验收受信的生产自动升级与跨版本配置保留 |

## Windows 更新助手的验收边界

本轮新增的 [Windows 更新助手](../tools/winupdate/) 用 Ed25519 验签，通过校验后等待指定的客户端进程退出再替换文件。生产公钥尚未固定，安装能力默认禁用。预览版仅提供校验下载，SHA-256 不能替代独立的签名验证。

[隔离测试](../tools/winupdate/transaction_test.go)使用临时密钥，覆盖错误签名、篡改、降级和失败恢复。[Windows 原生用例](../tools/winupdate/native_windows_test.go)须在隔离的 Windows 构建机上另验。临时密钥不用于发行。首次迁移请按[手动安装说明](acceptance.md)操作。

## 原生包与发行条件

[preview-3 历史五端运行](https://github.com/fz51/ReleaseDeck/actions/runs/48955509315)通过。已取回四个公开包和模拟器包，检查归档、架构、摘要、内嵌执行器与基线一致性。历史包中原生版本为 `0.1.0+1`。验收新包时还须核对发布标签和构建提交。

| 平台 | 已核对的 preview-3 | 新代码仍需完成 |
| --- | --- | --- |
| Windows x64 | ZIP 便携包、PE x64，无 Authenticode 证书，依赖 VC++ 运行库 | 优先运行新解压包的首帧和窗口响应检查，再验首次配置、文件选择、缩放、旧配置保留及连接回归。缺少可信发布者签名及安装链 |
| Linux x64 | ELF x64，执行位和归档内容有效 | Flutter 引擎离屏与真实 Linux 回环已测。未验新 GTK 应用窗口、桌面文件选择器和真实 systemd 权限 |
| macOS | Universal，临时签名、无 Developer ID 和公证 | 原生启动、沙箱文件选择和可持续签名 |
| Android | 三个 ABI，调试签名通过校验 | 持久发行密钥、同签名覆盖和设备运行。禁止强制卸载清配置 |
| iOS | Actions 的双架构模拟器 Debug 包 | Xcode 模拟器启动和交互。无 iPhone 真机发行 |

发布前须从同一候选提交验证五端，核对 Windows 首帧、原生操作记录和各端产物。将通过验证的提交与 Actions 运行记录、发行附件对应保存。历史包的验收结论仅适用于该历史版本。

## 复现和截图

按[构建说明](build.md)准备依赖。Linux 上从仓库根目录运行以下命令。使用临时身份和本机回环，不需要业务主机。以下命令覆盖 Flutter 和 Python，Windows 更新助手另按构建说明验证。

```sh
export RELEASEDECK_SSH_TEST_PYTHON="$PWD/build/transport-venv/bin/python"
flutter analyze --no-pub
python3 -B -m unittest discover -s test -p 'test_*.py' -v
flutter test --no-pub --reporter expanded
```

常规测试不依赖截图字体或 GitHub 网络。导出中文 PNG 时先在 `build/workbench-captures/` 放置本地 Noto Sans SC 的 `NotoSansSC-Regular.otf`、`NotoSansSC-Bold.otf`。两组回环测试会各执行约 30 秒失败重试。

```sh
RELEASEDECK_CAPTURE_LIVE=1 \
RELEASEDECK_ACCEPTANCE_OUTPUT=build/workbench-captures/acceptance.json \
flutter test --no-pub test/workbench_integration_test.dart test/transport_test.dart
flutter test --no-pub test/render_workbench.dart
```

- `live-restored.png` 和 `live-rollback.png` 来自实际回环操作后的 Flutter 画面。
- `acceptance-*.png` 使用上述回环的脱敏响应回放。`desktop*.png`、`phone*.png` 使用示例项目验证布局。所有画面由 Flutter 测试引擎离屏捕获，不代表 Windows 原生截图。
- 可选的 `RELEASEDECK_LIVE_UPDATE_TEST=1 flutter test --no-pub test/updates_test.dart` 只访问公开 GitHub 发行服务。若同时设置 `RELEASEDECK_UPDATE_FIXTURE` 为已获取的官方单次发布 JSON 文件，跳过版本列表请求，仍实际下载、校验并清理临时包。

## 后续产品范围

账号同步、离线冲突和设备撤销尚未设计完成。灰度对应独立目标，没有按比例调流。跨服务事务、审批、自动清理历史制品、业务数据回滚均未实现。数据库管理、通用笔记与任意文件互传不在当前主流程。未接触生产系统或真机数据。
