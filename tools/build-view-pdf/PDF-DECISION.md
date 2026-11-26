# PDF：系统视图先验，再选 13.0 兼容的宽松许可方案

- 任务：#3498（工作目录 PDF/XLSX/DOCX/CSV 离线预览，分批冻结）。
- 本文件：**PDF 这一批的调查与决定**，不是实现。写于 2026-11-27，基线
  worktree `wt-3498`，HEAD `6164ea826`。
- 状态：**未做真机读数**（本席是开发席，不做真机、不大构建）。下面每一条
  都要由测试席在两端各取一格读数后才能变成结论；这里只写代码事实、
  官方资料和判定条件。

---

## 1. 结论（先看这段）

**PDF 的「显示」已经由系统视图提供，而且 Windows 上已有真机读数；这一批
不交付 `view-pdf` 插件。** 剩下的未知只有 mac 一格。

**已有读数（Windows，2026-11-11，任务 #3149）**：一个没有任何插件认领的
`.pdf` 走 `polter-file://<token>/`（`preview_page::show` 的 `.file` 路径，
不是插件页），WebView2 内置阅读器把整页画了出来——`polter-artifacts/3149/
REPORT-3149.md` §五、截图 `s5-pdf-rendered.jpg` / `s5-pdf-zoom.jpg`；日志
`polter-file://…/ -> 200`。该报告自己的结论是：「PDF 今天就能显示，不需要
为『显示』写 PDF 插件」。那份读数取自 `984cdb482`（当前 HEAD 是
`6164ea826`）；本席在 HEAD 上核过这条路径仍在（`preview_page.rs` 对
`matched == None` 仍走文件本身，`PreviewTicket.Presentation.file` 同理），
但**没有在新 HEAD 上重跑真机**。

**没读到的**：mac 的同一格。mac 的 `.file` 路径走 WKWebView，票据页 CSP
有 `object-src 'none'` / `frame-src 'none'`（`PreviewRoutes.policy`）；
主资源位置的 PDF 是否被 `object-src` 挡，没有在 13.x 上量过。**这一格
没出来之前，不能写「两端都行」。**

| 路 | 保住 macOS 13.0？ | 需要改宿主 CSP？ | 需要新二进制/新依赖？ | 现状 |
| --- | --- | --- | --- | --- |
| A. 系统视图（无插件的 `.file` 路径） | 是 | 否 | 否 | **Windows：已读数，可显示**；mac：**待一格真机** |
| B. `render: browser`（单独 WebView） | 是 | 否 | 否 | **排除**：这条路的策略本身就是「脚本与网络允许」(`Plugin.zig` 的 `Render.browser`、`PreviewBrowserView.swift`)，与本任务「不允许网络/宏执行」冲突 |
| C. PDF.js 4.0.379 legacy | **是**（构建目标 Safari ≥ 15.4） | **是**：插件页局部 `connect-src 'self'`，或改成脚本预载资源 | 只有 JS，无二进制 | mac 若 A 不成立时的主选 |
| D. PDF.js 5.4.54 legacy | **否**：构建目标 Safari ≥ 16.4 → macOS 13.3+ | 是（还要 `wasm-unsafe-eval`，或用 `useWasm:false` 降级 JPX/ICC/JBIG2） | 无 | **不用**：选它就是自行把支持面从 13.0 抬到 13.3 |
| E. PDFium WASM / 原生 PDFium | 是 | 是（WASM） | 是 | 最后手段；本批不评估 |

所以顺序是：**先让测试席把 A 的 mac 一格补上**；mac 也成立，PDF 就零依赖
收工（没有插件可加，也不需要本文件 §3 的任何东西）；mac 不成立，按 C 做，
并把 CSP 的局部放宽先报给总管（它改的是两端共用的
`PreviewPluginPage.policy` / `page_csp`，可能与 #3493 的变更屏改动撞车）。

---

## 2. 系统视图：代码上它已经是今天的默认路径

- 没有任何插件认领的文件，宿主画的是文件本身：
  `macos/Sources/Features/Preview/PreviewTicket.swift` 的
  `presentation` 在 `plugin` 不是 `.matched` 时返回 `.file`；Windows 的
  `windows/host/src/preview_page.rs::show` 对 `matched == None` 也是这个
  路径（注释：「a file nothing claimed is the file」）。
- 这条路的内容类型由 `PreviewRoutes.contentType`（Swift）与
  `polter_preview_route::content_type`（Rust）给；`.pdf` 两边都是
  `application/pdf`（`test/fixtures/preview-types.tsv:86` 的 `book.pdf`
  一行就是它）。
