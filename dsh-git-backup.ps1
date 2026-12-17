#requires -Version 5.1
<#
.SYNOPSIS
  GitHub private-repo snapshot / restore for DeepSeek Harness (DSH).

.DESCRIPTION
  Snapshots selected DSH_HOME data (sessions, memory, skills, config, storages,
  automation tasks, plugin data, ...) and all registered workspaces (project
  files) while preserving the original absolute paths.

  The snapshot folder is the core transport. It can be moved manually
  (ZIP / QQ / cloud drive / USB), or stored in a private Git repository.

  On a fresh PC with the same DSH version:
    1) clone the private repo
    2) quit DSH
    3) run:  .\dsh-git-backup.ps1 restore
    4) plugins are auto-installed when possible; retry later with: install-plugins

  On the PC where you just finished working:
    .\dsh-git-backup.ps1 push

  Actions:
    init            initialize the repo / set remote origin
    push            snapshot local DSH + workspaces, commit, push
    export          write a snapshot folder without Git (optional -Zip)
    check           compare repo snapshot with local data (read-only)
    preview-restore show what restore would create/overwrite/delete (read-only)
    restore         backup local and apply the snapshot
    restore-backup  restore a full local backup folder (for rollback)
    status          show repo / snapshot / local state
    install-plugins install profile plugins from the restored lockfile

  Notes:
    - Credentials (.credentials.yaml etc.), cache/logs/telemetry, runtimes,
      node_modules, ds-harness-remote, dsh-im-connect, skills-management and
      dsh-market caches are NOT stored in the snapshot.
    - Plugin programs (node_modules) are never copied. Plugin manifests,
      configuration and plugin data are copied; the target installs/recreates
      plugin programs from the DSH plugin market or install-plugins action.
    - Paths must match on both PCs (DSH_HOME and workspace absolute paths),
      or set workspacePathMap in dsh-backup.config.json.
    - DSH must be fully closed before push/restore.

.PARAMETER Action
  init | push | export | check | preview-restore | restore | restore-backup | status | install-plugins

.PARAMETER Repo
  Path to the local Git repository. Defaults to config "repo", then the
  directory containing this script. For restore/check/status it can also be
  an extracted snapshot folder (no Git required).

.PARAMETER OutDir
  Only for export: destination snapshot folder. It must be empty, or contain
  an existing DSH snapshot (manifest.json) to refresh. The folder must not
  overlap DSH_HOME or contain a workspace.

.PARAMETER PathMapFile
  JSON file containing a flat object mapping source workspace paths to target
  workspace paths, e.g. {"D:\\old-ws":"E:\\new-ws"}. Used by restore,
  preview-restore and restore-backup. It also rewrites workspace.json and
  session header cwd values so sessions follow the moved workspace.

.PARAMETER PreviewFile
  With preview-restore: write the preview result JSON to this path.

.PARAMETER BackupPath
  With restore-backup: path to a full backup folder (contains dsh-home and/or
  workspaces). Used for one-click rollback from the backup manager.

.PARAMETER Zip
  With export: create <OutDir>.zip next to the snapshot folder. The ZIP has
  a single top-level folder named after OutDir. By default the snapshot
  folder is removed after the ZIP is created successfully.

.PARAMETER KeepFolder
  With export -Zip: keep the snapshot folder after creating the ZIP.

.PARAMETER SkipPlugins
  With export/push: exclude plugin data and the DSH profile/plugin config.
  Restore then keeps the target PC's existing profile and plugin data and
  does not auto-install plugins.

.PARAMETER PluginsOnly
  With export/push: snapshot only the DSH profile config and plugin data
  (never node_modules, sessions, storages, attachments, skills or
  workspaces). With restore: restore only the profile config and plugin
  data; sessions, automations, skills, attachments and workspaces on this
  PC are left untouched. This mode can also be used with a full snapshot,
  in which case only its profile and plugin data are restored.

.PARAMETER SkipPluginInstall
  With restore: do not try to auto-install plugins after restoring files.

.PARAMETER DshHome
  DSH_HOME path. Defaults to config "dshHome", then $env:DSH_HOME,
  then %USERPROFILE%\.dsh.

.PARAMETER RemoteUrl
  Only for init: private GitHub repository URL, e.g.
  https://github.com/you/dsh-soul.git

.PARAMETER Branch
  Branch name. Defaults to config "branch", then "main".

.PARAMETER Profile
  DSH profile name. Defaults to config "profile", then $env:DSH_PROFILE,
  then "desktop".

.PARAMETER BackupDir
  Where restore stores pre-restore backups. Defaults to
  %LOCALAPPDATA%\dsh-git-backup\backups.

.PARAMETER Pull
  With check/restore: run "git pull --ff-only origin <branch>" first.

.PARAMETER AllowRunning
  Skip the "DSH is still running" safety check (for tests / advanced use).

.PARAMETER AllowSecrets
  Commit even if the secret scanner reports possible secrets.

.PARAMETER NoBackup
  Skip the pre-restore local backup.

.PARAMETER Force
  With restore: proceed even if the local DSH version differs from manifest.
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0, Mandatory = $true)]
    [ValidateSet('init', 'push', 'export', 'check', 'preview-restore', 'restore', 'restore-backup', 'status', 'install-plugins')]
    [string]$Action,

    [string]$Repo,
    [string]$OutDir,
    [string]$DshHome,
    [string]$RemoteUrl,
    [string]$Branch,
    [string]$Profile,
    [string]$BackupDir,
    [string]$Message,
    [string]$PathMapFile,
    [string]$PreviewFile,
    [string]$BackupPath,
    [switch]$Pull,
    [switch]$AllowRunning,
    [switch]$AllowSecrets,
    [switch]$NoBackup,
    [switch]$Force,
    [switch]$NoPush,
    [switch]$Zip,
    [switch]$KeepFolder,
    [switch]$SkipPlugins,
    [switch]$PluginsOnly,
    [switch]$SkipPluginInstall
)

$ErrorActionPreference = 'Stop'
$scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }

# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------
$configPath = Join-Path $scriptDir 'dsh-backup.config.json'
$config = $null
if (Test-Path -LiteralPath $configPath -PathType Leaf) {
    try { $config = Get-Content -Raw -Encoding UTF8 -LiteralPath $configPath | ConvertFrom-Json }
    catch { throw ("Invalid config file {0}: {1}" -f $configPath, $_.Exception.Message) }
}

function Get-ConfigValue {
    param([string]$Name, $Default = $null)
    if ($null -ne $config -and $null -ne $config.PSObject.Properties[$Name]) {
        $v = $config.$Name
        if ($null -ne $v) { return $v }
    }
    return $Default
}

