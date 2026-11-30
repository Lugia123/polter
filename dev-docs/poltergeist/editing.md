# 编辑：代码/文本的显示、修改与写盘（#3493）

> **v0.11.2492 静态复核：** `confirmSave` 已见 edit-text/page/index.html、mac PreviewBridge.swift、Windows preview_page.rs；公共文件 RPC 为宿主接口，`offeredAsTool` 排除 files_*，不会列入 agent 的 MCP 工具表。保留 #3493 交付边界，未真机验收。 **发布态：** edit-text、view-markdown、view-csv 的实际 manifest 均为 edits=true；三者都有 propose/confirmSave 路径，后两者是页面内源文/单元格编辑。view-doc（.docx/.docm）、view-image、view-sheet 均未声明 edits，保持只读。不要照 GhosttyResources.zig 中早期 CSV “read-only” 注释判定能力；以 manifest 和实际桥为准。

正常宿主预览由 `rpc.zig:openPreview` 按获胜插件的 edits 绑定票；独立 Tickets.open 默认只读。can_edit（票与插件能力）和 editable（文件可编辑性）同时成立才展示编辑；Text.edit_limit=1 MiB。Tickets.propose 拒绝只读、不可编辑或 stale_base；commit 重新检查磁盘，改变则返回 changed/新 proposal 而不是覆盖，宿主 `PreviewSave.swift` / `preview_page.rs` 负责用户确认。files_* RPC 不出现在 agent MCP 工具面。

这一页说的是**已经有代码**的那一半，以及它和两个宿主、`view-markdown` 的边界。
任务号：3493（基础设施），设计来源是 `polter-artifacts/2140/v2/EDITING.md` 与
`polter-artifacts/2145/PLAN.md` §1.2、§2.2、§3.2、PL1。

## 1. 复用了什么，没有重写什么

| 已有的 | 在哪 | 本任务用它做什么 |
| --- | --- | --- |
| 写盘与冲突保护 | `src/poltergeist/files/Write.zig`、`Tickets.zig` 的 `propose`/`commit` | 版本三元组、三方合并、原子写、LF/CRLF/BOM/权限保留、`changed`/`gone`/`stale_base` 全部不动 |
| 能力票与路径判定 | `files/Tickets.zig`、`files/Access.zig` | 页面仍然只说 `token`/`rel`，不自己拼路径 |
| 预览桥 | mac `PreviewBridge.swift`、Win `preview_page.rs` | 新增第九个调用 `confirmSave`，其余八个不动 |
| 编辑器 | `plugins/edit-text/page/vendor/codemirror.bundle.js`（由 `tools/build-codemirror` 生成） | 行号、语法着色、撤销/重做、缩进、按语言的显示 |
| 文本预览页 | `plugins/edit-text/page/index.html` | 先只读、按「编辑」才改 |
| Markdown 预览 | `plugins/view-markdown` | 一个字不改；编辑的是它的源文件，渲染仍是它 |

**没有新写第二个编辑器、第二个合并算法、第二条写盘路径。**

## 2. 读 → 改 → 存的一条链

```
页面 info()  ──> 宿主 files_resolve(token, "")
                  └─ 票根文件额外带 editable / not_editable / version
页面 read()  ──> 宿主读核心给的路径
页面 propose(fullText, baseVersion)
             ──> 宿主 files_propose ──> 核心：段表、conflicts、disk_changed
页面 confirmSave(proposalId)
             ──> 宿主自己的确认框（原生）
             ──> 人点「写入」──> 宿主 files_commit ──> 核心再核一次磁盘
```

### 2.1 `info` 为什么多了三个字段

`files_open` 的答案里本来就有 `editable`、`not_editable`、`version`，但页面的
`info()` 走的是 `files_resolve`，它只回答文件是什么（名字、大小、mtime、编码、换行）。
页面因此拿不到 `baseVersion`，任何 `propose` 都会被核心判 `stale_base`。

`Tickets.resolve` 现在**只对票根文件**（`rel` 为空，或解析出的真实路径就是票的
anchor）补上这三个字段；兄弟文件、越界文件仍然没有。做法和 `open` 共用同一个
`writeEditInfo`，两个答案不会各写一份。

### 2.2 九个桥调用

`info`、`read`、`readRel`、`openPath`、`watch`、`look`、`propose`、`dirty`、
**`confirmSave`**。仍然没有 `write`/`create`/`delete`/`rename`/`exec`/`fetch`。

