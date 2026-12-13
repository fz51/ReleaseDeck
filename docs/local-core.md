# 本地 Go 核心和 Flutter 前端

用户选择 Windows 或 Linux 桌面上的服务包时，客户端只把本机文件名与预期长度写入随应用安装的 Go 进程。Go 从文件系统读入数据并计算 SHA-256，返回小型结果。预检、提交和接力前重新核对。移动端与 macOS 保留相同的协议，在应用内调用原生库。电脑关机不会影响手机在前台独立使用。

设置 → 设备与终端 → 检测发布核心，会用两个虚拟服务检查顺序、用虚拟卷检查空间计算、用两组行编号检查对比操作，并用三字节临时文件同时检查整文件、损坏 ZIP 的拦截和直传分段摘要。另在一次性测试会话中往返加解密并拒绝改过的帧。检测成功只说明当前进程能调用本地核心，SSH、业务服务和发行签名须另行验证。文件读写仍受系统和沙箱权限限制。

## 迁移到哪里了

| 环节 | 现行实现 | 关键约束 |
| --- | --- | --- |
| 选择制品，预检和提交前核验 | Go 标准库流式 SHA-256 | 不将大块数据经 JSON 或 FFI 往返传输。文件类型、长度、标识或时间变化时停止 |
| 本机 Java 编译结果 | Go 在同一文件句柄上计算摘要、校验 ZIP 布局与 CRC、清单入口、类名、目标版本和 main 方法 | 仅用于应用从源码构建的简单 JAR，不要求外部打包的应用符合该受限格式 |
| 批次空间 | Go 按顺序计算每卷前序保留量、暂存或解压峰值及扣除最低余量后的差额 | 每批至多 256 项，跨批延续已核实的版本占用。只发送匿名数字标识和字节数。客户端拒绝残缺或矛盾的回执，执行器复查实际容量 |
| 发布依赖、执行顺序和间接上游 | Go 按清单稳定排序，返回每个服务所需的全部上游 | 提交前与原版清单的顺序核对。目标映射、旧请求号和摘要保持不变 |
| 直传前准备、收件落盘、更新包落盘 | 发送前 Go 一次读出整件和分段摘要，接收和更新复核用整件摘要 | 取消时收尾子进程，应用内库返回后丢弃已取消的结果，不提交或继续安装 |
| 直传文件加解密 | 4 KiB 起的文件交给 Go 作帧认证和流式摘要，小文件和文字正文由 Dart 处理 | 通过本机二进制接口，不改变对端协议 |
| 本机暂存、按服务拆包 | Dart 分块复制，Go 对关闭后的全部副本按原序批量核验 SHA-256 | 源文件前后检查。取消或校验失败时整批清理。一次最多并行复制 4 件小文件 |
| 导出包、导入包 | Dart 调度有界复制，Go 逐件计算复制流的 SHA-256，再复核已关闭的包或提取副本 | 每次导入或导出复用一个流式工作单元。取消后不交付未提交的副本 |
| 项目与单实例发布上传 | 确认前固定制品 SHA-256，上传时 Go 按实际送入 SFTP 的缓冲区重新计算 | 上传内容与确认值不一致时不派发发布请求 |
| 审批、认证、实例级状态机和断线后核对 | Flutter 页面及 Dart 会话层 | 项目控制请求不携带 SSH 账号、口令、私钥或任意命令 |
| SFTP 配置对比 | Dart 复核来源并脱敏，Go 对本次临时行编号求最短插入删除序列 | 不传文本、凭据或文件路径。快照不一致时不展示结果 |
| SFTP 上传 | Go 逐段比对批量上传清单，复核实际发送流和远端暂存件 | 单件不超过 2 GiB 时使用 Go 完整核验，分段确认不替代逐块授权 |
| SFTP 下载 | 受限并发读取并按偏移拼接。单件不超过 2 GiB 时，由 Go 计算流摘要，独立复核暂存和最终文件 | 更大的单件保留 Dart 有界读取与复核。批量单件仍上限 2 GiB |
| SFTP 文件核对 | Dart 调度已授权会话的只读请求，Go 计算流式 SHA-256 | 无 shell，无远端临时文件。Windows、Linux 另可选择本机原件双读对比 |
| 远程操作 | 现有 SSH/SFTP、Linux Python 执行器 | 锁、修订、幂等、运行版本、恢复语义不变。客户端退出不保证整批后台完成 |
| Windows 安装 | 独立 Go 验签与替换助手 | 新候选包须带核心。原有无核心安装可保留作恢复。没有正式公钥时仍拒绝自动安装 |

远程会话、直传配对、网络 I/O 和本地状态机尚在 Dart 侧，迁移将以现有行为和安全回归为依据。界面只展示当前可用的连接能力。设备间协作不需要常驻控制台。

