param([switch]$SmokeTest)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.IO.Compression.FileSystem
[System.Windows.Forms.Application]::EnableVisualStyles()

$script:scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$script:mainScript = Join-Path $script:scriptDir 'dsh-git-backup.ps1'
$script:configPath = Join-Path $script:scriptDir 'dsh-backup.config.json'
$script:cfg = $null
$script:busy = $false
$script:actionButtons = @()
$script:txtLog = $null
$script:lblStatus = $null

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

function Get-EffectiveExportDir {
    $v = [string](Get-CfgValue 'exportDir' '')
    if (-not [string]::IsNullOrWhiteSpace($v)) { return $v }
    if (Test-Path -LiteralPath 'D:\') { return 'D:\dsh-snapshot' }
    return (Join-Path $env:USERPROFILE 'dsh-snapshot')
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

function Invoke-MainProcess {
    param([string[]]$Arguments)
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
    $runDir = Get-WritableRunDir
    $base = Join-Path $runDir ('dsh-gui-' + $stamp)
    $wrap = $base + '.ps1'
    $outFile = $base + '.out'
    $errFile = $base + '.err'
    $exitFile = $base + '.code'
    $parts = @()
    foreach ($a in $Arguments) {
        $s = [string]$a
        if ($s -match '^-[A-Za-z][A-Za-z0-9]*$') {
            $parts += $s
        } else {
            $parts += ("'" + $s.Replace("'", "''") + "'")
        }
    }
    $mainQuoted = $script:mainScript.Replace("'", "''")
    $exitQuoted = $exitFile.Replace("'", "''")
    $code = "`$ErrorActionPreference = 'Stop'`r`n" +
        "`$code = 0`r`n" +
        "try {`r`n" +
        "    & '" + $mainQuoted + "' " + ($parts -join ' ') + "`r`n" +
        "} catch {`r`n" +
        "    [Console]::Error.WriteLine(`$_.Exception.Message)`r`n" +
        "    `$code = 1`r`n" +
        "}`r`n" +
        "[System.IO.File]::WriteAllText('" + $exitQuoted + "', [string]`$code)`r`n" +
        "exit `$code"
    [System.IO.File]::WriteAllText($wrap, $code, (New-Object System.Text.UTF8Encoding($true)))
    $ps = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $ps)) { $ps = 'powershell.exe' }
    $argLine = '-NoProfile -ExecutionPolicy Bypass -File "' + $wrap + '"'
    $p = Start-Process -FilePath $ps -ArgumentList $argLine -PassThru -WindowStyle Hidden -RedirectStandardOutput $outFile -RedirectStandardError $errFile
    $outAll = ''
    $errAll = ''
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
    $codeValue = 1
    if (Test-Path -LiteralPath $exitFile) {
        try {
            $codeText = [System.IO.File]::ReadAllText($exitFile).Trim()
            if ($codeText -match '^\d+$') { $codeValue = [int]$codeText }
        } catch { $codeValue = 1 }
    }
    foreach ($f in @($wrap, $outFile, $errFile, $exitFile)) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
    Remove-RunDirIfEmpty $runDir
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
    if ($null -ne $script:lblStatus) {
        if ($Busy) { $script:lblStatus.Text = '正在处理，请稍候...' } else { $script:lblStatus.Text = '就绪' }
    }
    [System.Windows.Forms.Application]::DoEvents()
}

