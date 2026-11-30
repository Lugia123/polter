# 项目自动保存：结构与 scrollback

> **版本注（v0.11.2492）：** 下文「tab 和项目绑定还不存在」属于设计起点；当前 `ProjectLink.swift` 处理项目订单，mac `ProjectScrollback.swift` 与 Windows `project_session.rs` 实现快照及项目会话。旧设计推导保留，未对每条恢复行为做真机复测。

> 最后更新对应的 git commit：`3714cf132`
> 校验方式：`git log -1 --format='%H %h %ad %s'`

## 本文覆盖什么

- 「重新加载项目后，每个 pane 里看不到以前跑过的东西」这件事要怎么做。
- 为什么这件事必须是**自动保存**，不能是「存盘那一刻抓一次」—— 强制重启、掉电、崩溃都没有那一刻。
- 为什么自动保存的前提是一个现在**还不存在**的东西：**tab 和项目的绑定**。
- 自动保存把误操作变成永久的，这个代价怎么办。
- 为什么这不是一个序列化任务：编解码已经在仓里，而且是双向的。
- 上限的语义（**定量循环，不按时间**）、它落在哪一层、以及为什么这一层是唯一能落的地方。
- 每个平台各要改什么，以及为什么工作量**不对称到可以只写一遍核心**；以及为什么 GTK 不在其中。
- 哪些东西恢复不了，以及为什么接受。

## 本文不覆盖什么

- 命令历史（shell 上箭头能翻出来的那些）。那是**另一件事**，已经做完了，见 `src/CommandHistory.zig` 的模块注释和 `src/Project.zig:49-75` 的 `Leaf.history`。本文要做的是**屏幕上的内容**，两者在实现上没有一行重叠。
- 快照线格式本身。见 `src/terminal/snapshot/main.zig:21-63` 与 `src/terminal/snapshot/AGENTS.md`。
- 构建与运行命令。唯一权威是 [preview-manual.md](preview-manual.md)。

## 一、先把问题和现状对齐

目前「重新加载项目」恢复的是：窗口、分屏树、每个 pane 的工作目录、每个 pane 的 shell 命令历史。**不恢复屏幕内容** —— 打开一个几天前存的项目，每个 pane 都是一个干净的新 shell。

要注意 `Leaf.history` 恢复的是什么：它是一个 HISTFILE 形状的文件（`src/CommandHistory.zig` 的模块注释说明了它是**故意**长成这个形状的，好直接交给 shell），作用是让**上箭头能翻出旧命令**。它从来就不是屏幕内容，也装不了屏幕内容 —— 它只有命令行本身，没有输出、没有颜色、没有换行位置。

所以缺的那半是终端的 **scrollback**，和命令历史是两个不相干的东西。

## 二、决定性的事实：编解码已经有了，而且能往回写

`src/terminal/snapshot/` 是一套**双向**的编解码器。这一节的每一条都在 `3714cf132` 上核过。

**导出**：`src/terminal/snapshot/snapshot.zig:44` 的 `encode` 吃一个 `*const Terminal`，写出的东西包含 primary 和 alternate 两个屏、以及**全部 scrollback 历史页**（`snapshot.zig:60-95`；记录顺序 TERMINAL → SCREEN → CONTINUATION → READY → HISTORY → FINISH 见 `main.zig:47-63`）。

**导入**：`snapshot.zig:599` 的 `decode` 产出的**不是**一份旁路数据结构，而是一个原生可用的 `Terminal`（`terminal.zig:945-951` 的注释写明 "directly into native terminal state"）。

**而且能往活的终端里补历史**，这是最关键的一条：`snapshot.zig:457` 的 `Decoder.next(alloc, t: *Terminal)` 接的是一个**已经活着、甚至已经在吃新 pty 字节**的 `Terminal`，每调用一次把一页历史 prepend 上去；底层是 `history.zig:208` 的 `decodePage`，直接在目标 `PageList` 上 `allocatePage` + `finalize(.prepend)`，记录校验失败则 screen 原封不动。

保得住的：样式（`style.zig:1-23`）、超链接（`hyperlink.zig:1-30`）、宽字符与 spacer 配对（三种 wide 状态见 `grid.zig:386-424`，配对校验见 `:477-484`）、组合字符（`grid.zig:129-139`）、软换行（row flag 的 bit 0/1，`grid.zig:39-41`）、以及**语义 prompt 标记**（`history.zig` 的 `decodePage` 里 `hasSemanticPrompt` → `semantic_prompt.seen`，这条意味着恢复后 `cursorIsAtPrompt` 之类的判断不会全错）。

**所以这个功能缺的不是终端层的能力，是产品侧的接线。** 剩下的篇幅都在讲接线。

## 三、接线点：三处，其中一处是三份实现

### 3.1 项目文件格式被实现了三遍

这是设计这件事必须先知道的事实，否则会漏掉三分之二的工作：

| 实现                            | 规模   | 有没有产品调用者                                                 |
| ------------------------------- | ------ | ---------------------------------------------------------------- |
| `src/Project.zig`               | 829 行 | **没有**。全仓唯一引用是 `src/main_ghostty.zig:265` 的 `_ = @import("Project.zig")`，作用只是把它的测试拽进测试二进制 |
| `windows/host/src/project.rs`   | 701 行 | 有，Windows 上真正跑的就是这个（用 `serde_json`，理由见该文件 `:15-19` 的注释） |
| `macos/Sources/Features/Projects/` | 多文件 | 有，mac 上跑的是这个                                             |

也就是说 `src/Project.zig` 是一份**有测试、没用户**的参考实现，它不约束另外两份。往项目文件里加一个字段，就是**加三遍**，而且**没有任何闸会因为漏了一份而变红** —— 三份各自都能编过、各自的测试都能绿。这条要写进任务判据里。

### 3.2 存：核心 → 宿主

已有先例是 `Leaf.history` 那条路：`src/Surface.zig:871-882` 在 surface 创建时**同步**发一次 `.history_filename` action（`src/apprt/action.zig:424-430`），宿主把它记在 pane 上，将来「存成项目」时直接填进 JSON，不用回头问核心。

scrollback 不能照抄这条路，因为**差一个根本性质**：history 的文件名在 spawn 时就定了、终生不变（这正是那段注释说明为什么它不走 mailbox 的理由）；而 scrollback 的内容只有在**存盘那一刻**才知道。

而且 `Terminal` 是 IO 线程私有的。所以存盘必须是一次**拉取**，并且要跨线程：

