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

## 已知限制

将 messages 合并为一段文本送入当前 Gemini 网页会话，固定模板如下：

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

会话键是请求 messages 的第一条 user 字符串（必须非空）的 SHA-256 哈希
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
重启服务会忘记所有映射；不同 CLI 会话若首条 user 文本完全相同会共用 key，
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
