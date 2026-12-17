param([switch]$SmokeTest)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.IO.Compression.FileSystem
[System.Windows.Forms.Application]::EnableVisualStyles()

$script:scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$script:mainScript = Join-Path $script:scriptDir 'dsh-git-backup.ps1'
$script:sessionScript = Join-Path $script:scriptDir 'dsh-session-move.ps1'
$script:configPath = Join-Path $script:scriptDir 'dsh-backup.config.json'
$script:cfg = $null
$script:busy = $false
$script:actionButtons = @()
$script:txtLog = $null
$script:lblStatus = $null
$script:sessionListMode = ''
$script:sessionSourcePath = ''
$script:mainForm = $null
$script:progressBar = $null
$script:btnCancel = $null
$script:progressFile = ''
$script:cancelFile = ''
$script:progressActive = $false
$script:cancelRequested = $false
$script:sessionRows = @()
$script:sessionChecked = @{}
$script:sessionListSuspended = $false
$script:sessionVisibleCount = 0
$script:backupEntries = @()
$script:backupLoaded = $false
$script:backupsLoading = $false

if (Test-Path -LiteralPath $script:configPath) {
    try {
        $raw = Get-Content -Raw -Encoding UTF8 -LiteralPath $script:configPath
        if (-not [string]::IsNullOrWhiteSpace($raw)) { $script:cfg = $raw | ConvertFrom-Json }
    } catch { $script:cfg = $null }
}

function Get-CfgValue {
    param([string]$Name, $Default = $null)
    if ($null -ne $script:cfg) {
        $p = $script:cfg.PSObject.Properties[$Name]
        if ($null -ne $p -and $null -ne $p.Value -and [string]$p.Value -ne '') { return $p.Value }
    }
    return $Default
}

function Get-EffectiveDshHome {
    $v = [string](Get-CfgValue 'dshHome' '')
    if ([string]::IsNullOrWhiteSpace($v)) { $v = $env:DSH_HOME }
    if ([string]::IsNullOrWhiteSpace($v)) { $v = Join-Path $env:USERPROFILE '.dsh' }
    return $v
}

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

function Get-EffectiveExportDir {
    $dir = Join-Path $script:scriptDir 'exports'
    try {
        if (-not [System.IO.Directory]::Exists($dir)) { [void][System.IO.Directory]::CreateDirectory($dir) }
    } catch { }
    return $dir
}

function Get-FullSnapshotExportDir {
    return (Join-Path (Get-EffectiveExportDir) 'dsh-snapshot')
}

function Get-EffectiveRepo {
    $v = [string](Get-CfgValue 'repo' '')
    if (-not [string]::IsNullOrWhiteSpace($v)) { return $v }
    return $script:scriptDir
}

function Get-EffectiveBackupDir {
    $v = [string](Get-CfgValue 'backupDir' '')
    if (-not [string]::IsNullOrWhiteSpace($v)) { return $v }
    return (Join-Path $env:LOCALAPPDATA 'dsh-git-backup\backups')
}

function Get-EffectiveProfile {
    $v = [string](Get-CfgValue 'profile' '')
    if (-not [string]::IsNullOrWhiteSpace($v)) { return $v }
    if (-not [string]::IsNullOrWhiteSpace($env:DSH_PROFILE)) { return $env:DSH_PROFILE }
    return 'desktop'
}

function Test-DshRunningGui {
    try {
        $procs = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -like 'DeepSeek Harness*' -or $_.ProcessName -eq 'dsh' })
        return ($procs.Count -gt 0)
    } catch { return $false }
}

function Add-Log {
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return }
    if ($null -eq $script:txtLog) { return }
    $script:txtLog.AppendText($Text)
    $script:txtLog.SelectionStart = $script:txtLog.TextLength
    $script:txtLog.ScrollToCaret()
}

function Read-FileTextShared {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    try {
        $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::Default, $true)
            return $sr.ReadToEnd()
        } finally { $fs.Dispose() }
    } catch { return '' }
}

function Test-WritableDir {
    param([string]$Dir)
    try {
        if (-not [System.IO.Directory]::Exists($Dir)) { [void][System.IO.Directory]::CreateDirectory($Dir) }
        $probe = Join-Path $Dir ('probe-' + [guid]::NewGuid().ToString('N') + '.tmp')
        [System.IO.File]::WriteAllText($probe, 'ok')
        Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
        return $true
    } catch { return $false }
}

function Get-WritableRunDir {
    $candidates = @(
        (Join-Path $script:scriptDir '.dsh-tmp'),
        (Join-Path $env:LOCALAPPDATA 'dsh-git-backup\tmp'),
        (Join-Path ([System.IO.Path]::GetTempPath()) 'dsh-git-backup')
    )
    foreach ($d in $candidates) {
        if ([string]::IsNullOrWhiteSpace($d)) { continue }
        if (Test-WritableDir $d) { return $d }
    }
    throw '找不到可写的临时目录（已尝试工具目录 .dsh-tmp、LOCALAPPDATA、TEMP）。请检查文件夹权限或杀毒软件设置。'
}

