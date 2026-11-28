# #3498 第二片：CSV 单元格编辑与无损重写

- 日期：2026-11-27。树：`wt-3498`，HEAD `6164ea826`。
- **取代** `tools/build-preview-batch1/LIMITS.md` 里「`view-csv` 只读」的那几句；
  `view-sheet` / `view-doc` 仍按第一批的只读判据。
- 本树**没有** 3493/3492 的保存链（`confirmSave`、`can_edit` 都不在 HEAD）。
  页面按 `SAVE-PAGE-CONTRACT.md` 写，运行时按 `info` 降级：本树里
  `can_edit` 缺失 ⇒ 编辑按钮不出现，任何保存路径都不会被调用。真机编辑要
  等合并后的测试席。

## 1. 可编辑范围

同时满足才可编辑，否则只读并在头部显示**具体**原因：

| 条件 | 依据 |
| --- | --- |
| `info.can_edit === true` | 3493 `Tickets.bindEdit`：只有匹配插件声明 `edits` 且票据已绑定时为真 |
| `info.editable === true` | 核 `Text.notEditable`：≤ 1 MB、整份读过、UTF-8（可带 BOM）、非二进制、非容器 |
| `info.version` 非空 | 核 `resolve` 的 `writeEditInfo`；`propose` 用它做 base |
| 解码结果是 UTF-8（含 BOM） | 页面 `scan.js` 的 `detectEncoding`：BOM 或合法 UTF-8 |
| 行尾不混、无孤立 CR | 页面 `save-model.js`：`textEol`（与核 `eolOf` 同规则） + `mixedEol`（记录分隔符视角） |
| 文件大小 ≤ 1 MiB | 页面再查一次（核已查；这里是为了给出一句可读的话） |

非 UTF-8（GB18030/Big5/UTF-16/未知）、混合行尾、超过 1 MB 一律**只读 + 明示**，
没有保存按钮，`window.__polterSave` 也不定义（host 把它当 false，不会离开）。

## 2. 引号内换行 × 记录分隔行尾（supervisor 追加的一格）

**核的 `Text.eolOf` 数的是整份文件里每一个 `\n`**，包括引号字段里的；
因此「记录分隔是 LF、引号里是 CRLF」在核看来就是 `mixed`，`Write.begin`
直接拒绝（`Write.zig:726` 的测试：`expectFailed(.mixed_eol, begin("mixed.txt"))`）。
页面不能只按记录分隔符判断，否则会把这种文件当 LF 放行，保存时把引号里的
字节悄悄改掉。

| 记录分隔 | 引号内换行 | `textEol`（=核） | 可编辑 | 保存文本 | 说明 |
| --- | --- | --- | --- | --- | --- |
| LF | 无 / LF | `lf` | **是** | 原样（记录分隔 LF） | 字节不变 |
| LF | CRLF | `mixed` | **否**（`mixed-eol`） | 不调用 | 核会拒绝；页面也不放行 |
| CRLF | 无 / CRLF | `crlf` | **是** | 引号内 CRLF→LF，记录分隔 LF | 核 `bodyOfMine` 做同样转换；`render` 把每个 LF 还原成 CRLF，所以无改保存字节不变 |
| CRLF | LF | `mixed` | **否**（`mixed-eol`） | 不调用 | 同上 |
| 任意 | 孤立 CR（不作为记录分隔） | 核忽略它 | **是** | CR 原样保留 | 它是内容；`serializeLF` 只在记录内做 `\r\n`→`\n`，不会碰孤立 CR |
| 孤立 CR 作记录分隔 | — | 核不认为它是行尾 | **否**（`mixed-eol`） | 不调用 | 扫描器会把它当分隔符，保存会把 CR 变成 LF；直接拒绝 |

实现落点：

- `scan.js` 的 `serializeLF`：**先在记录内部**把 `\r\n` 换成 `\n`，再附加本函数
  自己的 `\n` 分隔符；这样记录末尾的孤立 CR 不会和附加的 `\n` 拼成新的 CRLF。
- `save-model.js` 的 `textEol`：逐 `\n` 看前一个字节是不是 `\r`，与 `eolOf` 同规则。
- `save-model.js` 的 `mixedEol`：记录分隔符视角，专门抓「孤立 CR 被当成分隔符」。
- 两个判断任一为「混」就只读，**没有第三条「猜一个统一行尾」的路**。

## 3. 保存路径（唯一）

```
页面单元格编辑 → setField(model, recordIndex, col, value)
   ↓  dirty=true，polter.dirty(true)
window.__polterSave / 「保存」
   ↓  if (!hasChanges()) → dirty(false)，return false（不 propose）
polter.propose(serializeLF(model), info.version)
   ↓  refused / status:"failed" → 显示句子，保持 dirty
proposalSummary + saveBlocked
   ↓  conflicts 或 disk_changed → 不确认，保持 dirty
polter.confirmSave(proposal_id)
   ↓  只有 status:"written" 才 true；cancelled/changed/blocked/failed/抛错都 false
重新 info() + 整份重读 → 重建模型，dirty=false
```

- **单飞**：`state.saving` 期间第二次 `__polterSave` 立即 false，不会起第二个提议或对话框。
- **没有第二条写路**：页面只调用 `propose`/`confirmSave`/`dirty`；桥没有 write。
  静态闸禁止页面出现 `showSaveFilePicker`/`createWritable`/下载/文件句柄。
- **排序/筛选是视图**：`values[view[vi]].recordIndex` 指回原记录；序列化按
  `model.records` 原序。`serializeLF` 有测试钉住。
- **改回原值不算改动**：`setField` 与字段的 `original` 比较；该记录没有其它
  脏字段时 `record.dirty=false`，保存文本回到原始 `raw`。所以「编辑后又改回去」
  不会发起提议。
