# 下载与首次验收

## 进度和结果

[验收范围与证据](acceptance-status.md)区分已经发布的 preview-3 和本次开发版。以下工作台、设置、断线核对改进只在审查代码中。

| 要查的内容 | 去哪里看 |
| --- | --- |
| 自动测试、构建状态、失败原因 | [GitHub Actions](https://github.com/fz51/ReleaseDeck/actions/workflows/preview.yml)，打开运行记录后点对应平台和步骤 |
| 安装包和校验文件 | [预发布版附件](https://github.com/fz51/ReleaseDeck/releases/tag/v0.1.0-preview-3)，展开 Assets |
| 业务项目的发布、日志与回退 | 在 ReleaseDeck 选择项目、环境和服务，连接后查看当前版本、发布历史和日志 |
| 代码开发与验证记录 | [公开基线](https://github.com/fz51/ReleaseDeck/commit/9f1b1cce8fab86a48472c0982858ebba7940a5e3) 和本次审查分支的提交记录 |

[preview-3 同次构建](https://github.com/fz51/ReleaseDeck/actions/runs/48955509315)的验证与五端打包均通过。四个公开包共用 `SHA256SUMS`，包括 Windows x64。[iOS 模拟器附件](https://github.com/fz51/ReleaseDeck/actions/runs/48955509315/artifacts/16608154310)需要登录 GitHub，受保留期限制。历史的 Windows 补建和独立校验文件属于旧版。

## Windows 首次试用

按[安装说明](build.md)先核对下载的 ZIP 和匹配的校验清单，在新目录完整解压并启动 `ReleaseDeck.exe`。不要在压缩包内直接运行。记录来源版本、系统版本、显示缩放和是否出现可交互主窗口。若系统拒绝运行，请保留提示并停止，勿关闭系统保护。

## 先试界面

打开客户端，新建项目「发布验收」，确认默认有开发、测试、灰度和生产环境。添加一个自定义环境「验收」，打开操作保护，重启应用确认配置保留。这一步不需要服务器。

开发版另验「设置与更新」。保存深色主题、默认项目和验收环境、每次连接都验证，关闭自动检查。重启时应回到所选环境，不应自动连接。用键盘打开设置、移到保存按钮及退回工作台。未保存的改动不应生效。

## 用两个小包验证发布

下载 [site-v1.zip](https://raw.githubusercontent.com/fz51/ReleaseDeck/v0.1.0-preview-3/test/fixtures/site-v1.zip) 和 [site-v2.zip](https://raw.githubusercontent.com/fz51/ReleaseDeck/v0.1.0-preview-3/test/fixtures/site-v2.zip)，保持 ZIP 格式。每个包只包含静态页面 `index.html` 和版本标记 `version.txt`。

1. 按[主机接入说明](runner.md)准备一台测试 Linux 主机，使用有可写家目录、可执行 Python 3.9+、可通过 SSH 和 SFTP 登录的测试账号。请勿使用已有站点目录。
2. 选择「开发」，添加服务 `website`。填写主机、端口和用户，部署目录用 `~/releasedeck-trial/dev`。首次验收留空 systemd、健康检查和日志路径。选择「连接并查看」，通过独立可信渠道核对指纹。首次应该没有版本。
3. 点击「发布新版本」，选择第一个包并输入 `v1`。成功后应显示当前版本 `v1`，回退不可用。再选第二个包并输入 `v2`，应显示当前版本 `v2`、可回退版本 `v1`。点「查看日志」可以看到发版记录。
4. 选择「测试」，参考开发环境建同名服务，目录换为 `~/releasedeck-trial/test`。连接后应没有版本。在同一会话中复用开发环境的 `v2` 制品并发布。
5. 返回「开发」，先刷新，再回退至 `v1`。重新查询「测试」，仍应是 `v2`。可在目标机用同一账号执行以下只读命令独立核对，两行应依次输出 `v1`、`v2`。

```sh
cat ~/releasedeck-trial/dev/current/version.txt
cat ~/releasedeck-trial/test/current/version.txt
```

本例只验证文件发布与隔离，不会启动网站。再次验收时请用新的空目录和独立测试配置，已有版本号禁止覆盖。验证真实服务前请阅读[健康检查和恢复边界](runner.md)。

## 多设备与断线回归

使用当前源码的两个客户端连接同一个隔离目标。发布 `v1`、`v2` 后，设备 A 打开回退确认框，先不确认。设备 B 先回退至 `v1`，再切回 `v2`。此时 A 上看到的当前版本和回退版本仍与远端相同，但提交旧确认应提示重新确认，远端历史不增加，当前版本保持 `v2`。A 重新查询后可以再次确认。

[完整自动回归](build.md)还会在回环 SSH 服务上模拟远端已写入回退结果但响应丢失。重连按原请求编号查到结果，重放同一请求不会再次切换。界面测试另行验证切换到其他环境时不会携带原编号。
