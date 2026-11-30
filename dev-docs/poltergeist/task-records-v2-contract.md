# 任务记录 v2：共享契约（#3499 冻结版 v1，2026-11-27）

> **版本注（v0.11.2492）：** 冻结契约原文保留。源码中 `Tasks.zig:markDispatched/setProgress` 已检查当前席位、终端和 session；不能沿用旧 session 的派单投递。核心工具注册及 schema 在 `src/cli/mcp.zig` 对应 `task_*` 项，mac 详情解析在 `ControlRoomTasks.swift`，本版对两宿主显示及交互仍应以实际验收读数为准。

> 本文件是 **#3499（核心/MCP/Skill）与 #3500（mac/Windows 界面）之间的唯一接口契约**。
> 3500 只依赖这里列出的 JSON 键与 MCP 参数；键名改动必须先改本文件并通知。
> 旧数据**不回填**：所有新字段对旧任务读作空值，界面按 `body_source` 区分「真有的原文」和「旧数据的兼容显示」。

## 0. 一句话

面板从「谁在做哪件事」扩到「**谁在做哪件事，那件事的原文与验收是什么，派了什么指令，怎么关的**」；
红线从「一行标题」改成「**必须有原文与验收，且派单、关单、取消都有据可查**」。
不引入依赖关系图、子任务、每成员进度；`related` 只是一组任务号，不驱动任何状态。

## 1. 名词与字段（`Tasks.Task`）

| 字段 | 类型 | 必填 | 说明 |
| --- | --- | --- | --- |
| `title` | string | 是 | 一行，沿用现规则：trim 后非空、取第一行、≤160 字节、不切断 UTF-8。列表/名称列仍显示它。 |
| `body` | string | 是（新任务） | 任务原文，可多行。trim 后 ≥60 个有效 Unicode 标量值、≤8192 字节、必须是合法 UTF-8、**不得与 `title` 完全相同**。旧任务读作 `""`。 |
| `acceptance` | string | 是（新任务） | 验收标准。trim 后非空、≤4096 字节。旧任务读作 `""`。 |
| `creator` | id | 是（新任务） | 建任务的终端 id（总管）。旧任务读作 `0`（nobody）。 |
| `related` | [task id] | 否 | 关联任务，同一群内已存在的任务号，≤16 个，去重、不含自己。默认 `[]`。 |
| `progress_reason` | string | 否 | 最近一次进度事件的原因（`blocked` 必填）；其它进度给空则清空。 |
| `conclusion` | string | 关单时必填 | 关单结论。**存在 task 上**，不只在 `closed` 行：compact 会删旧日文件，只存在历史里的结论不算持久化。 |
| `cancel_reason` | string | 取消时必填 | 取消原因，同理存在 task 上。 |

已有字段（`id/group/owner/state/progress/kind/members/squad/worktree/spans`）不变。
**`body` 与 `title` 独立保存，互不派生**：列表行、名称列仍用 `title`；详情正文用 `body`。

### 判据

- **新任务**（`body` 非空）：`task_progress(working)` 只有在**调用者所在席位有过一次成功派单**时才被接受，否则 `NotDispatched`。
- **旧任务**（`body == ""`）：不受派单守卫，仍可 `working`、可 `close`（但当次结论必填）、可 `cancel`（当次原因必填）。
- 这一条把「不能绕派单记录却标 working」变成机械拒绝，而不是 skill 里的劝告。

## 2. 落盘与重放（`TaskLog`）

沿用 `<state>/tasks/<群>/<日期>.jsonl`、一行一个事件、每行携带任务全部字段。

### 2.1 每行新增键（只在非空/非零时写，旧任务的行保持原样）

```
"body":"…", "acceptance":"…", "creator":"0x…", "related":[12,15],
"conclusion":"…", "cancel_reason":"…",
"progress_reason":"…", "dispatched":[{"alias":"开发","at_ms":…}]
```

`dispatched` 只记**成功**派单的席位与时刻（守卫用）；完整派单历史在 `dispatched` 事件行里。

### 2.2 事件新增/变化

| op | 新增键 | 含义 |
| --- | --- | --- |
| `created` | 任务全部字段 | `creator` 由这里带出 |
| `progressed` | `reason`（可空） | `blocked` 必填；其它进度可带 |
| `dispatched`（**新 op**） | `dispatch:{seat,terminal,session,text,sent,why}` | 每次派单一条，成功与失败都留 |
| `closed` | `conclusion` | 关单结论（必填） |
| `cancelled` | `reason` | 取消原因（必填） |