- 它**不是** `render: browser`：mac 的 `.file` 仍在带桥的壳里（
  `PreviewTicket.Presentation.file`），CSP 是 `PreviewRoutes.policy`，
  含：

  ```
  object-src 'none'; frame-src 'none'; connect-src 'none'
  ```

  这就是 A 的关键未知：**WKWebView 的原生 PDF 在主资源位置是否被
  `object-src 'none'` 挡住**。PDFKit 的插件在 WebKit 里以插件形式挂载，
  但主资源导航与 `<object>` 是不是同一条 CSP 检查，本席没有在 13.x 上
  量过，不能用「应该可以」当结论。
- Windows 侧：**已有真机读数**（#3149，见 §1）：无插件 `.pdf` 走
  `polter-file://`，WebView2 内置阅读器整页显示。没有官方文档承诺自定义
  scheme 的 PDF 支持，但这一格读数比文档强。MicrosoftEdge/WebView2Feedback
  #5463（2025-12）是通过 `WebResourceRequested` 流式喂 PDF 的用法在 Edge
  143 上开始崩的报告——它是另一条路，提醒的是这条能力可能随 Edge 版本
  漂移，所以新 HEAD 上仍值得复看一眼。

### 1.1 给测试席的最小读数（**只需要补 mac**，不需要写代码）

Windows 那一格已经有过（§1），除非当前构建复验。mac 上：

1. 拿一个一页的文本 PDF（无 CJK、无嵌入字体）命名为 `smoke.pdf`，
   在当前构建里打开。记录：画面是否出来、是整页还是空白、有没有工具栏。
2. 同机再拿一个扫描件（JPX 或 JBIG2）与一个加密 PDF，各开一次。
3. **地板**：在测试树里把 `PreviewRoutes.contentType` 的 `.pdf` 临时改成
   `text/plain` → 页面必须不再显示 PDF。这一步证明你看到的是 PDF
   渲染器，不是别的东西画出来的。
4. 若 mac 显示：A 两端成立，PDF 不需要插件；把 `s5` 式的截图与日志
   `polter-file:// … 200` 存进 `polter-artifacts/3498/`。
   若 mac 不显示：记录 CSP 报错（WKWebView 的 console 或
   `Info.plist`/日志能拿到的部分），直接进 C。

---

## 3. C 路线：为什么是 PDF.js 4.0.379，而不是 5.4.54

官方 `gulpfile.mjs` 的 `ENV_TARGETS`（2026-11-27 从 GitHub tag 抓取）：

| 版本 | `ENV_TARGETS` 里的 Safari | 对应 macOS | 其他 |
| --- | --- | --- | --- |
| 4.0.379 | `Safari >= 15.4` | 12.3+，**覆盖 13.0** | `dependencies` 里列 `canvas`、`path2d-polyfill`（Node 渲染用） |
| 4.10.38 | `Safari >= 16.4` | 13.3+ | 无运行时依赖 |
| 5.4.54 | `Safari >= 16.4` | 13.3+ | 引入 WASM（`openjpeg.wasm` / `qcms_bg.wasm`） |

仓的 `MACOSX_DEPLOYMENT_TARGET` 是 13.0/13.1。**5.4.54 会把支持面抬到
13.3**，正是任务里「不自行降低支持面」不允许的。4.0.379 是唯一既
Apache-2.0、又不抬支持面的现代版本。

4.0.379 的产物（解包 npm tarball 实核）：

- `legacy/build/pdf.min.mjs` 359,829 B；`pdf.worker.min.mjs` 1,082,862 B。
- `cmaps/` 169 个 `.bcmap`，1.6 MB（Adobe BSD 风格许可，`cmaps/LICENSE`）。
- `standard_fonts/` 800 KB：Foxit 10 个 `.pfb`（BSD-3，
  `LICENSE_FOXIT`）+ Liberation 4 个 `.ttf`（**GPLv2 + 字体例外**，
  `LICENSE_LIBERATION`）。
- `image_decoders/` 1.0 MB（JBIG2/JPX 的 JS 解码器，可选）。
- **没有 `wasm/`，产物里 `useWasm`/`wasmUrl` 出现 0 次**：4.0.379 不需要
  WASM，所以**不需要 `wasm-unsafe-eval`，也不需要给插件页 MIME 表加
  `wasm`**。这是它相对 5.x 的另一个好处。

### 3.1 CSP：需要什么，为什么是局部的

