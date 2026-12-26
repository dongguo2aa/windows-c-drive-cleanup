---
name: windows-c-drive-cleanup
description: 当用户要求清理 C 盘、释放 Windows 系统盘空间、排查 C 盘大文件，或把大文件、缓存、用户级程序转存到其他盘时使用。覆盖只读盘点、可重建缓存清理、校验后复制加目录联接的透明转存，以及 70/100 GB 空间目标。
disable-model-invocation: true
user-invocable: true
---

# Windows C 盘清理与安全转存

目标：在**不丢个人数据、不破坏已安装软件**的前提下，把 C 盘可用空间提升到用户要求的档位。常见要求是 ≥70 GB、理想 ≥100 GB。先测量再操作；清理缓存和转存大目录是两种不同授权，不要混为一谈。

> **v1.2.0 补强**：脚本外命令同样受红线约束（不得自行清理安装临时目录、失败副本或手工建/删 junction）；需要撤销已转存目录时见 §6，撤销同样需要独立的用户确认。

> **调用权限红线（v1.1.0 起强制）**：本 Skill 是全局索引中的**仅用户可调用**条目。它不出现在模型技能目录里，模型不能通过 `skill` 工具主动加载。只有用户在输入框用 `/windows-c-drive-cleanup` 明确发起时才会注入本说明。**一次调用只授权只读盘点与预览；任何删除、转存、建立/删除 junction 都必须先把预览结果给用户，并等用户在后续消息中明确确认后才能传 `-Execute`。** 用户没有确认时，只能继续只读或停止。脚本层的硬限制见 [references/REDLINES.md](references/REDLINES.md)；不要修改脚本或权限配置去绕过红线。

## 硬性规则（动手前先读）

1. **调用本技能只授权只读盘点与预览，不等于授权删除。** 任何写入动作都需要用户在看过预览后另行明确确认。用户只问方案或容量时，只做只读盘点并汇报。
2. **个人数据默认只搬不删。** 照片、视频、文档、录屏、聊天数据库、游戏存档、回收站内容一律不删。回收站含个人材料时不要清空。
3. **不删系统关键文件。** `pagefile.sys`、`hiberfil.sys`、`WinSxS`、`Windows\Installer`、`Program Files`、`ProgramData` 中的安装数据库不能当垃圾删。不要手删 WinSxS；需要管理员权限的 DISM 清理只作为可选建议。
4. **不绕过 ACL，不结束用户正在使用的应用来强行搬迁。** 受保护/占用文件删除失败就跳过并记录。非管理员会话通常无法写 `C:\Program Files`、`C:\Program Files (x86)`、`C:\ProgramData\Microsoft\VisualStudio`；直接报告限制，不要尝试提权或改所有权。
5. **转存仅限当前未运行的用户级目录。** 先查进程（名称可能和目录名不一致，如 `Weixin`、`WeChatAppEx`、`WorkBuddy-app`）。正在运行的微信、QQ、Chrome、Codex、DSH、厂商服务的活跃数据不要动。聊天记录多数本来就在其他盘，先查再决定；不要为了腾空间强移聊天数据库。
6. **只用 NTFS 目录联接（junction）到本机固定 NTFS 盘。** 不要用网络盘、U 盘、exFAT，也不要对 `C:\` 或整个用户目录做联接。目标盘要有充足余量（至少待搬数据 + 20 GB 更稳妥）。
7. **任何批量删除/搬迁先预览，后执行。** 长任务放后台并记录状态；中途失败先盘点现场，不能盲目重跑覆盖。
8. **脚本在 Windows PowerShell 5.1 下要用进程级执行策略运行**：`powershell.exe -NoProfile -ExecutionPolicy Bypass -File "<skill-base>\scripts\..."`。不要改用户全局执行策略。
9. **红线由脚本硬拒绝，不靠模型自觉，且同样约束脚本外的命令。** 不得修改/替换脚本、计划或环境变量来绕过路径白名单、禁止目录、活动进程检查、同盘拒绝和反解析点检查；如被拒绝，直接报告原因，不得换用其他命令（包括 `Rename-Item`、`Remove-Item`、`rd`、手工建/删 junction、改 ACL）达到同样目的。

## 流程

### 0. 明确目标，测量起点

- 记下用户目标（例如 ≥70 GB、最好 100 GB）、当前时间、已获授权范围。
- 只读获取容量、健康状态、文件系统与盘符：

```powershell
Get-Volume | Where-Object DriveLetter -in @('C','D','E') |
  Select-Object DriveLetter,FileSystemLabel,FileSystem,HealthStatus,
    @{n='SizeGB';e={[math]::Round($_.Size/1GB,2)}},
    @{n='FreeGB';e={[math]::Round($_.SizeRemaining/1GB,2)}}
