<h1 align="center">
  <img src="images/icons/icon_256.png" alt="Polter Logo" width="128">
  <br>Polter
</h1>

<p align="center"><b>本地多智能体工作台，基于 Ghostty。</b><br>让一个总管协调独立的终端智能体，任务、群聊、文件和工作树都在同一个工作区。</p>

[English](README.md) · [官网及历史演示](https://lugia123.github.io/polter/?lang=zh) · [下载](#下载安装) · [快速上手](#快速上手) · [用户指南](#用户指南) · [详细导览](#详细功能导览) · [截图](#截图与演示) · [常见问题](#常见问题)

本文档以 **v0.11.2492（源码 `76f9170f0`）** 为准；并非所有源码功能都已在各平台逐项实测。

## 下载安装

[指定版本 v0.11.2492](https://github.com/Lugia123/polter/releases/tag/v0.11.2492) · [最新发布](https://github.com/Lugia123/polter/releases/latest)

| 平台 | 安装方式 |
| --- | --- |
| macOS 13+ | 下载 `Polter-0.11.2492-macos-universal.zip`（Apple Silicon / Intel）；解压，将 Polter.app 移入 Applications。 |
| Windows 10+ x64 | 下载 `Polter-v0.11.2492-windows-x64.zip`；完整解压后运行 `polter-host.exe`，保留同目录 DLL、`share/` 及 `polter-cli.exe`。 |
| Linux (GTK) | 尚无正式安装包；可尝试[源码构建](dev-docs/preview-manual.md)，不承诺与 macOS/Windows 功能等同。 |

如系统对下载的应用提示安全警告，请先核对下载来源及版本，再按系统提示决定是否运行。安装并登录自己使用的 AI CLI；在 Polter 中检查它是否能正常启动。AI 服务费用与网络连接由该 CLI 决定。

### 系统要求与安装细节

macOS 应用目标为 13 或更高版本，安装包同时包含 Intel 与 Apple Silicon。Windows 10 或更高版本、x64，使用便携压缩包。Windows 包内含 WebView2 loader、核心 DLL、控制台 CLI 与共享资源；宿主通过 WebView2 预览文件。不要单独移动可执行程序。AI CLI 自身的安装、登录或 API 设置属于独立前置条件。

v0.11.2492 发布归档记录的 SHA-256：

| 文件 | SHA-256 |
| --- | --- |
| `Polter-0.11.2492-macos-universal.zip` | `68ce76fd7754d32ffcd582c9d2d387d54b2d88c9e61ea440b1607fddb58752f8` |
| `Polter-v0.11.2492-windows-x64.zip` | `e8b0c89215290f7536a56d32827c86414bd8f2ccc6e422adcd0eb02c7d82697e` |

发布归档与此前记录的 GitHub 附件摘要一致；此次文档修订未能独立联网重新取得资产。

**macOS。** 在下载 ZIP 所在目录先校验，再解压：

```sh
shasum -a 256 Polter-0.11.2492-macos-universal.zip
unzip Polter-0.11.2492-macos-universal.zip
```

应用采用 ad-hoc 签名，未公证。若校验一致、确认信任来源，但 macOS 拦住解压后的副本，发布说明允许移除该副本的下载隔离属性：

```sh
xattr -dr com.apple.quarantine Polter.app
```

将 Polter.app 移入 Applications 并打开。在新终端确认所用 CLI 可运行（如 `claude --version` 或 `codex --version`）。

**Windows。** 在 PowerShell 校验下载包：

```powershell
Get-FileHash .\Polter-v0.11.2492-windows-x64.zip -Algorithm SHA256
```

核对摘要，完整解压到自己可管理的目录，再运行 `polter-host.exe`。若预览失败，检查包内文件及 WebView2 Runtime 是否可用。命令行操作使用 `polter-cli.exe`，不是 GUI 可执行程序。

## 快速上手

1. 打开 Polter，在项目目录启动已安装的 AI CLI（例如 Claude Code 或 Codex）。
2. 在该终端菜单选择「将此终端设为总管」（Make This Terminal a Supervisor）。
3. 请 AI 调用 `me`，确认返回终端 ID。若工具不存在，检查对应插件、CLI 是否可执行以及 `poltergeist-register-mcp`，重新启动会话。
4. 向总管交代任务与验收条件；让它创建任务、派发到独立 worker 会话，并根据需要建立隔离工作树。
5. 在总控台查看群聊、任务、统计与项目文件。任务完成后检查结果，再关闭任务；worker 报告完成不等于验收通过。

## 用户指南

- **总管与群聊：** 读取可达终端的可见文本、发送指令、布局和启动 worker；群聊与任务记录持久化。静止时长、工具静默及 CLI hooks 是状态线索，不证明卡死或完成。
- **任务与小队：** 任务正文、验收条件、分派、进度、历史和关闭结论；角色及小队模板复用启动配置，按 CLI 过滤角色；可按需为任务建立 Git 工作树。
- **适配器：** Claude Code、Codex、OpenCode 1.x / 2.x、Antigravity（agy）有各自的插件；支持范围和 hooks 随 CLI 与版本而异。普通终端仍可运行其他 CLI。
- **工作区：** macOS 与 Windows 提供项目保存/恢复布局、目录和历史，不保证恢复正在运行的进程。分屏、群组目录、资源概览及文件浏览帮助组织工作。
- **文件预览与编辑：** 可预览 Markdown、图片、CSV、电子表格和 Word 文档；支持文本及源码编辑，保存前确认，遇到冲突或文件移动则拒绝覆盖。Word 和表格预览只读，表格公式显示已保存值、不重算，Word 不保证原版式。资源统计为本地观察值。
- **截图（macOS/Windows）：** 默认快捷键 macOS `⌘⇧0`、Windows `Ctrl+Shift+0`；macOS 提供交互式选区与标注编辑器；Windows 有单独的捕获实现，正式包已真机验证 GUI 区域截图、矩形标注、PNG 导出及对应 JSON 侧车记录；全套工具及与 macOS 的一致性尚未逐项验证。受支持宿主的 MCP 提供截图、标注及长截图操作。macOS 屏幕录制/辅助功能授权影响捕获和自动滚动；Windows 热键可能与输入法冲突。标注元数据帮助 AI 读图，不等于识别无误。
- **控制与隐私：** hold 与 shield 由人控制。可用 `poltergeist-may-authorise = false` 关闭代答，用 `screenshot-agent-access` 限制 agent 截图。总管判断提示是否可答，不保证安全或无人值守必定成功。Polter 状态、聊天与终端记录存本地（Unix 默认 `~/.local/state/polter/`，Windows 使用本地应用数据目录）；外部 AI CLI 或插件仍可能联网。记录可能含敏感内容，请按本地历史记录管理。

## 详细功能导览

### 1. 从需求到任务

Polter 不是模型网关，也不是单进程内的子智能体框架。总管和 worker 是独立终端会话，可以运行不同的已安装 CLI。总管做规划与判断；Polter 记录任务与终端状态，并提供协作工具。

可以在一个演示 Git 仓库中尝试：

1. 在仓库目录打开终端并启动支持的 AI CLI。选择「将此终端设为总管」，验证 `me` 工具。
2. 对它说：「为此仓库建群。创建文档审核任务，写清需求和验收条件，启动 worker 并派单。不要提交任何东西；在任务频道汇报发现。」
3. 打开总控台，选择群组并打开任务面板。查看任务正文、关联任务、验收条件、分派席位、真实派单指令、状态和消息。
4. 让 worker 开工时汇报进度，完成或卡住时附证据回报。完成状态只是汇报，不等于自动验收。
5. 审查交付结果，必要时要求修正，最后由总管关闭任务并记录结论。

任务频道对应单个任务，不把所有 worker 的对话混进群聊。记录保留执行历史及实际派发的指令。旧记录仍能查看，不凭空补造需求或派单历史。

### 2. 角色、小队与工作树

角色是一套可复用的启动配置：CLI、模型及参数、指令和技能。角色可关联特定 CLI，避免误选不相关的启动项。小队把多个角色组织为有名称的席位；主席汇报任务进度，其余成员在任务频道反馈。

需要隔离时，Git 工作树为 worker 提供单独的工作副本与分支。指定仓库，让总管建立或分配任务工作树；在任务详情和工作目录视图检查路径。工作树不是安全沙箱；集成分支前仍须审查改动、解决冲突。关闭任务是总管明确作出的决定，不代表允许丢弃改动。

新版关闭总管时会关闭它所创建的 worker 终端和窗格，同时保留无关终端。关闭前先保存或审查工作；终端关闭不等于任务完成。

### 3. 工作目录：在实际目录查阅成果

打开总控台，选择群组，再打开「工作目录」（Workdirs）。这里汇总群组终端的工作目录和任务工作树，不会把整个主目录或磁盘都当成项目；过宽的根路径可能被拒绝。选择目录、浏览目录树、点击文件。

预览区域支持多个文件页签、固定、右键菜单操作和紧凑状态栏。把常用文档固定起来；在文件间切换不应丢掉未保存草稿。保存是显式的：点击编辑或进入支持的编辑模式，修改后点击保存，查看拟写入的变化，再在宿主确认。取消不会写文件；冲突、被移动或只读的文件可能被拒绝，而不是静默覆盖。

关闭草稿所属页签或相关窗口时，有未保存修改的保护；不应因草稿而关闭无关窗口或丢弃草稿。正式 Windows 包验证过编辑、保存、有草稿时取消关闭/退出、关闭无关窗口；单独的「关闭所有窗口」动作没有直接实测。

### 4. 每种预览格式实际能做什么

| 格式 | 应用内能力 | 限制 |
| --- | --- | --- |
| 源码 / 纯文本 | 语法高亮查看及确认式文本编辑 | 仅核心允许的文件；冲突及只读文件拒绝保存 |
| Markdown | 渲染标题、列表、表格、代码块；切换源码并编辑 | 链接和图片在该渲染器中作为文本，不加载外部内容；切换视图保留未保存源码 |
| CSV / TSV | 表格浏览、编码选择、排序/筛选、单元格编辑及确认式保存 | 排序/筛选不改原文件；仅符合条件的 UTF-8 文件可编辑，其他编码、混合换行或过大文件只读 |
| XLSX / 其他支持的电子表格 | 只读网格、表头、合并单元格、格式及日期 | 仅显示保存的公式值，不重算；不渲染单元格颜色、填充或边框，不支持编辑 |
| DOCX / DOCM | 本地只读文档渲染、标题、列表、表格及内嵌图片 | 不执行宏或加载外部内容；不保证与 Word 分页完全一致，不支持旧二进制 DOC |
| PDF | 通过宿主原生网页视图显示文件，无单独 PDF 插件 | 有较早的 Windows 真机显示证据；2492 最终 macOS 包未单独实测 PDF 渲染，不是 PDF 编辑器 |
| 图片 | 本地图片预览 | 不是图片编辑器 |

### 5. 用读数了解进度，而非猜测

总控台保留群聊、任务状态及资源观察。静屏时间、工具静默与 CLI hook 事件只是证据，不是诊断。安静的 worker 可能在思考、编译或等人。资源统计方便观察内存、CPU、交换区与磁盘压力；它们是测量值，不是硬性资源预算。

项目功能保存布局、目录和历史，以便恢复工作区；不保存任意运行中的进程，也不保证 AI 会话继续。如 CLI 支持会话恢复，可使用它自己的能力。

## 截图与演示

[历史演示视频（中文）](https://lugia123.github.io/polter/?lang=zh)

<p align="center"><a href="https://lugia123.github.io/polter/?lang=zh"><img src="docs/poster-zh.jpg" alt="Polter 历史演示封面" width="70%"></a></p>

视频与早期截图记录的是先前界面，不代表 v0.11.2492 外观。以下是 v0.11.2492 正式包的 macOS 与 Windows 真机截图，群聊实图由 Windows 展示。

### macOS 真机图集

<p align="center"><a href="docs/screenshots/2492-macos-terminal.png"><img src="docs/screenshots/2492-macos-terminal.png" alt="四个终端窗格及总管标记" width="85%"></a><br>四窗格终端布局，展示总管标记。</p>

<p align="center"><a href="docs/screenshots/2492-macos-control-room.png"><img src="docs/screenshots/2492-macos-control-room.png" alt="总控台任务及小队视图" width="85%"></a><br>总控台：任务及小队信息；群聊实图见下方 Windows 图集。</p>

<p align="center"><a href="docs/screenshots/2492-macos-file-preview.png"><img src="docs/screenshots/2492-macos-file-preview.png" alt="工作目录 Markdown 预览" width="85%"></a><br>工作目录中的 Markdown 渲染预览。</p>

<p align="center"><a href="docs/screenshots/2492-macos-stats.png"><img src="docs/screenshots/2492-macos-stats.png" alt="性能及资源统计" width="85%"></a><br>性能及资源统计。</p>

<p align="center"><a href="docs/screenshots/2492-macos-annotation.png"><img src="docs/screenshots/2492-macos-annotation.png" alt="截图编辑工具栏与真实红色矩形标注" width="85%"></a><br>截图编辑工具栏及真实绘制的红色矩形标注框。</p>

### Windows 真机图集

<p align="center"><a href="docs/screenshots/2492-windows-terminal.png"><img src="docs/screenshots/2492-windows-terminal.png" alt="Windows 终端" width="85%"></a><br>Windows 正式包运行中的终端。</p>

<p align="center"><a href="docs/screenshots/2492-windows-control-room.png"><img src="docs/screenshots/2492-windows-control-room.png" alt="Windows 总控台群聊与合成消息" width="85%"></a><br>总控台 Chat 显示在应用中实际发送的合成演示消息。</p>

<p align="center"><a href="docs/screenshots/2492-windows-tasks.png"><img src="docs/screenshots/2492-windows-tasks.png" alt="Windows 排队任务列表" width="85%"></a><br>任务视图显示排队中的演示任务。</p>

<p align="center"><a href="docs/screenshots/2492-windows-stats.png"><img src="docs/screenshots/2492-windows-stats.png" alt="Windows 资源统计" width="85%"></a><br>性能及资源统计。</p>

<p align="center"><a href="docs/screenshots/2492-windows-file-preview.png"><img src="docs/screenshots/2492-windows-file-preview.png" alt="Windows 工作目录 PNG 渲染" width="85%"></a><br>工作目录实际渲染的 PNG 图片预览，而非仅显示文件名。</p>

<p align="center"><a href="docs/screenshots/2492-windows-file-edit.png"><img src="docs/screenshots/2492-windows-file-edit.png" alt="Windows 工作目录中未保存的文本修改" width="85%"></a><br>编辑演示文本文件，有未保存修改（中英文混合界面）。</p>

<p align="center"><a href="docs/screenshots/2492-windows-file-edit-saved.png"><img src="docs/screenshots/2492-windows-file-edit-saved.png" alt="Windows 工作目录文本修改保存后" width="85%"></a><br>同一文件保存后，中英文混合界面的状态显示“已保存。”。</p>

<p align="center"><a href="docs/screenshots/2492-windows-annotation.png"><img src="docs/screenshots/2492-windows-annotation.png" alt="Windows 导出的矩形标注结果，裁剪区域" width="245"></a><br>补充图：真实 GUI 截图标注动作导出的结果，仅显示裁剪区域（245 × 530），并非完整编辑界面。</p>

该标注结果不证明 Windows GUI 标注功能与 macOS 完全一致。本图集不包含证明取消未保存修改对话框后草稿仍保留的截图。

### 截图与标注操作

默认截图键为 macOS `⌘⇧0`、Windows `Ctrl+Shift+0`。可以选区或选窗口；macOS 另有交互式文字、箭头、矩形、编号及马赛克标注。长截图可滚动拼接，实际表现依应用及权限而异。

另一个触发方式默认是 macOS Command+Shift+单击、Windows Control+Shift+单击。macOS 点击也会传到下层应用，Windows 则拦截匹配的点击；可通过 `screenshot-mouse-trigger` 修改或禁用。Windows 输入法快捷键可能与键盘触发冲突。Windows 区域截图和矩形标注通过 GUI 真机验证，并非 MCP `screenshot_annotate`；全套标注工具及与 macOS 的一致性尚未逐项验证。

截图的标注元数据可作为文字随图传递，但不保证正确理解。agent 捕获保存到配置的本地截图目录；分享前检查像素及侧车记录。截图权限、保留策略与 agent 访问见[安全说明](SECURITY_CN.md#截图)。

## 常见问题

**AI 没有 Polter 工具怎么办？** 确认 CLI 已安装且能在 Polter 中启动、对应适配插件已启用，并打开 `poltergeist-register-mcp`。重新启动 AI 会话，让它调用 `me`。CLI 设置因版本而异，见 [MCP 参考](docs/mcp-terminal-control_CN.md)。

**worker 很久没动就是卡死了吗？** 不一定。检查屏幕内容、hooks 与资源状态。若正在等待权限决定，由你判断是否批准；不要把静止时间当成成功或失败。

**怎样阻止总管替我回答权限提示？** 设置 `poltergeist-may-authorise = false` 或关闭终端自己的开关；对敏感终端启用护盾。代答开关不是通用隔离边界。见[安全说明](SECURITY_CN.md)。

**能编辑 Excel 或 Word 吗？** 不能。XLSX 与 DOCX 是只读预览。文本、Markdown 和符合条件的 CSV 可编辑，并需确认拟保存内容；拒绝保存时检查文件权限、冲突、移动与格式限制。

**PDF 显示空白怎么办？** PDF 使用宿主原生阅读视图，表现可能受平台、OS 或运行时影响。先检查简单本地 PDF；如不能显示，使用常用阅读器，并反馈平台、版本与文件类型。

**能离线运行吗？** 本地终端操作和内置文件预览不需要 Polter 云账号。你安装的 AI CLI、插件和显式联网的集成仍可能访问网络。日志可能含敏感内容，分享前检查保留设置及内容。

**哪里反馈问题？** 到[本 fork 的 Issues](https://github.com/Lugia123/polter/issues)，注明版本、OS、步骤与实际结果。不要公开凭据、私人终端记录或漏洞细节。

## v0.11.2492 的验证范围

发布归档确认源码标签，记录 Zig 全量测试通过 6,827 条（33 条跳过），macOS 142 套逻辑测试 1,550 条通过，121 道发布闸与 3 个发布检查单元通过。Windows 正式包实测群聊、编辑保存、有草稿时取消关闭、无关窗口关闭，以及 GUI 区域截图、矩形标注、PNG 导出及对应 JSON 侧车记录。macOS 正式包在隔离账户实测 shell、总控台、建群与页面导航，未检查实际聊天消息或文件内容。未提供 Linux 安装包。测试与源码检查不证明每项功能均在每台机器上通过。

## 进一步阅读

- [MCP 终端控制](docs/mcp-terminal-control_CN.md)
- [安全说明与安全使用](SECURITY_CN.md) · [路线图（含历史计划）](ROADMAP_CN.md)
- [旧版 README（2492 源码时的历史文案）](https://github.com/Lugia123/polter/blob/v0.11.2492/README_CN.md)：原有竞品表、功能宣传和截图保留在版本历史，不作为当前功能或性能证据。
- [问题反馈](https://github.com/Lugia123/polter/issues) · [联系](mailto:xugf@bestfunc.com)

基于 [Ghostty](https://github.com/ghostty-org/ghostty)，[MIT 许可证](LICENSE)。感谢 [LINUX DO](https://linux.do) 社区的反馈。
