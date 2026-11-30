# Polter 的 MCP：一个 AI 能对别的终端做什么，不能做什么

这一页给两种读者：想弄清 Polter 的 MCP 接口边界的开发者，和来产品仓读 README 的 AI。

Polter 是一个内置 MCP server 的终端。跑在某个标签页里的 agent 连上它之后，能读别的终端的屏幕、往里打字、按键、开新标签页，还能拉群和派任务。下面每个工具名、参数名都是从源码里抄的，出处写在各节末尾。

核对版本：`76f9170f0`（v0.11.2492）。以源码和运行时工具清单为准。

## 先说结论

- 没有任何标记的终端，谁都能读、能打字、能按键。带标记的（它自己是总管，或者正被人监视），只有总管碰得到。用户屏蔽掉的，谁都碰不到，总管也不行。
- 安排工作的那一半只归总管：开终端、建群、派任务、决定监视谁。
- Polter 只报告一块屏幕多久没动。这算不算卡住，它不回答，由读到这个数的总管自己看屏幕判断。
- 权限确认开关对所有终端默认开启，用户可逐终端覆盖全局配置。仍需总管身份及目标可达；没有 agent 工具能修改该开关。
- MCP 客户端与 CLI 适配器是两回事，适配器见「怎么接」；源码支持不等于真机验证。

## 工具清单

本版本源码注册表有 85 项；RPC 另有 12 个不作为 MCP 工具公开的方法：`persona_slot`, `persona_wait`, `session_file`, `agent_event`, `hook_context`, `file_guard`, `files_open`, `files_resolve`, `files_list`, `files_propose`, `files_commit`, `files_close`.

下表逐项取自 `src/cli/mcp.zig` 的 `tools` schema 与 `src/poltergeist/rpc.zig` 的 `requiresSupervisor`、`offeredAsTool`；`notify_user` schema 来自 `notify.zig`。? 表示 schema 未要求该字段；条件必填及值域仍见工具描述。任何终端仅指不要求总管身份：实际可见性还受角色工具面限制，调用仍受目标、群范围及宿主支持限制。

### 终端操作

| 工具 | 参数 | 用途 / 返回 | 谁能调 |
| --- | --- | --- | --- |
| `terminal_list` | 无 | 终端清单及观察到的状态 | 任何终端 |
| `terminal_turn` | `id`: string | agent 最近完成的一轮及状态 | 任何终端 |
| `terminal_read` | `id`: string | 可见屏幕文字 | 任何终端 |
| `terminal_send` | `id`: string, `text`: string, `submit`?: boolean | 送入文本；返回成功或拒绝 | 任何终端 |
| `terminal_capabilities` | `id`: string | 目标角色及实际能力 | 总管 |
| `terminal_limits` | `id`: string, `limits`: object | 设置或清除资源限制 | 总管 |
| `terminal_open` | `cwd`: string, `watch`?: boolean, `place`?: string, `worktree`?: string, `limits`?: object | 打开 shell；报告放置位置和就绪状态 | 总管 |
| `terminal_action` | `id`: string, `action`: string | 执行具名绑定动作 | 任何终端 |
| `terminal_actions` | 无 | 列出允许的动作 | 任何终端 |
| `terminal_key` | `id`: string, `key`: string | 发送具名按键或组合键 | 任何终端 |
| `terminal_answer_prompt` | `id`: string, `choice`?: integer, `state_at_ms`?: integer, `event_at_ms`?: integer | 在守卫允许时回答目标确认框 | 总管 |
| `terminal_layout` | `id`?: string, `layout`: object, `into`?: object | 排布分屏；返回结果 ID | 总管 |
| `terminal_tab_move` | `id`: string, `index`: integer, `window`?: string | 移动标签到序号或窗口 | 总管 |
| `terminal_stack` | `id`: string, `onto`: string | 将终端移入层叠 | 总管 |
| `terminal_highlight` | `id`: string, `seconds`?: integer, `label`?: string | 视觉标识目标，不输入文字 | 任何终端 |
| `terminal_keys` | 无 | 列出按键词汇 | 任何终端 |

### 群聊和任务面板

