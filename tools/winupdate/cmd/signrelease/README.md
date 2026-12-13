# 离线签名与验签

使用 Go 1.24+ 在离线机器构建 `go build ./cmd/signrelease`。工具只使用标准库；不联网、不生成密钥、不修改压缩包，不需要管理员权限。请使用持钥人已有的 Ed25519 私钥，格式为单个未加密的标准 PKCS8 `PRIVATE KEY` PEM；公钥参数是原始32字节公钥的标准 Base64。

```text
signrelease sign --archive <目录>/ReleaseDeck-windows-x64.zip --tag v0.1.0-preview-4 --private-key <离线私钥路径> --public-key <Base64公钥>
signrelease verify --archive <目录>/ReleaseDeck-windows-x64.zip --tag v0.1.0-preview-4 --public-key <Base64公钥>
```

Windows 可执行文件名为 `signrelease.exe`。签名固定写入 ZIP 同目录的 `ReleaseDeck-windows-x64.zip.sig`，为原始64字节二进制文件；已有同名文件或链接时直接失败，绝不覆盖。`verify` 可额外指定 `--signature <目录>/ReleaseDeck-windows-x64.zip.sig`。标签必须逐字一致，`preview.4` 与 `preview-4` 的签名不同。退出码：成功0、验签/文件/密钥错误1、用法错误2。

签名格式在 `internal/releaseformat` 定义，绑定项目、Windows x64、完整标签、固定ZIP文件名、字节数和SHA-256。包最大128 MiB，与当前安装助手一致。工具校验字节签名，不代替 ZIP 内容检查和 Windows 运行验收；应先对 CI 构建产物验收，再由持钥人在自己的离线机器签名，并运行 `verify`。

工具不支持 `--test-keypair` 或任何密钥生成命令。GitHub 托管 Windows 验收若需要一次性测试密钥，应由测试程序在 `RUNNER_TEMP` 临时生成，测试结束删除；只传公钥进入测试安装助手，不提交或上传私钥。正式发布密钥由持钥人自行保管，工具不会创建正式凭据，也不会把私钥写入项目或输出到日志。
