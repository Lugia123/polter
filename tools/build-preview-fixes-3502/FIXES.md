# #3502 mac 候选负读数：机制与修复（任务 #3498 返工）

- 日期：2026-11-27。基线：`wt-3498`，HEAD `6164ea826`；被验候选
  `24207237`（集成树 `/tmp/polter-integration-20261127`）。
- 证据目录（只读，未操作测试机）：`/Users/Shared/polter-test/t3502`。
- 方法：把**仓库里的真实页面**装进本机 WKWebView，用自定义 scheme +
  宿主同样的 CSP +（可选）同样的内容规则表，注入 mock `window.polter`；
  对着候选的截图/日志读。探针在
  `tools/build-preview-fixes-3502/wk-preview-probe.swift`，命令见文件头。
  **没有改测试机、没有大构建。**

---

## 1. CSV：Source 正常，表格只有 A/B/C 列头，没有行，滚动无效

### 证据（候选 24207237）

`shot-39-csv.png` / `axdump-csv*.txt`：头部
`54 B · 4 rows × 3 columns`，`encoding UTF-8`，列头 A/B/C 在；
`#rows` 没有任何行；滚轮无内容。Source 完整。说明**数据读到了、模型也
建了**（4 行 3 列），缺的是**第一次 body 绘制**。

### 机制（本机 WKWebView 复现）

页面原来的 `drawWindow(force)` **一律**走
`requestAnimationFrame`；列头 `drawHead()` 是同步的。在浏览器认为
**被遮挡（occluded）** 的 WebView 里，WebKit 只交付一次 frame 回调，之后
不再交付：

| harness 模式 | 列头 | 行数 | `body.style.height` | rAF 计数 |
| --- | --- | --- | --- | --- |
| visible（对照） | 3 | **4**（12 格） | `88px` | 246 |
| covered（复现） | 3 | **0** | `""` | **1** |

同一个页面，同一个 mock，只差窗口是否被遮住。这就解释了三件事同时出现：
列头在、行不在、滚动没内容（`body` 高度从未被设置）。
`/Users/Shared/polter-test/t3502` 的测试是在 AX 驱动下做的，窗口不必是
最前；被别的窗口盖住时就是这个状态。**不是数据问题，不是 CSS 的
`contain`，也不是 render 里的异常**（`errors: []`）。

### 修复（页面内，独立增量）

新增 `plugins/view-csv/page/render-queue.js`：

- **强制绘制同步执行**（首次、排序、筛选、提交编辑、resize、
  `visibilitychange` 回到可见）；
- 只有**滚动**合并到一帧，帧不来就没有滚动可合并。

`drawWindow` 改为 `renderQueue.request(!!force)`。复测（同一个 covered
harness）：`bodyStyleH: "88px"`、`rowCount: 4`、`cellCount: 12`，
`raf: 1` —— **帧一次都没来，第一屏照样画出来了**。

回归测试：`tools/csv-preview/render-queue.test.cjs`（4 条），用一个
**永远不回调的 raf** 模拟遮挡；地板：去掉同步分支 → 第一条红；去掉
合并守卫 → 第三条红。

静态闸：页面必须使用 `window.PolterCSVRender` 和
`renderQueue.request(...)`；地板：改回只走 `requestAnimationFrame` → 红。

---

## 2. DOCX：合法 textutil 文件报 “The I/O read operation failed.”

### 证据

`axdump-docx*.txt` / `docx2.log` / `office.log`：
`This document could not be read: The I/O read operation failed.`
（903B 的 sample.docx 与 3515B 的 textutil 真实文件都一样；XLSX 正常。）
这是页面 `render(data)` 的 catch 显示的 `Why`。

### 机制（本机 WKWebView 复现，逐字对上）

页面把读到的字节包成 `new Blob([data])` 交给 docx-preview；docx-preview →
JSZip 对它做 `Blob.prototype.arrayBuffer()`（或回退 FileReader）。**宿主给
插件页加的内容规则表是「block `.*`，只放行 `polter-plugin-page://` 和
`polter-file://`」**，WebKit 把 Blob/FileReader 的读取也走这条规则：

