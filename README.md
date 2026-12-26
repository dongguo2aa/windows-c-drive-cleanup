# windows-c-drive-cleanup

一个面向 Windows 10/11 的 **C 盘清理与安全转存 Skill**，同时提供可选的 DeepSeek Harness（DSH）插件封装。

它把一次真实清理中验证过的流程固化为可复用技能：先只读盘点、清理可再生缓存；需要更多空间时，把白名单内的非活跃大文件/用户级程序数据校验后转存到另一块本地 NTFS 盘，并在原路径保留 NTFS 目录联接（junction）。

> **版本状态（2026-12-26）**：当前唯一支持、唯一发布的版本是 **v1.2.1**。更早版本均已作废并撤下 release/tag：v1.0.0（模型可见、无硬红线）、v1.1.0（旧版权限加固）、v1.2.0（转存收尾存在误报缺陷）。请勿下载或使用旧 release、旧压缩包或历史提交部署；Git 历史中的旧提交仅作审计追溯，不受支持。

> **权限定位（v1.1.0 起，v1.2.0 加固）**：本 Skill 是**仅用户可调用**的全局索引条目。它不出现在模型技能目录，模型不能用 `skill` 工具主动加载。只有用户在 DSH 输入框输入 `/windows-c-drive-cleanup` 才会加载。一次调用只授权只读盘点和**预览**；任何删除、转存、建立/删除 junction 都必须先展示预览，并等用户在后续消息明确确认。启用插件或加载 Skill 本身不会自动删除、移动任何文件。脚本外命令同样受红线约束，不得借机绕过白名单。

## 权限红线（脚本硬拒绝）

- 只允许只读盘点、白名单缓存清理（`clean-known-caches.ps1`，默认预览）和受约束的转存（`relocate-to-other-drive.ps1`，默认预览）。
- 转存源路径必须是 C 盘上**当前用户目录的白名单顶层**（`Videos`/`Pictures`/`.gradle`/`.vscode`/`.lingma`/`.qoder-cn`/`.p2`/`AppData`）或 `C:\Users\Public` 非个人目录；`AppData` 仅允许 `Local`/`Roaming` 的具体应用子目录（黑名单排除敏感项）；`Videos` / `Pictures` 必须全量 SHA-256。
- 永远拒绝：系统目录、`Program Files*`、`ProgramData`、个人文档/照片目录、回收站、凭据/密钥目录、聊天与通信应用数据、含运行中可执行文件的目录、当前工作目录、含重解析点或位于 junction 之下的目录、同盘转存、非 NTFS/非固定盘目的地。
- 不删个人数据，不绕过 ACL/占用，不提权、不结束进程、不联网、不读凭据。被拒绝即停止并报告，不换其他命令（含脚本外 `Rename-Item`/`Remove-Item`/`rd`）绕过。
- 完整清单与强制层说明：[`skill/references/REDLINES.md`](skill/references/REDLINES.md)。

## 安装

### 方式一：作为全局普通 Skill（推荐，仅用户 `/` 调用）

把仓库里的 `skill` 文件夹放到用户级全局技能根：

```powershell
New-Item -ItemType Directory -Force "$env:USERPROFILE\.dsh\skills" | Out-Null
Copy-Item -Recurse -Force ".\skill" "$env:USERPROFILE\.dsh\skills\windows-c-drive-cleanup"
```

确保路径是 `C:\Users\<你>\.dsh\skills\windows-c-drive-cleanup\SKILL.md`。该目录位于全局技能索引，当前用户的所有 DSH profile 都能读取；但 frontmatter 的 `disable-model-invocation: true` 使模型目录不收录它。

### 方式二：可选 DSH 插件（带图标、说明与启用开关）

```powershell
New-Item -ItemType Directory -Force "$env:USERPROFILE\Documents\dsh-plugins" | Out-Null
git clone https://github.com/dongguo2aa/windows-c-drive-cleanup.git "$env:USERPROFILE\Documents\dsh-plugins\windows-c-drive-cleanup"
```

左侧 **插件 → 添加插件 → 安装第三方插件 → 本地目录**，选择该文件夹。插件读取 SKILL.md 的权限标记，以 `modelInvocable: false`、`userInvocable: true` 注册。本地安装是目录链接，安装后不要移动/删除目录。

