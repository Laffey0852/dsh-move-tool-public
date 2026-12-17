# DSH 搬家工具（Windows）

把一台电脑的 DSH 数据（会话、记忆、技能、配置、自动化任务、插件清单/配置/数据）和已登记的工程文件打包成 **快照文件夹**，复制到另一台电脑后还原，让另一台电脑接着上一台电脑的进度继续工作。也可以只选择部分对话导出成会话包，导入到任意工作区。

- **快照文件夹是核心**：不需要 Git、GitHub、GitHub Desktop 或 PowerShell 额外安装。
- **ZIP 可选**：导出时可以打包成一个 `.zip`，里面带一个顶层文件夹（解压不会散落），压缩成功后默认清理临时快照文件夹，方便用 QQ / 网盘 / U 盘传输。
- **GitHub 可选**：也可以用私有 GitHub 仓库做传输和版本管理。
- **插件**：不复制插件程序（`node_modules`）；快照带插件清单、profile 配置和插件数据，目标电脑从插件市场/DSH 安装。还原后脚本会自动尝试安装一次插件，失败不会阻断还原，可以稍后在插件市场手动装。
- **路径**：默认要求两台电脑的 `DSH_HOME` 和工程绝对路径一致；路径不同时，还原前会弹出工作区路径映射（或配置 `workspacePathMap`），工具会同步改写 `workspace.json` 与所有会话头部的 `cwd`。

## 前置条件

1. 两台电脑安装**相同版本的 DSH**（当前 `0.3.0-rc.2`）。版本不同时 `restore` 会拒绝；菜单里会提示是否用 `-Force` 强制继续（建议先统一版本），命令行可直接加 `-Force`。
2. 两台电脑的 **DSH_HOME 路径一致**（本机是 `D:\dsh-home`）。如果 A 用的是自定义 `DSH_HOME`，B 要设成同一个用户环境变量（例如 `setx DSH_HOME "D:\dsh-home"`，然后重开终端/DSH）；用默认路径时两边都保持默认 `%USERPROFILE%\.dsh` 即可。
3. 工程目录的**绝对路径一致**（例如都是 `D:\dsh-projet`）最省心。路径不同也没关系：还原前会为每个源工作区弹出目标路径映射，也可以配置 `workspacePathMap`；工具还会自动把 `workspace.json` 的工作区路径和会话日志头里的 `cwd` 改到新位置，会话不会丢。
4. Windows 自带 Windows PowerShell 5.1 即可运行脚本，不需要安装 PowerShell 7。

## 图形界面（推荐）

双击 `DSH搬家工具.exe`（或 `DSH搬家工具.bat`）打开图形界面，不需要敲命令。

- 「数据迁移」页：导出到文件夹 / 导出 ZIP、从文件夹或 ZIP 还原、安装/检查插件、查看状态、GitHub 仓库打包/还原；日志实时显示在下方。还原前会先弹出工作区路径映射和还原预览（将创建/覆盖/删除多少文件、写入多少字节），确认后才执行；运行中有进度显示，可以点「取消」请求在安全点中止。
- 「对话迁移」页：读取本机会话（包括已归档会话），勾选要导出的部分对话（子会话自动包含），导出为文件夹或 ZIP；在另一台电脑（同一台电脑也可以）选择会话包，勾选要导入的对话，填写任意目标工作区后导入。本机会话也可以勾选后点击「删除所选本机对话...」删除（先备份）。详见下方“按对话导出/迁移”。
- 「备份与回滚」页：列出全量还原前备份、导入前备份、删除前备份、恢复前安全备份；可以从选中的备份一键恢复（会话类备份只回滚会话；全量备份会先让你选择目标路径映射），也可以清理未被任何会话引用的附件共享对象（默认先预览，清理前自动备份）。
- 导出区有「仅插件模式」复选框：只备份/还原插件配置（profile）和插件数据（如 `dsh-memento/`、`image-gen/`、`llm-deepseek/`），不包含会话、自动化任务、附件、技能和工程工作区；勾选后会自动强制开启插件迁移，还原时本机的会话和工作区保持不动。
- 「路径与设置」页：可浏览修改 DSH_HOME、Profile、快照/仓库目录、默认导出目录、备份目录，以及是否自动尝试安装插件；保存后写入同目录 `dsh-backup.config.json`，其他高级键会保留。
- 还原时如果快照和本机 DSH 版本不同，会弹窗询问是否强制继续；选择「是」会自动加 `-Force` 重试。
- 导出/还原前会检测 DSH 是否运行：只弹窗一次，点「确定」或「取消」都会取消本次操作（效果相同）；请先完全退出 DSH，再重新点击一次。
- 启动 GUI 的同时会保留命令行入口：`DSH搬家工具-命令行.bat` 打开文字菜单；`DSH搬家工具.bat` 现在也打开图形界面。