```

- 需要净增 `目标可用 − 当前可用`。**留 4–5 GB 余量**：缓存会再生，后台更新可能吃空间（实测清理后 2 小时内可用空间能回落约 3 GB）。目标 100 GB 时，最好计划到 103–105 GB。
- 选空间最多的本机 NTFS 盘作为目的地（实测 D 盘余量 389 GB，适合作为大文件/应用数据仓库）。

### 1. 只读盘点

- **不要直接用 `Get-ChildItem -Recurse` 的总和当物理占用**：它可能重复计入已有 junction，硬链接也会重复统计。统计候选目录请用不跟随重解析点的遍历（两个脚本内部已实现；预览结果会报告文件数、字节数，转存结果还含 `Reparse` 计数）。
- 查大目录：`C:\` 顶层、`C:\Users\<user>`、`AppData\Local`、`AppData\Roaming`、`C:\Program Files*`、`C:\ProgramData`、`C:\Users\Public`。看最后写入时间、文件类型和目录名。
- 查已有联接：`Get-Item -LiteralPath $p -Force | Select-Object Attributes,LinkType,Target`。属性含 `ReparsePoint` 的目录可能已经把数据放在 D/E 盘；不要重复搬，也不要在统计 C 占用时把目标大小算进去。
- 查运行中程序：`Get-Process` 取名称和路径，再用 `Get-CimInstance Win32_Process | Select-Object Name,ExecutablePath,CommandLine` 搜索候选路径关键字。名字匹配不上时看可执行文件路径和命令行。
- 聊天记录常见位置：`~\Documents\xwechat_files`、`~\Documents\WeChat Files`、`Tencent Files`，但也可能已被设置到 `E:\xwechat_files`、`E:\WeChat Files`、`D:\Tencent Files` 等。记录“已在其他盘”的结论，不要重复迁移。
- 给候选分类：

| 类别 | 典型例子 | 处理 |
|---|---|---|
| 可重建缓存 | 着色器缓存、npm/pip 缓存、崩溃转储、安装器下载缓存、24 小时前的用户 Temp | 可清理；脚本已列入白名单 |
| 可转存的大块冷数据 | 游戏录像/视频、非活跃开发环境/缓存、旧版应用数据 | 校验复制 + junction |
| 活跃数据 | 正在运行的微信/QQ、浏览器配置、当前 IDE、DSH/WorkBuddy 自身状态 | 不碰 |
| 机器级安装 | `Program Files`、`Windows`、`ProgramData` 安装数据库 | 无管理员权限不动；不要手搬 |

### 2. 第一轮：安全清理可重建缓存

先预览（默认只读），看 eligible 文件数/大小、失败数，再决定执行：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "<skill-base>\scripts\clean-known-caches.ps1" `
  -ResultPath .\c-drive-cleanup-preview.json
# 确认后：
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "<skill-base>\scripts\clean-known-caches.ps1" `
  -Execute -TempAgeHours 24 -ResultPath .\c-drive-cleanup-result.json
```

脚本只清理由 allow-list 指定的可再生缓存：早于阈值的用户 Temp、DirectX/NVIDIA 着色器缓存、npm/pip 缓存、崩溃转储、Google 更新包缓存、NVIDIA OTA 下载物/旧安装包缓存。只删内容不删目标根目录；不跟随/不删除重解析点；被占用文件计入失败并跳过。浏览器活跃配置、聊天数据库、回收站不在范围内。

- 实测一轮清理可释放约 24.6 GB（19.84 → 44.41 GB 可用）。
- 用户 Temp 只清早于 24 小时的文件；正在运行的安装器/VSCode 等最近写入的临时文件可能很多，不要为凑数强删。
- 执行后重新读 `Get-Volume C`。脚本 JSON 里有逐项 `DeletedBytes`、`FailedFiles`、`ActualFreedBytes`。
- 脚本外若发现残留安装临时目录（例如无进程占用、长时间不再写入的 Visual Studio 安装临时目录），**只记录路径、大小、最后写入时间与关联进程并汇报给用户**，由用户决定是否自行删除。不得在本技能流程中用 `Rename-Item`、`Remove-Item` 等脚本外命令做无锁探测并删除，这属于绕过白名单红线。

