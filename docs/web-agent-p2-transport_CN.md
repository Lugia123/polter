# Web Agent P2 传输路径设计对比：Native Host / CDP / AppleScript

> **2026-12-08 · #3637 只读设计。** 本文只比较「本地 shim 怎么把请求送进已登录的 Gemini 页面并取回回答」这一条链路，不实现、不改代码/manifest/权限、不启动服务或浏览器、不做 git 写。事实来源分三类并逐条标注：**仓内代码/文档**（给 `文件:行`）、**总管转述的用户实测**（2026-12-08，本文未见原始日志）、**未验**（没有证据，不推测）。
>
> 上游文档：`docs/web-agent-feasibility_CN.md`（条款与 CLI 入口）、`docs/polter-web-gateway-design_CN.md`（主设计）、`docs/web-agent-handover_CN.md`（现状交接）。

## 0. 一句话结论

**P2 先用 C（AppleScript）在 macOS 上打通端到端**：它不改扩展、不加 Chrome 站点权限、能原样复用 P1 的 `page-bridge.js`，是三条里最快拿到「CLI → 本地接口 → 页面 → 回答」真实读数的一条；**跨平台目标定 A（Native Host 转发）**，因为只有 A 能在不抢焦点、不要求退出日常 Chrome 的前提下后台工作；**B（CDP）只作为 A 受阻时的跨平台备选**，它的代价是必须独占启动用户的 Chrome profile 并暴露本机调试端口。

---

## 1. 三条方案共同的、已经成立的前提

| # | 前提 | 依据 |
| --- | --- | --- |
| 1.1 | 页面侧动作已经有一个自包含函数：Quill 写入 → 点发送 → 等回答稳定 2.5 秒 → 取 `model-response message-content` 的 `textContent`；默认 120 秒截止，返回 `{text}` 或 `{error,candidates}` | `plugins/web-agent/chrome-extension/src/page-bridge.js:2`、`:47-107` |
| 1.2 | 该函数被设计成可序列化注入：不 import、不闭包外部变量，只用页面 DOM 与 `globalThis` | 同文件 `:1-2`（注释写明「Serialized into the isolated world」） |
| 1.3 | 现有扩展只有 `nativeMessaging` + `activeTab` + `scripting`，**没有** `host_permissions`、`background`、`content_scripts`；静态审计把这些都列为禁止项 | `plugins/web-agent/chrome-extension/manifest.json:7-11`；`tools/web-agent/tests/static-audit.test.js:106-118` |
| 1.4 | 现有的页面注入只在用户点击扩展后发生：`activeTab` 授予的是「当前这一下点击所选的标签」，不是常驻站点访问 | `manifest.json:8-10`；`page-bridge.js:133-147` |
| 1.5 | Native Host 目前是一问一答、进程即退：只接受 `{"type":"version"}`/`{"type":"status"}`，其它一律静默 rc 1；请求上限 256 字节；协议 1、组件 0.1.0 | `plugins/web-agent/native-host/src/main.zig:6-13`、`:22`、`:29-32`、`:202-240` |
| 1.6 | Native Messaging 的帧是「4 字节本机字节序长度 + UTF-8 JSON」；Chrome 文档给的上限是 host→browser 1 MiB、browser→host 64 MiB（仓内注释引用） | `main.zig:17-26` |
| 1.7 | 扩展唯一的 nativeMessaging 调用点是 `src/probe.js` 的 `sendNativeMessage`，且只允许一处；`connectNative` 被静态审计禁止 | `tools/web-agent/tests/static-audit.test.js:131`、`:151-153` |
| 1.8 | Web Agent 插件目前是 page 插件、默认关闭：`wants.exec` 为空、`wants.network=false`、无 `agent_cli`；`Plugin.Manifest.shape` 由 `exec == null` 决定 page/resident | `plugins/web-agent/plugin.json:6-12`；`plugins/web-agent/settings.json:1`；`src/poltergeist/Plugin.zig:568-570` |
| 1.9 | Polter 的 `wants.network` / `wants.exec` **只是披露，宿主不拦**；真正被执行的是 `events` / `groups` / `calls` | `dev-docs/poltergeist/plugins.md:690`、`:910-916`、`:1308-1309` |
| 1.10 | 插件开关在 `$XDG_CONFIG_HOME/polter/plugins/<key>.json` 的 `enabled`，默认关闭；三个插件工具只给总管（`plugins.md:1107`），`plugin_configure` 拒绝关掉插件（工具说明） | `plugins.md:976-994`、`:1107` |
| 1.11 | Google ToS/robots 对自动化驱动 `/app/` 的结论不因传输方式改变；三条方案都落在同一授权面 | `docs/web-agent-feasibility_CN.md:30-51` |