- **一段时间内只有一份草稿**：保存期间禁止再进入单元格编辑（`state.saving`
  守卫），避免把保存开始后的输入丢掉。

## 4. 核的既有证据（没有在本席重跑 zig；真机专席复核）

| 判据 | 核证据（`src/poltergeist/files/Write.zig`） |
| --- | --- |
| CRLF 文件写回 CRLF，编辑器给 LF 也一样；编辑器给 CRLF 不会变成两个 CR | 测试 `2562 C3: line ends, BOM and the final newline are the file's, not the editor's`（:553） |
| BOM 保留 | 同上（`bom.txt`：`\xEF\xBB\xBFa\nB\n` → 同样带 BOM） |
| 末尾有无换行是文件的；空文件按文本 | 同上（`nonl.txt`/`nl.txt`/`empty.txt`） |
| 混合行尾在 `begin` 就拒绝 | 测试 `2562 C3: what the editor may not hold is not opened...`（:712，`mixed.txt` → `.mixed_eol`） |
| 改过的文本按编辑器的内容写，版本回读是文件的 | 测试 `2562 C3: an unchanged disk saves what the editor holds...`（:536） |
| propose 与 commit 之间磁盘变了：不写，回到合并/冲突 | 测试 :617、:644 |
| CRLF 文件恰好写一次 CRLF | 测试 :816 |

**「不改不写」是页面的行为，不是核的行为**：`runSave` 在
`if (!hasChanges())` 时直接 `dirty(false)` 并返回，不调用 `propose`；因此
「没改保存」连提议都不会产生。Node 测试 `no change means no draft` 钉住
`hasChanges` 与 `serializeLF`；静态闸按源码顺序钉住 guard 在 `polter.propose(`
之前（把 guard 挪后或删掉，闸红）。核没有「文本与基线相同就跳过写入」的测试，
因为页面根本不问；这是比「写了相同字节」更强的一条。

## 5. 本片测试与地板（已跑，Node）

```
node --test tools/csv-preview/scan.test.cjs tools/csv-preview/save.test.cjs
# 35 pass / 0 fail
node --test --test-name-pattern=zz-nothing-matches ...scan.test.cjs  # 1 pass
node --test --test-name-pattern=zz-nothing-matches ...save.test.cjs  # 1 pass
```

保存侧 19 条覆盖：未改 LF/CRLF/无末尾换行、引号内 CRLF、孤立 CR、
单格只改一行、排序不改序、改出分隔符/引号/换行的引号转义、五种只读原因、
四种 `textEol` 形状、引号内换行 × 记录行尾的组合、summary/blocked、
改回原值无草稿。

地板（读数在交付报告）：

| 变异 | 红在哪 |
| --- | --- |
| 未改记录不再用 `raw`，改从 value 重建 | 引号内 CRLF / 孤立 CR 两条 |
| 保存文本总加末尾换行 | 无末尾换行 |
| 保存按记录逆序写 | 排序是视图 + 多条往返 |
| `textEol` 不看混合 | 引号内换行 × 记录行尾 |
| `can_edit` 不检查 | 只读原因 |
| 1 MiB 不检查 | 只读原因 |
| `saveBlocked` 不看 conflicts | 冲突阻断 |
| `setField` 永远标脏 | 改回原值无草稿 |

静态闸的 5 条地板（`edits:true` 缺失/多余、`__polterSave` 定义丢失、
`showSaveFilePicker`、`hasChanges` guard 挪后或删除）也都各红一句。

## 6. 真机验收（合并 3493/3492 后，两端各一遍）

1. 打开一个 UTF-8 CSV：出现「编辑」「保存」；改一个格 → 出现未保存标记；
   保存 → 宿主自己的确认框 → 写回。
2. **不改任何格直接触发保存/离开**：不出现确认框、磁盘字节不变（比较
   `shasum -a 256`）。
3. 改一个格保存：`propose` 的 segments 只有那一行/那个字段；文件其余行字节不变。
4. 排序/筛选后改一格保存：文件顺序不变，只有那一行变。
5. 改回原值再保存：没有草稿、没有确认框、没有写入。
6. 引号内含 CRLF 且记录 CRLF：可编辑；不改保存字节不变（BOM/CRLF/末尾换行
   由核还原）。引号内含 LF 而记录 CRLF（或反过来）：只读并显示「行尾不统一」。
7. 非 UTF-8（GB18030）/ >1 MB / 混合行尾：只读 + 明确句子，**不显示保存**。
8. 外部改文件：保存得到冲突/`disk_changed` 阻断，不覆盖；离开被阻止。
9. 单飞：保存确认框还没答时再次触发离开/保存，第二次立即 false，不叠框。
10. 两端各一次；Windows 用专职测试机，mac 用 poltertest 账号。

## 7. 文件

| 文件 | 变更 |
| --- | --- |
| `plugins/view-csv/page/scan.js` | `serializeLF`、字段 `original`、`setField` 回退清脏 |
| `plugins/view-csv/page/save-model.js` **新** | `EDIT_LIMIT`、`textEol`、`mixedEol`、`editableScope`、`proposalSummary`、`saveBlocked`、`changeCount`、`hasChanges` |
| `plugins/view-csv/page/index.html` | 编辑/保存/撤销、只读原因、单元格输入、dirty、`__polterSave` |
| `plugins/view-csv/plugin.json` + `i18n/zh-Hans.json` | `edits: true`、描述更新 |
| `tools/the-preview-pages-are-read-only.py` | view-csv 例外；编辑路径与「不直接写盘」判据；Office 仍禁 `edits` |
| `tools/csv-preview/save.test.cjs` **新** | 保存侧 19 条 |
| `tools/build-preview-batch2/FROZEN.txt` **新** | 本片增量冻结清单 |