## 命令行菜单（可选）

### 电脑 A：打包

1. 关闭 DSH。
2. 双击脚本目录里的 `DSH搬家工具-命令行.bat`。
3. 选 `1`（只生成快照文件夹）或 `2`（生成单个 ZIP，自动清理临时快照文件夹）。
4. 按提示输入输出目录（默认 `D:\dsh-snapshot`），选择是否迁移插件（默认 Y）。
5. 把生成的快照文件夹或 `.zip` 通过 U 盘 / QQ / 网盘复制到电脑 B。

### 电脑 B：还原

1. 关闭 DSH。
2. 把快照文件夹或 ZIP 放到电脑 B；ZIP 先解压，会得到一个顶层文件夹。
3. 双击快照文件夹（或 ZIP 解压出来的文件夹）里的 `DSH搬家工具-命令行.bat`：
   - 快照文件夹：选 `3 从快照文件夹还原`，按提示确认路径；
   - 如果只拿到 ZIP：在工具目录双击 `DSH搬家工具-命令行.bat`，选 `4 从 ZIP 还原`，输入 ZIP 路径（脚本会自动解压并找到顶层文件夹；也可以把 ZIP 解压后选 3）。
4. 脚本校验清单 → 自动备份本机旧数据 → 还原 DSH_HOME 和工作区 → 自动尝试安装插件。
5. 启动 DSH，重新填写凭据/登录（凭据不随快照传输）。

> 还原前会等待 DSH 完全退出（包括托盘和后台进程），不需要重新双击。

## 菜单功能

| 选项 | 作用 |
| --- | --- |
| `1` | 导出快照文件夹（可带插件数据） |
| `2` | 导出 ZIP（单个文件；解压后为一个顶层文件夹，自动清理临时快照文件夹） |
| `3` | 从快照文件夹还原 |
| `4` | 从 ZIP 还原（脚本自动解压到临时目录） |
| `5` | 按当前 profile 的 lockfile 安装/修复插件 |
| `6` | 查看 DSH 运行状态、DSH_HOME、快照/仓库信息 |
| `7` | GitHub 仓库模式：本机快照 + 本地提交，然后打开 GitHub Desktop 让你点 Push |
| `8` | GitHub 仓库模式：用本地仓库里的快照还原（有 GitHub Desktop 时先让你 Pull） |
| `0` | 退出 |

旧的 `1-打包.bat` / `2-还原.bat` 仍然保留，作用分别是 GitHub 打包/还原流程。一般直接用 `DSH搬家工具.exe` 图形界面即可。

## 按对话导出/迁移（可选）

「数据迁移」页是整台电脑的全量快照；如果只想迁移其中几段对话，并且希望导入后的工作区路径可以和原电脑不同，用「对话迁移」：

1. 先完全退出 DSH。
2. 在电脑 A 打开工具，切到「对话迁移」页，点「读取本机会话」，勾选要导出的对话（列表里只有可导入的根对话；它们的 subagent 子会话会自动包含）。
3. 点「导出所选到文件夹...」或「导出所选为 ZIP...」。会话包只包含所选对话的会话日志、子会话日志和引用到的附件，不包含工程文件、自动化任务、技能或插件数据。
4. 把会话包文件夹或 ZIP 复制到电脑 B（也可以 QQ / 网盘 / U 盘）。
5. 在电脑 B 打开工具，「对话迁移」页点击「选择会话包文件夹...」或「选择会话包 ZIP...」，勾选要导入的对话。
6. 在“目标工作区目录”选择或输入电脑 B 上的任意绝对路径（不存在会询问是否创建），可以另填“工作区名称”。点「导入所选对话」。
7. 导入前在「移动 / 复制」中选择模式：
   - **移动**：保持原会话 ID，并把该会话从旧工作区移到目标工作区。如果本机已经存在同一会话 ID（例如在同一台电脑上换工作区），需勾选「移动时覆盖本机同 ID 会话（会先备份）」；不勾选则冲突时报错并保持原会话不变。
   - **复制**：为包内对话生成新的会话 ID 后复制到目标工作区，原对话（含旧工作区里的那一份）保持不变，无需覆盖；适合在同一台电脑上保留原对话并另开一份。