| 工具 | 参数 | 用途 / 返回 | 谁能调 |
| --- | --- | --- | --- |
| `group_set_brief` | `group`: string, `text`: string | 设置群简介 | 总管 |
| `group_project` | `group`: string, `action`: string | 设置群与项目关联 | 总管 |
| `group_members` | `group`: string | 群成员 | 任何终端 |
| `group_create` | `group`: string | 创建群 | 总管 |
| `group_destroy` | `group`: string | 将非活跃群从列表移除 | 总管 |
| `group_rename` | `group`: string, `to`: string | 改群名，保留任务号 | 总管 |
| `group_add` | `group`: string, `id`: string, `history`?: string | 加入成员 | 总管 |
| `group_remove` | `group`: string, `id`: string | 移除成员 | 总管 |
| `group_compact` | `group`: string, `through`: integer, `summary`: string, `task`?: integer | 压缩指定序号之前的频道记录 | 总管 |
| `group_list` | `group`?: string | 列出可见群 | 任何终端 |
| `group_post` | `group`: string, `text`: string, `mention`?: array[string], `task`?: integer | 发帖并报告点名送达 | 任何终端 |
| `group_read` | `group`: string, `since`?: integer | 读取群内新消息 | 任何终端 |
| `group_history` | `group`: string, `before_seq`?: integer, `limit`?: integer, `since_ms`?: integer, `until_ms`?: integer, `match`?: string | 分页读取历史群日志 | 任何终端 |
| `task_create` | `group`: string, `title`: string, `body`: string, `acceptance`: string, `related`?: array[integer], `squad`?: string, `members`?: array[string], `kind`: string, `worktree`?: string | 创建任务及返回计划 | 总管 |
| `task_edit` | `task`: integer, `title`?: string, `kind`?: string, `body`?: string, `acceptance`?: string, `related`?: array[integer] | 编辑字段，不改变任务号 | 总管 |
| `task_assign` | `task`: integer, `id`: string, `alias`?: string, `fresh`?: boolean | 指派负责人或席位 | 总管 |
| `task_close` | `task`: integer, `conclusion`: string, `release`?: string | 附记录结论关闭 | 总管 |
| `task_cancel` | `task`: integer, `reason`: string | 附记录原因取消 | 总管 |
| `task_progress` | `task`: integer, `progress`: string, `reason`?: string | 更新任务进度 | 任何终端 |
| `task_dispatch` | `task`: integer, `text`: string, `seat`?: string | 送达并记录任务指令 | 总管 |
| `task_detail` | `task`: integer, `channel_before`?: integer, `channel_limit`?: integer, `history_before_seq`?: integer, `history_limit`?: integer | 读取任务详情及分页记录 | 任何终端 |
| `task_history` | `group`: string, `before_seq`?: integer, `limit`?: integer | 分页读取任务事件历史 | 任何终端 |
| `task_list` | `group`: string, `limit`?: integer, `before`?: integer, `state`?: string, `owner`?: integer, `match`?: string | 列出范围内任务 | 任何终端 |

### 角色、启动器、小队和工作树

| 工具 | 参数 | 用途 / 返回 | 谁能调 |
| --- | --- | --- | --- |
| `role_list` | 无 | 列出角色 | 总管 |
| `launcher_list` | 无 | 列出启动器 | 总管 |
| `launcher_put` | `launcher`: object | 新增或更新启动器 | 总管 |
| `launcher_delete` | `key`: string | 删除启动器 | 总管 |
| `squad_list` | 无 | 列出小队模板 | 总管 |
| `squad_put` | `squad`: object | 新增或更新总管自己的模板 | 总管 |
| `squad_delete` | `key`: string | 删除总管自己的模板 | 总管 |
| `role_launcher_set` | `role`: string, `launcher`: string, `on`: boolean | 设置角色与启动器关联 | 总管 |
| `role_put` | `role`: object | 新增或更新允许修改的角色 | 总管 |
| `role_delete` | `key`: string | 删除允许删除的角色 | 总管 |
| `role_clis` | `refresh`?: boolean | 发现 CLI 及可用 skill/MCP 槽 | 总管 |
| `role_launch` | `key`?: string, `task`?: integer, `member`?: string, `group`?: string, `cli`?: string, `cwd`?: string, `place`?: string, `in`?: string, `beside`?: string, `worktree`?: string, `limits`?: object | 启动角色或填任务席位 | 总管 |
| `worktree_status` | `name`?: string, `task`?: integer, `repo`?: string | 检查任务或具名工作树状态 | 总管 |
| `worktree_remove` | `name`?: string, `task`?: integer, `repo`?: string | 受守卫约束的工作树移除 | 总管 |