## 暂存性能复验

在 Windows 或 Linux 构建桌面版 Go 核心后，把 `tools/benchmark_stage.dart` 编译为同目录的 AOT 程序。基准会生成专用临时文件，覆盖两件各 8 MiB 加 17 字节和 32 件各 32 KiB 加 3 字节的项目。每组首轮预热，默认再测五轮。只记录 `ReleaseBundle.fromFiles` 复制并核验的时间。计时后独立核对每一份副本、源文件、清理结果和等长篡改拒绝。应在同一设备交替测量两个提交，保留所有输出。此处不含网络、SSH、ZIP 解压、导出和部署时间。

```sh
python3 tools/prepare_core.py
dart compile exe tools/benchmark_stage.dart -o .dart_tool/rd-test-core/bench-stage
.dart_tool/rd-test-core/bench-stage 5
```

## 进程及库

- Windows x64 和 Linux x64 从主程序所在目录加载 `ReleaseDeckCore.exe` 或 `ReleaseDeckCore`。常规请求每次用一个子进程，标准输入一条 UTF-8 JSON 后关闭写端。标准输出只能有一个结果，正常执行需空错误流和退出码 0。无网络监听、全局服务、环境中的令牌或临时命令行文件路径。不能找到或执行核心时禁止继续。保留完整的安装目录。
- Android API 21 起，Gradle 用 NDK 为指定 ABI 构建 `libReleaseDeckCore.so`。iOS 12 起、macOS 13 起，Xcode 将 Go 静态库链接到 Runner。macOS 的最低版本为适配 Go 1.27 已从 10.14 调整，旧系统不能使用此构建。Apple 使用 `DynamicLibrary.process()`，Android 仅打开同包库。库由独立 Dart isolate 调用，导出的 `RDHandle` 与 `RDTransform` 使用固定 32 位长度和调用方分配的缓冲区，未跨调用保存指针。
- 文件路径只在本机传递。客户端先检查文件类型、解析父目录，保留末级文件以拒绝链接。桌面 Linux 和 Windows 以目录句柄核对路径，Windows 仅接收规范本地盘路径。Android 和 Apple 只打开系统允许访问的文件，避免枚举父目录。文件读前读后均检查，不能阻止同账号恶意写入。因此仍须校验写入包和最终上传的字节。
- 手机后台执行受操作系统限制。切回前台后应重新核实已经提交的发布请求，禁止盲目重发。直传中断需先核对已收文件，目前没有按字节断点续传。

## 版本 1 JSON 协议

请求和响应分别不超过 64 KiB。输入使用严格 JSON，拒绝重复键、错误字段、非法 Unicode、超限和额外对象。合法业务错误只返回固定错误码，不回显路径或输入内容。

```json
{"v":1,"op":"plan","deps":[[1],[]],"sizes":[1,2]}
{"v":1,"ok":true,"order":[1,0],"dependencies":[[1],[]],"total":3}
```

下标从零开始。服务 0 依赖服务 1，先部署后者。最多 64 项，每项 1 字节到 2 GiB，总计不超过 8 GiB。拓扑排序遇到多个可选项时，先处理原清单里最靠前的一项。下游提交前仍需对所有上游实例逐一核对。

```json
{"v":1,"op":"sha256","path":"/absolute/path/sample.bin","size":3}
{"v":1,"ok":true,"sha256":"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad","size":3}
```

例中内容为 `abc`。摘要接口可检查空文件，发布清单仍拒绝空制品。完整输入结构见 `core/`，客户端协议适配见 `lib/core_engine.dart`。

文本对比对每个不同的显示行分配本次比较内唯一的正整数。左右复用同一张表。以下例子表示先删除左侧第一行，保留相同的一行，再添加右侧最后一行。

```json
{"v":1,"op":"lines","left":[1,2],"right":[2,3]}
{"v":1,"ok":true,"steps":[-1,0,1]}
```

每侧可为空数组，最多 4096 行，编号为 1 到 8192。Go 先去掉共同前缀和后缀，用最长公共子序列计算最短插入删除序列，等长方案优先删除。中间部分只保存两行分数和每格两位的方向，最大方向表为 4 MiB。Flutter 线性核验响应中的每步操作、保留行相等性及两侧完整消费。行末换行符由前端单独比较。用 `go -C core test -mod=vendor -run '^$' -bench Lines -benchmem .` 检测最大差异输入，耗时不含远程文件读取或桌面进程启动。

桌面本机编译后的 JAR 以如下请求交给核心。响应包含 v、ok、sha256、size、classes。请求不带源码、编译参数或可执行文件路径。Go 不调用 JVM，不解压到磁盘，也不运行归档内的代码。解析有大小、条目数与类数限制。它只验证特定结构，不提供完整的 JVM 字节码验证或代码安全证明。