8. 导入完成后启动 DSH，在目标工作区即可看到对话并继续。会话头中的 `cwd` 以及 `workspace.json` 会改为目标工作区路径，所以不再要求两台电脑路径一致；历史消息、标题和附件内容会保留。

### 删除本机对话

DSH 官方界面没有删除对话的入口，工具里提供了一个带备份的删除功能：

1. 先完全退出 DSH。
2. 在「对话迁移」页点「读取本机会话」，列表会显示本机所有可迁移的根对话（**归档的对话也会显示**，标题和状态可在列表/日志中辨认）。
3. 勾选要删除的对话，点击列表右下方的「删除所选本机对话...」，确认后执行。
4. 删除会同时移除其 subagent 子会话目录，并从 `workspace.json` 的所有工作区 `sessionIds`、归档列表 `archivedSessionIds`、置顶列表 `pinnedSessionIds` 中清除引用；删除前自动备份到 `backupDir\session-deletes\<时间戳>\`（默认 `%LOCALAPPDATA%\dsh-git-backup\backups\session-deletes\`），包含原 `workspace.json`、被删会话目录和 `delete-manifest.json`。
5. 共享附件对象不会删除（其他对话可能还在引用）；旁支/回退等作为独立根对话列出的会话不会自动跟随父对话删除，需要单独勾选。删除完成后重新读取列表即可。

### 备份与回滚 / 清理附件

1. 打开「备份与回滚」页，点「读取/刷新」列出当前备份目录下的备份：
   - 全量备份（`backups\<时间戳>`，或旧布局 `backups\backups\<时间戳>`）
   - 导入前备份（`session-imports`）
   - 删除前备份（`session-deletes`）
   - 恢复前安全备份（`session-restores`）
2. 选中一条备份，点「从所选备份恢复...」。会话类备份只恢复会话目录和 `workspace.json`；全量备份会先弹出工作区路径映射，并要求如常先退出 DSH，恢复前还会自动为当前状态再备份一份安全副本。
3. 「清理未引用附件...」只处理 `attachments\v1` 下没有被任何会话日志或 DSH_HOME 内其他数据引用的共享对象：先显示数量、字节和示例，确认后才删除，删除前同样自动备份到 `attachment-cleanup\<时间戳>`。仍被引用的附件不会被触碰。

命令行等价用法（脚本在同目录）：

```powershell
# 查看本机可迁移的根对话（结果写到 JSON，方便查看标题和 ID）
.\dsh-session-move.ps1 list -ListFile D:\sessions.json

# 导出选中的对话到文件夹，或加 -Zip 导出为单个 ZIP
.\dsh-session-move.ps1 export -SessionIds session-11111111-1111-1111-1111-111111111111,session-22222222-2222-2222-2222-222222222222 -OutDir D:\session-package
.\dsh-session-move.ps1 export -SessionIds session-11111111-1111-1111-1111-111111111111 -OutDir D:\session-package -Zip

# 查看会话包里有哪些根对话
.\dsh-session-move.ps1 list-bundle -BundlePath D:\session-package.zip -ListFile D:\bundle.json

# 导入到任意工作区（路径不存在时要先创建，工具 GUI 会自动询问创建）
.\dsh-session-move.ps1 import -BundlePath D:\session-package.zip -TargetWorkspace E:\work\my-project -WorkspaceTitle "我的工作区"

# 本机在同一 DSH_HOME 内换工作区：移动（覆盖同 ID）或复制（生成新 ID）
.\dsh-session-move.ps1 import -BundlePath D:\session-package -TargetWorkspace E:\work\my-project -Mode Move -Overwrite
.\dsh-session-move.ps1 import -BundlePath D:\session-package -TargetWorkspace E:\work\my-project -Mode Copy