### 记录、日志和截图

| 工具 | 参数 | 用途 / 返回 | 谁能调 |
| --- | --- | --- | --- |
| `record_list` | `group`?: string, `project`?: string, `task`?: integer, `terminal`?: string, `session_id`?: string, `since_ms`?: integer, `until_ms`?: integer, `cursor`?: integer, `limit`?: integer | 列出可访问的终端记录 | 任何终端 |
| `record_search` | `query`: string, `group`?: string, `project`?: string, `task`?: integer, `terminal`?: string, `session_id`?: string, `since_ms`?: integer, `until_ms`?: integer, `after_file`?: integer, `after_line`?: integer | 搜索可访问的终端记录 | 任何终端 |
| `record_read` | `terminal`: string, `day`: string, `part`?: integer, `from_line`?: integer, `limit`?: integer | 按终端及日期读记录 | 任何终端 |
| `log_list` | 无 | 列出 Polter 日志 | 总管 |
| `log_read` | `name`: string, `from_line`?: integer, `limit`?: integer | 读取 Polter 日志 | 总管 |
| `screenshot_windows` | 无 | 列出可截图的显示器和窗口 | 任何终端 |
| `screenshot_capture` | `target`: string, `display`?: integer, `window_id`?: integer, `rect`?: array, `terminal`?: string, `annotations`?: array | 截图并返回图像及元数据路径 | 任何终端 |
| `screenshot_annotate` | `path`: string, `annotations`: array | 生成新标注图 | 任何终端 |
| `screenshot_long` | `window_id`?: integer, `display`?: integer, `rect`?: array, `pages`: integer | 生成滚动拼接图及分块 | 任何终端 |
| `screenshot_interactive` | 无 | 启动交互截图 | 任何终端 |
| `screenshot_info` | `path`?: string, `latest`?: boolean | 读取截图元数据 | 任何终端 |
| `screenshot_list` | `limit`?: integer | 列出近期截图 | 任何终端 |

### 其余工具

| 工具 | 参数 | 用途 / 返回 | 谁能调 |
| --- | --- | --- | --- |
| `me` | 无 | 调用者身份、身份关系及群 | 任何终端 |
| `notices` | 无 | 读取并消费总管未读通知 | 总管 |
| `notify_user` | `reason`: string, `title`: string, `body`?: string, `id`?: string | 请求通知用户 | 总管 |
| `session_recall` | 无 | 上次保存的会话安排 | 总管 |
| `clock_out` | `id`: string, `reason`?: string | 让目标下班，停止值班通知 | 总管 |
| `clock_in` | `id`: string | 让目标恢复值班 | 总管 |
| `persona_face` | 无 | 调用者当前工具面 | 任何终端 |
| `skill_read` | `name`: string | 读取具名使用指南 | 任何终端 |
| `plugin_list` | `key`?: string | 列出插件及配置状态 | 总管 |
| `plugin_configure` | `key`: string, `enabled`?: boolean, `params`?: object | 启用或配置插件 | 总管 |
| `plugin_test` | `key`: string | 测试插件 | 总管 |
| `set_quiescence_threshold` | `id`: string, `ms`?: integer, `no_tool_call_ms`?: integer/null | 设定静止或未调工具阈值 | 总管 |
| `set_watch` | `id`: string, `watch`: boolean | 建立或解除监管 | 总管 |
| `resource_overview` | `group`?: string, `pid`?: integer | 资源用量概览或进程历史 | 任何终端 |
| `config_get` | `key`?: string | 只读用户配置 | 总管 |
| `stand_down` | 无 | 卸下总管身份 | 总管 |
| `become_supervisor` | 无 | 申请总管身份 | 任何终端 |
| `alarm_set` | `group`: string, `minutes`: integer, `note`?: string | 设定提醒 | 总管 |
| `alarm_list` | `group`: string | 列出提醒 | 总管 |
| `alarm_cancel` | `group`: string, `id`: integer | 取消提醒 | 总管 |

### 参数类型与 schema 值域

当前 schema 使用 JSON 类型。下表列出显式 enum、上下限及嵌套 into 字段；没有在 schema 中声明的业务条件仍见工具描述和 RPC 实现。工具实际 inputSchema 以 tools/list 为准。