~~~json
{"v":1,"op":"jar","path":"/absolute/path/app.jar","size":1024,"main":"demo.Main","release":17}
~~~

直传发送方将请求里的 `op` 改为 `segments`，要求文件为 1 字节至 2 GiB。响应在整文件摘要之外包含 `segments` 字段。每连续 2 MiB 计算一份 SHA-256，末段按实际长度处理。按文件顺序拼接 32 字节二进制摘要，再统一做标准带填充 Base64 编码。最多 1024 段，索引原始内容最多 32 KiB。接收端无需知道发送方的分段策略。

连续多件不超过 2 MiB 的小文件改为共用一次 batch 核验，每组不超过 8 MiB，按选择顺序报告进度。每件只含一个分段，其分段摘要即全文 SHA-256。跨段文件继续通过 segments 一次读出两种摘要。两条路径在发清单前仍要复查原文件，正文发送时校验实际读到的段，逐帧核实源文件状态，接收端关闭暂存文件后独立复读。

### 直传帧的本机接口

网络仍使用 RD1 或 RD2 配对，两端认证后才接收清单，明确接受后才发正文。文件帧的明文最多 64 KiB，方向和递增序号决定 nonce。每一帧都要等待对方确认。下一帧前复查源文件，完成时同时检查实际收发的字节、末帧确认与本机落盘。暂存文件关闭后单独用 Go 复算，再以拒绝覆盖的方式提交。协议未引入滑动窗口，往返延迟仍会限制无线网络吞吐。

发送方只在本机提前封装同一个已核验分段里的下一帧。收到当前帧回执后，才检查取消状态、源文件类型、长度及时间并写出下一帧。提前封装不会提前更新发送进度。未收到确认、认证出错或用户取消时整条会话作废，已分配的帧序号不会复用。最后一帧确认后还会关闭源文件，紧靠保存请求再次检查源状态。这些检查不锁定源文件，无法防御有权限伪造文件元数据的写入者。

单个编解码器在本次连接内保留一片请求缓冲，最多为一个 2 MiB 分段加 41 字节。传给 Go 的始终是本次请求的实际长度。返回前覆盖已使用的请求范围，每个响应仍独立。Go 一次分配密文或明文及其摘要后缀，接收端写完每帧、发送端用完分段后均覆盖对应视图。此举减少了临时副本，系统缓存、运行时和加密库的内部副本不在清理保证内。

**本机信任边界发生变化。** 4 KiB 起的文件和较大的文件清单使用随包 Go 核心。配对、用户授权、帧序号和收发状态由 Dart 管理。与早期 Dart 实现相比，此路径会把本次直传派生的临时对称密钥、nonce 和单帧数据交给同一安装包内的 Go 组件。不要替换或混用不同构建的核心。SSH 凭据、配对码、更新签名私钥不传给该接口。小文件、控制信号和文字正文继续在本机 Dart 层加解密。设备直传的配对信息和会话密钥不进入命令行、环境、日志或持久记录。

- Windows 和 Linux 使用固定参数 `--direct-v1` 启动本会话的专属子进程。只用匿名管道，不开放端口。先确认进程返回四个 ASCII 字节 `RDC1`，随后才写入帧。请求与成功响应都带额外的四字节大端长度，单次最多一个请求在途。发生错误时关闭通道，不重试认证失败的帧。
- Android、iOS 和 macOS 通过单独的 `RDTransform` 同步接口处理数据。专属 Dart isolate 在本机调用结束后释放缓冲。取消时丢弃迟到的结果。没有使用跨调用的 Go 指针、全局密钥表或后台服务。
- 下表为本机专用二进制格式。每条请求以 `RDC1` 和一个操作字节起始，后接表中的输入。成功响应只含表中结果。整数均为大端。此格式不会作为新的设备间协议发给对方。

| 操作 | 输入 | 结果 |
| --- | --- | --- |
| 1、2 | 32 字节密钥、24 字节 nonce、明文或密文 | XSalsa20-Poly1305 加密或验证解密。密文为 16 字节认证标签加数据 |
| 3 | 32 字节原始 SHA-256、1 字节至 2 MiB 的文件段 | 匹配返回一个字节 1，不匹配返回一个字节 0 |
| 4、5 | 密钥与 nonce 后追加两个 uint32（已处理字节数、整件长度）、108 字节本机续算状态，再接操作 1 或 2 的数据 | 与原加解密结果完全相同，后附非末帧的 108 字节状态，或末帧的 32 字节整件 SHA-256 |

