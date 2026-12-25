# windows-c-drive-cleanup

一个面向 Windows 10/11 的 **C 盘清理与安全转存 Skill**，同时打包为可直接安装的 **DeepSeek Harness（DSH）插件**。

它把一次真实清理中验证过的流程固化为可复用技能：先只读盘点、清理可再生缓存；需要更多空间时，把非活跃的大文件/用户级程序数据校验后转存到另一块本地 NTFS 盘，并在原路径保留 NTFS 目录联接（junction）。

> 本仓库提供的是给 Agent 的操作指引和脚本，**启用插件或加载 Skill 本身不会自动删除、移动任何文件**。只有当你明确要求清理/转存时，Agent 才会按流程先预览再执行。

## 能力

- **只读盘点**：容量、大目录、硬链接、已有 junction、正在运行的应用、聊天记录实际位置。
- **白名单缓存清理**：用户 Temp（默认只保留最近 24 小时）、DirectX/NVIDIA 着色器缓存、npm/pip 缓存、崩溃转储、Google 更新包缓存、NVIDIA OTA/旧安装包缓存等；只删内容、不删根目录，不跟随重解析点，跳过占用项。
- **安全转存**：按 JSON 计划把明确列出的非活跃目录复制到目标盘 → 逐文件校验相对路径、文件数、大小、修改时间 → 可选全量 SHA-256 → 原目录改名备份 → 建立 junction → 经原路径验证 → 最后才删除备份。
- **谨慎失败**：受保护/占用文件不绕过 ACL；拒绝处理含重解析点的源目录；中断、部分复制、残留锁定文件都会记录，不盲目覆盖。
- **面向目标的预算**：目标 ≥70 GB / 理想 ≥100 GB，预留缓冲区并区分“逻辑大小”和实际可用空间增量。

## 安装

### 方式一：作为 DSH 插件安装（带图标、中文说明、启用开关）

本地插件安装使用目录链接，请把仓库放在一个**不会被移动或删除的固定位置**。

```powershell
New-Item -ItemType Directory -Force "$env:USERPROFILE\Documents\dsh-plugins" | Out-Null
git clone https://github.com/dongguo2aa/windows-c-drive-cleanup.git "$env:USERPROFILE\Documents\dsh-plugins\windows-c-drive-cleanup"
```

然后打开 DSH：左侧 **插件 → 添加插件 → 安装第三方插件 → 本地目录**，选择 `windows-c-drive-cleanup` 文件夹。安装后「已安装插件」中会出现 **C 盘清理**，确认启用即可。

也可以下载仓库 ZIP 解压到固定目录后，同样在 **插件 → 添加插件 → 安装第三方插件 → 本地目录** 选择解压目录。

### 方式二：只作为普通 Skill 使用

只需要仓库里的 `skill` 文件夹：

```powershell
New-Item -ItemType Directory -Force "$env:USERPROFILE\.dsh\skills" | Out-Null
Copy-Item -Recurse -Force ".\skill" "$env:USERPROFILE\.dsh\skills\windows-c-drive-cleanup"
```

确保最终路径是 `C:\Users\<你>\.dsh\skills\windows-c-drive-cleanup\SKILL.md`。如果只想在某个项目中使用，可放到该项目的 `.dsh\skills\windows-c-drive-cleanup\`。新开会话或重启 DSH 后即可使用。

## 使用

在 DSH 中直接说：

> 用 windows-c-drive-cleanup 清理 C 盘，尽量留出 100 GB。

也可以只让它先检查：

> 用 windows-c-drive-cleanup 看看 C 盘哪些目录占空间最大，先不要改。

技能内部的两个脚本默认都是**预览模式**，只有 Agent 传入 `-Execute` 才实际写入：

```powershell
# 只读预览白名单缓存清理
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\skill\scripts\clean-known-caches.ps1

# 确认后执行清理
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\skill\scripts\clean-known-caches.ps1 -Execute
```

转存需要一个 UTF-8 的 JSON 计划，每项包含 `name`、`path`、可选的 `fullHash`：

```powershell
# 默认只预览
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\skill\scripts\relocate-to-other-drive.ps1 `
  -PlanPath .\relocation-plan.json -DestinationRoot D:\C-Drive-Offload

# 预览后确认执行
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\skill\scripts\relocate-to-other-drive.ps1 `
  -PlanPath .\relocation-plan.json -DestinationRoot D:\C-Drive-Offload -Execute
```

## 适用条件与安全提醒

- Windows 10/11，Windows PowerShell 5.1 兼容；脚本为纯 ASCII，不依赖额外模块。
- 转存目标必须是另一块本机固定 **NTFS** 盘，且空间充足；**不要**对 `C:\`、整个用户目录或 `C:\Windows` 做联接。
- 正在运行的应用（浏览器、当前 IDE、聊天程序等）数据不搬；聊天记录通常本来就在其他盘，会先确认。
- 不删除系统文件、个人数据或回收站；不绕过 ACL、不提权。
- 只从可信来源获取并运行；脚本会按你的指令删除可再生缓存或移动目录。重要数据请保留独立备份。
- 转存后的实际数据在 `D:\C-Drive-Offload\`（或指定目录），原 C 盘路径是 junction，**不要改名、移动、删除该目标目录**。

## 仓库结构

```text
windows-c-drive-cleanup/
├─ package.json / index.js / cordis.patch.yml   DSH Host-only 插件入口（注册 Skill）
├─ locale/zh.json / locale/en.json              插件设置页显示文案
├─ icon.svg                                     插件图标
└─ skill/
   ├─ SKILL.md                                  完整工作流、授权边界、陷阱
   ├─ scripts/clean-known-caches.ps1            白名单缓存清理（默认预览）
   ├─ scripts/relocate-to-other-drive.ps1       校验复制 + junction 转存（默认预览）
   └─ references/case-2026-12-25.md             实测案例：C 盘 19.84 → 103.55 GB
```

## 已验证情况

- 清理脚本：预览与 `-Execute` 执行路径均已实测。
- 转存脚本：合成目录的预览、实际复制、SHA-256、junction 建立、重复执行幂等跳过均通过自测。
- 真实案例：27 个目录、63.46 GB 逻辑大小、438,064 个文件转存；C 盘可用空间从 44.41 GB 提升到 103.55 GB；视频目录 346 个文件全部 SHA-256 一致。
- 插件：本机 DSH 0.3.0-rc.5 安装后运行中，可在「插件 → 已安装插件」中看到 **C 盘清理**。

> 本仓库未附开源许可证文件。如需允许他人复制、修改和再分发，请在仓库中补充合适的 LICENSE。