| 字段 | schema 类型 / 限制 |
| --- | --- |
| `notify_user.reason` | string; enum: `needs_user`, `authorisation`, `scheduling` |
| `group_project.action` | string; enum: `use`, `drop` |
| `group_add.history` | string; enum: `none`, `all` |
| `set_quiescence_threshold.ms` | integer; minimum: 0 |
| `set_quiescence_threshold.no_tool_call_ms` | integer / null; minimum: 0 |
| `terminal_open.place` | string; enum: `auto`, `tab`, `here`, `stack` |
| `role_launch.place` | string; enum: `auto`, `tab`, `here`, `stack` |
| `terminal_layout.into` | object; `new_tab_beside`: string, `new_window`: boolean |
| `terminal_tab_move.index` | integer; minimum: 0 |
| `terminal_highlight.seconds` | integer; minimum: 0; maximum: 120 |
| `terminal_highlight.label` | string; maxLength: 40 |
| `task_create.kind` | string; enum: `feature`, `bug`, `research`, `other` |
| `task_create.worktree` | string; enum: `auto`, `none` |
| `task_edit.kind` | string; enum: `feature`, `bug`, `research`, `other` |
| `task_close.release` | string; enum: `close_idle`, `keep` |
| `task_progress.progress` | string; enum: `queued`, `working`, `blocked`, `done` |
| `alarm_set.minutes` | integer; minimum: 1; maximum: 60 |
| `alarm_set.note` | string; maxLength: 160 |
| `task_list.state` | string; enum: `open`, `closed`, `cancelled` |
| `screenshot_capture.target` | string; enum: `display`, `window`, `region`, `terminal` |
| `screenshot_long.pages` | integer; minimum: 1; maximum: 20 |
| `screenshot_list.limit` | integer; minimum: 1; maximum: 50 |

### 终端与结果的读法

- `terminal_list` 的 `agent_present` 区分仍有 agent 连接的终端与普通 shell；`agent.hooks` 是 none / expected / live，`sampling` 是 starting / running / failed。缺失 `quiet_ms` 表示未监听而非零；缺失 `call_silent_ms` 表示从未调用。窗口/标签字段缺失表示宿主未提供，不表示分处不同窗口。
- `terminal_read` 读屏；`terminal_turn` 读上一轮保留的回答而非当前输出。实时状态与上一次完成不可混为一谈。
- `terminal_send.submit` 默认 true；按键名与动作名分别由 `terminal_keys`、`terminal_actions` 查询。`terminal_open` 返回放置位置及监管结果，若尚未就绪则稍后从 terminal_list 读 ID。
- `terminal_open.cwd` 必须是存在的绝对目录；place 默认 auto。mac/Windows 的 worker 自动落位以 `App.zig:WorkerPlacement.decide` 为准：首个右分，后续叠入当前标签自己的 worker 格；尚未出现则等待，宿主不报分屏数则新标签。不要把旧工具说明里的「格满后开 tab」当作当前算法。watch=true 不保证已经监管成功，查结果再处理。
- `terminal_limits` 只允许总管设置自己打开的 worker；memory 支持大小/百分比，processes 是计数，各最多四条 warn、一条 kill，for 默认 10s；空对象清除，没有默认限制。kill 可能终止 worker 进程，应由明确任务授权决定。
- 回答权限框前应读完整请求，确认目标许可和当前状态；`terminal_answer_prompt` 的时间戳必须成对提供，旧确认框返回 PromptGone，无法识别返回 PromptUnknown。用户关掉授权时请用户处理。
- `terminal_layout` 必须在 id 与 into 中二选一；已有标签内的所有 pane 都要包含，移动不是重启。stack 在 macOS、Windows 实现；Linux 的 layout 返回 Unsupported。重排同时检查所有被涉及的终端，而不只检查 id。
- `group_read` 省略 since 是推进未读游标；显式 0 是从可见历史开头读取。
- `record_*` 不是任意文件读取：记录范围由 `RecordTools.reachOf` 决定。Polter 自身日志的 `log_*` 仅总管可调。

### 任务、群聊与角色的当前契约