每件文件重新从全零状态开始。非末帧明文必须为完整 64 KiB，末帧恰为剩余长度。续算仅使用 Go 标准库的 SHA-256 序列化形式，检查状态长度和已处理字节数，不跨构建保存。接收端先认证再续算，认证失败不返回任何明文。对照 `test/direct_codec_native_test.dart`、`core/transform_file_test.go` 和原生 C ABI 向量做复验。

桌面收到完整响应后，管道将这次专用的缓冲交给调用方。加密时重用本机的四字节长度前缀，发送前按实际密文长度改写，排除摘要续算状态。应用内库不假设存在前缀。测试逐帧与旧实现比对，并保留帧到下一次调用与关闭之后再核对。接收完成写入后清理本帧原生明文，取消时不再通知后续进度。详见 test/direct_frames_test.dart。

### 批量核验本地文件

项目包、发版预检和文件直传批量选取本地制品时，客户端按输入顺序固定文件及长度。提交 Go 前，以及所有批次完成后，客户端分别核对当前路径和文件属性。每轮最多同时核对相邻四项，按原顺序交接结果。发生取消、属性变化或读取错误时，等待已开始的一组完成，后续组不再启动，不交付部分结果。

并行范围仅限本地元数据。Go 仍用至多两个工作协程核算内容，每批的路径与大小上限不变。此过程不增加网络连接数。前后检查不能锁住源目录，上传与交付时仍需核对实际字节的 SHA-256。可用 `test/core_metadata_parallel_test.dart` 复测乱序完成、等长改写及取消后的收尾。

### 发布上传与确认

单实例入口从文件选择器取得路径后先调用 Go 的整件摘要。确认框显示目标、制品大小、完整 SHA-256 和版本。复用其他环境的成功制品时，重新核对原件并锁定原版本。找不到文件或摘要改变时须重新选择。项目发布使用项目清单固定的摘要。

客户端检查文件类型、大小、修改及状态变更时间。上传每批最多 512 KiB。先让 Go 成功接收首个摘要窗口，之后在等待当批 SFTP 回执时按顺序核对剩余窗口。两侧都完成才更新进度。每次上传只使用一个本地二进制通道，通过操作 6 传递每个 128 KiB 窗口及其续算状态。此通道没有 SSH 凭据、主机和本地文件名。遇到断线、核心失败、文件变化或写入失败时停止，不继续下一批。

上传完成不代表已发布。确认后如发生等长替换，即使手工恢复修改时间，实际上传摘要与批准值也必须完全相同，才能调用远端变更。若发现不一致，客户端在连接仍可用时清理该请求独占的临时文件。网络断开可能留下暂存件。执行器另行核对落盘内容。单实例成功回执的 SHA-256 与批准值不一致时保留待核对编号。

桌面可将 `tools/benchmark_deployment_upload.dart` 编译成 AOT 程序，放在同一提交的 ReleaseDeckCore 旁运行。每档文件先预热，再交替测量旧版 Dart 和本机 Go 的读文件及核验路径，每种方式 6 次。写入回执在内存中模拟，4 毫秒计时器的间隔受系统调度影响，结果不代表网络吞吐或实际帧率。真实上传另见 `test/deployment_upload_live_test.dart` 与 `test/deployment_review_test.dart`。

### 独立远程连接的后台处理

「远程连接」中每个标签只在用户连接后启动一个专属 Dart isolate。SSH 握手、密钥解析、加解密、SFTP 协议和终端流解码在该 isolate 内完成。客户端仍负责确认主机身份、管理本次目录和条目的授权、处理本机目标与展示进度。Go 负责大块数据的核验，接收有序字节或受控的本机核验请求。登录密码、SSH 私钥和 PTY 输入均不发给 Go。项目发版使用的 SshTransport 保留原先的每请求独立连接。

- 后台完成密钥解析后须等待原会话允许才开始连接。主机指纹的答复带有本会话的编号。用户取消时立即停止接收回复，新会话使用新端口和新编号，不能沿用旧授权。连接关闭时先释放网络资源，无法响应时使用独立的退出时限。
- 每会话最多有 64 个未完成文件请求和 32 个文件或目录句柄。目录按需取页，文件读取按偏移匹配。一次上传只交付待发送的视图，不能携带同一缓冲区的未批准数据。服务端明确拒绝时仅保留 SFTP 状态码。中断和超时仍按未确认处理。
- 终端分别解码标准输出和错误输出。每路等待收到回执才继续发送。等待界面订阅或暂停时，累计约 64 Ki 个字符后停止发回执，恢复时再继续。通道正常退出时等到两路数据排空，SFTP 可以继续使用。
- 断开后，应用以本地目录状态为准清理自己创建的下载暂存。逐级检查目录并拒绝经过符号链接。已交付的成品保留，复核未完成时提示核实。远端上传暂存的处置仍须通过已授权连接。

