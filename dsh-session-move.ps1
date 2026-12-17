[CmdletBinding()]
param(
    [ValidateSet('list', 'list-bundle', 'export', 'import', 'delete', 'list-backups', 'restore-backup', 'cleanup-attachments', 'help')]
    [string]$Action = 'help',
    [string]$DshHome,
    [string]$SessionIds,
    [string]$OutDir,
    [switch]$Zip,
    [switch]$KeepFolder,
    [string]$BundlePath,
    [string]$TargetWorkspace,
    [string]$WorkspaceTitle,
    [string]$RootIdsFile,
    [ValidateSet('Move', 'Copy')]
    [string]$Mode = 'Move',
    [switch]$Overwrite,
    [switch]$AllowRunning,
    [switch]$NoBackup,
    [string]$ConfigPath,
    [string]$ListFile,
    [string]$BackupDir,
    [string]$BackupPath,
    [string]$PathMapFile,
    [switch]$Force,
    [switch]$Apply
)

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $ConfigPath) { $ConfigPath = Join-Path $scriptDir 'dsh-backup.config.json' }
$script:cfg = $null
if (Test-Path -LiteralPath $ConfigPath -PathType Leaf) {
    try {
        $script:cfg = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch { }
}

function Get-CfgValue {
    param([string]$Name, $Default = $null)
    if ($null -ne $script:cfg -and ($script:cfg.PSObject.Properties.Name -contains $Name)) {
        $v = $script:cfg.$Name
        if ($null -ne $v) { return $v }
    }
    return $Default
}

if (-not $DshHome) { $DshHome = [string](Get-CfgValue -Name 'dshHome' -Default '') }
if (-not $DshHome) { $DshHome = $env:DSH_HOME }
if (-not $DshHome) { $DshHome = Join-Path $env:USERPROFILE '.dsh' }
$DshHome = [IO.Path]::GetFullPath($DshHome).TrimEnd('\')

function Test-ExportDirWritable {
    param([string]$Dir)
    try {
        if ([string]::IsNullOrWhiteSpace($Dir)) { return $false }
        if (-not [System.IO.Directory]::Exists($Dir)) { [void][System.IO.Directory]::CreateDirectory($Dir) }
        $probe = Join-Path $Dir ('.dsh-write-test-' + [guid]::NewGuid().ToString('N') + '.tmp')
        [System.IO.File]::WriteAllText($probe, 'ok')
        Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
        return $true
    } catch { return $false }
}

function Get-EffectiveSessionExportDir {
    $dir = Join-Path $scriptDir 'exports'
    try {
        if (-not [System.IO.Directory]::Exists($dir)) { [void][System.IO.Directory]::CreateDirectory($dir) }
    } catch { }
    return $dir
}

function Test-DshRunning {
    $procs = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $_.ProcessName -like 'DeepSeek Harness*' -or $_.ProcessName -eq 'dsh'
    })
    return ($procs.Count -gt 0)
}

function Get-RunTempDir {
    $candidates = @(
        (Join-Path $scriptDir '.dsh-tmp'),
        (Join-Path $env:LOCALAPPDATA 'dsh-git-backup\tmp'),
        (Join-Path $env:TEMP 'dsh-git-backup')
    )
    foreach ($dir in $candidates) {
        if (-not $dir) { continue }
        try {
            if (-not (Test-Path -LiteralPath $dir)) {
                New-Item -ItemType Directory -Path $dir -Force -ErrorAction Stop | Out-Null
            }
            $probe = Join-Path $dir ('.probe-' + [guid]::NewGuid().ToString('N'))
            [IO.File]::WriteAllText($probe, 'ok', (New-Object System.Text.UTF8Encoding($false)))
            Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
            return $dir
        } catch { }
    }
    throw '找不到可写的临时目录。'
}