### 2.0 谁可以编辑：三层，缺一不可

1. **核心的能力绑定。** `openPreview` 在开票之后，只对 **matched 且 manifest 的
   `preview.edits` 为 true** 的插件调用 `Tickets.bindEdit(token, key, true)`。
   `open` 单独开的票（agent 的、宿主非预览的读、只读插件页的票）一律
   `edits=false`；`propose`/`commit` 直接回 `read_only`。**票据本身不再是编辑许可。**
2. **宿主的身份核对。** 桥在处理 `propose`/`confirmSave` 前，用
   `files_resolve(token, "")` 取 `can_edit` 与 `edit_plugin`，再和宿主实际加载的
   插件页的 key 比。只读插件的页 `can_edit=false`；页面来自别的插件目录则 key 对不上。
   纯规则在 `PreviewSave.mayEdit` 与 `polter_preview_route::may_edit`，两边各有测试。
3. **原生确认。** 前两层都过了，才问人；人点了才 `files_commit`。取消不调核心。

**`info()` 里的 `editable` 仍然只说“文本可编辑”**；能不能编辑这个预览看
`can_edit`。页面两个都看：`editable && can_edit` 才出现「编辑」按钮。

`confirmSave(proposalId)` **不是页面写盘**：

- 它只接受这个宿主**自己记录过**的 proposal id（宿主从自己转发的 `files_propose`
  答案里记，不读页面给的任何事实；Rust 的记录按 `(token, id)` 两把键存，mac 的桥
  一个实例只对应一张票）；
- 它不接收文本、路径、版本；提交时用的是票自己的 token；
- 问人之前，宿主还会用 `files_resolve(token, "")` 再取一次票的 `version`，
  和这份 proposal 记下的 `baseVersion` 比；票已经换过 base（别处写过、rebase 过）
  就返回 `blocked: version`，不提问、不写；
- 宿主先画确认框，人点了才发 `files_commit`；
- 两个阻断条件在**问人之前**检查：`conflicts > 0` 或 `disk_changed`。两者都不问、
  不写，返回 `{status: "blocked", why}`；
- 人取消：返回 `{status: "cancelled"}`，**不调核心**；
- 核心回 `changed`（问完人、写之前磁盘又变了）：**没有写**，宿主把新的 proposal
  记下来，返回 `{status: "changed"}`；页面把它当「再看一遍」，绝不在同一次点击里
  再提交；
- 只有核心回 `written` 才是写成功。

宿主侧的两处纯逻辑各有单元测试，且名字相同：

- `macos/Sources/Features/Preview/PreviewSave.swift` + `macos/Tests/Preview/PreviewSaveTests.swift`
- `windows/preview-route/src/lib.rs` 的 `save_before`/`save_after` + 同文件测试

## 3. 页面做了什么

- **先只读**：打开是预览，行号与语法着色都在，不能改。`info.editable` 为真才有
  「编辑」按钮；不能编辑时按钮不出现，原因写在文件名的悬停文字里（不是灰按钮）。
- **编辑**：CodeMirror 6，行号、按语言的着色、`⌘Z`/`⇧⌘Z`（Windows 上 `Ctrl+Z`/`Ctrl+Y`）、
  Tab 缩进；`Esc` 或「完成」退出编辑，**没存的改动留着**。
- **语言**：按文件名（最后一个点之后的扩展名；`Makefile`/`Dockerfile`/`CMakeLists.txt`
  这类按整名）识别，表在 `plugins/edit-text/page/editor-model.mjs`。表里认出但
  bundle 没有语法的（如 `zig`、`vue`）仍显示语言名，正文不着色——页面不冒充。
- **缩进显示**：底栏写实际缩进（`Spaces: N` / `Tabs: N` / 混合），并由它决定
  Tab 宽度；检测是逐行看行首空白，空格取各行的 GCD（限制在 2..8），空行不算证据。
- **未保存标记**：发生变化时头上的「未保存」出现，`dirty(true/false)` 同时告诉宿主。
- **保存**：`⌘S`/`Ctrl+S` 或按钮 → `propose` → 摘要（新增/删除/修改行数）。
  有冲突或 `disk_changed` 时**没有写入按钮**，只说明原因；正常时出现「写入」。