1. 宿主在存项目时调新的 C API（形如 `ghostty_surface_capture_scrollback(surface, path)`）。
2. 核心把它变成一条发往 IO 线程的 mailbox 消息。
3. IO 线程上 `snapshot.encode` 写到 `path` 的临时文件，再原子 rename 就位。

**宿主不等它。** 宿主立刻写 JSON（里面写上它**预期**的快照文件名），快照文件异步落地。这样不阻塞 UI，而且失败模式正好退化成今天的行为（见 3.4）。

已实现为 `ghostty_surface_capture_scrollback(surface, path)`（`include/ghostty.h`）→ `Surface.captureScrollback` → `termio.Message.capture_scrollback` → `Termio.captureScrollback`：在 renderer 锁里编码成内存中的字节，**出锁以后**才原子写盘（`termio/scrollback.zig` 的 `writeFile`），所以文件系统不会卡住渲染。`path` 必须是绝对路径。

⚠️ **「不等」之所以成立，靠的是核心保证关窗时不丢请求。** surface 关闭时 IO 线程**不会**把 mailbox 抽干：`Surface.deinit` 发 `stop`，`stopCallback` 只调 `loop.stop()`，剩下的消息由 `Mailbox.deinit` 不经处理地释放。而「存成项目然后关窗」正是先给每个 pane 入队一次 capture、紧接着关掉所有 pane。所以 `termio/Thread.zig` 的 `run` 在循环停下之后用 `finishCaptures` 把还在队列里的 capture 全部写完，这一步在 join 之前，那时 terminal 还完整。**对宿主的保证：在 `ghostty_surface_free` 之前调过的 capture，`free` 返回时文件已经落盘。** 不经过 `free` 就退出的进程（直接 exit、崩溃）不在这个保证之内。

### 3.3 取：宿主 → 核心

这一半**照抄了** `history_restore`：`src/apprt/embedded.zig:585` 那个 `history_restore: ?[*:0]const u8` 字段，注释写明它「不在这里解释」，由核心在知道自己要 spawn 哪个 shell 的地方展开。新增一个同形状的 `scrollback_restore: ?[*:0]const u8`，在 `src/termio/Termio.zig:306` —— 现在无条件 `Terminal.init` 的那一行 —— 消费它。

⚠️ 这个字段在 C 结构体里的**声明顺序就是内存布局**（`embedded.zig:571-574` 明写了这一点，而且 `history_restore` 自己就带着「Declared last to match `ghostty_surface_config_s`」的注释）。加字段必须同时改 `include/` 里的 C 头和 Rust 侧手写的 extern 结构体，而 **Rust 手写的 extern 结构体在布局变了的时候不会编译失败** —— 这正是本次上游合并里 `ghostty_clipboard_content_s` 加 `len` 字段踩过的坑（见 `a4e13545a` 的提交信息）。

**实现（`src/termio/scrollback.zig` 的 `restore`）不直接拿解码出来的 `Terminal` 当 pane 的终端**，而是只把它 primary 屏的 pages 和 cursor 移植进 pane 自己新建的终端（`transplantPrimary`）。原因：pane 里跑的是一个**新 shell**，旧会话的模式、alternate 屏、颜色、charset、kitty keyboard 标志描述的都是一个已经不在的程序，照搬会让新 shell 起在旧 vim 的 alternate 屏里、带着旧程序开的鼠标上报。移植后 scrollback 上限改用当前配置的值，画笔复位，光标移到恢复内容下面一行。恢复在 `Termio.init` 里、shell spawn 之前、任何线程启动之前做。

三条**必须按顺序**的约束，顺序错了的表现都是「静默地少恢复」。每一条都有测试，每一条的地板都是「把顺序写反、仍然编得过 → 测试红在断言上」：

1. **先把 `Terminal` 放到最终地址，再建 `Stream`。** `snapshot.zig:113-128` 反复强调这一点，因为 `Decoded.toOwned()` 会**移动** `Terminal`。在移植方案里，Stream 从来不指向解码出来的终端（它只属于 pane 自己的终端，而 continuation 不喂，见第 3 条），所以这一条变成了它的同类：**历史必须在移植之前抽进解码出来的那个终端。** 反过来（先移植再抽）时，页会被 prepend 到解码终端**此刻**拿着的屏上，也就是 pane 那块空屏，而它随后就被释放了。测试：`restore at the same size brings all the history back`，写反时红在 `history_rows >= saved_history`。
2. **先把历史收完，再 resize。** `snapshot.zig:440-458` 明写：一旦 `t.cols != state.cols`，当前页被消费但丢弃，**并且该序列其余的页一并丢弃**（因为后面的页更老，跨空洞贴上去会把 scrollback 顺序弄坏）。快照解出来的终端是**存盘时**的尺寸，而窗口现在可能是别的尺寸。所以顺序是：decode → 把 `next` 抽干 → 然后才 `Terminal.resize`，让 `PageList` 自己做 reflow。反过来做的结果是：小窗口恢复出一屏内容，其余几千行无声消失。测试：`restore into a narrower window keeps every line of history`（存 40 列、恢复 12 列），写反时红在 `history_rows >= saved_history`。⚠️ 这条测试的夹具必须**真的有 HISTORY 页**：几百行输出全都落在 SCREEN 带的那一页里，HISTORY 一页都没有，这时把顺序写反测试照样绿。所以夹具写两万行，并断言快照里有 ≥ 2 个 HISTORY 页。
3. **continuation 字节要丢掉，不要喂。** `src/terminal/snapshot/continuation.zig:1-24` 里的 continuation 是「把 VT 解析器从 ground 带到当前状态所需的最小 pty 字节」，它服务的是**热迁移**：快照切在一个转义序列中间，后续的 pty 字节接着来。项目恢复不是热迁移 —— 后续字节来自一个**全新的 shell**，和旧的半截转义序列毫无关系。把它喂进去，新 shell 的头几个字节会被当成旧转义序列的尾巴解析。⚠️ 这一条与格式设计的**意图相反**，是本场景特有的决定，实现时要把理由写在调用点上，否则下一个人会「修好」它。测试：`a continuation in the snapshot does not reach the new shell`，快照切在 `ESC [` 中间，恢复后喂 `hello`；写反时 `h` 会被当成 CSI 的终结字节，只剩 `ello`，红在 `hello` 那条断言。抓取一侧写的 continuation 一律是 ground，因为项目快照从来不会被续写，Termio 的 stream 也不跟踪 continuation。

### 3.4 读不动就当没有

