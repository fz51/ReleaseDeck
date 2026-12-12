# 继续开发 ReleaseDeck

## 当前基线

从本次审查分支 `work/preview3-acceptance` 的最新提交继续。它以 [v0.1.0-preview-3](https://github.com/fz51/ReleaseDeck/tree/v0.1.0-preview-3) 的 `9f1b1cc` 为父基线，与 `cc3039a` 的源码树一致。合并前不要从缺少旧确认修复的 `130e600` 重做。先读 [README](../README.md)、[首次验收](acceptance.md)、[构建与测试](build.md) 和 [远端发布约束](runner.md)。用 Git 确认当前提交和变更，按实际代码复测。预览版以服务为最小发布单元，桌面与手机共用 Flutter 客户端。当前主机适配 Linux SSH、SFTP 和 Python 3.9+。

- `lib/deck.dart` 定义本地项目、环境、服务和主机指纹。目标标识来自三个名称的稳定摘要，改名和同步时须考虑已有目录绑定。
- `lib/main.dart` 管理工作台状态与断线核对。`workbench.dart` 和 `activity.dart` 显示运行摘要、变更记录和日志。`settings.dart`、`preferences.dart` 处理本机偏好，`updates.dart`、`update_panel.dart` 负责公开发行查询与校验下载。
- `lib/transport.dart` 负责 SSH 与制品传输，`assets/runner.py` 在主机上执行。真实 SSH 回环、界面和执行器测试位于 `test/`。
- `.github/workflows/preview.yml` 在主分支运行自动验证，预览标签触发多端构建与预发布。可对单个平台独立补建。请用隔离测试资源，避免接入真实业务服务器或提交私钥、口令和主机信息。

## 后续开发建议

先看[当前验收清单](acceptance-status.md)。首验 Windows x64 的解压启动、首次配置、连接、窗口缩放和重启。五端均需在同一审查提交验证，审查通过前不打标签、不公开发布。改动前后均运行对应测试，关键约束写中文注释。用可复现步骤、实际执行结果、提交和构建链接记录进度。没有真机或真实 systemd 验证时请明确标注。

账号与多端同步属于后续需求。建议先验证配置同步、版本冲突、设备撤销与离线行为。部署凭据应只留在设备上，远端成功记录以对应部署目标为准。灰度当前表示独立目标，比例调流需另行设计。数据库管理、通用笔记和通用文件互传不在当前发布主流程中。

## 在新环境接续

新建云端开发任务时可发送以下内容。

> 请从 https://github.com/fz51/ReleaseDeck 的 work/preview3-acceptance 或同一审查提交的完整源码继续。先读 docs/handoff.md，复现验收流程并报告基线。优先修复最影响多环境发布和回退的真实问题，补自动化测试并提交可审查的变更。请在本任务中更新进度，附上验证结果和链接。不要连接实际业务主机或发布新版本。

[GitHub Actions](https://github.com/fz51/ReleaseDeck/actions) 展示已提交代码的自动测试与打包。新开发任务的讨论和进度保留在启动该任务的会话中。