- **外部改动**：窗口重新获得焦点/页面重新可见时再问一次 `info`；没改过就整份换成
  新内容并说明，改过就提示「文件在磁盘上变了，保存会被拦住」。保存时的 `propose`
  才是权威判定。
- **只读大文件**：超过 2 MB 的预览不用 CodeMirror（大文档的内存/滚动代价），退回
  纯文本只读视图；可编辑的上限本来就是核心里 1 MB。

## 3.5 离开前的保存接缝（与 #3492）

#3492 的草稿保护在离开标签/换文件前问 Save / Discard / Cancel，并留了接缝：

- mac：`ControlRoomWorkdirsPage.saveCurrent(_ done: @escaping (Bool) -> Void)`
- Windows：`workdirs_save_current(hwnd: HWND) -> bool`

**实现方式：宿主不另写一条保存路径。** 页面对宿主暴露
`window.__polterSave: () => Promise<boolean>`（只在 `can_edit` 时定义），
它跑的是页面自己的 `propose` + `confirmSave`。

- **`true` 只有一个含义：核心真的写了**（页面看到 `confirmSave` 的
  `written`）。没有能力、没有草稿、并发第二次调用、取消、冲突、
  `disk_changed`、版本不符、`changed`、失败，全是 `false`。页面单飞，
  第二次调用直接 `false`，不会再起一次 proposal 或对话框。
- 宿主不能只信页面的布尔值：mac 的 `PreviewBridge.savePage` 还要求**本桥
  自己在本次调用里见过 `written`**（`writes` 计数前进）；Windows 同样要在
  自己的 `ConfirmSave` 处理器里记 `written`，页面的值只是完成信号。
- 完成回调里要**重新核对目标**（slot/票据/选中路径/代次）；目标变了就
  `false`，不能清新 tab 的 dirty、也不能继续离开；回调只跑一次，重复/迟到
  的消息丢弃。
- `false` 时不清 dirty、不离开；如果页面已经说“没有草稿”（先
  `dirty(false)`），3492 的 leave 链可以重查 tab 一次、干净则重试离开。
- **Windows 的异步接缝**：#3492 的 state-5 已经落了回调 leave 链
  （`workdirs_save_current(hwnd, done)`、`workdirs_ask_draft(..., leave)`、
  单飞、目标重核、页面说无草稿时重试一次）。本任务在同一冻结基线上补
  `preview_page` 的两半：`PageAssets.can_edit`（核心 `can_edit` +
  `edit_plugin` 与本页 key 吻合）与 `ConfirmSave`（只有核心 `written` 才
  `note_written`）。完成信号用 `window.__polterSaveDone` 经 `postMessage`
  回宿主，`on_message` 在 `Call::parse` 之前路由。
  补丁与最终哈希见 `polter-artifacts/3493/seam/` 的 `INDEX.md`；
  契约为同目录 `SAVE-PAGE-CONTRACT.md`。
- 增量补丁（基于 #3492 的冻结文件）：
  `polter-artifacts/3493/seam/mac-save-seam-on-3492-a8e7589.patch`，
  只替换 `saveCurrent` 的函数体，base 哈希在同目录 `INDEX.md`。重生成
  补丁前要确认 3492 的文件仍是那个哈希。

## 4. Markdown 编辑/预览切换与分栏的契约

**这一轮只定契约，不做视觉。** `view-markdown` 的渲染、样式和 MarkView 调查都归
#3494，本任务的页面不渲染 Markdown。

- 一个 `.md` 文件默认由 `view-markdown`（priority 60）打开，看到的是排好版的文档；
  它的「看原文」是只读的源。
- **编辑的是源**。进入编辑时，宿主应把同一个 ticket 交给 `edit-text` 的页面
  （`hands_edit_to: "edit-text"` 的语义）；页面从 `read` 拿到的是原文，不是渲染结果。
- **保存后回到进入编辑前的那一种呈现**（排版/原文），不要把用户留在另一种。
- **分栏**：左 `edit-text`（源）、右 `view-markdown`（渲染），两边同一个 ticket、
  同一个文件；滚动同步、逐段高亮属于 #3494 或后续，不在本任务。
- **已批准并在做的最小实现**：同一个插件（`view-markdown`）、同一张票，在
  页面内部做「渲染 ↔ 源码（只读）↔ 源码（可编辑 textarea）」，保存走同一组
  `propose`/`confirmSave`，不新增宿主换页或写盘路径。未保存时切到渲染/源码
  **保留草稿**（渲染直接用草稿），取消/冲突不写，切回编辑恢复文本与光标。
