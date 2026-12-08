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
请求会切换 Chrome 的窗口和标签页；只取最后一条 user 文本，沿用当前
网页会话，不传历史、system 角色或工具，也不支持流式输出（stream:true
返回错误）。请求 JSON 上限 64 KiB。第二条并发请求直接 429（busy），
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

这是非流式文本接口；若客户端强制 stream:true（或依赖工具调用），
该客户端尚不能直接使用此 shim，需先支持非流式调用。

## 验证

```sh
node --test tools/web-agent/shim/test/*.test.js
```

离线测试用假驱动，不启动 Chrome、不发消息。真实 Chrome 自动化权限、
标签激活、Promise 轮询和回答文本回收必须由真机测试确认。