格式版本号当前是 1，`envelope.zig:57` 要求**严格相等**，不匹配直接 `error.UnsupportedVersion`，没有迁移层；而 `main.zig:21-23` 自称版本 1 是 work-in-progress、**会继续破坏兼容**。

这对本功能不是问题，但必须是**设计出来的**行为而不是事后补的：**快照缺失、版本不符、CRC 坏、任何 decode 错误 → 起一个空终端，并把那个文件删掉。** 退化结果恰好等于今天的行为。所有可能失败的步骤都在移植之前完成，所以 pane 的终端要么完全没被碰过，要么已经完整恢复。

测试 `an unreadable snapshot starts empty and is deleted` 用的是**真快照改字节**：翻转最后一个历史页 payload 里的一个字节（`InvalidChecksum`，此前的页已经抽进去了）、改版本号（`UnsupportedVersion`）、截掉一半（`EndOfStream`）。

⚠️ **核心只删以 `.snap` 结尾的路径。** 路径是宿主给的，而删它的是核心，所以「只删快照」这条校验放在核心，三个宿主不用各做一遍。其他路径一律不删，只记一条 warn。测试：`an unreadable file that is not a .snap is left where it is`。`project-scrollback-limit-bytes = 0` 时，capture 删掉 `path` 上的旧快照（同样只删 `.snap`），restore 什么都不做。

### 3.3.1 ⚠️ Windows 上恢复时落在活动区里的那一屏会整段消失（成因未定）

核心这一侧看起来是完整的 —— `src/termio/scrollback.zig` 的 `transplantPrimary` 把**整个
`pages`（含活动区）和光标**都换过去，然后 `carriageReturn` + `index` 把新 shell 的提示符
放在恢复内容下面。本机探针也证实了：一个只有 3 行、全在屏上的快照，恢复后活动区里就是那 3 行。

**真机（Windows）上，恢复那一刻落在活动区里的内容整段没有了，而历史完好。**
用一份 200 行、最后一行带 OSC 133;A 提示符标记的快照量到：

    核心报        scrollback restored history_rows=184
    历史里        PROBE-FULL-000 … 183   （184 行，和 history_rows 一致）
    不见了        PROBE-FULL-184 … 199 + 那行带标记的 `$ `，共 17 行
    窗格高度      约 20 行  ⇒ 不见的正好是「恢复那一刻在屏幕上的那一屏」

⚠️ **mac 上没有这个现象。**

#### 已经被真机读数排除掉的候选

**不是 RIS**（`ESC c`，两个 pane 各 0 次）。**不是逐格空格覆写**（`ESC[…K` 0 次、连续空格
0 次）。**不是背景色擦除**（最底 4 行 `bg_color_cells=0`、`styled_cells=0`）。

⚠️⚠️ **也不是 ConPTY 开场那个 `ESC[2J`，尽管有两版文档说是它。** 把探针放进
`eraseDisplay(.complete)` 做判断的那一刻，在真机上量到（实例 4492，复现了同一个
`history_rows=184`）：

    ED2FIX fix31=present
    ED2ROW row_from_bottom=0 kind=none                nonempty_cells=0 cp16=0×16
    ED2ROW row_from_bottom=1 kind=none                nonempty_cells=0 cp16=0×16
    ED2ROW row_from_bottom=2 kind=prompt_continuation nonempty_cells=0 cp16=0×16
    ED2ROW row_from_bottom=3 kind=prompt              nonempty_cells=0 cp16=0×16
    ED2FIX skipped=4 stopped_at_row_from_bottom=4 stopped_at_kind=none predicate=false
    ED2PROBE … cursor_y=17 first_marked_row_from_bottom=2 branch=clear only 184→184

⭐ **两行带标记的行（`prompt_continuation` 和 `prompt`）`nonempty_cells=0`、码点全 0** ——
**标记还在，文字已经不在了。** ⇒ **ED2 做判断的那一刻，提示符行就是空的**，这个屏幕按任何
合理的定义都「不在提示符上」，所以 `clear only` 并没有判错。**写方在更早的地方。**

#### ⚠️ 这一节写错过两版，两版的错法不一样，都留在这里

**第一版：「不是 ED2」，而排除它的是一个坏夹具。** 夹具把带标记的行放在**最后一行**，真机上
它在**从底往上第 2 行**、底下两行是空的。⇒ **夹具在被测的那条启发式唯一会读的那一维上取了
不同的值**，于是它证明的是另一件事 —— 而那看起来像一个合格的排除。
⭐ **一次排除比一次确认更要检查夹具：确认错了会红，排除错了只会安静。**

**第二版：「成因已定案，是 ConPTY 的 `ESC[2J`」。** 那一版的链是自洽的，每一环都有读数，
**缺的那一环恰好是没人量的那一环**：ED2 到达时活动区里还有没有内容。补上探针之后，链断在
第一环。⭐ **一条每一环都有读数、只有枢纽是推的链，读起来和一条完整的链一模一样。**

#### 下一格：`restore` 返回的那一刻，活动区里到底是什么

⚠️ 这是唯一还欠的读数，而它把问题劈成两条完全不同的路：

- **A. 恢复完活动区里就有内容** ⇒ 有人在 `restore` 和 ED2 之间把它擦了，去找那个人。
- **B. 恢复完活动区里就是空的**（只有标记，没有文字）⇒ **`transplantPrimary` 本身就没把最后
  一屏放进活动区**，成因在 `src/termio/scrollback.zig`，ED2 从头到尾无辜。

⚠️ **一并要量的**：真机那个 pane 是 **42 列**，而快照很可能是在更宽的终端上抓的 ⇒ 恢复时会
reflow。**把「快照里记的 cols」和「恢复进去的 pane 的 cols」一起打出来** —— 两者不同的话，
reflow 是 B 那一支的头号嫌疑人，而 **mac 上没出现这个现象可能只是因为窗口宽度不同，不是因为
没有 ConPTY**。

#### 与 #31 的关系：是两件事

`eraseDisplay(.complete)` 的启发式只看最后一行，而它自己的注释写的是
「if … our **last non-empty row** is a prompt」—— 代码和意图分岔，**上游逐字节一致**，已开
issue #31。⚠️ **但真机读数证明它修不了这个缺陷**：`skipped=4` 之后停在一个**内容行**上，
**按注释的原意照样不成立**。⇒ **#31 是真缺陷，不是这里的成因**，它的合入是独立的判断，而且
它带一个用户看得见的 `clear` 行为变化（`/usr/bin/clear` 的 `ESC[3J` 在前，ncurses 在后，
`clear -x` 没有，`screen-256color` 走 ED0 根本不到这段代码）。