**共同的产品边界**：CLI 侧只经本地 OpenAI 兼容接口（OpenCode 的 `providers` + 顶层 `model`，Codex 的 `model_providers` + `model_provider`）调用 shim；shim 不向页面转发工具定义、不执行页面返回的指令；Gemini 的限流/验证码/登录失效一律停止并回传错误，不绕过。CLI 入口的可行性见 `docs/web-agent-feasibility_CN.md:91-120`，本文不重复论证。

---

## 2. 方案 A：扩展现有 Native Host 转发

### 2.1 谁连谁

```text
OpenCode/Codex
   │  HTTP (OpenAI 兼容, 127.0.0.1:<shim 端口>)
   ▼
本地 shim（HTTP server + 请求队列）
   │  本机 IPC（shim 监听；host 主动连出）
   ▼
Native Host（Chrome 以 stdio 启动的桥）
   │  Chrome Native Messaging 帧（4 字节长度 + JSON）
   ▼
扩展 background service worker
   │  chrome.scripting.executeScript
   ▼
Gemini 标签页（page-bridge 函数）
```

关键点：**扩展不能接受入站连接**，所以 shim 不能直接敲扩展；可行方向是 shim 先监听一个本机 socket，Chrome 启动 host 后由 host 连出去，host 再通过 stdout 把消息交给 Chrome。这多出一段 IPC，是 A 比 B/C 多出来的主要复杂度。

### 2.2 协议草图

| 段 | 帧格式 | 说明 |
| --- | --- | --- |
| CLI → shim | HTTP/1.1 JSON；OpenCode 用 `POST /v1/chat/completions`，Codex 用 Responses 的 `POST /v1/responses` | shim 必须按 CLI 的 wire 形态回包；页面只能给最终整段文本，所以 shim 只能「先空流、最后一次性给完整文本 + 结束事件」，不能给真实增量 |
| shim ↔ host | 建议复用同一套「4 字节长度 + UTF-8 JSON」；Unix domain socket（mac/Linux）或命名管道（Windows，`\\.\pipe\...`） | shim 监听，host 连出；socket 路径固定或写在受保护的本地配置里，host 启动时读一次 |
| host ↔ Chrome | Chrome Native Messaging 帧 | 现在用 `sendNativeMessage`（一问一进程）；要长连接必须换 `connectNative`（端口），而 `connectNative` 当前被静态审计禁止（1.7） |
| worker ↔ 页面 | `chrome.scripting.executeScript({target:{tabId}, func: runPageBridge, args:[...]})` | 原样复用 P1 函数；页面导航后下一次调用重新注入 |

建议的内部消息（协议 2，草案；不是已实现格式）：

```json
{"type":"hello","protocol":2,"component":"0.2.0","capabilities":["send","capture"]}
{"type":"request","id":"<uuid>","action":"send","text":"<纯文本>","deadline_ms":180000}
{"type":"result","id":"<uuid>","ok":true,"text":"<回答原文>"}
{"type":"result","id":"<uuid>","ok":false,"error":"busy|blocked|wrong-page|not-logged-in|input-failed|no-send|no-answer|timeout|page-changed","candidates":[]}
```

- **超时**：页面侧已有 120 秒截止（`page-bridge.js:2`）；shim 的 HTTP 超时应比它长（建议 150–180 秒），到点先让 worker 取消/丢弃该 `id`，再给 CLI 回 `504`。host 与 worker 都必须按 `id` 丢弃迟到结果，不能把上一轮回答交给下一轮。
- **错误回传**：页面错误码原样上抛（`page-bridge.js:150-164` 已有一张中文错误表）；shim 把它映射成 HTTP 状态 + OpenAI 风格 `{"error":{"message":...,"code":...}}`，原始 Chrome 错误文本不进 CLI。
- **请求上限**：现在 host 只收 256 字节（`main.zig:22`），P2 的 prompt 可能到 32,000 UTF-16 单元，必须显著放大（建议 64 KiB 量级，并在 read 前校验长度，保持现有「先拒长度前缀」的性质）。host→browser 的 1 MiB 上限对纯文本回答够用，但要在代码里继续钉住（`main.zig:24-26` 已有常量）。

### 2.3 安全面

