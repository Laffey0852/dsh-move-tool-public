param(
    [ValidateSet('menu', 'export', 'export-zip', 'restore-folder', 'restore-zip', 'plugins', 'status', 'git-pack', 'git-restore', 'pack', 'restore')]
    [string]$Action = 'menu'
)

$ErrorActionPreference = 'Stop'
$scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$mainScript = Join-Path $scriptDir 'dsh-git-backup.ps1'
$configPath = Join-Path $scriptDir 'dsh-backup.config.json'

$cfg = $null
if (Test-Path -LiteralPath $configPath -PathType Leaf) {
    try {
        $cfg = Get-Content -Raw -Encoding UTF8 -LiteralPath $configPath | ConvertFrom-Json
    } catch {
        throw ("配置文件不是有效的 JSON：{0}" -f $configPath)
    }
}

function Get-CfgValue {
    param([string]$Name, $Default = $null)
    if ($null -ne $cfg -and $null -ne $cfg.PSObject.Properties[$Name]) {
        $v = $cfg.$Name
        if ($null -ne $v) { return $v }
    }
    return $Default
}

$repo = [string](Get-CfgValue -Name 'repo' -Default '')
if (-not $repo) { $repo = $scriptDir }
$exportDefault = [string](Get-CfgValue -Name 'exportDir' -Default '')
if (-not $exportDefault) {
    if (Test-Path -LiteralPath 'D:\' -PathType Container) { $exportDefault = 'D:\dsh-snapshot' }
    else { $exportDefault = Join-Path $env:USERPROFILE 'dsh-snapshot' }
}
$dshHomeDisplay = [string](Get-CfgValue -Name 'dshHome' -Default '')
if (-not $dshHomeDisplay) { $dshHomeDisplay = $env:DSH_HOME }
if (-not $dshHomeDisplay) { $dshHomeDisplay = Join-Path $env:USERPROFILE '.dsh' }
$profileDisplay = [string](Get-CfgValue -Name 'profile' -Default '')
if (-not $profileDisplay) { if ($env:DSH_PROFILE) { $profileDisplay = $env:DSH_PROFILE } else { $profileDisplay = 'desktop' } }

# Running from an extracted GitHub ZIP / snapshot folder: restore from this folder.
if (Test-Path -LiteralPath (Join-Path $scriptDir 'manifest.json') -PathType Leaf) {
    $repo = $scriptDir
}
$repo = [IO.Path]::GetFullPath($repo).TrimEnd('\')

function Test-DshRunning {
    try {
        $procs = Get-Process -ErrorAction SilentlyContinue | Where-Object {
            $_.ProcessName -like 'DeepSeek Harness*' -or $_.ProcessName -eq 'dsh'
        }
        return (@($procs).Count -gt 0)
    } catch { return $false }
}

function Wait-DshClosed {
    $announced = $false
    while (Test-DshRunning) {
        if (-not $announced) {
            Write-Host ''
            Write-Host '检测到 DSH 正在运行。请完全退出 DSH（包括托盘和后台进程）。' -ForegroundColor Yellow
            Write-Host '关闭后本窗口会自动继续，不需要重新双击。'
            Write-Host '原因：DSH 运行时可能正在写会话/数据库文件，运行中复制到的可能是写了一半的文件。'
            $announced = $true
        }
        Start-Sleep -Seconds 2
    }
    if ($announced) { Write-Host 'DSH 已关闭，继续...' }
}

function Start-GitHubDesktop {
    $candidates = @(
        (Join-Path $env:LOCALAPPDATA 'GitHubDesktop\GitHubDesktop.exe'),
        (Join-Path $env:ProgramFiles 'GitHub Desktop\GitHubDesktop.exe')
    )
    foreach ($p in $candidates) {
        if ($p -and (Test-Path -LiteralPath $p -PathType Leaf)) {
            Start-Process -FilePath $p | Out-Null
            return $true
        }
    }
    return $false
}

function Invoke-Main {
    param([string[]]$MainArgs)
    # Array splatting passes values positionally; convert "-Name value" / "-Switch"
    # pairs into a hashtable so named parameters and switches bind correctly.
    $splat = @{}
    $positional = @()
    for ($i = 0; $i -lt $MainArgs.Count; $i++) {
        $a = [string]$MainArgs[$i]
        if ($a -match '^-([A-Za-z][A-Za-z0-9]*)$') {
            $name = $Matches[1]
            if ($i + 1 -lt $MainArgs.Count) {
                $next = [string]$MainArgs[$i + 1]
                if ($next -notmatch '^-[A-Za-z]') {
                    $splat[$name] = $next
                    $i++
                    continue
                }
            }
            $splat[$name] = $true
        } else {
            $positional += $a
        }
    }
    if ($positional.Count -gt 0) { $splat['Action'] = $positional[0] }
    & $mainScript @splat
}

function Read-UserPath {
    param([string]$Prompt, [string]$Default)
    $v = Read-Host ("{0} [{1}]" -f $Prompt, $Default)
    if ([string]::IsNullOrWhiteSpace($v)) { $v = $Default }
    $v = $v.Trim().Trim('"')
    return $v
}

function Read-YesNo {
    param([string]$Prompt, [bool]$DefaultYes = $true)
    $hint = if ($DefaultYes) { 'Y/n' } else { 'y/N' }
    $v = Read-Host ("{0} [{1}]" -f $Prompt, $hint)
    if ([string]::IsNullOrWhiteSpace($v)) { return $DefaultYes }
    return ($v.Trim() -match '^(y|yes|是|1)$')
}

function Invoke-Export {
    param([switch]$Zip)
    Write-Host ''
    Write-Host '=== 导出快照（不需要 Git / GitHub） ===' -ForegroundColor Cyan
    Write-Host '快照包含：会话、记忆/插件数据、技能、配置、自动化任务，以及所有已登记工作区的工程文件。'
    Write-Host '不包含：凭据、node_modules、DSH 运行时、缓存/日志；插件程序目录不复制，先在快照里放清单、配置和插件数据，目标电脑再安装插件。'
    Write-Host ''
    $out = Read-UserPath '快照输出文件夹' $exportDefault
    $migratePlugins = Read-YesNo '是否迁移插件（插件清单 + profile 配置 + 插件数据；不复制 node_modules）？' $true
    Wait-DshClosed
    $mainArgs = @('export', '-OutDir', $out)
    if ($Zip) { $mainArgs += '-Zip' }
    if (-not $migratePlugins) { $mainArgs += '-SkipPlugins' }
    Invoke-Main -MainArgs $mainArgs
    Write-Host ''
    Write-Host '导出完成。' -ForegroundColor Green
    if ($Zip) {
        Write-Host ("把 ZIP 复制到另一台电脑（也可以发 QQ / 网盘 / 拷 U 盘）：{0}.zip" -f $out)
        Write-Host 'ZIP 里带一个顶层文件夹，解压后只会多出一个文件夹；双击里面的 DSH搬家工具.bat 选「从快照文件夹还原」；'
        Write-Host '或者在工具里直接选「从 ZIP 还原」。默认只保留 ZIP，临时快照文件夹会自动清理。'
    } else {
        Write-Host ("把整个快照文件夹复制到另一台电脑（也可以自己压缩成 ZIP 再发）：{0}" -f $out)
        Write-Host '目标电脑双击快照文件夹里的 DSH搬家工具.bat 选「从快照文件夹还原」。'
    }
}

function Invoke-RestoreWithFallback {
    param([string]$RepoPath)
    try {
        Invoke-Main -MainArgs @('restore', '-Repo', $RepoPath)
        return $true
    } catch {
        $msg = $_.Exception.Message
        if ($msg -notmatch 'DSH version mismatch') { throw }
        Write-Host ''
        Write-Host ("版本不一致：{0}" -f $msg) -ForegroundColor Yellow
        Write-Host '快照和本机 DSH 版本不同。直接继续还原可能不兼容（会话数据、插件配置等）。' -ForegroundColor Yellow
        Write-Host '更稳妥的做法：先在目标电脑安装与快照相同的 DSH 版本，再重新还原。' -ForegroundColor Yellow
        if (-not (Read-YesNo '仍要强制继续还原吗？' $false)) {
            Write-Host '已取消还原，本机数据没有被改动。' -ForegroundColor Yellow
            return $false
        }
        Write-Host '正在使用 -Force 强制还原 ...' -ForegroundColor Yellow
        Invoke-Main -MainArgs @('restore', '-Repo', $RepoPath, '-Force')
        return $true
    }
}

function Invoke-RestoreFolder {
    param([string]$Path)
    Write-Host ''
    Write-Host '=== 从快照文件夹还原（不需要 Git / GitHub） ===' -ForegroundColor Cyan
    if (-not $Path) {
        $default = if (Test-Path -LiteralPath (Join-Path $scriptDir 'manifest.json') -PathType Leaf) { $scriptDir } else { $repo }
        $Path = Read-UserPath '快照文件夹路径' $default
    }
    $Path = [IO.Path]::GetFullPath($Path.Trim().Trim('"')).TrimEnd('\')
    if (-not (Test-Path -LiteralPath (Join-Path $Path 'manifest.json') -PathType Leaf)) {
        throw ("该文件夹里没有 manifest.json，不是 DSH 快照：{0}" -f $Path)
    }
    Write-Host ("快照：{0}" -f $Path)
    Write-Host '还原前会自动备份本机现有 DSH 数据（备份位置见输出）。'
    Wait-DshClosed
    [void](Invoke-RestoreWithFallback -RepoPath $Path)
}

function Invoke-RestoreZip {
    Write-Host ''
    Write-Host '=== 从 ZIP 还原（不需要 Git / GitHub） ===' -ForegroundColor Cyan
    $defaultZip = $exportDefault.TrimEnd('\') + '.zip'
    $cands = @(Get-ChildItem -LiteralPath $scriptDir -Filter '*.zip' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
    if ($cands.Count -gt 0) { $defaultZip = $cands[0].FullName }
    $zipPath = Read-UserPath 'ZIP 文件路径' $defaultZip
    $zipPath = [IO.Path]::GetFullPath($zipPath.Trim().Trim('"'))
    if (-not (Test-Path -LiteralPath $zipPath -PathType Leaf)) {
        throw ("找不到 ZIP 文件：{0}" -f $zipPath)
    }
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('dsh-restore-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    try {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [System.IO.Compression.ZipFile]::ExtractToDirectory($zipPath, $tmp)
        $root = $null
        if (Test-Path -LiteralPath (Join-Path $tmp 'manifest.json') -PathType Leaf) {
            $root = $tmp
        } else {
            foreach ($d in @(Get-ChildItem -LiteralPath $tmp -Directory -Force -ErrorAction SilentlyContinue)) {
                if (Test-Path -LiteralPath (Join-Path $d.FullName 'manifest.json') -PathType Leaf) { $root = $d.FullName; break }
            }
        }
        if (-not $root) { throw 'ZIP 里找不到 manifest.json，请确认这是 DSH 快照 ZIP。' }
        Wait-DshClosed
        [void](Invoke-RestoreWithFallback -RepoPath $root)
    } finally {
        if (Test-Path -LiteralPath $tmp -PathType Container) {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

function Invoke-PluginInstallAction {
    Write-Host ''
    Write-Host '=== 安装 / 检查插件 ===' -ForegroundColor Cyan
    Wait-DshClosed
    Invoke-Main -MainArgs @('install-plugins')
}

function Invoke-GitPackAction {
    if (-not (Test-Path -LiteralPath (Join-Path $repo '.git') -PathType Container)) {
        throw ("找不到 Git 仓库：{0}`n请先在 GitHub Desktop 里选择/克隆仓库，或在 dsh-backup.config.json 里配置 repo。" -f $repo)
    }
    Write-Host '=== GitHub 仓库打包（本地提交） ===' -ForegroundColor Cyan
    Write-Host ("仓库：{0}" -f $repo)
    Wait-DshClosed
    Invoke-Main -MainArgs @('push', '-Repo', $repo, '-NoPush')
    Write-Host ''
    Write-Host '打包完成：快照已在本地生成并提交。' -ForegroundColor Green
    if (Start-GitHubDesktop) {
        Write-Host '已打开 GitHub Desktop。请在左侧选中本仓库，然后点击左上角的 Push origin 上传。'
    } else {
        Write-Host '未找到 GitHub Desktop，请手动打开它，选中本仓库并点击 Push origin。'
    }
}

function Invoke-GitRestoreAction {
    if (-not (Test-Path -LiteralPath (Join-Path $repo '.git') -PathType Container)) {
        throw ("找不到 Git 仓库：{0}`n离线快照文件夹请使用「从快照文件夹还原」。" -f $repo)
    }
    Write-Host '=== 从 GitHub 本地仓库还原 ===' -ForegroundColor Cyan
    Write-Host ("仓库：{0}" -f $repo)
    Write-Host '请先在 GitHub Desktop 左侧选中本仓库，点击 Fetch origin / Pull origin 拉取最新快照。'
    if (Start-GitHubDesktop) {
        Write-Host '拉取完成（或已是最新）后，回到本窗口按回车继续。'
        [void](Read-Host '按回车继续')
    } else {
        Write-Host '未找到 GitHub Desktop，跳过拉取，直接使用当前文件夹里的快照。'
    }
    Wait-DshClosed
    [void](Invoke-RestoreWithFallback -RepoPath $repo)
}

function Show-Menu {
    Write-Host ''
    Write-Host '================ DSH 搬家工具 ================' -ForegroundColor Cyan
    Write-Host ("DSH_HOME : {0}" -f $dshHomeDisplay)
    Write-Host ("Profile  : {0}" -f $profileDisplay)
    Write-Host ("当前仓库/快照: {0}" -f $repo)
    Write-Host ("默认导出目录: {0}" -f $exportDefault)
    Write-Host '----------------------------------------------'
    Write-Host ' 1. 导出快照到文件夹（不需要 Git / GitHub）'
    Write-Host ' 2. 导出 ZIP（解压后是一个文件夹；自动清理临时快照文件夹）'
    Write-Host ' 3. 从快照文件夹还原'
    Write-Host ' 4. 从 ZIP 还原'
    Write-Host ' 5. 安装 / 检查插件'
    Write-Host ' 6. 查看状态 / 环境诊断'
    Write-Host ' 7. 高级：GitHub 仓库打包（本地提交，GitHub Desktop 推送）'
    Write-Host ' 8. 高级：从 GitHub 本地仓库拉取并还原'
    Write-Host ' 0. 退出'
    Write-Host '----------------------------------------------'
    Write-Host '提示：导出/还原请先完全退出 DSH；同一时间只在一台电脑上工作。'
}

if (-not (Test-Path -LiteralPath $mainScript -PathType Leaf)) {
    throw ("找不到主脚本：{0}" -f $mainScript)
}

try {
    if ($Action -eq 'menu') {
        while ($true) {
            Show-Menu
            $choice = Read-Host '请选择'
            if ($null -eq $choice) { break }
            try {
                switch ($choice.Trim()) {
                    '1' { Invoke-Export; [void](Read-Host '按回车返回菜单') }
                    '2' { Invoke-Export -Zip; [void](Read-Host '按回车返回菜单') }
                    '3' { Invoke-RestoreFolder; [void](Read-Host '按回车返回菜单') }
                    '4' { Invoke-RestoreZip; [void](Read-Host '按回车返回菜单') }
                    '5' { Invoke-PluginInstallAction; [void](Read-Host '按回车返回菜单') }
                    '6' { Invoke-Main -MainArgs @('status'); [void](Read-Host '按回车返回菜单') }
                    '7' { Invoke-GitPackAction; [void](Read-Host '按回车返回菜单') }
                    '8' { Invoke-GitRestoreAction; [void](Read-Host '按回车返回菜单') }
                    '0' { break }
                    default { Write-Host '无效选择，请输入 0-8。' -ForegroundColor Yellow; Start-Sleep -Seconds 1; continue }
                }
                if ($choice.Trim() -eq '0') { break }
            } catch {
                Write-Host ''
                Write-Host ("操作失败：{0}" -f $_.Exception.Message) -ForegroundColor Red
                [void](Read-Host '按回车返回菜单')
            }
        }
    } elseif ($Action -eq 'export') {
        Invoke-Export
    } elseif ($Action -eq 'export-zip') {
        Invoke-Export -Zip
    } elseif ($Action -eq 'restore-folder') {
        Invoke-RestoreFolder
    } elseif ($Action -eq 'restore-zip') {
        Invoke-RestoreZip
    } elseif ($Action -eq 'plugins') {
        Invoke-PluginInstallAction
    } elseif ($Action -eq 'status') {
        Invoke-Main -MainArgs @('status')
    } elseif ($Action -eq 'git-pack') {
        Invoke-GitPackAction
    } elseif ($Action -eq 'git-restore') {
        Invoke-GitRestoreAction
    } elseif ($Action -eq 'pack') {
        if (-not (Test-Path -LiteralPath (Join-Path $repo '.git') -PathType Container)) {
            throw ("找不到 Git 仓库：{0}`n打包需要 GitHub Desktop 的本地仓库，或者用带 Git 的 git clone 目录；ZIP 解压文件夹不能用来打包上传。" -f $repo)
        }
        Write-Host '=== DSH 一键打包（本地提交） ===' -ForegroundColor Cyan
        Write-Host ("仓库：{0}" -f $repo)
        Wait-DshClosed
        Invoke-Main -MainArgs @('push', '-Repo', $repo, '-NoPush')
        Write-Host ''
        Write-Host '打包完成：快照已在本地生成并提交。' -ForegroundColor Green
        if (Start-GitHubDesktop) {
            Write-Host '已打开 GitHub Desktop。请在左侧选中本仓库，然后点击左上角的 Push origin 上传。'
        } else {
            Write-Host '未找到 GitHub Desktop，请手动打开它，选中本仓库并点击 Push origin。'
        }
        Write-Host '上传完成后再去另一台电脑：有 GitHub Desktop 就 Pull origin 后双击 2-还原.bat；没有就下载仓库 ZIP，解压后双击 2-还原.bat。'
    } elseif ($Action -eq 'restore') {
        Write-Host '=== DSH 一键还原 ===' -ForegroundColor Cyan
        Write-Host ("仓库：{0}" -f $repo)
        $hasGitRepo = Test-Path -LiteralPath (Join-Path $repo '.git') -PathType Container
        if ($hasGitRepo) {
            Write-Host '请先在 GitHub Desktop 左侧选中本仓库，点击 Fetch origin / Pull origin 拉取最新快照。'
            if (Start-GitHubDesktop) {
                Write-Host '拉取完成（或已是最新）后，回到本窗口按回车继续。'
                [void](Read-Host '按回车继续')
            } else {
                Write-Host '未找到 GitHub Desktop，跳过拉取，直接使用当前文件夹里的快照。'
            }
        } else {
            Write-Host '检测到 ZIP 解压的离线快照（没有 .git 文件夹）。'
            Write-Host '不需要 GitHub Desktop，也不需要 Git；将直接使用当前文件夹里的快照还原。'
            Write-Host '注意：ZIP 是本次下载时的版本，之后另一台电脑更新了快照，需要重新下载 ZIP。'
        }
        Wait-DshClosed
        if (Invoke-RestoreWithFallback -RepoPath $repo) {
            Write-Host ''
            Write-Host '还原完成：插件会在还原后自动尝试安装（失败不阻断）；请重新登录/填写 API Key 等凭据，然后启动 DSH。' -ForegroundColor Green
        }
    } else {
        throw ("未知操作：{0}" -f $Action)
    }
} catch {
    Write-Host ''
    Write-Host ("操作失败：{0}" -f $_.Exception.Message) -ForegroundColor Red
    exit 1
}