### 3. 需要更多空间时：选择转存候选

按“收益大、风险低、非活跃”排序：

1. **大媒体/录屏**：如 `C:\Users\<user>\Videos` 的游戏高光，一次可搬 20–30 GB。`Videos`、`Pictures` 在计划里必须设 `"fullHash": true`（否则硬拒绝），脚本会对每个文件做 SHA-256。
2. **非活跃的大型用户级工具缓存**：如 `.gradle`、`.vscode`、`.lingma`、`.qoder-cn`、`.p2`、用户目录下 Python（`AppData\Local\Programs\Python`）、Android Studio/JetBrains 缓存、`C:\Users\Public\<非个人工具目录>`。当前没在运行的才搬。含凭据的目录（`.ssh`、`.gnupg`、`.aws`、`.config`、`.dsh`、`.codex`、`.workbuddy`、`.cache`、`.openscience`）一律拒绝。
3. **非活跃应用缓存**：如 `AppData\Local\bililive`、`AppData\Local\JetBrains`、`AppData\Local\Meitu`、`AppData\Local\TslGame`、`AppData\Local\BambuStudio`、`AppData\Roaming\BambuStudio`、`AppData\Roaming\Hujiang`、`AppData\Local\Programs\qq-play` 等。微信/QQ/钉钉/飞书等通信与聊天数据目录一律拒绝；活跃应用数据库不动。
4. **不要选的**：正在运行程序的目录、`Steam\htmlcache` 等含受 ACL 保护的 `WidevineCdm` 的目录、`Lenovo` 正在运行的服务数据、`C:\Windows` 下任何目录、`ProgramData\VisualStudio` 安装数据库。`WeGame` 因受保护子目录拒绝访问已实测不可整套搬。
5. 对每个候选记录预期大小、文件数、关联进程、最后修改时间；总计取**逻辑大小**并预留缓冲（硬链接会缩水，见下）。

### 4. 生成计划、预览、执行转存

在工作区写一个 UTF-8 JSON 计划（不要写到技能目录）：

```json
[
  { "name": "Videos", "path": "C:\\Users\\<user>\\Videos", "fullHash": true },
  { "name": "Gradle cache", "path": "C:\\Users\\<user>\\.gradle", "fullHash": false }
]
```

- `path` 必须是绝对路径、已存在、是目录；目录内不能含重解析点（脚本会报错拒绝处理）。`name` 用于日志，建议英文短名。**允许的源路径由脚本硬编码红线强制（见 `references/REDLINES.md`）：系统目录、个人文档/媒体、凭据、聊天与通信数据等一律硬拒绝；被拒绝就停止并报告，不要改路径重试或换工具绕过。**
- 默认目标是 `D:\C-Drive-Offload`，可 `-DestinationRoot` 指定其他专用子目录。脚本会保留相对 C 的路径并集中存放，如 `D:\C-Drive-Offload\Users\<user>\Videos`。**不要把目的地设为盘符根目录。**

先预览：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "<skill-base>\scripts\relocate-to-other-drive.ps1" `
  -PlanPath .\relocation-plan.json -DestinationRoot D:\C-Drive-Offload `
  -ResultPath .\relocation-result.json
```

确认 `Mode=preview`、无 `failed`、总大小合理。然后后台执行（几十 GB 可能几分钟到几十分钟，别用一次性工具超时硬等；记录 job id 并分段取输出）：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "<skill-base>\scripts\relocate-to-other-drive.ps1" `
  -PlanPath .\relocation-plan.json -DestinationRoot D:\C-Drive-Offload `
  -ResultPath .\relocation-result.json -Execute
```

脚本对每个目录执行：