| 新增能力 | 谁执行/谁批准 | 说明 |
| --- | --- | --- |
| 扩展新增 `background.service_worker` + `connectNative` | 用户重载扩展；代码评审 | 静态审计现在明确禁止这两个（1.3、1.7），要改审计而不是绕过它；单加 background 不一定触发权限提示，站点权限（下一行）才会 |
| **站点访问权限**（`host_permissions: ["https://gemini.google.com/*"]`，或 `optional_host_permissions` + 运行时授权） | **用户**在 `chrome://extensions` 重载时看到「读取和更改您在 gemini.google.com 上的所有数据」并确认 | 没有它，后台 worker 触发的 `executeScript` 拿不到 `activeTab` 授予，非用户点击的注入会失败；这是 A 从 P1「零站点权限」跨出的最大一步 |
| 读取活动标签的 URL/标题以找到 Gemini 标签 | 同上（`tabs` 或站点权限；`tabs` 会在安装/重载时显示「读取您的浏览记录」警告） | 只靠 `activeTab` 时，非点击上下文里 `tab.url` 会被隐去 |
| Native Host 新增：读一份本地配置、连一个本机 socket、长驻直到 Chrome 断开 | 用户运行 installer 注册 host manifest；Polter 插件披露 `wants.network: true` | 现在 host 明确「不读环境、不开 socket、不读文件」（`main.zig:10-13`），P2 会破掉这条，必须重写头注释与测试 |
| 插件从 page 变 resident（`exec` + `network`） | 用户开启插件；机制上 `plugin_configure` 可由总管开启，但按本仓「默认关闭、用户决定」的约定不应由 agent 代办 | `plugins.md:690`、`:915-916`：`exec`/`network` **只是披露**，不是宿主强制拦截；真正能拦的是 `enabled` 与 `calls` |

**要写清楚的一句话**：A 的「需要用户批准」不是宿主自动弹窗，而是三处人工动作——Chrome 扩展重载确认新权限、运行 host 注册工具、在 Polter 设置里开启插件。其中**站点权限是 Chrome 强制拦截的**，其余两处靠产品约定与用户自觉。

### 2.4 失败模式与恢复

| 失败 | 表现 | 恢复设计 |
| --- | --- | --- |
| 页面跳转/刷新 | `pagehide`/`navigate` 已由 P1 函数处理，回 `page-changed`（`page-bridge.js:59-68`） | 该请求失败；下一次请求重新注入。不自动重放（可能重复提问） |
| 页面 busy / 限流 / 验证码 | P1 函数回 `busy` / `blocked` | 原样上抛，停止该轮；不自动重试、不绕过 |
| Chrome 重启或扩展重载 | native port 断开，host 进程退出 | worker 以退避重连；shim 侧当前请求回 `502`，并标记「页面不可达」直到 hello 恢复 |
| MV3 service worker 被回收 | port 断开；等待中的请求丢失 | **未验**：一条打开的 native port 能否让 worker 在整个 120 秒等待期间不被回收，随 Chrome 版本变化；设计上必须允许「等待中 port 被断」并按失败处理 |
| shim 崩溃 | host 连不上 socket，退出；Chrome 端口关闭 | worker 退避重连；CLI 得到连接失败；shim 重启后重新 hello |
| 同一标签并发两个请求 | 页面只能有一次生成 | shim 按标签串行化，第二个请求直接回 `409/429`（本地语义），不排队等第一个 |
| 回答超过 1 MiB | host 写帧失败/Chrome 断开 | 在 worker 侧先截断并报 `too-large`，不能静默丢 |

### 2.5 平台覆盖

- Chrome Native Messaging：macOS、Windows、Linux 都支持；注册位置随平台不同（macOS 用户级在 `~/Library/Application Support/Google/Chrome/NativeMessagingHosts/<name>.json`，仓内安装器已按这个路径实现并测试：`tools/web-agent/probe_install.py:179-181`；Windows 走注册表；Linux 在 `~/.config/google-chrome/NativeMessagingHosts/`——后两处本文未在仓内取证）。
- 只覆盖 Chromium 系浏览器；Safari/Firefox 不在内。
- 后台工作、不抢焦点：**可以**（注入不要求标签在前台，前提是有站点权限）。

### 2.6 实现工作量与依赖

- Native Host 从「一问一答」改成「长驻双向桥」：socket 客户端、帧循环、按 `id` 的多路复用/串行化、错误映射、上限校验——中等偏大，且要把现有「绝不读文件/开 socket」的测试全部重写。
- 扩展新增 background worker、连接管理、标签定位、按需注入、权限声明——中等偏大。
- 安装器新增/替换 host manifest（host 名、版本、`allowed_origins`），并在 UI 里说明新权限。
- shim：与前两条方案共用（见 §6 第 4 条）。
- 依赖：无新增第三方运行时；Host 仍是 Zig。

---

## 3. 方案 B：本地 shim + Chrome 远程调试端口（CDP）

### 3.1 谁连谁

```text
OpenCode/Codex
   │  HTTP (OpenAI 兼容, 127.0.0.1:<shim 端口>)
   ▼
本地 shim（HTTP server + CDP 客户端 + Chrome 启动器）
   │  WebSocket（CDP，127.0.0.1:<debug 端口>）
   ▼
Chrome（带 --remote-debugging-port 启动）
   │  浏览器内部
   ▼
Gemini 标签页
```

