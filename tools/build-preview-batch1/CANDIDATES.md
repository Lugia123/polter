# 预览组件选型核对（第一批：CSV / XLSX / DOCX）

- 任务：#3498。核对日期：2026-11-27。
- 方法：从 **官方 npm registry / 官方 CDN tarball** 取包，读 `package.json`、
  解包后的 `dist/` 与许可证文件；sha256 是自己算的。没有 `npm install`，
  没有从下载物里执行任何东西。
- 这张表只记录**本批实际核对过**的候选。PDF 的版本核对在
  `tools/build-view-pdf/PDF-DECISION.md`。

---

## 1. 实际随包的组件

| 组件 | 版本 | 许可证 | 运行时依赖 | 随包文件 | tarball sha256 | 文件 sha256 |
| --- | --- | --- | --- | --- | --- | --- |
| SheetJS CE | 0.20.3 | Apache-2.0 | `package.json` 里 `dependencies: {}`（full bundle 自包含） | `plugins/view-sheet/page/vendor/xlsx.full.min.js`（951,904 B） | `8dc73fc3b00203e72d176e85b50938627c7b086e607c682e8d3c22c02bb99fe8` | `cc015130aa8521e7f088f88898eba949ccdcbfb38df0bd129b44b7273c3a6f41` |
| docx-preview | 0.4.1 | Apache-2.0 | `jszip >=3.0.0`（见下） | `plugins/view-doc/page/vendor/docx-preview.min.js`（75,527 B） | `b5c34d9fb04b3d70ba8cde8a71e2d361325993652ea917817654ed9431750432` | `c4a133c65a112799e35b143c572dfff9e923a3bf39b5fd3b07a06aa0f8f530c2` |
| JSZip | 3.10.2 | **MIT OR GPL-3.0-or-later，本仓取 MIT** | `lie ~3.3.0`、`pako ~1.0.2`、`readable-stream ~2.3.6`、`setimmediate ^1.0.5`（**全部打进 `jszip.min.js`，运行时不取网络**） | `plugins/view-doc/page/vendor/jszip.min.js`（97,781 B） | `4ee15dcb3f5433b736a41d091bcad37facee4a4aa96f9e21194789da886ac226` | `7f839b2d4688b845c105ebf5d2f9803075f91ea0fe72bdaac176c3a04dd3d2c1` |

### 1.1 SheetJS 的 CDN 与归属

- **不能用 `npm i xlsx`**：npm registry 的 `xlsx` 停在 0.18.5；官方文档把
  `cdn.sheetjs.com` 说成 CE 的权威来源。本批钉的是
  `https://cdn.sheetjs.com/xlsx-0.20.3/xlsx-0.20.3.tgz`
  （2,409,319 B，sha256 上表），从里面只取
  `package/dist/xlsx.full.min.js`。
- SheetJS 的许可证页（`docs.sheetjs.com/docs/miscellany/license`，
  2026-11-27 抓取）要求分发时：
  1. 在开源披露里写它给的归属句；
  2. 保留版权与许可声明；
  3. 记录对 SheetJS 源文件的修改。
- 本批的对应物：
  - `plugins/view-sheet/page/vendor/LICENSE-sheetjs.txt`（Apache-2.0 全文）；
  - `plugins/view-sheet/page/vendor/NOTICE-sheetjs.txt`（归属句 +
    「未修改」声明）；
  - 包本身未改动，所以第 3 条是「没有修改」。

### 1.2 JSZip 的传递依赖与 MIT 通知

`jszip.min.js` 是一个 browserify bundle，里面已经包含 `pako`、`lie`、
`setimmediate`、`readable-stream`。这四个都是 MIT，但它们的许可通知在
bundle 里没有完整保留（只有 pako 被文件头点名）。本批从各自官方
tarball 抽出许可证，汇总到：

- `plugins/view-doc/page/vendor/LICENSE-jszip-deps.txt`

`tools/build-view-doc/source.json` 记录了这四个包的版本、它声明的 semver
范围与 tarball sha256。**这解决了「MIT 要求通知随附」这一条，不表示
JSZip 的 GPL 分支被使用**：本仓取 MIT 分支。

---

## 2. 核对过但没有采用的候选

| 候选 | 版本 | 许可证 | 依赖 | 本批不用的原因 |
| --- | --- | --- | --- | --- |
| `tabulator-tables` | 6.7.1 | MIT（LICENSE 原文，Copyright 2015–2026 Oli Folkerd） | `dependencies: {}` | 455,489 B 的 `tabulator.min.js`；包里带 `fetch(` ×2、`XMLHttpRequest` ×1（它的 ajax 模块，不配置就不会调用），还有 66 处 `innerHTML`。本批的 CSV 表格是自写的零依赖视窗（表头排序/筛选/虚拟滚动），不需要再引一个带网络代码的 bundle，也就不会为了「它其实没被调用」在 bundle 闸里开一次口子。**如果测试席认为自写表格不够用，它是第一备选**，但那时要把这两处网络 API 的允许写进闸的理由里。 |
| `ag-grid-community` | 36.3.0 | MIT | `ag-stack`、`ag-charts-types`（MIT） | 体积大；社区版与企业版的功能边界没有逐项核。 |
| `papaparse` | 5.7.1 | MIT | 无 | 只适合只读解析；不保留引号/空字段的原始形态，做不了「无损保存」。本批的无损扫描器是自写的，`tools/csv-preview/scan.test.cjs` 钉住往返。 |
| `mammoth` | 1.13.0 | BSD-2-Clause | jszip、@xmldom/xmldom、argparse、underscore 等 | 语义化 HTML，不保留版式；本批要「看起来像文档」，选 docx-preview。 |
| `handsontable` | 19.0.0 | 非商业免费 / 商业付费 | — | **排除**：商用要买。 |
| `exceljs` | 4.4.0 | MIT | jszip、archiver、fast-csv、unzipper 等 | 只吃 xlsx，不吃 xls/ods；本批要格式覆盖，选 SheetJS。 |

---

## 3. 许可义务（这批分发时要带的）

| 组件 | 随包文件 | 义务 |
| --- | --- | --- |
| SheetJS CE | `LICENSE-sheetjs.txt`、`NOTICE-sheetjs.txt` | Apache-2.0 全文；SheetJS 指定的归属句；未修改声明 |
| docx-preview | `LICENSE-docx-preview.txt` | Apache-2.0 全文；版权行（包内 `@license` 头保留） |
| JSZip（MIT 分支） | `LICENSE-jszip.txt`（双许可原文）、`LICENSE-jszip-deps.txt` | MIT 文本；捆绑的 pako/lie/setimmediate/readable-stream 各自的通知 |
| 本仓页面代码 | 随插件目录 | 本仓 MIT |

**没有**随包的：GPL/AGPL 组件、商业包、MuPDF/Poppler/OnlyOffice 类
copyleft 渲染器。JSZip 的 GPL 分支没有被使用（选了 MIT）。

---

## 4. 复核方法（下次换版本时照做）

```sh
node tools/build-view-sheet/fetch.mjs          # 核 SheetJS 的钉
node tools/build-view-doc/fetch.mjs            # 核 docx-preview + JSZip 的钉
python3 tools/the-preview-pages-are-read-only.py   # 核 bundle/许可/页面契约
```

换版本时三件事一起改，缺一不可：`source.json` 的 URL/版本、新 tarball 的
sha256、`BUNDLE.sha256`。只改其中一件会被上面第三条闸红出来。