复核时设置好 `RELEASEDECK_SSH_TEST_PYTHON` 和本机核心，按 [构建说明](build.md) 准备离线字体。下列测试只使用临时文件和本机 SSH 夹具。

```sh
flutter test --no-pub --reporter expanded test/server_capabilities_test.dart test/server_worker_loopback_test.dart test/server_download_integrity_test.dart
RELEASEDECK_CAPTURE_SFTP_RESPONSIVENESS=1 flutter test --no-pub --concurrency=1 --reporter expanded test/server_download_responsiveness_test.dart
```

第一组覆盖指纹回复迟到、双会话并行下载、拆分的 UTF-8 终端输出、关闭连接及下载清理。第二组在 1280 × 720 的应用窗口中实际点击取消，等待原条目恢复可用，在同一连接重新确认并完整下载。记录的耗时包含回环服务和测试调度开销。四张截图位于 `build/workbench-captures/sftp-responsive-*.png`。另用 test/server_download_benchmark_test.dart 的 4 毫秒定时器记录最长间隔及超过 16 和 50 毫秒的次数。定时器结果只用于衡量客户端事件处理延迟，原生设备帧率还需另测。

### SFTP 只读摘要

当前文件列表和主机授权由 Flutter 端复核。每次发起最多八个 16 KiB 读取，按请求顺序合并成一个不超过 128 KiB 的窗口。处理完本窗才读取下一窗，末尾再试读一字节检查 EOF。每次等待最多 15 秒，远端核对总时限两小时。取消、授权撤销或目录变化后不显示迟到结果。

桌面管道和嵌入式 RDTransform 复用二进制接口。RDC1 操作 6 是无密钥 SHA-256，头部依次为魔数、操作号、32 位大端偏移与总字节数、108 字节状态，随后是原始窗口。首窗状态全零，非末窗固定 128 KiB，响应为本机 SHA-256 状态。双方校验状态版本、累计长度与零填充。末窗响应只有 32 字节摘要，空文件用一个空首窗。状态不发往对端，不接受对端提供的状态，也不写检查点文件。状态结构不能证明来源。Go 核心只接收有序字节，不接收连接信息、SSH 凭据或远端路径。

### SFTP 上传的分段检查与读回

- 已确认清单的批量上传先读取一个不超过 2 MiB 的分段。Go 本机核心通过 128 KiB 窗口连续计算这段实际字节的 SHA-256。整段与清单一致才允许发送，失败会停止当前文件和后续项目。每次写入最多 64 KiB，仍逐块检查当前授权。
- 另一路摘要覆盖收到 SFTP 写入回执的完整字节流。传输完成后，在同一会话上读回远端暂存件核对摘要和 EOF。带有清单时，在最后一次进度回调之后，还会重新打开待发布的路径并再次核对。只有全部符合后才能重命名。
- 不超过 2 GiB 的文件由 Go 处理发送流和读回摘要。超过 2 GiB 的无清单单件保留原有 Dart 分块核验路径，没有扩大批量限制。核心失败时直接停止，不尝试更换核验方式。分段、发送流和读回各自使用独立的摘要状态。
- 复验入口为 test/server_upload_stream_test.dart、test/server_upload_digest_loopback_test.dart、test/server_upload_loopback_test.dart 与 test/server_files_test.dart。使用合成制品及回环 SFTP。测试在首段发送中改写尾部并恢复修改时间，检查没有将变化的尾段提交到远端。另有读取首个校验窗口时取消、清理及重试。

### SFTP 下载与本机复核

Dart 保管登录凭据、处理 SFTP 通道、执行授权检查及本机无覆盖发布。单次最多同时发出八个 16 KiB 的独立读取。每个响应按请求偏移填入同一 128 KiB 窗口。短读只补欠缺部分，拒绝超量、提前结束或声明长度以外的内容。窗口写入和流摘要均完成后再读取下一窗。文件为空时也要核对 EOF 和 SHA-256。RDC1 流摘要请求不包含账号、地址或凭据。

2 GiB 以内的下载使用上述 Go 流式摘要与整文件摘要。核心错误停止传输，不切换到另一套算法。原有超过此大小的单件下载超出核心协议长度范围，继续使用 Dart 分块摘要并重读本机文件。上传路径不受本次下载改动影响。小文件仍有进程启动与文件复核成本。

在两份隔离源码里使用完全相同的 `test/server_download_benchmark_test.dart`，指定本地 SSH 回环解释器并准备好核心后运行下列命令。基准使用一个 SFTP 会话，文件为 2 MiB 加 17 字节。首轮预热，随后 5 轮取中位数。每轮在计时外重新校验内容、文件哈希和暂存清理。计时使用 Flutter 测试运行时，含传输、落盘及该版本自身的验证。回环时延、定时器间隔与界面帧率或用户网络吞吐量无直接换算关系。