- 重放仍是「每行覆盖整任务」，不靠 op 分支；旧行缺新键 → 空值/0/[]。
- 旧读取器忽略未知键；新读取器读旧行不报错。**不回填**：旧任务只有被编辑/关单/取消时才写出新键。
- `dispatched` 加入 `TaskLog.Op`（`TaskPage` 的穷举 switch 必须加词，编译器会点名）。

> **v0.11.2492 落地差异（不要按冻结稿错误码猜）：** `rpc.zig` 的 task_dispatch 首先检查群所有权、open、非空 text 和 seat 形状，`App.zig:taskDispatch` 解析填好的席位或 owner；在这些前置检查被拒时没有实际投递事件。解析成功之后送达失败会记录 `sent=false/why`；成功才标记 dispatched。当前 RPC 的后者返回普通文本 `NOT sent …`，不是必然 JSON-RPC error；结论应查文本与 task_detail，不只看传输 success。空席位/未知席位返回 NoSuchMember（前置 seat 形状不对为 NoSuchSeat），无 owner 为 OwnerGone 经 taskFailure 映射；此处保留 §3.3 原冻结词汇，不作为实际返回码表。频道和 history 默认分别 50/100，最大各 200（rpc.zig 的 default/max_task_*_limit）。

## 3. MCP 工具面（只增不删）

**不删除任何现有工具/参数**；新增必填参数是对旧调用的拒绝（带可操作错误），不是崩溃。

### 3.1 `task_create`

新增必填 `body`、`acceptance`；新增可选 `related`（整数数组）。
其余 `group/title/kind/squad/members/worktree` 不变。

错误码（hostFailure 的 `error` 字段）：

| 码 | 何时 |
| --- | --- |
| `BodyRequired` | 缺 `body` |
| `BodyTooShort` | trim 后有效 Unicode 标量值 < 60 |
| `BodyEqualsTitle` | trim 后与 `title` 完全相同 |
| `BadBody` | 非法 UTF-8 或 >8192 字节 |
| `AcceptanceRequired` | 缺/空白 `acceptance` |
| `AcceptanceTooLong` | >4096 字节 |
| `BadRelated` | 不存在/跨群/含自己/重复/超过 16 个 |

### 3.2 `task_edit`

新增可选 `body`、`acceptance`、`related`（给数组即**整体替换**）。
给 `body` 时按 3.1 校验；改 `title` 时重新校验 `body != title`。
仍要求至少改一项。

### 3.3 `task_dispatch`（**新工具**）

参数：`task`(int, 必填)、`text`(string, 必填，trim 后非空，≤8192 字节)、`seat`(string, 小队任务必填；单人任务省略)。

行为：
1. 解析目标：`seat` 别名 → 该席位已填的终端；单人任务 → `owner`。席位空/无主/终端没了 → 拒绝（`SeatEmpty`/`NoOwner`/`UnknownTerminal`/`NoSuchSeat`）。
2. 把 `text` + 回车打进该终端（与 `terminal_send` 同一条路，可能被 `UserPresent`/`DraftInLine`/`NoAgent` 拒绝）。
3. **无论成败都写一条 `dispatched` 行**：`text`、`seat`、`terminal`、`session`(`<cli> <sid>`)、`sent`、`why`、`at_ms`。
4. 成功才把席位加进 `dispatched`（守卫数据）。
5. 回复一句话说明是否送达；失败**不是** `ok`。

权限：总管专用、必须拥有该群；目标由任务/席位决定，不接受调用者直接指定终端（与 `task_cancel` 同类）。

### 3.4 `task_close`

新增必填 `conclusion`（trim 后非空，≤4096 字节），否则 `EmptyConclusion`。
结论写进 `closed` 行并持久化。旧任务可关，但必须给当次结论；**不补造 created/dispatched 历史**。

### 3.5 `task_cancel`

新增必填 `reason`（trim 后非空，≤4096 字节），否则 `EmptyCancelReason`。
原因写进 `cancelled` 行。仍保持「先告诉 worker，再落状态」。

### 3.6 `task_progress`

新增可选 `reason`（≤4096 字节）；`blocked` 必填，否则 `EmptyBlockedReason`。
原因写进 `progressed` 行与 `progress_reason`。
新任务的 `working` 走 1 的守卫（`NotDispatched`）。

### 3.7 `task_detail`（**新工具，只读**）

参数：`task`(int)、`channel_before`(u64=0)、`channel_limit`(u64=0)、`history_before_seq`(u64=0)、`history_limit`(u64=0)。

返回第 4 节的 `TaskDetail`。成员可读自己的/本群任务；**频道消息按 `Chat.Scope` 过滤**——看不到该任务的频道时 `channel_visible=false` 且 `channel=[]`（不是「没有消息」）。
`NoSuchTask`/`NotAMember` 照旧。

