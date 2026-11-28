# 第一批预览：安全边界与资源上限判据

任务 #3498。适用于 `view-csv`、`view-sheet`、`view-doc`（PDF 见
`tools/build-view-pdf/PDF-DECISION.md`）。

这份文件是给测试席的验收单：哪些是代码里已经钉住的、哪些只能在真机上量、
每条用什么读数判定。**没有真机读数之前，不要在任何交付里写「已验」。**

---

## 1. 三个插件共同的安全边界

| 项 | 值 | 钉在哪 |
| --- | --- | --- |
| 读文件的范围 | `reads: "file"`（只有票据自己的这个文件） | 三个 `plugin.json`；`tools/the-preview-pages-are-read-only.py` 检查 |
| 网络 | `network` 不声明（默认 `false`）；页面代码里没有 `fetch`/`XMLHttpRequest`/`WebSocket`/`sendBeacon` | 清单 + 闸的第 3 面 |
| 写 | 不声明 `edits`/`hands_edit_to`；页面不调用 `propose`/`dirty` | 清单 + 闸的第 2 面 |
| 宿主 CSP | **一个字没改**：`connect-src 'none'` 仍在（mac `PreviewPluginPage.policy`，Windows `page_csp`） | 本批没有 diff 到这两个文件 |
| 动态代码 | 页面与随包 bundle 里没有 `eval`/`new Function` 的可用路径（PDF.js 之外的三个 bundle 里 `new Function` 只有 JSZip 的 `setImmediate` 字符串兜底，我们从不传字符串） | 闸的第 3/5 面 |
| DOM 注入 | 所有文件内容经 `textContent` 进入 DOM；三个页面都没有 `innerHTML` 赋值；docx 额外做 DOM 清洗（见 §4） | 闸的第 3 面 + docx 页的 `sanitize` |
| 随包输入 | 三个 vendored 文件是官方 tarball 的原始文件，sha256 钉在 `tools/build-view-*/source.json`；换一个字节闸就红 | 闸的第 5 面 |

**不允许**为了这三个插件放宽 `connect-src`、`script-src`、`img-src` 或
加 `'unsafe-eval'`。需要放宽的只有 PDF 路线（见 PDF 决定），而且要单独报。

---

## 2. 资源上限（页面自己执行的）

| 插件 | 单次 `read` | 整文件上限 | 渲染上限 | 超限时 |
| --- | --- | --- | --- | --- |
| `view-csv` | 4 MiB（宿主 `readMax`） | **16 MiB** | 200,000 行、200 列 | 在读**之前**给一句「超过预览会读取的 16 MB」，不读；行/列截断只提示，不丢文件 |
| `view-sheet` | 4 MiB | **16 MiB** | 首屏 300 行、100 列；每次「再显示 300 行」向上到 3,000 行 | 同上；截断在 footer 说明 |
| `view-doc` | 4 MiB | **16 MiB** | 整篇渲染（docx-preview 不分页虚拟化） | 同上 |

说明：

- 三个页面的 `info.size > MAX_BYTES` 都出现在 `await readAll(` **之前**
  （闸的第 4 面按源码顺序检查）。超限的文件一个字节都不会被读。
- `view-sheet` 与 `view-doc` 必须整份进内存（zip/工作簿不能从前缀解析），
  所以 16 MiB 不是「建议」而是「能不能打开」的界线。测试席量完
  1/10/50 MB 后可以改，但要同步改 `source` 和闸里的上限。
- `view-csv` 的 16 MiB 是保守值：10 万行 × 40 字节 ≈ 4 MB，16 MiB 足以
  覆盖常见导出，同时不让一个 200 MB 的日志把 WebView 拖死。

---

## 3. CSV / TSV 的判据

代码侧已经自动跑的：

- `node --test tools/csv-preview/scan.test.cjs`：16 条，含
  **解析→原样序列化逐字节等于输入**（含引号、引号内换行、CRLF/LF/CR
  混用、无末尾换行、空字段、尾随空字段、`sep=`、2000 条随机文本），
  以及编码识别（BOM / 合法 UTF-8 才算确定；非法 UTF-8 必须是
  `certain:false`，不能猜成 GB18030/Big5）。
