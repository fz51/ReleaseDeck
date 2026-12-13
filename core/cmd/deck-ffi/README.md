# 原生 Go 桥

应用内提供两个相互隔离的业务入口。

```c
int32_t RDHandle(uint8_t *input, int32_t len, uint8_t *out, int32_t cap);
int32_t RDTransform(uint8_t *input, int32_t len, uint8_t *out, int32_t cap);
```

`RDHandle` 处理 JSON 请求。调用方提供有效内存，`len` 为 0–65536；通常分配 `out[65536]`、传 `cap=65536`。输入可以与输出重叠，但调用期间不能被其他线程修改。返回 0–65536 是实际响应字节数，不附加 NUL；只有这些字节可被解析。负值时不写输出：`-1` 参数无效，`-2` 容量不足，`-3` 处理器结果超过 64 KiB，`-4` Go panic。空输入传 NULL/0 合法，由 core 返回协议错误；NULL/正长度非法。桥不能验证任意本机地址是否可访问。

`RDTransform` 处理单个本机二进制帧，最长输入 2,097,189 字节，输出容量上限 65,660 字节。非法参数、认证失败或无效帧返回 -1，容量不足返回 -2，内部异常返回 -4。零长度输入无效。失败时不写输出。详见[帧格式与边界](../../../docs/local-core.md#直传帧的本机接口)。

两个入口每次先将输入复制到 Go，再把结果复制回调用方缓冲；不保留任何指针、请求或响应，不创建监听器、配置文件或路径日志。调用是同步的，可在 Flutter 工作 isolate 中执行；每次独立分配/释放自己的输入输出，不能在调用返回前释放。Go runtime 跟随进程存活，不应反复卸载动态库。

## 离线构建

只使用已经安装的 Go 1.24+ 和对应 C 工具链。`build.sh TARGET EMPTY_OUTPUT_DIRECTORY` 使用已固定版本的 vendor 源码，关闭代理、自动工具链下载及 VCS 探测，拒绝替换已有同名产物。可用 `GO` 指定 Go 可执行文件。`-trimpath -ldflags='-s -w -buildid='` 去除绝对源码调试路径与 DWARF；默认 C 标志为 `-O2 -g0`。

```sh
# Linux x64，本机 C 编译器
sh core/cmd/deck-ffi/build.sh linux-amd64 build/core-ffi/linux-amd64
# 真正由 C dlopen/dlsym 调用：成功计划、边界、重叠及 8 线程共 200 次调用
sh core/cmd/deck-ffi/check-linux.sh
# Linux arm64，需要已安装交叉编译器
CC=aarch64-linux-gnu-gcc sh core/cmd/deck-ffi/build.sh linux-arm64 build/core-ffi/linux-arm64
```

在本项目云端使用现有 SDK 时，可设置 `GOROOT=.../build/go-sdk/go`、`GOCACHE=.../build/go-sdk/cache`、`GOPATH=.../build/go-sdk/gopath`、`GOTMPDIR=.../build/go-sdk/tmp`；这些是构建工作目录，不属于请求协议。

Android 使用已安装 NDK 的 clang 驱动，目标至少与应用的 minSdk 相同；下面以 API 21 为例，不下载 NDK：

```sh
CC="$NDK/toolchains/llvm/prebuilt/$NDK_HOST/bin/aarch64-linux-android21-clang" \
 sh core/cmd/deck-ffi/build.sh android-arm64 build/core-ffi/android-arm64
```

其他目标/驱动：`android-arm` → `armv7a-linux-androideabi21-clang`（GOARM=7），`android-amd64` → `x86_64-linux-android21-clang`，`android-386` → `i686-linux-android21-clang`。输出固定为 `libReleaseDeckCore.so`，由应用按 ABI 放入 jniLibs；不使用 gomobile bind，也不需要 Java/ObjC 绑定生成器。

macOS/iOS 必须在具备已安装 Apple SDK 的构建机上配置 `CC`、`CGO_CFLAGS`、`CGO_LDFLAGS` 的 SDK/arch/部署目标。此 Linux 云端没有这些 SDK，未声称 Apple 原生产物已验证。`darwin-arm64`/`darwin-amd64` 默认产出 `.dylib`，也可设 `BUILD_MODE=c-archive` 产出 `.a`；iOS 的 `ios-arm64`/`ios-amd64` 固定使用 c-archive。

```sh
# 在已安装 Xcode 的 Mac 执行；不自动安装或联网
sdk=$(xcrun --sdk macosx --show-sdk-path)
CC=$(xcrun --sdk macosx --find clang) \
 CGO_CFLAGS="-O2 -g0 -arch arm64 -isysroot $sdk" \
 CGO_LDFLAGS="-arch arm64 -isysroot $sdk" \
 sh core/cmd/deck-ffi/build.sh darwin-arm64 build/core-ffi/macos-arm64
# iOS 示例：SDK与部署目标应由应用构建设置确定
sdk=$(xcrun --sdk iphoneos --show-sdk-path)
CC=$(xcrun --sdk iphoneos --find clang) \
 CGO_CFLAGS="-O2 -g0 -target arm64-apple-ios13.0 -isysroot $sdk" \
 CGO_LDFLAGS="-target arm64-apple-ios13.0 -isysroot $sdk" \
 sh core/cmd/deck-ffi/build.sh ios-arm64 build/core-ffi/ios-arm64
```

iOS simulator 对应 `iphonesimulator` SDK、`arm64-apple-ios13.0-simulator` 或 `x86_64-apple-ios13.0-simulator` target；同时选择 ios-arm64/ios-amd64。静态链接供 `DynamicLibrary.process()` 查找时须保留 `_RDHandle` 与 `_RDTransform`（例如链接器 `-u _RDHandle -u _RDTransform` 或 force_load 此归档），不能只依赖 Dart 的字符串引用防止符号裁剪。Apple 应用的实际链接和签名由其平台构建负责。