#### ⚠️ 判据的边界在时间上，不在数据上

三条顺序约束的地板**一条都抓不到这个缺口**，而原因不是它们只看历史行数（有一条也断言了活动区
里的最后一行）—— **而是没有一条判据包含「恢复之后新 shell 发了什么」，所有测试都停在
`restore` 返回的那一刻**。⇒ 任何补进来的判据至少要有一条跨过那一刻：
恢复 → 再喂一段字节 → 断言内容还在。**而喂的那段字节要按真机的形状造**（见上面那个坏夹具）。

⚠️ **另有一条造判据时的陷阱**：ED2 判断「是否在提示符上」是**从活动区最底下一行往上扫**
（`Terminal.zig:3630-3652`）。⇒ **夹具的行数必须填满活动区**，否则底下的空行会让它判成
「不在提示符上」，走到错误的分支 —— 而它走错时不报错，只给你一个合理的答案。第一版分辨文件
（3 行内容、20 行高的窗格）就是这么失效的。

### 3.3.2 恢复的那一屏进了历史之后，用户就看不见它了

3.3.1 的结论是把恢复的那一屏 `scrollClear` 进历史 —— 这是对的，历史里没有任何
resize、擦除、启发式或时序能再碰到它。但它有一个当时写下来、没有解决的代价：
**屏幕上什么都没有**，恢复的内容在视口上方一屏之外，新 shell 的提示符底下是空的。
实测（2026-09-27，macOS）就是这样：要手动往上滚才能看见上一次的内容，而且没有任何
一行字说明上面是什么。

现在是两件事，都在 `transplantPrimary` 里：

1. **分界行**（`markBoundary`）。在 `scrollClear` **之前**写，写在上一次会话最后一个
   非空行的下一行，于是它和那一屏一起进历史。写在之后就成了新 shell 的第一行，而
   ConPTY 开场的 `ESC [ 2 J` 擦的正是那一行（#826，`scrollClear` 本来就是为了躲它），
   结果会是 macOS 上有、Windows 上没有。行的位置取自**内容**而不是取自恢复的光标：
   光标是旧 shell 的，可能停在它画的任何地方，照着它写会盖掉一行恢复出来的内容。
   文案走 gettext（`src/build/GhosttyI18n.zig` 的清单里现在有 `src/termio/scrollback.zig`
   —— 没有这一条，字符串就没有地方可去，也就没人翻译）。
2. **视口**（`showRestoredTail`）。`scrollClear` 推进历史多少行，视口就往上退多少行，
   上限是 `rows - 2`，好让活动区顶上的光标留在屏内、pane 不至于看起来是死的；这个上限
   也意味着很长的一屏显示的是它的**末尾**（挨着分界行），而不是开头。

视口不是承诺：任何「滚到底」都会把它收回去，这是对的。**Windows 上这件事立刻发生**，
因为 ConPTY 开场的 `ESC [ 2 J` 在擦之前先滚到底（`stream_handler.zig` 的
`erase_display_complete`），所以视口这一半在 macOS 和 GTK 上看得见，在 Windows 上看不见。
分界行两边都在历史里。

地板（三个，都红在断言而不是编译错误）：关掉 `markBoundary` → `NoBoundaryMarker` 加
`viewport != .active`；`showRestoredTail` 开头 `if (true) return` → 只红 `viewport != .active`；
让 `lastNonEmptyActiveRow` 对空屏返回 0 → 红在「空快照不该有分界行」。

## 三·五、自动保存：这件事的形状（2026-09-26 由产品负责人改定）

### 3.5.1 「存盘那一刻抓一次」是错的

本文前面几节写的是「宿主在存项目时调一次 capture」。**那个设计只在用户正常关窗时有效。**
强制重启、掉电、进程崩溃都没有「那一刻」，而这些恰恰是用户最希望历史还在的场合。

⇒ 抓取必须是**持续的**，不是一次性的。

### 3.5.2 但「定时存整份」的成本不对

标准页是 215×215（`src/terminal/page.zig:1896`）。80 列纯 ASCII 满行按 §4.3 的编码规则约
83 字节/行 ⇒ **一页约 18 KB**；反过来 10 MB 上限 ≈ 550 页 ≈ **11.8 万行**（和 §4.3 的推算一致）。

若每个周期重编整份：12 个 pane × 10 MB ÷ 60 秒 = 120 MB/分钟，8 小时写约 57 GB。不可行。

### 3.5.3 增量的单位是「页」，而这一点成立

两条都在 `3714cf132` 上核过：

1. **单个 PAGE 记录是自描述的、能独立解码。** `src/terminal/snapshot/page.zig` 有独立的
   `encode`（`:142`）和 `decode`（`:167`），`Decoder.init`（`:192`）从 PAGE 头部就能读出要分配
   多大（`capacity`，`:203`）；头部自带列数、行数与各项容量（`page.zig:26-35`）。而
   `history.zig:208` 的 `decodePage` 已经是「解一页 → prepend 到活着的 screen」。
2. **scrollback 本身就是一个页的环，滚出去的页不再变。** 新输出只写活动页；一页填满就换一页。

⇒ 定时保存只需写**活动页**（几十 KB），完成的页各写一次，淘汰就是删。
**成本从 10 MB/周期降到几十 KB/周期**，间隔可以做到几秒。

**磁盘形状（已实现，`src/termio/scrollback_journal.zig`）：每个 pane 一个文件**，还是那个 `N.snap`。
设计阶段写的是「两个文件」，落地时改成了一个，理由是：日志和活动快照两个文件**没法原子地一起更新**。
崩在两次写之间，就会得到一份和日志对不上的快照，恢复出来的某一页会重复、或者中间缺一页，
这正是「对不上但看起来成功」。在一个只追加的文件里，每个检查点天然覆盖它之前的所有页，
写到一半的尾巴由 CRC 截掉。附带的好处：不新增路径（§4.5.1 的 MAX_PATH 不会更糟），
宿主的 JSON 和编号一个字不改，核心「只删 `.snap`」的规则也不用扩。