- `task_create` 要求正文 `body`（至少 60 Unicode 字符，非标题复述）、验收 `acceptance` 和 `kind`；可选关联任务、小队成员及 worktree。feature/bug 默认计划 worktree，首次启动成员时创建。
- `task_assign` 定席；`task_dispatch` 发送并记载正文指令，小队必须注明 seat。带正文的任务只有当前终端/session 的派单成功才能报 working；小队仅 lead 能报进度。blocked 必须附 reason。
- 派单先通过群、任务、席位等前置校验；实际送达失败才形成失败投递记录。响应可能是普通文本 NOT sent 而非协议错误，须读文本与 task_detail 记录，不能只看调用成功。
- `task_close` 必须附 conclusion，默认释放空闲小队终端；`task_cancel` 必须附 reason。`task_detail` 分页读取正文、派单、执行和任务频道；关闭任务也可查。
- 关单默认 close_idle 仅关闭符合守卫的自开空闲小队终端，release=keep 不关闭终端。工作树另行判断是否含主线未有的改动、是否仍有终端停留；移除目录可能丢失内容，关闭/移除前检查 worktree_status。研究/其他任务默认不计划工作树。
- `group_post` 的 task=0 表示公共频道；任务小队默认发自己唯一的开放任务频道，读权限受范围限制。mention 单独返回 deliveries。
- `role_launch` 可以用 key，或用 task/member 定位小队席位。工作树管理与角色、启动器、小队库各有独立工具。
- `notify_user.reason` 是 needs_user、authorisation 或 scheduling。前两者不受调度通知时间窗限制。
- 截图功能仅在 macOS、Windows 实现（Config.zig）；screenshot-agent-access 默认 allow，设 deny 后 MCP 截图调用拒绝，不影响用户亲自截图。macOS 还需系统屏幕录制授权。用户屏蔽的终端不是可截图目标，宽范围截图中将屏蔽区域涂黑。


## 权限边界

这一节是整页最要紧的部分。规则都在 `rpc.zig` 的 `authorize` 里，按它检查的先后顺序写。

### 一个终端身上可能有的标记

- **总管（supervisor）**：用户从菜单里设的，或者终端自己调 `become_supervisor` 升的。
- **被监视（watched）**：某个总管用 `set_watch` 收了它，或者用户在标签页菜单里手动开了监视。
- **屏蔽（shielded）**：用户设的。工具接口上谁都读不了它、打不进字。
- **按住（held）**：用户设的。这个终端不许被 `clock_out`。
- **授权开关（may_authorise）**：总管能不能替这个终端回答权限确认框。每个终端默认开着，除非用户说了不。

后三个只有用户能设能撤。源码在 `Entry.shielded` 的注释里给了理由：被管的一方自己能撤掉的保证，等于没有保证。工具接口里没有读写「按住」的方法，总管只能在 `terminal_list` 里看到 `held` 这个字段。

### 能不能碰到目标终端

判断看的是目标身上有没有标记，跟调用方和它是什么关系无关。

1. 目标被屏蔽：拒绝，返回 `Shielded`。对总管和插件也一样。这一条排在最前面，因为任何没标记的终端调一次 `become_supervisor` 就成了总管，只挡非总管的屏蔽一步就绕过去了。
2. 调用方是总管：能碰任何没被屏蔽的终端，包括别的总管。
3. 调用方不是总管：只能碰没有标记的终端。目标是总管或者正被监视，返回 `Supervised`。

第 3 条的结果是，两个被监视的 worker 之间不能互相读屏、互相打字。在群里点名对方（`group_post` 的 `mention`）也不直接送达，默认改送到它们的总管那里，除非用户给那个总管开了允许 worker 互相点名的开关。

还有一条跟身份无关：大多数工具不能对准自己。往自己的终端 `terminal_send` 再 `terminal_read` 会转成死循环，所以返回 `SelfTarget`。例外是 `terminal_action` 里那些不会回头影响调用方的动作，比如给自己的标签页再分一屏。

### 方法层面的拒绝

| 拒绝码 | 什么时候出现 |
| --- | --- |
| `NotPermitted` | 方法只归总管，调用方不是总管 |
| `NotDeclared` | 调用方是插件，这个方法没写进它清单的 `wants.calls` |
| `NotATerminal` | 调用方是插件，而这个方法的含义取决于「是哪个终端在问」 |
| `SelfTarget` | 对准了自己，而且这个调用会绕回自己或者让自己消失 |
| `Shielded` | 目标被用户屏蔽 |
| `Supervised` | 目标带监视标记，调用方不是总管 |
| `NotYours` | 东西是别的总管的：它建的群，或者它已经收走的终端 |
| `AuthoriseOff` | 用户把目标终端的授权开关关掉了（只关这一个，或在配置里对全部关掉） |
| `TerminalHeld` | 想让一个被用户按住的终端收工 |
| `AlreadyWatched` | 正被监视的终端想把自己升成总管 |
| `UnknownTerminal` | 没有这个 id 的终端 |
| `BadLayout` | `terminal_layout` 里有个 `pane` 不是终端 id（比如空串），或嵌套太深。说的是这次调用，不是调用方的身份 |