# 删除本机选中的对话（会先备份）
.\dsh-session-move.ps1 delete -SessionIds session-11111111-1111-1111-1111-111111111111

# 查看备份并恢复（会话备份或全量备份）
.\dsh-session-move.ps1 list-backups -ListFile D:\backups.json
.\dsh-session-move.ps1 restore-backup -BackupPath D:\backups\session-deletes\20261217-120000
.\dsh-session-move.ps1 restore-backup -BackupPath D:\backups\20261217-120000 -PathMapFile D:\map.json

# 清理未引用附件（默认预览，加 -Apply 才实际删除并先备份）
.\dsh-session-move.ps1 cleanup-attachments
.\dsh-session-move.ps1 cleanup-attachments -Apply
```

其他参数：`-DshHome`（默认当前 DSH_HOME）、`-RootIdsFile`（从文件读取要导入的根对话 ID，每行一个）、`-Mode Move|Copy`（默认 `Move`；`Copy` 会生成新会话 ID 且不改动原会话）、`-Overwrite`（移动模式下覆盖同一会话 ID）、`-NoBackup`（不备份；导入/删除时不创建备份）、`-ConfigPath`（指定配置文件）。导入前会自动把本机 `workspace.json` 和将被覆盖的会话日志备份到配置的 `backupDir` 下的 `session-imports\`（默认 `%LOCALAPPDATA%\dsh-git-backup\backups\session-imports\`）；删除前会把 `workspace.json` 和被删会话目录备份到同一 `backupDir` 下的 `session-deletes\`。

注意：

- 会话包和整机快照是两套功能；会话包不会迁移工程文件、记忆数据库、全局技能、自动化任务或插件，那些仍用「数据迁移」页处理。
- 「复制」会为根对话和随行的子会话生成新的会话 ID，并让子会话指向新的根对话；原对话保持不变。复制后的两份对话彼此独立，后续不会自动同步。
- 同一段对话同一时间只在一台电脑上继续，避免两边各自产生不同历史后再互相覆盖。
- 会话日志格式和 DSH 版本相关，建议两台电脑使用相同版本的 DSH。

## 快照里有什么

```
<快照>/
  dsh-home/
    sessions/                 会话历史（*.jsonl.zstd）
    storages/                 workspace.json、schedule.json（自动化任务）等
    skills/                   技能
    profiles/<profile>/       package.json、pnpm-lock.yaml、cordis*.yml、插件配置
    attachments/              附件
    dsh-memento/ image-gen/ llm-deepseek/ ...   各插件的数据目录
  workspaces/<盘符>/<路径>/    已登记的工程目录
  manifest.json               每个文件的大小、SHA-256、时间、DSH 版本
  plugins-manifest.json       插件清单、版本、来源、安装/手动安装命令
  skills-manifest.json        技能清单
  dsh-git-backup.ps1          主脚本
  dsh-oneclick.ps1            菜单脚本
  dsh-gui.ps1                 图形界面脚本
  dsh-session-move.ps1        按对话导出/导入脚本
  dsh-session-helper.js       会话包读写 Node 助手
  DSH搬家工具.exe             图形界面启动器
  DSH搬家工具.bat             图形界面入口（备用）
  DSH搬家工具-命令行.bat      文字菜单入口
  README.md
