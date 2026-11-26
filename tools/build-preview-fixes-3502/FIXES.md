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

### 修复 C（页面内，view-doc 独占，已做 —— 取代宿主放行）

**`plugins/view-doc/page/local-blob.js`**，在 vendor 脚本**之前**加载：

- 把本页的 `Blob` / `FileReader` 换成**纯 JS 的本地字节持有者**：bytes 来自
  文档自己的 zip，`arrayBuffer()` 直接给副本，`readAsDataURL()` 给
  `data:<type>;base64,...`，`URL.createObjectURL` 对本页 Blob 也回 data
  URL、`revokeObjectURL` 是空操作。**不造 `blob:` URL、不发请求、不读盘。**
- docx-preview 对图片的 `new Blob(...)` + FileReader 于是走本地实现，图片
  变成 `data:` URL；CSP 的 `img-src 'self' data:` 已经允许它。
- **只有 view-doc 加载这个文件**；宿主 CSP、内容规则表、其他插件一个字
  未改。

复测（同一个 `rules` harness，即宿主规则表在场）：

| 模式 | 文档 | 内嵌图片 |
| --- | --- | --- |
| 修复 A（传 Uint8Array） | 2 节点 | `src=""`，`naturalWidth=0` |
| 修复 A + local-blob.js | 2 节点 | **`data:image/png;base64,…`，`naturalWidth=2`** |
| 外部图片 docx（`http://127.0.0.1:8765/ext.png`） | 2 节点 | `src=""`，**服务端日志 0 行**（curl 对照 200 有日志） |

**修复 B（宿主放行 `^blob:`）不再需要，未采用。** 若将来要放开，仍走审批；
本片证明页面层可以只靠自己。

**安全边界**：本片没有改任何宿主文件、CSP 或内容规则表；`local-blob.js`
代码里没有 `fetch`/XHR/WebSocket/beacon/eval，也没有 `"blob:"` 字面量
（Node 测试与静态闸都钉住）。外部图片被消毒器去掉 `src`、CSP 与规则表再挡
一次，负对照证明 0 请求。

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
           tools/csv-preview/render-queue.test.cjs \
           tools/doc-preview/local-blob.test.cjs        # 47 pass / 0 fail
四个空过滤基线各 1 pass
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
- 绕过 `proposalFailure` → `never uses 'PolterCSVSave.proposalFailure'`；
- 去掉 `local-blob.js` 的 `<script>` → `does not load local-blob.js`；
- 页面代码里加一个 `"blob:"` 字面量 → `builds a blob: URL`；
- 其他插件加载 `local-blob.js` → `loads view-doc's local Blob reader; it is that page's alone`；
- mac CSP 的 `img-src` 加 `blob:` → `plugin-page policy now mentions blob:`；
- mac 内容规则表加 `^blob:` → `content rule list now lets blob: through`。

local-blob 自身 4 条地板：data URL 改成 `blob:`、`slice` 忽略 end、
`install` 不换 FileReader、base64 丢首字节 —— 各红到对应断言。

WKWebView 读数（探针，本机，`covered`/`rules` 模式）：

- CSV covered：修复前 `rowCount 0, bodyStyleH "", raf 1`；修复后
  `rowCount 4, cellCount 12, bodyStyleH "88px", raf 1`。
- DOCX rules（`sample.docx`）：修复前 `documentChildren 0`，页面显示
  `The I/O read operation failed.`；修复后 `documentChildren 2`，无错误。
- DOCX rules + 图片：加 `local-blob.js` 后 `src="data:image/png;base64,…"`,
  `naturalWidth=2`；不加时 `src=""`、0。
- 外部图片 docx（本机 HTTP 8765）：页面 `src=""`，服务端 **0 请求**；
  同一服务 curl 对照 200 且日志有行。

## 5. 给 mac 测试席的复验（候选重新出包后）

1. CSV：打开 `utf8-lf.csv` → 列头 + `apple/pear/fig` 三行；滚轮能滚到
   `fig`；即使把 Polter 窗口放到别的窗口后面再切回来，行也在（同步首绘）。
2. CSV Edit → 点一个格 → 输入 → Enter；保存/离开按原验收。
3. DOCX：`sample.docx` 与 textutil 生成的 `sample2.docx` 都要正常显示文字，
   不再出现 `The I/O read operation failed.`；带内嵌图片的 docx 图片要显示
   （`data:` 来源）；带外部图片的 docx 不显示、机器上抓不到请求。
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
| `plugins/view-doc/page/local-blob.js` **新** | view-doc 独占的本地 Blob/FileReader（data: URL，无 blob:/网络） |
| `tools/doc-preview/local-blob.test.cjs` **新** | 7 条：字节往返、slice、data URL、install、base64、无网络 |
| `tools/the-preview-pages-are-read-only.py` | 首绘/Blob/read-only 映射/local-blob 独占/宿主 CSP 与规则表未放宽 |
| `tools/build-preview-fixes-3502/wk-preview-probe.swift` **新** | 可复现的 WKWebView 探针（手动，不进 CI） |
| `tools/build-preview-fixes-3502/FROZEN.txt` **新** | 本片增量清单 |