| harness 模式 | `Blob.arrayBuffer()` | `FileReader` | DOCX 结果 |
| --- | --- | --- | --- |
| visible（无规则表） | `ok:4` | `ok:4` | 正常，2 个顶层节点 |
| rules（加宿主规则表） | `err:NotReadableError: The I/O read operation failed.` | 同左 | **0 个节点，正是候选那句** |
| rules-blob（规则表多一条 `^blob:` 放行） | `ok:4` | `ok:4` | 正常，图片也恢复 |

这是**逐字的同一个字符串**，不是推测。

### 修复 A（页面内，独立增量，已做）

**把字节直接交给 docx-preview，不造 Blob**：

```js
await docx.renderAsync(data, bodyHost, styleHost, { ... });
```

JSZip 接受 `Uint8Array`/`ArrayBuffer`，之后就不碰 FileReader。复测：
`rules` 模式下 `sample.docx` → `documentChildren: 2`、无错误；同样的
harness 里 `blobAb` 仍然是 `err:NotReadableError...`，即**页面已经绕开了
那条坏路**。静态闸：`view-doc` 页面不得出现 `new Blob(`，且必须有
`renderAsync(data`；地板：改回 Blob → 红。

### 修复 B（宿主，未动，需批准）

**在插件页的内容规则表里放行 `^blob:`**。测过：同一张带一张图片的 docx，
`rules` 下图片 `src=""`、`naturalWidth=0`；`rules-blob` 下是
`data:image/png;base64,...|2`。这是本地、页面自造的内存 blob，不放行任何
网络；但它是两端共用的宿主安全边界，**没有批注我不改**。若批准，mac 是
`PluginWebView.blockEverythingElse` 追加一条规则；Windows 对应处需要测试席
确认。

**当前状态（诚实边界）**：修复 A 之后，文档的文字/表格/页眉/脚注正常；
**图片仍空**，因为 docx-preview 内部对图片自己造 Blob + FileReader，页面
不能替它换。两张负读数样本都是纯文字，修复 A 覆盖它们；带图片的文档要等
修复 B（或换渲染路径）。

---

## 3. 3493 的 `read_only` 失败（追加要求）

### 契约（从 3493 树核到）

- **打开时**：文件自身权限只读（POSIX `0444` / Windows
  `FILE_ATTRIBUTE_READONLY`）→ `info.editable=false`，
  `not_editable:"read_only"`。
- **propose/commit**：权限在打开后变成只读 → `status:"failed"`,
  `failure:"read_only"`；票据不是编辑器 → `refused:"read_only"`
  （`Tickets.Refusal.read_only`）。
- README 的原话：原因由页面说，**「不是冲突，也不是成功」**。

### 页面映射（已做）

- `save-model.NOT_EDITABLE` 加入 `"read_only"`：头部显示
  `只读：文件是只读的（没有写权限）`。
- `proposalFailure(proposal)`：`refused:"read_only"` /
  `failure:"read_only"` → `"read_only"`；`failure:"not_editable"` →
  `"not_editable"`；其它 refused/failed → `"failed"`；可用提案 → `null`。
- `confirmOutcome(answer)`：**只有 `status:"written"` 是 `"written"`**；
  read_only/not_editable 各有自己的词；未知形状一律 `"failed"`。
- 页面：read-only 的 propose/commit 结果 → `saveReadOnly` 句子、保持
  dirty、`refreshInfo()` 后切到只读（撤销按钮仍可用）；not_editable →
  `saveNotEditable` + 核的 `why`。**任何 read-only/未授权答案都不会走到
  `return true`。**
- 回归测试 `tools/csv-preview/save.test.cjs`：打开/propose/commit 三种
  read-only 形状、`not_editable`、未知形状；并断言它们
  `notStrictEqual(..., "written")`。
- 地板：`confirmOutcome` 把 read_only 映射成 written → 红；
  `proposalFailure` 忘掉 read_only → 红；`NOT_EDITABLE` 去掉 read_only →
  红。

### ⚠️ 集成树当前状态（给总管）