文件头 24 字节：magic `POLTJRNL`（不用 `GHOSTSNP`，理由见下一段）、版本、保留、日志 id、CRC。
之后是一串条目（kind、长度、CRC、payload）：PAGE 条目的 payload 原样就是一个 snapshot PAGE 记录；
FRAGMENT 条目也是一个 PAGE 记录，装的是「活动区所在那一页」里活动区上方的历史行，每个只装上一个之后新增的行；
CHECKPOINT 条目是 head、end、frag_head、frag_end，外加一份 `max_history_bytes = 0`、
并且**去掉活动页里那段历史前缀**（`screen.Prefix.drop`）的 v1 快照。
读的时候取最后一个完好的检查点，先把它的 FRAGMENT 由新到旧 prepend，再把 PAGE 由新到旧 prepend。
`restore` 按 magic 分派，所以 v1 快照（显式存盘写出的旧文件）照样能读；日志文件头版本 1（没有 FRAGMENT、
检查点带整个活动页）也照样能读。

**为什么有 FRAGMENT（#57）**：最初的检查点带着活动区所在的那一整页。那一页是几行几行地被填满的，
所以慢速持续输出时每个检查点都和这一页已有的历史一样大：Windows 实测每秒 5 行、3 分钟打了 60 KB，
日志写了 850 KB。改成 FRAGMENT 之后，同一负载（Debug，80×24，每 tick 25 行 66 字节）：
180 s 从 12.1 倍降到 3.3 倍；每秒 1 行 10 分钟从 64.8 倍降到 9.1 倍（剩下的大头是每个检查点里的活动区）。

**落盘（#51）**：整份重写总是先 fsync 再 rename。追加不逐次 fsync，但第一次没落盘的追加起一个
`sync_after_ms`（30 s）的钟，钟到之后的第一个自动保存 tick 一定 fsync，**哪怕这一 tick 没有新内容要写**
（以前那种「之后再没输出」的情况会一直不落盘）。所以应用层的上界是：最多 30 s 加一个自动保存间隔的追加没有落盘保证，
再加上自上个 tick 以来还没写出去的输出。日志行 `synced=` 报的是这一次实际有没有落盘（整份重写恒为 true），
不再是调用方的 `final`。

**实测每个周期写多少**（FRAGMENT 之前的读数；Debug 构建，每行约 8 个字符，偏小的一端）：
第一次写（历史 2 万行）整份重写 202,556 字节；之后一个只多两行的周期 5,457 字节（大头是检查点，
也就是活动区所在那一页）；多一屏 5,697；多 2000 行 25,869。**空闲的 pane 不写。**
线宽更长、带颜色的输出会按 §4.3 的表成倍变大。

**一串裸 PAGE 记录不是一份合法的 v1 快照，但可以直接拿来当容器的零件**（在 `e5c8a9b6e` 上核过）：

- **不合法**：v1 的语法是 envelope 之后必须紧跟 TERMINAL（`main.zig:47-63`）。`snapshot.decode` / `Decoder.ready` 读到的第一个记录如果不是 TERMINAL，就报 `UnexpectedRecordTag`（`terminal.zig:961`）。所以「envelope + 裸 PAGE」这种文件不能冒充快照，也不该复用快照的 magic `GHOSTSNP`：同一个 magic 配两套语法，读错的人只会得到一个莫名其妙的错误。
- **零件能单独用**：记录分帧（`record.Writer` / `record.Reader`，带 CRC）和 PAGE 编解码都是 pub 的，也不依赖外壳。`page.encode` 写出一个完整的带帧记录；`page.Decoder.init` 只检查记录 tag 是不是 `page`（`page.zig:192-200`）；`history.decodePage` 把一页 prepend 到一个活着的 screen 上。
- ⇒ 第 3 步的形状：**完成页日志** = 自己的一个小文件头（自己的 magic 和版本）+ 一串带帧的 PAGE 记录；**活动部分** = 一份普通的 v1 快照，写成 `max_history_bytes = 0`，于是只有 TERMINAL、SCREEN 和一个空的 HISTORY，有几十 KB，每个周期整份重写。恢复时先照第三节的办法解那份小快照，然后在 resize 之前，从日志里由新到旧逐页调 `decodePage` prepend。3.3 的顺序约束原样适用。⚠️ 但宽度检查和「丢一页就丢掉其后更老的所有页」这两条规则写在 `Decoder.nextPage` 里，不在 `decodePage` 里，所以直接调 `decodePage` 的人要自己把它们补上。
- 要另外定的只有日志的文件头，以及淘汰和压实的记账，线格式本身不用动。

### 3.5.4 有**三**件事会打破「页不可变」，都必须有地板

⚠️ **本节的第一版写错了一条、漏了最危险的一条。** 下面是核实过的版本。

- **resize 会 reflow 重写页**：`src/terminal/PageList.zig:1261` `resize`、`:1343` `resizeCols`、
  `:1654` `reflowRow`。页全部新建、换号。
- **`ESC[3J`（清 scrollback 历史）**：`Terminal.zig` → `eraseHistory`（`PageList.zig:5480`）→
  删整页，或者对被截断的页调 `invalidateNodeLayout` ⇒ 换号或消失。
- ⚠️⚠️ **窗口变高，把历史行拉回活动区**。写完的页又变成可写的，**而且不换号** ——
  `page_serial` 只在「不同世代」时改变（`PageList.zig:411-419`），而这里同一个页节点还活着、
  布局没变，只是它的行重新落进了活动区。**号不变，内容却会被程序改掉。**
  ⇒ 这是三条里最危险的一条，因为**任何依赖「页号变了才说明页变了」的检测都看不见它**。

**而「清 scrollback」那一条（`scrollClear`，`PageList.zig:3561`）不在这张表里** ——
核实过：它的函数体末尾只有 `for (0..non_empty) |_| _ = try self.grow();`，也就是把活动区的行
往后追加，**不改写已经完成的页**。第一版把它列进来是错的。

三者都是明确事件，发生时把磁盘上那一份标记作废或重来。
⭐ **不要为三条各加一个钩子。** 实现用两个比较，都在检查点那一刻做：
1. **页号序列的后缀比对**：当前写完的页序列必须是已写进磁盘那个序列的延续（前面少掉的是被淘汰的页，
   后面多出的是新页），否则整份重开。前两条（reflow、`ESC[3J`）都会让页号对不上。
2. **`PageList.resize_count`**：每次 resize 加一，检查点时对不上就重开。
⚠️ **第三条光靠第 1 个比较是抓不住的**，这是 #834 第一版设计的漏洞，由测试
`taller and back within one period` 在没修之前红出来的：如果在**一个周期之内**窗口变高、
程序改写了被拉回活动区的那几行、窗口又缩回去，下一个检查点看到的页号和磁盘上一模一样。
只有「变高期间正好有一个检查点」这种情况，才会因为「当前序列比已写的短」被第 1 个比较抓住。
所有改尺寸的路径（窗口改大小、终端自己处理的 DECCOLM）最后都汇到 `PageList.resize`，
所以第 2 个比较不依赖调用方记得去通知。
⚠️ **漏了的表现是「恢复出一份和当时屏幕对不上的历史」—— 比恢复不出来更糟**，因为它看起来是
成功的。所以判据不能只验「恢复出了东西」，要验「恢复出的内容等于当时的内容」，并且地板是
「故意跳过作废这一步 → 判据红」。