- 落点基于 **#3497 冻结的页面**（sha256 `b6950324…`），因为 #3497 正在改同一个
  `index.html` 和 `markdown.js`；增量补丁在
  `polter-artifacts/3493/seam/markdown-page-on-3497-b6950324.patch`，另加
  `markdown-manifest.patch`（`preview.edits: true` + 两种语言的说明）。
  **没有覆盖 #3497 的页面，也没有改 `markdown.js`/`markdown.test.mjs`。**
- `hands_edit_to` 的宿主换页仍未接线；本轮用页面内切换完成用户要求的
  「编辑/显示切换」，不要求宿主切插件，因此也不需要新桥调用。

## 4.5 `open` 默认只读：兼容性证据

`Tickets.open` 在生产代码里**只有一个调用者**：`openPreview`
（`src/poltergeist/rpc.zig:10171`），其余全是测试。`openPreview` 在
matched 插件 `edits=true` 时会 `bindEdit`，所以宿主经正常预览打开编辑插件
时行为不变。`files_propose`/`files_commit` **只给宿主**：
`rpc.zig` 的测试 `2573 C7: the files requests are a host's: no tool, no call,
no plugin, no standing` 断言它们不是工具、不是 agent 调用、不是插件可调用；
全仓 `files_commit` 的宿主调用只有两处预览桥。没有别的公开写盘用途被改掉。

## 5. 平台差异（清单）

| | macOS | Windows |
| --- | --- | --- |
| 确认框 | `NSAlert`（`Write these changes?` / Write / Cancel） | `MessageBoxW`，`MB_YESNO`（系统语言的 是/否） |
| 桥的传输 | `window.webkit.messageHandlers.polter` | `window.chrome.webview.postMessage` |
| 页面资源 | `polter-preview-plugin://<token>/…` | `polter-preview-plugin://<token>/…`（`PAGE_SCHEME`） |
| 写盘 | 都只经核心 `files_commit` | 同左 |
| 验证到哪 | 纯逻辑用 SwiftPM 小包跑过（6 条）；AppKit 接线、真机未跑 | `cargo test -p polter-preview-route` 跑过（9 条）；WebView2 宿主与真机未跑 |

**两边都没有做的**：

1. 逐段冲突选择界面（`use_mine`/`use_theirs`/`both`/`edit`）。现在有冲突就阻断，
   不能在这个页面里逐段合；`files_commit` 的 `choices` 已经在核心里，界面是下一步。
2. `disk_changed` 也阻断，所以外部改动之后必须先重新打开文件再编辑。这是有意的：
   没有逐段界面时让人写一份自己没看过的合并结果，风险更大。
3. `watch()` 在两边都还是回 `{watching:true}` 的占位；页面的外部改动提示靠焦点回读，
   不是实时监视。
4. 输入法（P0a）、真实 WebView2、候选框位置、`⌘S` 组字中不丢字，都只能真机。
5. `files_commit` 的 RPC 本身仍只带 `proposal_id`，不带 token；「proposal 属于哪张票」
   由**宿主的记录**保证（页面拿不到别人的 id；宿主只认自己转发的 proposal）。核心的
   `bindEdit` 决定这张票能不能写。

## 6. 判据与地板（本任务跑过的）

- `Tickets.resolve` 的票根字段：`zig build test -Dtest-filter=3493`，
  基线 `-Dtest-filter=zz-nothing`，两条都带 `--summary all`，用
  `tools/zig-test-watchdog` 包着跑。地板：把 `writeEditInfo` 的 `editable`
  改成恒 `true`，`3493: resolve says why the ticket's own file cannot be edited`
  必须红在 `!editable` 那一行（而不是编译错误）。
- 页面纯逻辑：`node --test plugins/edit-text/page/editor-model.test.mjs`
  （5 条；空过滤器的基线按 node 的规矩另跑一条）。
- 宿主保存门：SwiftPM 小包 6 条、`cargo test -p polter-preview-route` 9 条。
  地板：把 `save_before`/`Save.before` 的冲突判断删掉（仍编得过），
  `a_conflict_…` / `aConflictIsRefused…` 必须红。
- 闸：`tools/the-editor-bundle-is-the-pinned-one.py`（bundle 的 sha256 与网络），
  `tools/every-shipped-plugin-string-has-chinese.py`。
