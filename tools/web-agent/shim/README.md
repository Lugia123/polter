# Gemini Web 本地 OpenAI shim (macOS)

需要 Node.js 22+、正在运行的 Google Chrome，以及已登录的官方 Gemini
对话标签页。用户须自行授权 macOS 自动化，并在 Chrome「视图 → 开发者 →
允许 Apple 事件中的 JavaScript」开启对应选项。不需要扩展或第三方依赖。

从仓根运行：

```sh
node tools/web-agent/shim/server.js
# 自定义端口：PORT=8732 node tools/web-agent/shim/server.js
curl http://127.0.0.1:8731/v1/models
curl http://127.0.0.1:8731/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model":"gemini-web","messages":[{"role":"user","content":"请回复你好"}],"stream":false}'
```

只监听 127.0.0.1；没有 API key 校验，仅供可信本地进程使用。
拒绝来自浏览器的 Origin / Sec-Fetch-Site 请求。不要将端口代理到外网。
请求会切换 Chrome 的窗口和标签页。请求 JSON 上限 4 MiB，超限返回 413。
全局只允许一个在途请求，等待队列深度为 0：第二条并发请求直接 429（busy），
而非排队，以免过期的请求随后悄悄写进同一输入框。
页面错误保留在 error.code；timeout 返回 504，blocked/busy 返回 429，
其他驱动错误不自动重试。页面桥默认等待 120 秒；驱动总时限 150 秒。

## OpenCode

在 OpenCode 自定义 provider 配置中使用 OpenAI 兼容适配器
(baseURL 必须带 /v1)，模型为 gemini-web，例如：

```json
{
  "provider": {
    "gemini-web-local": {
      "npm": "@ai-sdk/openai-compatible",
      "name": "Gemini Web (local)",
      "options": { "baseURL": "http://127.0.0.1:8731/v1", "apiKey": "local" },
      "models": { "gemini-web": { "name": "Gemini Web" } }
    }
  },
  "model": "gemini-web-local/gemini-web"
}
```

支持非流式 JSON 和 OpenAI SSE（stream:true）。页面只返回整段回答，
因此 SSE 在回答完成后一次性发送正文，不模拟逐 token 输出；驱动失败时
仍返回原来的 HTTP 状态及 JSON 错误。

## Codex 0.174.0（单次启动）

使用同一个 shim 进程和同一浏览器驱动。Codex 采用
`POST /v1/responses` 的 HTTP SSE，不是 chat/completions。
在一个新的空目录中启动；只用合成的纯文本任务，不要输入仓库、凭据或
其它私人数据。以下覆盖只作用于这次 CLI 进程，无需修改
`~/.codex/config.toml` 或 Polter 全局启动配置：

```sh
codex -c 'model_provider="gemini-web-local"' \
  -c 'model="gemini-web"' \
  -c 'model_providers.gemini-web-local.name="Gemini Web"' \
  -c 'model_providers.gemini-web-local.base_url="http://127.0.0.1:8731/v1"' \
  -c 'model_providers.gemini-web-local.wire_api="responses"'
```

在 Polter 中，从空目录的独立终端运行同一条启动命令，随后发送合成任务，
例如「仅回复 SYNTHETIC-OK」。真实派单测试要分别核对终端回答与任务面板
回执；shim 只负责模型文本，不代表工具已执行或任务已回执。

仅接受 `stream:true` 和 input 数组末条普通 user 的单个
`input_text`；不拼接历史、system、developer、instructions、工具定义或
工具结果。拒绝环境/AGENTS 等已知生成上下文标记、混合内容、非文本、
工具输出续轮或空输入，不回退发送旧问题。无法从纯文本协议证明用户正文
来源，仍须只使用合成任务。保留 8192 UTF-16 单元上限，不截断。
每次回答仅返回文本 assistant message 的 `response.output_item.done`
和带唯一 response id 的 `response.completed`，不会返回任何工具调用，
即便回答本身含有类似工具调用的字符串。页面错误仍先以 HTTP JSON 返回。

Responses 以真实 CLI 的 UUID `thread-id` 为主，缺失时用 `session-id`；
缺失/非法身份返回 400 `missing-session-identity`。不使用随请求变化的
`x-client-request-id`、提示词或 prompt_cache_key 作会话键。相同问题来自
不同 CLI 会话仍分配不同标签；与 chat/completions 键空间分离，共享下面
所述的 8 项 LRU、全局锁和所有权校验。重新启动 shim 后映射清空。

## 已知限制

对于 chat/completions，将 messages 合并为一段文本送入当前 Gemini 网页会话，固定模板如下：

```text
[系统]
<所有 system 文本按原顺序，每条以换行分隔>
[历史]
[用户] <较早 user 文本>
[助手] <较早 assistant 文本>
[当前问题]
<最后一条 user 文本>
```

没有 system 或历史时省略对应段落。历史只包含最后一条 user 之前的
非空 user/assistant 字符串；忽略工具及其他角色，暂不支持多模态内容。
合并后的上限为 8192 个 UTF-16 代码单元（JavaScript string.length，含标签
和换行），按以下优先级取舍：

1. 最后一条 user 永不截断；仅其正文自身超过 8192 时返回 400
   `prompt-too-large`。如果正文可放入但加上 `[当前问题]` 标签会超限，
   则仅发送正文，省略标签。