### 3.5.5 前提：tab 和项目的绑定，现在不存在

核过：`macos/Sources/Features/` 里 **没有** `projectName` / `boundProject` / `currentProject`
这一类状态（全仓 grep 无命中）。「存成项目」是**一次性导出** —— tab 存完不记得自己属于哪个
项目，反过来打开项目建出来的 tab 也不记得。

⇒ 自动保存缺的第一块不是定时器，是这个绑定。

- **何时建立**：存成项目时；打开项目时。
- **存在哪**：控制器上的内存状态 + 要能活过 app 重启，否则重启一次就退回手动。
- **触发结构保存的事件**：分屏增删、比例拖动、cwd 变、标题变。⚠️ 拖分屏会连续触发，
  要合并（约 1 秒去抖）。项目 JSON 很小，写的成本可忽略。
  **只有去抖是不够的（任务 #1488，2026-10-13）。** 每次变化都重置那一秒，而格子里跑着 agent 时标题一秒变好几次
  （转圈的记号在标题里）——那一秒永远等不完，用户分完屏得手动存。现在每次写盘还有一个最晚时刻，从这一批的
  第一次变化算起（`ProjectAutosaveChange`）：布局变化最晚 3 秒，标题/目录变化最晚 30 秒；安静下来仍是最后一次
  变化后 1 秒。退出程序时每个绑定的标签页都再存一次（`TerminalController.saveBoundProjectsBeforeQuit`）：
  退出不关窗口，`windowWillClose` 里那次收尾保存跑不到。
- **两个 tab 绑到同一个项目**：拒绝第二次绑定并说明。理由是另一种做法（都写同一个文件）
  的失败形式是静默互相覆盖。

### 3.5.6 自动保存会把误操作变成永久的

现在手动存是一道闸：打开一个项目、误关五个窗格，只要不存，项目还是原样。自动保存之后
那五个窗格就没了。

⇒ **结构**：写之前把旧文件留一份（`<name>.json.prev`，只留一代）+ 一个「恢复上一个版本」的
入口。比版本历史轻得多，挡得住绝大多数误操作。
⚠️ **这一招对 scrollback 不适用**（10 MB 留两代就是 20 MB）。scrollback 那边接受
「追加的东西不会丢，删掉的东西找不回」，并且要在文档里对用户说明。

### 3.5.7 顺带解掉的两件事

- **issue #22 的影响面缩小**：「关闭前要存成项目吗？」那个框（没有取消按钮、存盘失败还照样
  关窗杀进程）**对已绑定的 tab 就不需要了**，它只在未绑定的 tab 上弹。
- **关窗时 mailbox 会丢消息这件事从阻塞降级**。核心侧已经补上：IO 线程退出前
  `finishCaptures` 把队列里的 capture 全部写完（`src/termio/Thread.zig`），保证
  **「在 `ghostty_surface_free` 之前调过的 capture，free 返回时已落盘」**；地板是把它写成
  `defer if (false) …`（仍编得过）后红在读文件那一行。⚠️ 剩下的口子是进程不经过
  `ghostty_surface_free` 就退出（直接 exit 或崩溃），核心无能为力 —— **而这正是 3.5.1 那条
  要自动保存的理由**：自动保存让这条保证从「唯一防线」变成「最后一道」。

### 3.5.8 落地顺序：三步，每步能独立交付

1. **完整快照的存取做通**（本文第三节的原方案）。它是后面一切的基础，也是退路 ——
   第 3 步失败了也还有一个能用的功能。
2. **绑定 + 结构自动保存**（小、独立、立刻有用：改了分屏和布局就自动存）。
3. **scrollback 按页增量**（最大的一块）。

## 四、上限：定量循环，不按时间

### 4.1 语义

上限是**容量**，不是**年龄**。比如设 10 MB，就永久保留最近的 10 MB；一个几个月没开过的项目，加载时照样把那 10 MB 显示出来。没有过期，没有「多久以前」这个维度。

### 4.2 「循环」这一层几乎是免费的

因为**终端自己就是一个环**。`src/config/Config.zig` 里 `@"scrollback-limit-bytes"` 默认 50 MB、`@"scrollback-limit-lines"` 默认无限，先到者生效；活着的 `PageList` 早就在淘汰最老的页了。所以「最近的 N MB」这个窗口不需要新造，它就是终端当前持有的那些页。

解码这一侧也已经按这个语义写好了：超出目标 screen 的 scrollback 上限的历史页是**丢弃而不是报错**（`snapshot.zig:589-593`）。所以一个偏大的快照读起来是安全的。

### 4.3 落盘的上限要单独一个旋钮

50 MB 是**一个**焦点终端的内存上限。落到盘上它是「每 pane × 每项目」，而且每次存盘都付一遍：一个 12 pane 的项目按 50 MB 算是 600 MB。所以持久化要有自己的上限。

**已实现：`project-scrollback-limit-bytes`，按 pane 计，默认 10 MB，`0` 表示彻底关掉这个功能。**

为什么是 10 MB 而不是 50：编码在 cell 层省空间的手段是「每行只编到最后一个非默认 cell，全默认行就是 3 字节的行头」加「每行按需选 1/2/4/8 字节的 cell 宽度」（`grid.zig:57-92`）。**实测**（`ghostty-bench +terminal-snapshot --mode=report`，ReleaseFast，80×24，scrollback 不设上限；`encoded=` 是读数，行数是按语料文本去掉转义序列、按 80 列折行**算出来的**，不是从终端读的）：

| 语料 | 行数（算） | `encoded=` | 字节/行 | 字节/cell | 10 MB ≈ |
| ---- | ---------: | ---------: | ------: | --------: | ------: |
| `ghostty-gen +ascii` 5 MB，满行无样式 | 62,500 | 5,192,155 | 83 | 1.04 | 12 万行 |
| `git log --color=always --stat -n 6000` | 172,038 | 16,990,808 | 99 | 1.23 | 10 万行 |
| `git log -p --color=always -n 400` | 263,487 | 40,005,747 | 152 | 1.90 | 6.6 万行 |
| `ls -laR --color=always /usr/share`（中文 locale，每行带宽字符和颜色） | 27,942 | 11,527,446 | 413 | 5.2 | 2.4 万行 |

