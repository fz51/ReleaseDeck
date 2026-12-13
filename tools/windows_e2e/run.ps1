#requires -Version 7.3
# 仅用于一次性离线 Windows x64 测试桌面。预装 Go 1.24+、Flutter Windows 工具链和完整离线 pub 缓存。
# 在独立普通账号下用 pwsh -NoProfile -File tools/windows_e2e/run.ps1 执行。仅保留验收报告。
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (!$IsWindows -or [Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture -ne 'X64' -or
    ![Environment]::UserInteractive -or [Diagnostics.Process]::GetCurrentProcess().SessionId -eq 0) {
    throw '需要交互式 Windows x64 桌面。'
}
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
try {
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    # 包含经过 UAC 筛选后仅用于拒绝访问的管理员 SID。
    if ($identity.IsSystem -or !$identity.IsAuthenticated -or
        $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) -or
        $identity.Claims.Value -contains 'S-1-5-32-544') {
        throw '请使用专用的标准测试用户，拒绝管理员身份。'
    }
} finally {
    $identity.Dispose()
}

function Assert-LocalPath([string]$Path) {
    if ($Path -notmatch '^[A-Za-z]:\\' -or [IO.DriveInfo]::new([IO.Path]::GetPathRoot($Path)).DriveType -ne 'Fixed') {
        throw '验收目录必须位于本机固定磁盘。'
    }
    for ($p = $Path; $p; $p = [IO.Path]::GetDirectoryName($p)) {
        if ((Test-Path -LiteralPath $p) -and
            ((Get-Item -LiteralPath $p -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw '验收路径不能包含重解析点。'
        }
    }
}

function Assert-EmptyProfile {
    # path_provider_windows 读取已知文件夹，不依赖 APPDATA 环境变量。
    $roaming = [Environment]::GetFolderPath('ApplicationData')
    Assert-LocalPath $roaming
    foreach ($relative in 'dev.releasedeck\ReleaseDeck', 'ReleaseDeck') {
        $path = Join-Path $roaming $relative
        Assert-LocalPath $path
        if ((Test-Path -LiteralPath $path) -and [IO.Directory]::GetFileSystemEntries($path).Length) {
            throw '已有 ReleaseDeck 配置，请使用空白测试配置。脚本不会覆盖或清理现有配置。'
        }
    }
    if (Get-Process -Name ReleaseDeck, ReleaseDeckUpdate, ReleaseDeckCore -ErrorAction SilentlyContinue) {
        throw '已有 ReleaseDeck 进程，请使用独立测试桌面。'
    }
}

. (Join-Path $PSScriptRoot 'copy_core.ps1')

function Build-Release([int]$Number, [string]$Name) {
    $tag = "v0.1.0-preview-$Number"
    $source = Join-Path $work "source-$Number"
    $folder = Join-Path $work $Name
    # 分开构建，排除工作区 build、旧插件链接、.dart_tool 和所有本地密钥。
    foreach ($part in 'lib', 'assets', 'windows\runner\resources', 'windows\flutter', 'tools\windows_e2e') {
        [void][IO.Directory]::CreateDirectory((Join-Path $source $part))
    }
    foreach ($file in 'pubspec.yaml', 'pubspec.lock', '.metadata', 'assets\runner.py', 'assets\go-LICENSE.txt',
                         'windows\CMakeLists.txt',
                         'windows\flutter\CMakeLists.txt', 'windows\runner\resources\app_icon.ico') {
        Copy-Item -LiteralPath (Join-Path $repo $file) -Destination (Join-Path $source $file)
    }
    foreach ($part in 'lib', 'tools\windows_e2e', 'windows\runner') {
        $patterns = if ($part -eq 'windows\runner') { '*.cpp', '*.h', '*.rc', '*.manifest', 'CMakeLists.txt' } else { '*.dart' }
        foreach ($pattern in $patterns) {
            Get-ChildItem -LiteralPath (Join-Path $repo $part) -File -Filter $pattern |
                Copy-Item -Destination (Join-Path $source $part)
        }
    }
    # 独立源码副本必须保留 vendor/modules.txt、汇编及其他依赖输入。
    # 不能仅复制 .go；CMake 的 -mod=vendor 会拒绝不完整的离线依赖树。
    $core = Join-Path $repo 'core'
    $coreCopy = Join-Path $source 'core'
    Assert-LocalPath $core
    Assert-LocalPath $coreCopy
    Copy-CoreSources -Source $core -Destination $coreCopy
    Push-Location -LiteralPath $source
    try {
        & $flutter --no-version-check pub get --offline --enforce-lockfile
        if ($LASTEXITCODE) { throw '无法从离线缓存还原已锁定的依赖。' }
        & $flutter --no-version-check build windows --release --no-pub -t tools/windows_e2e/app.dart `
            --build-number $Number "--dart-define=RELEASEDECK_TAG=$tag" "--dart-define=RELEASEDECK_BUILD=isolated$Number"
        if ($LASTEXITCODE) { throw "Flutter 验收版本 $Number 构建失败。" }
        Copy-Item -LiteralPath 'build\windows\x64\runner\Release' -Destination $folder -Recurse
    } finally {
        Pop-Location
    }
    $backend = Join-Path $folder 'ReleaseDeckCore.exe'
    Assert-LocalPath $backend
    if ((Get-Item -LiteralPath $backend).Length -eq 0) { throw '缺少 Go 本地后端。' }
    $version = [Diagnostics.FileVersionInfo]::GetVersionInfo((Join-Path $folder 'ReleaseDeck.exe'))
    if ($version.FilePrivatePart -ne $Number -or $version.CompanyName -cne 'dev.releasedeck' -or
        $version.ProductName -cne 'ReleaseDeck') { throw 'Windows 版本或配置命名空间不符。' }
    & $go -C $module build -trimpath -ldflags "-X main.currentTag=$tag -X main.testPublicKey=$pub" `
        -tags acceptance -o (Join-Path $folder 'ReleaseDeckUpdate.exe') .
    if ($LASTEXITCODE) { throw "验收更新助手 $Number 构建失败。" }
    # 链接器可能静默忽略拼错的 -X 参数，启动场景前核实测试信任根和版本。
    $state = & (Join-Path $folder 'ReleaseDeckUpdate.exe') --status
    if ($LASTEXITCODE -or $state -isnot [string] -or $state -cne "CONFIGURED $tag") {
        throw "验收更新助手 $Number 未配置测试公钥或版本不匹配。"
    }
}

Assert-EmptyProfile
$repo = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$module = Join-Path $repo 'tools\winupdate'
$report = Join-Path $repo 'build\windows-e2e\report.json'
Assert-LocalPath $report
$go = (Get-Command go.exe -CommandType Application).Source
$flutter = (Get-Command flutter.bat -CommandType Application).Source
$temp = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Temp'
Assert-LocalPath $temp
$work = Join-Path $temp ('ReleaseDeck-e2e-' + [Guid]::NewGuid().ToString('N'))
$harness = Join-Path $work 'harness.exe'
$settings = @{
    RELEASEDECK_E2E_ROOT = $work
    CI = 'true'; BOT = 'true'; FLUTTER_SUPPRESS_ANALYTICS = 'true'
    GOPROXY = 'off'; GOENV = 'off'; GOWORK = 'off'; GOTOOLCHAIN = 'local'
    GOARCH = 'amd64'; GOOS = 'windows'; CGO_ENABLED = '0'; GOFLAGS = '-buildvcs=false'
    GOCACHE = (Join-Path $work 'go-cache')
}
$previous = @{}
[void](New-Item -ItemType Directory -Path $work)
try {
    foreach ($name in $settings.Keys) {
        $previous[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
        [Environment]::SetEnvironmentVariable($name, $settings[$name], 'Process')
    }
    & $go -C $module build -o $harness ./cmd/acceptance
    if ($LASTEXITCODE) { throw '验收程序构建失败。' }
    $pub = & $harness init
    if ($LASTEXITCODE -or $pub -isnot [string] -or $pub -cnotmatch '^[A-Za-z0-9+/]{43}=$') {
        throw '无法初始化本次验收公钥。'
    }
    Build-Release 401 'old'
    Build-Release 402 'new'
    $a = Get-FileHash -LiteralPath (Join-Path $work 'old\data\app.so') -Algorithm SHA256
    $b = Get-FileHash -LiteralPath (Join-Path $work 'new\data\app.so') -Algorithm SHA256
    if ($a.Hash -eq $b.Hash) { throw '两个应用的 AOT 代码相同，拒绝同版本验收。' }

    Assert-EmptyProfile
    # 助手副本要在旧进程退出后继续运行。把验收用临时 EXE 放在随机根内，
    # 随本次构建统一清理，不依赖旧进程删除仍在运行的助手。
    $runtimeTemp = Join-Path $work 'app-temp'
    [void](New-Item -ItemType Directory -Path $runtimeTemp)
    Assert-LocalPath $runtimeTemp
    foreach ($name in 'TMP', 'TEMP') {
        $previous[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
        [Environment]::SetEnvironmentVariable($name, $runtimeTemp, 'Process')
    }
    & $harness run
    if ($LASTEXITCODE) { throw 'Windows 跨版本验收失败。' }
    $result = Join-Path $work 'report.json'
    Assert-LocalPath $result
    $summary = Get-Content -LiteralPath $result -Raw -Encoding utf8 | ConvertFrom-Json -AsHashtable
    $expected = 'success', 'rollback', 'tamper', 'forgery', 'downgrade'
    if ($summary -isnot [Collections.IDictionary] -or $summary.Count -ne 2 -or
        $summary['ok'] -isnot [bool] -or !$summary['ok'] -or
        $summary['cases'] -isnot [array] -or $summary['cases'].Count -ne $expected.Count) {
        throw '验收程序没有生成完整的通过报告。'
    }
    for ($i = 0; $i -lt $expected.Count; $i++) {
        $item = $summary['cases'][$i]
        if ($item -isnot [Collections.IDictionary] -or $item.Count -ne 2 -or
            $item['ok'] -isnot [bool] -or !$item['ok'] -or
            $item['name'] -isnot [string] -or $item['name'] -cne $expected[$i]) {
            throw '验收报告包含非预期字段或失败用例。'
        }
    }
    Assert-LocalPath $report
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($report))
    # 原子替换，避免失败时留下部分报告，或写入旧报告的其他硬链接。
    $pending = "$report.$([Guid]::NewGuid().ToString('N')).tmp"
    [IO.File]::Copy($result, $pending, $false)
    try {
        [IO.File]::Move($pending, $report, $true)
    } finally {
        [IO.File]::Delete($pending)
    }
    Write-Host '验收报告已保存至 build/windows-e2e/report.json。'
} finally {
    foreach ($name in $previous.Keys) {
        [Environment]::SetEnvironmentVariable($name, $previous[$name], 'Process')
    }
    # 仅移除本次新建的随机根目录。保留测试用户配置供独立检查。
    Assert-LocalPath $work
    Remove-Item -LiteralPath $work -Recurse -Force
}