1. 不跟随重解析点遍历源目录，建立 `相对路径 → 长度|最后写入时间(UTC ticks)` 清单；
2. `robocopy` 复制数据/属性/时间戳 + 保留可读的 NTFS ACL；目标盘余量不足或源含重解析点则拒绝；
3. 比较源/目标清单的每个相对路径、文件数、总字节、大小、时间戳；`fullHash` 再做全量 SHA-256；
4. 源目录改成同级 `.__dsh_moving__` 备份 → 在原路径建指向 D 的 junction → 经原路径重新遍历核对 → 成功后才删除备份；
5. 写回逐项目结果 `relocation-result.json`（status：`moved` / `moved_with_residue` / `already_moved` / `failed` / `preview`）。

**中途被中断时先盘现场，不要直接断言失败：**

- 读 `relocation-result.json` 的 `UpdatedAt` 和最后完成的 `Index`；`Get-Item` 每个源路径看是目录还是 ReparsePoint junction；`Test-Path` 目标路径、`Get-ChildItem` 查 `.__dsh_moving__` 备份。
- 源已是指向目标 D 的 junction：已成功，可重跑脚本（会报告 `already_moved` 并跳过计数）。
- 源正常、目标不存在、无备份：还没开始或已回滚，可重跑。
- 源正常、目标已存在：可能是复制中断留下半成品。**不要直接覆盖或盲删**；确认源完整后，删除/移走不完整目标再重跑（或人工核验续传）。
- 存在 `.__dsh_moving__` 备份但原路径不存在：junction 创建失败且回滚也可能失败，立即停止，优先把备份改回原位，保留 D 副本。
- 脚本对多个目标逐个按顺序处理；被杀时可能当前目标没有记录，后续目标未执行。依据索引从下一个未完成目标重新规划（或保留完整计划让 `already_moved` 自动跳过）。

### 5. 完成验证与收尾

- `Get-Volume C` 确认实际可用空间；同时看脚本 `ActualFreedBytes`（工具期间其他程序也会写盘，与脚本删除量可能略有差异）。
- 校验所有成功项：源路径应为 `ReparsePoint` junction，`Target` 等于预期 D 路径；目标确实存在；抽查经原路径能读到文件。脚本已逐项复走清单，但汇报前独立确认一次更稳妥。
- 检查失败项和备份残留。**不要把失败副本或残留当成"顺手清理"的目标**：向用户报告具体路径、大小和处理建议，由用户明确确认后再单独处理；源目录此时仍完整。只有在用户明确确认某残留属于本次复制出的半成品时，才可清理 D 上对应副本。
- 如果仍低于目标：可再做一轮白名单清理或补几个安全的非活跃目录。**绝不能为追数字去删个人文件/回收站/系统文件。** 达不到就如实报告差额和可选方案（管理员磁盘清理、DISM、关闭休眠等需用户自行决定）。
- 在目的地根放 `README.txt`，说明“数据实际在此，C 盘原路径是 junction，勿改名/移动/删除/格式化 D 盘”。不要把这个 README 写到 C 的 junction 源路径里（除非确认不会覆盖）。
- 给用户最终报告：清理前/后可用空间、转存逻辑总量与文件数、主要类别、实际释放、失败/保留项、D 盘位置及注意事项。重要个人数据仍建议独立备份。

### 6. 撤销转存（把 junction 还原为真实目录）

用户日后想把已转存的目录搬回 C 盘时，按以下顺序操作；**撤销属于新的写入授权，必须先展示计划并获得用户明确确认，本技能的两个脚本都不执行撤销**：

1. 用 `Get-Item -LiteralPath <源路径> -Force | Select-Object Attributes,LinkType,Target` 确认它是 junction 且 `Target` 指向 `D:\C-Drive-Offload\...`；确认 C 盘剩余空间能容纳实际数据（逻辑大小 + 缓冲）。
2. **禁止对 junction 使用 `Remove-Item -Recurse` 或 `rd /s /q`**：这类命令可能穿透链接删掉 D 盘真实数据。只删除链接本身：`cmd /c rmdir "<源路径>"`，或 `Remove-Item -LiteralPath "<源路径>" -Force`（**不加 `-Recurse`**）。
3. 若第 2 步提示目录非空/被占用，立即停止并排查占用进程，不要改用强制删除或改 ACL。
4. 链接删除后，把 D 盘对应目录整体移回原路径，并对比文件数与总字节数。
5. 复核原路径已是普通目录、D 盘目标已不存在、应用可正常读写；最后才考虑删除目的地根目录的 `README.txt`。