以上只是示例，不是 `rpc.zig` 的完整 `Error` 集合。

### 权限过了，字还是可能打不进去

`terminal_send` 过了上面的检查之后，宿主那边还有一道。这几种拒绝各有各的应对办法，所以分成了不同的码：

| 拒绝码 | 原因 | 该怎么办 |
| --- | --- | --- | --- |
| `UserPresent` | 十秒内有按键到过那个终端。只说明有键到过，不说明有人在 | 自己会消，过一会儿重试 |
| `DraftInLine` | 那个终端的输入行里有打了没提交的字符 | 等待不会清掉草稿；让输入者先处理。 |
| `UnbracketedMultiline` | 文本带换行，而那个终端没开 bracketed paste，换行会被当成一条条命令执行 | 改成一行，或者一行一次分开发 |
| `UnsafeText` | 文本里带「粘贴结束」序列 | 删掉它 |
| `ChildExited` | 那个终端里的进程已经退出 | 换一个终端 |
| `SendFailed` | 以上都不是 | 先 `terminal_read` 看那个终端 |

`group_post` 的 `mention` 走的是同一套检查，结果按 id 逐行写在回复的 `deliveries` 里。被拒时消息仍然留在群里，只是没被打进那个终端。

`terminal_send` 只送文本。走的是粘贴通道，控制字符会被换成空格，所以不管怎么拼写，它都按不出 ctrl+c 或 escape。要打断一个程序得用 `terminal_key`，反过来 `terminal_key` 也不收普通字符。

关闭终端另有两个码。agent 开出来的终端和调用方正在监视的终端可以直接关。用户自己的终端里还跑着东西时答 `UserTerminal`，用户设了只读锁的答 `Locked`。两种情况都不会在用户屏幕上弹确认框，agent 该做的是去问键盘前的人。

出处：`src/poltergeist/rpc.zig` 的 `authorize`、`Error`、`selfPermitted`、`planMention`、`mentionFailure`，以及 `dispatch` 里 `.terminal_send` 和 `.terminal_action` 两个分支。标记的定义在 `src/poltergeist/Bus.zig` 的 `Entry`。

## 它不做什么

### 不判断谁卡住了

Polter 测屏幕静止时长（`quiet_ms`）和距 agent 上次调工具的时长（`call_silent_ms`）；CLI hooks 还会上报状态。没有接通 hook 不等于 worker 空闲。

这两个数会进到总管的 `notices` 里。`notices` 的工具说明把话说得很直白：这是算术，不是结论，一个终端二十分钟没调工具不代表它死了。它可能在重试循环里，可能停在一个要人回答的确认框上，也可能在跑一个很长的编译。说明里给总管的做法是先 `terminal_read` 看屏幕，不要只凭这一行就去关它、重启它或者打断它。

`poltergeist-watch` 默认是关的，没人要求的时候什么都不采样。屏幕默认静止 3 分钟上报，agent 默认 15 分钟没调工具上报，两个时长都能在配置里改。

接通的 hook 提供 `agent.state`（包括 `in_turn`、`ended`、`awaiting_approval`、`awaiting_input`、`retrying`）；是否该干预仍由总管判断。

### 用户说了不的地方，不替别人的 agent 点「同意」

`terminal_answer_prompt` 要同时满足两个条件：调用方是总管，目标终端的授权开关开着。

- **每个终端的开关一开始就是开的**，不管是谁开的（2026-10-12 起；此前只有总管自己开出来的终端是开的）。worker 的确认归总管处理：它能判断的自己回答，其余的用 `notify_user` 提到用户面前。
- 用户可以从某个终端自己的右键菜单把它关掉、把那个终端护起来，或者用 `poltergeist-may-authorise = false` 对全部终端关掉默认值。关掉之后只有用户能再打开。它没有快捷键，命令面板里也没有，因为 `terminal_key` 能按任何组合键，有快捷键就等于 agent 能自己开门。
- 单个终端的「关」只到那个终端关闭为止；能跨过重启的是配置那一行。
- 任何终端都不能通过这个工具回答自己的确认框。
- 插件完全调不了这个工具。

