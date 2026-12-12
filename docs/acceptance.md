# 下载与首次验收

## 进度和结果

| 要查的内容 | 去哪里看 |
| --- | --- |
| 自动测试、构建状态、失败原因 | [GitHub Actions](https://github.com/fz51/ReleaseDeck/actions/workflows/preview.yml)，打开运行记录后点对应平台和步骤 |
| 安装包和校验文件 | [预发布版附件](https://github.com/fz51/ReleaseDeck/releases/tag/v0.1.0-preview.2)，展开 Assets |
| 业务项目的发布、日志与回退 | 在 ReleaseDeck 选择项目、环境和服务，连接后查看当前版本、发布历史和日志 |
| 代码开发与验证记录 | [主分支提交记录](https://github.com/fz51/ReleaseDeck/commits/main/)，每次提交可以追溯改动 |

[首轮云构建](https://github.com/fz51/ReleaseDeck/actions/runs/48947048127)的 Windows 工具链准备失败，因此整轮记录显示失败。其他三个桌面或手机安装包已在该次运行发布，iOS 仅有模拟器包。[Windows 补建](https://github.com/fz51/ReleaseDeck/actions/runs/48947857753)已经通过，使用相同的客户端及执行器源码。Windows 单独提供 `.sha256` 文件，其余包见 `SHA256SUMS`。

## 先试界面

打开客户端，新建项目「发布验收」，确认默认有开发、测试、灰度和生产环境。添加一个自定义环境「验收」，打开操作保护，重启应用确认配置保留。这一步不需要服务器。

## 用两个小包验证发布

下载 [site-v1.zip](https://raw.githubusercontent.com/fz51/ReleaseDeck/main/test/fixtures/site-v1.zip) 和 [site-v2.zip](https://raw.githubusercontent.com/fz51/ReleaseDeck/main/test/fixtures/site-v2.zip)，保持 ZIP 格式。每个包只包含静态页面 `index.html` 和版本标记 `version.txt`。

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