### 3.2 协议草图

| 段 | 帧格式 | 说明 |
| --- | --- | --- |
| CLI → shim | 同 A | 同 A 的「只能整段回」限制 |
| shim → Chrome | 先 `GET http://127.0.0.1:<port>/json/list` 找页面目标，再连 `webSocketDebuggerUrl`；之后是 CDP 的 `{id,method,params}` / `{id,result|error}` JSON 文本帧 | 常用命令：`Target.getTargets`、`Runtime.enable`、`Runtime.evaluate` |
| 注入 | `Runtime.evaluate({expression, awaitPromise:true, returnByValue:true})` | **这是 B 相对 C 的最大优势**：页面里的 Promise 由 Chrome 直接 await，不需要轮询；P1 的 `runPageBridge` 可以整体作为 expression 求值 |
| 错误 | CDP 的 `{id,error:{code,message}}` 或 `exceptionDetails`；WebSocket close 事件 | shim 归一化成与 A 相同的错误码，再映射 HTTP |

启动建议：`--remote-debugging-port=0`（随机端口）并把实际端口写进 `user-data-dir/DevToolsActivePort`，避免固定 9222 被别的进程占用/探测；是否再加 `--remote-allow-origins` 取决于客户端是否发送 `Origin`（Node 的 `ws` 默认不发，未在本机核）。

### 3.3 安全面

| 新增能力 | 谁执行/谁批准 | 说明 |
| --- | --- | --- |
| 启动/接管 Chrome（`exec`） | 用户先完全退出 Chrome；Polter 插件披露 `wants.exec` | Chrome 的 profile 有单实例锁：**同一个 user-data-dir 已有 Chrome 在跑时，新进程只会把请求转给旧进程，不会启用调试端口**。所以必须退出再以调试参数启动；这不是可选优化 |
| 本机调试端口 | 用户接受；Polter 披露 `wants.network` | **端口没有认证**：同一 OS 用户下的任意进程都能连上来，枚举标签、执行任意 JS、读 cookie（`Network.getCookies`）、导航。只能靠「只绑 127.0.0.1 + 随机端口 + 生命周期短」降低风险，不能消除 |
| 复用日常登录态 | 用户接受「先退出 Chrome」 | 独立 `user-data-dir` 不能复用登录态（任务给定事实）；复用日常 profile 就必须独占启动。Chrome 对「默认 profile + 远程调试」是否存在版本相关的限制（具体起始版本与当前版本行为），**本文未联网取证，落地前必须在目标 Chrome 版本上实测** |
| 不新增 Chrome 扩展权限 | — | B 不改扩展、不改 manifest，这是它相对 A 的唯一权限优势 |

### 3.4 失败模式与恢复

| 失败 | 表现 | 恢复设计 |
| --- | --- | --- |
| Chrome 已在运行 | 调试端口未生效，`/json/list` 连不上 | shim 明确报「请先退出 Chrome 再启动」，不静默杀进程、不接管用户会话 |
| Chrome 崩溃/退出 | WebSocket 关闭，所有等待中的请求失败 | 回 `502`；可选自动重启一次，但必须重新确认页面与登录态，不能假定 |
| 页面导航/标签关闭 | target detached / `Target.targetDestroyed` | 重新 `/json/list` 找 Gemini 页面；找不到就报错 |
| 标签被 Memory Saver 丢弃 | `Runtime.evaluate` 失败或页面重载 | 重新加载页面后重试一次；仍失败则停止 |
| 回答超时 | CDP 命令没有内建超时 | shim 自己计时；到点可尝试 `Runtime.terminateExecution`，再断开该 target；回 `504` |
| busy / 限流 / 验证码 | 页面选择器命中（复用 P1 的 `blocked()`/`busy()`） | 原样上抛，不自动重试、不绕过 |
| 端口被别的进程占用 | `/json/version` 返回陌生浏览器信息 | 校验 `Browser` 字段与启动记录，不匹配就拒绝连接 |

### 3.5 平台覆盖

- Chromium 系在 macOS、Windows、Linux 行为基本一致；Chrome 可执行文件路径按平台探测。
- 不覆盖 Safari/Firefox。
- 后台工作、不抢焦点：**可以**（对后台标签 `Runtime.evaluate` 即可；后台标签节流是否影响 MutationObserver 的及时性，未验，但最终文本仍会在轮询/截止前取到）。
- 不需要扩展、不需要 AppleScript、不需要系统自动化授权。

### 3.6 实现工作量与依赖