在 `/tmp/polter-integration-20261127` 的**工作副本**里，
`Write.zig` 已经引用 `.read_only`（`error.ReadOnly` 分支、三个测试），
但该文件的 `Failure` union 与 `say()` **还没有 `read_only` 成员**，
`Tickets.failedJson` 已有。**这份工作副本现在编不过**；候选 `24207237`
提交里则完全没有这组改动。看起来是权限片正在编辑中。提交/构建前需要把
`Failure.read_only` 与 `say()` 补上（这是 3493 的文件，我没有动）。

---

## 4. 本片读数

```
node --test tools/csv-preview/scan.test.cjs \
           tools/csv-preview/save.test.cjs \
           tools/csv-preview/render-queue.test.cjs     # 40 pass / 0 fail
三个空过滤基线各 1 pass
python3 tools/the-preview-pages-are-read-only.py       # 6 页 / 3 bundle ok
python3 tools/every-shipped-plugin-string-has-chinese.py  # ok
python3 tools/the-files-a-plugin-names-can-be-started.py  # ok
node --check（三个模块 + 两个页面）                    # ok
zig fmt --check src/build/GhosttyResources.zig         # ok
```

静态闸新地板（各自红一句）：

- 页面改回 `requestAnimationFrame(render)`（无同步首绘）→
  `never uses 'renderQueue.request'`；
- `view-doc` 再造 Blob → `gives docx-preview a Blob` +
  `does not hand its bytes straight to docx.renderAsync`；
- 绕过 `proposalFailure` → `never uses 'PolterCSVSave.proposalFailure'`。

WKWebView 读数（探针，本机，`covered`/`rules` 模式）：

- CSV covered：修复前 `rowCount 0, bodyStyleH "", raf 1`；修复后
  `rowCount 4, cellCount 12, bodyStyleH "88px", raf 1`。
- DOCX rules（`sample.docx`）：修复前 `documentChildren 0`，页面显示
  `The I/O read operation failed.`；修复后 `documentChildren 2`，无错误。
- DOCX rules + 图片：文字正常，图片 `src=""`（修复 B 之前如实记录）；
  rules-blob：图片 `data:image/png;base64,...|2`。

## 5. 给 mac 测试席的复验（候选重新出包后）

1. CSV：打开 `utf8-lf.csv` → 列头 + `apple/pear/fig` 三行；滚轮能滚到
   `fig`；即使把 Polter 窗口放到别的窗口后面再切回来，行也在（同步首绘）。
2. CSV Edit → 点一个格 → 输入 → Enter；保存/离开按原验收。
3. DOCX：`sample.docx` 与 textutil 生成的 `sample2.docx` 都要正常显示文字，
   不再出现 `The I/O read operation failed.`；带图片的 docx 在修复 B 之前
   **图片为空**是已知边界，不要记成新回归。
4. read-only：`chmod 0444` 一个 CSV → 打开即显示「只读：文件是只读的
   （没有写权限）」，没有编辑按钮；打开后 `chmod 0444` 再保存 → 显示
   「这个文件是只读的；保存没有进行，没有写入任何字节」，文件字节不变，
   宿主不误报成功。
5. 两端各一次；Windows 的只读属性与内容规则表由 Windows 席确认。

## 6. 文件

| 文件 | 变更 |
| --- | --- |
| `plugins/view-csv/page/render-queue.js` **新** | 强制同步 / 滚动合并的调度 |
| `plugins/view-csv/page/index.html` | 用 render-queue 首绘；read_only/not_editable 的保存句子；visibilitychange |
| `plugins/view-csv/page/save-model.js` | `read_only` 原因；`proposalFailure` / `confirmOutcome` |
| `plugins/view-doc/page/index.html` | `renderAsync(data)`，不再造 Blob |
| `tools/csv-preview/render-queue.test.cjs` **新** | 4 条调度测试 |
| `tools/csv-preview/save.test.cjs` | read-only/未授权绝不 “written” |
| `tools/the-preview-pages-are-read-only.py` | 首绘/Blob/read-only 映射三条新判据 |
| `tools/build-preview-fixes-3502/wk-preview-probe.swift` **新** | 可复现的 WKWebView 探针（手动，不进 CI） |
| `tools/build-preview-fixes-3502/FROZEN.txt` **新** | 本片增量清单 |