### 3.8 `task_history`（`TaskEvent` 增量）

新增：`creator`(id)、`reason`、`conclusion`、`dispatch`(可空对象 `{seat,terminal,session,text,sent,why}`)。其余不变。

### 3.9 `task_list`

行结构不变（列表保持轻）。详情走 `task_detail` 或控制室页面。

## 4. TaskPage v2 数据契约（控制室 `page:"tasks"`，3500 用这个）

### 4.1 页面请求新增（宿主内部；3500 传这些分页）

```
{ page:"tasks", group, open_task?, selected?, closed?, filter?,
  channel_before?:u64, channel_limit?:u64 }   // 频道消息从旧往新/按 seq 向前翻
```

### 4.2 顶层不变

`page/group/goal/goal_lines/head/open/closed_title/closed_key/closed_count/closed/hints/hint_closed/filter/no_match` 全部保留。

### 4.3 每个 open 行的 `detail`（冻结键名）

```
body_title, body, body_source,        // body_source: "task" | "legacy"
acceptance_title, acceptance,          // 旧任务 acceptance=""
creator,                               // 显示名；旧任务 ""
conclusion, cancel_reason,             // 当次关单结论/取消原因（task 上，compact 后仍在）；无则 ""
related: [{id,title,state}],           // 无关联=[]
dispatch_title,
dispatches: [{                         // 旧→新；每次派单都在
  at, who, seat,                       // seat 为小队别名；单人任务 ""
  target,                              // **收件人，取事件当时的 dispatch.terminal 的显示名或 0xID**
                                       // 单人任务靠它；不得用当前 owner 推断；旧记录没写则 ""
  session,                             // 事件当时 `<cli> <session>`；旧记录没写则 ""
  text, sent, why                      // sent: bool；why 为 "" 或失败原因
}],
channel_title,
channel: [{seq, at, who, text}],       // 只含 channel==task.id 的真实任务频道消息，旧→新
channel_visible: bool,                 // false = 不是你能看的频道（空的含义不同）
channel_more: bool,                    // 还有更旧的，用 channel_before=最早一条的 seq 再取
log_title, log[],                      // 执行时间线，见 4.4
said_title, said[],                    // **只含公共频道(channel==0)** 提到 #id 的消息
squad, worktree, tokens                // 不变，可空
```

- **`body`**：新任务 = 持久化的 `body`，`body_source="task"`。
  旧任务 = 原来的兼容显示（首条公共消息，否则 `title`），`body_source="legacy"`——这样旧界面外观不变，又没有伪造原文。
- **`acceptance`**：新任务 = 持久化值；旧任务 = `""`（界面画空/不画）。
- **`channel` 与 `said` 必须分开**：`said` 只看公共频道；`channel` 只看任务频道。二者不可混。
- **`channel` 含旧消息**：来自磁盘记录（`ChatLog`），不是只读内存；分页游标是 `seq`。

### 4.4 `log` 行（复用现有事件，增补）

```
{ entry:"event"|"gap", at, who, text, last?,
  reason?, conclusion?, sent? }        // 新可选键
```

- `created` 的 `who` = `creator` 的显示名（旧任务回落「Supervisor」）。
- `dispatched` 的事件文案：成功「已发送给 {seat}」/失败「发送给 {seat} 失败」；完整原文在 `detail.dispatches`。
- `progressed` 的 `reason`、`closed` 的 `conclusion` 原样带出，由宿主渲染。
- 间隔 `gap`、`last` 语义不变。

### 4.5 兼容性

- 新增键一律**总是写出**（空值写 `""`/`[]`/`false`），宿主不必猜「没有」还是「没写」。
- 现有键不删不改名；行/顶层结构不变。

## 5. 频道读取（核心）

- `ChatLog.Filter` 新增 `channel: ?u64`（null=不过滤）；`admits` 同时看 channel。`group_read`/`group_history` 的 MCP 参数可后续加 `task`（本片先给 `task_detail` 与控制室页面用）。
- 任务详情读频道一律 `channel == task.id`，走磁盘记录（含旧消息），按 `before_seq`/`limit` 分页；`Chat.Scope.sees` 每行判定，越权行不返回。
- 公共聊天（`said`）固定 `channel == 0`。**权限与频道隔离**是测试项。

## 6. Skill（官方）

- `supervising.md` 的派单流程改为：
  1. `task_create(group, title, body, acceptance, kind, …)`
  2. `group_post` 计划（记录用）
  3. `task_assign(task, id/alias)`（面板记人；会打一行）
  4. **`task_dispatch(task, seat?, text)`** 送真正的指令并留痕（文本/席位/结果/时间）
  5. 关单 `task_close(task, conclusion)`；取消 `task_cancel(task, reason)`