```sh
RELEASEDECK_BENCH_SFTP=1 flutter test --no-pub --concurrency=1 -r expanded test/server_download_benchmark_test.dart
```

### 批量核对制品

```json
{"v":1,"op":"batch","paths":["/absolute/path/sample.bin"],"sizes":[3]}
{"v":1,"ok":true,"sha256":["ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"],"sizes":[3]}
```

`paths` 和 `sizes` 等长，1 至 64 项，每项 1 字节至 2 GiB，总计不超过 8 GiB。两个工作协程以内并行读取。同一请求内相同路径和长度只核对一次，结果按输入顺序返回。任一出错则整次失败，不接受部分摘要。客户端按实际 JSON 的 UTF-8 字节数拆分过长请求，前后核对文件状态，全批成功才采用结果。不同文件无法同时冻结，上传时仍须按原清单摘要核验。这个接口仅供本机应用调用。

### 项目制品检查

op 为 deployment 的请求在 batch 的 paths、sizes 之外增加等长布尔数组 archives。客户端按清单文件名决定是否检查 ZIP。Go 对同一路径和长度只分派一个任务，任一位置需要 ZIP 检查时，在读取摘要的同一句柄上按偏移核实 ZIP，不落盘、不执行内容。最多同时处理两个文件。返回原序的 sha256、sizes 和 inspections。普通文件对应 null。ZIP 对应 expandedBytes、files 和 problem，成功时 problem 为空，files 只计普通文件。失败时两个数字均为零，错误码只允许 format、path、conflict、link、limit、unsupported 和 crc。文件访问或元数据变化会使整次请求失败，任何摘要不匹配优先阻断整批。