所以 10 MB 对普通输出是十万行量级；最重的那种每行都带颜色和宽字符的输出也有两万多行。编码速度：`git log --stat` 那份（17 MB）编一次约 5 ms（`--mode=encode --loops=10` 对比 `--mode=noop` 的墙钟差，粗测）。

按 pane 而不是按项目总量，理由是：按项目总量要在 pane 之间仲裁「谁被砍」，而没有一个非任意的答案。这一条是全文里最值得回头确认的决定。

### 4.4 上限怎么落到实现里

不能靠截断文件。记录是 CRC 分帧的，而且 HISTORY 清单在**页之前**声明 `page_count`（`history.zig:5-7`，字段 `:86`，解码端靠它找序列末尾 `:56`），所以写之前就得知道要写几页。

同时**不要用上界估算**：上界是 8 字节/cell，而真实内容常常接近 1 字节/cell，按上界卡 10 MB 可能只装进 1.2 MB。

**已实现：给 `EncodeOptions` 加了 `max_history_bytes: ?u64`（`history.zig` 的 `encodeLimited`），实现成两趟：把历史页由新到旧逐页编到一块暂存缓冲里，边编边累加**真实**字节数，到预算就停，然后写 page_count = 已编页数 + 那批缓冲。** 峰值内存就是上限本身（10 MB），有界。

由新到旧这个顺序是现成的：`history.zig:6-7`（图见 `:28-38`）说明历史页就是按新→旧排的，`:177` 的注释写明这么排就是为了让解码端能边收边 prepend。所以「停在预算处」天然保留的是**最近的**内容 —— 正是要的语义。

⚠️ 这是要动 `src/terminal/snapshot/` 的，那个子树有自己的 `AGENTS.md`（原则是「encode 严格校验，decode 优雅降级」），改之前先读。如果两趟方案在实现中发现代价不可接受，退路是全有或全无（超预算就不存这个 pane），但那对一个忙碌的 pane 意味着什么都留不下，是明显更差的选择。

### 4.5 快照文件放哪、什么时候删

`Leaf.history` 的文件放在 `CommandHistory.defaultDir`，是项目目录的**兄弟**，理由写在 `src/Project.zig:61-65`：一个 pane 的命令历史比任何一个把它存进去的项目活得长。

scrollback **相反** —— 它是为这一次项目存盘抓的，脱离那个项目没有意义。所以放在项目自己旁边：`<项目文件去掉扩展名>.scrollback/<n>.snap`。

⚠️ **目录名从项目文件自己的路径推出，不要拿项目名再消毒一次。** 本文第一版写的是「用 `Project.pathFor`（`src/Project.zig:166`）同一套名字消毒」，那是错的，因为它默认三份实现的消毒器一致 —— 而它们不一致，见 issue #23：Zig 按**字节**截到 200（`src/Project.zig:179`），Swift 按 **Character** 截到 200（`macos/Sources/Features/Projects/ProjectStore.swift:169`），一个 67 个汉字的名字是 201 字节，两边算出**不同的文件名**。照第一版写法，快照会存进一个目录、恢复时去另一个目录找，而表现是「恢复不出来且不报错」。

正确的形状是让每一份实现只用**自己手里已经打开的那个项目文件的路径**去推目录名，于是平台内部只经过一个消毒器，跨平台的消毒分歧到不了这条路上。JSON 里只存 `"N.snap"` 这样的相对名，目录由读它的那一方推出。

用子目录而不是平铺的兄弟文件，是为了让删除是一次递归删、以及让孤儿可见。`Project.delete`（`src/Project.zig:398`）要同步删这个目录 —— **三份实现都要**（见 3.1）。孤儿快照（项目还在但 pane 没了）要在存盘时按「这次写了哪些编号」清理，判据参照 `cleanup-filter-vs-what-you-made` 那类错误：**清场的过滤条件必须和这次实际产生的东西对齐，不能只认一个名字模式。**

### 4.5.1 Windows 上的路径长度：MAX_PATH 管得到谁

