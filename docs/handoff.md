# 继续开发 ReleaseDeck

## 当前基线

项目包已支持[按服务限定升级起点](project-release.md#指定每个服务允许从哪些版本升级)。保留无约束清单的旧版编码和原任务标识。检查 `test/allowed_from*_test.dart`、`test/project_safety_test.dart`、`test/release_scope_test.dart`、`test/offline_interop_test.dart`、`test/test_offline_allowed_from.py` 和 `core/allowed_from_test.go`。真实两端联测需设置 `RELEASEDECK_SSH_TEST_PYTHON`。检查首台授权期间末台变更、接力仅约束剩余实例、完整性失败以及零变更时的状态。截图开关为 `RELEASEDECK_CAPTURE_UPGRADE_STARTS=1`。

独立远程连接的 SSH 协议处理在 lib/server_ssh_worker.dart，文件句柄和目录分页在 lib/server_sftp_bridge.dart。改动连接时保留按会话核对的信任及 UI 侧目录快照。先按[独立远程连接的后台处理](local-core.md#独立远程连接的后台处理)复验，再运行 test/server_grid_live_test.dart、test/server_sftp_revocation_test.dart 和 test/server_permissions_loopback_test.dart。不要把独立终端的控制路径引入项目发布。

项目包复制调度见 `lib/release_manifest.dart` 和 `lib/core_stream_digest.dart`。单次导入或导出复用一个流式 Go 工作进程或 FFI 工作单元，每件制品有独立 SHA-256。请保留两道检查，既核对实际写入流，也独立读取已经关闭的包或副本。先运行 `test/bundle_stream_test.dart`、`test/core_stream_digest_test.dart`、`test/release_library_test.dart`、`test/manifest_editor_test.dart` 与 `test/project_page_test.dart`。用[项目包导入导出基准](local-core.md#项目包导入导出基准)对照。准备好 `test/capture_helpers.dart` 所需的中文字体后，设置 `RELEASEDECK_CAPTURE_BUNDLE=1` 单独运行编辑器的「项目包复制进度」用例，可在同一真实项目包上检查两个尺寸。

架构已确定为 Flutter 前端与本地 Go 后端。接续时先看[本地核心](local-core.md)并运行 `python3 tools/prepare_core.py`。项目选包、预检、提交前的哈希及依赖调度已调用 Go。更新包和直传临时文件由 Go 复核，直传发送端在联网前取到本机分段摘要。改动直传务必同时跑加密回环、拒绝改包、取消和回执边界用例，两份独立 AOT 程序对照使用 tools/benchmark_transfer_compare.py。4 KiB 起的文件加解密、实际传输内容的 SHA-256 和分段复查使用随包的 Go 核心，二进制接口会处理本次派生的临时对称密钥。文字正文留在 Dart。Flutter 仍有原生交互、状态机和传输逻辑。迁移剩余模块时须覆盖指纹、授权、幂等、恢复、取消和字节完整性回归。Linux Python 执行器继续独立部署。

优化直传时保留逐帧回执和逐件保存的区别。先运行 test/direct_frame_ack_test.dart 和 test/direct_final_ack_test.dart，覆盖扣住回执、源文件在最后一次关闭时变化的边界。再运行 test/direct_codec_parallel_test.dart、test/clear_bytes_test.dart、test/core_stream_digest_test.dart。双进程新旧互通和基准见[加密直传端到端基准](local-core.md#加密直传端到端基准)。

桌面 SSH 私钥文件仅在 `lib/auth.dart` 的用户选择回调中读取，原有粘贴也使用 `lib/ssh_key_input.dart` 的输入边界。文件与剪贴板共用请求编号，切换模式、离开和后台时丢弃迟到结果。不要将私钥路径或内容传给 Go 核心、写入日志或放入配置。移动端通用文件选择器会复制文件，尚未用于私钥。请用 test/auth_key_*_test.dart、test/ssh_key_input_test.dart 和 test/transport_test.dart 复验，回环只用临时 SSH 夹具。用本地 NotoSansSC 字体和 RELEASEDECK_CAPTURE_AUTH=1 可以复现主机簿授权窗口。

[整批回退](project-release.md#核实整批回退)在确认前、确认后且首个写请求连接前两次核实范围。回归入口包括 `test/test_rollback_review.py`、`test/project_safety_test.dart` 和 `test/project_rollback_review_live_test.dart`。最后一项使用四套独立回环端点，实际运行需要与其余 SSH 用例相同的本机隔离依赖。

项目发版的[磁盘余量](project-release.md#磁盘余量)由本机设置控制，跨设备接力须按接手设备重新预检。容量计算在 core/storage.go，上传前复核在 lib/project_storage.dart 和 lib/transport.dart，落盘检查在 assets/runner.py。修改后运行 test/project_storage_live_test.dart、test/project_safety_test.dart 和 test/test_storage_reserve.py。回环测试只在真实磁盘超过测试门槛时向下限制只读报告并记录原数值，不填满磁盘。

项目发布、独立远程连接、常驻标签和文件直传已合入默认分支 `main`（`0bc9cd8`）。请从 [v0.1.0-preview.5](https://github.com/fz51/ReleaseDeck/releases/tag/v0.1.0-preview.5) 或包含该合并记录的较新提交接续，先核对提交和工作区状态。旧的 preview-4 缺少这些入口。Mac 更新接入和发行前门槛见[签名更新与验收](macos-update.md)。

先读 [README](../README.md)、[首次验收](acceptance.md)、[构建与测试](build.md) 和 [远端发布约束](runner.md)。按[项目发布与验收](project-release.md)理解操作范围。以项目包为发布主体，单个服务实例为执行单元。桌面与手机共用 Flutter 客户端。当前主机适配 Linux SSH、SFTP 和 Python 3.9+。

- 单文件权限收紧的界面与策略见 lib/server_permissions_dialog.dart、lib/server_permissions.dart。保留当前目录对象校验、跨入口保护、只读句柄 FSETSTAT 以及未核实写入门禁。用 test/server_permissions_*、test/server_listing_* 和 test/server_target_live_test.dart 复测。不要自动重发先前的确认，已发出但未确认的操作不可自动恢复旧权限。
- 项目排障从 lib/server_target.dart、lib/server_target_panel.dart 和 lib/server_page.dart 接续。先运行 test/server_target_*、test/overview_retry_test.dart、test/project_preflight_page_test.dart 和 test/widget_test.dart。保留工作台、项目总览、计划详情三入口的授权隔离，特别是多个现场使用同一 SSH 账号、握手期间撤权后重信及原任务再核验。test/server_target_live_test.dart 通过临时只读用途的 SFTP 账号实际操作总览、部署目录、摘要与服务日志。
- [SFTP 上传](local-core.md#sftp-上传的分段检查与读回)与下载共用 lib/server_transfer_stream.dart。已批准分段在发送前核验，整件发送流及远端暂存内容分别核对。保留超出核心容量的原单件兼容路径，不允许核心异常时降级。
- [SFTP 下载](project-release.md#按摘要下载远端文件)从 lib/server_transfer_stream.dart、server_files.dart 和 server_page.dart 接续。保留本列表摘要、保存授权、不可覆盖和结果待核实的约束。运行 test/server_download_stream_test.dart、test/server_download_integrity_test.dart、test/server_batch_loopback_test.dart、test/server_files_page_test.dart、test/server_progress_test.dart。截图专项用 RELEASEDECK_CAPTURE_SFTP_TARGET=1 运行 test/server_transfer_target_test.dart，依赖 test/capture_helpers.dart 所述的本地字体。性能测量见[本地核心](local-core.md#sftp-下载与本机复核)。
- 远程文件核对从 lib/server_checksum_dialog.dart、lib/server_checksum.dart、lib/core_stream_digest.dart 和 core/stream_digest.go 接续。至少跑 test/server_checksum_*、test/core_stream_digest_test.dart、test/core_diagnostic_test.dart 和 Go race。使用隔离的 SFTP-only 服务验证有序读取、撤权、空文件、取消和目录变化，桌面另测文件选择器焦点及等长改写。
- 项目发布的 ZIP 预检见 core/deployment_zip.go、lib/project_release.dart 与 assets/runner.py。修改时运行 test/core_deployment_test.dart、test/project_archive_loopback_test.dart 和 test/test_runner_storage.py。需同时核对坏包在认证前阻断、同长替换、同卷与异卷、容量不足后保留原版本及旧离线请求。
- 项目任务记录见 lib/project_task_history.dart。先运行 test/project_task_*，确认换主机、授权变化、删除项目、重复或旧记录和缺包时的行为。观察缓存只能帮助定位，不能替代授权或远端证明。
- 文件收发记录与「选用原件」见 lib/direct_history.dart 和 test/direct_history_test.dart。加解密需要同时核对 test/direct_codec_native_test.dart、Go 的 race 测试、原生 ABI 和早期客户端。发布前再用真机跨设备互传、切网、中断及校验。
- 通用 JAR 本机构建见 lib/java_sources.dart、lib/java_build.dart、lib/java_build_dialog.dart 和 core/jar*.go。修改后用完整 JDK 同时复验两种核心调用、界面与项目发布，见[构建说明](build.md)。只允许交互选择可信源码，不能让导入清单指定本地命令。
- Linux 运行概况见 lib/server_overview.dart 与对应面板。使用隔离 SFTP 合成 procfs 文件，覆盖声明长度为零的文件，不使用实际业务主机。与服务器端的发布健康检查分开验收。
- [SFTP 文件导航](project-release.md#文件导航和快捷键)的路径栏、键盘作用域和宽屏表格在 `lib/server_navigation.dart`。右键、长按和条目按钮复用同一组操作。用 `test/server_navigation_live_test.dart` 回环验证单个独立连接的复制、切换与刷新。测试夹具主动新增一个文件，其余阶段核对目录树、摘要、权限与时间戳不变。
- SFTP 预览见 lib/server_preview.dart 和 test/server_preview*。应验证未获授权、内容改变、密钥、二进制和断线时不能复制。目录直传见 lib/direct_folder.dart 和 test/direct_folder_test.dart，保持快照与首次摘要绑定，收件方不自动解压。
- `lib/deck.dart` 定义项目、环境、现场、服务、实例标识及主机信任。旧目录保持原名称摘要，新增具名实例另加稳定实例编号。环境编号用于分组，部署范围编号用于定位目标，现场编号关联不同环境的同一客户。共享现场改名走 `Project.withSiteName`。调整模型时运行 `test/identity_test.dart`、`test/site_identity_test.dart`、`test/site_exchange_test.dart` 和 `test/project_sites_loopback_test.dart`。
- `lib/release_manifest.dart`、`manifest_editor.dart` 和 `release_library.dart` 处理离线项目包和本地缓存。`static_site.dart` 负责本机静态目录打包。`project_release.dart`、`project_page.dart` 实现预检、串行发布和精确回退。`offline_plan.dart` 和 `tools/offline/` 共用任务标识计算规则，跨语言约束见[单机离线操作](offline.md)。变更时运行 `test/offline_interop_test.dart`，同时复测 `test/test_offline_*.py`。安全回归包含 `test/project_release_test.dart` 与 `test/project_safety_test.dart`。
- [多主机终端对照](project-release.md#多主机终端对照)见 lib/server_workspace.dart、server_tab.dart、server_page.dart 和 interactive_terminal.dart。按标签与连接代数校验选择，2 至 4 格都复用原 PTY，切换前同步冻结旧端。观察端不发输入、状态应答或尺寸。项目目录和日志快捷操作只在单页提供。
- 测试时按[构建说明](build.md)配置 RELEASEDECK_SSH_TEST_PYTHON，运行 test/server_workspace_test.dart、test/server_target_page_test.dart、test/server_split_loopback_test.dart、test/server_grid_live_test.dart 及 test/terminal_keys_test.dart。四端回环只在 127.0.0.1 启动临时 SSH 服务，逐个核对首次指纹，只响应固定测试信号，不执行系统命令。核对 serverGridLive 事件中首次确认 4 次、重连 0 次和断线不接管。导图前把 NotoSansSC-{Regular,Bold}.otf 与 NotoSansMono-{Regular,Bold}.ttf 放入 build/workbench-captures，设置 RELEASEDECK_CAPTURE_SPLIT=1 和 RELEASEDECK_CAPTURE_GRID_LIVE=1。Flutter 测试使用 Windows 主题，仍需在原生系统验收高 DPI、输入法和多显示器。
- `lib/server_workspace.dart`、`server_page.dart` 和 `server_connection.dart` 管理独立主机与多会话，`interactive_terminal.dart` 连接交互式 PTY，`server_files.dart` 与 `server_entries.dart` 处理 SFTP，使用标准不覆盖改名语义。`server_logs.dart` 维护内存游标和分块脱敏，日志显示增加 `log_redaction.dart`，不改写原始传输文件或终端数据。
- `direct_page.dart`、`direct_nickname.dart`、`direct_nearby.dart`、`direct_transfer.dart` 和 `direct_batch.dart` 处理私网公告、双方核对、加密直传与逐件回执。回归运行 `test/direct_batch_test.dart` 和 `test/direct_page_test.dart`。直传和 SFTP 下载共用 `file_publish.dart`，不允许覆盖已有文件。独立连接和直传均不要求已有项目。
- `workspace_exchange.dart` 与 `workspace_exchange_page.dart` 负责迁移。先跑 `test/operator_handoff_test.dart` 验证空白设备接手，再用 `test/project_release_test.dart` 复现失败恢复和 HTTP 版本错误。签名接力码只用于主动安全停止，切勿在异常中断后自动重发。
- `lib/main.dart` 管理工作台状态与断线核对。`workbench.dart` 和 `activity.dart` 显示运行摘要、变更记录和日志。`project_overview.dart` 按现场对照实例，`settings.dart`、`preferences.dart` 和 `workspace_defaults.dart` 处理本机偏好和启动目标，`updates.dart`、`update_panel.dart` 负责公开发行查询与校验下载。
- `tools/winupdate/` 提供 Windows Ed25519 验签和客户端退出后的替换流程。未固定生产公钥，默认禁用安装。临时密钥仅供隔离测试。`tools/windows_e2e/` 只用于独立 Windows 测试账号，执行方式和判定见 [Windows 更新与恢复](windows-update.md)。预览更新限于校验下载，首次迁移须独立手动安装。macOS 沙箱只允许读取用户选中的文件。
- `lib/transport.dart` 负责 SSH 与制品传输，`assets/runner.py` 在主机上执行。真实 SSH 回环、界面和执行器测试位于 `test/`。
- `.github/workflows/preview.yml` 在主分支运行自动验证，预览标签触发多端构建与预发布。可对单个平台独立补建。请用隔离测试资源，避免接入真实业务服务器或提交私钥、口令和主机信息。

## 日常操作的回归入口

项目包复核原路径、直传追加重名与远端配置副本见 `test/bundle_replacement_test.dart`、`test/direct_selection_test.dart` 和 `test/server_draft*_test.dart`。配置副本沿用现有预览、权限和授权范围。原文件只读，写入与其他 SFTP 目录变更共用待核实门禁。`RELEASEDECK_CAPTURE_DRAFT=1` 可让 `server_draft_live_test.dart` 输出两种尺寸的应用截图，字体准备见 `test/capture_helpers.dart`。只在隔离环境运行，禁止改为真实服务器。

- 单实例确认与项目上传共用本机 SHA-256 复核。改动前后运行 `test/deployment_*_test.dart`、`test/transport_test.dart`、`test/core_stream_digest_test.dart` 和 `test/workbench_integration_test.dart`。验证认证期间换包、确认后内容变化、断线、清理与禁止提前派发。
- 独立连接改动请跑 `test/server_sftp_revocation_test.dart` 和 `test/server_reconnect_test.dart`。使用真实回环确认撤销重信、删主机、变更账号或端点后不接收迟到目录，F5 不再读旧连接。
- Windows 离线验收脚本使用受审的完整 vendor。运行 `test/test_windows_e2e.py` 需要 PowerShell 7.3+ 才能覆盖真实复制路径。另跑 `test/windows_update_e2e_test.dart`。新程序实际接替和恢复仍按 Windows 手册单独验证。

- 文件差异入口复用 `server_page.dart` 的目录对象、会话代次与授权复核。界面见 `server_compare_dialog.dart`，模型和本机只读边界见 `server_compare.dart`、`server_compare_local.dart`，Go 行序列算法见 `core/lines.go`。两个源必须分别核对原字节，不能只检查脱敏文本或大小和修改时间。回归 `core_lines_test.dart` 与 `server_compare*_test.dart`，另查预览、摘要、权限和重新连接。测试截图开关为 `RELEASEDECK_CAPTURE_COMPARE=1`。

- 选包走 library_page.dart、library_diff.dart 和 ReleaseLibrary.verify。底层 core/bundle.go 流式计算，验收时保留核验后同长篡改的用例。确认是清单原序，不是拓扑排序。项目检索和常驻操作栏见 project_plan_view.dart。test/project_preflight_page_test.dart 覆盖过滤和生产范围。
- 批量上传见 server_upload.dart。必须保留准备、逐件提交前、发布前的原摘要约束与授权复核，实测 test/server_upload_loopback_test.dart。文字直传使用独立加密消息，必须保留跨模式拒绝和显式同意，回归 test/direct_text_security_test.dart 与 test/direct_text_page_test.dart。
- 下载后离线复核和交接前的复验见 updates.dart 与 update_panel.dart。test/update_readiness_test.dart 覆盖签名请求中途改包。没有固定生产公钥时安装仍须关闭。

- 预检用 core/batch.go 和 ReleaseCore.digests。测试批量摘要、指纹替换、关闭再开启缓存与两主机实际重叠。单独运行 test/project_parallel_loopback_test.dart 时请指定 SSH 测试解释器。只允许已授权的只读状态并行。不可将并行开关扩展到部署、恢复或回退。
- SFTP 批量下载见 server_batch.dart 和 server_batch_dialog.dart。保留当前会话约束、同名不覆盖、待核实不重试和落盘核验。直传界面用 direct_progress.dart 的数据阶段单独计时。test/direct_progress_live_test.dart 在加密回环中驱动两端真实页面。复验入口见[项目发布与排障](project-release.md#验收证据与缺口)。

- 本机异常续发不能靠任务编号授权。修改 ProjectRun 时区分本机初始计划签名和主动跨端接力码。必跑 test/project_recovery_loopback_test.dart、test/project_safety_test.dart、test/project_page_test.dart，覆盖未决请求、同版本不同修订、确认后另一端推进、上传中上游失效及历史签名兼容。
- SSH 重连需复核双来源指纹和最新主机定义，禁止迟到事件进入新连接。直传复用必须保留首次摘要和回执语义。检查 test/server_reconnect_test.dart、test/server_capabilities_test.dart、test/direct_queue_test.dart、test/direct_segments_test.dart。

- 「按服务拆包」由 `release_scope.dart` 读取 Go 原清单的上游集合。新包独立持有按原序核验的制品副本。原包只在当前页面另存一份引用，拆包不续用预检、接力码或历史任务。保留 `release_scope*_test.dart` 的目标冲突、跨设备核对和双端真实 SSH 回归。暂存复制和 Go 落盘校验见 `release_manifest.dart`、`release_stage_test.dart` 及 `tools/benchmark_stage.dart`。
- 基于原包更新走 `release_revision.dart`，不要把本地版本标签当成目标运行事实。回归 `test/revision_loopback_test.dart`。未提交过的实例在跨设备核对时没有本批回执。总览的匿名交接逻辑见 `overview_results.dart`。
- 终端查找见 `terminal_search.dart`。收藏见 `server_bookmarks.dart`，测试须覆盖同一端点撤销后重新信任相同指纹。直传重名策略由接收端的 `direct_save_plan.dart` 决定，须保留 RD1/RD2 帧及不覆盖保障。
- 更新复查由 `main.dart` 的工作台维护。旧设置保持仅启动时检查。升级助手的候选目录期望摘要从已核验 ZIP 字节派生，测试 `tools/winupdate` 时保留默认和 acceptance 两种构建。

## 后续开发建议

先看[本轮验收缺口](project-release.md)。首验 Windows x64 的解压启动、首次配置、连接、窗口缩放和重启。五端均需在同一审查提交验证，审查通过前不打标签、不公开发布。改动前后均运行对应测试，关键约束写中文注释。用可复现步骤、实际执行结果、提交和构建链接记录进度。没有真机或真实 systemd 验证时请明确标注。

手机可直接连接主机。电脑关机时，只要手机有目标配置、可用凭据和连通主机的网络，就可独立查询和回退。发布新版本需手机能读取本地制品。账号与多端同步尚待开发，后续需验证版本冲突、设备撤销与离线行为。部署凭据应只留在设备上，远端成功记录以对应部署目标为准。灰度当前表示独立目标，比例调流需另行设计。独立的局域网直传与远程连接也是产品功能。数据库客户端和独立笔记不在范围内。

## 在新环境接续

新建云端开发任务时可发送以下内容。

> 请先确认源码包含 lib/project_release.dart、lib/server_page.dart 和 lib/direct_page.dart，从已交付的审查提交继续。先读 docs/handoff.md，核对本轮改动并复现验收流程。优先修复影响多环境发布和回退的真实问题，补自动化测试，记录验证结果和构建链接。不要连接实际业务主机或发布新版本。

[GitHub Actions](https://github.com/fz51/ReleaseDeck/actions) 展示已提交代码的自动测试与打包。新开发任务的讨论和进度保留在启动该任务的会话中。