function Get-LongPath {
    param([string]$Path)
    if ([string]::IsNullOrEmpty($Path)) { return $Path }
    if ($Path.StartsWith('\\?\')) { return $Path }
    if ($Path.StartsWith('\\')) { return ('\\?\UNC\' + $Path.Substring(2)) }
    if ($Path -match '^[A-Za-z]:[\\/]') { return ('\\?\' + $Path) }
    return $Path
}

function Get-NormalPath {
    param([string]$Path)
    if ($Path.StartsWith('\\?\UNC\', [StringComparison]::OrdinalIgnoreCase)) { return ('\\' + $Path.Substring(8)) }
    if ($Path.StartsWith('\\?\', [StringComparison]::OrdinalIgnoreCase)) { return $Path.Substring(4) }
    return $Path
}

function Get-AllFilesLong {
    param([string]$Root)
    $result = New-Object System.Collections.ArrayList
    if (-not [IO.Directory]::Exists((Get-LongPath $Root))) { return @() }
    $rootFull = [IO.Path]::GetFullPath($Root).TrimEnd('\')
    $stack = New-Object System.Collections.Stack
    $stack.Push($rootFull)
    while ($stack.Count -gt 0) {
        $dir = [string]$stack.Pop()
        $dirs = @()
        $files = @()
        try { $dirs = [IO.Directory]::GetDirectories((Get-LongPath $dir)) } catch { }
        try { $files = [IO.Directory]::GetFiles((Get-LongPath $dir)) } catch { }
        foreach ($sub in $dirs) {
            try {
                $attrs = [IO.File]::GetAttributes($sub)
                if (($attrs -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
            } catch { continue }
            $stack.Push((Get-NormalPath $sub))
        }
        foreach ($lf in $files) {
            $full = (Get-NormalPath $lf).TrimEnd('\')
            $len = 0
            try { $len = (New-Object System.IO.FileInfo($lf)).Length } catch { continue }
            [void]$result.Add([pscustomobject]@{ FullName = $full; Length = [long]$len; Name = [IO.Path]::GetFileName($full) })
        }
    }
    return @($result)
}

function Remove-PathLong {
    param([string]$Path)
    if ([string]::IsNullOrEmpty($Path)) { return }
    $longPath = Get-LongPath $Path
    if ([IO.File]::Exists($longPath)) { [IO.File]::Delete($longPath); return }
    if (-not [IO.Directory]::Exists($longPath)) { return }
    foreach ($f in @(Get-AllFilesLong -Root $Path)) {
        try { [IO.File]::Delete((Get-LongPath $f.FullName)) } catch { }
    }
    $rootFull = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    $stack = New-Object System.Collections.Stack
    $order = New-Object System.Collections.ArrayList
    $stack.Push($rootFull)
    while ($stack.Count -gt 0) {
        $d = [string]$stack.Pop()
        [void]$order.Add($d)
        try {
            foreach ($sub in [IO.Directory]::GetDirectories((Get-LongPath $d))) {
                try {
                    $attrs = [IO.File]::GetAttributes($sub)
                    if (($attrs -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                } catch { continue }
                $stack.Push((Get-NormalPath $sub))
            }
        } catch { }
    }
    for ($i = $order.Count - 1; $i -ge 0; $i--) {
        try { [IO.Directory]::Delete((Get-LongPath ([string]$order[$i]))) } catch { }
    }
}

function Expand-ZipToDirectoryLong {
    param([string]$ZipPath, [string]$Destination)
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $destRoot = [IO.Path]::GetFullPath($Destination).TrimEnd('\')
    [void][IO.Directory]::CreateDirectory((Get-LongPath $destRoot))
    $fs = [IO.File]::OpenRead((Get-LongPath $ZipPath))
    try {
        $zip = New-Object System.IO.Compression.ZipArchive($fs, [System.IO.Compression.ZipArchiveMode]::Read, $false)
        try {
            foreach ($entry in $zip.Entries) {
                $rel = $entry.FullName.Replace('/', '\')
                if (-not $rel) { continue }
                if ([IO.Path]::IsPathRooted($rel) -or $rel -match '(^|\\)\.\.(\\|$)') {
                    throw ("ZIP 包含不安全的路径：{0}" -f $entry.FullName)
                }
                $target = Join-Path $destRoot $rel
                if ($target -notlike ($destRoot + '\*')) { throw ("ZIP 包含不安全的路径：{0}" -f $entry.FullName) }
                if ($entry.FullName.EndsWith('/') -or $entry.FullName.EndsWith('\')) {
                    [void][IO.Directory]::CreateDirectory((Get-LongPath $target))
                    continue
                }
                $parent = Split-Path -Parent $target
                if ($parent) { [void][IO.Directory]::CreateDirectory((Get-LongPath $parent)) }
                $in = $entry.Open()
                try {
                    $out = [IO.File]::Open((Get-LongPath $target), [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None)
                    try { $in.CopyTo($out) } finally { $out.Dispose() }
                } finally { $in.Dispose() }
            }
        } finally { $zip.Dispose() }
    } finally { $fs.Dispose() }
}

function New-FolderZipLong {
    param([string]$SourceDir, [string]$ZipPath, [string]$TopName)
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    if ([IO.File]::Exists((Get-LongPath $ZipPath))) { [IO.File]::Delete((Get-LongPath $ZipPath)) }
    $srcRoot = [IO.Path]::GetFullPath($SourceDir).TrimEnd('\')
    $top = $TopName.Trim('/')
    $fs = [IO.File]::Open((Get-LongPath $ZipPath), [IO.FileMode]::CreateNew)
    try {
        $zip = New-Object System.IO.Compression.ZipArchive($fs, [System.IO.Compression.ZipArchiveMode]::Create, $false)
        try {
            foreach ($f in @(Get-AllFilesLong -Root $SourceDir)) {
                $rel = $f.FullName.Substring($srcRoot.Length).TrimStart('\').Replace('\', '/')
                $entry = $zip.CreateEntry(("$top/$rel"), [System.IO.Compression.CompressionLevel]::Optimal)
                $out = $entry.Open()
                try {
                    $in = [IO.File]::Open((Get-LongPath $f.FullName), [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
                    try { $in.CopyTo($out) } finally { $in.Dispose() }
                } finally { $out.Dispose() }
            }
        } finally { $zip.Dispose() }
    } finally { $fs.Dispose() }
}

function Test-NodeExecutable {
    param([string]$Path, [bool]$IsElectron)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    $old = $env:ELECTRON_RUN_AS_NODE
    try {
        if ($IsElectron) { $env:ELECTRON_RUN_AS_NODE = '1' }
        & $Path -e "process.exit(typeof require('node:zlib').zstdCompressSync==='function' && typeof require('node:zlib').zstdDecompressSync==='function' ? 0 : 1)" 2>$null | Out-Null
        return ($LASTEXITCODE -eq 0)
    } catch {
        return $false
    } finally {
        if ($null -eq $old) { Remove-Item Env:ELECTRON_RUN_AS_NODE -ErrorAction SilentlyContinue }
        else { $env:ELECTRON_RUN_AS_NODE = $old }
    }
}

function Get-NodeRuntime {
    $candidates = New-Object System.Collections.ArrayList
    $seen = @{}

    $add = {
        param([string]$Path, [bool]$IsElectron = $false)
        if (-not $Path) { return }
        $full = $Path
        if (-not [IO.Path]::IsPathRooted($full)) {
            $cmd = Get-Command $full -ErrorAction SilentlyContinue
            if ($cmd) { $full = $cmd.Source }
        }
        try { $full = [IO.Path]::GetFullPath($full) } catch { return }
        $key = $full.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { return }
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { return }
        $seen[$key] = $true
        [void]$candidates.Add([pscustomobject]@{ Path = $full; IsElectron = $IsElectron })
    }

    $pathNode = Get-Command node.exe -ErrorAction SilentlyContinue
    if ($pathNode) { & $add -Path $pathNode.Source -IsElectron $false }

    if (Test-Path -LiteralPath (Join-Path $DshHome 'dsh-runtimes')) {
        $found = @(Get-ChildItem -LiteralPath (Join-Path $DshHome 'dsh-runtimes') -Filter 'node.exe' -Recurse -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -match '\\dependencies\\node\\bin\\node\.exe$' })
        foreach ($f in $found) { & $add -Path $f.FullName -IsElectron $false }
    }

    if ($env:DSH_NODE_EXECUTABLE) {
        $isElectron = -not ((Split-Path -Leaf $env:DSH_NODE_EXECUTABLE) -ieq 'node.exe')
        & $add -Path $env:DSH_NODE_EXECUTABLE -IsElectron $isElectron
    }

    $roots = New-Object System.Collections.ArrayList
    $rootSeen = @{}
    $addRoot = {
        param([string]$Root)
        if (-not $Root) { return }
        try { $full = [IO.Path]::GetFullPath($Root).TrimEnd('\') } catch { return }
        if ($rootSeen.ContainsKey($full.ToLowerInvariant())) { return }
        $rootSeen[$full.ToLowerInvariant()] = $true
        [void]$roots.Add($full)
    }
    if ($env:DSH_INSTALL_DIR) {
        $cur = $env:DSH_INSTALL_DIR
        for ($i = 0; $i -lt 8 -and $cur; $i++) {
            & $addRoot -Root $cur
            $parent = Split-Path -Parent $cur
            if (-not $parent -or $parent -eq $cur) { break }
            $cur = $parent
        }
    }
    if ($env:DSH_NODE_EXECUTABLE) {
        $cur = Split-Path -Parent $env:DSH_NODE_EXECUTABLE
        for ($i = 0; $i -lt 6 -and $cur; $i++) {
            & $addRoot -Root $cur
            $parent = Split-Path -Parent $cur
            if (-not $parent -or $parent -eq $cur) { break }
            $cur = $parent
        }
    }
    $regPaths = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    try {
        $entries = @(Get-ItemProperty -Path $regPaths -ErrorAction SilentlyContinue | Where-Object {
            $_.DisplayName -and ($_.DisplayName -match 'DeepSeek|Harness|DSH')
        })
        foreach ($e in $entries) {
            if ($e.InstallLocation) {
                & $addRoot -Root $e.InstallLocation
                if ($e.InstallLocation -match '(?i)^(.*\\resources)\\') { & $addRoot -Root $Matches[1] }
            }
            if ($e.DisplayIcon) {
                $icon = $e.DisplayIcon -replace ',.*$', ''
                if ($icon -match '^"(.+)"$') { $icon = $Matches[1] }
                if ($icon -and (Test-Path -LiteralPath $icon)) {
                    $dir = Split-Path -Parent $icon
                    & $addRoot -Root $dir
                    if ($dir -match '(?i)^(.*\\resources)\\') { & $addRoot -Root $Matches[1] }
                }
            }
        }
    } catch { }
    $dshParent = Split-Path -Parent $DshHome
    if ($dshParent) { & $addRoot -Root (Join-Path $dshParent 'dsh') }
    $common = @(
        'D:\dsh',
        (Join-Path $env:LOCALAPPDATA 'Programs\DeepSeek Harness'),
        (Join-Path $env:ProgramFiles 'DeepSeek Harness')
    )
    foreach ($c in $common) { & $addRoot -Root $c }

    foreach ($root in $roots) {
        $direct = @(
            (Join-Path $root 'resources\runtime\primary-runtime\dependencies\node\bin\node.exe'),
            (Join-Path $root 'dsh-runtimes\dsh-primary-runtime\dependencies\node\bin\node.exe')
        )
        foreach ($p in $direct) { & $add -Path $p -IsElectron $false }
        foreach ($pattern in @(
            (Join-Path $root 'resources\runtime\*\dependencies\node\bin\node.exe'),
            (Join-Path $root 'dsh-runtimes\*\dependencies\node\bin\node.exe')
        )) {
            $hits = @(Get-ChildItem -Path $pattern -File -ErrorAction SilentlyContinue)
            foreach ($h in $hits) { & $add -Path $h.FullName -IsElectron $false }
        }
    }

    foreach ($c in $candidates) {
        if (Test-NodeExecutable -Path $c.Path -IsElectron $c.IsElectron) { return $c }
    }
    throw '找不到可用的 Node.js 运行时（需要带 zstd 支持的 Node 22.15+/24+）。请确认 DSH 已安装，或设置 DSH_NODE_EXECUTABLE。'
}

function Invoke-SessionHelper {
    param([string[]]$Arguments)
    $helper = Join-Path $scriptDir 'dsh-session-helper.js'
    if (-not (Test-Path -LiteralPath $helper -PathType Leaf)) { throw "找不到 helper 脚本: $helper" }
    $node = Get-NodeRuntime
    $runDir = Get-RunTempDir
    $resultFile = Join-Path $runDir ('dsh-session-result-' + [guid]::NewGuid().ToString('N') + '.json')
    $oldElectron = $env:ELECTRON_RUN_AS_NODE
    $output = @()
    $code = 1
    try {
        if ($node.IsElectron) { $env:ELECTRON_RUN_AS_NODE = '1' }
        $exe = $node.Path
        $all = @($helper) + @($Arguments) + @('--result-file', $resultFile)
        $output = @(& $exe @all 2>&1 | ForEach-Object { [string]$_ })
        $code = $LASTEXITCODE
    } catch {
        $output = @($_.Exception.Message)
    } finally {
        if ($null -eq $oldElectron) { Remove-Item Env:ELECTRON_RUN_AS_NODE -ErrorAction SilentlyContinue }
        else { $env:ELECTRON_RUN_AS_NODE = $oldElectron }
    }
    $json = $null
    if (Test-Path -LiteralPath $resultFile -PathType Leaf) {
        try {
            $raw = [IO.File]::ReadAllText($resultFile, [Text.Encoding]::UTF8)
            $json = $raw | ConvertFrom-Json
        } catch { }
        try { Remove-Item -LiteralPath $resultFile -Force -ErrorAction SilentlyContinue } catch { }
    }
    if ($code -ne 0 -or $null -eq $json -or -not $json.ok) {
        $msg = ''
        if ($json -and $json.error) { $msg = [string]$json.error }
        elseif ($output.Count -gt 0) { $msg = ($output -join [Environment]::NewLine) }
        if (-not $msg) { $msg = "helper 退出码 $code" }
        throw ("会话处理失败：" + $msg)
    }
    return $json
}

function Format-SessionSize {
    param($Bytes)
    try { $b = [double]$Bytes } catch { return '' }
    if ($b -ge 1048576) { return ('{0:N1} MB' -f ($b / 1048576)) }
    if ($b -ge 1024) { return ('{0:N1} KB' -f ($b / 1024)) }
    return ("$([int]$b) B")
}

function New-FolderZip {
    param([string]$SourceDir, [string]$ZipPath, [string]$TopName)
    New-FolderZipLong -SourceDir $SourceDir -ZipPath $ZipPath -TopName $TopName
}

function Find-BundleRoot {
    param([string]$Dir)
    if (Test-Path -LiteralPath (Join-Path $Dir 'manifest.json') -PathType Leaf) { return $Dir }
    $direct = @(Get-ChildItem -LiteralPath $Dir -Directory -ErrorAction SilentlyContinue)
    if ($direct.Count -eq 1) {
        $cand = Join-Path $direct[0].FullName 'manifest.json'
        if (Test-Path -LiteralPath $cand -PathType Leaf) { return $direct[0].FullName }
    }
    $all = @(Get-ChildItem -LiteralPath $Dir -Filter 'manifest.json' -File -Recurse -Depth 2 -ErrorAction SilentlyContinue)
    if ($all.Count -ge 1) { return (Split-Path -Parent $all[0].FullName) }
    return $null
}

function Split-SessionIds {
    param([string]$Text)
    if (-not $Text) { return @() }
    return @($Text -split '[,;\r\n]+' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

function Resolve-BackupBaseDir {
    param([string]$Override)
    $d = [string]$Override
    if (-not $d) { $d = [string](Get-CfgValue -Name 'backupDir' -Default '') }
    if (-not $d) { $d = Join-Path $env:LOCALAPPDATA 'dsh-git-backup\backups' }
    return ([IO.Path]::GetFullPath($d).TrimEnd('\'))
}

function Write-JsonResultFile {
    param([string]$Path, $Data)
    $jsonText = $Data | ConvertTo-Json -Depth 30
    $full = [IO.Path]::GetFullPath($Path)
    $dir = Split-Path -Parent $full
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [IO.File]::WriteAllText($full, $jsonText, (New-Object System.Text.UTF8Encoding($false)))
}

function Get-ResultValue {
    param($Object, [string[]]$Names, $Default = $null)
    if ($null -eq $Object) { return $Default }
    foreach ($n in $Names) {
        $p = $Object.PSObject.Properties[$n]
        if ($null -ne $p -and $null -ne $p.Value) { return $p.Value }
    }
    return $Default
}

function Get-ResultCount {
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [string]) { return $null }
    if ($Value -is [System.Collections.IEnumerable]) { return @($Value).Count }
    try { return [int]$Value } catch { return $null }
}

function Format-BackupTimeText {
    param($Value)
    if ($null -eq $Value) { return '' }
    if ($Value -is [DateTime]) { return $Value.ToString('yyyy-MM-dd HH:mm') }
    if ($Value -is [string]) {
        $s = $Value.Trim()
        if (-not $s) { return '' }
        $dt = [DateTimeOffset]::MinValue
        if ([DateTimeOffset]::TryParse($s, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeLocal, [ref]$dt)) {
            return $dt.LocalDateTime.ToString('yyyy-MM-dd HH:mm')
        }
        return $s
    }
    try {
        $num = [double]$Value
        if ($num -gt 100000000000) { return [DateTimeOffset]::FromUnixTimeMilliseconds([long]$num).LocalDateTime.ToString('yyyy-MM-dd HH:mm') }
        if ($num -gt 100000000) { return [DateTimeOffset]::FromUnixTimeSeconds([long]$num).LocalDateTime.ToString('yyyy-MM-dd HH:mm') }
    } catch { }
    return [string]$Value
}

function Format-BackupSummary {
    param($Value)
    if ($null -eq $Value) { return '' }
    if ($Value -is [string]) { return $Value }
    if ($Value -is [System.Collections.IDictionary]) {
        $pairs = @()
        foreach ($k in $Value.Keys) { $pairs += ("{0}={1}" -f $k, $Value[$k]) }
        return ($pairs -join '; ')
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        return (@($Value | ForEach-Object { [string]$_ }) -join ', ')
    }
    try {
        $pairs = @()
        foreach ($p in $Value.PSObject.Properties) {
            if ($null -eq $p.Value) { continue }
            if ($p.Value -is [string] -or $p.Value -is [ValueType]) { $pairs += ("{0}={1}" -f $p.Name, $p.Value) }
        }
        if ($pairs.Count -gt 0) { return ($pairs -join '; ') }
    } catch { }
    return [string]$Value
}

if ($Action -eq 'help') {
    Write-Output @'
用法: dsh-session-move.ps1 <list|list-bundle|export|import|delete|list-backups|restore-backup|cleanup-attachments> [参数]

列出可迁移对话:
  dsh-session-move.ps1 list [-DshHome D:\dsh-home]

导出选中的对话（会话 ID 可用 list 查看）:
  dsh-session-move.ps1 export -SessionIds "id1,id2" -OutDir D:\dsh-session-export [-Zip] [-KeepFolder]

导入对话包到指定工作区（会改写对话记录的 cwd；需要 DSH 已退出）:
  dsh-session-move.ps1 import -BundlePath D:\dsh-session-export [-TargetWorkspace D:\new-workspace] [-WorkspaceTitle "标题"] [-RootIdsFile roots.txt] [-Mode Move|Copy] [-Overwrite]

导入模式:
  -Mode Move（默认）  保持原会话 ID；若本机已有同一 ID，未加 -Overwrite 会报错；
                       加 -Overwrite 会先备份再覆盖，并把该会话从旧工作区移到目标工作区（本机换工作区=移动）
  -Mode Copy          为包内每个会话生成新的 ID 后复制到目标工作区，原对话保持在本机原工作区不变

查看会话包中包含哪些对话:
  dsh-session-move.ps1 list-bundle -BundlePath D:\dsh-session-export.zip [-ListFile list.json]

删除本机对话（会同时删除其子会话，并从工作区、归档、置顶列表移除；先备份）:
  dsh-session-move.ps1 delete -SessionIds "id1,id2" [-DshHome D:\dsh-home] [-NoBackup]

查看备份列表（全量本地备份 / 会话导入备份 / 会话删除备份）:
  dsh-session-move.ps1 list-backups [-BackupDir D:\backups] [-ListFile backups.json]
  -BackupDir 是备份基目录；默认取配置 backupDir，再默认 %LOCALAPPDATA%\dsh-git-backup\backups

还原备份（还原前需要完全退出 DSH）:
  dsh-session-move.ps1 restore-backup -BackupPath D:\backups\20261217-120000 [-DshHome D:\dsh-home] [-PathMapFile map.json] [-Force]
  - 若 <BackupPath>\dsh-home 存在，视为全量本地备份，转交 dsh-git-backup.ps1 的 restore-backup 还原：
    -PathMapFile 指定工作区路径映射 JSON；-Force 在版本不一致时强制继续
  - 否则视为会话导入/删除备份，恢复到 DSH_HOME；还原前自动保存 safety 备份到
    <backupDir>\session-restores\<时间戳>\（-PathMapFile 仅用于全量备份）
  - 备份目录不存在时报错；不带 -AllowRunning 会先检测 DSH 是否在运行

清理未被会话引用的附件共享对象（默认只预览，不删除）:
  dsh-session-move.ps1 cleanup-attachments [-DshHome D:\dsh-home] [-BackupDir D:\backups] [-ListFile report.json] [-Apply]
  加 -Apply 才实际清理：helper 先把待删对象备份到 <BackupDir>\attachment-cleanup\<时间戳>\ 并写 manifest，再删除

共同参数:
  -DshHome <目录>         DSH_HOME；默认取配置 dshHome、环境变量 DSH_HOME 或 ~\.dsh
  -ConfigPath <文件>     配置文件；默认使用脚本目录的 dsh-backup.config.json
  -ListFile <文件>       list / list-bundle / list-backups / cleanup-attachments 可把 JSON 结果另存到该文件
  export/import/delete/restore-backup/cleanup-attachments: -AllowRunning 允许 DSH 运行时操作（不推荐，仅测试用）
  import: -NoBackup 不保留备份（不推荐）
'@
    exit 0
}

if ($Action -eq 'list-bundle') {
    if (-not $BundlePath) { throw '请指定会话包路径（-BundlePath），可以是文件夹或 ZIP。' }
    $bundleFull = [IO.Path]::GetFullPath($BundlePath)
    if (-not (Test-Path -LiteralPath $bundleFull)) { throw "会话包路径不存在: $bundleFull" }
    $extractDir = $null
    $bundleRoot = $null
    try {
        if (Test-Path -LiteralPath $bundleFull -PathType Leaf) {
            Add-Type -AssemblyName System.IO.Compression
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            $extractDir = Join-Path (Get-RunTempDir) ('dsh-session-zip-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $extractDir -Force | Out-Null
            Expand-ZipToDirectoryLong -ZipPath $bundleFull -Destination $extractDir
            $bundleRoot = Find-BundleRoot -Dir $extractDir
        } else {
            $bundleRoot = Find-BundleRoot -Dir $bundleFull
        }
        if (-not $bundleRoot) { throw '会话包中找不到 manifest.json。' }
        $result = Invoke-SessionHelper -Arguments @('list-bundle', '--bundle-dir', $bundleRoot)
    } finally {
        if ($extractDir -and (Test-Path -LiteralPath $extractDir)) {
            Remove-PathLong $extractDir
        }
    }
    if ($ListFile) {
        $jsonText = $result | ConvertTo-Json -Depth 30
        $listFull = [IO.Path]::GetFullPath($ListFile)
        $listDir = Split-Path -Parent $listFull
        if ($listDir -and -not (Test-Path -LiteralPath $listDir)) { New-Item -ItemType Directory -Path $listDir -Force | Out-Null }
        [IO.File]::WriteAllText($listFull, $jsonText, (New-Object System.Text.UTF8Encoding($false)))
    }
    Write-Output "会话包: $bundleFull"
    $machine = ''
    try { if ($result.source -and $result.source.machine) { $machine = [string]$result.source.machine } } catch { }
    Write-Output ("来源设备: {0} | 创建时间: {1}" -f $machine, $result.createdAt)
    Write-Output ("可导入根对话: {0} 个（会话共 {1} 个；附件 {2} 个；缺失附件 {3} 个）" -f $result.rootCount, $result.sessionCount, $result.attachmentCount, @($result.missingAttachments).Count)
    foreach ($r in $result.roots) {
        $time = ''
        try { if ([double]$r.updatedAt -gt 0) { $time = [DateTimeOffset]::FromUnixTimeMilliseconds([long]$r.updatedAt).LocalDateTime.ToString('yyyy-MM-dd HH:mm') } } catch { }
        Write-Output ("{0} | {1} | 子会话 {2} 个 | 原路径: {3} | {4}" -f $r.id, $r.title, $r.subagentCount, $r.sourceCwd, $time)
    }
    exit 0
}

if ($Action -eq 'list') {
    $result = Invoke-SessionHelper -Arguments @('list', '--dsh-home', $DshHome)
    if ($ListFile) {
        $jsonText = $result | ConvertTo-Json -Depth 30
        $listFull = [IO.Path]::GetFullPath($ListFile)
        $listDir = Split-Path -Parent $listFull
        if ($listDir -and -not (Test-Path -LiteralPath $listDir)) { New-Item -ItemType Directory -Path $listDir -Force | Out-Null }
        [IO.File]::WriteAllText($listFull, $jsonText, (New-Object System.Text.UTF8Encoding($false)))
    }
    Write-Output "DSH_HOME: $DshHome"
    Write-Output ("可迁移对话: {0} 个（另有 {1} 个子会话会自动随父对话包含）" -f @($result.sessions).Count, $result.subagentCount)
    if (@($result.unreadable).Count -gt 0) {
        Write-Output ("警告: 有 {0} 个会话日志无法读取。" -f @($result.unreadable).Count)
    }
    foreach ($s in $result.sessions) {
        $ws = if ($s.workspaceTitle) { $s.workspaceTitle } else { '(未归属工作区)' }
        $time = ''
        try { if ([double]$s.updatedAt -gt 0) { $time = [DateTimeOffset]::FromUnixTimeMilliseconds([long]$s.updatedAt).LocalDateTime.ToString('yyyy-MM-dd HH:mm') } } catch { }
        $flags = @()
        if ($s.archived) { $flags += '归档' }
        if ($s.pinned) { $flags += '置顶' }
        $flagText = if ($flags.Count -gt 0) { ' [' + ($flags -join ',') + ']' } else { '' }
        Write-Output ("{0}{1} | {2} | {3} | {4} | {5}" -f $s.sessionId, $flagText, $s.title, $ws, $time, (Format-SessionSize -Bytes $s.sizeBytes))
    }
    exit 0
}

if ($Action -eq 'list-backups') {
    $backupBase = Resolve-BackupBaseDir -Override $BackupDir
    $result = Invoke-SessionHelper -Arguments @('list-backups', '--backup-dir', $backupBase)
    if ($ListFile) { Write-JsonResultFile -Path $ListFile -Data $result }
    $entries = @(Get-ResultValue -Object $result -Names @('entries') -Default @())
    $shownDir = [string](Get-ResultValue -Object $result -Names @('backupDir') -Default $backupBase)
    Write-Output "备份目录: $shownDir"
    Write-Output ("备份条数: {0} 个" -f $entries.Count)
    foreach ($e in $entries) {
        $typeRaw = [string](Get-ResultValue -Object $e -Names @('type') -Default '')
        $typeText = $typeRaw
        switch ($typeRaw) {
            'full' { $typeText = '全量' }
            'import' { $typeText = '导入' }
            'delete' { $typeText = '删除' }
        }
        if (-not $typeText) { $typeText = '未知' }
        $parts = @()
        $nameText = [string](Get-ResultValue -Object $e -Names @('name') -Default '')
        if ($nameText) { $parts += $nameText }
        $timeText = Format-BackupTimeText -Value (Get-ResultValue -Object $e -Names @('createdAt') -Default $null)
        if ($timeText) { $parts += $timeText }
        $summaryText = Format-BackupSummary -Value (Get-ResultValue -Object $e -Names @('summary') -Default $null)
        if ($summaryText) { $parts += $summaryText }
        $pathText = [string](Get-ResultValue -Object $e -Names @('path') -Default '')
        if ($pathText) { $parts += $pathText }
        Write-Output ("[{0}] {1}" -f $typeText, ($parts -join ' | '))
    }
    foreach ($w in @(Get-ResultValue -Object $result -Names @('warnings') -Default @())) {
        if ($w) { Write-Output ("警告: {0}" -f [string]$w) }
    }
    exit 0
}

if ($Action -eq 'export') {
    if (-not $AllowRunning -and (Test-DshRunning)) {
        throw '检测到 DSH 正在运行。请完全退出 DSH（包括托盘和后台进程）后再导出对话。'
    }
    $ids = @(Split-SessionIds -Text $SessionIds)
    if ($ids.Count -eq 0) { throw '请至少指定一个会话 ID（-SessionIds）。' }
    $outArg = $OutDir
    if (-not $outArg) { $outArg = Join-Path (Get-EffectiveSessionExportDir) ('session-package-' + (Get-Date -Format 'yyyyMMdd-HHmmss')) }
    $outFull = [IO.Path]::GetFullPath($outArg).TrimEnd('\')
    $exportsRoot = [IO.Path]::GetFullPath((Get-EffectiveSessionExportDir)).TrimEnd('\')
    if (-not $outFull.StartsWith($exportsRoot + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw ("会话包只能导出到工具目录下的 exports 文件夹内：{0}" -f $exportsRoot)
    }
    $rootOfOut = [IO.Path]::GetPathRoot($outFull).TrimEnd('\')
    if ($outFull -ieq $rootOfOut) { throw '不能导出到磁盘根目录，请选择子目录。' }
    if ($outFull -ieq $DshHome -or $outFull.StartsWith($DshHome + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw '导出目录不能在 DSH_HOME 内。'
    }
    if ($DshHome.StartsWith($outFull + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw '导出目录不能包含 DSH_HOME。'
    }
    if (Test-Path -LiteralPath $outFull -PathType Leaf) { throw "输出路径已存在且是一个文件: $outFull" }
    if (Test-Path -LiteralPath $outFull -PathType Container) {
        if (@(Get-ChildItem -LiteralPath $outFull -Force).Count -gt 0) { throw "输出目录已存在且非空: $outFull" }
    }
    $zipFull = $outFull + '.zip'
    if ($Zip -and (Test-Path -LiteralPath $zipFull -PathType Container)) { throw "ZIP 输出路径是一个目录: $zipFull" }

    $parent = Split-Path -Parent $outFull
    if (-not $parent) { throw '无效的输出目录。' }
    if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    $runDir = Get-RunTempDir
    $idsFile = Join-Path $runDir ('dsh-session-ids-' + [guid]::NewGuid().ToString('N') + '.txt')
    $tmpDir = Join-Path $parent ('.dsh-session-export-' + [guid]::NewGuid().ToString('N'))
    try {
        [IO.File]::WriteAllText($idsFile, ($ids -join "`r`n") + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
        $argsList = @('export', '--dsh-home', $DshHome, '--out-dir', $tmpDir, '--ids-file', $idsFile, '--machine', [string]$env:COMPUTERNAME)
        $result = Invoke-SessionHelper -Arguments $argsList
        $finalPath = $tmpDir
        if ($Zip) {
            $leaf = Split-Path -Leaf $outFull
            New-FolderZip -SourceDir $tmpDir -ZipPath $zipFull -TopName $leaf
            $finalPath = $zipFull
            if ($KeepFolder) {
                if (Test-Path -LiteralPath $outFull -PathType Container) { Remove-Item -LiteralPath $outFull -Force }
                [IO.Directory]::Move($tmpDir, $outFull)
            } else {
                Remove-PathLong $tmpDir
            }
        } else {
            if (Test-Path -LiteralPath $outFull -PathType Container) { Remove-Item -LiteralPath $outFull -Force }
            [IO.Directory]::Move($tmpDir, $outFull)
            $finalPath = $outFull
        }
        Write-Output "会话包已导出：$finalPath"
        Write-Output ("根对话: {0} 个；包含子会话共 {1} 个；附件: {2} 个；缺失附件: {3} 个" -f $result.rootCount, $result.sessionCount, $result.attachmentCount, @($result.missingAttachments).Count)
        if (@($result.missingAttachments).Count -gt 0) {
            foreach ($m in @($result.missingAttachments) | Select-Object -First 10) {
                Write-Output ("警告: 缺少附件 {0} {1}" -f $m.type, $m.attachmentId)
            }
        }
        Write-Output '提示：在另一台电脑上用 DSH 的“对话导入”页把此会话包导入任意工作区即可继续这段对话。'
    } catch {
        Remove-PathLong $tmpDir
        if ($Zip -and (Test-Path -LiteralPath $zipFull -PathType Leaf)) { Remove-Item -LiteralPath $zipFull -Force -ErrorAction SilentlyContinue }
        throw
    } finally {
        Remove-Item -LiteralPath $idsFile -Force -ErrorAction SilentlyContinue
    }
    exit 0
}

if ($Action -eq 'import') {
    if (-not $AllowRunning -and (Test-DshRunning)) {
        throw '检测到 DSH 正在运行。请完全退出 DSH（包括托盘和后台进程）后再导入对话。'
    }
    if (-not $BundlePath) { throw '请指定会话包路径（-BundlePath），可以是文件夹或 ZIP。' }
    if (-not $TargetWorkspace) { throw '请指定目标工作区目录（-TargetWorkspace）。' }
    $bundleFull = [IO.Path]::GetFullPath($BundlePath)
    if (-not (Test-Path -LiteralPath $bundleFull)) { throw "会话包路径不存在: $bundleFull" }
    $targetFull = [IO.Path]::GetFullPath($TargetWorkspace).TrimEnd('\')
    if (-not (Test-Path -LiteralPath $targetFull -PathType Container)) {
        throw "目标工作区目录不存在或不是目录：$targetFull。请先创建该文件夹。"
    }
    $extractDir = $null
    $bundleRoot = $null
    try {
        if (Test-Path -LiteralPath $bundleFull -PathType Leaf) {
            Add-Type -AssemblyName System.IO.Compression
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            $extractDir = Join-Path (Get-RunTempDir) ('dsh-session-zip-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $extractDir -Force | Out-Null
            Expand-ZipToDirectoryLong -ZipPath $bundleFull -Destination $extractDir
            $bundleRoot = Find-BundleRoot -Dir $extractDir
        } else {
            $bundleRoot = Find-BundleRoot -Dir $bundleFull
        }
        if (-not $bundleRoot) { throw '会话包中找不到 manifest.json。' }
        $argsList = @('import', '--dsh-home', $DshHome, '--bundle-dir', $bundleRoot, '--target-workspace', $targetFull)
        if ($WorkspaceTitle) { $argsList += @('--workspace-title', $WorkspaceTitle) }
        if ($RootIdsFile) {
            $rootsFull = [IO.Path]::GetFullPath($RootIdsFile)
            if (-not (Test-Path -LiteralPath $rootsFull -PathType Leaf)) { throw "选择的会话 ID 文件不存在: $rootsFull" }
            $argsList += @('--root-ids-file', $rootsFull)
        }
        if ($Mode -eq 'Copy') {
            $argsList += @('--copy')
        } elseif ($Overwrite) {
            $argsList += @('--overwrite')
        }
        if (-not $NoBackup) {
            $backupBase = [string](Get-CfgValue -Name 'backupDir' -Default '')
            if (-not $backupBase) { $backupBase = Join-Path $env:LOCALAPPDATA 'dsh-git-backup\backups' }
            $backupBase = Join-Path $backupBase 'session-imports'
            $argsList += @('--backup-dir', $backupBase)
        } else {
            $argsList += @('--no-backup')
        }
        $result = Invoke-SessionHelper -Arguments $argsList
        $createdText = if ($result.targetWorkspace.created) { '（新建工作区）' } else { '' }
        $modeText = if ($result.mode -eq 'copy') { '复制' } else { '导入' }
        Write-Output ("{0}完成：{1} 个对话{2} ->「{3}」({4})" -f $modeText, $result.sessionCount, $createdText, $result.targetWorkspace.title, $result.targetWorkspace.path)
        Write-Output ("根对话: {0} 个；包含子会话共 {1} 个；附件复制: {2}；跳过已存在: {3}" -f @($result.roots).Count, $result.sessionCount, $result.attachmentsCopied, $result.attachmentsSkipped)
        if ($result.backupDir) { Write-Output ("原 DSH 数据备份：{0}" -f $result.backupDir) }
        if ($result.mode -eq 'copy') {
            Write-Output ("新的根会话 ID: {0}" -f ((@($result.roots)) -join ', '))
            Write-Output '复制模式：原对话仍保留在本机原工作区；启动 DSH 后，在目标工作区即可看到新复制的对话。'
        } else {
            Write-Output '完成。启动 DSH 后，在目标工作区即可看到导入的对话。注意：同时只在一台电脑继续同一段对话。'
        }
    } finally {
        if ($extractDir -and (Test-Path -LiteralPath $extractDir)) {
            Remove-PathLong $extractDir
        }
    }
    exit 0
}

if ($Action -eq 'delete') {
    if (-not $AllowRunning -and (Test-DshRunning)) {
        throw '检测到 DSH 正在运行。请完全退出 DSH（包括托盘和后台进程）后再删除对话。'
    }
    $ids = @(Split-SessionIds -Text $SessionIds)
    if ($ids.Count -eq 0) { throw '请至少指定一个会话 ID（-SessionIds）。' }
    $runDir = Get-RunTempDir
    $idsFile = Join-Path $runDir ('dsh-session-delete-ids-' + [guid]::NewGuid().ToString('N') + '.txt')
    try {
        [IO.File]::WriteAllText($idsFile, ($ids -join "`r`n") + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
        $argsList = @('delete', '--dsh-home', $DshHome, '--ids-file', $idsFile)
        if (-not $NoBackup) {
            $backupBase = [string](Get-CfgValue -Name 'backupDir' -Default '')
            if (-not $backupBase) { $backupBase = Join-Path $env:LOCALAPPDATA 'dsh-git-backup\backups' }
            $argsList += @('--backup-dir', (Join-Path $backupBase 'session-deletes'))
        } else {
            $argsList += '--no-backup'
        }
        $result = Invoke-SessionHelper -Arguments $argsList
        Write-Output ("已删除对话：{0} 个（根对话 {1} 个，子会话 {2} 个；会话目录 {3} 个）" -f @($result.deletedIds).Count, $result.rootCount, $result.subagentCount, $result.removedSessionDirs)
        Write-Output ("已清理引用：工作区 {0} 条（{1} 个工作区）、归档 {2} 条、置顶 {3} 条" -f $result.workspaceRefsRemoved, $result.workspacesTouched, $result.archivedRemoved, $result.pinnedRemoved)
        if ($result.backupDir) { Write-Output ("删除前备份：{0}" -f $result.backupDir) } else { Write-Output '未保留备份（-NoBackup）。' }
        Write-Output '附件共享对象未删除；启动 DSH 后列表不再显示已删除的对话。'
    } finally {
        Remove-Item -LiteralPath $idsFile -Force -ErrorAction SilentlyContinue
    }
    exit 0
}

if ($Action -eq 'restore-backup') {
    if (-not $AllowRunning -and (Test-DshRunning)) {
        throw '检测到 DSH 正在运行。请完全退出 DSH（包括托盘和后台进程）后再还原备份。'
    }
    if (-not $BackupPath) { throw '请指定备份目录（-BackupPath）。' }
    $backupFull = [IO.Path]::GetFullPath($BackupPath)
    if (-not (Test-Path -LiteralPath $backupFull)) { throw "备份路径不存在: $backupFull" }
    if (-not (Test-Path -LiteralPath $backupFull -PathType Container)) { throw "备份路径不是文件夹: $backupFull" }
    $backupFull = $backupFull.TrimEnd('\')
    if ($backupFull -match '^[A-Za-z]:$') { $backupFull = $backupFull + '\' }

    $fullHomePath = Join-Path $backupFull 'dsh-home'
    if (Test-Path -LiteralPath $fullHomePath -PathType Container) {
        $mainScript = Join-Path $scriptDir 'dsh-git-backup.ps1'
        if (-not (Test-Path -LiteralPath $mainScript -PathType Leaf)) { throw "找不到主脚本: $mainScript" }
        $splat = @{ Action = 'restore-backup'; BackupPath = $backupFull }
        if ($PSBoundParameters.ContainsKey('DshHome') -or $PSBoundParameters.ContainsKey('ConfigPath')) { $splat['DshHome'] = $DshHome }
        if ($PathMapFile) {
            $mapFull = [IO.Path]::GetFullPath($PathMapFile)
            if (-not (Test-Path -LiteralPath $mapFull -PathType Leaf)) { throw "路径映射文件不存在: $mapFull" }
            $splat['PathMapFile'] = $mapFull
        }
        if ($Force) { $splat['Force'] = $true }
        if ($AllowRunning) { $splat['AllowRunning'] = $true }
        Write-Output '备份类型: 全量本地备份'
        Write-Output "备份路径: $backupFull"
        Write-Output "调用主脚本还原: $mainScript"
        & $mainScript @splat
        $mainOk = $?
        $mainCode = $LASTEXITCODE
        if (-not $mainOk) {
            if ($null -ne $mainCode -and [int]$mainCode -ne 0) { exit ([int]$mainCode) }
            exit 1
        }
        exit 0
    }

    if ($PathMapFile) { Write-Output '提示：-PathMapFile 仅用于全量本地备份的还原，会话备份恢复将忽略该参数。' }
    $backupBase = Resolve-BackupBaseDir
    $safetyBase = Join-Path $backupBase 'session-restores'
    $result = Invoke-SessionHelper -Arguments @('restore-backup', '--backup-path', $backupFull, '--dsh-home', $DshHome, '--safety-backup-dir', $safetyBase)

    $typeRaw = [string](Get-ResultValue -Object $result -Names @('type') -Default '')
    $typeText = '会话备份'
    if ($typeRaw -eq 'import') { $typeText = '会话导入备份' }
    elseif ($typeRaw -eq 'delete') { $typeText = '会话删除备份' }
    elseif ($typeRaw -eq 'full') { $typeText = '全量本地备份' }
    elseif ($typeRaw) { $typeText = $typeRaw }
    $restoredDirs = @(Get-ResultValue -Object $result -Names @('restoredSessionDirs') -Default @())
    $restoredCount = Get-ResultCount -Value (Get-ResultValue -Object $result -Names @('restoredDirCount') -Default $null)
    if ($null -eq $restoredCount) { $restoredCount = $restoredDirs.Count }
    $shownHome = [string](Get-ResultValue -Object $result -Names @('dshHome') -Default $DshHome)
    $shownBackupPath = [string](Get-ResultValue -Object $result -Names @('backupPath') -Default $backupFull)

    Write-Output ("备份类型: {0}" -f $typeText)
    Write-Output ("备份路径: {0}" -f $shownBackupPath)
    Write-Output ("DSH_HOME: {0}" -f $shownHome)
    Write-Output ("恢复的会话目录: {0} 个" -f $restoredCount)
    $shownDirs = @($restoredDirs | Select-Object -First 20)
    foreach ($d in $shownDirs) { if ($d) { Write-Output ("  - {0}" -f [string]$d) } }
    if ($restoredDirs.Count -gt $shownDirs.Count) { Write-Output ("  ... 另有 {0} 个目录未列出" -f ($restoredDirs.Count - $shownDirs.Count)) }
    $wsRestored = Get-ResultValue -Object $result -Names @('restoredWorkspaceJson') -Default $null
    $wsPath = [string](Get-ResultValue -Object $result -Names @('restoredWorkspaceJsonPath') -Default '')
    if ($null -ne $wsRestored) {
        if ([bool]$wsRestored) {
            if ($wsPath) { Write-Output ("工作区索引 workspace.json: 已恢复（{0}）" -f $wsPath) }
            else { Write-Output '工作区索引 workspace.json: 已恢复' }
        } else {
            Write-Output '工作区索引 workspace.json: 本次备份未包含或未改动'
        }
    }
    $safetyDir = [string](Get-ResultValue -Object $result -Names @('safetyBackupDir') -Default '')
    if ($safetyDir) { Write-Output ("还原前安全备份: {0}" -f $safetyDir) } else { Write-Output '还原前安全备份: (无)' }
    $safetyManifest = [string](Get-ResultValue -Object $result -Names @('safetyManifest') -Default '')
    if ($safetyManifest) { Write-Output ("安全备份清单: {0}" -f $safetyManifest) }
    foreach ($w in @(Get-ResultValue -Object $result -Names @('warnings') -Default @())) {
        if ($w) { Write-Output ("警告: {0}" -f [string]$w) }
    }
    Write-Output '还原完成。'
    exit 0
}

if ($Action -eq 'cleanup-attachments') {
    if (-not $AllowRunning -and (Test-DshRunning)) {
        throw '检测到 DSH 正在运行。请完全退出 DSH（包括托盘和后台进程）后再还原备份。'
    }
    $backupBase = Resolve-BackupBaseDir -Override $BackupDir
    $argsList = @('cleanup-attachments', '--dsh-home', $DshHome)
    if ($Apply) { $argsList += '--apply' }
    $argsList += @('--backup-dir', $backupBase)
    $result = Invoke-SessionHelper -Arguments $argsList
    if ($ListFile) { Write-JsonResultFile -Path $ListFile -Data $result }

    $applyVal = Get-ResultValue -Object $result -Names @('apply') -Default $null
    if ($null -ne $applyVal) { $applied = [bool]$applyVal } else { $applied = [bool]$Apply }
    $uniCount = Get-ResultCount -Value (Get-ResultValue -Object $result -Names @('unreferencedCount') -Default $null)
    if ($null -eq $uniCount) { $uniCount = 0 }
    $uniBytes = 0.0
    try { $uniBytes = [double](Get-ResultValue -Object $result -Names @('unreferencedBytes') -Default 0) } catch { $uniBytes = 0.0 }
    $homeShown = [string](Get-ResultValue -Object $result -Names @('dshHome') -Default $DshHome)
    $attDir = [string](Get-ResultValue -Object $result -Names @('attachmentsDir') -Default '')

    Write-Output "DSH_HOME: $homeShown"
    if ($attDir) { Write-Output "附件目录: $attDir" }
    if ($applied) { Write-Output '模式: 清理（已应用）' } else { Write-Output '模式: 预览（不删除任何文件；加 -Apply 才会执行清理）' }
    Write-Output ("未被引用的附件对象: {0} 个，共 {1}" -f $uniCount, (Format-SessionSize -Bytes $uniBytes))
    $totalFiles = Get-ResultCount -Value (Get-ResultValue -Object $result -Names @('totalFiles') -Default $null)
    $refCount = Get-ResultCount -Value (Get-ResultValue -Object $result -Names @('referencedCount') -Default $null)
    if ($null -ne $totalFiles) {
        if ($null -ne $refCount) { Write-Output ("附件对象: 共 {0} 个（被引用 {1} 个）" -f $totalFiles, $refCount) }
        else { Write-Output ("附件对象: 共 {0} 个" -f $totalFiles) }
    }
    if ($applied) {
        $removedCount = Get-ResultCount -Value (Get-ResultValue -Object $result -Names @('removedCount') -Default $null)
        if ($null -eq $removedCount) { $removedCount = $uniCount }
        $removedBytes = $uniBytes
        try {
            $rb = Get-ResultValue -Object $result -Names @('removedBytes') -Default $null
            if ($null -ne $rb) { $removedBytes = [double]$rb }
        } catch { }
        $removedDirs = Get-ResultCount -Value (Get-ResultValue -Object $result -Names @('removedEmptyDirs') -Default $null)
        if ($null -ne $removedDirs) {
            Write-Output ("清理结果: 已删除文件 {0} 个、释放 {1}；删除空目录 {2} 个" -f $removedCount, (Format-SessionSize -Bytes $removedBytes), $removedDirs)
        } else {
            Write-Output ("清理结果: 已删除文件 {0} 个、释放 {1}" -f $removedCount, (Format-SessionSize -Bytes $removedBytes))
        }
        $backupCreated = [string](Get-ResultValue -Object $result -Names @('backupDir') -Default '')
        if ($backupCreated) { Write-Output ("清理前备份: {0}" -f $backupCreated) } else { Write-Output '清理前备份: (helper 未返回备份目录)' }
        $manifestPath = [string](Get-ResultValue -Object $result -Names @('manifestPath') -Default '')
        if ($manifestPath) { Write-Output ("清理清单: {0}" -f $manifestPath) }
    }
    $samples = @(Get-ResultValue -Object $result -Names @('sampleUnreferenced') -Default @())
    if ($samples.Count -gt 0) {
        Write-Output ("未引用对象样本（前 {0} 个）:" -f $samples.Count)
        foreach ($s in $samples) { if ($s) { Write-Output ("  - {0}" -f [string]$s) } }
    }
    foreach ($w in @(Get-ResultValue -Object $result -Names @('warnings') -Default @())) {
        if ($w) { Write-Output ("警告: {0}" -f [string]$w) }
    }
    if (-not $applied) { Write-Output '预览完成，未删除任何文件。确认无误后加 -Apply 执行清理（清理前会自动备份）。' }
    else { Write-Output '清理完成。' }
    exit 0
}