- shim + CDP 客户端（可直接用 `ws` 或手写 WebSocket 客户端）+ Chrome 启动/退出管理 + target 选择/重连——中等。
- 不碰扩展与 Polter 插件代码，只改插件披露与启动方式。
- 依赖：Node/Go/Rust 任一（shim 语言未定）；无 Chrome 扩展改动。

---

## 4. 方案 C：本地 shim + AppleScript 驱动（macOS）

### 4.1 谁连谁

```text
OpenCode/Codex
   │  HTTP (OpenAI 兼容, 127.0.0.1:<shim 端口>)
   ▼
本地 shim（HTTP server + AppleScript 驱动 + 轮询）
   │  fork/exec: osascript
   ▼
Google Chrome（用户日常实例，无调试参数）
   │  Apple Event: execute <tab> javascript
   ▼
Gemini 标签页
```

### 4.2 协议草图

| 段 | 帧格式 | 说明 |
| --- | --- | --- |
| CLI → shim | 同 A | 同 A 的「只能整段回」限制 |
| shim → Chrome | `osascript` 子进程；AppleScript 源从 stdin 传入，避免 argv 长度与引号问题；结果走 stdout，错误走 stderr + 退出码 | 每次调用新进程，天然隔离；也天然串行 |
| 注入 | 先把标签设为 active（`set active tab index of window N to i`），再 `execute javascript "<bootstrap>"` | 用户实测：后台标签 focus 不生效，必须先激活标签（总管转述，2026-12-08） |
| 取回 | bootstrap 里保存 `window.__polterBridge = {state:'pending'}` 并调用 `runPageBridge`；shim 每 300–500 ms 执行一次 `JSON.stringify(window.__polterBridge)`，直到 `state==='done'` | **未验**：`execute javascript` 是否 await Promise。按 Chrome 的 AppleScript 语义通常不 await，所以按轮询设计；轮询间隔与总时限由 shim 控制 |
| 超时 | 单次 `osascript` 调用 5–10 秒（只做注入/读取，不等回答）；整体请求由 shim 计时 120–180 秒，到点 kill 子进程并回 `504` | Apple Event 默认超时约 120 秒，可用 `with timeout` 延长；本文未在本机核具体上限 |
| 错误 | 退出码 + stderr 文本（如 `-1728` 找不到对象、`-600` 应用未运行、`-1743` 未授权、JS 异常字符串） | shim 归一化成与 A 相同的错误码；不把 AppleScript 原文透给 CLI |

序列化细节：P1 的 `runPageBridge` 是自包含函数，可直接 `runPageBridge.toString()` 拼进注入源；prompt 用 `JSON.stringify` 转义后再嵌入（AppleScript 字符串里再转义一层，或用 JXA 降低转义层数）。回答可能到 32,000 UTF-16 单元，作为 AppleScript 字符串返回的大小上限**未验**，设计上要允许分块/截断。

### 4.3 安全面

| 新增能力 | 谁执行/谁批准 | 说明 |
| --- | --- | --- |
| macOS 自动化（Apple Events）授权 | **用户**在「系统设置 → 隐私与安全性 → 自动化」里允许 Polter/shim 控制 Google Chrome（TCC 弹窗；被拒时返回 `-1743`） | 这是 OS 强制拦截，agent 不能代点 |
| Chrome「允许 Apple 事件中的 JavaScript」 | **用户**在 Chrome 菜单「视图 → 开发者 → 允许 Apple 事件中的 JavaScript」勾选 | 用户实测已可用（总管转述）；关闭时 `execute javascript` 会失败 |
| 通过 AppleScript 在 Chrome 内执行任意 JS | 同上两处授权 | 能力面与 B 的 CDP 相近（可操作所有标签），但没有本机调试端口；只能经 Apple Event，且 Chrome 必须在运行 |
| 启动 `osascript` 子进程（`exec`）+ 本地 HTTP 端口（`network`） | Polter 插件披露；用户开启插件 | 同 A：`exec`/`network` 只是披露，宿主不拦 |

### 4.4 失败模式与恢复

| 失败 | 表现 | 恢复设计 |
| --- | --- | --- |
| Chrome 未运行 | `osascript` 返回 `-600`/找不到应用 | 回 `502`，提示用户先打开 Chrome；不自动启动 Chrome（避免抢会话） |
| 设置未开/授权被拒 | `-1743` 或执行 JS 报错 | 回固定错误码，附「去哪开」的说明；不重试到天荒地老 |
| 标签不在前台 | 输入/发送按钮不生效（用户实测） | 每次请求先激活目标标签；若用户正在打字/切走，下一轮重新定位 |
| 页面跳转/标签关闭 | 注入时找不到对象或 URL 不匹配 | 按 URL 重新找标签；找不到就失败 |
| 用户切走标签/窗口 | 页面 `visibility` 变化，等待可能变慢或 Promise 被挂起 | 轮询仍按截止时间结束；不假定页面一直活跃 |
| busy / 限流 / 验证码 | 复用 P1 的 `blocked()`/`busy()` | 原样上抛，不自动重试、不绕过 |
| `osascript` 子进程被杀/超时 | shim 的轮询中断 | 清理 `window.__polterBridge`，回 `504`；下一次请求重新开始 |
| 并发两个请求 | AppleScript 串行，第二个会排队/抢标签 | shim 显式串行化并对第二个回 `409/429`，避免把两个问题写进同一个输入框 |