## 本机实测校准（2026-12-25，v1.0.0 历史记录）

> **仅作背景，不是计划模板**：以下目录清单来自 v1.0.0 时期的实测。自 v1.1.0 起，其中涉及的聊天/通信/凭据类目录已被脚本硬拒绝；当时完成的 junction 只返回 `already_moved`，不得据此为新计划挑选目录。

- 第一轮安全缓存清理：19.84 → 44.41 GB（删除 24.586 GB、51,783 文件）。
- 转存 27 个目录：逻辑 63.461 GB、438,064 文件；C 盘 44.41 → 103.55 GB，**实际净增 59.14 GB**。逻辑量大于实际增量：`.openscience` 含硬链接，逻辑 7.461 GB 只实际多出约 3.88 GB。另有后台 VS 更新临时目录占用、随后清理约 2.73 GB。
- 成功（v1.0.0 历史，含现已硬拒绝的目录，勿照搬）：`Videos`（346 文件全部 SHA-256 一致）、`.openscience`、`C:\Users\Public\TongYuan`、`.gradle`、`.vscode`、Doubao User Data、bililive、Android Studio、JetBrains、用户 Python、DingTalk、LarkShell、baidu、旧版 WeChat 运行组件、QQEX、ACLOS、BambuStudio×2、WeMeet、QQMusic、Lingma、Qoder、`.p2`、TslGame、Meitu、qq-play、Hujiang 等；WeGame 未搬迁。
- 失败但有收获：`WeGame` 的 `qblink_update_x64\...\WidevineCdm\4.10.2830.100` Access denied，robocopy 退出码 9，只复制 14503/14509 个文件；**未把半成品当成功**，保留 C 源目录，删除了 D 半成品。百度网盘迁移成功但 shell 扩展 `YunShellExtV164.dll`（2.52 MB）被 Explorer 占用，备份残留 `baidu.__dsh_moving__`；状态 `moved_with_residue`，可用重启后手动删。
- `AppData\Local\Feishu`、`DingTalk_91` 等原本已是以前的 junction，不重复搬。主要微信/QQ/钉钉聊天记录在 D/E 盘，未重复迁移。
- 详细经过与数据见 [references/case-2026-12-25.md](references/case-2026-12-25.md)。

## 关键陷阱

- **Windows PowerShell 5.1 的 UTF-8**：含中文的 `.ps1` 若无 BOM 会乱码/语法错误。本技能脚本刻意全 ASCII；用 `powershell.exe -File` 运行。若自己写含中文脚本，另存 UTF-8 with BOM。
- **Robocopy 参数**（PowerShell 中）：`/COPY:DATS` 保留文件 ACL，但 `/DCOPY:DATS` 非法（退出 16）→ 用 `/DCOPY:DAT`。数组参数里 `'/LOG:' + $log` 要写成 `('/LOG:' + $log)`，否则拆成两个参数又退出 16。退出码 0–7 成功；≥8 失败/部分失败（9 表示有文件/目录没复制成功）。
- **重解析点**：删除、遍历、统计都要跳过或明确处理。Temp 里也有若干随机名 `.tmp` 重解析点；不要跟随删除。`Remove-Item -Recurse` 对 junction 的遍历风险高，清理半成品时先确认路径、必要时用 `cmd /c rmdir` 仅删链接。
- **ACL/占用**：`WidevineCdm` 受保护目录让 Steam htmlcache、WeGame 整套复制失败；不要 `takeown/icacls` 去改源系统数据。锁定文件导致备份删不净属于 `moved_with_residue`，报告残留大小即可。
- **硬链接与估算**：计划页面上的逻辑总量不等于可用空间增量。目标余量建议 ≥5 GB；实际执行到 100.7 GB 时仍只比 100 多 0.7，后续系统更新随时可能回落。
- **后台安装器**：长时间任务后 C 盘可用空间可能下降；先查 `Win32_Process` 有没有 `vs_installer/setup/update` 之类进程，再看 `%TEMP%` 最近写入。只有确认无进程且改名无锁后才清过期安装临时目录，活跃 Temp 不碰。
- **不要把测试联接留在真实路径**：自测请用工作区临时目录 + D 盘临时专用根，结束后只删 junction 链接和测试目标并确认清理。技能脚本自身不主动删任何未在计划中的路径。