开关关着的时候，`terminal_key` 里能在选项列表上移动和确认的六个键也会被拒（回车、小键盘回车、四个方向键），而 ctrl+c 和 escape 照常放行，因为那是救一个卡死的 worker 要用的键。

这是专用工具和常规确认按键的守卫，而不是通用文本输入的完备隔离；不要将它描述成不可绕过的权限边界。用户关闭授权时，应遵守用户意图并请求其处理确认。

开关开着的时候——这是默认状态，对每个没被护住的终端都是——总管两个选项都能选，包括「以后不再询问」。后一个会在那个目录的配置里写下长期许可，之后在那个目录跑的 agent 都不会再被问。Polter 只负责发按键，分不清总管按的是哪一个。

### 不替用户解锁

工具接口里没有解除屏蔽、解除按住的方法，也没有把用户关掉的授权开关重新打开的方法。`role_put` 改角色时动到 `supervisor`、`may_authorise`、`shielded` 三项也会被拒。`config_get` 只读，改配置是用户的事。

### Git 工作树隔离不是文件系统沙盒

Polter 能为任务计划独立 git worktree，并在首次启动成员时创建；小队成员共用这棵工作树。另有工作树状态和移除工具。这隔离的是检出目录，不是操作系统文件访问权限。Polter 本身不接模型、不要模型 API key，思考的是已安装的 agent CLI。

出处：`src/cli/mcp.zig` 的 `tools` 表里 `notices`、`terminal_answer_prompt`、`terminal_open` 三项的说明，`src/poltergeist/rpc.zig` 的 `authorize`、`answersAPrompt`、`promptReach`，`src/poltergeist/Bus.zig` 的 `Entry.may_authorise`，`src/config/Config.zig` 的 `poltergeist-watch`、`poltergeist-quiescence-after`、`poltergeist-calls-silent-after`，产品仓 README「安全护栏」和「竞品对比」两节。

## 怎么接

server 是一个 stdio 的 MCP 进程，协议版本 `2024-11-05`。给 MCP 客户端的配置就这一行：

```json
{"command": "polter", "args": ["+mcp"]}
```

它得从 Polter 的终端里启动。Polter 往每个终端的环境里放了 `GHOSTTY_POLTER_SOCKET` 和 `GHOSTTY_POLTER_TOKEN`，`+mcp` 靠这两个变量找到自己属于哪个终端。身份只来自这个 token，agent 没法声称自己是另一个终端。在 Polter 之外手动跑 `polter +mcp` 会直接退出，并在 stderr 上说明缺哪个变量。

通常不用手配。服务端的总开关 `poltergeist-mcp` 默认开着（设成 `false` 就是一个不开 socket 的普通终端），`poltergeist-register-mcp` 也默认开着，启动时由已启用的注册插件负责注册；随包默认仅启用 Claude Code。接上之后让 agent 调一次 `me`，能答出终端 id 就是通了。答「没有这个工具」的话，README 的 FAQ 列了三个常见原因。

源码包含 Claude Code、Codex、OpenCode、OpenCode v2、Antigravity 的注册和 hook 适配器（见 `plugins/*/adapter.py`）。hook 是否可用取决于启动配置和 CLI 版本；已配置但尚未报告不等于已接通。按 `agent.hooks`、`terminal_turn` 和屏幕采样判断。本次文档核对不代表每个适配器都已真机验证。

平台方面，macOS 和 Windows 有安装包，Linux 从源码编译。`terminal_layout` 在 Linux 上不可用。Windows 中同一个 GHOSTTY_POLTER_SOCKET 环境变量载的是命名管道地址而非 Unix socket（见 `src/cli/mcp.zig` Windows transport）。

出处：`src/cli/mcp.zig` 的 `run` 上方注释、`Options`、`protocol_version`、`complain`，`src/poltergeist/agent_cli.zig`，产品仓 README 的「核心功能」「下载安装」「常见问题」三节。

## 致谢

终端渲染、VT 和字体这些底层来自 [Ghostty](https://github.com/ghostty-org/ghostty)（MIT 协议），Polter 加的是 `src/poltergeist/` 下的这一套。两个项目没有隶属关系，在这里遇到的 bug 请先别报到上游。