function Invoke-MainWithUi {
    param([string[]]$Arguments, [switch]$NeedClosed, [switch]$VersionFallback)
    if ($script:busy) { return $null }
    if ($NeedClosed) {
        Set-Busy $true
        if (-not (Wait-DshClosedGui)) {
            Set-Busy $false
            Add-Log ("已取消。`r`n")
            return $null
        }
    }
    if (-not (Test-Path -LiteralPath $script:mainScript -PathType Leaf)) {
        Set-Busy $false
        [void][System.Windows.Forms.MessageBox]::Show('找不到 dsh-git-backup.ps1，请确保它和本程序在同一文件夹。', 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
        return $null
    }
    Add-Log ("`r`n> " + ($Arguments -join ' ') + "`r`n")
    Set-Busy $true
    try {
        $res = Invoke-MainProcess -Arguments $Arguments
    } catch {
        Set-Busy $false
        Add-Log ("错误：" + $_.Exception.Message + "`r`n")
        [void][System.Windows.Forms.MessageBox]::Show(("无法运行主脚本：" + $_.Exception.Message), 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
        return $null
    }
    Set-Busy $false
    $all = [string]$res.Output + "`n" + [string]$res.Error
    if ($VersionFallback -and $res.ExitCode -ne 0 -and ($all -match 'DSH version mismatch')) {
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
                $res = Invoke-MainProcess -Arguments $args2
            } catch {
                Set-Busy $false
                Add-Log ("错误：" + $_.Exception.Message + "`r`n")
                return $null
            }
            Set-Busy $false
        } else {
            Add-Log ("已取消强制还原。`r`n")
            return $res
        }
    }
    if ($res.ExitCode -eq 0) {
        if ($null -ne $script:lblStatus) { $script:lblStatus.Text = '完成' }
    } else {
        if ($null -ne $script:lblStatus) { $script:lblStatus.Text = '失败（详情见日志）' }
        [void][System.Windows.Forms.MessageBox]::Show(("操作失败，退出码 {0}。`n请查看下方日志。" -f $res.ExitCode), 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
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

function Start-GitHubDesktopGui {
    $candidates = @(
        (Join-Path $env:LOCALAPPDATA 'GitHubDesktop\GitHubDesktop.exe'),
        (Join-Path $env:ProgramFiles 'GitHub Desktop\GitHubDesktop.exe')
    )
    foreach ($p in $candidates) {
        if ($p -and (Test-Path -LiteralPath $p -PathType Leaf)) {
            try { Start-Process -FilePath $p | Out-Null; return $true } catch { }
        }
    }
    return $false
}

function New-Label {
    param([string]$Text, [int]$X, [int]$Y, [int]$W, [int]$H = 22)
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $Text
    $l.Location = New-Object System.Drawing.Point -ArgumentList @($X, $Y)
    $l.Size = New-Object System.Drawing.Size -ArgumentList @($W, $H)
    return $l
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

$form = New-Object System.Windows.Forms.Form
$form.Text = 'DSH 搬家工具'
$form.ClientSize = New-Object System.Drawing.Size -ArgumentList @(1000, 790)
$form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
$form.MinimumSize = New-Object System.Drawing.Size -ArgumentList @(860, 640)
$form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
$form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::Font

$tabs = New-Object System.Windows.Forms.TabControl
$tabs.Location = New-Object System.Drawing.Point -ArgumentList @(12, 12)
$tabs.Size = New-Object System.Drawing.Size -ArgumentList @(976, 494)
$tabs.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Left -bor [System.Windows.Forms.AnchorStyles]::Right
$form.Controls.Add($tabs)

$tabOps = New-Object System.Windows.Forms.TabPage
$tabOps.Text = '数据迁移'
$tabOps.AutoScroll = $true
$tabs.TabPages.Add($tabOps)

$script:lblDshHome = New-Label 'DSH_HOME:' 16 8 920
$script:lblProfile = New-Label 'Profile:' 16 30 920
$script:lblRepo = New-Label '快照/仓库目录:' 16 52 920
$script:lblExport = New-Label '默认导出目录:' 16 74 920
$tabOps.Controls.Add($script:lblDshHome)
$tabOps.Controls.Add($script:lblProfile)
$tabOps.Controls.Add($script:lblRepo)
$tabOps.Controls.Add($script:lblExport)

$grpExport = New-GroupBox '导出快照' 12 100 946 148
$tabOps.Controls.Add($grpExport)
$script:btnExportFolder = New-Button '导出到文件夹' 20 28 280 40
$script:btnExportZip = New-Button '导出 ZIP（自动清理临时快照）' 320 28 330 40
$script:chkPlugins = New-Object System.Windows.Forms.CheckBox
$script:chkPlugins.Text = '迁移插件配置和插件数据（不含 node_modules；目标电脑安装插件）'
$script:chkPlugins.Location = New-Object System.Drawing.Point -ArgumentList @(20, 74)
$script:chkPlugins.Size = New-Object System.Drawing.Size -ArgumentList @(880, 22)
$script:chkPlugins.Checked = $true
$script:chkKeepFolder = New-Object System.Windows.Forms.CheckBox
$script:chkKeepFolder.Text = 'ZIP 导出后保留临时快照文件夹'
$script:chkKeepFolder.Location = New-Object System.Drawing.Point -ArgumentList @(20, 97)
$script:chkKeepFolder.Size = New-Object System.Drawing.Size -ArgumentList @(880, 22)
$script:chkKeepFolder.Checked = $false
$script:chkPluginsOnly = New-Object System.Windows.Forms.CheckBox
$script:chkPluginsOnly.Text = '仅插件模式（只备份/还原插件配置和插件数据；不含会话、自动化、工作区和技能）'
$script:chkPluginsOnly.Location = New-Object System.Drawing.Point -ArgumentList @(20, 120)
$script:chkPluginsOnly.Size = New-Object System.Drawing.Size -ArgumentList @(880, 22)
$script:chkPluginsOnly.Checked = $false
$grpExport.Controls.Add($script:btnExportFolder)
$grpExport.Controls.Add($script:btnExportZip)
$grpExport.Controls.Add($script:chkPlugins)
$grpExport.Controls.Add($script:chkKeepFolder)
$grpExport.Controls.Add($script:chkPluginsOnly)

$grpRestore = New-GroupBox '还原快照' 12 252 946 118
$tabOps.Controls.Add($grpRestore)
$script:btnRestoreFolder = New-Button '从快照文件夹还原...' 20 30 280 40
$script:btnRestoreZip = New-Button '从 ZIP 还原...' 320 30 280 40
$lblRestoreHint = New-Label '还原前会自动备份本机 DSH 数据；还原需要先完全退出 DSH。' 20 78 900 22
$grpRestore.Controls.Add($script:btnRestoreFolder)
$grpRestore.Controls.Add($script:btnRestoreZip)
$grpRestore.Controls.Add($lblRestoreHint)

$grpMaint = New-GroupBox '维护与高级操作' 12 376 946 114
$tabOps.Controls.Add($grpMaint)
$script:btnPlugins = New-Button '安装 / 检查插件' 20 28 210 40
$script:btnStatus = New-Button '查看状态 / 环境诊断' 240 28 210 40
$script:btnGitPack = New-Button 'GitHub 仓库打包（本地提交）' 460 28 220 40
$script:btnGitRestore = New-Button '从 GitHub 仓库还原' 690 28 210 40
$grpMaint.Controls.Add($script:btnPlugins)
$grpMaint.Controls.Add($script:btnStatus)
$grpMaint.Controls.Add($script:btnGitPack)
$grpMaint.Controls.Add($script:btnGitRestore)

$tabSettings = New-Object System.Windows.Forms.TabPage
$tabSettings.Text = '路径与设置'
$tabSettings.AutoScroll = $true
$tabs.TabPages.Add($tabSettings)

$lblPathHint = New-Label '留空表示使用默认值（环境变量 / 安装时默认路径）。保存后立即生效。' 18 12 920
$tabSettings.Controls.Add($lblPathHint)

$tabSettings.Controls.Add((New-Label 'DSH_HOME 目录:' 20 50 170))
$script:txtDshHome = New-Object System.Windows.Forms.TextBox
$script:txtDshHome.Location = New-Object System.Drawing.Point -ArgumentList @(195, 48)
$script:txtDshHome.Size = New-Object System.Drawing.Size -ArgumentList @(600, 24)
$tabSettings.Controls.Add($script:txtDshHome)
$btnBrowseDshHome = New-Button '浏览...' 805 46 90 28
$tabSettings.Controls.Add($btnBrowseDshHome)

$tabSettings.Controls.Add((New-Label 'Profile（通常留空=desktop）:' 20 90 170))
$script:txtProfile = New-Object System.Windows.Forms.TextBox
$script:txtProfile.Location = New-Object System.Drawing.Point -ArgumentList @(195, 88)
$script:txtProfile.Size = New-Object System.Drawing.Size -ArgumentList @(600, 24)
$tabSettings.Controls.Add($script:txtProfile)

$tabSettings.Controls.Add((New-Label '快照 / 仓库默认目录:' 20 130 170))
$script:txtRepo = New-Object System.Windows.Forms.TextBox
$script:txtRepo.Location = New-Object System.Drawing.Point -ArgumentList @(195, 128)
$script:txtRepo.Size = New-Object System.Drawing.Size -ArgumentList @(600, 24)
$tabSettings.Controls.Add($script:txtRepo)
$btnBrowseRepo = New-Button '浏览...' 805 126 90 28
$tabSettings.Controls.Add($btnBrowseRepo)

$tabSettings.Controls.Add((New-Label '默认导出目录:' 20 170 170))
$script:txtExportDir = New-Object System.Windows.Forms.TextBox
$script:txtExportDir.Location = New-Object System.Drawing.Point -ArgumentList @(195, 168)
$script:txtExportDir.Size = New-Object System.Drawing.Size -ArgumentList @(600, 24)
$tabSettings.Controls.Add($script:txtExportDir)
$btnBrowseExport = New-Button '浏览...' 805 166 90 28
$tabSettings.Controls.Add($btnBrowseExport)

$tabSettings.Controls.Add((New-Label '还原前本机备份目录:' 20 210 170))
$script:txtBackupDir = New-Object System.Windows.Forms.TextBox
$script:txtBackupDir.Location = New-Object System.Drawing.Point -ArgumentList @(195, 208)
$script:txtBackupDir.Size = New-Object System.Drawing.Size -ArgumentList @(600, 24)
$tabSettings.Controls.Add($script:txtBackupDir)
$btnBrowseBackup = New-Button '浏览...' 805 206 90 28
$tabSettings.Controls.Add($btnBrowseBackup)

$script:txtDshHome.Text = [string](Get-CfgValue 'dshHome' '')
$script:txtProfile.Text = [string](Get-CfgValue 'profile' '')
$script:txtRepo.Text = [string](Get-CfgValue 'repo' '')
$script:txtExportDir.Text = [string](Get-CfgValue 'exportDir' '')
$script:txtBackupDir.Text = [string](Get-CfgValue 'backupDir' '')

$script:chkAutoInstall = New-Object System.Windows.Forms.CheckBox
$script:chkAutoInstall.Text = '还原后自动尝试安装插件（CI=true；失败不阻断，稍后可在 DSH 里安装）'
$script:chkAutoInstall.Location = New-Object System.Drawing.Point -ArgumentList @(195, 244)
$script:chkAutoInstall.Size = New-Object System.Drawing.Size -ArgumentList @(700, 24)
$script:chkAutoInstall.Checked = [bool](Get-CfgValue 'autoInstallPlugins' $true)
$tabSettings.Controls.Add($script:chkAutoInstall)

$script:btnSave = New-Button '保存设置' 195 282 160 38
$tabSettings.Controls.Add($script:btnSave)
$lblConfigPath = New-Label ('配置文件: ' + $script:configPath) 20 338 920 22
$tabSettings.Controls.Add($lblConfigPath)
$lblAdvanced = New-Label '提示：branch、remoteUrl、workspacePathMap 等高级配置可直接编辑配置文件。' 20 366 920 22
$tabSettings.Controls.Add($lblAdvanced)

$grpLog = New-GroupBox '运行日志' 12 516 976 232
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

$script:lblStatus = New-Label '就绪' 16 757 960
$script:lblStatus.Anchor = [System.Windows.Forms.AnchorStyles]::Bottom -bor [System.Windows.Forms.AnchorStyles]::Left -bor [System.Windows.Forms.AnchorStyles]::Right
$form.Controls.Add($script:lblStatus)

function Update-Summary {
    $script:lblDshHome.Text = 'DSH_HOME: ' + (Get-EffectiveDshHome)
    $script:lblProfile.Text = 'Profile: ' + (Get-EffectiveProfile)
    $script:lblRepo.Text = '快照/仓库目录: ' + (Get-EffectiveRepo)
    $script:lblExport.Text = '默认导出目录: ' + (Get-EffectiveExportDir)
}

$script:actionButtons = @(
    $script:btnExportFolder, $script:btnExportZip,
    $script:btnRestoreFolder, $script:btnRestoreZip,
    $script:btnPlugins, $script:btnStatus,
    $script:btnGitPack, $script:btnGitRestore, $script:btnSave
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
    $a = @('export', '-OutDir', (Get-EffectiveExportDir))
    if ($script:chkPluginsOnly.Checked) { $a += '-PluginsOnly' }
    elseif (-not $script:chkPlugins.Checked) { $a += '-SkipPlugins' }
    [void](Invoke-MainWithUi -Arguments $a -NeedClosed)
})

$script:btnExportZip.Add_Click({
    if ($script:busy) { return }
    $a = @('export', '-OutDir', (Get-EffectiveExportDir), '-Zip')
    if ($script:chkPluginsOnly.Checked) { $a += '-PluginsOnly' }
    elseif (-not $script:chkPlugins.Checked) { $a += '-SkipPlugins' }
    if ($script:chkKeepFolder.Checked) { $a += '-KeepFolder' }
    [void](Invoke-MainWithUi -Arguments $a -NeedClosed)
})

$script:btnRestoreFolder.Add_Click({
    if ($script:busy) { return }
    $initial = Get-EffectiveRepo
    if (-not (Test-Path -LiteralPath (Join-Path $initial 'manifest.json'))) { $initial = Get-EffectiveExportDir }
    $picked = Select-FolderDialog '选择 DSH 快照文件夹（里面应有 manifest.json）' $initial
    if (-not $picked) { return }
    $root = Find-SnapshotRoot $picked
    if (-not $root) {
        [void][System.Windows.Forms.MessageBox]::Show('所选文件夹里找不到 manifest.json，不像是 DSH 快照。', 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning)
        return
    }
    $a = @('restore', '-Repo', $root)
    if ($script:chkPluginsOnly.Checked) { $a += '-PluginsOnly' }
    [void](Invoke-MainWithUi -Arguments $a -NeedClosed -VersionFallback)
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
        [System.IO.Compression.ZipFile]::ExtractToDirectory($zip, $tmp)
        $root = Find-SnapshotRoot $tmp
        if (-not $root) {
            [void][System.Windows.Forms.MessageBox]::Show('ZIP 里找不到 manifest.json，不像是有效的 DSH 快照。', 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning)
            return
        }
        $a = @('restore', '-Repo', $root)
        if ($script:chkPluginsOnly.Checked) { $a += '-PluginsOnly' }
        [void](Invoke-MainWithUi -Arguments $a -NeedClosed -VersionFallback)
    } catch {
        Add-Log ("解压失败：" + $_.Exception.Message + "`r`n")
        [void][System.Windows.Forms.MessageBox]::Show(("解压 ZIP 失败：" + $_.Exception.Message), 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
    } finally {
        try { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue } catch { }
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

$script:btnGitPack.Add_Click({
    if ($script:busy) { return }
    $repo = Get-EffectiveRepo
    $a = @('push', '-Repo', $repo, '-NoPush')
    if ($script:chkPluginsOnly.Checked) { $a += '-PluginsOnly' }
    elseif (-not $script:chkPlugins.Checked) { $a += '-SkipPlugins' }
    $res = Invoke-MainWithUi -Arguments $a -NeedClosed
    if ($res -and $res.ExitCode -eq 0) {
        $started = Start-GitHubDesktopGui
        $msg = "本地提交完成。`n`n请打开 GitHub Desktop，选中该仓库后点击 Push origin 上传。`n仓库: $repo"
        if ($started) { $msg += "`n`n已尝试打开 GitHub Desktop。" }
        [void][System.Windows.Forms.MessageBox]::Show($msg, 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
    }
})

$script:btnGitRestore.Add_Click({
    if ($script:busy) { return }
    $repo = Get-EffectiveRepo
    $r = [System.Windows.Forms.MessageBox]::Show("还原前请先在 GitHub Desktop 中 Pull origin 拉取最新快照。`n`n拉取完成后点击「确定」继续还原；点击「取消」中止。", 'DSH 搬家工具', [System.Windows.Forms.MessageBoxButtons]::OKCancel, [System.Windows.Forms.MessageBoxIcon]::Information)
    if ($r -ne [System.Windows.Forms.DialogResult]::OK) { return }
    $a = @('restore', '-Repo', $repo)
    if ($script:chkPluginsOnly.Checked) { $a += '-PluginsOnly' }
    [void](Invoke-MainWithUi -Arguments $a -NeedClosed -VersionFallback)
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
            @('exportDir', $script:txtExportDir.Text.Trim()),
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
        $obj['autoInstallPlugins'] = [bool]$script:chkAutoInstall.Checked
        $json = $obj | ConvertTo-Json -Depth 10
        [System.IO.File]::WriteAllText($script:configPath, $json, (New-Object System.Text.UTF8Encoding($false)))
        $script:cfg = $json | ConvertFrom-Json
        Update-Summary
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
    $p = Select-FolderDialog '选择快照或 GitHub 仓库目录' $script:txtRepo.Text
    if ($p) { $script:txtRepo.Text = $p }
})
$btnBrowseExport.Add_Click({
    $p = Select-FolderDialog '选择默认导出目录' $script:txtExportDir.Text
    if ($p) { $script:txtExportDir.Text = $p }
})
$btnBrowseBackup.Add_Click({
    $p = Select-FolderDialog '选择还原前的本机备份目录' $script:txtBackupDir.Text
    if ($p) { $script:txtBackupDir.Text = $p }
})

$form.Add_FormClosing({
    param($sender, $e)
    if ($script:busy) { $e.Cancel = $true }
})

$tabs.Add_SelectedIndexChanged({ Update-Summary })

$form.Add_Shown({
    Update-Summary
    Add-Log "DSH 搬家工具已启动。`r`n"
    Add-Log "操作前请完全退出 DSH；同一时间只在一台电脑上使用。`r`n"
    Add-Log "导出/还原不会修改此工具脚本所在的文件夹，除非该文件夹本身是快照/仓库并被选择为输出或还原对象。`r`n"
})

Update-Summary

if ($SmokeTest) {
    $res = Invoke-MainProcess -Arguments @('status')
    Write-Output ("SMOKE exit={0} outLen={1} errLen={2}" -f $res.ExitCode, $res.Output.Length, $res.Error.Length)
    $form.Dispose()
    if ($res.ExitCode -eq 0) { exit 0 } else { exit 1 }
}

[void][System.Windows.Forms.Application]::Run($form)