- 明确写：`body` 要写**背景、目标、范围、交付物、限制**，不靠凑字数；验收标准要能被核对。
- `operating-a-terminal.md` / MCP `initialize.instructions` 同步提到 `task_dispatch` 与 `task_detail`。

## 7. 测试（本片必须有的判据）

1. 旧行重放：无 `body/acceptance/creator/related` 的任务恢复为旧值，且仍能 `working/close/cancel`。
2. 新行重放：新字段、`progress_reason`、`dispatched` 席位、`conclusion`、`reason` 重启后都在。
3. 字段拒绝：body<60 / body==title / 空验收 / 非法 UTF-8 / 坏 related / 空结论 / 空取消原因 / blocked 无原因。
4. 有效值边界：60 个 Unicode 码点（中文/emoji）通过；59 不过；标题空/多行仍按旧规则。
5. 派单：成功记录 `sent=true` 且席位进入守卫；发送失败记录 `sent=false/why` 且**不**进入守卫；重试成功后可 `working`。
6. 守卫：新任务未派单 `working` → `NotDispatched`；旧任务不受限。
7. 频道隔离：有席位者能读任务频道；非成员读不到（`channel_visible=false`）；公共 `said` 不含任务频道消息。
8. `task_detail` 分页：`channel_more` 正确，翻页不重不漏，含旧（磁盘）消息。
9. 权限：`task_dispatch` 非总管/跨群拒绝；`task_detail` 非成员拒绝。

## 8. 3500 需要做的（本片不做界面）

- 解码并渲染 4.3 的新键；`body_source` 决定正文来源；`channel` 与 `said` 分栏。
- 列表名称列仍画 `title`；详情「任务」卡画 `body` + `acceptance`。
- 时间线渲染 `reason`/`conclusion`/`sent`；派单卡渲染 `dispatches`。
- 频道分页用 `channel_before`（最早一条的 `seq`）与 `channel_more`。
- 不要直接读 tasks 的 jsonl；不要依赖未列出的键。

## 8.1 2026-11-27 追加（总管确认，逐条生效）

1. **派单守卫绑定「当前席位 + 终端/会话」**，不是席位名：换终端、`/clear` 换会话都不继承
   之前的成功；同一会话（`--resume`）在重启后可以继承。**没有真实接收就不写成功**——
   `sent` 只在实际打进有 agent 的终端时为 true；失败也有一行，`sent=false/why`。
   内部实现：成功的派单在 task 上留一个 mark（alias/id/session/at_ms），换人时把它标成
   dead（不释放、不 realloc），守卫跳过 dead mark；这样终端关闭路径没有分配失败点。
2. **旧任务绝不伪造原文**：`body` 为空就是 legacy；详情走旧 fallback 时
   `body_source="legacy"`，不是 `"task"`。
3. **closed/cancelled 也必须按 `open_task` 返回 detail**：页面不再只遍历 open rows——
   被 `open_task` 点名的那一行即使 `closed=false` 也画出来；`task_detail` 不看 state。
   关单结论在 `closed` 行的 `conclusion`，详情与 `renderDetail` 都带出；旧记录（无
   conclusion）仍能读、仍能关，只是没有历史结论。
4. **频道分页/权限/持久化确认**：`channel == task.id`，从磁盘记录读（含旧消息），按
   `seq`（`channel_before`）分页；每行过 `Chat.Scope.sees`；`channel_visible=false`
   与「没有消息」分开。`said` 固定公共频道。`task_detail` 对非成员拒绝。
5. 集成判据必须用**真实响应 JSON**（`page:"tasks"` 的整页与 `renderDetail` 的 JSON），
   不能用内部结构或只遍历 open rows 的断言。
6. **派单记录的收件人 `target` 是历史事实**（2026-11-27 追加）：取该 `dispatched` 行的
   `terminal` 解析出的显示名或 `0x…` id；单人任务（`seat==""`）靠它，**不得用任务当前
   owner 推断**——换人后旧记录必须还指向当时那个终端。同时带出 `session`。时间线对
   单人派单也用这个 target 说话（不再出现「已发送给 」）。旧记录缺字段就留 `""`（未知）
   或 `0x…` id，不回填。

## 9. 已确认（2026-11-27 总管转达）

- **列表名称=title、详情正文=body** 已由总管确认正确，按此冻结。
- 60 的计数口径：trim 后的 Unicode 标量值（码点）数量；不是字节数，也不是字素簇。