```

### 默认不打包

- 凭据：`.credentials.yaml`、`.credentials*`、`.env`、`.env.*`、`*.pem`、`*.key`、`.npmrc`、`.netrc`、`id_rsa`、`id_ed25519` 等
- 运行产物：`cache/`、`logs/`、`telemetry/`、`dsh-runtimes/`
- 可重建内容：`profiles/<profile>/node_modules/`、`dsh-market/`、`skills-management/`、`ds-harness-remote/`、`dsh-im-connect/`
- 工程目录默认排除：`.git/`、`node_modules/`、`.godot/`、`__pycache__/`、`.venv/`、`venv/`、`.cache/`
- 工程目录默认排除的敏感文件：`.env`、`.env.*`、`*.pem`、`*.key`、`*.p12`、`*.pfx`、`.npmrc`、`.netrc`、`id_rsa`、`id_ed25519`、`dsh-backup.config.json`、`Thumbs.db`、`.DS_Store`

凭据不会同步，需要在电脑 B 重新登录或填写 API Key。

### 插件怎么处理

- 不复制插件程序目录（`node_modules` 不打包）。
- 打包其清单、profile 配置（`package.json`、`pnpm-lock.yaml`、`cordis*.yml`）和插件数据，例如 `dsh-memento/`、`image-gen/`、`llm-deepseek/` 等。
- 目标电脑还原文件后，脚本默认执行一次：
  `dsh plugin --profile desktop install --frozen-lockfile`
  （自动设置 `CI=true` 以避免 pnpm 的非交互报错；需要网络，插件从 GitHub/npm 拉取）。
- 安装失败或没网时，还原仍会完成；稍后可以：
  - 在菜单选 `5` 重试；或
  - 打开 DSH 的插件市场手动安装 `plugins-manifest.json` 里的插件；或
  - 让 DSH 界面自行安装。
- 如果导出时选择**不迁移插件**（`-SkipPlugins`），快照只包含核心 DSH 数据；还原时会保留电脑 B 现有的插件配置和数据，不会自动安装插件，也不会删除 B 的插件。新电脑首次使用建议迁移插件。

## 命令行用法

```powershell
cd D:\dsh-projet\dsh-git-backup

# 导出快照文件夹（不需要 Git）
.\dsh-git-backup.ps1 export -OutDir D:\dsh-snapshot

# 导出为单个 ZIP（默认删除快照文件夹，只保留 D:\dsh-snapshot.zip）
.\dsh-git-backup.ps1 export -OutDir D:\dsh-snapshot -Zip

# 如果压缩后还想保留快照文件夹
.\dsh-git-backup.ps1 export -OutDir D:\dsh-snapshot -Zip -KeepFolder

# 导出但不迁移插件（目标电脑保留现有插件）
.\dsh-git-backup.ps1 export -OutDir D:\dsh-snapshot -SkipPlugins

# 仅备份插件配置和插件数据（不含会话、自动化、技能和工程工作区）
.\dsh-git-backup.ps1 export -OutDir D:\dsh-plugins -PluginsOnly

# 从快照文件夹还原（先完全退出 DSH）
.\dsh-git-backup.ps1 restore -Repo D:\dsh-snapshot

# 还原前预览（只读，不修改本机）；工作区路径映射文件是扁平 JSON
.\dsh-git-backup.ps1 preview-restore -Repo D:\dsh-snapshot -PathMapFile D:\map.json -PreviewFile D:\preview.json

# 带路径映射还原（会同步改写 workspace.json 和会话头部 cwd）
.\dsh-git-backup.ps1 restore -Repo D:\dsh-snapshot -PathMapFile D:\map.json

# 从全量本地备份回滚
.\dsh-git-backup.ps1 restore-backup -BackupPath "$env:LOCALAPPDATA\dsh-git-backup\backups\20261217-120000"

# 只从快照还原插件（不碰本机的会话、自动化、技能和工程工作区）
.\dsh-git-backup.ps1 restore -Repo D:\dsh-snapshot -PluginsOnly

# 只比较差异，不修改本机
.\dsh-git-backup.ps1 check -Repo D:\dsh-snapshot

# 单独安装/修复插件
.\dsh-git-backup.ps1 install-plugins