### 4.5 平台覆盖

- **仅 macOS**。Windows 没有 AppleScript；PowerShell/UIA 不能执行页面 JS，Windows 只能走 B（CDP）或 A（Native Host）。Linux 同理没有 Chrome 的 AppleScript 接口。
- 不需要改扩展、不需要 Chrome 调试参数、不需要退出日常 Chrome——这是 C 的启动成本优势。
- **会抢焦点**：每次请求要把 Gemini 标签设为 active；用户正在别的标签工作时会被切走。窗口是否必须置前**未验**，但标签级切换是用户实测的必要条件。对「CLI 主推理」这种每轮都要发生的动作，这是长期使用的硬伤。

### 4.6 实现工作量与依赖

- shim + AppleScript 驱动 + 轮询 + 错误归一化——三条里最小；不需要改扩展、不需要 host 重写、不需要 Chrome 启动管理。
- 依赖：macOS 自带 `osascript`；无第三方库。
- 复用：P1 的 `runPageBridge` 原样使用（只需 `toString()` 注入）。

---

## 5. 对照表

| 维度 | A. Native Host 转发 | B. CDP | C. AppleScript |
| --- | --- | --- | --- |
| 谁连谁 | CLI→shim→host→MV3 worker→标签 | CLI→shim→Chrome 调试端口→标签 | CLI→shim→osascript→Chrome→标签 |
| 扩展改动 | **大**：background worker、`connectNative`、站点权限、标签定位 | 无 | 无 |
| 新增 Chrome 站点权限 | **是**（`host_permissions` 或 optional + 用户授权） | 否 | 否 |
| 需要退出/重启日常 Chrome | 否 | **是**（同一 profile 单实例） | 否 |
| 是否抢用户焦点 | 否 | 否 | **是**（必须先激活标签） |
| 后台可用（用户继续浏览） | 是 | 是（但与日常 Chrome 互斥） | 是，但每次抢标签 |
| 平台 | mac / Windows / Linux（Chromium） | mac / Windows / Linux（Chromium） | **仅 macOS** |
| 能否直接 await 页面 Promise | **未验**（`scripting.executeScript` 是否等待函数返回的 Promise；P1 代码按 await 设计，但真实运行证据仍以 #3634 关单为准） | **是**（`Runtime.evaluate awaitPromise`） | 否（按轮询设计，未验） |
| 新增本机攻击面 | 本机 socket（仅 host 连出） | **调试端口：任意本机进程可执行任意 JS/读 cookie** | Apple Event + TCC（无端口） |
| 主要失败点 | MV3 worker 回收、port 重连、权限被拒 | profile 锁、调试端口被占/被探测、Chrome 版本限制 | 自动化授权、Chrome 开发者开关、焦点被夺、AppleScript 字符串上限 |
| 恢复难度 | 中（worker/host 都要退避重连） | 中（target 重连、Chrome 重启） | 低（每次调用独立进程） |
| 实现量（相对） | 大 | 中 | **小** |
| 与 P1 代码复用 | 复用 `runPageBridge`，但要重写宿主与扩展生命周期 | 复用 `runPageBridge` 作为 expression | **原样复用** `runPageBridge` |
| 主要不可逆成本 | 永久站点权限 + 插件常驻 | 用户必须先退出 Chrome；调试端口暴露 | 仅 mac；长期抢焦点 |

### 5.1 同一批失败在三条方案里的回传位置

| 失败 | A | B | C |
| --- | --- | --- | --- |
| 页面跳转 | P1 函数回 `page-changed` → host → shim → HTTP | `Target` detached/重新 list → shim → HTTP | 注入找不到对象 → shim → HTTP |
| 限流/验证码 | P1 `blocked` | 同左（复用函数） | 同左（复用函数） |
| 浏览器重启 | port 断，worker 退避重连 | WebSocket 断，shim 重连/报 502 | 下次 `osascript` 报 `-600` |
| shim 崩溃 | host 连不上 socket，退出 | Chrome 继续跑（调试端口留着） | Chrome 不受影响 |
| 回答超时 | 120s 页面截止 + shim 180s 上限 | shim 自行计时 + 终止执行 | shim 轮询计时 + kill 子进程 |