## 使用

在 DSH 输入框中输入 `/windows-c-drive-cleanup`，再写请求。例如：

```text
/windows-c-drive-cleanup 先只读盘点 C 盘，不要修改任何文件。
/windows-c-drive-cleanup 给出白名单缓存清理预览，我确认后再执行。
```

看到预览后，如果认可，在**下一条用户消息**中明确说“确认执行这个预览”。未经此确认，Agent 不得传 `-Execute`。普通自然语言里只说“清理 C 盘”不会自动加载本 Skill。

## 适用条件

- Windows 10/11，Windows PowerShell 5.1 兼容；脚本纯 ASCII、无额外模块。
- 转存目的地必须是另一块本机固定 NTFS 盘上的专用子目录，空间充足。
- 转存后实际数据在目标盘（默认 `D:\C-Drive-Offload\`），原 C 路径为 junction；不要重命名/删除目标目录。
- 本 Skill 的红线是 DSH 调用权限 + 附带脚本的自限制，**不是内核级沙箱**。若需强隔离，请给 Agent 配置受限 DSH 权限预设/独立低权限 Windows 账户，不要向不可信内容开放高权限会话。详见 `REDLINES.md`。
- 日后要把已转存目录搬回 C 盘时，按 `SKILL.md` §6 撤销 junction；**禁止对 junction 使用 `Remove-Item -Recurse` 或 `rd /s /q`**，撤销属于独立写入授权，需要用户单独确认。

## 仓库结构

```text
windows-c-drive-cleanup/
├─ package.json / index.js / cordis.patch.yml   DSH 可选插件入口（按 frontmatter 注册用户专用 Skill）
├─ locale/zh.json / locale/en.json              插件显示文案
├─ icon.svg                                     插件图标
└─ skill/
   ├─ SKILL.md                                  完整工作流、权限红线、操作陷阱
   ├─ scripts/clean-known-caches.ps1            白名单缓存清理（默认预览）
   ├─ scripts/relocate-to-other-drive.ps1       校验复制 + junction 转存（默认预览、硬编码红线）
   └─ references/
      ├─ REDLINES.md                            权限红线与执行边界
      └─ case-2026-12-25.md                     实测案例：C 盘 19.84 → 103.55 GB
```

## 已验证情况

- v1.2.1：修复 v1.2.0 在备份已成功删除后的 `Test-Path ... -and` 参数解析错误（该错误会让已完成的迁移被误报为 failed）。修复后通过真实合成目录端到端测试：预览不改动源 → `-Execute` 复制、校验、SHA-256、建立 junction、删除备份并返回 `moved` → 重复执行返回 `already_moved`；当前工作目录检查与 `Documents` 等红线拒绝也通过。
- v1.2.0：两个脚本通过 PowerShell Parser 语法检查且保持纯 ASCII；新增遍历错误收集、时间戳容差（±2 秒）、备份删除前校验、`cmd` 特殊字符防护、当前工作目录拒绝；删除脚本外清理安装临时目录的口子，并补充 junction 撤销流程。**v1.2.0 的转存成功分支有缺陷，请使用 v1.2.1。**
- v1.1.0：frontmatter 权限标记解析为 `modelInvocable: false, userInvocable: true`，模型技能目录不收录，用户 `/windows-c-drive-cleanup` 调用仍可用。
- 红线自测：`Documents` 被硬拒绝且未建立 junction；`C:\Users\Public` 非个人临时目录在 `fullHash: true` 下可预览、复制、SHA-256、建立 junction，重复运行返回 `already_moved`。
- 历史实测：清理脚本释放 24.62 GB；27 个目录、63.46 GB 逻辑大小、438,064 个文件转存；C 盘可用空间从 19.84 GB 提升到 103.55 GB；视频目录 346 个文件全部 SHA-256 一致。
- 历史迁移中的聊天类/凭据类目录来自 v1.0.0；v1.1.0 起重新执行脚本一律拒绝，已是 junction 的旧项只返回 `already_moved`。

## 许可证

MIT，见 [LICENSE](LICENSE)。
