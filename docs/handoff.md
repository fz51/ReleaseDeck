# 继续开发 ReleaseDeck

## 当前基线

从包含 `243086a` 及后续改动的最新工作树继续，先核对提交和未提交变更。`243086a` 已完成隔离验收，[历史版本 v0.1.0-preview-3](https://github.com/fz51/ReleaseDeck/releases/tag/v0.1.0-preview-3) 对应 `9f1b1cc`。核对 `v0.1.0-preview-4` 五端构建和下载包时，以 [GitHub Actions](https://github.com/fz51/ReleaseDeck/actions/workflows/preview.yml) 的具体运行记录和 [GitHub Releases](https://github.com/fz51/ReleaseDeck/releases) 的实际附件为准。

先读 [README](../README.md)、[首次验收](acceptance.md)、[构建与测试](build.md) 和 [远端发布约束](runner.md)。预览版以服务为最小发布单元，桌面与手机共用 Flutter 客户端。当前主机适配 Linux SSH、SFTP 和 Python 3.9+。

- `lib/deck.dart` 定义本地项目、环境、服务和主机指纹。目标标识来自三个名称的稳定摘要，改名和同步时须考虑已有目录绑定。
- `lib/main.dart` 管理工作台状态与断线核对。`workbench.dart` 和 `activity.dart` 显示运行摘要、变更记录和日志。`settings.dart`、`preferences.dart` 处理本机偏好，`updates.dart`、`update_panel.dart` 负责公开发行查询与校验下载。
- `tools/winupdate/` 提供 Windows Ed25519 验签和客户端退出后的替换流程。未固定生产公钥，默认禁用安装。临时密钥仅供隔离测试。预览更新限于校验下载，首次迁移须独立手动安装。macOS 沙箱只允许读取用户选中的文件。
- `lib/transport.dart` 负责 SSH 与制品传输，`assets/runner.py` 在主机上执行。真实 SSH 回环、界面和执行器测试位于 `test/`。
- `.github/workflows/preview.yml` 在主分支运行自动验证，预览标签触发多端构建与预发布。可对单个平台独立补建。请用隔离测试资源，避免接入真实业务服务器或提交私钥、口令和主机信息。

## 后续开发建议

先看[当前验收清单](acceptance-status.md)。首验 Windows x64 的解压启动、首次配置、连接、窗口缩放和重启。五端均需在同一审查提交验证，审查通过前不打标签、不公开发布。改动前后均运行对应测试，关键约束写中文注释。用可复现步骤、实际执行结果、提交和构建链接记录进度。没有真机或真实 systemd 验证时请明确标注。

手机可直接连接主机。电脑关机时，只要手机有目标配置、可用凭据和连通主机的网络，就可独立查询和回退。发布新版本需手机能读取本地制品。账号与多端同步尚待开发，后续需验证版本冲突、设备撤销与离线行为。部署凭据应只留在设备上，远端成功记录以对应部署目标为准。灰度当前表示独立目标，比例调流需另行设计。数据库管理、通用笔记和通用文件互传不在当前发布主流程中。

## 在新环境接续

新建云端开发任务时可发送以下内容。

> 请从 https://github.com/fz51/ReleaseDeck 的最新开发提交或同一提交的完整源码继续。先读 docs/handoff.md，核对本轮改动并复现验收流程。优先修复影响多环境发布和回退的真实问题，补自动化测试，记录验证结果和构建链接。不要连接实际业务主机或发布新版本。

[GitHub Actions](https://github.com/fz51/ReleaseDeck/actions) 展示已提交代码的自动测试与打包。新开发任务的讨论和进度保留在启动该任务的会话中。
