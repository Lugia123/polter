---
name: web-debugger
version: 1
description: 帮用户检查、安装、更新或回退随包 Chrome 扩展，按授权启用插件并读取当前页诊断。
---

# Polter Web Debugger 安装与更新

当用户请你安装、更新或检查 Polter Web Debugger 时，先运行随当前
Polter 分发的助手。路径相对于 Polter 终端已有的资源目录。使用 Python 3.8
或更新版的标准库。若解释器缺失，报告缺口并停在检查步骤。

macOS 和 Linux：

```sh
python3 -B "${POLTER_RESOURCES_DIR:?}/polter/plugins/web-debugger/setup/extension.py" check
```

Windows PowerShell：

```powershell
if (-not $env:POLTER_RESOURCES_DIR) { throw "找不到当前 Polter 的资源目录" }
py -3 -B (Join-Path $env:POLTER_RESOURCES_DIR 'polter/plugins/web-debugger/setup/extension.py') check
```

0.2.1 在 Chrome 安装或更新时要求接受 `debugger` 权限。`nativeMessaging`
仍是可选权限，由用户发起需要本机通信的操作时在 Chrome 确认。
安装和更新使用当前 Polter 包里的助手。来自用户插件目录的同名文件
可能是用户自己的版本。

macOS 首次安装只运行 `prepare` 预览，已有版本时只运行 `update` 预览。

```sh
python3 -B "${POLTER_RESOURCES_DIR:?}/polter/plugins/web-debugger/setup/extension.py" prepare
python3 -B "${POLTER_RESOURCES_DIR:?}/polter/plugins/web-debugger/setup/extension.py" update
```

向用户说明预览中的目标版本、`extension_path`、`debugger_permission_notice`
和后续 Chrome 加载步骤。用户明确接受新增权限并同意执行该计划后，
按预览的操作选一条执行。

```sh
python3 -B "${POLTER_RESOURCES_DIR:?}/polter/plugins/web-debugger/setup/extension.py" prepare --apply --accept-debugger
python3 -B "${POLTER_RESOURCES_DIR:?}/polter/plugins/web-debugger/setup/extension.py" update --apply --accept-debugger
```

安装确认只授权准备或更新文件，用户仍须在 Chrome 手动加载或重载并核对权限。
实际附加调试器须由用户针对目标页另行明确授权。首次安装、更新、
插件启用和开始错误计数均不能作为附加授权。

- `prepare_available`：先准备扩展。成功后请用户在 Chrome 的扩展程序页
  （`chrome://extensions`）启用开发者模式，选择「加载已解压的扩展程序」，
  选择结果中的 `extension_path`，并亲自确认。
- `update_available`：请用户先停止正在进行的网页检查和分享。更新完成后，
  若此前使用相同 ID 从该目录加载，请用户在 Chrome 扩展程序页重新加载。
  若旧 ID 与 `bundled_extension_id` 不同，按 `chrome_id_migration` 提示，
  由用户移除旧扩展、加载新目录并核对 ID。尚未加载时，按首次加载步骤操作。
- `up_to_date` 或 `installed_newer`：本地文件无需更新。询问用户 Chrome
  中是否已加载该目录。助手无法读取 Chrome 状态。
- `recovery_required`：先运行 `rollback` 查看保留副本及在途版本。获准后执行
  `rollback --apply`，再运行 `check`。如果返回 `prepare_available`
  且 `installed_version` 为空，重新执行准备流程，成功后请用户首次加载。
  如果检查结果已有 `installed_version`，再请用户按 Chrome 中的实际状态
  加载或重新加载扩展。
- `foreign_files`、`unsafe_path` 或 `same_version_different_files`：停止并报告
  对应路径或版本。保留用户文件。出现 `io_error` 时先重新检查，确认磁盘状态后
  再决定是否需要回退。

助手在固定的用户目录准备扩展文件。它不会启动 Chrome、改浏览器配置、
注册本机宿主或确认浏览器授权。它也不会写 Polter 插件设置。手动加载、
重载和移除由用户在 Chrome 中完成。

## Polter 插件设置

由总管先用 `plugin_list` 查询 `{"key":"web-debugger"}`。确认名称为
Polter Web Debugger、未标为遗留副本，且 events、calls、groups、exec 和
params 均为空、network 为 false。列表不提供来源路径，字段一致也不能证明
插件来自当前 Polter 包。来源不明时，先只读检查本机实际使用的用户插件目录
`<config>/polter/plugins/`，查看是否有名为 `web-debugger` 的目录，或其他
目录的 `plugin.json` 声明了同一 key。存在覆盖、无法判断来源或发现上述字段
异常时，先暂停启用。经用户授权并确认来源后，用 `plugin_configure` 传入
`{"key":"web-debugger","enabled":true}`。停用请用户在 Polter 的设置中操作。
保存时核心会重新核对来源。如果返回 `WebDebuggerSourceConflict`，请重新
检查用户插件目录和当前分发包，再刷新插件列表。
无需 `params`。插件随包默认关闭。开关只控制 Polter 内的插件是否启用。
安装引导仍可查看，Chrome 扩展及正在进行的检查不受开关影响。停止检查请用户点击
「停止检查」，移除扩展请用户在 Chrome 中操作。