---

## 6. 推荐

**先做 C，目标定 A，B 备选。**

1. **C 是最快拿到真实端到端读数、且完全不改扩展权限的路径。** 它直接复用 P1 已交付的页面函数（真实站点读数仍以 #3634 关单为准），把不确定性集中在「AppleScript 轮询 + 焦点切换」这两个可观测点上。用它回答「OpenCode/Codex 能不能通过本地 OpenAI 兼容接口拿到网页回答」这个 P2 的核心问题，不把权限和宿主重写混进第一轮。
2. **C 通过后，把 A 作为跨平台/日常使用的目标。** 理由不是 A 更简单，而是只有 A 能在用户继续正常浏览、不抢焦点、不要求退出 Chrome 的前提下后台工作；这正是一个「CLI 主推理」长期可用所需的性质。A 的代价是永久站点权限与宿主/扩展重写，必须在 C 证明链路成立之后再做，避免为一个还没被证明的需求先扩权限。
3. **B 只在两种情况下启用**：A 被权限或工期卡住，而用户接受「用 Web Agent 时先退出 Chrome」；或者需要 Windows/Linux 且不想改扩展。B 的 CDP `awaitPromise` 在技术上最干净，但「调试端口 = 同用户任意进程可执行任意 JS」这条安全面无法靠代码消除，且与用户日常浏览器互斥。
4. **三条方案共用同一个 shim**：把「页面驱动」抽成一个接口（`send(text) → {text|error}`、`capture() → {text|error}`），A/B/C 只是三个 driver。这样推荐顺序不会锁死实现，换 driver 不改 OpenAI 兼容层与错误映射。

**如果用户明确「第一轮就必须不抢焦点」**，则跳过 C，直接在 mac 上做 B（仍需先退出 Chrome），或直接做 A（需要先批站点权限）。这是一个产品取舍，不是技术优劣。

---

## 7. 未验清单（不推测，落地前逐项取证）

1. **MV3 service worker 生命周期**：一条打开的 `connectNative` port 能否让 worker 在整个 120 秒等待期间不被回收；不同 Chrome 版本行为是否一致。
2. **`chrome.scripting.executeScript` 对 Promise 的处理**：A 依赖「注入一个 async 函数并等它 120 秒后 resolve」；Chrome 是否 await 函数返回的 Promise、还是立即序列化并丢弃，本文未取证。P1 代码按 await 设计，但真实运行证据以 #3634 关单为准；若实际不 await，A 也要改成「注入 + 轮询」。
3. **Chrome「默认 profile + `--remote-debugging-port`」的版本限制**：具体起始版本与当前版本行为本文未联网取证；目标机器上的实际 Chrome 版本必须实测。
4. **`execute javascript` 是否 await Promise**：本文按「不 await、轮询」设计；若某版本会 await，C 可以更简单。
5. **AppleScript 字符串/Tab 结果的大小上限**：32,000 UTF-16 单元的回答能否一次返回；不能的话分块协议要另设计。
6. **C 的窗口前置要求**：把标签设为 active 是否足够，还是必须把 Chrome 窗口置前；用户实测只到「必须先激活标签」。
7. **Native Host 长驻后的 Chrome 行为**：`connectNative` 端口在 Chrome 空闲/睡眠/扩展更新时的断开时机；重连退避参数需要实测。
8. **MV3 后台 worker 里 `tabs.query` 能否拿到标签 URL**：只有 `activeTab` 时非点击上下文大概率拿不到；加站点权限后的行为要实测。
9. **Codex `wire_api=responses` 与 OpenCode chat.completions 的流式要求**：页面只能给整段文本，shim 的「一次性完成事件」是否被两家 CLI 接受；需要在锁定版本上跑一次。
10. **AppleScript 的 TCC 归属**：shim 由 Polter 启动时，自动化授权记在 Polter 还是 shim 进程名下；影响用户在哪一项里勾选。
11. **B 的 profile 复用**：复用日常 profile 时 cookie/登录态是否完整（尤其 Chrome 的 App-Bound Encryption 等版本变化）；独立 profile 是否仍能登录 Gemini（预期不能，但未验）。

---

## 8. 依据