if (-not $Repo) { $Repo = [string](Get-ConfigValue -Name 'repo' -Default '') }
if (-not $Repo) { $Repo = $scriptDir }
$Repo = [IO.Path]::GetFullPath($Repo).TrimEnd('\')

if (-not $DshHome) { $DshHome = [string](Get-ConfigValue -Name 'dshHome' -Default '') }
if (-not $DshHome) { $DshHome = $env:DSH_HOME }
if (-not $DshHome) { $DshHome = Join-Path $env:USERPROFILE '.dsh' }
$DshHome = [IO.Path]::GetFullPath($DshHome).TrimEnd('\')

if (-not $Branch) { $Branch = [string](Get-ConfigValue -Name 'branch' -Default '') }
if (-not $Branch) { $Branch = 'main' }

if (-not $RemoteUrl) { $RemoteUrl = [string](Get-ConfigValue -Name 'remoteUrl' -Default '') }

if (-not $Profile) { $Profile = [string](Get-ConfigValue -Name 'profile' -Default '') }
if (-not $Profile) { if ($env:DSH_PROFILE) { $Profile = $env:DSH_PROFILE } else { $Profile = 'desktop' } }

if (-not $BackupDir) { $BackupDir = [string](Get-ConfigValue -Name 'backupDir' -Default '') }
if (-not $BackupDir) { $BackupDir = Join-Path $env:LOCALAPPDATA 'dsh-git-backup\backups' }
$BackupDir = [IO.Path]::GetFullPath($BackupDir).TrimEnd('\')

$defaultWorkspaceExcludeDirs = @('.git', 'node_modules', '.godot', '__pycache__', '.venv', 'venv', '.cache', '.dsh-tmp')
$cfgWsExcludes = Get-ConfigValue -Name 'workspaceExcludeDirs' -Default $null
if ($null -ne $cfgWsExcludes) {
    $workspaceExcludeDirs = @($cfgWsExcludes | ForEach-Object { [string]$_ })
} else {
    $workspaceExcludeDirs = $defaultWorkspaceExcludeDirs
}

$defaultWorkspaceExcludeFiles = @('.env', '.env.*', '*.pem', '*.key', '*.p12', '*.pfx', '.npmrc', '.netrc', 'id_rsa', 'id_ed25519', 'dsh-backup.config.json', 'Thumbs.db', '.DS_Store')
$cfgWsExcludeFiles = Get-ConfigValue -Name 'workspaceExcludeFiles' -Default $null
if ($null -ne $cfgWsExcludeFiles) {
    $workspaceExcludeFiles = @($cfgWsExcludeFiles | ForEach-Object { [string]$_ })
} else {
    $workspaceExcludeFiles = $defaultWorkspaceExcludeFiles
}

$workspacePathMap = Get-ConfigValue -Name 'workspacePathMap' -Default $null
$extraWorkspaces = @(Get-ConfigValue -Name 'extraWorkspaces' -Default @())
$autoInstallPlugins = $true
$cfgAutoInstallPlugins = Get-ConfigValue -Name 'autoInstallPlugins' -Default $null
if ($null -ne $cfgAutoInstallPlugins) { $autoInstallPlugins = [bool]$cfgAutoInstallPlugins }

$manifestPath = Join-Path $Repo 'manifest.json'
$pluginsManifestPath = Join-Path $Repo 'plugins-manifest.json'
$skillsManifestPath = Join-Path $Repo 'skills-manifest.json'

# Resolve Git: PATH first, then GitHub Desktop's bundled Git, then standard install paths.
$script:GitExe = $null
$gitCmd = Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if ($gitCmd -and $gitCmd.Source) { $script:GitExe = $gitCmd.Source }
if (-not $script:GitExe) {
    $gitCandidates = @()
    $gdRoot = Join-Path $env:LOCALAPPDATA 'GitHubDesktop'
    if (Test-Path -LiteralPath $gdRoot -PathType Container) {
        $appDirs = @(Get-ChildItem -LiteralPath $gdRoot -Directory -Filter 'app-*' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
        foreach ($d in $appDirs) { $gitCandidates += (Join-Path $d.FullName 'resources\app\git\cmd\git.exe') }
    }
    if ($env:ProgramFiles) { $gitCandidates += (Join-Path $env:ProgramFiles 'Git\cmd\git.exe') }
    if (${env:ProgramFiles(x86)}) { $gitCandidates += (Join-Path ${env:ProgramFiles(x86)} 'Git\cmd\git.exe') }
    foreach ($c in $gitCandidates) {
        if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) { $script:GitExe = $c; break }
    }
}

if ($Repo.TrimEnd('\').Equals($DshHome.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase)) {
    throw 'Repo and DSH_HOME must be different directories.'
}
if ($BackupDir.StartsWith(($Repo.TrimEnd('\') + '\'), [StringComparison]::OrdinalIgnoreCase)) {
    throw 'backupDir must be outside the repository.'
}

# ---------------------------------------------------------------------------
# Generic helpers
# ---------------------------------------------------------------------------
function Write-Utf8NoBom {
    param([string]$Path, [string]$Text)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $enc = New-Object -TypeName System.Text.UTF8Encoding -ArgumentList $false
    [IO.File]::WriteAllText($Path, $Text, $enc)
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

function Get-FilesUnderRootInfo {
    param([string]$Root, [string[]]$ExcludeDirs = @(), [string[]]$ExcludeFiles = @())
    $result = New-Object System.Collections.ArrayList
    if (-not [IO.Directory]::Exists((Get-LongPath $Root))) { return @() }
    $exFull = @{}
    $exNames = @{}
    foreach ($d in @($ExcludeDirs)) {
        if (-not $d) { continue }
        $dn = ([string]$d).TrimEnd('\')
        if ($dn -match '^[A-Za-z]:\\' -or $dn.StartsWith('\\')) { $exFull[$dn.ToLowerInvariant()] = $true }
        else { $exNames[$dn.ToLowerInvariant()] = $true }
    }
    $rootFull = [IO.Path]::GetFullPath($Root).TrimEnd('\')
    $stack = New-Object System.Collections.Stack
    $stack.Push($rootFull)
    while ($stack.Count -gt 0) {
        $dir = [string]$stack.Pop()
        $longDir = Get-LongPath $dir
        $dirs = @()
        $files = @()
        try { $dirs = [IO.Directory]::GetDirectories($longDir) } catch { }
        try { $files = [IO.Directory]::GetFiles($longDir) } catch { }
        foreach ($longSub in $dirs) {
            $sub = Get-NormalPath $longSub
            try {
                $attrs = [IO.File]::GetAttributes($longSub)
                if (($attrs -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
            } catch { continue }
            $subFull = $sub.TrimEnd('\')
            $name = [IO.Path]::GetFileName($subFull)
            if ($exFull.ContainsKey($subFull.ToLowerInvariant())) { continue }
            if ($exNames.ContainsKey($name.ToLowerInvariant())) { continue }
            $stack.Push($subFull)
        }
        foreach ($longFile in $files) {
            $full = (Get-NormalPath $longFile).TrimEnd('\')
            $name = [IO.Path]::GetFileName($full)
            if (Test-ExcludedFileName -Name $name -Patterns $ExcludeFiles) { continue }
            $len = 0
            try { $len = (New-Object System.IO.FileInfo($longFile)).Length } catch { continue }
            [void]$result.Add([pscustomobject]@{ FullName = $full; Length = [long]$len; Name = $name })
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
    foreach ($f in @(Get-FilesUnderRootInfo -Root $Path)) {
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
            foreach ($f in @(Get-FilesUnderRootInfo -Root $SourceDir)) {
                $rel = $f.FullName.Substring($srcRoot.Length).TrimStart('\').Replace('\', '/')
                $entryName = "$top/$rel"
                $entry = $zip.CreateEntry($entryName, [System.IO.Compression.CompressionLevel]::Optimal)
                $out = $entry.Open()
                try {
                    $in = [IO.File]::Open((Get-LongPath $f.FullName), [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
                    try { $in.CopyTo($out) } finally { $in.Dispose() }
                } finally { $out.Dispose() }
            }
        } finally { $zip.Dispose() }
    } finally { $fs.Dispose() }
}

function Get-Sha256 {
    param([string]$Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $fs = $null
    try {
        $fs = [System.IO.File]::Open((Get-LongPath $Path), [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $bytes = $sha.ComputeHash($fs)
        return ([BitConverter]::ToString($bytes) -replace '-', '').ToLowerInvariant()
    } finally {
        if ($fs) { $fs.Dispose() }
        $sha.Dispose()
    }
}

function Read-JsonFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    try { return (Get-Content -Raw -Encoding UTF8 -LiteralPath $Path | ConvertFrom-Json) }
    catch { throw ("Invalid JSON in {0}: {1}" -f $Path, $_.Exception.Message) }
}

$script:SuppressCancel = $false
function Write-ToolProgress {
    param([int]$Percent, [string]$Message)
    $pf = $env:DSH_TOOL_PROGRESS_FILE
    if (-not $pf) { return }
    try {
        $dir = Split-Path -Parent $pf
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        if ($Percent -lt 0) { $Percent = 0 }
        if ($Percent -gt 100) { $Percent = 100 }
        $enc = New-Object -TypeName System.Text.UTF8Encoding -ArgumentList $false
        [IO.File]::AppendAllText($pf, ("{0}`t{1}`n" -f $Percent, $Message), $enc)
    } catch { }
}

function Assert-NotCancelled {
    if ($script:SuppressCancel) { return }
    $cf = $env:DSH_TOOL_CANCEL_FILE
    if ($cf -and (Test-Path -LiteralPath $cf)) {
        throw 'Operation cancelled.'
    }
}

function Test-AbsoluteWinPath {
    param([string]$Path)
    if (-not $Path) { return $false }
    return ($Path -match '^[A-Za-z]:[\\/]' -or $Path -match '^\\\\[^\\]+\\[^\\]+')
}

function ConvertTo-NativeArg {
    param([string]$Argument)
    if ($null -eq $Argument) { return '""' }
    if ($Argument.Length -eq 0) { return '""' }
    if ($Argument -notmatch '[\s"]') { return $Argument }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $backslashes = 0
    foreach ($ch in $Argument.ToCharArray()) {
        if ($ch -eq '\') {
            $backslashes++
        } elseif ($ch -eq '"') {
            if ($backslashes -gt 0) { [void]$sb.Append('\' * ($backslashes * 2 + 1)) } else { [void]$sb.Append('\') }
            [void]$sb.Append('"')
            $backslashes = 0
        } else {
            if ($backslashes -gt 0) { [void]$sb.Append('\' * $backslashes); $backslashes = 0 }
            [void]$sb.Append($ch)
        }
    }
    if ($backslashes -gt 0) { [void]$sb.Append('\' * ($backslashes * 2)) }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Test-DshRunning {
    try {
        $procs = Get-Process -ErrorAction SilentlyContinue | Where-Object {
            $_.ProcessName -like 'DeepSeek Harness*' -or $_.ProcessName -eq 'dsh'
        }
        return (@($procs).Count -gt 0)
    } catch { return $false }
}

function Resolve-DshCli {
    # 1) PATH first
    $cmd = Get-Command dsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd -and $cmd.Source) { return $cmd.Source }

    $candidates = @()
    $cliRel = 'resources\runtime\cli\bin\dsh.cmd'
    # 2) Environment variables exposed by DSH itself
    if ($env:DSH_NODE_EXECUTABLE) {
        $candidates += (Join-Path (Split-Path -Parent $env:DSH_NODE_EXECUTABLE) $cliRel)
    }
    if ($env:DSH_INSTALL_DIR) {
        $p = $env:DSH_INSTALL_DIR
        for ($i = 0; $i -lt 8 -and $p; $i++) {
            $candidates += (Join-Path $p $cliRel)
            $p = Split-Path -Parent $p
        }
    }
    # 3) Windows uninstall registry (desktop installer records InstallLocation)
    $regRoots = @(
        'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    foreach ($regRoot in $regRoots) {
        $entries = @(Get-ItemProperty -Path $regRoot -ErrorAction SilentlyContinue | Where-Object {
            $_.DisplayName -like '*DeepSeek*Harness*' -or $_.DisplayName -like '*DSH*'
        })
        foreach ($entry in $entries) {
            if ($entry.InstallLocation) {
                $candidates += (Join-Path ([string]$entry.InstallLocation).Trim('"') $cliRel)
            }
            if ($entry.DisplayIcon) {
                $icon = ([string]$entry.DisplayIcon) -replace ',\d+$', ''
                $icon = $icon.Trim('"')
                if ($icon) {
                    $candidates += (Join-Path (Split-Path -Parent $icon) $cliRel)
                }
            }
        }
    }
    # 4) Common install locations + every subfolder under Programs
    $localPrograms = Join-Path $env:LOCALAPPDATA 'Programs'
    $baseDirs = @(
        (Join-Path $localPrograms 'DeepSeek Harness'),
        (Join-Path $env:LOCALAPPDATA 'DeepSeek Harness'),
        (Join-Path $env:ProgramFiles 'DeepSeek Harness'),
        (Join-Path ${env:ProgramFiles(x86)} 'DeepSeek Harness'),
        'D:\dsh'
    )
    foreach ($b in $baseDirs) {
        if ($b) { $candidates += (Join-Path $b $cliRel) }
    }
    if (Test-Path -LiteralPath $localPrograms -PathType Container) {
        foreach ($d in @(Get-ChildItem -LiteralPath $localPrograms -Directory -ErrorAction SilentlyContinue)) {
            $candidates += (Join-Path $d.FullName $cliRel)
        }
    }
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) { return $c }
    }
    return $null
}

function Get-DshVersion {
    $dshExe = Resolve-DshCli
    if (-not $dshExe) { return 'unknown' }
    $old = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $v = & $dshExe --version 2>$null
        if ($v) { return (([string](@($v)[0])).Trim()) }
    } catch { }
    finally { $ErrorActionPreference = $old }
    return 'unknown'
}

function Resolve-ToolNode {
    $candidates = @()
    $cmd = Get-Command node.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd -and $cmd.Source) { $candidates += $cmd.Source }
    if ($env:DSH_HOME) {
        $candidates += (Join-Path $env:DSH_HOME 'dsh-runtimes\dsh-primary-runtime\dependencies\node\bin\node.exe')
    }
    if ($DshHome) {
        $candidates += (Join-Path $DshHome 'dsh-runtimes\dsh-primary-runtime\dependencies\node\bin\node.exe')
    }
    if ($env:DSH_INSTALL_DIR) {
        $p = $env:DSH_INSTALL_DIR
        for ($i = 0; $i -lt 8 -and $p; $i++) {
            $candidates += (Join-Path $p 'resources\runtime\primary-runtime\dependencies\node\bin\node.exe')
            $p = Split-Path -Parent $p
        }
    }
    if ($env:ProgramFiles) { $candidates += (Join-Path $env:ProgramFiles 'nodejs\node.exe') }
    $dshExe = Resolve-DshCli
    if ($dshExe) {
        $installRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $dshExe)))
        if ($dshExe -match '^(.*?)\\resources\\runtime\\cli\\bin\\dsh\.cmd$') {
            $installRoot = $Matches[1]
        }
        if ($installRoot) {
            $candidates += (Join-Path $installRoot 'resources\runtime\primary-runtime\dependencies\node\bin\node.exe')
        }
    }
    # Prefer a real stand-alone node.exe. The DSH desktop executable can be
    # used as Electron-as-Node only as a last resort: under some launchers it
    # exits 0 without running the script, which would silently skip remap.
    if ($env:DSH_NODE_EXECUTABLE) { $candidates += $env:DSH_NODE_EXECUTABLE }
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) {
            $leaf = [IO.Path]::GetFileName($c)
            $electron = ($leaf -notmatch '^node(\.exe)?$')
            return [pscustomobject]@{ File = $c; Electron = $electron }
        }
    }
    return $null
}

function Invoke-Robocopy {
    param(
        [Parameter(Mandatory = $true)][string]$Source,
        [Parameter(Mandatory = $true)][string]$Destination,
        [string[]]$ExcludeDirs = @(),
        [string[]]$ExcludeFiles = @(),
        [switch]$Mirror
    )
    Assert-NotCancelled
    $roboArgs = @($Source, $Destination)
    if ($Mirror) { $roboArgs += '/MIR' } else { $roboArgs += '/E' }
    $roboArgs += @('/R:1', '/W:1', '/COPY:DAT', '/DCOPY:DAT', '/NFL', '/NDL', '/NJH', '/NJS', '/NP')
    if (@($ExcludeDirs).Count -gt 0) { $roboArgs += '/XD'; $roboArgs += @($ExcludeDirs) }
    if (@($ExcludeFiles).Count -gt 0) { $roboArgs += '/XF'; $roboArgs += @($ExcludeFiles) }
    $useAsync = [bool]($env:DSH_TOOL_PROGRESS_FILE -or $env:DSH_TOOL_CANCEL_FILE)
    $out = @()
    $code = 0
    if ($useAsync) {
        $tmpBase = [IO.Path]::GetTempPath()
        $tok = [guid]::NewGuid().ToString('N')
        $outPath = Join-Path $tmpBase ("dsh-robo-{0}.out" -f $tok)
        $errPath = Join-Path $tmpBase ("dsh-robo-{0}.err" -f $tok)
        $proc = $null
        try {
            $argLine = (@($roboArgs | ForEach-Object { ConvertTo-NativeArg ([string]$_) }) -join ' ')
            $proc = Start-Process -FilePath 'robocopy.exe' -ArgumentList $argLine -PassThru -WindowStyle Hidden -RedirectStandardOutput $outPath -RedirectStandardError $errPath
            while (-not $proc.HasExited) {
                if (-not $script:SuppressCancel -and $env:DSH_TOOL_CANCEL_FILE -and (Test-Path -LiteralPath $env:DSH_TOOL_CANCEL_FILE)) {
                    try { & taskkill.exe /PID $proc.Id /T /F 2>$null | Out-Null } catch { }
                    try { if (-not $proc.HasExited) { $proc.Kill() } } catch { }
                    throw 'Operation cancelled.'
                }
                Start-Sleep -Milliseconds 150
            }
            $code = $proc.ExitCode
            if (Test-Path -LiteralPath $outPath) { $out += @(Get-Content -LiteralPath $outPath -ErrorAction SilentlyContinue | ForEach-Object { [string]$_ }) }
            if (Test-Path -LiteralPath $errPath) { $out += @(Get-Content -LiteralPath $errPath -ErrorAction SilentlyContinue | ForEach-Object { [string]$_ }) }
        } finally {
            if ($proc -and -not $proc.HasExited) { try { $proc.Kill() } catch { } }
            Remove-Item -LiteralPath $outPath -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $errPath -Force -ErrorAction SilentlyContinue
            $global:LASTEXITCODE = 0
        }
    } else {
        $old = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $out = & robocopy @roboArgs 2>&1 | ForEach-Object { $_.ToString() }
        $code = $LASTEXITCODE
        $ErrorActionPreference = $old
        $global:LASTEXITCODE = 0
    }
    if ($code -ge 8) {
        throw ("robocopy failed (exit {0}): {1} -> {2}`n{3}" -f $code, $Source, $Destination, (($out | Select-Object -Last 12) -join "`n"))
    }
}

function Assert-Git {
    if (-not $script:GitExe -or -not (Test-Path -LiteralPath $script:GitExe -PathType Leaf)) {
        throw 'git was not found (PATH / GitHub Desktop bundled Git / standard Git install). Install Git for Windows or GitHub Desktop and reopen the terminal.'
    }
}

function Invoke-GitRaw {
    param([string[]]$GitArgs)
    if (-not $script:GitExe) { throw 'git was not found. Install Git for Windows or GitHub Desktop and reopen the terminal.' }
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = @(& $script:GitExe -C $Repo @GitArgs 2>&1 | ForEach-Object { $_.ToString() })
    $code = $LASTEXITCODE
    $ErrorActionPreference = $old
    $global:LASTEXITCODE = 0
    return [pscustomobject]@{ ExitCode = $code; Output = $out }
}

function Invoke-Git {
    param([string[]]$GitArgs)
    $res = Invoke-GitRaw -GitArgs $GitArgs
    if ($res.ExitCode -ne 0) {
        throw ("git {0} failed (exit {1}): {2}" -f ($GitArgs -join ' '), $res.ExitCode, (($res.Output | Select-Object -Last 12) -join "`n"))
    }
    return $res.Output
}

function Get-GitTrackedFilesUtf8 {
    # Read stdout as UTF-8 explicitly: under Windows PowerShell 5.1 in a
    # GBK console, normal native-command output would garble Chinese paths.
    if (-not $script:GitExe) { throw 'git was not found. Install Git for Windows or GitHub Desktop and reopen the terminal.' }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $script:GitExe
    $psi.Arguments = ('-C "{0}" ls-files -z' -f $Repo.Replace('"', '\"'))
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
    $psi.StandardErrorEncoding = New-Object System.Text.UTF8Encoding($false)
    $psi.CreateNoWindow = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    $out = $proc.StandardOutput.ReadToEnd()
    $err = $proc.StandardError.ReadToEnd()
    $proc.WaitForExit()
    if ($proc.ExitCode -ne 0) {
        throw ("git ls-files failed (exit {0}): {1}" -f $proc.ExitCode, $err.Trim())
    }
    return @($out -split "`0" | Where-Object { $_ -ne '' })
}

function Assert-GitRepo {
    if (-not (Test-Path -LiteralPath (Join-Path $Repo '.git') -PathType Container)) {
        throw ("Not a Git repository: {0}. Run '.\dsh-git-backup.ps1 init -Repo <path> -RemoteUrl <private-github-url>' first, or git clone your private repo to this path." -f $Repo)
    }
}

function Ensure-GitConfig {
    $nameRes = Invoke-GitRaw -GitArgs @('config', '--get', 'user.name')
    $name = if ($nameRes.Output.Count -gt 0) { ($nameRes.Output -join '').Trim() } else { '' }
    if (-not $name) {
        $fallbackName = if ($env:USERNAME) { $env:USERNAME } else { 'DSH Backup' }
        Invoke-Git -GitArgs @('config', 'user.name', $fallbackName) | Out-Null
    }
    $emailRes = Invoke-GitRaw -GitArgs @('config', '--get', 'user.email')
    $email = if ($emailRes.Output.Count -gt 0) { ($emailRes.Output -join '').Trim() } else { '' }
    if (-not $email) {
        Invoke-Git -GitArgs @('config', 'user.email', 'dsh-backup@localhost') | Out-Null
    }
    Invoke-Git -GitArgs @('config', 'core.autocrlf', 'false') | Out-Null
    Invoke-Git -GitArgs @('config', 'core.longpaths', 'true') | Out-Null
    Invoke-Git -GitArgs @('config', 'core.quotepath', 'false') | Out-Null
}

function Ensure-RepoMeta {
    $gitignorePath = Join-Path $Repo '.gitignore'
    $text = @"
# Never store secrets in this repository
.credentials*
.env
.env.*
*.pem
*.key
*.p12
*.pfx
.npmrc
.netrc
id_rsa
id_ed25519
# Machine-specific local config
/dsh-backup.config.json
/.dsh-tmp/
/exports/
"@
    Write-Utf8NoBom -Path $gitignorePath -Text ($text + "`n")
    $attrPath = Join-Path $Repo '.gitattributes'
    # Snapshots must keep exact bytes; never let Git normalize CRLF/LF.
    Write-Utf8NoBom -Path $attrPath -Text "* -text`n"
    if ($Repo.TrimEnd('\') -ne $scriptDir.TrimEnd('\')) {
        foreach ($f in @('dsh-git-backup.ps1', 'dsh-gui.ps1', 'dsh-session-helper.js', 'dsh-session-move.ps1', 'README.md', 'dsh-backup.config.example.json')) {
            $src = Join-Path $scriptDir $f
            if (Test-Path -LiteralPath $src -PathType Leaf) {
                Copy-Item -LiteralPath $src -Destination (Join-Path $Repo $f) -Force
            }
        }
        foreach ($b in @(Get-ChildItem -LiteralPath $scriptDir -Filter '*.bat' -File -ErrorAction SilentlyContinue)) {
            Copy-Item -LiteralPath $b.FullName -Destination (Join-Path $Repo $b.Name) -Force
        }
        foreach ($e in @(Get-ChildItem -LiteralPath $scriptDir -Filter '*.exe' -File -ErrorAction SilentlyContinue)) {
            Copy-Item -LiteralPath $e.FullName -Destination (Join-Path $Repo $e.Name) -Force
        }
    }
}

# ---------------------------------------------------------------------------
# DSH data helpers
# ---------------------------------------------------------------------------
function Get-HomeSnapshotExcludeDirs {
    return @(
        (Join-Path $DshHome 'cache'),
        (Join-Path $DshHome 'logs'),
        (Join-Path $DshHome 'telemetry'),
        (Join-Path $DshHome 'dsh-runtimes'),
        (Join-Path $DshHome 'ds-harness-remote'),
        (Join-Path $DshHome '.ds-harness-remote-migration'),
        (Join-Path $DshHome 'skills-management'),
        (Join-Path $DshHome 'dsh-im-connect'),
        (Join-Path $DshHome 'dsh-market')
    )
}

function Get-PluginDataDirs {
    # Everything under DSH_HOME that is neither core DSH data nor a known
    # rebuildable/system directory is treated as plugin data for SkipPlugins.
    $coreNames = @(
        'sessions', 'storages', 'attachments', 'skills', 'profiles',
        'cache', 'logs', 'telemetry', 'dsh-runtimes', 'ds-harness-remote',
        '.ds-harness-remote-migration', 'skills-management',
        'dsh-im-connect', 'dsh-market'
    )
    $known = @{}
    foreach ($n in $coreNames) { $known[$n.ToLowerInvariant()] = $true }
    $out = @()
    if (Test-Path -LiteralPath $DshHome -PathType Container) {
        foreach ($d in @(Get-ChildItem -LiteralPath $DshHome -Directory -Force -ErrorAction SilentlyContinue)) {
            if (-not $known.ContainsKey($d.Name.ToLowerInvariant())) { $out += $d.FullName }
        }
    }
    return $out
}

function Get-HomeExcludeFilePatterns {
    return @(
        '.credentials*', '.env', '.env.*', '.anonymous-user-id', '.dshw-*',
        '.npmrc', '.netrc', 'id_rsa', 'id_ed25519', '*.pem', '*.key',
        '*.p12', '*.pfx', 'dsh-backup.config.json', 'Thumbs.db', '.DS_Store'
    )
}

function Get-WorkspaceRel {
    param([string]$Path)
    $p = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    $p = $p -replace ':', ''
    if ($p.StartsWith('\\')) { $p = 'UNC\' + $p.TrimStart('\') }
    return ($p.TrimStart('\') -replace '/', '\')
}

function Get-WorkspacePaths {
    $list = @()
    $wp = Join-Path $DshHome 'storages\workspace.json'
    if (Test-Path -LiteralPath $wp -PathType Leaf) {
        try {
            $j = Get-Content -Raw -Encoding UTF8 -LiteralPath $wp | ConvertFrom-Json
            if ($j.tables -and $j.tables.workspaces) {
                foreach ($prop in $j.tables.workspaces.PSObject.Properties) {
                    $p = $prop.Value.path
                    if ($p) { $list += [IO.Path]::GetFullPath([string]$p).TrimEnd('\') }
                }
            }
        } catch {
            throw ("Cannot parse workspace.json ({0}): {1}" -f $wp, $_.Exception.Message)
        }
    }
    foreach ($x in $extraWorkspaces) {
        if ($x) { $list += [IO.Path]::GetFullPath([string]$x).TrimEnd('\') }
    }
    $seen = @{}
    $out = @()
    foreach ($p in $list) {
        $key = $p.ToLowerInvariant()
        if (-not $seen.ContainsKey($key)) { $seen[$key] = $true; $out += $p }
    }
    return $out
}

function Get-WorkspaceExcludeDirs {
    param([string]$WorkspacePath)
    $list = @()
    foreach ($d in $workspaceExcludeDirs) { $list += [string]$d }
    $wsNorm = $WorkspacePath.TrimEnd('\')
    $repoNorm = $Repo.TrimEnd('\')
    if ($repoNorm.Equals($wsNorm, [StringComparison]::OrdinalIgnoreCase)) {
        throw ("Backup repo cannot be the workspace directory itself: {0}" -f $WorkspacePath)
    }
    if ($repoNorm.StartsWith($wsNorm + '\', [StringComparison]::OrdinalIgnoreCase)) {
        if (-not ($list -contains $repoNorm)) { $list += $repoNorm }
    }
    $backupNorm = $BackupDir.TrimEnd('\')
    if ($backupNorm.StartsWith($wsNorm + '\', [StringComparison]::OrdinalIgnoreCase)) {
        if (-not ($list -contains $backupNorm)) { $list += $backupNorm }
    }
    return $list
}

function Get-WorkspaceTarget {
    param([string]$SourcePath, $Map)
    if ($null -ne $script:OverridePathMap) {
        $k = ([IO.Path]::GetFullPath($SourcePath).TrimEnd('\')).ToLowerInvariant()
        if ($script:OverridePathMap.ContainsKey($k)) {
            return [string]$script:OverridePathMap[$k]
        }
    }
    if ($null -ne $Map) {
        foreach ($prop in $Map.PSObject.Properties) {
            if ([string]::Equals([string]$prop.Name, $SourcePath, [StringComparison]::OrdinalIgnoreCase)) {
                return [IO.Path]::GetFullPath([string]$prop.Value).TrimEnd('\')
            }
        }
    }
    return $SourcePath
}

function Get-RepoRelPath {
    param([string]$FullPath)
    $base = $Repo.TrimEnd('\')
    if ($FullPath.StartsWith($base + '\', [StringComparison]::OrdinalIgnoreCase)) {
        return ($FullPath.Substring($base.Length + 1) -replace '\\', '/')
    }
    return ($FullPath -replace '\\', '/')
}

# ---------------------------------------------------------------------------
# Snapshot / manifest helpers
# ---------------------------------------------------------------------------
function Get-SnapshotFiles {
    $list = New-Object System.Collections.ArrayList
    foreach ($rootName in @('dsh-home', 'workspaces')) {
        $rootPath = Join-Path $Repo $rootName
        if (-not [IO.Directory]::Exists((Get-LongPath $rootPath))) { continue }
        $rootFull = [IO.Path]::GetFullPath($rootPath).TrimEnd('\')
        foreach ($f in @(Get-FilesUnderRootInfo -Root $rootPath)) {
            $rel = $f.FullName.Substring($rootFull.Length + 1) -replace '\\', '/'
            $entry = [pscustomobject]@{
                path   = ($rootName + '/' + $rel)
                size   = [long]$f.Length
                sha256 = (Get-Sha256 -Path $f.FullName)
            }
            [void]$list.Add($entry)
        }
    }
    return @($list | Sort-Object path)
}

function Write-PluginManifest {
    $profileRepoDir = Join-Path (Join-Path (Join-Path $Repo 'dsh-home') 'profiles') $Profile
    $pkgPath = Join-Path $profileRepoDir 'package.json'
    $packages = @()
    $bundles = @()
    if (Test-Path -LiteralPath $pkgPath -PathType Leaf) {
        $pkg = Read-JsonFile -Path $pkgPath
        if ($pkg.dependencies) {
            foreach ($prop in $pkg.dependencies.PSObject.Properties) {
                $name = [string]$prop.Name
                $spec = [string]$prop.Value
                $installed = $null
                $nodeModules = Join-Path (Join-Path (Join-Path $DshHome 'profiles') $Profile) 'node_modules'
                $pkgDir = Join-Path $nodeModules ($name -replace '/', '\')
                $installedPkg = Join-Path $pkgDir 'package.json'
                if (Test-Path -LiteralPath $installedPkg -PathType Leaf) {
                    try { $installed = (Read-JsonFile -Path $installedPkg).version } catch { }
                }
                $sourceType = 'npm'
                if ($spec -match '^(https?://|git\+|github:|gitlab:|bitbucket:)') { $sourceType = 'url' }
                elseif ($spec -match '^(file:|link:)') { $sourceType = 'local' }
                $packages += [pscustomobject]@{
                    name             = $name
                    spec             = $spec
                    installedVersion = $installed
                    sourceType       = $sourceType
                    installCommand   = if ($sourceType -eq 'npm') {
                        ("dsh plugin --profile {0} add `"{1}@{2}`"" -f $Profile, $name, $spec)
                    } else {
                        ("dsh plugin --profile {0} add `"{1}`"" -f $Profile, $spec)
                    }
                }
            }
        }
        if ($pkg.dsh -and $pkg.dsh.profile -and $pkg.dsh.profile.bundles) {
            $bundles = @($pkg.dsh.profile.bundles | ForEach-Object { [string]$_ })
        }
    }
    $out = [pscustomobject]@{
        profile                = $Profile
        createdAt              = [DateTimeOffset]::Now.ToString('yyyy-MM-dd HH:mm:ss zzz')
        packages               = @($packages | Sort-Object name)
        bundles                = @($bundles)
        manualReinstallCommand = ("dsh plugin --profile {0} install --frozen-lockfile" -f $Profile)
    }
    Write-Utf8NoBom -Path $pluginsManifestPath -Text ($out | ConvertTo-Json -Depth 6)
}

function Write-SkillsManifest {
    $skillsRoot = Join-Path (Join-Path $Repo 'dsh-home') 'skills'
    $list = @()
    if (Test-Path -LiteralPath $skillsRoot -PathType Container) {
        foreach ($dir in (Get-ChildItem -LiteralPath $skillsRoot -Directory -Force -ErrorAction SilentlyContinue)) {
            $skillMd = Join-Path $dir.FullName 'SKILL.md'
            $skillName = $dir.Name
            $description = $null
            if (Test-Path -LiteralPath $skillMd -PathType Leaf) {
                try {
                    $lines = Get-Content -LiteralPath $skillMd -Encoding UTF8 -TotalCount 40 -ErrorAction SilentlyContinue
                    foreach ($line in $lines) {
                        if ($line -match '^\s*name\s*:\s*(.+)$') { $skillName = $matches[1].Trim() }
                        elseif ($line -match '^\s*description\s*:\s*(.+)$' -and -not $description) { $description = $matches[1].Trim() }
                    }
                } catch { }
            }
            $list += [pscustomobject]@{
                name          = $skillName
                folder        = $dir.Name
                path          = ('dsh-home/skills/' + $dir.Name)
                hasSkillMd    = (Test-Path -LiteralPath $skillMd -PathType Leaf)
                description   = $description
            }
        }
    }
    $out = [pscustomobject]@{
        createdAt = [DateTimeOffset]::Now.ToString('yyyy-MM-dd HH:mm:ss zzz')
        skills    = @($list | Sort-Object folder)
    }
    Write-Utf8NoBom -Path $skillsManifestPath -Text ($out | ConvertTo-Json -Depth 6)
}

function Write-SnapshotManifests {
    param(
        [object[]]$Workspaces = @(),
        [bool]$PluginsMigrated = $true,
        [string[]]$SkippedPluginDirs = @(),
        [bool]$PluginsOnly = $false
    )
    $snapshotFiles = @(Get-SnapshotFiles)
    $wsItems = @()
    foreach ($w in $Workspaces) {
        $rel = Get-WorkspaceRel -Path $w
        $snapRel = 'workspaces/' + ($rel -replace '\\', '/')
        $matched = @($snapshotFiles | Where-Object { $_.path.StartsWith($snapRel + '/', [StringComparison]::OrdinalIgnoreCase) })
        $bytes = 0
        foreach ($m in $matched) { $bytes += [long]$m.size }
        $wsItems += [pscustomobject]@{
            path        = $w
            snapshotDir = $snapRel
            fileCount   = $matched.Count
            bytes       = [long]$bytes
        }
    }
    $totalBytes = 0
    foreach ($f in $snapshotFiles) { $totalBytes += [long]$f.size }
    $manifest = [pscustomobject]@{
        schemaVersion = 1
        createdAt     = [DateTimeOffset]::Now.ToString('yyyy-MM-dd HH:mm:ss zzz')
        machine       = $env:COMPUTERNAME
        dshVersion    = (Get-DshVersion)
        dshHome       = $DshHome
        profile       = $Profile
        pluginsMigrated = $PluginsMigrated
        pluginsOnly   = $PluginsOnly
        skippedPluginDirs = @($SkippedPluginDirs)
        workspaces    = @($wsItems)
        totals        = [pscustomobject]@{ files = $snapshotFiles.Count; bytes = [long]$totalBytes }
        files         = @($snapshotFiles)
    }
    Write-Utf8NoBom -Path $manifestPath -Text ($manifest | ConvertTo-Json -Depth 6)
    if ($PluginsMigrated) {
        Write-PluginManifest
    } else {
        if (Test-Path -LiteralPath $pluginsManifestPath -PathType Leaf) {
            Remove-Item -LiteralPath $pluginsManifestPath -Force
        }
        $out = [pscustomobject]@{
            profile   = $Profile
            createdAt = [DateTimeOffset]::Now.ToString('yyyy-MM-dd HH:mm:ss zzz')
            migrated  = $false
            packages  = @()
            note      = 'Plugins were excluded from this snapshot. The target PC keeps its own profile and plugin data.'
        }
        Write-Utf8NoBom -Path $pluginsManifestPath -Text ($out | ConvertTo-Json -Depth 6)
    }
    Write-SkillsManifest
}

function Read-Manifest {
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
        throw ("manifest.json not found in repo: {0}. Run push on the first PC first." -f $Repo)
    }
    return Read-JsonFile -Path $manifestPath
}

function Resolve-LocalTargetForFile {
    param([string]$RepoRelPath, $Manifest)
    $p = $RepoRelPath -replace '/', '\'
    if ($p.StartsWith('dsh-home\', [StringComparison]::OrdinalIgnoreCase)) {
        return (Join-Path $DshHome $p.Substring('dsh-home\'.Length))
    }
    if ($p.StartsWith('workspaces\', [StringComparison]::OrdinalIgnoreCase)) {
        foreach ($ws in @($Manifest.workspaces)) {
            $dir = ([string]$ws.snapshotDir -replace '/', '\').TrimEnd('\')
            if ($p.StartsWith($dir + '\', [StringComparison]::OrdinalIgnoreCase)) {
                $rest = $p.Substring($dir.Length + 1)
                $targetRoot = Get-WorkspaceTarget -SourcePath ([string]$ws.path) -Map $workspacePathMap
                return (Join-Path $targetRoot $rest)
            }
        }
    }
    return $null
}

function Assert-RepoIntegrity {
    param($Manifest)
    $missing = New-Object System.Collections.ArrayList
    $bad = New-Object System.Collections.ArrayList
    foreach ($f in @($Manifest.files)) {
        $rel = [string]$f.path
        $repoFile = Join-Path $Repo ($rel -replace '/', '\')
        $longRepoFile = Get-LongPath $repoFile
        if (-not [IO.File]::Exists($longRepoFile)) {
            [void]$missing.Add($rel)
            continue
        }
        try { $len = [long](New-Object System.IO.FileInfo($longRepoFile)).Length } catch { [void]$bad.Add($rel); continue }
        if ($len -ne [long]$f.size) { [void]$bad.Add($rel); continue }
        $hash = Get-Sha256 -Path $repoFile
        if ($hash -ne ([string]$f.sha256).ToLowerInvariant()) { [void]$bad.Add($rel) }
    }
    if ($missing.Count -gt 0 -or $bad.Count -gt 0) {
        $ex = @(@($missing) + @($bad) | Select-Object -First 10) -join ', '
        throw ("Repository snapshot does not match manifest (missing: {0}, changed: {1}; examples: {2}). Fix the Git working tree (git checkout -- .) or re-clone the repo." -f $missing.Count, $bad.Count, $ex)
    }
}

function Assert-SnapshotFileSizes {
    param([switch]$GitHub)
    $large = New-Object System.Collections.ArrayList
    $warn = New-Object System.Collections.ArrayList
    foreach ($rootName in @('dsh-home', 'workspaces')) {
        $rootPath = Join-Path $Repo $rootName
        if (-not [IO.Directory]::Exists((Get-LongPath $rootPath))) { continue }
        foreach ($f in @(Get-FilesUnderRootInfo -Root $rootPath)) {
            $mb = $f.Length / 1MB
            if ($mb -ge 95) { [void]$large.Add(("  {0} ({1:N1} MB)" -f $f.FullName, $mb)) }
            elseif ($mb -ge 45) { [void]$warn.Add(("  {0} ({1:N1} MB)" -f $f.FullName, $mb)) }
        }
    }
    if ($warn.Count -gt 0) {
        if ($GitHub) {
            Write-Warning ("Large files (>45 MB, close to GitHub's 100 MB limit):`n" + (($warn | Select-Object -First 20) -join "`n"))
        } else {
            Write-Warning ("Large files (>45 MB):`n" + (($warn | Select-Object -First 20) -join "`n"))
        }
    }
    if ($GitHub -and $large.Count -gt 0) {
        throw ("Snapshot contains files >=95 MB; GitHub rejects them. Exclude their folders in dsh-backup.config.json or remove them:`n" + (($large | Select-Object -First 20) -join "`n"))
    }
    if (-not $GitHub -and $large.Count -gt 0) {
        Write-Warning ("Large files (>=95 MB) are fine in a folder/ZIP snapshot, but GitHub would reject them:`n" + (($large | Select-Object -First 20) -join "`n"))
    }
}

function Get-SnapshotSecretFindings {
    $patterns = @(
        [pscustomobject]@{ Name = 'GitHub token'; Regex = 'gh[pousr]_[A-Za-z0-9]{20,}'; Severity = 'critical' },
        [pscustomobject]@{ Name = 'GitHub fine-grained token'; Regex = 'github_pat_[A-Za-z0-9_]{20,}'; Severity = 'critical' },
        [pscustomobject]@{ Name = 'OpenAI/DeepSeek-style key'; Regex = 'sk-[A-Za-z0-9]{20,}'; Severity = 'critical' },
        [pscustomobject]@{ Name = 'AWS access key'; Regex = 'AKIA[0-9A-Z]{16}'; Severity = 'critical' },
        [pscustomobject]@{ Name = 'Slack token'; Regex = 'xox[baprs]-[A-Za-z0-9-]{10,}'; Severity = 'critical' },
        [pscustomobject]@{ Name = 'Google API key'; Regex = 'AIza[0-9A-Za-z_\-]{35}'; Severity = 'critical' },
        [pscustomobject]@{ Name = 'Private key block'; Regex = '-----BEGIN [A-Z ]*PRIVATE KEY-----'; Severity = 'critical' },
        [pscustomobject]@{ Name = 'Generic secret assignment'; Regex = '(?i)(api[_-]?key|secret|password|passwd|access[_-]?token|auth[_-]?token)\s*[:=]\s*[''"][^''"\r\n]{12,}[''"]'; Severity = 'generic' }
    )
    $findings = New-Object System.Collections.ArrayList
    $criticalCount = 0
    $genericCount = 0
    $genericLimit = 30
    foreach ($rootName in @('dsh-home', 'workspaces')) {
        $rootPath = Join-Path $Repo $rootName
        if (-not [IO.Directory]::Exists((Get-LongPath $rootPath))) { continue }
        foreach ($file in @(Get-FilesUnderRootInfo -Root $rootPath)) {
            $fs = $null
            $reader = $null
            try {
                $fs = [System.IO.File]::Open((Get-LongPath $file.FullName), [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
                $buf = New-Object byte[] 8192
                $n = $fs.Read($buf, 0, $buf.Length)
                $isBinary = $false
                for ($i = 0; $i -lt $n; $i++) { if ($buf[$i] -eq 0) { $isBinary = $true; break } }
                if ($isBinary) { continue }
                $fs.Position = 0
                $reader = New-Object -TypeName System.IO.StreamReader -ArgumentList $fs, ([System.Text.Encoding]::UTF8), $true
                $lineNo = 0
                while (($line = $reader.ReadLine()) -ne $null) {
                    $lineNo++
                    foreach ($p in $patterns) {
                        if ($line -match $p.Regex) {
                            $add = $false
                            if ($p.Severity -eq 'critical') {
                                if ($criticalCount -lt 200) { $add = $true; $criticalCount++ }
                            } else {
                                if ($genericCount -lt $genericLimit) { $add = $true; $genericCount++ }
                            }
                            if ($add) {
                                [void]$findings.Add([pscustomobject]@{
                                    path = (Get-RepoRelPath -FullPath $file.FullName)
                                    line = $lineNo
                                    type = $p.Name
                                    severity = $p.Severity
                                })
                            }
                            break
                        }
                    }
                    if ($criticalCount -ge 200) { break }
                }
            } catch { }
            finally {
                if ($reader) { $reader.Dispose() } elseif ($fs) { $fs.Dispose() }
            }
            if ($criticalCount -ge 200) { break }
        }
        if ($criticalCount -ge 200) { break }
    }
    return @($findings)
}

function Backup-LocalState {
    param([string]$Reason = 'restore')
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $dest = Join-Path $BackupDir $stamp
    if (Test-Path -LiteralPath $dest) {
        $dest = Join-Path $BackupDir ($stamp + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
    }
    $did = $false
    $wsInfo = @()
    try {
        if (Test-Path -LiteralPath $DshHome -PathType Container) {
            $ex = @(
                (Join-Path $DshHome 'cache'),
                (Join-Path $DshHome 'logs'),
                (Join-Path $DshHome 'telemetry'),
                (Join-Path $DshHome 'dsh-runtimes'),
                (Join-Path $DshHome 'skills-management'),
                (Join-Path $DshHome 'dsh-market'),
                'node_modules'
            )
            Write-ToolProgress 6 'Backing up local DSH state ...'
            Invoke-Robocopy -Source $DshHome -Destination (Join-Path $dest 'dsh-home') -ExcludeDirs $ex
            $did = $true
        }
        foreach ($w in @(Get-WorkspacePaths)) {
            if (Test-Path -LiteralPath $w -PathType Container) {
                $rel = Get-WorkspaceRel -Path $w
                $dst = Join-Path (Join-Path $dest 'workspaces') $rel
                Write-ToolProgress 8 ('Backing up workspace: {0}' -f $w)
                Invoke-Robocopy -Source $w -Destination $dst -ExcludeDirs $workspaceExcludeDirs -ExcludeFiles $workspaceExcludeFiles
                $did = $true
                $wsInfo += [pscustomobject]@{
                    path        = $w
                    snapshotDir = ('workspaces/' + ($rel -replace '\\', '/'))
                }
            }
        }
        if (-not $did) { return $null }
        $info = [pscustomobject]@{
            schemaVersion = 1
            type          = 'full'
            createdAt     = [DateTimeOffset]::Now.ToString('yyyy-MM-dd HH:mm:ss zzz')
            machine       = $env:COMPUTERNAME
            dshHome       = $DshHome
            reason        = $Reason
            workspaces    = @($wsInfo)
        }
        Write-Utf8NoBom -Path (Join-Path $dest 'backup-info.json') -Text ($info | ConvertTo-Json -Depth 6)
    } catch {
        try {
            if (Test-Path -LiteralPath $dest) { Remove-PathLong $dest }
        } catch { }
        throw
    }
    $backups = @(Get-ChildItem -LiteralPath $BackupDir -Directory -ErrorAction SilentlyContinue | Where-Object {
        (Test-Path -LiteralPath (Join-Path $_.FullName 'dsh-home') -PathType Container) -or
        (Test-Path -LiteralPath (Join-Path $_.FullName 'backup-info.json') -PathType Leaf)
    } | Sort-Object Name -Descending)
    $backups | Select-Object -Skip 3 | ForEach-Object {
        Remove-PathLong $_.FullName
    }
    return $dest
}

function Update-RepoFromRemote {
    $remRes = Invoke-GitRaw -GitArgs @('remote')
    $remotes = @($remRes.Output | ForEach-Object { $_.Trim() })
    if (-not ($remotes -contains 'origin')) {
        Write-Warning 'No origin remote configured; skipping git pull.'
        return
    }
    Write-Host ("Pulling origin/{0} ..." -f $Branch)
    Invoke-Git -GitArgs @('pull', '--ff-only', 'origin', $Branch) | Out-Null
}

function Write-LocalSnapshot {
    param(
        [switch]$GitHub,
        [switch]$AllowSecrets,
        [switch]$SkipPluginsSnapshot,
        [switch]$PluginsOnly
    )
    if ($PluginsOnly -and $SkipPluginsSnapshot) {
        throw '-PluginsOnly and -SkipPlugins cannot be combined.'
    }
    if (-not (Test-Path -LiteralPath $DshHome -PathType Container)) {
        throw ("DSH_HOME not found: {0}" -f $DshHome)
    }
    $workspaces = @()
    if (-not $PluginsOnly) {
        $workspaces = @(Get-WorkspacePaths)
    }
    foreach ($w in $workspaces) {
        if (-not (Test-Path -LiteralPath $w -PathType Container)) {
            throw ("Registered workspace not found: {0}. Both PCs must use the same absolute paths, or set workspacePathMap in config and fix workspace.json." -f $w)
        }
    }

    $destHome = Join-Path $Repo 'dsh-home'
    if ($PluginsOnly) {
        # Plugin-only snapshots must not keep stale core data or workspaces
        # from an earlier full snapshot in the same destination folder.
        if (Test-Path -LiteralPath $destHome) {
            Remove-PathLong $destHome
        }
        $destWs = Join-Path $Repo 'workspaces'
        if (Test-Path -LiteralPath $destWs) {
            Remove-PathLong $destWs
        }
    } elseif ($SkipPluginsSnapshot) {
        if (Test-Path -LiteralPath $destHome -PathType Container) {
            $keep = @('sessions', 'storages', 'attachments', 'skills')
            foreach ($d in @(Get-ChildItem -LiteralPath $destHome -Directory -Force -ErrorAction SilentlyContinue)) {
                if (-not ($keep -contains $d.Name)) {
                    Remove-PathLong $d.FullName
                }
            }
        }
    }

    Ensure-RepoMeta

    $skippedPluginDirs = @()
    if ($PluginsOnly) {
        Write-Host 'Snapshotting plugin config and plugin data only ...'
        New-Item -ItemType Directory -Force -Path $destHome | Out-Null
        $profilesSrc = Join-Path $DshHome 'profiles'
        if (Test-Path -LiteralPath $profilesSrc -PathType Container) {
            Write-Host 'Snapshotting DSH profiles (node_modules excluded) ...'
            Invoke-Robocopy -Source $profilesSrc -Destination (Join-Path $destHome 'profiles') -ExcludeDirs @('node_modules', 'cache', 'logs') -ExcludeFiles (Get-HomeExcludeFilePatterns) -Mirror
        }
        foreach ($d in @(Get-PluginDataDirs)) {
            $name = Split-Path -Leaf $d
            Write-Host ("Snapshotting plugin data: {0}" -f $name)
            Invoke-Robocopy -Source $d -Destination (Join-Path $destHome $name) -ExcludeDirs @('node_modules') -ExcludeFiles (Get-HomeExcludeFilePatterns) -Mirror
        }
        foreach ($f in @('cordis.yml', 'cordis.patch.yml', 'cordis.patch.yml.backup')) {
            $srcFile = Join-Path $DshHome $f
            if (Test-Path -LiteralPath $srcFile -PathType Leaf) {
                New-Item -ItemType Directory -Force -Path $destHome | Out-Null
                Copy-Item -LiteralPath $srcFile -Destination (Join-Path $destHome $f) -Force
            }
        }
    } else {
        $homeExDirs = @(Get-HomeSnapshotExcludeDirs)
        $homeExDirs += 'node_modules'
        if ($SkipPluginsSnapshot) {
            $homeExDirs += (Join-Path $DshHome 'profiles')
            foreach ($d in @(Get-PluginDataDirs)) {
                $homeExDirs += $d
                $skippedPluginDirs += (Split-Path -Leaf $d)
            }
        }

        Write-Host ("Snapshotting DSH_HOME -> {0}\dsh-home" -f $Repo)
        Invoke-Robocopy -Source $DshHome -Destination (Join-Path $Repo 'dsh-home') -ExcludeDirs $homeExDirs -ExcludeFiles (Get-HomeExcludeFilePatterns) -Mirror
    }

    foreach ($w in $workspaces) {
        $rel = Get-WorkspaceRel -Path $w
        $dest = Join-Path (Join-Path $Repo 'workspaces') $rel
        Write-Host ("Snapshotting workspace: {0} -> {1}" -f $w, $dest)
        Invoke-Robocopy -Source $w -Destination $dest -ExcludeDirs (Get-WorkspaceExcludeDirs -WorkspacePath $w) -ExcludeFiles $workspaceExcludeFiles -Mirror
    }

    Write-Host 'Writing manifests ...'
    Write-SnapshotManifests -Workspaces $workspaces -PluginsMigrated ([bool](-not $SkipPluginsSnapshot)) -SkippedPluginDirs @($skippedPluginDirs) -PluginsOnly ([bool]$PluginsOnly)

    Assert-SnapshotFileSizes -GitHub:$GitHub

    $secrets = @(Get-SnapshotSecretFindings)
    $criticalSecrets = @($secrets | Where-Object { $_.severity -eq 'critical' })
    $genericSecrets = @($secrets | Where-Object { $_.severity -ne 'critical' })
    if ($genericSecrets.Count -gt 0) {
        $genericPreview = ($genericSecrets | Select-Object -First 15 | ForEach-Object { "  {0}:{1}  {2}" -f $_.path, $_.line, $_.type }) -join "`n"
        Write-Warning ("Secret-like assignments found (non-blocking; review if unsure):`n{0}" -f $genericPreview)
    }
    if ($criticalSecrets.Count -gt 0) {
        $preview = ($criticalSecrets | Select-Object -First 20 | ForEach-Object { "  {0}:{1}  {2}" -f $_.path, $_.line, $_.type }) -join "`n"
        if (-not $AllowSecrets) {
            throw ("Potential secrets were found in the snapshot:`n{0}`nThe snapshot will not be committed/published. Remove/exclude those files, or re-run with -AllowSecrets after verifying they are safe to store in your snapshot." -f $preview)
        }
        Write-Warning ("Potential secrets found, continuing because -AllowSecrets was given:`n{0}" -f $preview)
    }

    $mf = Read-JsonFile -Path $manifestPath
    return [pscustomobject]@{
        Workspaces = $workspaces
        FileCount  = @($mf.files).Count
        Bytes      = [long]$mf.totals.bytes
        SkippedPluginDirs = @($skippedPluginDirs)
        PluginsOnly = [bool]$PluginsOnly
    }
}

function Invoke-PluginInstall {
    if ((Test-DshRunning) -and -not $AllowRunning) {
        throw 'DeepSeek Harness is running. Quit it completely before installing plugins; use -AllowRunning to override.'
    }
    $dshExe = Resolve-DshCli
    $profileDir = Join-Path (Join-Path $DshHome 'profiles') $Profile
    if (-not (Test-Path -LiteralPath (Join-Path $profileDir 'package.json') -PathType Leaf)) {
        throw ("Profile package.json not found: {0}. Run restore first." -f (Join-Path $profileDir 'package.json'))
    }
    if (-not $dshExe) {
        throw ("dsh CLI was not found (PATH / DSH install folder / Windows uninstall registry). Run manually from the DSH install folder: resources\runtime\cli\bin\dsh.cmd plugin --profile {0} install --frozen-lockfile" -f $Profile)
    }
    Write-Host ("Installing plugins for profile '{0}' (from restored package.json + pnpm-lock.yaml; CI=true) ..." -f $Profile)
    $old = $ErrorActionPreference
    $oldDshHome = $env:DSH_HOME
    $oldDshProfile = $env:DSH_PROFILE
    $oldCI = $env:CI
    try {
        $env:DSH_HOME = $DshHome
        $env:DSH_PROFILE = $Profile
        $env:CI = 'true'
        $ErrorActionPreference = 'Continue'
        & $dshExe plugin --profile $Profile install --frozen-lockfile
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $old
        $env:DSH_HOME = $oldDshHome
        $env:DSH_PROFILE = $oldDshProfile
        if ($null -eq $oldCI) {
            Remove-Item Env:CI -ErrorAction SilentlyContinue
        } else {
            $env:CI = $oldCI
        }
        $global:LASTEXITCODE = 0
    }
    if ($code -ne 0) {
        throw ("Plugin install failed (exit {0}). Check network/GitHub access, or open DSH and install/update the plugins from the plugin market using plugins-manifest.json." -f $code)
    }
    Write-Host 'Plugin install finished. You can update plugins later from the DSH plugin market.'
}

# ---------------------------------------------------------------------------
# Workspace path remapping, restore preview, backup restore helpers
# ---------------------------------------------------------------------------
$script:OverridePathMap = $null
if ($PathMapFile) {
    if (-not (Test-Path -LiteralPath $PathMapFile -PathType Leaf)) {
        throw ("PathMapFile not found: {0}" -f $PathMapFile)
    }
    try { $pm = Get-Content -Raw -Encoding UTF8 -LiteralPath $PathMapFile | ConvertFrom-Json }
    catch { throw ("Invalid PathMapFile JSON ({0}): {1}" -f $PathMapFile, $_.Exception.Message) }
    if ($null -eq $pm) { throw ("PathMapFile is empty: {0}" -f $PathMapFile) }
    $om = @{}
    foreach ($prop in $pm.PSObject.Properties) {
        $srcRaw = [string]$prop.Name
        $dstRaw = [string]$prop.Value
        if (-not $srcRaw -or -not $dstRaw) { throw 'PathMapFile contains an empty source or target path.' }
        if (-not (Test-AbsoluteWinPath $srcRaw)) { throw ("PathMapFile source is not an absolute Windows path: {0}" -f $srcRaw) }
        if (-not (Test-AbsoluteWinPath $dstRaw)) { throw ("PathMapFile target is not an absolute Windows path: {0}" -f $dstRaw) }
        $srcFull = [IO.Path]::GetFullPath($srcRaw).TrimEnd('\')
        $dstFull = [IO.Path]::GetFullPath($dstRaw).TrimEnd('\')
        $om[$srcFull.ToLowerInvariant()] = $dstFull
    }
    $script:OverridePathMap = $om
}

function Get-RestoreWorkspaceItems {
    param($Manifest, [bool]$DoPluginsOnly = $false)
    $items = @()
    if ($DoPluginsOnly) { return @() }
    foreach ($ws in @($Manifest.workspaces)) {
        if ($null -eq $ws) { continue }
        $src = [IO.Path]::GetFullPath([string]$ws.path).TrimEnd('\')
        $tgt = Get-WorkspaceTarget -SourcePath $src -Map $workspacePathMap
        $items += [pscustomobject]@{
            source      = $src
            target      = $tgt
            snapshotDir = ([string]$ws.snapshotDir -replace '/', '\')
        }
    }
    $seenTargets = @{}
    foreach ($it in @($items)) {
        $tk = ([string]$it.target).TrimEnd('\').ToLowerInvariant()
        if ($seenTargets.ContainsKey($tk)) {
            throw ("Workspace mapping conflict: source workspaces '{0}' and '{1}' both map to target '{2}'. Each source workspace needs its own target path. To merge conversations into one workspace, restore to separate paths and use conversation import instead." -f $seenTargets[$tk], $it.source, $it.target)
        }
        $seenTargets[$tk] = [string]$it.source
    }
    return @($items)
}

function New-RestoreMapFile {
    param($Items)
    $map = @{}
    foreach ($it in @($Items)) {
        if (-not [string]::Equals([string]$it.source, [string]$it.target, [StringComparison]::OrdinalIgnoreCase)) {
            $map[[string]$it.source] = [string]$it.target
        }
    }
    if ($map.Count -eq 0) { return $null }
    $file = Join-Path ([IO.Path]::GetTempPath()) ('dsh-restore-map-' + [guid]::NewGuid().ToString('N') + '.json')
    Write-Utf8NoBom -Path $file -Text ($map | ConvertTo-Json -Depth 3)
    return $file
}

function Invoke-SessionRemap {
    param([string]$MapFile)
    if (-not $MapFile) { return }
    $helper = Join-Path $scriptDir 'dsh-session-helper.js'
    if (-not (Test-Path -LiteralPath $helper -PathType Leaf)) {
        throw ("Path mapping requires dsh-session-helper.js in the tool folder: {0}. Update the DSH Move Tool files first." -f $helper)
    }
    $node = Resolve-ToolNode
    if (-not $node) {
        throw 'Node.js runtime was not found. Cannot remap workspace paths in sessions. Install Node 24+ or run from the DSH app folder.'
    }
    $resFile = Join-Path ([IO.Path]::GetTempPath()) ('dsh-remap-' + [guid]::NewGuid().ToString('N') + '.json')
    $oldElectron = $env:ELECTRON_RUN_AS_NODE
    try {
        if ($node.Electron) { $env:ELECTRON_RUN_AS_NODE = '1' }
        $oldPref = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $out = & $node.File $helper 'remap' '--dsh-home' $DshHome '--map-file' $MapFile '--result-file' $resFile 2>&1
        $code = $LASTEXITCODE
        $ErrorActionPreference = $oldPref
        $global:LASTEXITCODE = 0
        if ($code -ne 0) {
            $detail = (@($out | ForEach-Object { $_.ToString() }) -join "`n")
            throw ("Workspace path remap failed (exit {0}): {1}" -f $code, $detail.Trim())
        }
        if (Test-Path -LiteralPath $resFile -PathType Leaf) {
            try {
                $r = Read-JsonFile -Path $resFile
                if ($r) {
                    Write-Host ("Workspace remap: workspacesUpdated={0}, sessionsScanned={1}, sessionsChanged={2}, sessionsMoved={3}" -f $r.workspacesUpdated, $r.sessionsScanned, $r.sessionsChanged, $r.sessionsMoved)
                }
            } catch { }
        }
    } finally {
        if ($null -eq $oldElectron) { Remove-Item Env:ELECTRON_RUN_AS_NODE -ErrorAction SilentlyContinue }
        else { $env:ELECTRON_RUN_AS_NODE = $oldElectron }
        Remove-Item -LiteralPath $resFile -Force -ErrorAction SilentlyContinue
    }
}

function Test-ExcludedFileName {
    param([string]$Name, [string[]]$Patterns)
    foreach ($p in @($Patterns)) {
        if ($p -and ($Name -like $p)) { return $true }
    }
    return $false
}

function Get-FilesUnderRoot {
    param([string]$Root, [string[]]$ExcludeDirs = @(), [string[]]$ExcludeFiles = @())
    $files = @(Get-FilesUnderRootInfo -Root $Root -ExcludeDirs $ExcludeDirs -ExcludeFiles $ExcludeFiles)
    return @($files | ForEach-Object { $_.FullName })
}

function Get-RestorePreview {
    param($Manifest, [bool]$DoPluginsOnly = $false)
    $createList = New-Object System.Collections.ArrayList
    $overwriteList = New-Object System.Collections.ArrayList
    $deleteList = New-Object System.Collections.ArrayList
    $deleteSeen = @{}
    $expected = @{}
    $bytesToWrite = [long]0
    $wsItems = @(Get-RestoreWorkspaceItems -Manifest $Manifest -DoPluginsOnly $DoPluginsOnly)

    $coreNames = @(
        'sessions', 'storages', 'attachments', 'skills', 'profiles',
        'cache', 'logs', 'telemetry', 'dsh-runtimes', 'ds-harness-remote',
        '.ds-harness-remote-migration', 'skills-management',
        'dsh-im-connect', 'dsh-market'
    )
    $coreSet = @{}
    foreach ($n in $coreNames) { $coreSet[$n.ToLowerInvariant()] = $true }

    $scopeFiles = @($Manifest.files)
    $pluginDataNames = @()
    if ($DoPluginsOnly) {
        $tmpScope = New-Object System.Collections.ArrayList
        $seenPluginName = @{}
        foreach ($f in @($Manifest.files)) {
            $rel = ([string]$f.path) -replace '\\', '/'
            if (-not $rel.StartsWith('dsh-home/', [StringComparison]::OrdinalIgnoreCase)) { continue }
            $rest = $rel.Substring('dsh-home/'.Length)
            $slash = $rest.IndexOf('/')
            if ($slash -lt 0) {
                $leaf = $rest.ToLowerInvariant()
                if ($leaf -eq 'cordis.yml' -or $leaf -eq 'cordis.patch.yml' -or $leaf -eq 'cordis.patch.yml.backup') {
                    [void]$tmpScope.Add($f)
                }
                continue
            }
            $top = $rest.Substring(0, $slash)
            if ($top.Equals('profiles', [StringComparison]::OrdinalIgnoreCase)) {
                [void]$tmpScope.Add($f)
            } elseif (-not $coreSet.ContainsKey($top.ToLowerInvariant())) {
                [void]$tmpScope.Add($f)
                if (-not $seenPluginName.ContainsKey($top.ToLowerInvariant())) {
                    $seenPluginName[$top.ToLowerInvariant()] = $true
                    $pluginDataNames += $top
                }
            }
        }
        $scopeFiles = @($tmpScope)
    }

    foreach ($f in $scopeFiles) {
        $target = Resolve-LocalTargetForFile -RepoRelPath ([string]$f.path) -Manifest $Manifest
        if (-not $target) { continue }
        $expected[$target.TrimEnd('\').ToLowerInvariant()] = $true
        $need = 'create'
        $longTarget = Get-LongPath $target
        if ([IO.File]::Exists($longTarget)) {
            $same = $false
            try {
                if ([long](New-Object System.IO.FileInfo($longTarget)).Length -eq [long]$f.size) {
                    $same = ((Get-Sha256 -Path $target) -eq ([string]$f.sha256).ToLowerInvariant())
                }
            } catch {
                $same = $false
            }
            $need = if ($same) { 'same' } else { 'overwrite' }
        }
        if ($need -eq 'create') {
            [void]$createList.Add([string]$f.path)
            $bytesToWrite += [long]$f.size
        } elseif ($need -eq 'overwrite') {
            [void]$overwriteList.Add([string]$f.path)
            $bytesToWrite += [long]$f.size
        }
    }

    $scanRoots = @()
    if ($DoPluginsOnly) {
        $scanRoots += [pscustomobject]@{
            Root      = (Join-Path $DshHome 'profiles')
            ExDirs    = @('node_modules', 'cache', 'logs')
            ExFiles   = @(Get-HomeExcludeFilePatterns)
            Prefix    = 'dsh-home/profiles'
        }
        foreach ($pn in $pluginDataNames) {
            $scanRoots += [pscustomobject]@{
                Root      = (Join-Path $DshHome $pn)
                ExDirs    = @('node_modules')
                ExFiles   = @(Get-HomeExcludeFilePatterns)
                Prefix    = ('dsh-home/' + $pn)
            }
        }
    } else {
        $pluginsInSnapshot = $true
        if ($Manifest.PSObject.Properties.Name -contains 'pluginsMigrated') {
            $pluginsInSnapshot = [bool]$Manifest.pluginsMigrated
        }
        $homeExDirs = @(Get-HomeSnapshotExcludeDirs)
        $homeExDirs += 'node_modules'
        if (-not $pluginsInSnapshot) {
            $homeExDirs += (Join-Path $DshHome 'profiles')
            foreach ($d in @(Get-PluginDataDirs)) { $homeExDirs += $d }
            if ($Manifest.PSObject.Properties.Name -contains 'skippedPluginDirs') {
                foreach ($n in @($Manifest.skippedPluginDirs)) {
                    if ($n) { $homeExDirs += (Join-Path $DshHome ([string]$n)) }
                }
            }
        }
        if ($Repo.StartsWith($DshHome.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { $homeExDirs += $Repo }
        $scanRoots += [pscustomobject]@{
            Root      = $DshHome
            ExDirs    = $homeExDirs
            ExFiles   = @(Get-HomeExcludeFilePatterns)
            Prefix    = 'dsh-home'
        }
        foreach ($ws in $wsItems) {
            $scanRoots += [pscustomobject]@{
                Root      = $ws.target
                ExDirs    = @(Get-WorkspaceExcludeDirs -WorkspacePath $ws.target)
                ExFiles   = @($workspaceExcludeFiles)
                Prefix    = ('workspaces/' + ((Get-WorkspaceRel -Path $ws.source) -replace '\\', '/'))
            }
        }
    }

    foreach ($sr in $scanRoots) {
        if (-not [IO.Directory]::Exists((Get-LongPath ([string]$sr.Root)))) { continue }
        $rootFull = [IO.Path]::GetFullPath([string]$sr.Root).TrimEnd('\')
        foreach ($f in @(Get-FilesUnderRoot -Root $rootFull -ExcludeDirs $sr.ExDirs -ExcludeFiles $sr.ExFiles)) {
            $key = $f.ToLowerInvariant()
            if ($expected.ContainsKey($key)) { continue }
            if ($deleteSeen.ContainsKey($key)) { continue }
            $deleteSeen[$key] = $true
            $rel = $f.Substring($rootFull.Length).TrimStart('\') -replace '\\', '/'
            [void]$deleteList.Add(([string]$sr.Prefix + '/' + $rel))
        }
    }

    $wsOutput = @()
    foreach ($ws in $wsItems) {
        $wsOutput += [pscustomobject]@{ source = $ws.source; target = $ws.target }
    }
    return [pscustomobject]@{
        ok = $true
        repo = $Repo
        dshHome = $DshHome
        pluginsOnly = [bool]$DoPluginsOnly
        workspaces = @($wsOutput)
        counts = [pscustomobject]@{
            create = $createList.Count
            overwrite = $overwriteList.Count
            delete = $deleteList.Count
        }
        bytesToWrite = [long]$bytesToWrite
        samples = [pscustomobject]@{
            create = @($createList | Select-Object -First 5)
            overwrite = @($overwriteList | Select-Object -First 5)
            delete = @($deleteList | Select-Object -First 5)
        }
    }
}

function Get-BackupWorkspaceItems {
    param([string]$BkPath)
    $items = @()
    $infoPath = Join-Path $BkPath 'backup-info.json'
    if (Test-Path -LiteralPath $infoPath -PathType Leaf) {
        $info = Read-JsonFile -Path $infoPath
        foreach ($w in @($info.workspaces)) {
            if ($null -eq $w) { continue }
            $src = [string]$w.path
            $snapRel = [string]$w.snapshotDir
            if (-not $src -or -not $snapRel) { continue }
            $items += [pscustomobject]@{
                source = ([IO.Path]::GetFullPath($src).TrimEnd('\'))
                snapshotDir = ($snapRel -replace '/', '\')
            }
        }
        if ($items.Count -gt 0) { return @($items) }
    }
    $wj = Join-Path $BkPath 'dsh-home\storages\workspace.json'
    if (Test-Path -LiteralPath $wj -PathType Leaf) {
        try {
            $j = Get-Content -Raw -Encoding UTF8 -LiteralPath $wj | ConvertFrom-Json
            if ($j.tables -and $j.tables.workspaces) {
                foreach ($prop in $j.tables.workspaces.PSObject.Properties) {
                    $p = [string]$prop.Value.path
                    if ($p) {
                        $pFull = [IO.Path]::GetFullPath($p).TrimEnd('\')
                        $items += [pscustomobject]@{
                            source = $pFull
                            snapshotDir = ('workspaces\' + (Get-WorkspaceRel -Path $pFull))
                        }
                    }
                }
            }
        } catch { }
    }
    return @($items)
}

function Restore-FullBackupRaw {
    param([string]$BkPath)
    $bkHome = Join-Path $BkPath 'dsh-home'
    if (Test-Path -LiteralPath $bkHome -PathType Container) {
        if (-not (Test-Path -LiteralPath $DshHome -PathType Container)) {
            New-Item -ItemType Directory -Force -Path $DshHome | Out-Null
        }
        $ex = @(
            (Join-Path $DshHome 'cache'),
            (Join-Path $DshHome 'logs'),
            (Join-Path $DshHome 'telemetry'),
            (Join-Path $DshHome 'dsh-runtimes'),
            (Join-Path $DshHome 'skills-management'),
            (Join-Path $DshHome 'dsh-market'),
            'node_modules'
        )
        Invoke-Robocopy -Source $bkHome -Destination $DshHome -ExcludeDirs $ex -Mirror
    }
    foreach ($w in @(Get-BackupWorkspaceItems -BkPath $BkPath)) {
        $snapPath = Join-Path $BkPath $w.snapshotDir
        if (-not (Test-Path -LiteralPath $snapPath -PathType Container)) { continue }
        $target = $w.source
        if (-not (Test-Path -LiteralPath $target -PathType Container)) {
            New-Item -ItemType Directory -Force -Path $target | Out-Null
        }
        Invoke-Robocopy -Source $snapPath -Destination $target -ExcludeDirs @(Get-WorkspaceExcludeDirs -WorkspacePath $target) -ExcludeFiles $workspaceExcludeFiles -Mirror
    }
}

# ===========================================================================
# Action: init
# ===========================================================================
if ($Action -eq 'init') {
    Assert-Git
    if (-not (Test-Path -LiteralPath $Repo)) { New-Item -ItemType Directory -Force -Path $Repo | Out-Null }
    $fresh = -not (Test-Path -LiteralPath (Join-Path $Repo '.git') -PathType Container)
    if ($fresh) {
        Write-Host ("Initializing git repository: {0}" -f $Repo)
        Invoke-Git -GitArgs @('init') | Out-Null
        Invoke-Git -GitArgs @('symbolic-ref', 'HEAD', ("refs/heads/{0}" -f $Branch)) | Out-Null
    } else {
        Write-Host ("Existing git repository: {0}" -f $Repo)
    }
    if ($RemoteUrl) {
        $remRes = Invoke-GitRaw -GitArgs @('remote')
        $remotes = @($remRes.Output | ForEach-Object { $_.Trim() })
        if ($remotes -contains 'origin') {
            Invoke-Git -GitArgs @('remote', 'set-url', 'origin', $RemoteUrl) | Out-Null
        } else {
            Invoke-Git -GitArgs @('remote', 'add', 'origin', $RemoteUrl) | Out-Null
        }
        Write-Host ("Remote origin: {0}" -f $RemoteUrl)
    }
    Ensure-RepoMeta
    Ensure-GitConfig
    Write-Host ("Repo is ready: {0} (branch '{1}')" -f $Repo, $Branch)
    if (-not $RemoteUrl) {
        Write-Host "Tip: set the remote later with: git -C `"$Repo`" remote add origin https://github.com/<you>/<private-repo>.git"
    }
    Write-Host "Next: quit DSH completely, then run: .\dsh-git-backup.ps1 push"
    Write-Host "Note: create the GitHub repo as an EMPTY PRIVATE repository (no README/.gitignore/license)."
    return
}

# ===========================================================================
# Action: status
# ===========================================================================
if ($Action -eq 'status') {
    Write-Host ("Repo       : {0}" -f $Repo)
    Write-Host ("DSH_HOME   : {0}" -f $DshHome)
    Write-Host ("Profile    : {0}" -f $Profile)
    Write-Host ("Branch     : {0}" -f $Branch)
    Write-Host ("DSH running: {0}" -f $(if (Test-DshRunning) { 'YES (quit before push/restore)' } else { 'no' }))
    Write-Host ("DSH version: {0}" -f (Get-DshVersion))
    if (Test-Path -LiteralPath (Join-Path $Repo '.git') -PathType Container) {
        Assert-Git
        $branch = @((Invoke-GitRaw -GitArgs @('rev-parse', '--abbrev-ref', 'HEAD')).Output | Where-Object { $_ })
        $head = @((Invoke-GitRaw -GitArgs @('log', '-1', '--format=%h %ci %s')).Output | Where-Object { $_ })
        $status = @((Invoke-GitRaw -GitArgs @('status', '--porcelain')).Output | Where-Object { $_ })
        $remotes = @((Invoke-GitRaw -GitArgs @('remote', '-v')).Output | Where-Object { $_ })
        Write-Host ("Git branch : {0}" -f (($branch | Select-Object -First 1)))
        Write-Host ("Git head   : {0}" -f (($head | Select-Object -First 1)))
        Write-Host ("Git clean  : {0}" -f $(if (@($status).Count -eq 0) { 'yes' } else { 'no (' + @($status).Count + ' changed)' }))
        if (@($remotes).Count -gt 0) { Write-Host ("Remotes    :`n  {0}" -f (($remotes | Select-Object -First 4) -join "`n  ")) }
        else { Write-Host 'Remotes    : (none)' }
    } else {
        Write-Host 'Git        : not a repository yet (run init)'
    }
    if (Test-Path -LiteralPath $manifestPath -PathType Leaf) {
        $m = Read-Manifest
        Write-Host ("Snapshot   : {0} from {1} (DSH {2})" -f $m.createdAt, $m.machine, $m.dshVersion)
        Write-Host ("Files/bytes: {0} files, {1:N1} MB" -f $m.totals.files, ([double]$m.totals.bytes / 1MB))
        Write-Host "Workspaces :"
        foreach ($ws in @($m.workspaces)) { Write-Host ("  {0}  -> {1}" -f $ws.path, $ws.snapshotDir) }
    } else {
        Write-Host 'Snapshot   : (no manifest.json yet)'
    }
    return
}

# ===========================================================================
# Action: install-plugins
# ===========================================================================
if ($Action -eq 'install-plugins') {
    Invoke-PluginInstall
    return
}

# ===========================================================================
# Action: export (no Git required)
# ===========================================================================
if ($Action -eq 'export') {
    if ((Test-DshRunning) -and -not $AllowRunning) {
        throw 'DeepSeek Harness is running. Quit it completely (including tray/background) before exporting; use -AllowRunning to override.'
    }
    if ($PluginsOnly -and $SkipPlugins) {
        throw '-PluginsOnly and -SkipPlugins cannot be combined.'
    }
    if (-not $OutDir) {
        throw 'export requires -OutDir <snapshot-folder>. Example: .\dsh-git-backup.ps1 export -OutDir D:\dsh-snapshot -Zip'
    }
    if (-not (Test-Path -LiteralPath $DshHome -PathType Container)) {
        throw ("DSH_HOME not found: {0}" -f $DshHome)
    }
    $outFull = [IO.Path]::GetFullPath($OutDir).TrimEnd('\')
    $exportsRoot = [IO.Path]::GetFullPath((Join-Path $scriptDir 'exports')).TrimEnd('\')
    if (-not $outFull.StartsWith($exportsRoot + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw ("OutDir must be inside the tool's exports folder: {0} (got {1}). Put exported files and ZIPs under the tool directory." -f $exportsRoot, $outFull)
    }
    $root = [IO.Path]::GetPathRoot($outFull).TrimEnd('\')
    if ($outFull.Equals($root, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'OutDir cannot be a drive root. Choose a dedicated folder such as D:\dsh-snapshot.'
    }
    $dshNorm = $DshHome.TrimEnd('\')
    if ($outFull.Equals($dshNorm, [StringComparison]::OrdinalIgnoreCase) -or $outFull.StartsWith($dshNorm + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw 'OutDir must not be inside DSH_HOME.'
    }
    if ($dshNorm.StartsWith($outFull + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw 'OutDir must not contain DSH_HOME; choose a dedicated folder that is not a parent of DSH_HOME.'
    }
    if (-not $PluginsOnly) {
        foreach ($w in @(Get-WorkspacePaths)) {
            $wn = $w.TrimEnd('\')
            if ($outFull.Equals($wn, [StringComparison]::OrdinalIgnoreCase)) {
                throw ("OutDir cannot be the workspace root: {0}. Choose a dedicated folder." -f $wn)
            }
            if ($wn.StartsWith($outFull + '\', [StringComparison]::OrdinalIgnoreCase)) {
                throw ("OutDir must not contain a workspace: {0} contains {1}. Choose a dedicated folder." -f $outFull, $wn)
            }
        }
    }
    if ($BackupDir.Equals($outFull, [StringComparison]::OrdinalIgnoreCase) -or $BackupDir.StartsWith($outFull + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw 'backupDir must be outside the snapshot folder.'
    }
    if (Test-Path -LiteralPath $outFull -PathType Leaf) {
        throw ("OutDir is a file, not a folder: {0}" -f $outFull)
    }
    if (Test-Path -LiteralPath (Join-Path $outFull '.git') -PathType Container) {
        throw 'OutDir is a Git repository. Choose a normal folder for export (or use push for Git repositories).'
    }
    if (-not (Test-Path -LiteralPath $outFull)) {
        New-Item -ItemType Directory -Force -Path $outFull | Out-Null
    } else {
        $existing = @(Get-ChildItem -LiteralPath $outFull -Force -ErrorAction SilentlyContinue)
        if ($existing.Count -gt 0 -and -not (Test-Path -LiteralPath (Join-Path $outFull 'manifest.json') -PathType Leaf)) {
            throw ("Destination folder is not empty and does not look like a DSH snapshot (no manifest.json): {0}. Choose a new or empty folder." -f $outFull)
        }
        if ($existing.Count -gt 0) {
            Write-Host ("Refreshing existing snapshot folder: {0}" -f $outFull)
        }
    }

    $Repo = $outFull
    $manifestPath = Join-Path $Repo 'manifest.json'
    $pluginsManifestPath = Join-Path $Repo 'plugins-manifest.json'
    $skillsManifestPath = Join-Path $Repo 'skills-manifest.json'

    Write-Host '=== Exporting DSH snapshot (folder mode, no Git needed) ==='
    Write-Host ("Snapshot folder: {0}" -f $Repo)
    if ($PluginsOnly) { Write-Host 'Mode: plugins only (no sessions, storages, attachments, skills or workspaces).' }
    $info = Write-LocalSnapshot -AllowSecrets:$AllowSecrets -SkipPluginsSnapshot:$SkipPlugins -PluginsOnly:$PluginsOnly

    if ($Zip) {
        if (Test-Path -LiteralPath (Join-Path $Repo '.git') -PathType Container) {
            throw 'Snapshot folder contains .git; export to a non-Git folder before using -Zip (or zip manually excluding .git).'
        }
        $zipPath = $outFull + '.zip'
        if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }
        Add-Type -AssemblyName System.IO.Compression
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zipRootName = Split-Path -Leaf $outFull
        New-FolderZipLong -SourceDir $Repo -ZipPath $zipPath -TopName $zipRootName
        Write-Host ("ZIP created: {0} (top folder: {1})" -f $zipPath, $zipRootName)
        if (-not $KeepFolder) {
            try {
                Remove-PathLong $Repo
                if ([IO.Directory]::Exists((Get-LongPath $Repo))) { throw ("Could not fully remove snapshot folder: {0}" -f $Repo) }
                Write-Host ("Snapshot folder removed after zipping: {0}" -f $Repo)
            } catch {
                Write-Warning ("ZIP was created, but the snapshot folder could not be removed: {0}" -f $_.Exception.Message)
            }
        }
    }

    Write-Host ''
    Write-Host 'Export complete.' -ForegroundColor Green
    Write-Host ("Snapshot: {0} files, {1:N1} MB, workspaces: {2}" -f $info.FileCount, ([double]$info.Bytes / 1MB), @($info.Workspaces).Count)
    if ($PluginsOnly) {
        Write-Host 'Plugins: plugin manifest + profile config + plugin data included (node_modules never copied).'
        Write-Host 'Mode: plugins only. Sessions, automations, attachments, skills and workspaces were NOT included.'
    } elseif ($SkipPlugins) {
        Write-Host 'Plugins: excluded (the target PC keeps its own profile and plugin data).'
    } else {
        Write-Host 'Plugins: plugin manifest + profile config + plugin data included; node_modules is never copied.'
    }
    if ($Zip) {
        Write-Host ("Copy the ZIP to the other PC: {0}" -f ($outFull + '.zip'))
        Write-Host 'After extracting, you get one top-level folder; open the launcher batch file inside it to restore.'
    } else {
        Write-Host 'Copy the snapshot folder to the other PC, then use restore there.'
    }
    return
}

# ===========================================================================
# Action: push
# ===========================================================================
if ($Action -eq 'push') {
    Assert-Git
    Assert-GitRepo
    if ($PluginsOnly -and $SkipPlugins) {
        throw '-PluginsOnly and -SkipPlugins cannot be combined.'
    }
    if ((Test-DshRunning) -and -not $AllowRunning) {
        throw 'DeepSeek Harness is running. Quit it completely (including tray/background) before pushing; use -AllowRunning to override.'
    }
    if (-not (Test-Path -LiteralPath $DshHome -PathType Container)) {
        throw ("DSH_HOME not found: {0}" -f $DshHome)
    }
    if ($Repo.StartsWith($DshHome.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw ("Repository must not be inside DSH_HOME: {0}" -f $Repo)
    }

    Ensure-GitConfig

    # If origin exists, make sure the remote branch has nothing we do not have.
    $remRes = Invoke-GitRaw -GitArgs @('remote')
    $remotes = @($remRes.Output | ForEach-Object { $_.Trim() })
    $hasOrigin = $remotes -contains 'origin'
    if ($hasOrigin -and -not $NoPush) {
        $fetch = Invoke-GitRaw -GitArgs @('fetch', 'origin')
        if ($fetch.ExitCode -ne 0) {
            throw ("git fetch origin failed (exit {0}): {1}" -f $fetch.ExitCode, (($fetch.Output | Select-Object -Last 8) -join "`n"))
        }
        $remoteBranch = Invoke-GitRaw -GitArgs @('rev-parse', '--verify', ("origin/{0}" -f $Branch))
        if ($remoteBranch.ExitCode -eq 0) {
            $anc = Invoke-GitRaw -GitArgs @('merge-base', '--is-ancestor', ("origin/{0}" -f $Branch), 'HEAD')
            if ($anc.ExitCode -ne 0) {
                throw ("Remote origin/{0} has newer or different commits. Quit this PC's DSH and run restore (with -Pull) first, or resolve the divergence manually. Refusing to overwrite remote data." -f $Branch)
            }
        }
    } elseif ($hasOrigin -and $NoPush) {
        Write-Warning 'NoPush: remote fetch/divergence check skipped. If the other PC may have pushed, run "Fetch origin" / "Pull origin" in GitHub Desktop first.'
    }

    $snapInfo = Write-LocalSnapshot -GitHub -AllowSecrets:$AllowSecrets -SkipPluginsSnapshot:$SkipPlugins -PluginsOnly:$PluginsOnly
    $workspaces = @($snapInfo.Workspaces)

    # Attribute changes do not re-add unchanged worktree files by default;
    # force a clean-filter pass so CRLF blobs are corrected, then stage all.
    Invoke-Git -GitArgs @('add', '--renormalize', '.') | Out-Null
    Invoke-Git -GitArgs @('add', '-A') | Out-Null
    $mCheck = Read-Manifest
    $trackedSet = @{}
    foreach ($tp in @(Get-GitTrackedFilesUtf8)) {
        $trackedSet[([string]$tp -replace '\\', '/').ToLowerInvariant()] = $true
    }
    $ignoredSnapshot = @($mCheck.files | Where-Object {
        -not $trackedSet.ContainsKey(([string]$_.path -replace '\\', '/').ToLowerInvariant())
    } | ForEach-Object { [string]$_.path })
    if ($ignoredSnapshot.Count -gt 0) {
        $ignoredPreview = ($ignoredSnapshot | Select-Object -First 10) -join "`n"
        throw ("Snapshot contains {0} file(s) ignored by Git, so other PCs would be missing them. Add them to workspaceExcludeFiles in dsh-backup.config.json (or remove them), then run push again:`n{1}" -f $ignoredSnapshot.Count, $ignoredPreview)
    }
    $staged = @((Invoke-GitRaw -GitArgs @('status', '--porcelain')).Output | Where-Object { $_ })
    if (@($staged).Count -eq 0) {
        Write-Host 'No changes to commit.'
    } else {
        $commitMsg = if ($Message) { $Message } else { ("DSH backup from {0} at {1}" -f $env:COMPUTERNAME, (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')) }
        Invoke-Git -GitArgs @('commit', '-m', $commitMsg) | Out-Null
        Write-Host ("Committed: {0}" -f $commitMsg)
    }
    if ($NoPush) {
        Write-Host 'NoPush: local commit only. Open GitHub Desktop, select this repository, then click "Push origin".'
    } elseif ($hasOrigin) {
        Write-Host ("Pushing to origin/{0} ..." -f $Branch)
        Invoke-Git -GitArgs @('push', '-u', 'origin', 'HEAD') | Out-Null
        Write-Host 'Push finished.'
    } else {
        Write-Warning ("No origin remote. Local commit created, but nothing was uploaded. Add it with: git -C `"{0}`" remote add origin https://github.com/<you>/<private-repo>.git; then run push again." -f $Repo)
    }
    Write-Host ("Snapshot files: {0}; workspaces: {1}" -f $snapInfo.FileCount, $workspaces.Count)
    if ($PluginsOnly) {
        Write-Host 'Mode: plugins only. Sessions, automations, attachments, skills and workspaces were NOT included.'
    } elseif ($SkipPlugins) {
        Write-Host 'Plugins: excluded from snapshot (target PC keeps its own profile and plugin data).'
    }
    return
}

# ===========================================================================
# Action: check
# ===========================================================================
if ($Action -eq 'check') {
    if ($Pull) {
        Assert-Git
        Assert-GitRepo
        Update-RepoFromRemote
    }
    $m = Read-Manifest
    Write-Host ("Repo snapshot: {0} from {1} (DSH {2})" -f $m.createdAt, $m.machine, $m.dshVersion)
    if ($m.PSObject.Properties.Name -contains 'pluginsOnly' -and [bool]$m.pluginsOnly) {
        Write-Host 'Snapshot mode: plugins only (sessions, automations, skills and workspaces were not included).'
    }
    if ($m.PSObject.Properties.Name -contains 'pluginsMigrated' -and -not [bool]$m.pluginsMigrated) {
        Write-Host 'Snapshot mode: plugins excluded.'
    }
    Write-Host 'Checking repository files against manifest ...'
    Assert-RepoIntegrity -Manifest $m
    Write-Host 'Checking local DSH data against repository snapshot ...'
    $missing = New-Object System.Collections.ArrayList
    $different = New-Object System.Collections.ArrayList
    $same = 0
    foreach ($f in @($m.files)) {
        $target = Resolve-LocalTargetForFile -RepoRelPath ([string]$f.path) -Manifest $m
        if (-not $target) { continue }
        if (-not (Test-Path -LiteralPath $target -PathType Leaf)) {
            [void]$missing.Add([string]$f.path)
            continue
        }
        $item = Get-Item -LiteralPath $target -Force
        if ([long]$item.Length -ne [long]$f.size) {
            [void]$different.Add([string]$f.path)
            continue
        }
        $hash = Get-Sha256 -Path $target
        if ($hash -ne ([string]$f.sha256).ToLowerInvariant()) { [void]$different.Add([string]$f.path) }
        else { $same++ }
    }
    Write-Host ("Local summary: same={0}, different={1}, missing={2} (of {3} snapshot files)" -f $same, $different.Count, $missing.Count, @($m.files).Count)
    if ($missing.Count -gt 0) {
        Write-Host 'Missing locally (first 20):'
        $missing | Select-Object -First 20 | ForEach-Object { Write-Host ("  {0}" -f $_) }
    }
    if ($different.Count -gt 0) {
        Write-Host 'Different locally (first 20):'
        $different | Select-Object -First 20 | ForEach-Object { Write-Host ("  {0}" -f $_) }
    }
    Write-Host 'Note: files excluded from snapshots (credentials, node_modules, caches, .env, etc.) are not compared.'
    return
}

# ===========================================================================
# Action: preview-restore
# ===========================================================================
if ($Action -eq 'preview-restore') {
    $m = Read-Manifest
    $pluginsInSnapshot = $true
    if ($m.PSObject.Properties.Name -contains 'pluginsMigrated') {
        $pluginsInSnapshot = [bool]$m.pluginsMigrated
    }
    $pluginOnlySnapshot = $false
    if ($m.PSObject.Properties.Name -contains 'pluginsOnly') {
        $pluginOnlySnapshot = [bool]$m.pluginsOnly
    }
    $doPluginsOnly = ([bool]$PluginsOnly -or $pluginOnlySnapshot)
    if ($doPluginsOnly -and -not $pluginsInSnapshot) {
        throw 'This snapshot was exported without plugins (-SkipPlugins), so there are no plugins to restore in plugins-only mode.'
    }
    Write-ToolProgress 5 'Analyzing restore changes ...'
    $preview = Get-RestorePreview -Manifest $m -DoPluginsOnly $doPluginsOnly
    $json = $preview | ConvertTo-Json -Depth 8
    if ($PreviewFile) {
        Write-Utf8NoBom -Path $PreviewFile -Text $json
    }
    Write-Host ("Restore preview: create={0}, overwrite={1}, delete={2}, bytesToWrite={3}" -f $preview.counts.create, $preview.counts.overwrite, $preview.counts.delete, $preview.bytesToWrite)
    foreach ($w in @($preview.workspaces)) {
        Write-Host ("  workspace: {0} -> {1}" -f $w.source, $w.target)
    }
    Write-ToolProgress 100 'Preview complete.'
    return
}

# ===========================================================================
# Action: restore
# ===========================================================================
if ($Action -eq 'restore') {
    if ($Pull) {
        Assert-Git
        Assert-GitRepo
    }
    if ((Test-DshRunning) -and -not $AllowRunning) {
        throw 'DeepSeek Harness is running. Quit it completely (including tray/background) before restoring; use -AllowRunning to override.'
    }
    if ($Pull) { Update-RepoFromRemote }
    $m = Read-Manifest

    $localDshVersion = Get-DshVersion
    $snapDshVersion = [string]$m.dshVersion
    if ($snapDshVersion -and $snapDshVersion -ne 'unknown' -and $localDshVersion -and $localDshVersion -ne 'unknown' -and $snapDshVersion -ne $localDshVersion) {
        if (-not $Force) {
            throw ("DSH version mismatch: snapshot was made with {0}, this PC has {1}. Install the same DSH version first, or add -Force to proceed." -f $snapDshVersion, $localDshVersion)
        }
        Write-Warning ("DSH version mismatch ({0} snapshot vs {1} local); continuing because -Force was given." -f $snapDshVersion, $localDshVersion)
    }

    Write-ToolProgress 1 'Verifying snapshot integrity ...'
    Assert-RepoIntegrity -Manifest $m

    $pluginsInSnapshot = $true
    if ($m.PSObject.Properties.Name -contains 'pluginsMigrated') {
        $pluginsInSnapshot = [bool]$m.pluginsMigrated
    }
    $pluginOnlySnapshot = $false
    if ($m.PSObject.Properties.Name -contains 'pluginsOnly') {
        $pluginOnlySnapshot = [bool]$m.pluginsOnly
    }
    $doPluginsOnly = ([bool]$PluginsOnly -or $pluginOnlySnapshot)
    if ($doPluginsOnly -and -not $pluginsInSnapshot) {
        throw 'This snapshot was exported without plugins (-SkipPlugins), so there are no plugins to restore in plugins-only mode.'
    }

    $wsItems = @(Get-RestoreWorkspaceItems -Manifest $m -DoPluginsOnly $doPluginsOnly)
    $mapFile = New-RestoreMapFile -Items $wsItems
    $bk = $null
    $completed = $false
    try {
        if (-not $NoBackup) {
            $hasLocal = (Test-Path -LiteralPath $DshHome -PathType Container)
            if (-not $hasLocal) {
                foreach ($ws in $wsItems) {
                    if (Test-Path -LiteralPath $ws.target -PathType Container) { $hasLocal = $true; break }
                }
            }
            if ($hasLocal) {
                Write-Host ("Backing up local DSH state to {0} ..." -f $BackupDir)
                Write-ToolProgress 5 'Backing up local DSH state ...'
                $bk = Backup-LocalState -Reason 'restore'
                if ($bk) { Write-Host ("Backup created: {0}" -f $bk) }
            } else {
                Write-Host 'No local DSH data to back up (fresh target).'
            }
        }

        Assert-NotCancelled
        if (-not (Test-Path -LiteralPath $DshHome -PathType Container)) {
            New-Item -ItemType Directory -Force -Path $DshHome | Out-Null
        }
        $homeSrc = Join-Path $Repo 'dsh-home'
        if ($doPluginsOnly) {
            if (-not (Test-Path -LiteralPath $homeSrc -PathType Container)) {
                throw ("Snapshot directory missing: {0}" -f $homeSrc)
            }
            Write-ToolProgress 20 'Restoring plugin config and plugin data ...'
            Write-Host ("Restoring plugin config and plugin data only -> {0}" -f $DshHome)
            $profileSrc = Join-Path $homeSrc 'profiles'
            if (Test-Path -LiteralPath $profileSrc -PathType Container) {
                Write-Host 'Restoring DSH profiles (node_modules kept on this PC) ...'
                Invoke-Robocopy -Source $profileSrc -Destination (Join-Path $DshHome 'profiles') -ExcludeDirs @('node_modules', 'cache', 'logs') -ExcludeFiles (Get-HomeExcludeFilePatterns) -Mirror
            }
            $coreNames = @(
                'sessions', 'storages', 'attachments', 'skills', 'profiles',
                'cache', 'logs', 'telemetry', 'dsh-runtimes', 'ds-harness-remote',
                '.ds-harness-remote-migration', 'skills-management',
                'dsh-im-connect', 'dsh-market'
            )
            $coreSet = @{}
            foreach ($n in $coreNames) { $coreSet[$n.ToLowerInvariant()] = $true }
            foreach ($d in @(Get-ChildItem -LiteralPath $homeSrc -Directory -Force -ErrorAction SilentlyContinue)) {
                Assert-NotCancelled
                if (-not $coreSet.ContainsKey($d.Name.ToLowerInvariant())) {
                    Write-Host ("Restoring plugin data: {0}" -f $d.Name)
                    Invoke-Robocopy -Source $d.FullName -Destination (Join-Path $DshHome $d.Name) -ExcludeDirs @('node_modules') -ExcludeFiles (Get-HomeExcludeFilePatterns) -Mirror
                }
            }
            Write-ToolProgress 45 'Restoring DSH root configuration ...'
            foreach ($f in @('cordis.yml', 'cordis.patch.yml', 'cordis.patch.yml.backup')) {
                $srcFile = Join-Path $homeSrc $f
                if (Test-Path -LiteralPath $srcFile -PathType Leaf) {
                    Copy-Item -LiteralPath $srcFile -Destination (Join-Path $DshHome $f) -Force
                }
            }
        } else {
            Write-ToolProgress 20 'Restoring DSH_HOME ...'
            Write-Host ("Restoring DSH_HOME snapshot -> {0}" -f $DshHome)
            if (-not (Test-Path -LiteralPath $homeSrc -PathType Container)) {
                throw ("Snapshot directory missing: {0}" -f $homeSrc)
            }
            $homeExDirs = @(Get-HomeSnapshotExcludeDirs)
            $homeExDirs += 'node_modules'
            if (-not $pluginsInSnapshot) {
                # The snapshot deliberately skipped plugins: keep this PC's profile,
                # node_modules and plugin data untouched.
                $homeExDirs += (Join-Path $DshHome 'profiles')
                foreach ($d in @(Get-PluginDataDirs)) { $homeExDirs += $d }
                if ($m.PSObject.Properties.Name -contains 'skippedPluginDirs') {
                    foreach ($n in @($m.skippedPluginDirs)) {
                        if ($n) { $homeExDirs += (Join-Path $DshHome ([string]$n)) }
                    }
                }
            }
            if ($Repo.StartsWith($DshHome.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { $homeExDirs += $Repo }
            Invoke-Robocopy -Source $homeSrc -Destination $DshHome -ExcludeDirs $homeExDirs -ExcludeFiles (Get-HomeExcludeFilePatterns) -Mirror
            Assert-NotCancelled

            if ($wsItems.Count -gt 0) {
                Write-ToolProgress 45 'Restoring workspaces ...'
            }
            foreach ($ws in $wsItems) {
                Assert-NotCancelled
                $src = Join-Path $Repo $ws.snapshotDir
                $target = $ws.target
                if (-not (Test-Path -LiteralPath $src -PathType Container)) {
                    throw ("Workspace snapshot directory missing: {0}" -f $src)
                }
                if (-not (Test-Path -LiteralPath $target -PathType Container)) {
                    try { New-Item -ItemType Directory -Force -Path $target | Out-Null }
                    catch { throw ("Cannot create workspace target {0}: {1}. Check that the drive exists and workspacePathMap is correct." -f $target, $_.Exception.Message) }
                }
                Write-Host ("Restoring workspace: {0} <- {1}" -f $target, $src)
                $wsExDirs = @(Get-WorkspaceExcludeDirs -WorkspacePath $target)
                Invoke-Robocopy -Source $src -Destination $target -ExcludeDirs $wsExDirs -ExcludeFiles $workspaceExcludeFiles -Mirror
            }
        }

        if ($mapFile) {
            Assert-NotCancelled
            Write-ToolProgress 85 'Updating session workspace paths ...'
            Invoke-SessionRemap -MapFile $mapFile
        }
        if ($m.dshHome -and ([string]$m.dshHome).TrimEnd('\') -ne $DshHome.TrimEnd('\')) {
            Write-Warning ("DSH_HOME path differs from snapshot ({0} vs {1}). Workspace paths were remapped only where mapping was configured." -f $m.dshHome, $DshHome)
        }
        $completed = $true
    } catch {
        $err = $_
        if (-not $completed -and $bk -and (Test-Path -LiteralPath $bk -PathType Container)) {
            Write-Warning ("Restore failed: {0}" -f $err.Exception.Message)
            Write-Host 'Rolling back from the automatic pre-restore backup ...'
            $script:SuppressCancel = $true
            try {
                Restore-FullBackupRaw -BkPath $bk
                Write-Host 'Rollback complete.'
            } catch {
                Write-Warning ("Rollback failed: {0}. The pre-restore backup is still at: {1}" -f $_.Exception.Message, $bk)
            } finally {
                $script:SuppressCancel = $false
            }
        }
        throw
    } finally {
        if ($mapFile) { Remove-Item -LiteralPath $mapFile -Force -ErrorAction SilentlyContinue }
    }

    Write-Host ''
    if ($doPluginsOnly) { Write-Host 'Restore complete (plugins only).' } else { Write-Host 'Restore complete.' }
    if ($pluginsInSnapshot) {
        if (-not $SkipPluginInstall -and $autoInstallPlugins) {
            Write-Host 'Attempting automatic plugin install (CI=true, non-blocking if it fails) ...'
            try {
                Invoke-PluginInstall
            } catch {
                Write-Warning ("Automatic plugin install failed (restore itself succeeded): {0}" -f $_.Exception.Message)
                Write-Host ("  If DSH is running, quit it and run: .\dsh-git-backup.ps1 install-plugins")
                Write-Host ("  Or open DSH and install/update the plugins from the plugin market using plugins-manifest.json.")
                Write-Host ("  Manual command: dsh plugin --profile {0} install --frozen-lockfile" -f $Profile)
            }
        } else {
            Write-Host ("Plugins: not auto-installed. Install them: .\dsh-git-backup.ps1 install-plugins")
            Write-Host ("  Or open DSH and install/update the plugins from the plugin market using plugins-manifest.json.")
            Write-Host ("  Manual command: dsh plugin --profile {0} install --frozen-lockfile" -f $Profile)
        }
    } else {
        Write-Host 'Plugins: this snapshot did not migrate plugins; your existing profile and plugin data were kept.'
        Write-Host '  Open DSH and manage/install plugins from the plugin market as usual.'
    }
    if ($doPluginsOnly) {
        Write-Host 'Mode: plugins only. Sessions, automations, attachments, skills and workspaces on this PC were left untouched.'
        Write-Host "  1) Start DSH and verify the restored plugins/profile. If login is needed, re-enter credentials."
        Write-Host '  2) Update plugins later from the DSH plugin market.'
    } else {
        Write-Host 'Next steps:'
        Write-Host "  1) Re-enter DSH credentials/login if needed (credentials are not stored in snapshots)."
        Write-Host '  2) Start DSH and verify sessions/memory/skills/automation in the expected workspace paths.'
        Write-Host '  3) Update plugins later from the DSH plugin market.'
        Write-Host 'Note: do not run the same automation tasks on both PCs at the same time.'
    }
    Write-ToolProgress 100 'Restore complete.'
    return
}

# ===========================================================================
# Action: restore-backup (restore a full pre-restore backup created by this tool)
# ===========================================================================
if ($Action -eq 'restore-backup') {
    if ((Test-DshRunning) -and -not $AllowRunning) {
        throw 'DeepSeek Harness is running. Quit it completely (including tray/background) before restoring a backup; use -AllowRunning to override.'
    }
    if (-not $BackupPath) {
        throw 'restore-backup requires -BackupPath <backup directory>.'
    }
    $bkPath = [IO.Path]::GetFullPath($BackupPath).TrimEnd('\')
    if (-not (Test-Path -LiteralPath $bkPath -PathType Container)) {
        throw ("Backup directory not found: {0}" -f $bkPath)
    }
    if (-not (Test-Path -LiteralPath (Join-Path $bkPath 'dsh-home') -PathType Container) -and
        -not (Test-Path -LiteralPath (Join-Path $bkPath 'workspaces') -PathType Container)) {
        throw ("Not a full backup directory (missing dsh-home and workspaces): {0}" -f $bkPath)
    }
    $bkItems = @(Get-BackupWorkspaceItems -BkPath $bkPath)
    $wsItems = @()
    foreach ($it in $bkItems) {
        $tgt = Get-WorkspaceTarget -SourcePath ([string]$it.source) -Map $workspacePathMap
        $wsItems += [pscustomobject]@{
            source = [string]$it.source
            target = $tgt
            snapshotDir = [string]$it.snapshotDir
        }
    }
    $mapFile = New-RestoreMapFile -Items $wsItems
    $preBk = $null
    $completed = $false
    try {
        if (-not $NoBackup) {
            $hasLocal = (Test-Path -LiteralPath $DshHome -PathType Container)
            if (-not $hasLocal) {
                foreach ($ws in $wsItems) {
                    if (Test-Path -LiteralPath $ws.target -PathType Container) { $hasLocal = $true; break }
                }
            }
            if ($hasLocal) {
                Write-Host ("Backing up current local DSH state to {0} ..." -f $BackupDir)
                Write-ToolProgress 5 'Backing up current local DSH state ...'
                $preBk = Backup-LocalState -Reason 'restore-backup'
                if ($preBk) { Write-Host ("Backup created: {0}" -f $preBk) }
            } else {
                Write-Host 'No local DSH data to back up (fresh target).'
            }
        }

        Assert-NotCancelled
        if (-not (Test-Path -LiteralPath $DshHome -PathType Container)) {
            New-Item -ItemType Directory -Force -Path $DshHome | Out-Null
        }
        $bkHome = Join-Path $bkPath 'dsh-home'
        if (Test-Path -LiteralPath $bkHome -PathType Container) {
            Write-ToolProgress 20 'Restoring DSH_HOME from backup ...'
            Write-Host ("Restoring backup DSH_HOME -> {0}" -f $DshHome)
            $homeExDirs = @(
                (Join-Path $DshHome 'cache'),
                (Join-Path $DshHome 'logs'),
                (Join-Path $DshHome 'telemetry'),
                (Join-Path $DshHome 'dsh-runtimes'),
                (Join-Path $DshHome 'skills-management'),
                (Join-Path $DshHome 'dsh-market'),
                'node_modules'
            )
            if ($Repo.StartsWith($DshHome.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { $homeExDirs += $Repo }
            Invoke-Robocopy -Source $bkHome -Destination $DshHome -ExcludeDirs $homeExDirs -ExcludeFiles (Get-HomeExcludeFilePatterns) -Mirror
        } else {
            Write-Warning 'This backup has no dsh-home directory; restoring workspaces only.'
        }
        Assert-NotCancelled
        if ($wsItems.Count -gt 0) {
            Write-ToolProgress 45 'Restoring workspaces from backup ...'
        }
        foreach ($ws in $wsItems) {
            Assert-NotCancelled
            $src = Join-Path $bkPath $ws.snapshotDir
            if (-not (Test-Path -LiteralPath $src -PathType Container)) {
                throw ("Workspace backup directory missing: {0}" -f $src)
            }
            if (-not (Test-Path -LiteralPath $ws.target -PathType Container)) {
                try { New-Item -ItemType Directory -Force -Path $ws.target | Out-Null }
                catch { throw ("Cannot create workspace target {0}: {1}. Check that the drive exists and workspacePathMap is correct." -f $ws.target, $_.Exception.Message) }
            }
            Write-Host ("Restoring backup workspace: {0} <- {1}" -f $ws.target, $src)
            $wsExDirs = @(Get-WorkspaceExcludeDirs -WorkspacePath $ws.target)
            Invoke-Robocopy -Source $src -Destination $ws.target -ExcludeDirs $wsExDirs -ExcludeFiles $workspaceExcludeFiles -Mirror
        }
        if ($mapFile) {
            Assert-NotCancelled
            Write-ToolProgress 85 'Updating session workspace paths ...'
            Invoke-SessionRemap -MapFile $mapFile
        }
        $completed = $true
    } catch {
        $err = $_
        if (-not $completed -and $preBk -and (Test-Path -LiteralPath $preBk -PathType Container)) {
            Write-Warning ("Backup restore failed: {0}" -f $err.Exception.Message)
            Write-Host 'Rolling back from the automatic pre-restore backup ...'
            $script:SuppressCancel = $true
            try {
                Restore-FullBackupRaw -BkPath $preBk
                Write-Host 'Rollback complete.'
            } catch {
                Write-Warning ("Rollback failed: {0}. The pre-restore backup is still at: {1}" -f $_.Exception.Message, $preBk)
            } finally {
                $script:SuppressCancel = $false
            }
        }
        throw
    } finally {
        if ($mapFile) { Remove-Item -LiteralPath $mapFile -Force -ErrorAction SilentlyContinue }
    }

    Write-Host ''
    Write-Host 'Backup restore complete. Cache/logs/runtimes are never restored; node_modules is kept.'
    Write-Host 'Start DSH and verify sessions/memory/skills/automation. Install or update plugins from the DSH plugin market.'
    Write-ToolProgress 100 'Backup restore complete.'
    return
}

throw ("Unknown action: {0}" -f $Action)