## 第一阶段 · 当前页计数与生产接入状态

用户在 Chrome 工具栏弹窗点击「开始检查」可查看本地错误数。要让派单会话读取，
用户还须点击「向 Polter 分享此页错误次数」，并在 Polter 确认实际任务会话。
`web_status({})` 查询共享状态，`web_diagnose({})` 读取共享期间的累计错误数。
只有有效授权返回的零表示本轮已共享且未观测到错误。

本轮生产接入仍缺可信可见席位启动方、真实 Codex 会话与原 MCP 流的绑定、
获批签名发布包及普通 Chrome 真机验收。Codex 0.180.0 可配置独占 stdio MCP。
Polter 当前尚未从可见席位调用该启动入口，普通 `+mcp` 无法代替受管流。
遇到未授权时说明缺项。安装助手成功仅表示文件准备完毕，Chrome 加载及会话授权
各须单独确认。

## 第二阶段 · 当前 Mac 调试入口

用户在当前 HTTP(S) 页点击「开始检查 → 授权调试此页」。之后根据任务选择入口。

- 本地截图用「请求本地截图」，用户确认一次后，在同一弹窗显示遮盖预览。
  当前采集范围是可见视口，指定受控区域仍待实现。截图不通过 MCP 返回。
- 元素、链接和表单总数用「向 Polter 分享页面统计」，在 Polter Tasks 批准
  指定的受管任务会话，再从该会话调用 `domSummary({})`。
- Console、Network、指定节点 DOM/CSS 和性能用「授权 Polter 设置断点和控制执行」，
  在 Polter Tasks 批准指定会话后调用 `web_debug`。当前这个确认同时涵盖诊断和断点
  执行控制。独立只读观察授权仍待实现。只读任务只调用下面的读取动作。

| 读取动作 | `web_debug` 参数示例 | 当前结果 |
| --- | --- | --- |
| Console | `{"action":"console","args":{}}` | 事件级别。错误位置、白名单错误码和缓冲缺口提示仍待补齐 |
| Network | `{"action":"network","args":{}}` | 方法、匿名路线、HTTP 状态、`durationMs` 和可选合规关联号。受控路由标签及无 HTTP 响应的失败分类仍待补齐 |
| DOM | `{"action":"dom","args":{"selector":"#status"}}` | 指定节点的标签类别和子节点数。获准状态节点的脱敏文本仍待实现 |
| CSS | `{"action":"css","args":{"selector":"#status"}}` | 指定节点的白名单计算样式，包括显示、可见性、定位、溢出、宽高、字号和行高 |
| 性能 | `{"action":"performance","args":{}}` | 当前可用的白名单性能指标快照 |

Console 与 Network 各自等到第一次成功调用才开始采集。先调用要用的读取动作，
再在同一授权文档触发错误或请求，然后再次读取。首读空列表可以是采集刚开始，
不能据此判定该页没有错误。两类事件分别最多缓存 100 条、60 秒，当前无淘汰提示。

性能结果沿用 Chrome 的单位。在同一文档先取基线，触发一次动作后再取一份，
用累积计数和时长的差值描述这段期间。缺失项记为不可用。指标定义见
[Chromium Performance 实现](https://raw.githubusercontent.com/chromium/chromium/main/third_party/blink/renderer/core/inspector/inspector_performance_agent.cc)。

- `Documents`、`Frames`、`Nodes` 是当前实例数，`LayoutCount` 和 `RecalcStyleCount` 是累积次数。
- `LayoutDuration`、`RecalcStyleDuration`、`ScriptDuration`、`TaskDuration` 是累积秒数。
- `JSHeapUsedSize`、`JSHeapTotalSize` 是堆大小快照，单位字节。
- `NavigationStart` 与 `DomContentLoaded` 是单调时钟时间点，单位秒。两项均有效时可相减。

扩展已有点击和输入 handler，用户弹窗与 MCP 暂无可调用入口。后续须有独立写授权和
逐次用户确认。动作应绑定获准的顶层文档和实际控件，执行前复核，拒绝密码框、
文件控件和跨站提交。输入值不记录或回传，审批和执行分别限时，失败或结果未知时
不自动重试。
