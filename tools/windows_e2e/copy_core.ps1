# 只准备隔离 Windows 验收的源码输入；不调用 Go、不下载依赖、不运行任何复制内容。
# 可单独由无网络的文件系统夹具测试，不依赖真实用户配置。
function Assert-CoreSourcePath([string]$Path) {
    for ($p = [IO.Path]::GetFullPath($Path); $p; $p = [IO.Path]::GetDirectoryName($p)) {
        $item = Get-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
        if ($null -ne $item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw '本地核心源码与暂存路径不能包含链接或重解析点。'
        }
    }
}

function Copy-CoreSources([string]$Source, [string]$Destination) {
    $Source = [IO.Path]::GetFullPath($Source)
    $Destination = [IO.Path]::GetFullPath($Destination)
    Assert-CoreSourcePath $Source
    Assert-CoreSourcePath $Destination
    $prefix = $Source.TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
    if ($Destination.Equals($Source, [StringComparison]::OrdinalIgnoreCase) -or
        $Destination.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) -or
        (Test-Path -LiteralPath $Destination)) {
        throw '核心源码副本必须使用原目录外全新、不存在的目录。'
    }
    if (!(Test-Path -LiteralPath $Source -PathType Container) -or
        !(Test-Path -LiteralPath (Join-Path $Source 'go.mod') -PathType Leaf) -or
        !(Test-Path -LiteralPath (Join-Path $Source 'vendor/modules.txt') -PathType Leaf)) {
        throw '缺少核心模块或完整的离线 vendor 声明。'
    }
    [void][IO.Directory]::CreateDirectory($Destination)
    $pending = [Collections.Generic.Queue[string]]::new()
    $pending.Enqueue($Source)
    while ($pending.Count) {
        $directory = $pending.Dequeue()
        Assert-CoreSourcePath $directory
        # 逐层检查后才遍历，绝不通过 -FollowSymlink 穿过链接目录。
        foreach ($item in (Get-ChildItem -LiteralPath $directory -Force)) {
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw '核心源码包含链接或重解析点，已停止准备验收。'
            }
            Assert-CoreSourcePath $item.FullName
            if ($item.PSIsContainer) {
                $pending.Enqueue($item.FullName)
                continue
            }
            if ($item -isnot [IO.FileInfo]) { throw '核心源码包含不支持的文件类型。' }
            $relative = [IO.Path]::GetRelativePath($Source, $item.FullName)
            $parts = $relative.Split([char[]]@([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar), [StringSplitOptions]::RemoveEmptyEntries)
            $vendor = $parts[0] -ieq 'vendor'
            if ($vendor) {
                # vendor 是受审的完整依赖输入：除 Go 外还含 modules.txt、汇编、头文件、许可等。
                # 意外混入的密钥或已构建程序不能借完整复制进入测试包。
                if ($item.Name.StartsWith('.') -or $item.Extension -in '.pem', '.key', '.p12', '.pfx', '.exe', '.dll') {
                    throw '离线依赖中含非源码输入，请先核对 vendor。'
                }
            } elseif ($relative -notin 'go.mod', 'go.sum' -and
                      ($item.Extension -notin '.go', '.s', '.h', '.c', '.cc', '.cpp' -or $item.Name -like '*_test.go')) {
                continue
            }
            $target = Join-Path $Destination $relative
            Assert-CoreSourcePath $target
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target))
            # 目的树只属于本次验收，仍采用排他复制，绝不覆盖已有文件。
            [IO.File]::Copy($item.FullName, $target, $false)
        }
    }
}