# 查看状态
.\dsh-git-backup.ps1 status -Repo D:\dsh-snapshot
```

`restore` 默认会在文件还原后自动尝试安装插件；不想自动安装可加 `-SkipPluginInstall`。

### 参数速查

| 参数 / 动作 | 说明 |
| --- | --- |
| `export` | 生成快照文件夹，不需要 Git |
| `push` | 快照 + Git 提交（有远端时推送） |
| `init` | 初始化 Git 仓库并设置 `origin` |
| `check` | 只比较快照和本机，不改文件 |
| `restore` | 先备份本机，再用快照还原 |
| `preview-restore` | 只读预览还原将创建/覆盖/删除的文件（`-PreviewFile` 可保存 JSON） |
| `restore-backup` | 从本地全量备份目录回滚 |
| `status` | 显示状态、快照/仓库和工程信息 |
| `install-plugins` | 用还原出的 profile lockfile 安装插件 |
| `-OutDir` | `export` 的输出目录 |
| `-Zip` | `export` 生成 `<OutDir>.zip`（内含一个顶层文件夹 <OutDir 名称>；成功后删除快照文件夹） |
| `-KeepFolder` | 与 `-Zip` 连用，压缩后保留快照文件夹 |
| `-SkipPlugins` | 导出/推送时不包含插件配置和数据 |
| `-PluginsOnly` | 仅导出/还原插件配置和插件数据（不含会话、自动化、技能和工程工作区；不能与 `-SkipPlugins` 同用） |
| `-SkipPluginInstall` | 还原后不自动安装插件 |
| `-Repo` | 快照文件夹或 Git 仓库目录 |
| `-Pull` | `restore`/`check` 前先 `git pull --ff-only` |
| `-NoBackup` | 还原前不备份本机 |
| `-Force` | 忽略 DSH 版本不一致 |
| `-AllowRunning` | 跳过“DSH 正在运行”检查（不建议） |
| `-AllowSecrets` | 出现疑似密钥时仍继续提交（Push 模式） |
| `-NoPush` | 只做本地快照和提交，配合 GitHub Desktop 上传 |
| `-PathMapFile` | 工作区路径映射 JSON（源路径→目标路径）；用于 `preview-restore` / `restore` / `restore-backup` |
| `-PreviewFile` | `preview-restore` 将预览结果写入该 JSON 文件 |
| `-BackupPath` | `restore-backup` 要恢复的本地全量备份目录 |

## 配置文件（可选）

在脚本同目录新建 `dsh-backup.config.json`（示例见 `dsh-backup.config.example.json`）：

```json
{
  "repo": "",
  "exportDir": "D:\\dsh-snapshot",
  "dshHome": "",
  "branch": "main",
  "remoteUrl": "",
  "profile": "desktop",
  "backupDir": "",
  "autoInstallPlugins": true,
  "workspaceExcludeDirs": [".git", "node_modules", ".godot", "__pycache__", ".venv", "venv", ".cache", ".dsh-tmp"],
  "workspaceExcludeFiles": [".env", ".env.*", "*.pem", "*.key", "*.p12", "*.pfx", ".npmrc", ".netrc", "id_rsa", "id_ed25519", "dsh-backup.config.json", "Thumbs.db", ".DS_Store"],
  "workspacePathMap": {},
  "extraWorkspaces": []
}
```

- `repo` / `dshHome` / `branch` / `profile` / `backupDir` 留空使用默认值。
- `exportDir` 是菜单里导出快照的默认目录（默认为 `D:\dsh-snapshot` 或 `%USERPROFILE%\dsh-snapshot`）。
- `autoInstallPlugins` 控制还原后是否自动尝试安装插件（默认 `true`）。
- `workspacePathMap`：两台电脑工程路径不同时的替换表，例如 `{"D:\\projectA":"E:\\projectA"}`。
- `extraWorkspaces`：未被 `workspace.json` 登记、但想一起备份的目录。
- 想连同某工程的 `.git` 历史一起备份：从 `workspaceExcludeDirs` 里去掉 `.git`（快照会变大）。
- 这个配置文件属于本机配置，已默认排除，不会进快照。

## 可选：用 GitHub 私有仓库同步

完全不使用 GitHub 也能用「导出/还原」；想留版本历史或通过 GitHub 传输时：

### 电脑 A

1. 在 GitHub 创建**空的私有仓库**（不要勾选 README、.gitignore、License）。
2. 首次初始化（只需一次）：

```powershell
cd D:\dsh-projet\dsh-git-backup
.\dsh-git-backup.ps1 init -Repo D:\github-repository\dsh-backup-data -RemoteUrl https://github.com/<账号>/<私有仓库>.git
```

3. 日常打包（完全退出 DSH 后）：

```powershell
.\dsh-git-backup.ps1 push -Repo D:\github-repository\dsh-backup-data
```

使用 `-NoPush` 则只生成快照并在本地提交，然后打开 GitHub Desktop 点 **Push origin**：

```powershell
.\dsh-git-backup.ps1 push -Repo D:\github-repository\dsh-backup-data -NoPush
```

也可以直接双击菜单 `7` / `1-打包.bat`。

### 电脑 B

克隆仓库（例如 `D:\github-repository\dsh-backup-data`），完全退出 DSH 后：

```powershell
cd D:\github-repository\dsh-backup-data
.\dsh-git-backup.ps1 restore -Pull
```

有 GitHub Desktop 时先在 GitHub Desktop 里点 **Fetch/Pull origin**，再在工具里选 `8` 还原，或直接运行 `restore`（不带 `-Pull`）。GitHub Desktop 克隆下来的仓库目录里已经有 `DSH搬家工具.bat`；如果快照更新了，先 Pull 再还原。

GitHub 仓库模式下的 `push` 前会做密钥扫描：高危模式（GitHub token、私钥等）默认阻止提交；`password: "..."` 这类低置信度赋值只警告。若确认是误报且仓库是私有仓库，可加 `-AllowSecrets`。单个文件 ≥95 MB 时 GitHub 会拒绝，`push` 会提前报错；>45 MB 会警告，可在 `workspaceExcludeDirs` / `workspaceExcludeFiles` 里排除。

## 还原时会发生什么

1. 校验快照内每个文件的大小和 SHA-256 与 `manifest.json` 一致（下载不完整或换行符被改动会在这里报错）。
2. 如果 DSH 在运行，等待关闭（或用 `-AllowRunning` 跳过检查，不建议）。
3. 把本机现有数据备份到 `%LOCALAPPDATA%\dsh-git-backup\backups\<时间>`（保留最近 3 份）。
4. 如果配置/映射指定了工作区目标路径，会话日志头部的 `cwd` 和 `workspace.json` 中的工作区路径会同步改写；会话目录也移动到新的 projectKey 下。
5. 镜像覆盖 `DSH_HOME`（保留本机凭据、缓存、日志、`node_modules` 等排除内容）和全部登记的工作区（保留 `.git`、`.env`、`node_modules`、工作区配置文件等排除内容）。
6. 自动尝试按还原后的 lockfile 安装插件。
7. 提示重新填写凭据；启动 DSH 检查会话/记忆/技能/自动化任务。

还原过程中如果失败或用户请求取消，脚本会自动尝试用还原前的备份回滚；`backup-info.json` 记录备份来源与工作区路径，备份管理器可以一键回滚。

注意：还原是**镜像**语义——快照里没有、且不在排除列表里的本机数据会被删除（DSH_HOME 和工作区都是），先自动备份可以回滚。因此接力规则始终是：**用完先导出/打包，到另一台电脑先还原**；同一时间只让一台电脑修改数据，避免两边同时产生新会话/文件。

## 关于会话、记忆、自动化

- **会话**：`sessions/` 原样恢复，会话 ID、历史消息和工程归属不变，从同一路径打开即可接着聊。
- **部分对话迁移**：只想带走几段对话时用「对话迁移」页（或 `dsh-session-move.ps1`），可把所选对话导入到另一台电脑的任意工作区路径，不必和原路径一致；导入后 `workspace.json` 和会话头 `cwd` 会指向新工作区，原会话 ID 不变。
- **记忆**：`dsh-memento/`、`storages/`、`llm-deepseek/`、`skills/` 等随 DSH_HOME 一并恢复。
- **自动化**：`storages/schedule.json` 会恢复，任务引用同一路径下的会话。不要在两台电脑同时运行同一批定时任务，否则可能重复触发。
- **技能**：`dsh-home/skills/` 随快照恢复；市场来源的技能若依赖 `skills-management/` 元数据，需要在目标电脑重新从市场安装（清单见 `skills-manifest.json`）。
- **插件**：程序目录不复制，按上面的插件规则在目标电脑安装。

## 其他注意

- 这是快照式迁移/备份，不是实时双向同步；以最后一次导出的快照为准。
- 空目录和 Windows ACL 不会随快照还原；权限按目标电脑默认继承。
- ZIP 解压出来的目录没有 `.git`，不能直接用于 `push` 上传；之后要反向打包，请安装 GitHub Desktop 克隆仓库，或在 B 上重新用导出功能传到 A。
- 不要把快照和私有仓库公开；即使私有仓库，也建议只保存必要的工程数据。
- 脚本会固定 Git 仓库的 `.gitattributes` 为 `* -text`，避免 Git 改写 Windows 文本换行符导致还原时 SHA-256 大面积报 changed。