**仓内代码/文档**（本文逐条引用）
- `plugins/web-agent/chrome-extension/src/page-bridge.js`（P1 页面函数、错误码、120s/2.5s）
- `plugins/web-agent/chrome-extension/manifest.json`（权限集合）
- `plugins/web-agent/chrome-extension/src/probe.js`（唯一 nativeMessaging 调用点）
- `plugins/web-agent/native-host/src/main.zig`（协议 1、256 字节上限、1 MiB/64 MiB 注释、一问一答）
- `plugins/web-agent/native-host/host-manifest.template.json`（stdio、`allowed_origins`）
- `plugins/web-agent/plugin.json`、`plugins/web-agent/settings.json`（page 插件、默认关闭、无 exec/network）
- `src/poltergeist/Plugin.zig:568-570`（page/resident 由 `exec` 决定）
- `dev-docs/poltergeist/plugins.md:690`、`:910-916`、`:976-994`、`:1107`、`:1269-1274`（披露 vs 执行、设置文件、插件工具、自检）
- `tools/web-agent/tests/static-audit.test.js:106-118`、`:131`、`:151-153`（禁止 background/host_permissions/connectNative 的现状）
- `tools/web-agent/probe_install.py:179-181`（macOS host 注册路径）
- `docs/web-agent-feasibility_CN.md`、`docs/polter-web-gateway-design_CN.md`、`docs/web-agent-handover_CN.md`（条款、CLI 入口、现状）

**总管转述的既有事实与用户实测（2026-12-08，本文未见原始日志）**
- P1 已交付「用户点击 → 按需 `scripting.executeScript` → Quill 写入 → 点发送 → 读 `model-response message-content`」。
- Native Host 目前只答 `{"type":"status"}`，其它类型 rc 1。
- AppleScript `execute <tab> javascript` 可用；需开「允许 Apple 事件中的 JavaScript」；后台标签 focus 不生效，必须先激活标签。
- 扩展权限仍是 `nativeMessaging` + `activeTab` + `scripting`，无 `host_permissions`。

**本文未做的事**：没有打开 Chrome、没有运行 CLI、没有发真实请求、没有启动任何服务、没有改代码/manifest/权限、没有做 git 写。

---

## 9. 需要用户批准的条目（单列）

> 以下每一项都是**用户本人的动作或明确同意**；按 #3610 的环境约束，agent 不代点浏览器、不代登录、不代开系统授权。

| # | 批准项 | 适用方案 | 具体在哪里做 | 不批的后果 |
| --- | --- | --- | --- | --- |
| 1 | 选定 P2 传输路线（C 先行 / 直接 A / 直接 B） | 全部 | 本任务/群内拍板 | 无法进入实现 |
| 2 | 接受「Gemini Web 自动化」的条款风险（本地个人测试） | 全部 | 已在 #3610 定调；此处只需确认延续 | 三条都不成立 |
| 3 | Chrome 扩展新增站点访问权限（`https://gemini.google.com/*`） | A | `chrome://extensions` 重载扩展时确认 | A 无法在非点击上下文注入 |
| 4 | 注册/更新 Native Host manifest（新的 host 名与版本） | A | 运行 `tools/web-agent/probe_install.py install --confirm`（或 P4 安装器） | 扩展连不到 host |
| 5 | 让 Web Agent 插件从 page 变 resident，并披露 `exec`/`network` | A/B/C（若 shim 由插件托管） | Polter 插件设置里开启；代码评审确认披露按最大能力写 | shim 不会被 Polter 自动拉起，只能手工启动 |
| 6 | 允许 shim 启动/接管 Chrome，并**先完全退出 Chrome** | B | 用户手动退出；shim 启动带调试参数的 Chrome | B 无法连接 |
| 7 | 接受本机调试端口的存在（同用户任意进程可连） | B | 知情同意；建议随机端口 + 仅回环 + 用完即退 | B 的安全面不成立 |
| 8 | macOS 自动化授权：允许控制 Google Chrome | C | 系统设置 → 隐私与安全性 → 自动化 | C 的 `osascript` 被拒（`-1743`） |
| 9 | Chrome「允许 Apple 事件中的 JavaScript」 | C | Chrome 菜单 → 视图 → 开发者 | C 无法执行页面 JS |
| 10 | 接受 C 每次请求把 Gemini 标签切为活动标签（焦点被夺） | C | 知情同意 | 长期使用体验不可接受，应改 A/B |
| 11 | 真实站点验收由用户本人在普通 Chrome、自己的账号里完成 | 全部 | 按 #3610 环境约束 | 开发席不能替代真机验收 |

**关于 Polter 规则的澄清**：`plugins.md` 写明 `wants.exec`/`wants.network` **只是披露、宿主不拦**（`:690`、`:915-916`）；真正被执行的是 `events`/`groups`/`calls`，插件的 `enabled` 默认关闭（`:976-994`）。所以第 5 项不是「宿主会弹一个批准框」，而是「用户读披露后自己开启」。机制上 `plugin_configure` 是总管工具（`:1107`），但按本仓约定不应由 agent 代替用户做扩权决定。