4.0.379 的 worker 用 `fetch()` 取 `.bcmap` 与标准字体（产物里
`pdf.worker.min.mjs` 有 29 处 `fetch(`；工厂接口是
`BaseCMapReaderFactory._fetchData` / `BaseStandardFontDataFactory._fetchData`，
`legacy/build/pdf.mjs:9247` 起）。插件页现在的策略是
`connect-src 'none'`，所以：

- **最小改动**：插件页策略里 `connect-src 'self'`。`'self'` 是
  `polter-plugin-page://<key>`，仍然到不了网络，也到不了票据的
  `polter-file:`；页面本来就只能用 `<script>`/`<img>` 读自己的静态资源，
  这条改动不打开「第二条读文件的路」。但它改的是**两端共用的宿主文件**
  （`PreviewPluginPage.policy` 与 Windows `page_csp`），必须先报，且要
  和 #3497/#3493 对一下有没有人也在改这两个文件。
- **不改宿主**：做一个 `tools/build-view-pdf/`，把 169 个 `.bcmap` 与选定
  的标准字体编码成 `<script src>` 可加载的资源，再在页面里实现
  `CMapReaderFactory` / `StandardFontDataFactory` 子类从内存取。`script-src
  'self'` 已经允许，宿主一个字不用动。代价是 base64 膨胀约 1.33 倍
  （cmaps 1.6 MB → ~2.1 MB 脚本）与一个自定义构建步骤。worker 仍是
  `new Worker(..., {type:"module"})`，同源，`worker-src` 回退到
  `script-src 'self'`；**这一条同样要真机验**。

### 3.2 标准字体的许可证是一个单独的决定

PDF.js 把 Helvetica/Times/Courier 映射到 `LiberationSans*.ttf`
（`pdf.worker.mjs:22398` 的 `t.Helvetica = "LiberationSans-Regular.ttf"`）。
所以「只带 Foxit 的 BSD 字体」会让未嵌入的标准字体走另一条路：

1. **不设 `standardFontDataUrl`、依赖 `useSystemFonts`**（浏览器默认
   true）：用系统字体画，度量可能与原 PDF 略有差异。许可证最干净。
2. **只带 Foxit**：符号/装饰字体正确，正文标准字体仍走系统字体。
3. **带 Liberation**：最接近 PDF.js 的默认行为，但要把这 4 个 ttf 作为
   **GPLv2 + 字体例外组件**单独列进许可清单；不能说「整个包是
   Apache-2.0」。字体例外允许嵌入文档，但随包分发字体文件本身要按
   GPL 处理。

建议：先按 1 做语料读数（未嵌入 Helvetica/Times 的 PDF 占语料多少、度量
差多少），只有明显不可接受才进 3。

### 3.3 大文件与密码

- 用 `info.size` 设门（建议首版 64 MB；测试席量 1/10/50/100 MB 后再定）。
- 超过阈值用 `PDFDataRangeTransport` 接桥的 `read(offset,length)`
  （每次 ≤ 4 MiB），首屏只取需要的页；不整份进内存。
- 加密 PDF 用 `onPassword` 回调；拒绝/错密码给明确句子，不空白。
- XFA、JBIG2、JPX、ICC 的表现在语料上记，不宣称「和 Acrobat 一样」。

---

## 4. 本批为什么停在这里

- `view-csv` / `view-sheet` / `view-doc` 已经作为第一批交付，且它们的
  判据（只读、离线、大小门在读之前、bundle 钉版）可以在这棵树上自动
  跑，不需要真机就能证。
- PDF 的「显示」在 Windows 上已经有真机读数、且走的是宿主既有的 `.file`
  路径，不需要插件；mac 一格未读。**在这一格之前写 `view-pdf`，是在为
  一个可能不需要的功能引入 3–4 MB 的 JS、一次局部 CSP 放宽（或一套资源
  预载构建）和一套字体许可证决定。** 这正是本任务说的「先调查系统视图
  能否满足」。
- 下一批的入口条件（**先满足 1 才谈别的**）：
  1. mac 的 A 路线读数到手，并写明截图/日志路径；
  2. **只有 mac 读数否**时才开工 C，且：总管批准局部 `connect-src
     'self'`（或批准资源预载方案），确认 #3493/#3497 没有同时改
     `PreviewPluginPage.swift` / `preview_page.rs`；
  3. 标准字体走 §3.2 的哪一条已拍板；
  4. 测试席愿意接 §3.3 的语料与地板。
- 若 mac 读数**是**：PDF 这一项到此为止，关单时写「系统视图，两端已有
  读数」，不要在交付里另建一个 `view-pdf`。