function Remove-RunDirIfEmpty {
    param([string]$Dir)
    try {
        if ([System.IO.Directory]::Exists($Dir) -and @(Get-ChildItem -LiteralPath $Dir -Force -ErrorAction SilentlyContinue).Count -eq 0) {
            Remove-Item -LiteralPath $Dir -Force -ErrorAction SilentlyContinue
        }
    } catch { }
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

function Remove-PathLong {
    param([string]$Path)
    if ([string]::IsNullOrEmpty($Path)) { return }
    $longPath = Get-LongPath $Path
    if ([IO.File]::Exists($longPath)) { [IO.File]::Delete($longPath); return }
    if (-not [IO.Directory]::Exists($longPath)) { return }
    $rootFull = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    $stack = New-Object System.Collections.Stack
    $order = New-Object System.Collections.ArrayList
    $stack.Push($rootFull)
    while ($stack.Count -gt 0) {
        $d = [string]$stack.Pop()
        [void]$order.Add($d)
        $dirs = @()
        $files = @()
        try { $dirs = [IO.Directory]::GetDirectories((Get-LongPath $d)) } catch { }
        try { $files = [IO.Directory]::GetFiles((Get-LongPath $d)) } catch { }
        foreach ($lf in $files) {
            try { [IO.File]::Delete($lf) } catch { }
        }
        foreach ($sub in $dirs) {
            try {
                $attrs = [IO.File]::GetAttributes($sub)
                if (($attrs -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
            } catch { continue }
            $stack.Push((Get-NormalPath $sub))
        }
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

function Read-FileTextUtf8Shared {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    try {
        $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8, $true)
            return $sr.ReadToEnd()
        } finally { $fs.Dispose() }
    } catch { return '' }
}

function Read-ProgressUpdate {
    param([string]$Path)
    $text = Read-FileTextUtf8Shared $Path
    if ([string]::IsNullOrEmpty($text)) { return $null }
    $lines = $text -split "`r?`n"
    for ($i = $lines.Count - 1; $i -ge 0; $i--) {
        $ln = $lines[$i].Trim()
        if ($ln -eq '') { continue }
        $tab = $ln.IndexOf("`t")
        if ($tab -ge 0) {
            $pctText = $ln.Substring(0, $tab).Trim()
            $msgText = $ln.Substring($tab + 1).Trim()
        } else {
            $pctText = $ln.Trim()
            $msgText = ''
        }
        $pct = -1
        if ($pctText -match '^\d{1,3}(\.\d+)?$') { $pct = [int][double]$pctText }
        if ($pct -lt 0) { return $null }
        if ($pct -lt 0) { $pct = 0 }
        if ($pct -gt 100) { $pct = 100 }
        return [pscustomobject]@{ Percent = $pct; Message = $msgText }
    }
    return $null
}

function Set-ProgressRunning {
    if ($null -ne $script:progressBar) {
        try {
            $script:progressBar.Style = [System.Windows.Forms.ProgressBarStyle]::Marquee
            $script:progressBar.MarqueeAnimationSpeed = 40
            $script:progressBar.Value = 0
            $script:progressBar.Visible = $true
        } catch { }
    }
    if ($null -ne $script:btnCancel) {
        try { $script:btnCancel.Text = '取消'; $script:btnCancel.Enabled = $true } catch { }
    }
    if ($null -ne $script:lblStatus) { $script:lblStatus.Text = '正在处理，请稍候...' }
}

function Reset-ProgressUi {
    if ($null -ne $script:progressBar) {
        try {
            $script:progressBar.Style = [System.Windows.Forms.ProgressBarStyle]::Continuous
            $script:progressBar.Value = 0
            $script:progressBar.Visible = $false
        } catch { }
    }
    if ($null -ne $script:btnCancel) {
        try { $script:btnCancel.Text = '取消'; $script:btnCancel.Enabled = $false } catch { }
    }
}

function Update-ProgressUi {
    param($Update)
    if ($null -eq $Update) { return }
    try {
        if ($null -ne $script:progressBar) {
            if ($script:progressBar.Style -ne [System.Windows.Forms.ProgressBarStyle]::Continuous) {
                $script:progressBar.Style = [System.Windows.Forms.ProgressBarStyle]::Continuous
            }
            $script:progressBar.Value = [int]$Update.Percent
        }
        if ($null -ne $script:lblStatus -and -not $script:cancelRequested) {
            if (-not [string]::IsNullOrWhiteSpace([string]$Update.Message)) { $script:lblStatus.Text = [string]$Update.Message }
        }
    } catch { }
}

function Invoke-MainProcess {
    param([string[]]$Arguments, [string]$ScriptPath = '')
    $targetScript = if ($ScriptPath) { $ScriptPath } else { $script:mainScript }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
    $runDir = Get-WritableRunDir
    $base = Join-Path $runDir ('dsh-gui-' + $stamp + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
    $wrap = $base + '.ps1'
    $outFile = $base + '.out'
    $errFile = $base + '.err'
    $exitFile = $base + '.code'
    $progressFile = $base + '.progress'
    $cancelFile = $base + '.cancel'
    $parts = @()
    foreach ($a in $Arguments) {
        $s = [string]$a
        if ($s -match '^-[A-Za-z][A-Za-z0-9]*$') {
            $parts += $s
        } else {
            $parts += ("'" + $s.Replace("'", "''") + "'")
        }
    }
    $mainQuoted = $targetScript.Replace("'", "''")
    $exitQuoted = $exitFile.Replace("'", "''")
    $code = "`$ErrorActionPreference = 'Stop'`r`n" +
        "`$code = 0`r`n" +
        "try {`r`n" +
        "    `$global:LASTEXITCODE = 0`r`n" +
        "    & '" + $mainQuoted + "' " + ($parts -join ' ') + "`r`n" +
        "    if (`$null -ne `$global:LASTEXITCODE) { `$code = [int]`$global:LASTEXITCODE }`r`n" +
        "} catch {`r`n" +
        "    [Console]::Error.WriteLine(`$_.Exception.Message)`r`n" +
        "    `$code = 1`r`n" +
        "}`r`n" +
        "[System.IO.File]::WriteAllText('" + $exitQuoted + "', [string]`$code)`r`n" +
        "exit `$code"
    $oldProgressEnv = [Environment]::GetEnvironmentVariable('DSH_TOOL_PROGRESS_FILE', 'Process')
    $oldCancelEnv = [Environment]::GetEnvironmentVariable('DSH_TOOL_CANCEL_FILE', 'Process')
    $ps = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $ps)) { $ps = 'powershell.exe' }
    $outAll = ''
    $errAll = ''
    $codeValue = 1
    $fatal = $null
    $p = $null
    $lastProgressKey = ''
    $script:cancelRequested = $false
    $script:progressActive = $true
    $script:progressFile = $progressFile
    $script:cancelFile = $cancelFile
    try {
        [System.IO.File]::WriteAllText($wrap, $code, (New-Object System.Text.UTF8Encoding($true)))
        [System.IO.File]::WriteAllText($progressFile, '', (New-Object System.Text.UTF8Encoding($false)))
        Remove-Item -LiteralPath $cancelFile -Force -ErrorAction SilentlyContinue
        [Environment]::SetEnvironmentVariable('DSH_TOOL_PROGRESS_FILE', $progressFile, 'Process')
        [Environment]::SetEnvironmentVariable('DSH_TOOL_CANCEL_FILE', $cancelFile, 'Process')
        Set-ProgressRunning
        $argLine = '-NoProfile -ExecutionPolicy Bypass -File "' + $wrap + '"'
        $p = Start-Process -FilePath $ps -ArgumentList $argLine -PassThru -WindowStyle Hidden -RedirectStandardOutput $outFile -RedirectStandardError $errFile
        while (-not $p.HasExited) {
            [System.Windows.Forms.Application]::DoEvents()
            $curOut = Read-FileTextShared $outFile
            if ($curOut.Length -gt $outAll.Length) {
                Add-Log $curOut.Substring($outAll.Length)
                $outAll = $curOut
            }
            $curErr = Read-FileTextShared $errFile
            if ($curErr.Length -gt $errAll.Length) {
                Add-Log $curErr.Substring($errAll.Length)
                $errAll = $curErr
            }
            $prog = Read-ProgressUpdate $progressFile
            if ($null -ne $prog) {
                $key = [string]$prog.Percent + '|' + [string]$prog.Message
                if ($key -ne $lastProgressKey) {
                    $lastProgressKey = $key
                    Update-ProgressUi $prog
                }
            }
            Start-Sleep -Milliseconds 120
        }
        $p.WaitForExit()
        $curOut = Read-FileTextShared $outFile
        if ($curOut.Length -gt $outAll.Length) {
            Add-Log $curOut.Substring($outAll.Length)
            $outAll = $curOut
        }
        $curErr = Read-FileTextShared $errFile
        if ($curErr.Length -gt $errAll.Length) {
            Add-Log $curErr.Substring($errAll.Length)
            $errAll = $curErr
        }
        $prog = Read-ProgressUpdate $progressFile
        if ($null -ne $prog) { Update-ProgressUi $prog }
        if (Test-Path -LiteralPath $exitFile) {
            try {
                $codeText = [System.IO.File]::ReadAllText($exitFile).Trim()
                if ($codeText -match '^\d+$') { $codeValue = [int]$codeText }
            } catch { $codeValue = 1 }
        }
    } catch {
        $fatal = $_
    } finally {
        if ($null -ne $p) {
            try { if (-not $p.HasExited) { [void]$p.WaitForExit(3000) } } catch { }
        }
        try { [Environment]::SetEnvironmentVariable('DSH_TOOL_PROGRESS_FILE', $(if ([string]::IsNullOrEmpty($oldProgressEnv)) { $null } else { $oldProgressEnv }), 'Process') } catch { }
        try { [Environment]::SetEnvironmentVariable('DSH_TOOL_CANCEL_FILE', $(if ([string]::IsNullOrEmpty($oldCancelEnv)) { $null } else { $oldCancelEnv }), 'Process') } catch { }
        foreach ($f in @($wrap, $outFile, $errFile, $exitFile, $progressFile, $cancelFile)) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
        Remove-RunDirIfEmpty $runDir
        $script:progressActive = $false
        $script:progressFile = ''
        $script:cancelFile = ''
        Reset-ProgressUi
        [System.Windows.Forms.Application]::DoEvents()
    }
    if ($null -ne $fatal) { throw $fatal }
    return [pscustomobject]@{ ExitCode = $codeValue; Output = $outAll; Error = $errAll }
}

function Wait-DshClosedGui {
    if (-not (Test-DshRunningGui)) { return $true }
    [void][System.Windows.Forms.MessageBox]::Show(
        "检测到 DSH 正在运行。`n`n请先完全退出 DSH（包括托盘/后台进程），然后再重新执行本次操作。`n`n当前操作已取消。",
        'DSH 正在运行',
        [System.Windows.Forms.MessageBoxButtons]::OKCancel,
        [System.Windows.Forms.MessageBoxIcon]::Warning)
    Add-Log "检测到 DSH 正在运行，本次操作已取消。`r`n"
    return $false
}

function Set-Busy {
    param([bool]$Busy)
    $script:busy = $Busy
    foreach ($b in $script:actionButtons) {
        if ($null -ne $b) { $b.Enabled = -not $Busy }
    }
    if ($null -ne $script:btnSessionDelete) {
        $script:btnSessionDelete.Enabled = (-not $Busy) -and ($script:sessionListMode -eq 'local')
    }
    if ($Busy) {
        if ($null -ne $script:lblStatus) { $script:lblStatus.Text = '正在处理，请稍候...' }
        Set-ProgressRunning
    } else {
        if ($null -ne $script:lblStatus) { $script:lblStatus.Text = '就绪' }
        Reset-ProgressUi
    }
    [System.Windows.Forms.Application]::DoEvents()
}

function Invoke-MainWithUi {
    param([string[]]$Arguments, [switch]$NeedClosed, [switch]$VersionFallback, [string]$ScriptPath = '', [switch]$NoErrorDialog)
    if ($script:busy) { return $null }
    $targetScript = if ($ScriptPath) { $ScriptPath } else { $script:mainScript }
    if ($NeedClosed) {
        Set-Busy $true
        if (-not (Wait-DshClosedGui)) {
            Set-Busy $false
            Add-Log ("已取消。`r`n")
            return $null
        }
    }
    if (-not (Test-Path -LiteralPath $targetScript -PathType Leaf)) {
        Set-Busy $false
        [void][System.Windows.Forms.MessageBox]::Show(('找不到脚本：' + $targetScript + "`n请确保它和本程序在同一文件夹。"), 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
        return $null
    }
    Add-Log ("`r`n> " + ($Arguments -join ' ') + "`r`n")
    Set-Busy $true
    try {
        $res = Invoke-MainProcess -Arguments $Arguments -ScriptPath $targetScript
    } catch {
        Set-Busy $false
        Add-Log ("错误：" + $_.Exception.Message + "`r`n")
        if (-not $NoErrorDialog) {
            [void][System.Windows.Forms.MessageBox]::Show(("无法运行主脚本：" + $_.Exception.Message), 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
        }
        return $null
    }
    $wasCancelled = [bool]$script:cancelRequested
    Set-Busy $false
    $all = [string]$res.Output + "`n" + [string]$res.Error
    if ($VersionFallback -and $res.ExitCode -ne 0 -and (-not $wasCancelled) -and ($all -match 'DSH version mismatch')) {
        $r = [System.Windows.Forms.MessageBox]::Show(
            "快照和本机 DSH 版本不一致。`n`n直接继续可能不兼容（会话数据、插件配置等）。`n是否仍要使用 -Force 强制还原？",
            'DSH 版本不一致',
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Warning)
        if ($r -eq [System.Windows.Forms.DialogResult]::Yes) {
            $args2 = @($Arguments) + @('-Force')
            Add-Log ("`r`n> " + ($args2 -join ' ') + "`r`n")
            Set-Busy $true
            try {
                $res = Invoke-MainProcess -Arguments $args2 -ScriptPath $targetScript
            } catch {
                Set-Busy $false
                Add-Log ("错误：" + $_.Exception.Message + "`r`n")
                return $null
            }
            $wasCancelled = [bool]$script:cancelRequested
            Set-Busy $false
        } else {
            Add-Log ("已取消强制还原。`r`n")
            return $res
        }
    }
    if ($res.ExitCode -eq 0) {
        if ($null -ne $script:lblStatus) { $script:lblStatus.Text = '完成' }
    } elseif ($wasCancelled) {
        if ($null -ne $script:lblStatus) { $script:lblStatus.Text = '已取消' }
        Add-Log ("任务已按要求取消（退出码 {0}；详情见上方日志）。`r`n" -f $res.ExitCode)
    } else {
        if ($null -ne $script:lblStatus) { $script:lblStatus.Text = '失败（详情见日志）' }
        if (-not $NoErrorDialog) {
            [void][System.Windows.Forms.MessageBox]::Show(("操作失败，退出码 {0}。`n请查看下方日志。" -f $res.ExitCode), 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
        }
    }
    return $res
}

function Find-SnapshotRoot {
    param([string]$Path)
    if (Test-Path -LiteralPath (Join-Path $Path 'manifest.json')) { return $Path }
    try {
        $dirs = @(Get-ChildItem -LiteralPath $Path -Directory -ErrorAction SilentlyContinue)
        foreach ($d in $dirs) {
            if (Test-Path -LiteralPath (Join-Path $d.FullName 'manifest.json')) { return $d.FullName }
        }
    } catch { }
    return $null
}

function Select-FolderDialog {
    param([string]$Description, [string]$Initial)
    $d = New-Object System.Windows.Forms.FolderBrowserDialog
    $d.Description = $Description
    $d.ShowNewFolderButton = $true
    if (-not [string]::IsNullOrWhiteSpace($Initial) -and (Test-Path -LiteralPath $Initial)) { $d.SelectedPath = $Initial }
    if ($d.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { return $d.SelectedPath }
    return $null
}

function New-Label {
    param([string]$Text, [int]$X, [int]$Y, [int]$W, [int]$H = 22)
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $Text
    $l.Location = New-Object System.Drawing.Point -ArgumentList @($X, $Y)
    $l.Size = New-Object System.Drawing.Size -ArgumentList @($W, $H)
    $l.AutoSize = $true
    return $l
}

function New-WrapLabel {
    param([string]$Text, [int]$X, [int]$Y, [int]$W, [int]$MaxH = 0)
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $Text
    $l.Location = New-Object System.Drawing.Point -ArgumentList @($X, $Y)
    $l.AutoSize = $true
    $l.MaximumSize = New-Object System.Drawing.Size -ArgumentList @($W, $MaxH)
    return $l
}

function Open-ExportFolder {
    $dir = Get-EffectiveExportDir
    if (-not (Test-ExportDirWritable $dir)) {
        $msg = "无法写入导出文件夹：`n" + $dir + "`n`n请将工具放在可写文件夹中运行。"
        Add-Log $msg
        [void][System.Windows.Forms.MessageBox]::Show($msg, 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning)
        return
    }
    if (Open-FolderInExplorer -Path $dir) {
        Add-Log ("已打开导出文件夹: " + $dir + "`r`n")
    } else {
        Add-Log ("无法调用资源管理器，改为显示导出文件夹内容: " + $dir + "`r`n")
        Show-FolderContentsDialog -Path $dir -Reason $script:folderOpenError
    }
}

function Open-FolderInExplorer {
    param([string]$Path)
    $script:folderOpenError = ''
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        $script:folderOpenError = "文件夹不存在: $Path"
        return $false
    }
    # Call the precompiled launcher with /open. The actual ShellExecuteEx call
    # lives in the compiled exe, because Add-Type needs %TEMP% and restricted
    # environments can deny temp access. The launcher uses SEE_MASK_FLAG_NO_UI
    # and suppressed error mode, so failure is silent and falls back in-app.
    $launcher = Join-Path $PSScriptRoot 'DSH搬家工具.exe'
    if (-not (Test-Path -LiteralPath $launcher -PathType Leaf)) {
        $script:folderOpenError = '找不到 DSH搬家工具.exe，无法调用系统资源管理器。'
        return $false
    }
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $launcher
        $psi.Arguments = '/open "' + $Path + '"'
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $proc = [System.Diagnostics.Process]::Start($psi)
        if ($null -eq $proc) {
            $script:folderOpenError = '系统未能启动文件夹打开组件。'
            return $false
        }
        if (-not $proc.WaitForExit(5000)) {
            try { $proc.Kill() } catch { }
            $script:folderOpenError = '调用系统资源管理器超时。'
            return $false
        }
        $code = $proc.ExitCode
        if ($code -eq 0) { return $true }
        $resultFile = Join-Path $PSScriptRoot 'open-folder-result.txt'
        $detail = ''
        try {
            if (Test-Path -LiteralPath $resultFile) {
                $detail = ([System.IO.File]::ReadAllText($resultFile, [System.Text.Encoding]::UTF8)).Trim()
                $detail = ($detail -replace "`r`n", ' | ' -replace "`n", ' | ')
                if ($detail.Length -gt 360) { $detail = $detail.Substring(0, 360) + '...' }
            }
        } catch { }
        if ($detail) {
            $script:folderOpenError = "无法调用系统资源管理器（错误码 $code）。$detail"
        } else {
            $script:folderOpenError = "系统拒绝调用资源管理器（错误码 $code）。"
        }
    } catch {
        $script:folderOpenError = ('打开资源管理器失败: ' + $_.Exception.Message)
    }
    return $false
}
function Copy-FolderPathToClipboard {
    param([string]$Path)
    try {
        [System.Windows.Forms.Clipboard]::SetText($Path)
        return $true
    } catch {
        return $false
    }
}

function Show-FolderContentsDialog {
    param([string]$Path, [string]$Reason = '')
    $script:fallbackFolderPath = $Path
    $copied = Copy-FolderPathToClipboard -Path $Path
    $dlg = New-Object System.Windows.Forms.Form
    $script:folderDialog = $dlg
    $dlg.Text = '文件夹内容 - DSH 搬家工具'
    $dlg.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterParent
    $dlg.ClientSize = New-Object System.Drawing.Size(820, 480)
    $dlg.MinimizeBox = $false
    $dlg.MaximizeBox = $false
    $dlg.ShowInTaskbar = $false
    $dlg.Tag = $Path

    $note = ''
    if ($Reason) { $note += "系统资源管理器调用失败：" + $Reason + "`r`n" }
    $note += "文件夹：" + $Path
    if ($copied) { $note += "`r`n路径已复制到剪贴板，可直接粘贴到资源管理器地址栏。" }
    $lbl = New-WrapLabel $note 16 12 788
    $dlg.Controls.Add($lbl)
    $listTop = 12 + $lbl.PreferredHeight + 10
    if ($listTop -lt 58) { $listTop = 58 }
    $listH = 480 - $listTop - 62
    if ($listH -lt 160) { $listH = 160 }

    $lv = New-Object System.Windows.Forms.ListView
    $lv.Location = New-Object System.Drawing.Point -ArgumentList @(16, $listTop)
    $lv.Size = New-Object System.Drawing.Size -ArgumentList @(788, $listH)
    $lv.View = [System.Windows.Forms.View]::Details
    $lv.FullRowSelect = $true
    $lv.GridLines = $true
    $lv.HideSelection = $false
    [void]$lv.Columns.Add('名称', 460)
    [void]$lv.Columns.Add('修改时间', 150)
    [void]$lv.Columns.Add('大小', 90)
    [void]$lv.Columns.Add('类型', 70)
    $children = @(Get-ChildItem -LiteralPath $Path -Force -ErrorAction SilentlyContinue | Sort-Object @{ Expression = { $_.PSIsContainer }; Descending = $true }, Name)
    foreach ($f in $children) {
        $it = New-Object System.Windows.Forms.ListViewItem($f.Name)
        [void]$it.SubItems.Add($f.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss'))
        if ($f.PSIsContainer) {
            [void]$it.SubItems.Add('')
            [void]$it.SubItems.Add('文件夹')
        } else {
            [void]$it.SubItems.Add((Format-UiSize $f.Length))
            [void]$it.SubItems.Add('文件')
        }
        [void]$lv.Items.Add($it)
    }
    $dlg.Controls.Add($lv)

    $btnCopy = New-Object System.Windows.Forms.Button
    $btnCopy.Text = '复制路径'
    $btnCopy.Location = New-Object System.Drawing.Point -ArgumentList @(586, 438)
    $btnCopy.Size = New-Object System.Drawing.Size -ArgumentList @(96, 32)
    $btnCopy.Add_Click({
        $pathToCopy = [string]$script:fallbackFolderPath
        if (Copy-FolderPathToClipboard -Path $pathToCopy) {
            [void][System.Windows.Forms.MessageBox]::Show('路径已复制到剪贴板。', 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
        }
    })
    $dlg.Controls.Add($btnCopy)
    $btnClose = New-Object System.Windows.Forms.Button
    $btnClose.Text = '关闭'
    $btnClose.Location = New-Object System.Drawing.Point -ArgumentList @(692, 438)
    $btnClose.Size = New-Object System.Drawing.Size -ArgumentList @(96, 32)
    $btnClose.Add_Click({ $script:folderDialog.Close() })
    $dlg.Controls.Add($btnClose)
    [void]$dlg.ShowDialog()
    $dlg.Dispose()
}

function New-Button {
    param([string]$Text, [int]$X, [int]$Y, [int]$W = 280, [int]$H = 40)
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $Text
    $b.Location = New-Object System.Drawing.Point -ArgumentList @($X, $Y)
    $b.Size = New-Object System.Drawing.Size -ArgumentList @($W, $H)
    $b.UseVisualStyleBackColor = $true
    return $b
}

function New-GroupBox {
    param([string]$Text, [int]$X, [int]$Y, [int]$W, [int]$H)
    $g = New-Object System.Windows.Forms.GroupBox
    $g.Text = $Text
    $g.Location = New-Object System.Drawing.Point -ArgumentList @($X, $Y)
    $g.Size = New-Object System.Drawing.Size -ArgumentList @($W, $H)
    return $g
}

function Format-UiSessionTime {
    param($Value)
    try {
        $ms = [double]$Value
        if ($ms -le 0) { return '' }
        return [DateTimeOffset]::FromUnixTimeMilliseconds([long]$ms).LocalDateTime.ToString('yyyy-MM-dd HH:mm')
    } catch { return '' }
}

function Format-UiSize {
    param($Value)
    try {
        $b = [double]$Value
        if ($b -ge 1048576) { return ('{0:N1} MB' -f ($b / 1048576)) }
        if ($b -ge 1024) { return ('{0:N1} KB' -f ($b / 1024)) }
        return ("$([int]$b) B")
    } catch { return '' }
}

function Read-UiJsonFile {
    param([string]$Path)
    $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    return ($raw | ConvertFrom-Json)
}

function Get-UiJsonValue {
    param($Object, [string[]]$Names)
    if ($null -eq $Object) { return $null }
    foreach ($n in $Names) {
        $p = $Object.PSObject.Properties[$n]
        if ($null -ne $p -and $null -ne $p.Value) { return $p.Value }
    }
    return $null
}

function Normalize-UiPath {
    param([string]$Path)
    $p = ([string]$Path).Trim()
    if ($p.Length -ge 2 -and $p.StartsWith('"') -and $p.EndsWith('"')) { $p = $p.Substring(1, $p.Length - 2).Trim() }
    if ([string]::IsNullOrWhiteSpace($p)) { return '' }
    try {
        $full = [System.IO.Path]::GetFullPath($p)
        if ($full.Length -gt 3) { $full = $full.TrimEnd([char[]]@('\', '/')) }
        return $full
    } catch {
        return $p.TrimEnd([char[]]@('\', '/'))
    }
}

function Get-ConfiguredPathMapTarget {
    param([string]$SourcePath)
    $srcNorm = Normalize-UiPath $SourcePath
    if ($null -eq $script:cfg) { return $srcNorm }
    $mp = $script:cfg.PSObject.Properties['workspacePathMap']
    if ($null -eq $mp -or $null -eq $mp.Value) { return $srcNorm }
    foreach ($prop in $mp.Value.PSObject.Properties) {
        $kNorm = Normalize-UiPath ([string]$prop.Name)
        if ($kNorm -ieq $srcNorm) {
            $v = [string]$prop.Value
            if (-not [string]::IsNullOrWhiteSpace($v)) { return (Normalize-UiPath $v) }
        }
    }
    return $srcNorm
}

function Show-PathMapDialog {
    param([string]$Title = '工作区路径映射', [string]$DshHome = '', [object[]]$Sources = @())
    $rows = New-Object System.Collections.ArrayList
    $seen = @{}
    foreach ($s in @($Sources)) {
        if ($null -eq $s) { continue }
        $src = ''
        $titleText = ''
        if ($s -is [string]) {
            $src = [string]$s
        } else {
            $src = [string](Get-UiJsonValue $s @('path', 'sourcePath', 'source'))
            $titleText = [string](Get-UiJsonValue $s @('title', 'name'))
        }
        if ([string]::IsNullOrWhiteSpace($src)) { continue }
        $key = (Normalize-UiPath $src).ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        [void]$rows.Add([pscustomobject]@{ Source = $src; TitleText = $titleText })
    }
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = $Title
    $dlg.ClientSize = New-Object System.Drawing.Size -ArgumentList @(860, 560)
    $dlg.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterParent
    $dlg.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.ShowInTaskbar = $false
    $dlg.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $dlg.Controls.Add((New-Label ('当前 DSH_HOME（还原目标数据目录）: ' + $DshHome) 16 12 828 22))
    $dlg.Controls.Add((New-Label '请为每个源工作区填写目标绝对路径（可点「浏览...」选择文件夹）。默认已填入配置的工作区映射，否则与源路径相同；目标目录不存在时会自动创建。多个源工作区不能使用同一个目标路径。' 16 38 828 38))
    $panel = New-Object System.Windows.Forms.Panel
    $panel.Location = New-Object System.Drawing.Point -ArgumentList @(16, 82)
    $panel.Size = New-Object System.Drawing.Size -ArgumentList @(828, 408)
    $panel.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Bottom -bor [System.Windows.Forms.AnchorStyles]::Left -bor [System.Windows.Forms.AnchorStyles]::Right
    $panel.AutoScroll = $true
    $panel.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $dlg.Controls.Add($panel)
    $textBoxes = New-Object System.Collections.ArrayList
    $y = 6
    $idx = 0
    foreach ($row in $rows) {
        $idx++
        $labelText = ('{0}. 源工作区: {1}' -f $idx, $row.Source)
        if (-not [string]::IsNullOrWhiteSpace($row.TitleText)) { $labelText += ('    [{0}]' -f $row.TitleText) }
        $lbl = New-Label $labelText 8 $y 800 20
        $panel.Controls.Add($lbl)
        $tb = New-Object System.Windows.Forms.TextBox
        $tb.Location = New-Object System.Drawing.Point -ArgumentList @(8, ($y + 22))
        $tb.Size = New-Object System.Drawing.Size -ArgumentList @(708, 24)
        $tb.Text = [string](Get-ConfiguredPathMapTarget $row.Source)
        $tb.Tag = $row.Source
        $panel.Controls.Add($tb)
        $browse = New-Button '浏览...' 722 ($y + 20) 88 28
        $browse.Tag = $tb
        $browse.Add_Click({
            $box = $this.Tag
            if ($null -eq $box) { return }
            $cur = ([string]$box.Text).Trim()
            $start = if ($cur -and (Test-Path -LiteralPath $cur)) { $cur } else { $null }
            $picked = Select-FolderDialog '选择目标工作区目录' $start
            if ($picked) { $box.Text = $picked }
        })
        $panel.Controls.Add($browse)
        [void]$textBoxes.Add($tb)
        $y += 64
    }
    if ($rows.Count -eq 0) {
        $panel.Controls.Add((New-Label '此列表没有需要映射的工作区。点击「确定」继续。' 8 10 780 24))
    }
    $lblFoot = New-Label '提示：源路径来自快照/备份中记录的工作区路径；目标路径是还原后数据所在的位置。' 16 502 828 20
    $dlg.Controls.Add($lblFoot)
    $btnOk = New-Button '确定' 644 522 90 28
    $btnCancel = New-Button '取消' 742 522 90 28
    $dlg.Controls.Add($btnOk)
    $dlg.Controls.Add($btnCancel)
    $dlg.AcceptButton = $btnOk
    $dlg.CancelButton = $btnCancel
    $script:pathMapDialogBoxes = $textBoxes
    $script:pathMapDialogResult = $null
    $btnCancel.Add_Click({ $this.FindForm().Close() })
    $btnOk.Add_Click({
        $dlgLocal = $this.FindForm()
        $map = [ordered]@{}
        $seenTargets = @{}
        $dupTargets = New-Object System.Collections.ArrayList
        foreach ($tb in $script:pathMapDialogBoxes) {
            $src = [string]$tb.Tag
            $raw = ([string]$tb.Text).Trim()
            if ($raw.Length -ge 2 -and $raw.StartsWith('"') -and $raw.EndsWith('"')) { $raw = $raw.Substring(1, $raw.Length - 2).Trim() }
            if ([string]::IsNullOrWhiteSpace($raw)) {
                [void][System.Windows.Forms.MessageBox]::Show(("请填写源工作区的目标路径：`n" + $src), '工作区路径映射', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning)
                [void]$tb.Focus()
                return
            }
            $rooted = $false
            try { $rooted = [System.IO.Path]::IsPathRooted($raw) } catch { $rooted = $false }
            if (-not $rooted) {
                [void][System.Windows.Forms.MessageBox]::Show(("目标路径必须是绝对路径（例如 D:\我的工作区）：`n" + $raw), '工作区路径映射', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning)
                [void]$tb.Focus()
                return
            }
            $full = ''
            try { $full = Normalize-UiPath $raw } catch { $full = '' }
            if ([string]::IsNullOrWhiteSpace($full) -or ($full -match '[<>"|?*]')) {
                [void][System.Windows.Forms.MessageBox]::Show(("目标路径包含无效字符或无法识别：`n" + $raw), '工作区路径映射', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning)
                [void]$tb.Focus()
                return
            }
            $rootOf = ''
            try { $rootOf = [System.IO.Path]::GetPathRoot($full) } catch { $rootOf = '' }
            if ($rootOf -and ($full.TrimEnd([char[]]@('\', '/')) -ieq $rootOf.TrimEnd([char[]]@('\', '/')))) {
                [void][System.Windows.Forms.MessageBox]::Show(('目标路径不能是磁盘根目录，请填写具体的工作区文件夹：' + "`n" + $full), '工作区路径映射', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning)
                [void]$tb.Focus()
                return
            }
            $map[$src] = $full
            $k = $full.ToLowerInvariant()
            if ($seenTargets.ContainsKey($k)) {
                if (-not $dupTargets.Contains($k)) { [void]$dupTargets.Add($k) }
            } else {
                $seenTargets[$k] = $src
            }
        }
        if ($dupTargets.Count -gt 0) {
            $dupText = ''
            foreach ($d in $dupTargets) { $dupText += ('  ' + [string]$d + "`n") }
            [void][System.Windows.Forms.MessageBox]::Show(("以下目标路径被多个源工作区使用：`n`n" + $dupText + "`n已取消：每个源工作区必须填写不同的目标路径。`n如需把多个工作区的对话合并到一个工作区，请分别还原到独立目录，再用「对话导入」页导入需要的对话。"), '工作区路径映射 - 目标重复', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
            return
        }
        $script:pathMapDialogResult = $map
        if ($null -ne $dlgLocal) { $dlgLocal.DialogResult = [System.Windows.Forms.DialogResult]::OK }
    })
    $dr = [System.Windows.Forms.DialogResult]::Cancel
    try {
        if ($null -ne $script:mainForm) { $dr = $dlg.ShowDialog($script:mainForm) } else { $dr = $dlg.ShowDialog() }
    } finally {
        $script:pathMapDialogBoxes = $null
        try { $dlg.Dispose() } catch { }
    }
    if ($dr -eq [System.Windows.Forms.DialogResult]::OK -and $null -ne $script:pathMapDialogResult) {
        return [pscustomobject]@{ Map = $script:pathMapDialogResult }
    }
    return $null
}

function Write-UiPathMapFile {
    param($Map, [string]$Path)
    $pairs = [ordered]@{}
    if ($null -ne $Map) {
        if ($Map -is [System.Collections.IDictionary]) {
            foreach ($k in @($Map.Keys)) { $pairs[[string]$k] = [string]$Map[$k] }
        } else {
            foreach ($p in $Map.PSObject.Properties) { $pairs[[string]$p.Name] = [string]$p.Value }
        }
    }
    $json = if ($pairs.Count -eq 0) { '{}' } else { ($pairs | ConvertTo-Json -Depth 5) }
    [System.IO.File]::WriteAllText($Path, $json, (New-Object System.Text.UTF8Encoding($false)))
    return $Path
}

function Get-SnapshotWorkspaceSources {
    param([string]$Root)
    $list = New-Object System.Collections.ArrayList
    $seen = @{}
    $mf = Join-Path $Root 'manifest.json'
    if (-not (Test-Path -LiteralPath $mf -PathType Leaf)) { return @() }
    try { $manifest = Read-UiJsonFile $mf } catch { throw ('无法读取快照 manifest.json：' + $_.Exception.Message) }
    $wsVal = Get-UiJsonValue $manifest @('workspaces')
    foreach ($w in @($wsVal)) {
        if ($null -eq $w) { continue }
        $src = ''
        $title = ''
        if ($w -is [string]) {
            $src = [string]$w
        } else {
            $src = [string](Get-UiJsonValue $w @('path', 'sourcePath', 'source'))
            $title = [string](Get-UiJsonValue $w @('title', 'name'))
        }
        if ([string]::IsNullOrWhiteSpace($src)) { continue }
        $norm = Normalize-UiPath $src
        if (-not $norm) { continue }
        $key = $norm.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        [void]$list.Add([pscustomobject]@{ path = $norm; title = $title })
    }
    return @($list)
}

function Format-RestorePreviewText {
    param($Preview, $Map, [string]$Repo, [string]$DshHome)
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('请确认以下还原预览：')
    [void]$sb.AppendLine('')
    $repoText = [string](Get-UiJsonValue $Preview @('repo'))
    if ([string]::IsNullOrWhiteSpace($repoText)) { $repoText = $Repo }
    $homeText = [string](Get-UiJsonValue $Preview @('dshHome'))
    if ([string]::IsNullOrWhiteSpace($homeText)) { $homeText = $DshHome }
    [void]$sb.AppendLine('快照: ' + $repoText)
    [void]$sb.AppendLine('目标 DSH_HOME: ' + $homeText)
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('工作区映射:')
    $wsCount = 0
    foreach ($w in @((Get-UiJsonValue $Preview @('workspaces')))) {
        if ($null -eq $w) { continue }
        if ($w -is [string]) { continue }
        $src = [string](Get-UiJsonValue $w @('source', 'from', 'sourcePath'))
        $dst = [string](Get-UiJsonValue $w @('target', 'to', 'targetPath'))
        if ($src -or $dst) {
            [void]$sb.AppendLine('  ' + $src + '  →  ' + $dst)
            $wsCount++
        }
    }
    if ($wsCount -eq 0 -and $null -ne $Map) {
        foreach ($k in @($Map.Keys)) {
            [void]$sb.AppendLine('  ' + [string]$k + '  →  ' + [string]$Map[$k])
            $wsCount++
        }
    }
    if ($wsCount -eq 0) { [void]$sb.AppendLine('  (无工作区映射)') }
    [void]$sb.AppendLine('')
    $counts = Get-UiJsonValue $Preview @('counts')
    $cCreate = 0; $cOverwrite = 0; $cDelete = 0
    if ($null -ne $counts) {
        $v = Get-UiJsonValue $counts @('create'); if ($null -ne $v) { try { $cCreate = [int]$v } catch { $cCreate = 0 } }
        $v = Get-UiJsonValue $counts @('overwrite'); if ($null -ne $v) { try { $cOverwrite = [int]$v } catch { $cOverwrite = 0 } }
        $v = Get-UiJsonValue $counts @('delete'); if ($null -ne $v) { try { $cDelete = [int]$v } catch { $cDelete = 0 } }
    }
    [void]$sb.AppendLine(('将新增文件: {0} 个' -f $cCreate))
    [void]$sb.AppendLine(('将覆盖文件: {0} 个' -f $cOverwrite))
    [void]$sb.AppendLine(('将删除文件: {0} 个' -f $cDelete))
    $bytesVal = 0
    $bv = Get-UiJsonValue $Preview @('bytesToWrite')
    if ($null -ne $bv) { try { $bytesVal = [long]$bv } catch { $bytesVal = 0 } }
    [void]$sb.AppendLine(('将写入: {0} 字节（{1}）' -f $bytesVal, (Format-UiSize $bytesVal)))
    $po = Get-UiJsonValue $Preview @('pluginsOnly')
    if ($null -ne $po -and [bool]$po) { [void]$sb.AppendLine('模式: 仅插件（不含会话/工作区等数据）') }
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('示例（每类最多显示 5 条）:')
    $samples = Get-UiJsonValue $Preview @('samples')
    $sampleDefs = @(
        @{ Key = 'create'; Title = '新增示例' },
        @{ Key = 'overwrite'; Title = '覆盖示例' },
        @{ Key = 'delete'; Title = '删除示例' }
    )
    foreach ($sd in $sampleDefs) {
        $arr = @()
        if ($null -ne $samples) {
            $rawArr = Get-UiJsonValue $samples @($sd.Key)
            if ($null -ne $rawArr) { $arr = @($rawArr) }
        }
        $shown = 0
        foreach ($it in $arr) {
            if ($null -eq $it -or $shown -ge 5) { continue }
            $line = ''
            if ($it -is [string]) {
                $line = [string]$it
            } else {
                $p = Get-UiJsonValue $it @('path', 'relativePath', 'target', 'file', 'name')
                if ($null -ne $p) { $line = [string]$p } else { $line = ($it | ConvertTo-Json -Compress -Depth 3) }
            }
            if ($line.Length -gt 110) { $line = $line.Substring(0, 107) + '...' }
            [void]$sb.AppendLine(('  [{0}] {1}' -f $sd.Title, $line))
            $shown++
        }
        if ($shown -eq 0) { [void]$sb.AppendLine(('  [{0}] (无)' -f $sd.Title)) }
    }
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('是否继续还原？')
    [void]$sb.AppendLine('还原前会自动备份本机数据；还原需要完全退出 DSH。')
    return $sb.ToString()
}

function Invoke-SnapshotRestoreUi {
    param([string]$Root, [bool]$PluginsOnly = $false)
    if ($script:busy) { return $false }
    $repo = [string]$Root
    $dshHome = Get-EffectiveDshHome
    $runDir = Get-WritableRunDir
    $mapFile = ''
    $previewFile = ''
    try {
        if (-not (Test-Path -LiteralPath $repo -PathType Container)) {
            [void][System.Windows.Forms.MessageBox]::Show(('快照目录不存在：' + $repo), 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning)
            return $false
        }
        if (Test-DshRunningGui) {
            [void](Wait-DshClosedGui)
            return $false
        }
        $sources = @(Get-SnapshotWorkspaceSources -Root $repo)
        $map = [ordered]@{}
        if ($sources.Count -gt 0) {
            $pickedMap = Show-PathMapDialog -Title '还原工作区路径映射' -DshHome $dshHome -Sources $sources
            if ($null -eq $pickedMap) {
                Add-Log "已取消路径映射，未执行还原。`r`n"
                return $false
            }
            $map = $pickedMap.Map
        } else {
            Add-Log "快照中没有记录工作区，跳过路径映射。`r`n"
        }
        $stamp = [guid]::NewGuid().ToString('N')
        $mapFile = Join-Path $runDir ('dsh-gui-pathmap-' + $stamp + '.json')
        $previewFile = Join-Path $runDir ('dsh-gui-preview-' + $stamp + '.json')
        [void](Write-UiPathMapFile -Map $map -Path $mapFile)
        $previewArgs = @('preview-restore', '-Repo', $repo, '-DshHome', $dshHome, '-PathMapFile', $mapFile, '-PreviewFile', $previewFile)
        if ($PluginsOnly) { $previewArgs += '-PluginsOnly' }
        Add-Log ("`r`n> " + ($previewArgs -join ' ') + "`r`n")
        Set-Busy $true
        $pres = $null
        $previewException = ''
        try {
            $pres = Invoke-MainProcess -Arguments $previewArgs -ScriptPath $script:mainScript
        } catch {
            $previewException = $_.Exception.Message
            Add-Log ('还原预览失败：' + $previewException + "`r`n")
        }
        $previewCancelled = [bool]$script:cancelRequested
        Set-Busy $false
        if ($previewCancelled) {
            Add-Log "已取消还原（预览阶段）。`r`n"
            if ($null -ne $script:lblStatus) { $script:lblStatus.Text = '已取消' }
            return $false
        }
        $previewData = $null
        $previewErr = ''
        if ($previewException) {
            $previewErr = $previewException
        } elseif ($null -eq $pres -or $pres.ExitCode -ne 0) {
            if ($null -ne $pres) {
                $allText = ([string]$pres.Output + "`n" + [string]$pres.Error).Trim()
                $tail = if ($allText.Length -gt 240) { $allText.Substring($allText.Length - 240) } else { $allText }
                $tail = ($tail -replace "`r?`n", ' ')
                $previewErr = ('预览命令退出码 ' + $pres.ExitCode + $(if ($tail) { '：' + $tail } else { '' }))
            } else {
                $previewErr = '预览命令未返回结果。'
            }
        }
        if (-not $previewErr) {
            if (-not (Test-Path -LiteralPath $previewFile -PathType Leaf)) {
                $previewErr = '预览结果文件不存在（当前主脚本可能尚不支持 preview-restore）。'
            } else {
                try {
                    $previewData = Read-UiJsonFile $previewFile
                    $okVal = Get-UiJsonValue $previewData @('ok')
                    if ($null -ne $okVal -and -not [bool]$okVal) {
                        $em = Get-UiJsonValue $previewData @('error', 'message')
                        if ($null -eq $em -or [string]::IsNullOrWhiteSpace([string]$em)) { $em = '预览返回 ok=false。' }
                        $previewErr = [string]$em
                        $previewData = $null
                    }
                } catch {
                    $previewErr = '无法解析预览结果：' + $_.Exception.Message
                    $previewData = $null
                }
            }
        }
        if ($null -eq $previewData) {
            Add-Log ('无法获取还原预览：' + $previewErr + "`r`n")
            $msg = "无法获取还原预览：`n" + $previewErr + "`n`n是否跳过预览，按原有确认流程直接还原？`n（注意：工作区路径映射可能不会生效；仍需按原流程确认并退出 DSH。）"
            $r = [System.Windows.Forms.MessageBox]::Show($msg, '还原预览不可用', [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Warning)
            if ($r -ne [System.Windows.Forms.DialogResult]::Yes) {
                Add-Log "已取消还原（预览不可用）。`r`n"
                if ($null -ne $script:lblStatus) { $script:lblStatus.Text = '已取消' }
                return $false
            }
            $baseArgs = @('restore', '-Repo', $repo)
            if ($PluginsOnly) { $baseArgs += '-PluginsOnly' }
            Add-Log "预览不可用，回退到原有直接还原流程。`r`n"
            $res = Invoke-MainWithUi -Arguments $baseArgs -NeedClosed -VersionFallback
            $ok = ($null -ne $res -and $res.ExitCode -eq 0)
            if ($ok) { Update-UiAfterRestore -RefreshSessions ($script:sessionListMode -eq 'local') }
            return $ok
        }
        $text = Format-RestorePreviewText -Preview $previewData -Map $map -Repo $repo -DshHome $dshHome
        $r = [System.Windows.Forms.MessageBox]::Show($text, '确认还原（还原预览）', [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Warning)
        if ($r -ne [System.Windows.Forms.DialogResult]::Yes) {
            Add-Log "已取消还原（预览未确认）。`r`n"
            if ($null -ne $script:lblStatus) { $script:lblStatus.Text = '已取消' }
            return $false
        }
        $restoreArgs = @('restore', '-Repo', $repo, '-PathMapFile', $mapFile)
        if ($PluginsOnly) { $restoreArgs += '-PluginsOnly' }
        $res = Invoke-MainWithUi -Arguments $restoreArgs -NeedClosed -VersionFallback
        $ok = ($null -ne $res -and $res.ExitCode -eq 0)
        if ($ok) { Update-UiAfterRestore -RefreshSessions ($script:sessionListMode -eq 'local') }
        return $ok
    } catch {
        Add-Log ('还原失败：' + $_.Exception.Message + "`r`n")
        [void][System.Windows.Forms.MessageBox]::Show(('还原失败：' + $_.Exception.Message), 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
        return $false
    } finally {
        if ($mapFile) { Remove-Item -LiteralPath $mapFile -Force -ErrorAction SilentlyContinue }
        if ($previewFile) { Remove-Item -LiteralPath $previewFile -Force -ErrorAction SilentlyContinue }
        Remove-RunDirIfEmpty $runDir
    }
}

function Get-FullBackupWorkspaceSources {
    param([string]$BackupPath)
    $candidates = New-Object System.Collections.ArrayList
    $infoPath = Join-Path $BackupPath 'backup-info.json'
    if (Test-Path -LiteralPath $infoPath -PathType Leaf) {
        try {
            $info = Read-UiJsonFile $infoPath
            foreach ($name in @('workspaces', 'workspacePaths', 'sourceWorkspaces')) {
                $val = Get-UiJsonValue $info @($name)
                if ($null -eq $val) { continue }
                foreach ($w in @($val)) {
                    if ($null -eq $w) { continue }
                    if ($w -is [string]) {
                        [void]$candidates.Add([pscustomobject]@{ path = [string]$w; title = '' })
                    } else {
                        $pp = [string](Get-UiJsonValue $w @('path', 'sourcePath', 'source', 'workspacePath', 'workspace'))
                        $tt = [string](Get-UiJsonValue $w @('title', 'name', 'workspaceTitle'))
                        if ($pp) { [void]$candidates.Add([pscustomobject]@{ path = $pp; title = $tt }) }
                    }
                }
            }
        } catch {
            Add-Log ('读取 backup-info.json 失败（忽略）：' + $_.Exception.Message + "`r`n")
        }
    }
    foreach ($wp in @((Join-Path $BackupPath 'dsh-home\storages\workspace.json'), (Join-Path $BackupPath 'workspace.json'))) {
        if (-not (Test-Path -LiteralPath $wp -PathType Leaf)) { continue }
        try {
            $wj = Read-UiJsonFile $wp
            $tables = Get-UiJsonValue $wj @('tables')
            $wss = $null
            if ($null -ne $tables) { $wss = Get-UiJsonValue $tables @('workspaces') }
            if ($null -ne $wss) {
                foreach ($prop in $wss.PSObject.Properties) {
                    $rec = $prop.Value
                    $pp = [string](Get-UiJsonValue $rec @('path'))
                    $tt = [string](Get-UiJsonValue $rec @('title'))
                    if ($pp) { [void]$candidates.Add([pscustomobject]@{ path = $pp; title = $tt }) }
                }
            }
        } catch {
            Add-Log ('读取备份 workspace.json 失败（忽略）：' + $_.Exception.Message + "`r`n")
        }
    }
    $result = New-Object System.Collections.ArrayList
    $seen = @{}
    foreach ($c in $candidates) {
        $src = [string]$c.path
        if ([string]::IsNullOrWhiteSpace($src)) { continue }
        $norm = Normalize-UiPath $src
        if (-not $norm) { continue }
        $key = $norm.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        [void]$result.Add([pscustomobject]@{ path = $norm; title = [string]$c.title })
    }
    return @($result)
}

function Get-CheckedSessionIds {
    Sync-SessionCheckedFromVisible
    $ids = New-Object System.Collections.ArrayList
    foreach ($r in @($script:sessionRows)) {
        if ($null -eq $r) { continue }
        $id = [string]$r.Id
        if ($id -and $script:sessionChecked.ContainsKey($id)) { [void]$ids.Add($id) }
    }
    return @($ids)
}

function Sync-SessionCheckedFromVisible {
    if ($null -eq $script:lvSessions) { return }
    if ($null -eq $script:sessionChecked) { $script:sessionChecked = @{} }
    foreach ($it in $script:lvSessions.Items) {
        $row = $it.Tag
        if ($null -eq $row) { continue }
        $id = [string]$row.Id
        if (-not $id) { continue }
        if ($it.Checked) { $script:sessionChecked[$id] = $true }
        else { [void]$script:sessionChecked.Remove($id) }
    }
}

function Get-SessionStatusText {
    param($Session)
    $flags = New-Object System.Collections.ArrayList
    $archived = $false
    $pinned = $false
    if ($null -ne $Session -and $null -ne $Session.PSObject.Properties['archived']) { $archived = [bool]$Session.archived }
    if ($null -ne $Session -and $null -ne $Session.PSObject.Properties['pinned']) { $pinned = [bool]$Session.pinned }
    if ($archived) { [void]$flags.Add('归档') }
    if ($pinned) { [void]$flags.Add('置顶') }
    if ($flags.Count -eq 0) { return '普通' }
    return ($flags -join '+')
}

function Update-SessionListInfo {
    Sync-SessionCheckedFromVisible
    $total = @($script:sessionRows).Count
    $visible = 0
    if ($null -ne $script:lvSessions) { $visible = $script:lvSessions.Items.Count }
    $sel = 0
    foreach ($r in @($script:sessionRows)) {
        if ($null -eq $r) { continue }
        if ($script:sessionChecked.ContainsKey([string]$r.Id)) { $sel++ }
    }
    $prefix = '会话'
    if ($script:sessionListMode -eq 'bundle') { $prefix = '会话包' }
    elseif ($script:sessionListMode -eq 'local') { $prefix = '本机对话' }
    $text = ('{0}：显示 {1} / 共 {2}，已选 {3}' -f $prefix, $visible, $total, $sel)
    if ($script:sessionListMode -eq 'bundle' -and $script:sessionSourcePath) {
        $leaf = Split-Path -Leaf $script:sessionSourcePath
        if ($leaf) { $text += ('    来源: ' + $leaf) }
    } elseif ($script:sessionListMode -eq 'local') {
        $text += '    （勾选后导出；子会话自动包含；归档对话也可勾选后删除）'
    }
    if ($null -ne $script:lblSessionListInfo) { $script:lblSessionListInfo.Text = $text }
}

function Update-SessionWorkspaceFilter {
    $cmb = $script:cmbSessionWorkspace
    if ($null -eq $cmb) { return }
    $values = New-Object System.Collections.ArrayList
    $seen = @{}
    foreach ($r in @($script:sessionRows)) {
        if ($null -eq $r) { continue }
        $w = [string]$r.Workspace
        if (-not $w) { continue }
        $key = $w.ToLowerInvariant()
        if (-not $seen.ContainsKey($key)) {
            $seen[$key] = $true
            [void]$values.Add($w)
        }
    }
    $sorted = @($values | Sort-Object)
    $old = ''
    try { $old = [string]$cmb.SelectedItem } catch { $old = '' }
    $cmb.BeginUpdate()
    try {
        $cmb.Items.Clear()
        [void]$cmb.Items.Add('全部工作区')
        foreach ($v in $sorted) { [void]$cmb.Items.Add($v) }
        $idx = 0
        if ($old -and $old -ne '全部工作区') {
            for ($i = 1; $i -lt $cmb.Items.Count; $i++) {
                if ([string]$cmb.Items[$i] -eq $old) { $idx = $i; break }
            }
        }
        $cmb.SelectedIndex = $idx
    } finally { $cmb.EndUpdate() }
}

function Update-SessionListFilter {
    if ($null -eq $script:lvSessions -or $null -eq $script:txtSessionSearch -or $null -eq $script:cmbSessionWorkspace) { return }
    if ($script:sessionListSuspended) { return }
    $kw = ''
    try { $kw = ([string]$script:txtSessionSearch.Text).Trim().ToLowerInvariant() } catch { $kw = '' }
    $wsSel = ''
    try { $wsSel = [string]$script:cmbSessionWorkspace.SelectedItem } catch { $wsSel = '' }
    if (-not $wsSel) { $wsSel = '全部工作区' }
    $filterWs = ($wsSel -ne '全部工作区')
    $items = New-Object 'System.Collections.Generic.List[System.Windows.Forms.ListViewItem]'
    $displayed = 0
    foreach ($r in @($script:sessionRows)) {
        if ($null -eq $r) { continue }
        if ($filterWs -and ([string]$r.Workspace -ne $wsSel)) { continue }
        if ($kw -and ([string]$r.SearchText).IndexOf($kw) -lt 0) { continue }
        $it = New-Object System.Windows.Forms.ListViewItem([string]$r.Title)
        [void]$it.SubItems.Add([string]$r.Status)
        [void]$it.SubItems.Add([string]$r.TimeText)
        [void]$it.SubItems.Add([string]$r.Workspace)
        [void]$it.SubItems.Add([string]$r.SizeText)
        [void]$it.SubItems.Add([string]$r.PathText)
        $it.Tag = $r
        if ($script:sessionChecked.ContainsKey([string]$r.Id)) { $it.Checked = $true }
        [void]$items.Add($it)
        $displayed++
    }
    $script:sessionListSuspended = $true
    try {
        $script:lvSessions.BeginUpdate()
        try {
            $script:lvSessions.Items.Clear()
            if ($items.Count -gt 0) { $script:lvSessions.Items.AddRange($items.ToArray()) }
        } finally { $script:lvSessions.EndUpdate() }
    } finally { $script:sessionListSuspended = $false }
    $script:sessionVisibleCount = $displayed
    Update-SessionListInfo
}

function Set-SessionListItems {
    param($Sessions, [string]$Mode, [string]$SourcePath)
    if ($null -eq $script:lvSessions) { return }
    if ($null -eq $script:sessionChecked) { $script:sessionChecked = @{} }
    $prevMode = [string]$script:sessionListMode
    $prevSource = [string]$script:sessionSourcePath
    $rows = New-Object System.Collections.ArrayList
    foreach ($s in @($Sessions)) {
        if ($null -eq $s) { continue }
        $id = ''
        $title = ''
        $timeRaw = $null
        $workspace = ''
        $sizeText = ''
        $pathText = ''
        $searchExtras = ''
        if ($Mode -eq 'bundle') {
            $id = [string](Get-UiJsonValue $s @('id'))
            $title = [string](Get-UiJsonValue $s @('title'))
            $timeRaw = Get-UiJsonValue $s @('updatedAt', 'createdAt')
            $srcCwd = [string](Get-UiJsonValue $s @('sourceCwd'))
            if ([string]::IsNullOrWhiteSpace($srcCwd)) { $workspace = '(未知来源)' } else { $workspace = $srcCwd }
            $subVal = Get-UiJsonValue $s @('subagentCount')
            if ($null -eq $subVal) { $subVal = 0 }
            $sizeText = ''
            $pathText = ('会话包 · 子会话 ' + [string]$subVal + ' 个')
            $searchExtras = '会话包 子会话 ' + [string]$subVal
        } else {
            $id = [string](Get-UiJsonValue $s @('sessionId', 'id'))
            $title = [string](Get-UiJsonValue $s @('title'))
            $timeRaw = Get-UiJsonValue $s @('updatedAt', 'createdAt')
            $wsTitle = [string](Get-UiJsonValue $s @('workspaceTitle'))
            $wsPath = [string](Get-UiJsonValue $s @('workspacePath'))
            if (-not [string]::IsNullOrWhiteSpace($wsTitle)) { $workspace = $wsTitle }
            elseif (-not [string]::IsNullOrWhiteSpace($wsPath)) { $workspace = $wsPath }
            else { $workspace = '(未归属工作区)' }
            $sizeText = Format-UiSize (Get-UiJsonValue $s @('sizeBytes', 'bytes', 'size'))
            $pathText = [string](Get-UiJsonValue $s @('cwd', 'path'))
            $searchExtras = $wsPath
        }
        if ([string]::IsNullOrWhiteSpace($id)) { continue }
        if ([string]::IsNullOrWhiteSpace($title)) { $title = '(未命名会话)' }
        $status = Get-SessionStatusText $s
        $timeText = Format-UiSessionTime $timeRaw
        $blob = (@($title, $id, $workspace, $status, $pathText, $searchExtras) -join ' ').ToLowerInvariant()
        [void]$rows.Add([pscustomobject]@{
            Id = $id
            Title = $title
            Status = $status
            TimeText = $timeText
            Workspace = $workspace
            SizeText = $sizeText
            PathText = $pathText
            SearchText = $blob
        })
    }
    $newChecked = @{}
    $sameList = ($prevMode -eq $Mode) -and (($Mode -ne 'bundle') -or ($prevSource -eq $SourcePath))
    if ($sameList) {
        $existing = @{}
        foreach ($r in $rows) { $existing[[string]$r.Id] = $true }
        foreach ($k in @($script:sessionChecked.Keys)) {
            if ($existing.ContainsKey([string]$k)) { $newChecked[[string]$k] = $true }
        }
    }
    $script:sessionRows = @($rows)
    $script:sessionChecked = $newChecked
    $script:sessionListMode = $Mode
    $script:sessionSourcePath = $SourcePath
    $script:sessionListSuspended = $true
    try {
        if ($null -ne $script:txtSessionSearch) { $script:txtSessionSearch.Text = '' }
        Update-SessionWorkspaceFilter
    } finally { $script:sessionListSuspended = $false }
    if ($null -ne $script:btnSessionDelete) {
        $script:btnSessionDelete.Enabled = ($Mode -eq 'local') -and (-not $script:busy)
    }
    Update-SessionListFilter
}

function Format-UiBackupTime {
    param($Value)
    if ($null -eq $Value) { return '' }
    if ($Value -is [datetime]) { return $Value.ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss') }
    $s = ([string]$Value).Trim()
    if (-not $s) { return '' }
    if ($s -match '^\d{13}$') {
        try { return ([DateTimeOffset]::FromUnixTimeMilliseconds([long]$s)).LocalDateTime.ToString('yyyy-MM-dd HH:mm:ss') } catch { return $s }
    }
    if ($s -match '^\d{10}$') {
        try { return ([DateTimeOffset]::FromUnixTimeSeconds([long]$s)).LocalDateTime.ToString('yyyy-MM-dd HH:mm:ss') } catch { return $s }
    }
    try {
        $dto = [DateTimeOffset]::Parse($s, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AllowWhiteSpaces)
        return $dto.LocalDateTime.ToString('yyyy-MM-dd HH:mm:ss')
    } catch { return $s }
}

function Get-BackupTypeLabel {
    param($Entry)
    $t = [string](Get-UiJsonValue $Entry @('type'))
    if ($t.ToLowerInvariant() -eq 'delete') {
        $summary = [string](Get-UiJsonValue $Entry @('summary', 'description', 'note'))
        if ($summary.StartsWith('恢复前安全备份')) { return '恢复前安全' }
    }
    switch ($t.ToLowerInvariant()) {
        'full' { return '全量' }
        'import' { return '导入前' }
        'delete' { return '删除前' }
        default { if ($t) { return $t } else { return '未知' } }
    }
}

function Set-BackupListItems {
    param($Entries, [string]$BackupDir = '')
    $list = New-Object System.Collections.ArrayList
    foreach ($e in @($Entries)) {
        if ($null -eq $e) { continue }
        $p = [string](Get-UiJsonValue $e @('path', 'dir', 'backupPath'))
        $name = [string](Get-UiJsonValue $e @('name', 'id'))
        if (-not $name -and $p) { $name = Split-Path -Leaf $p }
        $createdRaw = Get-UiJsonValue $e @('createdAtMs', 'createdAt', 'created', 'time', 'timestamp')
        $createdText = Format-UiBackupTime $createdRaw
        $summary = [string](Get-UiJsonValue $e @('summary', 'description', 'note'))
        if (-not $summary) { $summary = $name }
        $type = [string](Get-UiJsonValue $e @('type', 'kind'))
        [void]$list.Add([pscustomobject]@{
            Type = $type
            TypeLabel = (Get-BackupTypeLabel $e)
            Name = $name
            Path = $p
            CreatedText = $createdText
            Summary = $summary
            Entry = $e
        })
    }
    $script:backupEntries = @($list)
    $script:backupLoaded = $true
    $lv = $script:lvBackups
    if ($null -ne $lv) {
        $lv.BeginUpdate()
        try {
            $lv.Items.Clear()
            foreach ($row in $script:backupEntries) {
                $it = New-Object System.Windows.Forms.ListViewItem($row.CreatedText)
                [void]$it.SubItems.Add($row.TypeLabel)
                [void]$it.SubItems.Add($row.Summary)
                [void]$it.SubItems.Add($row.Path)
                $it.Tag = $row
                [void]$lv.Items.Add($it)
            }
        } finally { $lv.EndUpdate() }
    }
    $bd = $BackupDir
    if (-not $bd) { $bd = Get-EffectiveBackupDir }
    if ($null -ne $script:lblBackupInfo) {
        if (@($script:backupEntries).Count -eq 0) {
            $extra = ''
            if (-not (Test-Path -LiteralPath $bd -PathType Container)) { $extra = '（目录尚不存在；执行导出、导入、删除或还原后会自动生成备份）' }
            $script:lblBackupInfo.Text = ('当前备份目录: ' + $bd + '    共 0 条备份' + $extra)
        } else {
            $script:lblBackupInfo.Text = ('当前备份目录: ' + $bd + '    共 ' + @($script:backupEntries).Count + ' 条备份')
        }
    }
}

function Load-BackupList {
    param([switch]$Auto)
    if ($script:busy) { return }
    if ($script:backupsLoading) { return }
    $script:backupsLoading = $true
    $runDir = Get-WritableRunDir
    $targetScript = $script:sessionScript
    try {
        if (-not (Test-Path -LiteralPath $targetScript -PathType Leaf)) {
            if (-not $Auto) {
                [void][System.Windows.Forms.MessageBox]::Show(('找不到会话处理脚本：' + $targetScript), 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
            } else {
                if ($null -ne $script:lblBackupInfo) { $script:lblBackupInfo.Text = ('当前备份目录: ' + (Get-EffectiveBackupDir) + '（备份列表不可用：缺少会话处理脚本）') }
            }
            return
        }
        $bd = Get-EffectiveBackupDir
        if (-not (Test-Path -LiteralPath $bd -PathType Container)) {
            Set-BackupListItems -Entries @() -BackupDir $bd
            Add-Log ('备份目录尚不存在，暂无备份：' + $bd + "`r`n")
            return
        }
        # 只以 effective backupDir 为 base 调用一次 list-backups（helper 负责扫描
        # <base>\<stamp> 全量备份、<base>\backups\* 旧布局与 <base>\session-*\* 会话备份）。
        $listFile = Join-Path $runDir ('dsh-gui-backups-' + [guid]::NewGuid().ToString('N') + '.json')
        try {
            $a = @('list-backups', '-BackupDir', $bd, '-DshHome', (Get-EffectiveDshHome), '-ListFile', $listFile)
            if ($Auto) {
                $res = Invoke-MainWithUi -ScriptPath $targetScript -Arguments $a -NoErrorDialog
            } else {
                $res = Invoke-MainWithUi -ScriptPath $targetScript -Arguments $a
            }
            if ($null -eq $res -or $res.ExitCode -ne 0) {
                if ($Auto) {
                    $codeText = '?'
                    if ($null -ne $res) { $codeText = [string]$res.ExitCode }
                    if ($null -ne $script:lblBackupInfo) { $script:lblBackupInfo.Text = ('当前备份目录: ' + $bd + '    读取备份列表失败（退出码 ' + $codeText + '），详情见下方日志；可点「刷新列表」重试。') }
                }
                return
            }
            if (-not (Test-Path -LiteralPath $listFile -PathType Leaf)) { throw '备份列表临时文件不存在（会话处理脚本可能尚不支持 list-backups）。' }
            $data = Read-UiJsonFile $listFile
            $okVal = Get-UiJsonValue $data @('ok')
            if ($null -ne $okVal -and -not [bool]$okVal) {
                $em = [string](Get-UiJsonValue $data @('error', 'message'))
                if (-not $em) { $em = '未知错误' }
                throw ('读取备份列表失败：' + $em)
            }
            $entries = @()
            $ev = Get-UiJsonValue $data @('entries')
            if ($null -ne $ev) { $entries = @($ev) }
            $bdUsed = [string](Get-UiJsonValue $data @('backupDir'))
            if (-not $bdUsed) { $bdUsed = $bd }
            Set-BackupListItems -Entries $entries -BackupDir $bdUsed
            Add-Log ('备份列表已刷新：共 ' + @($entries).Count + ' 条（' + $bdUsed + '）。' + "`r`n")
        } finally {
            Remove-Item -LiteralPath $listFile -Force -ErrorAction SilentlyContinue
        }
    } catch {
        Add-Log ('读取备份列表失败：' + $_.Exception.Message + "`r`n")
        if (-not $Auto) {
            [void][System.Windows.Forms.MessageBox]::Show(('读取备份列表失败：' + $_.Exception.Message), 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
        } elseif ($null -ne $script:lblBackupInfo) {
            $script:lblBackupInfo.Text = ('当前备份目录: ' + (Get-EffectiveBackupDir) + '    读取备份列表失败，详情见下方日志；可点「刷新列表」重试。')
        }
    } finally {
        Remove-RunDirIfEmpty $runDir
        $script:backupsLoading = $false
    }
}

function Get-SelectedBackupRow {
    if ($null -eq $script:lvBackups) { return $null }
    $it = $null
    if ($script:lvBackups.SelectedItems.Count -gt 0) {
        $it = $script:lvBackups.SelectedItems[0]
    } else {
        # A ListView that never received focus can report no SelectedItems even
        # though a row is marked Selected; fall back to the row flags.
        foreach ($cand in $script:lvBackups.Items) {
            if ($cand.Selected) { $it = $cand; break }
        }
        if ($null -eq $it) { $it = $script:lvBackups.FocusedItem }
    }
    if ($null -eq $it) { return $null }
    if ($null -eq $it.Tag) { return $null }
    return $it.Tag
}

function Get-UiCleanupInfo {
    param($Data)
    if ($null -eq $Data) { return $null }
    $countRaw = Get-UiJsonValue $Data @('unreferencedCount')
    $bytesRaw = Get-UiJsonValue $Data @('unreferencedBytes')
    $samplesRaw = Get-UiJsonValue $Data @('sampleUnreferenced', 'samples')
    if ($null -eq $samplesRaw -or @($samplesRaw).Count -eq 0) {
        # Helper returns sampleUnreferenced (strings) plus the full unreferencedFiles
        # (objects); fall back to the object list if the short sample list is empty.
        $samplesRaw = Get-UiJsonValue $Data @('unreferencedFiles')
    }
    $backupDir = [string](Get-UiJsonValue $Data @('backupDir', 'backupPath'))
    $appliedRaw = Get-UiJsonValue $Data @('apply', 'applied')
    $countVal = $null
    $bytesVal = $null
    if ($null -ne $countRaw) { try { $countVal = [int]$countRaw } catch { $countVal = $null } }
    if ($null -ne $bytesRaw) { try { $bytesVal = [long]$bytesRaw } catch { $bytesVal = $null } }
    return [pscustomobject]@{
        Count = $countVal
        Bytes = $bytesVal
        Samples = $samplesRaw
        BackupDir = $backupDir
        Applied = $(if ($null -ne $appliedRaw) { [bool]$appliedRaw } else { $null })
    }
}

function Get-UiCleanupSampleLines {
    param($Samples, [int]$Max = 8)
    $lines = New-Object System.Collections.ArrayList
    $arr = @()
    if ($null -ne $Samples) { $arr = @($Samples) }
    foreach ($it in $arr) {
        if ($null -eq $it) { continue }
        if ($lines.Count -ge $Max) { break }
        $line = ''
        if ($it -is [string]) {
            $line = [string]$it
        } else {
            $p = Get-UiJsonValue $it @('rel', 'relativePath', 'path', 'name', 'id', 'hex')
            if ($null -ne $p) {
                $line = [string]$p
                $sz = Get-UiJsonValue $it @('size', 'bytes', 'sizeBytes')
                if ($null -ne $sz) { $line += '  (' + (Format-UiSize $sz) + ')' }
            } else {
                $line = ($it | ConvertTo-Json -Compress -Depth 3)
            }
        }
        if ($line.Length -gt 120) { $line = $line.Substring(0, 117) + '...' }
        [void]$lines.Add($line)
    }
    return @($lines)
}

function Update-UiAfterRestore {
    param([bool]$RefreshSessions = $true)
    try { Load-BackupList -Auto } catch { Add-Log ('刷新备份列表失败：' + $_.Exception.Message + "`r`n") }
    if ($RefreshSessions) {
        try {
            if ($tabs.SelectedTab -eq $tabImport) { Clear-SessionListForBundle }
            else { Load-LocalSessionList }
        } catch { Add-Log ('刷新会话列表失败：' + $_.Exception.Message + "`r`n") }
    }
}

function Load-LocalSessionList {
    if ($script:busy) { return }
    $json = Join-Path (Get-WritableRunDir) ('dsh-gui-sessions-' + [guid]::NewGuid().ToString('N') + '.json')
    try {
        $res = Invoke-MainWithUi -ScriptPath $script:sessionScript -Arguments @('list', '-DshHome', (Get-EffectiveDshHome), '-ListFile', $json)
        if ($null -eq $res -or $res.ExitCode -ne 0) { return }
        if (-not (Test-Path -LiteralPath $json -PathType Leaf)) { throw '会话列表临时文件不存在。' }
        $data = Read-UiJsonFile $json
        Set-SessionListItems -Sessions $data.sessions -Mode 'local' -SourcePath ''
    } catch {
        Add-Log ('读取会话列表失败：' + $_.Exception.Message + "`r`n")
        [void][System.Windows.Forms.MessageBox]::Show(('读取会话列表失败：' + $_.Exception.Message), 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
    } finally {
        Remove-Item -LiteralPath $json -Force -ErrorAction SilentlyContinue
    }
}

function Load-BundleSessionList {
    param([string]$BundlePath)
    if ($script:busy) { return }
    if (-not $BundlePath -or -not (Test-Path -LiteralPath $BundlePath)) {
        [void][System.Windows.Forms.MessageBox]::Show('会话包路径不存在。', 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning)
        return
    }
    $json = Join-Path (Get-WritableRunDir) ('dsh-gui-bundle-' + [guid]::NewGuid().ToString('N') + '.json')
    try {
        $res = Invoke-MainWithUi -ScriptPath $script:sessionScript -Arguments @('list-bundle', '-BundlePath', $BundlePath, '-ListFile', $json)
        if ($null -eq $res -or $res.ExitCode -ne 0) { return }
        if (-not (Test-Path -LiteralPath $json -PathType Leaf)) { throw '会话包列表临时文件不存在。' }
        $data = Read-UiJsonFile $json
        Set-SessionListItems -Sessions $data.roots -Mode 'bundle' -SourcePath $BundlePath
    } catch {
        Add-Log ('读取会话包列表失败：' + $_.Exception.Message + "`r`n")
        [void][System.Windows.Forms.MessageBox]::Show(('读取会话包列表失败：' + $_.Exception.Message), 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
    } finally {
        Remove-Item -LiteralPath $json -Force -ErrorAction SilentlyContinue
    }
}

function Move-SessionPanelToTab {
    param($Tab, [int]$Y = 140)
    if ($null -eq $script:pnlSessionList -or $null -eq $Tab) { return }
    if ($script:pnlSessionList.Parent -ne $Tab) {
        if ($null -ne $script:pnlSessionList.Parent) {
            $script:pnlSessionList.Parent.Controls.Remove($script:pnlSessionList)
        }
        $Tab.Controls.Add($script:pnlSessionList)
    }
    $script:pnlSessionList.Location = New-Object System.Drawing.Point -ArgumentList @(16, $Y)
}

function Clear-SessionListForBundle {
    if ($script:busy) { return }
    $script:sessionRows = @()
    $script:sessionChecked = @{}
    $script:sessionListMode = ''
    $script:sessionSourcePath = ''
    $script:sessionListSuspended = $true
    try {
        if ($null -ne $script:lvSessions) { $script:lvSessions.Items.Clear() }
        if ($null -ne $script:txtSessionSearch) { $script:txtSessionSearch.Text = '' }
        if ($null -ne $script:cmbSessionWorkspace) {
            $script:cmbSessionWorkspace.Items.Clear()
            [void]$script:cmbSessionWorkspace.Items.Add('全部工作区')
            $script:cmbSessionWorkspace.SelectedIndex = 0
        }
        if ($null -ne $script:btnSessionDelete) { $script:btnSessionDelete.Enabled = $false }
        if ($null -ne $script:lblSessionListInfo) {
            $script:lblSessionListInfo.Text = '请选择会话包（文件夹或 ZIP）读取要导入的对话。'
        }
    } finally {
        $script:sessionListSuspended = $false
    }
}

$form = New-Object System.Windows.Forms.Form
$form.Text = 'DSH 搬家工具'
$form.ClientSize = New-Object System.Drawing.Size -ArgumentList @(1040, 810)
$form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
$form.MinimumSize = New-Object System.Drawing.Size -ArgumentList @(960, 840)
$form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
$form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::Font
$script:toolTip = New-Object System.Windows.Forms.ToolTip

$tabs = New-Object System.Windows.Forms.TabControl
$tabs.Location = New-Object System.Drawing.Point -ArgumentList @(12, 12)
$tabs.Size = New-Object System.Drawing.Size -ArgumentList @(1016, 524)
$tabs.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Left -bor [System.Windows.Forms.AnchorStyles]::Right
$form.Controls.Add($tabs)

$tabOps = New-Object System.Windows.Forms.TabPage
$tabOps.Text = '数据迁移'
$tabOps.AutoScroll = $true
$tabs.TabPages.Add($tabOps)

$script:lblDshHome = New-Label 'DSH_HOME:' 16 6 760
$script:lblProfile = New-Label 'Profile:' 16 28 760
$script:lblRepo = New-Label '默认快照目录:' 16 50 760
$script:lblExport = New-Label '导出目录（固定）:' 16 72 760
$tabOps.Controls.Add($script:lblDshHome)
$tabOps.Controls.Add($script:lblProfile)
$tabOps.Controls.Add($script:lblRepo)
$tabOps.Controls.Add($script:lblExport)
$script:btnOpenExport = New-Button '打开导出文件夹' 800 14 190 40
$script:toolTip.SetToolTip($script:btnOpenExport, '打开工具目录下的 exports 文件夹，里面存放导出的快照、会话包和 ZIP。')
$tabOps.Controls.Add($script:btnOpenExport)

$grpExport = New-GroupBox '导出完整快照（会话、工作区、技能 + 可选插件）' 12 96 992 158
$tabOps.Controls.Add($grpExport)
$script:btnExportFolder = New-Button '导出到文件夹' 20 22 300 36
$script:btnExportZip = New-Button '导出 ZIP（自动清理临时快照）' 330 22 360 36
$script:chkPlugins = New-Object System.Windows.Forms.CheckBox
$script:chkPlugins.Text = '完整快照包含插件配置和插件数据（不含 node_modules；目标电脑还原后需安装插件）'
$script:chkPlugins.Location = New-Object System.Drawing.Point -ArgumentList @(20, 62)
$script:chkPlugins.AutoSize = $false
$script:chkPlugins.Size = New-Object System.Drawing.Size -ArgumentList @(940, 22)
$script:chkPlugins.Checked = $true
$script:toolTip.SetToolTip($script:chkPlugins, "勾选：完整快照包含插件配置和插件数据。`r`n取消勾选：只跳过插件配置和数据；会话、工作区、技能等仍会导出。`r`n如果只想处理插件，请使用下方的「仅插件模式」。")
$script:chkKeepFolder = New-Object System.Windows.Forms.CheckBox
$script:chkKeepFolder.Text = '导出 ZIP 后保留快照文件夹（默认只保留 ZIP）'
$script:chkKeepFolder.Location = New-Object System.Drawing.Point -ArgumentList @(20, 85)
$script:chkKeepFolder.AutoSize = $false
$script:chkKeepFolder.Size = New-Object System.Drawing.Size -ArgumentList @(940, 22)
$script:chkKeepFolder.Checked = $false
$script:chkPluginsOnly = New-Object System.Windows.Forms.CheckBox
$script:chkPluginsOnly.Text = "仅插件模式：只处理插件配置和插件数据`r`n（不含会话、自动化任务、工作区和技能）"
$script:chkPluginsOnly.Location = New-Object System.Drawing.Point -ArgumentList @(20, 108)
$script:chkPluginsOnly.AutoSize = $false
$script:chkPluginsOnly.Size = New-Object System.Drawing.Size -ArgumentList @(940, 38)
$script:chkPluginsOnly.Checked = $false
$grpExport.Controls.Add($script:btnExportFolder)
$grpExport.Controls.Add($script:btnExportZip)
$grpExport.Controls.Add($script:chkPlugins)
$grpExport.Controls.Add($script:chkKeepFolder)
$grpExport.Controls.Add($script:chkPluginsOnly)

$grpRestore = New-GroupBox '还原快照' 12 258 992 100
$tabOps.Controls.Add($grpRestore)
$script:btnRestoreFolder = New-Button '从快照文件夹还原（可选源）...' 20 24 300 36
$script:btnRestoreZip = New-Button '从 ZIP 还原（可选源）...' 330 24 300 36
$lblRestoreHint = New-WrapLabel '还原前会自动备份本机 DSH 数据；还原需要先完全退出 DSH。还原来源可以是任意位置的快照文件夹或 ZIP。' 20 66 940
$grpRestore.Controls.Add($script:btnRestoreFolder)
$grpRestore.Controls.Add($script:btnRestoreZip)
$grpRestore.Controls.Add($lblRestoreHint)

$grpMaint = New-GroupBox '维护与诊断' 12 364 992 100
$tabOps.Controls.Add($grpMaint)
$script:btnPlugins = New-Button '安装 / 检查插件' 20 24 210 38
$script:btnStatus = New-Button '查看状态 / 环境诊断' 240 24 210 38
$grpMaint.Controls.Add($script:btnPlugins)
$grpMaint.Controls.Add($script:btnStatus)

$tabExport = New-Object System.Windows.Forms.TabPage
$tabExport.Text = '对话导出'
$tabExport.AutoScroll = $true
$tabs.TabPages.Add($tabExport)

$script:lblSessionHome = New-Label 'DSH_HOME:' 16 8 930
$tabExport.Controls.Add($script:lblSessionHome)
$lblSessionExportHint = New-WrapLabel '导出本机对话：先读取本机会话，勾选需要的对话，再导出到固定导出文件夹。子会话和附件会自动包含；归档对话也可以导出。删除本机对话前会自动备份。' 16 32 976
$tabExport.Controls.Add($lblSessionExportHint)
$script:btnSessionsRefresh = New-Button '读取本机会话' 16 72 160 32
$script:btnSessionExportFolder = New-Button '导出所选到文件夹...' 186 72 210 32
$script:btnSessionExportZip = New-Button '导出所选为 ZIP...' 406 72 190 32
$script:btnOpenSessionExport = New-Button '打开导出文件夹' 606 72 170 32
$script:btnSessionDelete = New-Button '删除所选本机对话...' 786 72 190 32
$script:btnSessionDelete.Enabled = $false
$tabExport.Controls.Add($script:btnSessionsRefresh)
$tabExport.Controls.Add($script:btnSessionExportFolder)
$tabExport.Controls.Add($script:btnSessionExportZip)
$tabExport.Controls.Add($script:btnOpenSessionExport)
$tabExport.Controls.Add($script:btnSessionDelete)
$lblSessionExportDest = New-WrapLabel '导出位置固定为工具目录下的 exports 文件夹；导出成功后，运行日志和提示框会显示实际完整路径。' 16 110 976
$tabExport.Controls.Add($lblSessionExportDest)

$script:pnlSessionList = New-Object System.Windows.Forms.Panel
$script:pnlSessionList.Location = New-Object System.Drawing.Point -ArgumentList @(16, 140)
$script:pnlSessionList.Size = New-Object System.Drawing.Size -ArgumentList @(976, 208)

$lblSessionSearch = New-Label '搜索:' 4 4 40
$script:pnlSessionList.Controls.Add($lblSessionSearch)
$script:txtSessionSearch = New-Object System.Windows.Forms.TextBox
$script:txtSessionSearch.Location = New-Object System.Drawing.Point -ArgumentList @(50, 1)
$script:txtSessionSearch.Size = New-Object System.Drawing.Size -ArgumentList @(220, 24)
$script:txtSessionSearch.Text = ''
$script:pnlSessionList.Controls.Add($script:txtSessionSearch)
$lblSessionWorkspace = New-Label '工作区:' 284 4 46
$script:pnlSessionList.Controls.Add($lblSessionWorkspace)
$script:cmbSessionWorkspace = New-Object System.Windows.Forms.ComboBox
$script:cmbSessionWorkspace.Location = New-Object System.Drawing.Point -ArgumentList @(350, 0)
$script:cmbSessionWorkspace.Size = New-Object System.Drawing.Size -ArgumentList @(230, 24)
$script:cmbSessionWorkspace.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
$script:pnlSessionList.Controls.Add($script:cmbSessionWorkspace)
$script:btnSessionSelectAll = New-Button '全选当前' 594 0 96 28
$script:pnlSessionList.Controls.Add($script:btnSessionSelectAll)
$script:btnSessionClearAll = New-Button '取消全选' 698 0 90 28
$script:pnlSessionList.Controls.Add($script:btnSessionClearAll)
$lblSessionFilterHint = New-WrapLabel '搜索匹配标题 / ID / 工作区 / 状态；勾选在过滤后保留' 796 2 170
$script:pnlSessionList.Controls.Add($lblSessionFilterHint)

$script:lvSessions = New-Object System.Windows.Forms.ListView
$script:lvSessions.Location = New-Object System.Drawing.Point -ArgumentList @(4, 48)
$script:lvSessions.Size = New-Object System.Drawing.Size -ArgumentList @(968, 132)
$script:lvSessions.View = [System.Windows.Forms.View]::Details
$script:lvSessions.CheckBoxes = $true
$script:lvSessions.FullRowSelect = $true
$script:lvSessions.HideSelection = $false
$script:lvSessions.GridLines = $true
[void]$script:lvSessions.Columns.Add('标题', 250)
[void]$script:lvSessions.Columns.Add('状态', 55)
[void]$script:lvSessions.Columns.Add('更新时间', 105)
[void]$script:lvSessions.Columns.Add('工作区 / 来源', 160)
[void]$script:lvSessions.Columns.Add('大小', 55)
[void]$script:lvSessions.Columns.Add('原路径 / 说明', 300)
$script:pnlSessionList.Controls.Add($script:lvSessions)
$script:lblSessionListInfo = New-Label '尚未读取会话列表。' 4 184 700
$script:lblSessionListInfo.AutoSize = $false
$script:lblSessionListInfo.Size = New-Object System.Drawing.Size -ArgumentList @(720, 22)
$script:lblSessionListInfo.AutoEllipsis = $true
$script:pnlSessionList.Controls.Add($script:lblSessionListInfo)

$tabExport.Controls.Add($script:pnlSessionList)

$tabImport = New-Object System.Windows.Forms.TabPage
$tabImport.Text = '对话导入'
$tabImport.AutoScroll = $true
$tabs.TabPages.Add($tabImport)

$script:lblImportHome = New-Label 'DSH_HOME:' 16 8 930
$tabImport.Controls.Add($script:lblImportHome)
$lblSessionImportHint = New-WrapLabel '导入对话：先选择会话包（文件夹或 ZIP），勾选包中要导入的对话，再选择目标工作区。导入可自定义工作区路径，不受原设备路径限制；子会话和附件会自动跟随。' 16 32 976
$tabImport.Controls.Add($lblSessionImportHint)
$script:btnSessionBundleFolder = New-Button '选择会话包文件夹...' 16 72 210 32
$script:btnSessionBundleZip = New-Button '选择会话包 ZIP...' 236 72 180 32
$tabImport.Controls.Add($script:btnSessionBundleFolder)
$tabImport.Controls.Add($script:btnSessionBundleZip)

$grpSessionImport = New-GroupBox '导入所选对话到指定工作区' 12 330 976 150
$tabImport.Controls.Add($grpSessionImport)
$grpSessionImport.Controls.Add((New-Label '目标工作区路径:' 20 32 125))
$script:txtSessionTarget = New-Object System.Windows.Forms.TextBox
$script:txtSessionTarget.Location = New-Object System.Drawing.Point -ArgumentList @(150, 30)
$script:txtSessionTarget.Size = New-Object System.Drawing.Size -ArgumentList @(520, 24)
$grpSessionImport.Controls.Add($script:txtSessionTarget)
$btnSessionTargetBrowse = New-Button '浏览...' 680 26 80 28
$grpSessionImport.Controls.Add($btnSessionTargetBrowse)
$script:btnSessionImport = New-Button '导入所选对话' 770 24 180 34
$grpSessionImport.Controls.Add($script:btnSessionImport)
$grpSessionImport.Controls.Add((New-Label '工作区标题（留空自动）:' 20 68 160))
$script:txtSessionTitle = New-Object System.Windows.Forms.TextBox
$script:txtSessionTitle.Location = New-Object System.Drawing.Point -ArgumentList @(190, 66)
$script:txtSessionTitle.Size = New-Object System.Drawing.Size -ArgumentList @(480, 24)
$grpSessionImport.Controls.Add($script:txtSessionTitle)
$script:rbSessionMove = New-Object System.Windows.Forms.RadioButton
$script:rbSessionMove.Text = '移动：保持原会话 ID，从旧工作区移走'
$script:rbSessionMove.Location = New-Object System.Drawing.Point -ArgumentList @(180, 94)
$script:rbSessionMove.AutoSize = $true
$script:rbSessionMove.Checked = $true
$grpSessionImport.Controls.Add($script:rbSessionMove)
$script:rbSessionCopy = New-Object System.Windows.Forms.RadioButton
$script:rbSessionCopy.Text = '复制：生成新会话 ID，原对话保留'
$script:rbSessionCopy.Location = New-Object System.Drawing.Point -ArgumentList @(540, 94)
$script:rbSessionCopy.AutoSize = $true
$script:rbSessionCopy.Checked = $false
$grpSessionImport.Controls.Add($script:rbSessionCopy)
$script:chkSessionOverwrite = New-Object System.Windows.Forms.CheckBox
$script:chkSessionOverwrite.Text = '移动时覆盖本机同 ID 会话（会先备份；不勾选则冲突时报错）'
$script:chkSessionOverwrite.Location = New-Object System.Drawing.Point -ArgumentList @(180, 120)
$script:chkSessionOverwrite.AutoSize = $true
$script:chkSessionOverwrite.Checked = $false
$grpSessionImport.Controls.Add($script:chkSessionOverwrite)
$script:rbSessionCopy.Add_CheckedChanged({
    if ($script:rbSessionCopy.Checked) {
        $script:chkSessionOverwrite.Checked = $false
        $script:chkSessionOverwrite.Enabled = $false
    } else {
        $script:chkSessionOverwrite.Enabled = $true
    }
})

$tabBackups = New-Object System.Windows.Forms.TabPage
$tabBackups.Text = '备份与回滚'
$tabBackups.AutoScroll = $true
$tabs.TabPages.Add($tabBackups)

$script:lblBackupInfo = New-Label ('当前备份目录: ' + (Get-EffectiveBackupDir)) 16 8 960 24
$script:lblBackupInfo.AutoSize = $false
$script:lblBackupInfo.Size = New-Object System.Drawing.Size -ArgumentList @(960, 22)
$script:lblBackupInfo.AutoEllipsis = $true
$tabBackups.Controls.Add($script:lblBackupInfo)
$lblBackupHint = New-WrapLabel '备份来源：全量备份（backups）、导入前备份（session-imports）、删除前备份（session-deletes）。恢复前会先关闭 DSH；全量备份恢复会要求为每个源工作区选择目标路径。' 16 34 970
$tabBackups.Controls.Add($lblBackupHint)

$script:lvBackups = New-Object System.Windows.Forms.ListView
$script:lvBackups.Location = New-Object System.Drawing.Point -ArgumentList @(16, 78)
$script:lvBackups.Size = New-Object System.Drawing.Size -ArgumentList @(968, 300)
$script:lvBackups.View = [System.Windows.Forms.View]::Details
$script:lvBackups.FullRowSelect = $true
$script:lvBackups.HideSelection = $false
$script:lvBackups.GridLines = $true
$script:lvBackups.MultiSelect = $false
[void]$script:lvBackups.Columns.Add('时间', 145)
[void]$script:lvBackups.Columns.Add('类型', 70)
[void]$script:lvBackups.Columns.Add('摘要', 300)
[void]$script:lvBackups.Columns.Add('路径', 430)
$tabBackups.Controls.Add($script:lvBackups)

$script:btnBackupRefresh = New-Button '刷新列表' 16 386 120 34
$script:btnBackupRestore = New-Button '从所选备份恢复...' 146 386 190 34
$script:btnBackupOpen = New-Button '打开备份目录' 346 386 150 34
$script:btnBackupCleanup = New-Button '清理未引用附件...' 506 386 180 34
$tabBackups.Controls.Add($script:btnBackupRefresh)
$tabBackups.Controls.Add($script:btnBackupRestore)
$tabBackups.Controls.Add($script:btnBackupOpen)
$tabBackups.Controls.Add($script:btnBackupCleanup)

$lblBackupHint2 = New-WrapLabel '恢复所选备份：先确认，再关闭 DSH 并执行；会话类备份（导入前 / 删除前）只回滚会话，全量备份会先弹出路径映射。完成后自动刷新备份与会话列表。' 16 428 960
$tabBackups.Controls.Add($lblBackupHint2)
$lblBackupHint3 = New-WrapLabel '清理未引用附件：先预览未引用数量、字节与示例，确认后才会删除；助手会在删除前自动备份。不会触碰仍被引用的附件。' 16 462 960
$tabBackups.Controls.Add($lblBackupHint3)

$tabSettings = New-Object System.Windows.Forms.TabPage
$tabSettings.Text = '路径与设置'
$tabSettings.AutoScroll = $true
$tabs.TabPages.Add($tabSettings)

$lblPathHint = New-WrapLabel '留空表示使用默认值（环境变量 / 安装时默认路径）。保存后立即生效。' 18 12 960
$tabSettings.Controls.Add($lblPathHint)

$tabSettings.Controls.Add((New-Label 'DSH_HOME 目录:' 20 50 190))
$script:txtDshHome = New-Object System.Windows.Forms.TextBox
$script:txtDshHome.Location = New-Object System.Drawing.Point -ArgumentList @(240, 48)
$script:txtDshHome.Size = New-Object System.Drawing.Size -ArgumentList @(560, 24)
$tabSettings.Controls.Add($script:txtDshHome)
$btnBrowseDshHome = New-Button '浏览...' 810 46 90 28
$tabSettings.Controls.Add($btnBrowseDshHome)

$tabSettings.Controls.Add((New-Label 'Profile（通常留空=desktop）:' 20 90 210))
$script:txtProfile = New-Object System.Windows.Forms.TextBox
$script:txtProfile.Location = New-Object System.Drawing.Point -ArgumentList @(240, 88)
$script:txtProfile.Size = New-Object System.Drawing.Size -ArgumentList @(560, 24)
$tabSettings.Controls.Add($script:txtProfile)

$tabSettings.Controls.Add((New-Label '默认快照目录:' 20 130 190))
$script:txtRepo = New-Object System.Windows.Forms.TextBox
$script:txtRepo.Location = New-Object System.Drawing.Point -ArgumentList @(240, 128)
$script:txtRepo.Size = New-Object System.Drawing.Size -ArgumentList @(560, 24)
$tabSettings.Controls.Add($script:txtRepo)
$btnBrowseRepo = New-Button '浏览...' 810 126 90 28
$tabSettings.Controls.Add($btnBrowseRepo)

$tabSettings.Controls.Add((New-Label '导出目录（固定，只读）:' 20 170 210))
$script:txtExportDir = New-Object System.Windows.Forms.TextBox
$script:txtExportDir.Location = New-Object System.Drawing.Point -ArgumentList @(240, 168)
$script:txtExportDir.Size = New-Object System.Drawing.Size -ArgumentList @(560, 24)
$script:txtExportDir.ReadOnly = $true
$script:txtExportDir.TabStop = $false
$tabSettings.Controls.Add($script:txtExportDir)
$btnBrowseExport = New-Button '打开' 810 166 90 28
$tabSettings.Controls.Add($btnBrowseExport)

$tabSettings.Controls.Add((New-Label '还原前本机备份目录:' 20 210 210))
$script:txtBackupDir = New-Object System.Windows.Forms.TextBox
$script:txtBackupDir.Location = New-Object System.Drawing.Point -ArgumentList @(240, 208)
$script:txtBackupDir.Size = New-Object System.Drawing.Size -ArgumentList @(560, 24)
$tabSettings.Controls.Add($script:txtBackupDir)
$btnBrowseBackup = New-Button '浏览...' 810 206 90 28
$tabSettings.Controls.Add($btnBrowseBackup)

$script:txtDshHome.Text = [string](Get-CfgValue 'dshHome' '')
$script:txtProfile.Text = [string](Get-CfgValue 'profile' '')
$script:txtRepo.Text = [string](Get-CfgValue 'repo' '')
$script:txtExportDir.Text = Get-EffectiveExportDir
$script:txtBackupDir.Text = [string](Get-CfgValue 'backupDir' '')

$script:chkAutoInstall = New-Object System.Windows.Forms.CheckBox
$script:chkAutoInstall.Text = '还原后自动尝试安装插件（CI=true；失败不阻断，稍后可在 DSH 里安装）'
$script:chkAutoInstall.Location = New-Object System.Drawing.Point -ArgumentList @(240, 244)
$script:chkAutoInstall.AutoSize = $false
$script:chkAutoInstall.Size = New-Object System.Drawing.Size -ArgumentList @(720, 24)
$script:chkAutoInstall.Checked = [bool](Get-CfgValue 'autoInstallPlugins' $true)
$tabSettings.Controls.Add($script:chkAutoInstall)

$script:btnSave = New-Button '保存设置' 240 282 160 38
$tabSettings.Controls.Add($script:btnSave)
$lblConfigPath = New-WrapLabel ('配置文件: ' + $script:configPath) 20 338 960
$tabSettings.Controls.Add($lblConfigPath)
$lblAdvanced = New-WrapLabel '提示：workspacePathMap、extraWorkspaces 等高级配置可直接编辑配置文件。' 20 366 960
$tabSettings.Controls.Add($lblAdvanced)

$script:mainForm = $form

$grpLog = New-GroupBox '运行日志' 12 540 1016 212
$grpLog.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Bottom -bor [System.Windows.Forms.AnchorStyles]::Left -bor [System.Windows.Forms.AnchorStyles]::Right
$form.Controls.Add($grpLog)
$script:txtLog = New-Object System.Windows.Forms.TextBox
$script:txtLog.Multiline = $true
$script:txtLog.ReadOnly = $true
$script:txtLog.ScrollBars = [System.Windows.Forms.ScrollBars]::Both
$script:txtLog.WordWrap = $false
$script:txtLog.Dock = [System.Windows.Forms.DockStyle]::Fill
$script:txtLog.Font = New-Object System.Drawing.Font('Consolas', 9)
$grpLog.Controls.Add($script:txtLog)

$script:progressBar = New-Object System.Windows.Forms.ProgressBar
$script:progressBar.Location = New-Object System.Drawing.Point -ArgumentList @(16, 758)
$script:progressBar.Size = New-Object System.Drawing.Size -ArgumentList @(760, 18)
$script:progressBar.Minimum = 0
$script:progressBar.Maximum = 100
$script:progressBar.Value = 0
$script:progressBar.Style = [System.Windows.Forms.ProgressBarStyle]::Continuous
$script:progressBar.Visible = $false
$script:progressBar.Anchor = [System.Windows.Forms.AnchorStyles]::Bottom -bor [System.Windows.Forms.AnchorStyles]::Left -bor [System.Windows.Forms.AnchorStyles]::Right
$form.Controls.Add($script:progressBar)

$script:btnCancel = New-Button '取消' 790 754 100 28
$script:btnCancel.Enabled = $false
$script:btnCancel.Anchor = [System.Windows.Forms.AnchorStyles]::Bottom -bor [System.Windows.Forms.AnchorStyles]::Right
$form.Controls.Add($script:btnCancel)

$script:lblStatus = New-Label '就绪' 16 786 960
$script:lblStatus.Anchor = [System.Windows.Forms.AnchorStyles]::Bottom -bor [System.Windows.Forms.AnchorStyles]::Left -bor [System.Windows.Forms.AnchorStyles]::Right
$form.Controls.Add($script:lblStatus)

function Update-Summary {
    $script:lblDshHome.Text = 'DSH_HOME: ' + (Get-EffectiveDshHome)
    $script:lblProfile.Text = 'Profile: ' + (Get-EffectiveProfile)
$script:lblRepo.Text = '默认快照目录: ' + (Get-EffectiveRepo)
    $script:lblExport.Text = '导出目录（固定）: ' + (Get-EffectiveExportDir)
    if ($null -ne $script:lblSessionHome) { $script:lblSessionHome.Text = 'DSH_HOME: ' + (Get-EffectiveDshHome) }
    if ($null -ne $script:lblImportHome) { $script:lblImportHome.Text = 'DSH_HOME: ' + (Get-EffectiveDshHome) }
}

$script:actionButtons = @(
    $script:btnExportFolder, $script:btnExportZip,
    $script:btnRestoreFolder, $script:btnRestoreZip,
    $script:btnPlugins, $script:btnStatus,
    $script:btnSave,
    $script:btnOpenExport, $script:btnOpenSessionExport,
    $script:btnSessionsRefresh, $script:btnSessionBundleFolder, $script:btnSessionBundleZip,
    $script:btnSessionExportFolder, $script:btnSessionExportZip, $script:btnSessionImport,
    $script:btnSessionDelete, $script:btnSessionSelectAll, $script:btnSessionClearAll,
    $script:btnBackupRefresh, $script:btnBackupRestore, $script:btnBackupOpen, $script:btnBackupCleanup
)

$script:chkPluginsOnly.Add_CheckedChanged({
    if ($script:chkPluginsOnly.Checked) {
        $script:chkPlugins.Checked = $true
        $script:chkPlugins.Enabled = $false
    } else {
        $script:chkPlugins.Enabled = $true
    }
})

$script:btnExportFolder.Add_Click({
    if ($script:busy) { return }
    $exportsRoot = Get-EffectiveExportDir
    if (-not (Test-ExportDirWritable $exportsRoot)) {
        [void][System.Windows.Forms.MessageBox]::Show(("无法写入导出文件夹：`n" + $exportsRoot + "`n`n请将工具放在可写文件夹中运行。"), 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning)
        return
    }
    $outDir = Get-FullSnapshotExportDir
    $a = @('export', '-OutDir', $outDir)
    if ($script:chkPluginsOnly.Checked) { $a += '-PluginsOnly' }
    elseif (-not $script:chkPlugins.Checked) { $a += '-SkipPlugins' }
    $res = Invoke-MainWithUi -Arguments $a -NeedClosed
    if ($res -and $res.ExitCode -eq 0) {
        Add-Log ("导出位置: " + $outDir + "`r`n")
        [void][System.Windows.Forms.MessageBox]::Show(("已导出到：`n" + $outDir), 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
    }
})

$script:btnExportZip.Add_Click({
    if ($script:busy) { return }
    $exportsRoot = Get-EffectiveExportDir
    if (-not (Test-ExportDirWritable $exportsRoot)) {
        [void][System.Windows.Forms.MessageBox]::Show(("无法写入导出文件夹：`n" + $exportsRoot + "`n`n请将工具放在可写文件夹中运行。"), 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning)
        return
    }
    $outDir = Get-FullSnapshotExportDir
    $written = $outDir + '.zip'
    $a = @('export', '-OutDir', $outDir, '-Zip')
    if ($script:chkPluginsOnly.Checked) { $a += '-PluginsOnly' }
    elseif (-not $script:chkPlugins.Checked) { $a += '-SkipPlugins' }
    if ($script:chkKeepFolder.Checked) { $a += '-KeepFolder' }
    $res = Invoke-MainWithUi -Arguments $a -NeedClosed
    if ($res -and $res.ExitCode -eq 0) {
        Add-Log ("导出位置: " + $written + "`r`n")
        $msg = "已导出到：`n" + $written
        if ($script:chkKeepFolder.Checked) { $msg += "`n`n临时快照文件夹也已保留：`n" + $outDir }
        [void][System.Windows.Forms.MessageBox]::Show($msg, 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
    }
})

$script:btnRestoreFolder.Add_Click({
    if ($script:busy) { return }
    $initial = Get-EffectiveRepo
    if (-not (Test-Path -LiteralPath (Join-Path $initial 'manifest.json'))) { $initial = Get-FullSnapshotExportDir }
    if (-not (Test-Path -LiteralPath $initial)) { $initial = Get-EffectiveExportDir }
    $picked = Select-FolderDialog '选择 DSH 快照文件夹（里面应有 manifest.json）' $initial
    if (-not $picked) { return }
    $root = Find-SnapshotRoot $picked
    if (-not $root) {
        [void][System.Windows.Forms.MessageBox]::Show('所选文件夹里找不到 manifest.json，不像是 DSH 快照。', 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning)
        return
    }
    [void](Invoke-SnapshotRestoreUi -Root $root -PluginsOnly ([bool]$script:chkPluginsOnly.Checked))
})

$script:btnRestoreZip.Add_Click({
    if ($script:busy) { return }
    $ofd = New-Object System.Windows.Forms.OpenFileDialog
    $ofd.Title = '选择 DSH 快照 ZIP'
    $ofd.Filter = 'ZIP 快照 (*.zip)|*.zip|所有文件 (*.*)|*.*'
    $init = Get-EffectiveExportDir
    if (Test-Path -LiteralPath $init) { $ofd.InitialDirectory = $init }
    else {
        $parent = Split-Path -Parent $init
        if ($parent -and (Test-Path -LiteralPath $parent)) { $ofd.InitialDirectory = $parent }
    }
    if ($ofd.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return }
    $zip = $ofd.FileName
    $runDir = Get-WritableRunDir
    $tmp = Join-Path $runDir ('dsh-gui-restore-' + [guid]::NewGuid().ToString('N'))
    try {
        [void][System.IO.Directory]::CreateDirectory($tmp)
        Add-Log ("正在解压 ZIP: " + $zip + "`r`n")
        Expand-ZipToDirectoryLong -ZipPath $zip -Destination $tmp
        $root = Find-SnapshotRoot $tmp
        if (-not $root) {
            [void][System.Windows.Forms.MessageBox]::Show('ZIP 里找不到 manifest.json，不像是有效的 DSH 快照。', 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning)
            return
        }
        [void](Invoke-SnapshotRestoreUi -Root $root -PluginsOnly ([bool]$script:chkPluginsOnly.Checked))
    } catch {
        Add-Log ("解压失败：" + $_.Exception.Message + "`r`n")
        [void][System.Windows.Forms.MessageBox]::Show(("解压 ZIP 失败：" + $_.Exception.Message), 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
    } finally {
        try { Remove-PathLong $tmp } catch { }
        Remove-RunDirIfEmpty $runDir
    }
})

$script:btnPlugins.Add_Click({
    if ($script:busy) { return }
    [void](Invoke-MainWithUi -Arguments @('install-plugins') -NeedClosed)
})

$script:btnStatus.Add_Click({
    if ($script:busy) { return }
    [void](Invoke-MainWithUi -Arguments @('status'))
})

$script:btnOpenExport.Add_Click({
    if ($script:busy) { return }
    Open-ExportFolder
})

$script:btnOpenSessionExport.Add_Click({
    if ($script:busy) { return }
    Open-ExportFolder
})

$script:btnSessionsRefresh.Add_Click({
    if ($script:busy) { return }
    Load-LocalSessionList
})

$script:btnSessionDelete.Add_Click({
    if ($script:busy) { return }
    if ($script:sessionListMode -ne 'local') {
        [void][System.Windows.Forms.MessageBox]::Show('只能删除本机列表中的对话。请先点击「读取本机会话」。', 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
        return
    }
    $ids = @(Get-CheckedSessionIds)
    if ($ids.Count -eq 0) {
        [void][System.Windows.Forms.MessageBox]::Show('请先在本机列表里勾选要删除的对话。', 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
        return
    }
    $msg = "即将永久删除本机勾选的 $($ids.Count) 个对话（其子会话会自动一起删除），并从工作区、归档和置顶列表中移除引用。`n`n删除前会自动备份；共享附件对象不会删除；需要先完全退出 DSH。`n`n确定继续吗？"
    $r = [System.Windows.Forms.MessageBox]::Show($msg, '删除所选本机对话', [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Warning)
    if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    $a = @('delete', '-DshHome', (Get-EffectiveDshHome), '-SessionIds', ($ids -join ','))
    $res = Invoke-MainWithUi -ScriptPath $script:sessionScript -Arguments $a -NeedClosed
    if ($res -and $res.ExitCode -eq 0) {
        [void][System.Windows.Forms.MessageBox]::Show('已删除所选对话。删除前的备份位置已写入运行日志。', 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
        Load-LocalSessionList
    }
})

$script:btnSessionBundleFolder.Add_Click({
    if ($script:busy) { return }
    $p = Select-FolderDialog '选择会话包文件夹（或解压后的文件夹）' (Get-EffectiveExportDir)
    if ($p) { Load-BundleSessionList -BundlePath $p }
})

$script:btnSessionBundleZip.Add_Click({
    if ($script:busy) { return }
    $ofd = New-Object System.Windows.Forms.OpenFileDialog
    $ofd.Title = '选择会话包 ZIP'
    $ofd.Filter = 'ZIP 会话包 (*.zip)|*.zip|所有文件 (*.*)|*.*'
    $init = Get-EffectiveExportDir
    if (Test-Path -LiteralPath $init) { $ofd.InitialDirectory = $init }
    if ($ofd.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return }
    Load-BundleSessionList -BundlePath $ofd.FileName
})

$script:btnSessionExportFolder.Add_Click({
    if ($script:busy) { return }
    $ids = @(Get-CheckedSessionIds)
    if ($ids.Count -eq 0) {
        [void][System.Windows.Forms.MessageBox]::Show('请先在列表中勾选要导出的本机会话。', 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
        return
    }
    $parent = Get-EffectiveExportDir
    if (-not (Test-ExportDirWritable $parent)) {
        [void][System.Windows.Forms.MessageBox]::Show(("无法写入导出文件夹：`n" + $parent + "`n`n请将工具放在可写文件夹中运行。"), 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning)
        return
    }
    $leaf = 'session-package-' + (Get-Date -Format 'yyyyMMdd-HHmmss')
    $outDir = Join-Path $parent $leaf
    $a = @('export', '-DshHome', (Get-EffectiveDshHome), '-SessionIds', ($ids -join ','), '-OutDir', $outDir)
    $res = Invoke-MainWithUi -ScriptPath $script:sessionScript -Arguments $a -NeedClosed
    if ($res -and $res.ExitCode -eq 0) {
        Add-Log ("导出位置: " + $outDir + "`r`n")
        [void][System.Windows.Forms.MessageBox]::Show(("已导出到：`n" + $outDir + "`n`n把这个会话包文件夹复制到另一台电脑，再用「对话导入」导入到任意工作区。"), 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
    }
})

$script:btnSessionExportZip.Add_Click({
    if ($script:busy) { return }
    $ids = @(Get-CheckedSessionIds)
    if ($ids.Count -eq 0) {
        [void][System.Windows.Forms.MessageBox]::Show('请先在列表中勾选要导出的本机会话。', 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
        return
    }
    $parent = Get-EffectiveExportDir
    if (-not (Test-ExportDirWritable $parent)) {
        [void][System.Windows.Forms.MessageBox]::Show(("无法写入导出文件夹：`n" + $parent + "`n`n请将工具放在可写文件夹中运行。"), 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning)
        return
    }
    $zipPath = Join-Path $parent ('session-package-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.zip')
    $outArg = $zipPath.Substring(0, $zipPath.Length - 4)
    $a = @('export', '-DshHome', (Get-EffectiveDshHome), '-SessionIds', ($ids -join ','), '-OutDir', $outArg, '-Zip')
    $res = Invoke-MainWithUi -ScriptPath $script:sessionScript -Arguments $a -NeedClosed
    if ($res -and $res.ExitCode -eq 0) {
        Add-Log ("导出位置: " + $zipPath + "`r`n")
        [void][System.Windows.Forms.MessageBox]::Show(("已导出：`n" + $zipPath + "`n`n复制这个 ZIP 到另一台电脑，再用「对话导入」页的「选择会话包 ZIP」导入。"), 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
    }
})

$btnSessionTargetBrowse.Add_Click({
    $p = Select-FolderDialog '选择目标工作区目录' $script:txtSessionTarget.Text
    if ($p) { $script:txtSessionTarget.Text = $p }
})

$script:btnSessionImport.Add_Click({
    if ($script:busy) { return }
    if ($script:sessionListMode -ne 'bundle' -or -not $script:sessionSourcePath) {
        [void][System.Windows.Forms.MessageBox]::Show('请先选择一个会话包（文件夹或 ZIP），列表里出现包中的对话后，再勾选并导入。', 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
        return
    }
    $ids = @(Get-CheckedSessionIds)
    if ($ids.Count -eq 0) {
        [void][System.Windows.Forms.MessageBox]::Show('请先勾选要导入的对话。', 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
        return
    }
    $target = $script:txtSessionTarget.Text.Trim()
    if (-not $target) {
        $p = Select-FolderDialog '选择目标工作区目录' (Get-EffectiveExportDir)
        if (-not $p) { return }
        $target = $p
        $script:txtSessionTarget.Text = $p
    }
    if (-not (Test-Path -LiteralPath $target -PathType Container)) {
        $r = [System.Windows.Forms.MessageBox]::Show(("目标工作区目录不存在：`n" + $target + "`n`n是否现在创建？"), 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
        if ($r -ne [System.Windows.Forms.DialogResult]::Yes) { return }
        try { New-Item -ItemType Directory -Path $target -Force | Out-Null }
        catch {
            [void][System.Windows.Forms.MessageBox]::Show(('创建工作区目录失败：' + $_.Exception.Message), 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
            return
        }
    }
    $runDir = Get-WritableRunDir
    $idsFile = Join-Path $runDir ('dsh-gui-roots-' + [guid]::NewGuid().ToString('N') + '.txt')
    try {
        [System.IO.File]::WriteAllText($idsFile, (($ids -join "`r`n") + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
        $importMode = if ($script:rbSessionCopy.Checked) { 'Copy' } else { 'Move' }
        $a = @('import', '-DshHome', (Get-EffectiveDshHome), '-BundlePath', $script:sessionSourcePath, '-TargetWorkspace', $target, '-RootIdsFile', $idsFile, '-Mode', $importMode)
        $title = $script:txtSessionTitle.Text.Trim()
        if ($title) { $a += @('-WorkspaceTitle', $title) }
        if ($importMode -eq 'Move' -and $script:chkSessionOverwrite.Checked) { $a += '-Overwrite' }
        $res = Invoke-MainWithUi -ScriptPath $script:sessionScript -Arguments $a -NeedClosed
        if ($res -and $res.ExitCode -eq 0) {
            if ($importMode -eq 'Copy') {
                $doneMsg = "复制完成，已生成新的会话 ID。`n`n原对话保持在本机原工作区不变；启动 DSH 后，在目标工作区（" + $target + "）即可打开新复制的对话继续。`n`n注意：同一段对话请只在一台电脑上继续。"
            } else {
                $doneMsg = "导入（移动）完成。`n`n启动 DSH 后，在目标工作区（" + $target + "）即可打开导入的对话继续。`n`n注意：同一段对话请只在一台电脑上继续。"
            }
            [void][System.Windows.Forms.MessageBox]::Show($doneMsg, 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
            if ($script:sessionSourcePath) {
                Load-BundleSessionList -BundlePath $script:sessionSourcePath
            }
        }
    } catch {
        Add-Log ('导入失败：' + $_.Exception.Message + "`r`n")
        [void][System.Windows.Forms.MessageBox]::Show(('导入失败：' + $_.Exception.Message), 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
    } finally {
        Remove-Item -LiteralPath $idsFile -Force -ErrorAction SilentlyContinue
    }
})

$script:btnSave.Add_Click({
    try {
        $obj = [ordered]@{}
        if ($null -ne $script:cfg) {
            foreach ($p in $script:cfg.PSObject.Properties) { $obj[$p.Name] = $p.Value }
        }
        $pairs = @(
            @('repo', $script:txtRepo.Text.Trim()),
            @('dshHome', $script:txtDshHome.Text.Trim()),
            @('profile', $script:txtProfile.Text.Trim()),
            @('backupDir', $script:txtBackupDir.Text.Trim())
        )
        foreach ($pair in $pairs) {
            $key = $pair[0]
            $val = $pair[1]
            if ([string]::IsNullOrWhiteSpace($val)) {
                if ($obj.Contains($key)) { $obj.Remove($key) }
            } else {
                $obj[$key] = $val
            }
        }
        if ($obj.Contains('exportDir')) { $obj.Remove('exportDir') }
        $obj['autoInstallPlugins'] = [bool]$script:chkAutoInstall.Checked
        $json = $obj | ConvertTo-Json -Depth 10
        [System.IO.File]::WriteAllText($script:configPath, $json, (New-Object System.Text.UTF8Encoding($false)))
        $script:cfg = $json | ConvertFrom-Json
        Update-Summary
        $script:backupLoaded = $false
        if ($null -ne $script:lblBackupInfo) { $script:lblBackupInfo.Text = ('当前备份目录: ' + (Get-EffectiveBackupDir) + '    （备份列表尚未加载，切换到「备份与回滚」或点「刷新列表」）') }
        Add-Log ("设置已保存: " + $script:configPath + "`r`n")
        [void][System.Windows.Forms.MessageBox]::Show('设置已保存。', 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
    } catch {
        [void][System.Windows.Forms.MessageBox]::Show(("保存设置失败：" + $_.Exception.Message), 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
    }
})

$btnBrowseDshHome.Add_Click({
    $p = Select-FolderDialog '选择 DSH_HOME 目录' $script:txtDshHome.Text
    if ($p) { $script:txtDshHome.Text = $p }
})
$btnBrowseRepo.Add_Click({
$p = Select-FolderDialog '选择默认快照目录' $script:txtRepo.Text
    if ($p) { $script:txtRepo.Text = $p }
})
$btnBrowseExport.Add_Click({
    if ($script:busy) { return }
    Open-ExportFolder
})
$btnBrowseBackup.Add_Click({
    $p = Select-FolderDialog '选择还原前的本机备份目录' $script:txtBackupDir.Text
    if ($p) { $script:txtBackupDir.Text = $p }
})

$script:btnCancel.Add_Click({
    if (-not $script:busy) { return }
    if ([string]::IsNullOrEmpty($script:cancelFile)) { return }
    try {
        [System.IO.File]::WriteAllText($script:cancelFile, 'cancel', (New-Object System.Text.UTF8Encoding($false)))
        $script:cancelRequested = $true
        try { $script:btnCancel.Enabled = $false; $script:btnCancel.Text = '正在取消...' } catch { }
        if ($null -ne $script:lblStatus) { $script:lblStatus.Text = '已请求取消，等待脚本在安全点中止...' }
        Add-Log ("已请求取消，等待脚本在安全点中止...`r`n")
    } catch {
        Add-Log ('请求取消失败：' + $_.Exception.Message + "`r`n")
    }
})

$script:txtSessionSearch.Add_TextChanged({
    if ($script:sessionListSuspended) { return }
    Update-SessionListFilter
})

$script:cmbSessionWorkspace.Add_SelectedIndexChanged({
    if ($script:sessionListSuspended) { return }
    Update-SessionListFilter
})

$script:lvSessions.Add_ItemChecked({
    param($sender, $e)
    if ($script:sessionListSuspended) { return }
    if ($null -eq $e -or $null -eq $e.Item -or $null -eq $e.Item.Tag) { return }
    $id = [string]$e.Item.Tag.Id
    if (-not $id) { return }
    if ($e.Item.Checked) { $script:sessionChecked[$id] = $true }
    else { [void]$script:sessionChecked.Remove($id) }
    Update-SessionListInfo
})

$script:btnSessionSelectAll.Add_Click({
    if ($script:busy) { return }
    if ($null -eq $script:lvSessions) { return }
    if ($null -eq $script:sessionChecked) { $script:sessionChecked = @{} }
    $script:sessionListSuspended = $true
    try {
        foreach ($it in $script:lvSessions.Items) {
            if ($null -eq $it.Tag) { continue }
            $id = [string]$it.Tag.Id
            if (-not $id) { continue }
            if (-not $it.Checked) { $it.Checked = $true }
            $script:sessionChecked[$id] = $true
        }
    } finally { $script:sessionListSuspended = $false }
    Update-SessionListInfo
})

$script:btnSessionClearAll.Add_Click({
    if ($script:busy) { return }
    $script:sessionListSuspended = $true
    try {
        if ($null -ne $script:lvSessions) {
            foreach ($it in $script:lvSessions.Items) {
                if ($it.Checked) { $it.Checked = $false }
            }
        }
        $script:sessionChecked = @{}
    } finally { $script:sessionListSuspended = $false }
    Update-SessionListInfo
})

$script:btnBackupRefresh.Add_Click({
    if ($script:busy) { return }
    Load-BackupList
})

$script:btnBackupOpen.Add_Click({
    if ($script:busy) { return }
    $bd = Get-EffectiveBackupDir
    if (-not (Test-Path -LiteralPath $bd -PathType Container)) {
        [void][System.Windows.Forms.MessageBox]::Show(("备份目录不存在：`n" + $bd + "`n`n执行导出、导入、删除或还原后会自动生成备份。"), 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
        return
    }
    if (Open-FolderInExplorer -Path $bd) {
        Add-Log ("已打开备份目录: " + $bd + "`r`n")
    } else {
        Add-Log ("无法调用资源管理器，改为显示备份文件夹内容: " + $bd + "`r`n")
        Show-FolderContentsDialog -Path $bd -Reason $script:folderOpenError
    }
})

$script:btnBackupRestore.Add_Click({
    if ($script:busy) { return }
    $row = Get-SelectedBackupRow
    if ($null -eq $row) {
        [void][System.Windows.Forms.MessageBox]::Show('请先在列表中选择要恢复的备份。列表为空时可点「刷新列表」。', 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
        return
    }
    $backupPath = [string]$row.Path
    if (-not $backupPath -or -not (Test-Path -LiteralPath $backupPath -PathType Container)) {
        [void][System.Windows.Forms.MessageBox]::Show(('所选备份目录不存在：' + $backupPath), 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning)
        return
    }
    $type = ([string]$row.Type).ToLowerInvariant()
    $isFull = ($type -eq 'full')
    $typeLabel = [string]$row.TypeLabel
    if (-not $typeLabel) { $typeLabel = '未知' }
    $homeDir = Get-EffectiveDshHome
    $msg = "即将从所选备份恢复：`n`n类型: $typeLabel`n摘要: $($row.Summary)`n路径: $backupPath`n目标 DSH_HOME: $homeDir`n`n"
    if ($isFull) {
        $msg += "全量备份恢复会用备份内容覆盖当前工作区数据；还原前会自动备份当前本机数据，并先弹出源工作区到目标路径的映射。`n`n"
    } elseif ($type -eq 'import' -or $type -eq 'delete') {
        $msg += "会话类备份（导入前 / 删除前）只回滚会话，不修改工作区文件；还原前会自动备份当前会话。`n`n"
    } else {
        $msg += "无法识别的备份类型，将按会话类备份处理（只回滚会话）。`n`n"
    }
    $msg += "恢复前需要完全退出 DSH。确定继续吗？"
    $r = [System.Windows.Forms.MessageBox]::Show($msg, '确认从备份恢复', [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Warning)
    if ($r -ne [System.Windows.Forms.DialogResult]::Yes) {
        Add-Log "已取消从备份恢复。`r`n"
        return
    }
    $runDir = Get-WritableRunDir
    $mapFile = ''
    try {
        $a = @('restore-backup', '-BackupPath', $backupPath, '-DshHome', $homeDir)
        if ($isFull) {
            $sources = @(Get-FullBackupWorkspaceSources -BackupPath $backupPath)
            $map = [ordered]@{}
            if ($sources.Count -gt 0) {
                $picked = Show-PathMapDialog -Title '全量备份恢复：工作区路径映射' -DshHome $homeDir -Sources $sources
                if ($null -eq $picked) {
                    Add-Log "已取消全量备份恢复（路径映射）。`r`n"
                    return
                }
                $map = $picked.Map
            } else {
                Add-Log "全量备份中没有记录工作区，跳过路径映射。`r`n"
            }
            $mapFile = Join-Path $runDir ('dsh-gui-backup-map-' + [guid]::NewGuid().ToString('N') + '.json')
            if (-not (Write-UiPathMapFile -Map $map -Path $mapFile)) {
                [void][System.Windows.Forms.MessageBox]::Show('无法写入工作区路径映射临时文件，已取消恢复。', 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
                return
            }
            $a += @('-PathMapFile', $mapFile)
        }
        $res = Invoke-MainWithUi -ScriptPath $script:sessionScript -Arguments $a -NeedClosed
        if ($res -and $res.ExitCode -eq 0) {
            Add-Log "备份恢复完成。`r`n"
            Update-UiAfterRestore -RefreshSessions $true
            [void][System.Windows.Forms.MessageBox]::Show(("备份恢复完成。`n`n备份路径：`n" + $backupPath), 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
        } else {
            Add-Log "备份恢复未成功，请查看运行日志。`r`n"
        }
    } catch {
        Add-Log ('备份恢复失败：' + $_.Exception.Message + "`r`n")
        [void][System.Windows.Forms.MessageBox]::Show(('备份恢复失败：' + $_.Exception.Message), 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
    } finally {
        if ($mapFile) { Remove-Item -LiteralPath $mapFile -Force -ErrorAction SilentlyContinue }
        Remove-RunDirIfEmpty $runDir
    }
})

$script:btnBackupCleanup.Add_Click({
    if ($script:busy) { return }
    $homeDir = Get-EffectiveDshHome
    $runDir = Get-WritableRunDir
    $listFile = Join-Path $runDir ('dsh-gui-cleanup-' + [guid]::NewGuid().ToString('N') + '.json')
    try {
        $a = @('cleanup-attachments', '-DshHome', $homeDir, '-ListFile', $listFile)
        $res = Invoke-MainWithUi -ScriptPath $script:sessionScript -Arguments $a -NeedClosed
        $prev = $null
        if ($res -and $res.ExitCode -eq 0 -and (Test-Path -LiteralPath $listFile -PathType Leaf)) {
            try {
                $data = Read-UiJsonFile $listFile
                $okVal = Get-UiJsonValue $data @('ok')
                if ($null -eq $okVal -or [bool]$okVal) { $prev = Get-UiCleanupInfo $data }
            } catch {
                Add-Log ('解析附件清理预览失败：' + $_.Exception.Message + "`r`n")
            }
        }
        if ($null -eq $prev -or $null -eq $prev.Count) {
            Add-Log "未读取到附件清理预览，未执行清理。`r`n"
            return
        }
        if ($prev.Count -le 0) {
            $msg0 = '没有发现未引用的附件，无需清理。'
            if ($null -ne $prev.Bytes -and $prev.Bytes -gt 0) { $msg0 += ('（未引用字节数：' + [string]$prev.Bytes + '）') }
            [void][System.Windows.Forms.MessageBox]::Show($msg0, '清理未引用附件', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
            return
        }
        $detail = '发现未引用附件 ' + [string]$prev.Count + ' 个'
        if ($null -ne $prev.Bytes) { $detail += '，共 ' + (Format-UiSize $prev.Bytes) + '（' + [string]$prev.Bytes + ' 字节）' }
        $detail += "。`n`n"
        $lines = @(Get-UiCleanupSampleLines -Samples $prev.Samples -Max 8)
        if ($lines.Count -gt 0) {
            $detail += ('示例（前 ' + [string]$lines.Count + ' 个）：' + "`n")
            foreach ($ln in $lines) { $detail += ('  ' + [string]$ln + "`n") }
            $detail += "`n"
        }
        $detail += "清理前助手会自动备份被删除的附件；仍被引用的附件不受影响。`n`n确定现在清理吗？"
        $r = [System.Windows.Forms.MessageBox]::Show($detail, '确认清理未引用附件', [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Warning)
        if ($r -ne [System.Windows.Forms.DialogResult]::Yes) {
            Add-Log "已取消清理未引用附件。`r`n"
            return
        }
        Remove-Item -LiteralPath $listFile -Force -ErrorAction SilentlyContinue
        $a2 = @('cleanup-attachments', '-DshHome', $homeDir, '-Apply', '-ListFile', $listFile)
        $res2 = Invoke-MainWithUi -ScriptPath $script:sessionScript -Arguments $a2 -NeedClosed
        if ($res2 -and $res2.ExitCode -eq 0) {
            $applied = $null
            if (Test-Path -LiteralPath $listFile -PathType Leaf) {
                try {
                    $data2 = Read-UiJsonFile $listFile
                    $okVal2 = Get-UiJsonValue $data2 @('ok')
                    if ($null -eq $okVal2 -or [bool]$okVal2) { $applied = Get-UiCleanupInfo $data2 }
                } catch { }
            }
            $done = '未引用附件清理完成。'
            if ($null -ne $applied) {
                $removedCount = Get-UiJsonValue $data2 @('removedCount')
                $removedBytes = Get-UiJsonValue $data2 @('removedBytes')
                if ($null -ne $removedCount) { $done += "`n已删除: $removedCount 个文件" }
                if ($null -ne $removedBytes) { $done += '，' + (Format-UiSize $removedBytes) }
                if ($applied.BackupDir) { $done += "`n`n清理前备份位置：`n" + $applied.BackupDir }
            }
            Add-Log ($done + "`r`n")
            try { Load-BackupList -Auto } catch { }
            [void][System.Windows.Forms.MessageBox]::Show($done, '清理未引用附件', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
        } else {
            Add-Log "清理未引用附件未成功，请查看运行日志。`r`n"
        }
    } catch {
        Add-Log ('清理未引用附件失败：' + $_.Exception.Message + "`r`n")
        [void][System.Windows.Forms.MessageBox]::Show(('清理未引用附件失败：' + $_.Exception.Message), 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
    } finally {
        Remove-Item -LiteralPath $listFile -Force -ErrorAction SilentlyContinue
        Remove-RunDirIfEmpty $runDir
    }
})

$form.Add_FormClosing({
    param($sender, $e)
    if ($script:busy) { $e.Cancel = $true }
})

$tabs.Add_SelectedIndexChanged({
    Update-Summary
    try {
        if ($tabs.SelectedTab -eq $tabExport) {
            Move-SessionPanelToTab $tabExport 140
            if (-not $script:busy -and $script:sessionListMode -ne 'local') {
                Load-LocalSessionList
            }
        } elseif ($tabs.SelectedTab -eq $tabImport) {
            Move-SessionPanelToTab $tabImport 114
            if (-not $script:busy -and $script:sessionListMode -ne 'bundle') {
                Clear-SessionListForBundle
            }
        }
        if ($tabs.SelectedTab -eq $tabBackups -and (-not $script:backupLoaded) -and (-not $script:backupsLoading) -and (-not $script:busy)) {
            Load-BackupList -Auto
        }
    } catch { }
})

$form.Add_Shown({
    Update-Summary
    Add-Log "DSH 搬家工具已启动。`r`n"
    Add-Log "操作前请完全退出 DSH；同一时间只在一台电脑上使用。`r`n"
Add-Log "导出/还原不会修改此工具脚本所在的文件夹，除非该文件夹本身是快照并被选择为输出或还原对象。`r`n"
})

Update-Summary

if ($SmokeTest) {
    $res = Invoke-MainProcess -Arguments @('status')
    Write-Output ("SMOKE exit={0} outLen={1} errLen={2}" -f $res.ExitCode, $res.Output.Length, $res.Error.Length)
    $json = Join-Path (Get-WritableRunDir) ('dsh-smoke-sessions-' + [guid]::NewGuid().ToString('N') + '.json')
    $sres = Invoke-MainProcess -ScriptPath $script:sessionScript -Arguments @('list', '-DshHome', (Get-EffectiveDshHome), '-ListFile', $json)
    $count = -1
    try {
        if (Test-Path -LiteralPath $json -PathType Leaf) {
            $data = Read-UiJsonFile $json
            Set-SessionListItems -Sessions $data.sessions -Mode 'local' -SourcePath ''
            $count = $script:lvSessions.Items.Count
        }
    } catch {
        Write-Output ("SMOKE session list error: " + $_.Exception.Message)
    } finally {
        Remove-Item -LiteralPath $json -Force -ErrorAction SilentlyContinue
    }
    Write-Output ("SMOKE sessions exit={0} count={1}" -f $sres.ExitCode, $count)
    $filterOk = $false
    try {
        $script:txtSessionSearch.Text = '__dsh_smoke_no_such_session_keyword__'
        $zero = ($script:lvSessions.Items.Count -eq 0)
        $script:txtSessionSearch.Text = ''
        $restoredCount = ($script:lvSessions.Items.Count -eq $count)
        $filterOk = ($zero -and $restoredCount)
        Write-Output ("SMOKE filter zero={0} restored={1}" -f $zero, $restoredCount)
    } catch {
        Write-Output ("SMOKE filter error: " + $_.Exception.Message)
    }
    $bcount = -1
    $bcode = -1
    $blist = Join-Path (Get-WritableRunDir) ('dsh-smoke-backups-' + [guid]::NewGuid().ToString('N') + '.json')
    $bdSmoke = Get-EffectiveBackupDir
    if (-not (Test-Path -LiteralPath $bdSmoke -PathType Container)) {
        Set-BackupListItems -Entries @() -BackupDir $bdSmoke
        $bcode = 0
        $bcount = $script:lvBackups.Items.Count
        Write-Output ("SMOKE backups skipped (dir missing): {0}" -f $bdSmoke)
    } else {
        try {
            $bres = Invoke-MainProcess -ScriptPath $script:sessionScript -Arguments @('list-backups', '-BackupDir', $bdSmoke, '-DshHome', (Get-EffectiveDshHome), '-ListFile', $blist)
            if ($null -ne $bres) { $bcode = $bres.ExitCode }
            if ($bcode -eq 0 -and (Test-Path -LiteralPath $blist -PathType Leaf)) {
                $bdata = Read-UiJsonFile $blist
                $bentries = @()
                $ev = Get-UiJsonValue $bdata @('entries')
                if ($null -ne $ev) { $bentries = @($ev) }
                $bdUsed = [string](Get-UiJsonValue $bdata @('backupDir'))
                Set-BackupListItems -Entries $bentries -BackupDir $bdUsed
                $bcount = $script:lvBackups.Items.Count
            }
        } catch {
            Write-Output ("SMOKE backups error: " + $_.Exception.Message)
        } finally {
            Remove-Item -LiteralPath $blist -Force -ErrorAction SilentlyContinue
        }
        Write-Output ("SMOKE backups exit={0} count={1}" -f $bcode, $bcount)
    }
    $form.Dispose()
    if ($res.ExitCode -eq 0 -and $sres.ExitCode -eq 0 -and $count -ge 0) { exit 0 } else { exit 1 }
}

[void][System.Windows.Forms.Application]::Run($form)