全部 ZIP 验证成功后，仅在当前任务内按清单 SHA-256 保留已验证的数字。重复预检及提交仍须重算全部摘要。桌面进程与内嵌动态库共用协议和回归样本，见 test/core_deployment_test.dart。ZIP 兼容性限制见[项目预检](project-release.md#上线前检查-zip-和磁盘)。

复测本机工作进程可运行 `python3 tools/benchmark_deployment.py /path/to/ReleaseDeckCore`，请指向本次可信构建。两种方式分别构造相同内容的 128 个文件，共 16 MiB。预热一轮后交替执行五轮，first 每轮重读原件、计算摘要并校验全部 ZIP 条目，repeat 每轮仍读取原件并计算摘要。每次均比对独立预期。计时包含进程启动，不含 SSH、页面、制品生成或远端实际安装。

### RDB1 包内制品核验

清单的 `schema` 与 Go 进程协议的 `v` 分开。没有服务设置升级起点时，清单仍按第一版编码，不增加空字段。只要有一个服务受限就使用第二版清单，在该项 `template` 后追加 `allowedFrom`，其他服务省略此字段。非空数组最多 16 个互不相同的完整版本号。顺序进入规范字节和摘要，匹配时按集合判断。清单版本与字段不符时拒绝。RDB1 前缀、内容顺序和旧任务摘要不变。

Dart 清单、Go 包核验和 Python 离线工具均检查版本字段与格式。在线客户端按现场实例匹配起点，提交到 Linux 执行器时仍绑定预期版本与修订。离线工具在自己的预检和暂存后检查，不请求远端 SSH 会话。

版本 1 的 `bundle` 请求传入本机绝对路径 `path`、包文件总长 `size`、规范化清单 SHA-256 `manifest` 以及清单原序的长度列表 `sizes`。响应返回同一清单摘要、长度列表及按原序实测的 `sha256` 列表。调用方逐项与清单比较，不得把读取成功视为内容匹配。

Go 限制包为固定 40 字节前缀、最多 256 KiB 清单和不超过 8 GiB 的总制品。保留每项 2 GiB、1 到 64 项及独立普通文件的长度限制。验证 RDB1 标记、大端清单长度、清单原始哈希、独立清单摘要及原序分段边界。拒绝重复键、意外截断、额外数据、链接和读取期间变化的文件。读取整包一次，不执行代码，不按包内名称提取任何文件。Flutter 负责独立清单的业务校验和对照结果。该只读核验与下述复制流程分别执行。

导出与提取时，Dart 循环补足短读，每次处理最多 128 KiB 的当前制品字节。同一窗同时写文件和交给本机 Go 核心计算摘要，两者完成才再读取。每次导入或导出复用一个 RDC1 工作单元，逐件重置偏移及哈希状态。复制流请求只携带字节、长度、偏移和本机续算状态，不包含 SSH 配置或路径。关闭后还要分别使用 `bundle` 或批量文件摘要接口重新读取落盘内容，并核对原清单。清单本身的短摘要仍由 Dart 验证。

### 项目包导入导出基准

```sh
python3 tools/prepare_core.py
dart compile exe tools/benchmark_bundle_copy.dart -o .dart_tool/rd-test-core/bench
.dart_tool/rd-test-core/bench 5 all
```

在 Linux x64 执行，保持基准源码、Go 核心和工具链相同。比较老提交时把同一份基准复制进它的 tools 目录。两组负载分别为单件 32 MiB 加 17 字节以及 32 件大小各异的制品。分别计时完整的写包和打开，含复制与复核。每组首轮预热，后五轮取中位数。计时外另行核对包字节摘要、清单及每件提取副本。4 ms 定时器的最长间隔会受系统调度和垃圾回收影响，不能用来推算界面帧率。网络、部署和远端验收另测。

## 复验

使用兼容的 Go 1.24–1.27、本机 C 编译器和项目固定的 Flutter SDK。具体平台见[构建说明](build.md)。以下命令在 Linux x64 仓库根目录执行，Go 使用标准库和仓库中的固定版本依赖。

```sh
go -C core test -mod=vendor -race -count=1 ./...
go -C core vet -mod=vendor ./...
sh core/cmd/deck-ffi/check-linux.sh
python3 tools/prepare_core.py
flutter test --no-pub test/core_engine_test.dart test/core_diagnostic_test.dart
go test -v android/go-core/main.go android/go-core/main_test.go
python3 -B -m unittest discover -s test -p test_apple_core.py
```

在开发机设置真实的 `ANDROID_NDK_HOME` 才能进行四个 Android ABI 的集成测试。Apple 测试脚本验证构建参数，最终还须用 Xcode 运行对应 RunnerTests 以及应用内检测。Windows 需以普通用户核对跨版本切换、保留配置和启动后端。

### 同一输入的桌面基准

```sh
mkdir -p build/core-bench
go -C core build -mod=vendor -trimpath -o ../build/core-bench/ReleaseDeckCore ./cmd/deck-core
dart compile exe --packages=.dart_tool/package_config.json tools/benchmark_core.dart -o build/core-bench/bench
build/core-bench/bench
```

程序在临时目录生成固定的 128 MiB 文件。Dart AOT 原路径、独立 isolate 和实际 Go 进程轮换执行。首轮预热不计，随后六轮全部核对预先独立计算的摘要。Go 用时含进程创建、路径验证和协议通信。报告中位数，并记录 4 毫秒定时器的最大观测间隔。这个指标受操作系统调度和其他负载影响，不能当作 Flutter 帧率。结果只代表该机器缓存命中的本地校验，不能等同于 SSH、磁盘冷读或手机端的加速比。

### 远程文件的本地摘要基准

复用上节同目录的 ReleaseDeckCore，使用 Linux 桌面 AOT 测量本机处理阶段。

```sh
dart compile exe --packages=.dart_tool/package_config.json tools/benchmark_stream_digest.dart -o build/core-bench/compare
build/core-bench/compare
```

对同一份 16 MiB 加 17 字节的合成数据分窗，交替运行 Go 管道与 Dart 分片 SHA-256。第一轮预热，随后各六轮。计时包含管道进程启动、传递和摘要计算。没有计入磁盘、SSH、网络延迟和界面渲染，不能推算整次远端核对的耗时。

### 多服务制品核验基准

按照上一节在 build/core-bench 中生成桌面核心，再运行

```sh
dart compile exe --packages=.dart_tool/package_config.json tools/benchmark_batch.dart -o build/core-bench/batch
build/core-bench/batch
```

使用同一组 32 个 256 KiB 文件，轮换逐件和批量请求，逐项对照预先计算的 SHA-256。排除预热轮，分别计算六轮耗时中位数。该指标含桌面进程启动和协议成本，不代表 SSH、整批发布或移动端 FFI 加速比。

### 项目包落盘核验基准

```sh
dart compile exe --packages=.dart_tool/package_config.json tools/benchmark_bundle.dart -o build/core-bench/bundle
build/core-bench/bundle
```

沿用同目录 ReleaseDeckCore。使用一份包含 16 个不同 1 MiB 制品的合成 RDB1，依次交错执行旧版 Dart 落盘核验与新 Go 核验。两组都校验头部及逐件内容。先预热各一轮，按其后六轮分别取中位数。数据只代表本机已有包的读取与校验，含 Go 进程调用，不含打包、解包或 SSH 发布。

### 加密直传端到端基准

在 Linux 上将下面的 AOT 程序放在测试用 Go 进程旁。只使用本机回环和一次性目录。两端同进程，接收端核对后立即同意，所有样本都检查实际保存文件和最终回执。

```sh
python3 tools/prepare_core.py
dart compile exe --packages=.dart_tool/package_config.json tools/benchmark_direct.dart -o .dart_tool/rd-test-core/bench
.dart_tool/rd-test-core/bench 3
```

每组第 0 轮预热，后续各 3 轮。比较时使用相同 SDK，切换两个独立源码副本的顺序再跑一次。可用 `11c603c` 复测此前路径，此提交仅抽出共享错误类型并增加计时程序。每轮传输 8 MiB 加 71 字节。记录毫秒时需将输出的微秒数除以 1000。`offerUs` 计到接收方看到清单，包含本机预检、连接和握手。`us` 截止两端完成。`lastDataUs` 计到最后一帧写入，完成与末帧之间还包含刷新、落盘复核、原子保存及回执。最终独立比对文件在计时之外。这个数值不能替代手机与电脑间的真实局域网结果。

桌面旧路径对照使用 `81294ab` 和当前提交两份独立源码。按 `tools/benchmark_transfer_compare.py` 文件头分别离线编译，再用 `--trusted-local-builds --old 旧目录 --new 新目录 --pairs 6` 运行。只传入自行构建和审查的程序。每对交替先后顺序，均有独立预热和终验，程序记录两侧摘要。两侧使用同一份 `tools/benchmark_direct.dart`。这是文件端到端测试，不能用独立的加密微基准替代。

双进程互通可在 Linux 使用同一份 `tools/benchmark_direct_peer.dart`，分别以基线 `9c6d2db` 和待验版本的依赖编译。把该程序复制到基线的 tools 目录，每次在对应源码目录执行编译，把文件放在同一提交构建的核心旁。用明确核对过的绝对路径指定发送程序。接收端只监听 IPv4 回环，临时码只通过子进程标准输入传递。发送方只生成合成文件，不接受外部文件参数。

~~~sh
dart compile exe --packages=.dart_tool/package_config.json tools/benchmark_direct_peer.dart -o "$OUT/peer"
"$NEW/peer" --trusted-sender "$OLD/peer"
"$OLD/peer" --trusted-sender "$NEW/peer"
"$OLD/peer" --trusted-sender "$OLD/peer"
"$NEW/peer" --trusted-sender "$NEW/peer"
~~~

每组传输 64 MiB 加 71 字节。双方各核对 1025 次进度和最终回执，接收端再独立核对 SHA-256。微秒计时从发送方调用 send 到收到保存确认，排除测试文件生成和最终独立复核。MaxRss 是各 Dart 进程的峰值常驻内存字节数，不含独立 Go 进程。单次数据用于核对互通，正式计时使用上述交替对照。Go 帧分配对照可将同一份 core/transform_file_test.go 放到两份源码中，执行 `go -C core test -mod=vendor -run '^$' -bench '^BenchmarkFileFrame$' -benchmem -count=3 .`。

小文件对照要使用相同的 tools/benchmark_direct_many.dart，分别在 419373c 和当前提交上编译，使用各自的 package_config.json。把程序分别命名为 direct，和对应的 ReleaseDeckCore 一起放到两个独立私有目录。两份源码均使用 -mod=vendor。执行以下命令，替换路径为自己编译和审查的本机程序目录。

~~~sh
python3 -B tools/benchmark_transfer_compare.py --trusted-local-builds --batch --old build/many-before --new build/many-after --pairs 6
~~~

每批 32 个独立文件，每件 32 KiB。preparedUs 是发件方完成全部预检的时间，offerUs 是接收方看到清单的时间，savedUs 和 receiptUs 分别计至最后一件保存与发件方确认，us 为双方完成总时间，均从同一时刻起算。计时结束后核查收件目录、每件名称、长度和实际字节的 SHA-256。

### 本机 Java 构建和重复核验

在 Linux 上设置可信完整 JDK 17 或 21 的 JAVA_HOME。此基准仅生成固定的 256 份简单 Java 源文件，记录扫描、私有暂存、编译、打包和首次核验的墙钟耗时。独立复算 SHA-256，重复核验先预热一次，之后每次都启动一个新 Go 进程并验证返回的类数和摘要。输出单位为微秒。构建计时不含准备样本、定位 JDK、独立核对及后续十次核验。不运行生成的应用。

~~~sh
python3 tools/prepare_core.py
export RELEASEDECK_TEST_JAVA="$JAVA_HOME/bin/java"
dart compile exe --packages=.dart_tool/package_config.json tools/benchmark_java.dart -o .dart_tool/rd-test-core/bench-java
.dart_tool/rd-test-core/bench-java
~~~