- 基线：`node --test --test-name-pattern=zz-nothing-matches
  tools/csv-preview/scan.test.cjs` 是 **1 pass**（node 的空过滤基线，不是 0）。

真机验收（两端各一次）：

1. 打开一个带引号、内含逗号和换行的 CSV：表格列数正确，引号里的换行
   不把行拆开。
2. 打开一个 CRLF 文件与一个混合行尾文件：都能显示（本页只读，不涉及
   保存；核的混合行尾限制是 W5 的事）。
3. 编码：
   - UTF-8 / UTF-8 BOM / UTF-16LE 自动识别；
   - 一个 GB18030 文件自动识别应显示「未知」而不是猜成 Big5；手动选
     GB18030 后中文正确；
   - 手动选错编码后再选对，字符随之变化（用的是同一份字节）。
4. 排序/筛选只改视图：记下排序后的第一行，切到「源文本」仍与原文一致。
5. 上限：造一个 17 MiB 的 CSV，必须**立刻**显示超过上限的句子。
   **地板**：把 `readAll` 的第一行临时改成 `throw "read was attempted"`，
   再开那个 17 MiB 文件——如果看到的是「read was attempted」，说明大小
   门没有挡在读之前；恢复后必须看到超限句子。这个地板不需要读文件成功，
   所以不依赖大文件真的能打开。

## 4. XLSX / ODS 的判据

1. 语料：合并单元格、日期、带数字格式的数、公式（有缓存值）、多
   sheet、隐藏 sheet、1/10 MB、`.xls`、`.ods`、损坏 zip、密码保护。
2. 每个 sheet 抽 20 个格与 Excel/LibreOffice 对照值、日期、数字格式；
   合并格不错位；sheet 标签可切换，隐藏的有标记。
3. 公式显示**保存时的缓存值**，没有缓存值的显示「—」，标题里是公式；
   不宣称重算。
4. 样式（字体/填充/边框）**不显示**是预期，不要在验收里记成缺陷。
5. 上限：17 MiB 的文件显示超限句子；**地板**同 §3.5。
6. 密码/损坏：一句话，不空白。

## 5. DOCX 的判据

1. 语料：标题/列表/表格/图片/页眉/页脚/脚注、1/10 MB、`.docm`。
2. 顺序正确；图片离线显示；页眉页脚在；`.doc` **不由本插件认领**，
   落到宿主对无主文件的默认显示（不承诺渲染）。
3. **DOM 清洗的真机证据**：起一个本地 HTTP 服务（例如
   `python3 -m http.server 8765`），造一个引用
   `http://127.0.0.1:8765/x.png` 的外部图片关系的 docx。打开后：
   - 服务端日志必须是 **0 次请求**；
   - 页面里那张图不显示（或显示 alt），不是一张加载失败的图。
   这是「`connect-src 'none'` 之外，页面自己也不请求」的读数。
   **地板**：临时把 `sanitize` 的 URL 判断改成永远返回 `true`，同一个
   docx 再开一次——如果服务端看到请求，说明清洗那一步是真的在挡；
   恢复后必须回到 0。
4. 宏：`.docm` 打开后没有任何执行痕迹（VBA 不在 JS 渲染路径里）；
   页头写着「宏不会执行」。
5. 上限：17 MiB 显示超限句子；**地板**同 §3.5。
6. 版面：与 Word 有差异是预期的（HTML 能力限制）；记录差异，不要写成
   「和 Word 一样」。

## 6. 两端必须各取一格的项

- 三个插件**各开一个正常文件**：首屏是否出来（不是空白、不是一句
  报错）。
- 三个页面的**颜色/字体**是否跟随窗口（`look()` 没接上时是默认色，
  不算缺陷，但要记录）。
- 大小门与上面的三条地板。
- Windows 上额外确认插件页资源 `page/scan.js`、`page/vendor/*.js` 都以
  `text/javascript` 发出（宿主是 `polter-plugin-page://`；MIME 表本来就有
  `.js`/`.mjs`，本批没有改它）。