2. system 段落（含标签和换行）总长不超过 2000，且能与当前问题共同
   放入总预算时才保留；否则整段丢弃。真实编码 agent CLI 的长 system
   指令对纯文本页面无意义，会挤占历史空间。丢弃时 stderr 记录单元数。
3. 剩余空间用于历史，从最早的条目整条丢弃，保留能放下的最新连续历史。
   发生丢弃时 stderr 记录丢弃条数。两种日志均不记录正文。

## 会话隔离

对于 chat/completions，会话键是请求 messages 的第一条 user 字符串（必须非空）的 SHA-256 哈希
（同一 CLI 会话必须保留第一条 user 正文不变）。每个新键在当前 Gemini
账号创建独占 Chrome 标签页（`/app` 或 `/u/<n>/app`），不在原有标签上
新建或发送。等待该新 ID 的页面到达根路径、输入框可交互，并检查既有用户/
回答节点均为零；注入发送前再次验证。记录新标签的 window/tab ID、
对话 URL 及私有文档所有权标记。后续同键只在此标签发送；若该标签被关闭、
移动、重新加载或跳转其他对话，返回 502 `tab-lost`，绝不改用其它标签。
新建失败、页面非空或不能确认新对话，返回 502 `new-conversation-failed`。

会话池最多 8 项，采用 LRU 淘汰，淘汰时关闭该 shim 自己创建且仍能通过
ID、URL 和所有权标记确认的标签，不删除 Gemini 网页历史。创建前记录
全部已有标签 ID，绝不将原有标签纳入关闭集合；身份无法验证则不关闭。
新建失败、身份验证失败或重启后失去所有权的标签可能留在 Chrome 中，
可由用户手动关闭。Gemini 侧留下多个对话和独占标签是预期行为。
重启服务会忘记所有映射；chat/completions 的不同 CLI 会话若首条 user 文本完全相同会共用 key，
因此不要用相同首句区分需要独立的会话。并发仍全局串行，等待队列深度为 0，
第二条直接 429。

不支持工具调用，也不支持真正逐 token 的流式生成。

## 多 Chrome 实例诊断

若 AppleScript 枚举不到 Gemini 标签，而本机同时存在多个 Chrome 主进程，
会返回 503 `wrong-browser-instance`（而非 `no-tab`）。例如日常 Chrome 与
Chrome DevTools MCP 的独立 `--user-data-dir` 实例并存时，
`tell application "Google Chrome"` 可能绑定到只有空白标签的实例。
可用 `pgrep -af "chrome-profile"` 确认是否仍有独立自动化实例在运行；
手动关闭多余实例、保留有 Gemini 标签的 Chrome 后重试。shim 只做进程
计数，不会自动关闭或终止任何实例。

## 验证

```sh
node --test tools/web-agent/shim/test/*.test.js
```

离线测试用假驱动，不启动 Chrome、不发消息。真实 Chrome 自动化权限、
标签激活、Promise 轮询和回答文本回收必须由真机测试确认。

### Deterministic public Git excerpts (WEB-REVIEW)

Start the shim in the worker repository (including a subdirectory), with
`PORT=0 node /path/to/shim/server.js` to allocate a loopback port. Its single
startup line is `Gemini shim: http://127.0.0.1:<actual-port>/v1`. The default
fixed port (8731) and explicit fixed ports are unchanged.

A current user message can opt in with an exact first line and one or more
explicit `READ` lines, followed by a blank line and the question:

```text
WEB-REVIEW 3190b78a21f79b9c47672bdd96e0cac7a3b093b0
READ 1-4 tools/web-agent/shim/server.js
READ 1-8 README.md

Compare these excerpts.
```

The commit must be an actual 40-character lowercase commit ID reachable from
local `refs/remotes/origin/main`. This is a locally trusted shareable baseline,
not proof that an arbitrary repository or its remote is public. Configure the
persistent launcher only for the user-approved Polter repository. No remote fetch, checkout, working-tree
fallback, or model-controlled shell is used. Paths are exact repository-relative
paths, with no absolute paths, dot components, backslashes or pathspec syntax.
Only regular UTF-8 text blobs (no NUL), up to 256 KiB each, are accepted. There
are at most 12 reads of at most 160 lines each; ranges are inclusive, 1-based,
and must exist in full. Missing, non-regular, non-text, oversized, and out-of-range
files are labeled rather than guessed. The entire expanded prompt must fit the
existing 8192 UTF-16-unit limit; otherwise it is rejected rather than truncated.
Ordinary text requests are unchanged. A review request uses only its current
question and specified excerpts, not prior chat history from the request.

Server stderr includes `[gemini-shim] read ` followed by one JSON record per
attempted range: commit, path, start, end, status, and excerpt byte count (including
line labels). It never logs file contents or questions. This is deterministic
file retrieval, not a tool accessible to Gemini. The persistent launcher's
`shim.log` captures stderr and is the audit location.

For the formal launcher, set `POLTER_WEB_REVIEW_REPO` to the absolute path
of the user-approved Polter main repository. Before any review file lookup,
this compares the real paths of both repositories' absolute Git common
directories (`git rev-parse --path-format=absolute --git-common-dir`), allowing
linked worktrees of that same repository but rejecting other repositories with
`review-repo-mismatch`. An invalid or inaccessible configured repository also
fails closed. When unset, the local worker repository baseline behavior above
is retained for standalone use and tests. Plain-text questions do not perform
this check.