项目文件和快照目录都在 `%LOCALAPPDATA%\polter\projects\` 下面，前缀里带着用户名。一个长项目名加上长用户名，整条路径可能超过 260。**在 Windows 上会碰这些路径的有两方，而两方都不受 260 的限制。** 下面每一条都写了是从哪儿读来的，因为它们依赖的是标准库的内部实现，不是标准库对外的承诺。

- **Rust 宿主**（写 `project.json`、列目录、删目录、清快照）：Rust 1.95.0 的 `std::fs` 在 Windows 上把每个路径都交给 `library/std/src/sys/path/windows.rs:86` 的 `maybe_verbatim`，它再调 `get_long_path(path, prefer_verbatim=true)`。那里的 `LEGACY_MAX_PATH = 248`（`:104`）：**长度 ≥ 248 个 UTF-16 单位的路径，先过一遍 `GetFullPathNameW`，再加上 `\\?\`**（`:155-159`）。哪些调用会走到它：`File::open`（`sys/fs/windows.rs:339`，`fs::write` / `fs::read` 都经过这里）、`mkdir`（`:1219`）、`readdir`（`:1236`）直接调；`remove_file` / `rename` / `remove_dir_all` 经 `sys/fs/mod.rs:71-88` 的 `with_native_path`，它在 Windows 上就是 `maybe_verbatim`（`sys/path/windows.rs:43-47`）。
  ⇒ `windows/host/src/project.rs` **自己不加前缀，也不需要加。** 钉住这一点的是那里的 `a_project_past_max_path_saves_lists_opens_and_deletes`：它构造一个超过 260 的路径，把写、读、列、清、删整条链走一遍。⚠️ 这条测试**先**用不带前缀的原始 `CreateFileW` 打开同一个路径，**要求它失败**；如果那台机器开了 `LongPathsEnabled`、原始调用成功了，测试就 panic，而不是 skip —— 在一台显示不出这个问题的机器上，它不该算绿。
- **核心**（写 `.snap`）：本来就走 NT 路径（`\??\`），MAX_PATH 管不到它。和实测一致：一个 263 字符的快照路径在测试机上写成功了（issue #29）。
  临时文件名：zig 0.16 的 `lib/std/Io/Threaded.zig:4745` `atomicFileInit`（Windows 走非 Linux 分支）用 `std.fmt.hex(random_integer)` 当临时名（`:4755`），也就是**固定 16 个十六进制字符，放在目标目录里，和目标文件名无关**。`src/termio/scrollback.zig:67` 调 `createFileAtomic` 时只传了 basename（`N.snap`）。⇒ 核心的临时文件只比 `0.snap` 长约 10 个字符，**不随项目名变长**。
  - mac 上量到的「临时名多吃 47 个字符」（`.<stem>.json.<UUID>.tmp`，来自 #834，**这里没有复核**）说的是 **Swift 写 `project.json` 的方式**，不是核心，所以它不适用于 Windows。Windows 上 `project.json` 的临时名是 Rust 的 `<stem>.json.tmp`（`project.rs:510` 的 `with_extension("json.tmp")`），只比目标多 4 个字符。

**仍然成立的限制是单个路径分量的长度，不是整条路径。** NTFS 的每个分量最多 255 个 UTF-16 单位，加不加 `\\?\` 都一样。命名规则把名字截到 200 个 UTF-8 字节（`test/fixtures/project-filenames.tsv`），也就是最多 200 个 UTF-16 单位；最长的分量是 `<stem>.scrollback`（≤ 211）和 `<stem>.json.tmp`（≤ 209），都在 255 以内。

## 五、恢复不了的东西

以下几项是格式当前不支持的，接受，不要在本任务里试图补：

- **Kitty 图片**。`terminal.zig:238-242` 明确列为本版本不支持、抓取时忽略。虚拟占位符 cell（U+10EEEE，`grid.zig:242`）作为文本保留、解码时重建 row 提示位（`:1238-1239`），但 image 和 placement 全丢。**用户可见的表现是：图片位置留下一块占位而不是图。** 这一条要在文档里对用户说明。
- **选区、滚动视口位置、dirty/search 标志、hyperlink hover、压缩状态**。被归为 presentation/cache，恢复时重置（`terminal.zig:232-236`）。
- **线格式不压缩**。`src/terminal/compress/` 是**运行时内存压缩**（压变冷的 `Page` 的 backing memory，`compress/AGENTS.md:1-20`），不是快照压缩；encode 时反而会把压缩页解压成普通页再编（`history.zig:406-420`）。想压得在外面套一层。第 4 节的上限就是不压缩的前提下定的。

## 六、每个平台各要做什么

工作量**极不对称**，这一点决定了怎么分任务：

**平台无关的核心（一遍）** —— 第 3.2、3.3、3.4 节和第 4 节的全部：mailbox 消息、`Termio.zig:306` 的分支、`EncodeOptions.max_history_bytes`、配置项、C API 与 C 头、以及退化路径的测试。这是本任务的主体，**必须只有一份**，所有宿主共用。

**有项目功能的宿主（mac、Windows）各自的一小块** —— 只有两件事：存盘时调那个新 C API；把快照文件名读写进项目文件（即 3.1 那张表里对应的那一份实现）。

- **Windows**：`windows/host/src/project.rs`（701 行，`serde_json`）+ `windows/host/src/ffi.rs` 里手写的 extern 结构体。⚠️ 布局改了不会编译失败，见 3.3。
  （2026-10-13，#1487：项目文件说什么、写成哪些字节，已经从 `project.rs` 挪到 `windows/projectfile`，
  在 mac 上就能 `cargo test`；`project.rs` 只剩放在哪、`.prev`、快照目录这些盘上的事。格式升到 2——
  若干窗口 × 若干标签页，每格记「这格里是谁」——规则写在 `src/Project.zig` 的模块注释里，
  三处实现逐字节一致由 `test/project-format/` 钉住，见那里的 README。上面的行数是当时的读数。）
  （同日稍后：格式 2 又加了两样而没有升号——leaf 上的 `by_supervisor`，和第三种节点 `stack`（一格里叠着几个终端）。
  能不升号只因为当时没有任何发出去的版本带格式 2（`git tag --contains` 引入格式 2 的那个提交，结果为空）。
  **带格式 2 的版本一旦发出去，再加节点种类就必须升格式号**：已发布的读者遇到不认识的种类只会说「损坏」，
  而「这是比我新的文件」要靠号变大才说得出来。规则全文在 `src/Project.zig` 的模块注释与 `test/project-format/README.md`。）
- **mac**：`macos/Sources/Features/Projects/` 下的存取。
- **Linux（GTK）**：**不做，也不是「一小块」。** GTK 上根本没有项目功能：存、取、`history_filename`、`history_restore` 一处都没接（`src/apprt/gtk/class/application.zig` 里那个 arm 是 `log.warn("unimplemented")`），所以在 GTK 上接 scrollback，意味着从零做整套项目功能。issue #27 按功能面数过：做到和 Windows 一样要 11 面，**没有一面是 GTK 做不到的，全是没做**。不做的原因是**没有 Linux 测试机**，写出来只能停在「编过」，而其中 4 面是 UI。这是排序，不是放弃：有了能跑 GTK 的机器，随时可以开工。`tools/gtk-has-no-project-half.py` 钉着这件事，半个实现进不来。

所以分任务的形状不是「每个平台一个人并行」—— 那几个人会在同一批核心文件上打架。是**一个核心任务，两个宿主任务（mac、Windows）接在它后面**，真机验证按新策略走两个专职 worker（mac 一个、Windows 一个）。

## 七、判据要注意的地方

- **「三份实现」的判据**：改完之后，三份里任意一份**漏加字段都不会有闸变红**。判据必须直接数三处（例如三份各自都能读到一个含新字段的样例文件，且都能写出含新字段的文件），不能只跑测试。
- **地板**：每一条判据都要先**故意打坏被测对象、看它红在哪一行**。特别是第 3.3 节那三条顺序约束 —— 它们失败的形式是「静默地少恢复」，所以地板必须是「把顺序故意写反 → 判据红」，而不是「顺序对 → 判据绿」。
- **resize 那条的地板**：存盘时用一个宽度，恢复时用另一个宽度，断言历史行数没少。顺序写反的时候这一条会红在行数上，而一个只在同宽度下测的判据永远绿。
- 第 4.3 节的默认值 10 MB 已经实测过，见那一节的表。
- **关窗那条的地板**：「存成项目 + 立刻关窗 → 快照文件存在且能解码」。测试 `a capture queued as the surface closes is still written`（`termio/Thread.zig`）入队 capture 后**不发 wakeup**，直接 stop 再跑循环，这是竞态最坏的情况。拆掉 `finishCaptures` 后红在读文件那一行。
