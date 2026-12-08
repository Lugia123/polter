# Web Agent 可行性确认：Gemini Web、三家 CLI 与 Polter 接入点

> **2026-12-08 · #3631 只读调研。** 本文只依据公开文档与官方页面取证，不登录任何账号、不打开或操作 Chrome、不运行 CLI、不发真实请求、不改产品代码、不做 git 写。所有外部页面查阅日期均为 **2026-12-08**；条款是文档文面结论，不是法律意见，也不构成 Google 或任何 CLI 厂商的授权。

## 0. 四态定义与结论速览

> **项目决定（2026-12-08，用户）**：本项目为本机自用测试，条款结论不作为限制条件。本文保留为**事实记录与出处清单**，不再作为停止推进的依据；工程上仍不主动破解验证码或伪造指纹。


| 四态 | 本文中的含义 |
| --- | --- |
| **已文档支持** | 官方文档明确记载该能力/做法，按文档使用即可成立；仍可能另有账号、额度或版本前提，另行注明。 |
| **需申请授权** | 官方文档存在该路径，但需要申请、开通、付费、IAM 角色或书面许可后才能使用。 |
| **明确不支持** | 官方文档或条款文面明确排除、禁止，或明确说明不保证支持。 |
| **未知** | 没有找到可引用的官方出处。**不把推测、第三方文章、历史 PoC 或「技术上能做」当作结论。** |

**一句话结论：** Gemini Web 的自动化问答不在 Google 条款文面之内，私有网页接口也没有官方授权；官方 Gemini API / Vertex 是另一条授权面，不能替代「网页会话」。三家 CLI 里，Codex 与 OpenCode 有官方文档化的「外部模型作主模型」入口，但都**没有**文档化的「无工具、纯文本」模式；Claude Code 明确不支持经网关接非 Claude 模型。Polter 侧不需要改核心角色机制：模型入口留在既有 CLI/角色配置，插件只做纯文本人工交接；若要让插件自动驱动 CLI，则必须新增 `exec` 并成为 resident 插件，这需要用户另行批准。

| 四态 | 条数 |
| --- | ---: |
| 已文档支持 | 26 |
| 明确不支持 | 13 |
| 需申请授权 | 3 |
| 未知 | 9 |
| **合计** | **51** |

---

## 1. Gemini Web

### 1.1 条款面：自动化驱动已登录网页

Google 服务条款（页面显示版本生效日 **2026-07-30**，国家版本为 Singapore；其他国家的版本措辞可能不同）在「Don't abuse our services」下写明：不得 **"using automated means to access content from any of our services in violation of the machine-readable instructions"**，并举 robots.txt 的 **"that disallow crawling, training, or other activities"** 为例；同节还禁止 **"bypassing our systems or protective measures"** 与 **"reverse engineering our services or underlying technology"**。

`https://gemini.google.com/robots.txt` 当前内容是：

```text
User-agent: *
Allow: /app/download
Disallow: /app/
Disallow: /chat/
```

也就是说，Gemini Web 的聊天页与 app 路径本身就被 robots.txt 标为 Disallow。把这两条连起来读：**用已登录普通 Chrome 会话自动驱动 `/chat/` 或 `/app/` 做问答，与 ToS 的自动化访问条款冲突。** 这是文面推断，不是法院判决；但已经足以把「自动化」这一列记为不在条款内。

| # | 结论 | 四态 | 出处 | 查阅日期 |
| --- | --- | --- | --- | --- |
| 1.1 | Google 通用 ToS 禁止「违反机器可读指令的自动化访问」、绕过保护措施与反向工程 | 明确不支持（针对自动化接入） | <https://policies.google.com/terms> | 2026-12-08 |
| 1.2 | `gemini.google.com/robots.txt` 对 `/app/`、`/chat/` 均为 Disallow，自动化问答页与它直接冲突 | 明确不支持 | <https://gemini.google.com/robots.txt> | 2026-12-08 |
| 1.3 | 绕过验证码、限流、登录保护或风控属于「bypassing our systems or protective measures」；Generative AI 附加政策也禁止「Circumvention of abuse protections or safety filters」 | 明确不支持 | <https://policies.google.com/terms>；<https://policies.google.com/terms/generative-ai/use-policy>（页面标注 Last Modified 2024-12-17，2027-01-05 更新） | 2026-12-08 |
| 1.4 | 用网页生成内容去训练/开发其他模型被 ToS 禁止（"using AI-generated content from our services to develop machine learning models or related AI technology"） | 明确不支持 | <https://policies.google.com/terms> | 2026-12-08 |
| 1.5 | 反向工程网页内部私有接口：ToS 禁止反向工程；Gemini API 附加条款也写明 "You also may not attempt to reverse engineer, extract or replicate any component of the Services" | 明确不支持（作为获授权接入） | <https://policies.google.com/terms>；<https://aistudio.google.com/docs/terms> | 2026-12-08 |
| 1.6 | 复制、共享或复用登录 Cookie/会话令牌去调非官方端点：没有官方文档，且落在自动化访问与绕过保护措施之下 | 明确不支持（作为获授权接入） | 同 1.1–1.5 | 2026-12-08 |
| 1.7 | 消费者 Gemini 网页会话是否存在官方「网页 API」或文档化端点 | 未知（官方 Gemini API/AI Studio 文档中没有以消费者网页会话为后端的接口） | <https://aistudio.google.com/docs> | 2026-12-08 |

### 1.2 技术接入面

| # | 接入面 | 官方支持/授权 | 四态 | 说明与出处 | 查阅日期 |
| --- | --- | --- | --- | --- | --- |
| 1.8 | 页面 DOM 自动化（扩展 content script、CDP、Playwright/Puppeteer 驱动已登录页） | 没有针对 Gemini Web 的官方自动化接口或授权；通用 ToS 自动化条款适用 | 明确不支持 | Chrome 扩展本身有 `activeTab`/`scripting` 官方文档，但那是扩展能力，不是 Google 对 Gemini Web 自动化的许可。<https://developer.chrome.com/docs/extensions/develop/concepts/activeTab> | 2026-12-08 |
| 1.9 | 私有网页接口（页面内部 RPC / `batchexecute` 一类） | 无公开官方文档；ToS 禁止反向工程与自动化访问 | 明确不支持（作为获授权接入） | 不能用历史 PoC 代替出处；见 1.5；协议与当前可用性见 §5 | 2026-12-08 |
| 1.10 | 用户亲自在普通 Chrome 里逐轮复制/粘贴、提交、回贴（不自动化） | 正常使用官方网页；现有扩展的 `activeTab` + 用户主动点击标记有 Chrome 文档依据 | 已文档支持（机制层面；服务商授权仍按 ToS，且内容由用户负责） | 现有 manifest：`plugins/web-agent/chrome-extension/manifest.json`；Chrome 扩展文档同上 | 2026-12-08 |
| 1.11 | 扩展自动读取/轮询网页回答并回传 | 当前扩展只有 `nativeMessaging`、`activeTab`、`scripting`，没有 host permissions、content script 或后台站点访问；自动轮询没有官方依据 | 明确不支持（当前产品边界）；若扩权则同时触发 1.1–1.6 | `plugins/web-agent/chrome-extension/manifest.json`；<https://developer.chrome.com/docs/extensions/develop/concepts/native-messaging> | 2026-12-08 |

### 1.3 官方接口与「网页会话」的差别

| # | 结论 | 四态 | 出处 | 查阅日期 |
| --- | --- | --- | --- | --- |
| 1.12 | Gemini API 是官方程序化接口：用 AI Studio 的 API key，请求头示例为 `x-goog-api-key: $GEMINI_API_KEY`；官方页面称 "The Interactions API has become our default interface as of June 2026" | 已文档支持（作为独立官方接口） | <https://aistudio.google.com/docs>；<https://aistudio.google.com/docs/terms> | 2026-12-08 |
| 1.13 | Gemini API 与消费者 Gemini 网页是不同授权面：API 附加条款覆盖 Gemini API / AI Studio，并写明这些服务 "not for consumer use"；条款要求同时接受 Google APIs ToS 与 Gemini API Additional Terms | 已文档支持（两者是不同服务） | <https://aistudio.google.com/docs/terms>（生效日 2026-03-23） | 2026-12-08 |
| 1.14 | 用 Gemini API 替代「用已登录网页会话做问答」这一目标 | 明确不支持（API 不是网页会话的后端，官方也没有把它描述成网页入口） | 同上；<https://aistudio.google.com/docs> | 2026-12-08 |
| 1.15 | Vertex AI 上的 Gemini：需要 Google Cloud 项目与 IAM 授权；预定义角色包括 `roles/aiplatform.admin`、`roles/aiplatform.user`，prompt 请求需要 `aiplatform.endpoints.predict` 权限 | 需申请授权 | <https://docs.cloud.google.com/vertex-ai/generative-ai/docs/access-control> | 2026-12-08 |
| 1.16 | API 数据面：未付费层输入/输出可能被用于改进产品，官方明确写 "Do not submit sensitive, confidential, or personal information to the Unpaid Services"；付费层不用于改进产品，但仍有滥用/安全/法律目的的有限日志 | 已文档支持（条款文面） | <https://aistudio.google.com/docs/terms> | 2026-12-08 |
| 1.17 | 地区限制：API 只能在可用区域访问；EEA、瑞士、英国仅可用付费服务 | 需申请授权（按地区和计费） | <https://aistudio.google.com/docs/terms> | 2026-12-08 |

### 1.4 明确违规的做法（汇总）

1. 用脚本/扩展/CDP 自动驱动已登录的 `gemini.google.com/chat/` 或 `/app/` 发送问题、抓取回答（1.1–1.2）。
2. 绕过验证码、限流、登录保护、地区限制或风控（1.3）。
3. 反向工程并直接调用页面内部私有接口，或复用登录 Cookie/令牌调这些接口（1.5–1.6、1.9）。
4. 把网页回答用于训练或开发其他模型（1.4）。
5. 把 Gemini API 的 key/授权当作「网页会话」的授权，或用 API 调用冒充网页使用（1.13–1.14）。

> 说明：1.7、1.9 的技术可行性（「能不能跑通」）不在本文确认范围；本文只确认「有没有官方授权」。历史合成 PoC 不能填补这一格。

---

## 2. CLI 侧：Codex、Claude Code、OpenCode

### 2.1 Codex

| # | 结论 | 四态 | 出处 | 查阅日期 |
| --- | --- | --- | --- | --- |
| 2.1 | Codex 官方支持自定义 model provider：`[model_providers.<id>]` 下有 `base_url`、`wire_api`、`env_key`、`http_headers` 等；用顶层 `model_provider` 选择 | 已文档支持 | <https://learn.chatgpt.com/docs/config-file/config-reference>（由 developers.openai.com/codex/config-reference 重定向） | 2026-12-08 |
| 2.2 | `model_provider` 可以把自定义 provider 设为唯一主模型（"Provider id from `model_providers`"） | 已文档支持 | 同上 | 2026-12-08 |
| 2.3 | `wire_api` 的官方配置参考只列 `responses`："`responses` is the only supported value, and it is the default when omitted." | 已文档支持（仅 Responses） | 同上 | 2026-12-08 |
| 2.4 | Codex 是否官方支持 Chat Completions 作为 `wire_api`：配置参考说只支持 responses；另一页又提到 "Chat Completions providers will ignore the setting"（指 `model_verbosity`），两份文档有张力 | 未知 | <https://learn.chatgpt.com/docs/config-file/config-advanced> | 2026-12-08 |
| 2.5 | `codex exec` 是官方非交互入口：可从脚本/CI 调用，省略 prompt 时从 stdin 读，`codex exec -` 强制 stdin | 已文档支持 | <https://learn.chatgpt.com/docs/non-interactive-mode> | 2026-12-08 |
| 2.6 | `codex exec` 默认跑在只读沙箱："By default, `codex exec` runs in a read-only sandbox."；只读模式的定义是 "The agent can inspect files, but it can't edit files or run commands without approval." | 已文档支持 | <https://learn.chatgpt.com/docs/non-interactive-mode>；<https://learn.chatgpt.com/docs/sandboxing> | 2026-12-08 |
| 2.7 | `codex exec` 是带工具的多步 agent loop，不是一次性纯文本补全：文档列出 agent messages、reasoning、command executions、file changes、MCP tool calls、web searches 等 item | 已文档支持 | <https://learn.chatgpt.com/docs/non-interactive-mode> | 2026-12-08 |
| 2.8 | Codex 是否有官方「无工具、纯文本请求」模式：文档没有这个选项；只读沙箱仍允许读文件并在审批后跑命令，不等于无工具 | 未知 | 同 2.5–2.7 | 2026-12-08 |
| 2.9 | Codex 可用 `--oss` 指向本地开源 provider（Ollama、LM Studio），并有内置 `ollama`/`lmstudio` provider id | 已文档支持 | <https://learn.chatgpt.com/docs/config-file/config-advanced> | 2026-12-08 |
| 2.10 | `model_provider`/`model_providers` 是机器级配置：项目内 `.codex/config.toml` 不能覆盖，Codex 会忽略项目配置里的这些键 | 已文档支持 | <https://learn.chatgpt.com/docs/config-file/config-reference> | 2026-12-08 |

### 2.2 Claude Code

| # | 结论 | 四态 | 出处 | 查阅日期 |
| --- | --- | --- | --- | --- |
| 2.11 | `claude -p` / `--print` 是官方非交互入口；`--output-format` 支持 `text`、`json`、`stream-json` | 已文档支持 | <https://code.claude.com/docs/en/headless>；<https://code.claude.com/docs/en/cli-reference> | 2026-12-08 |
| 2.12 | `--tools ""` 可禁用全部内置工具；`--disallowedTools "mcp__*"` 可拒绝 MCP 工具 | 已文档支持 | <https://code.claude.com/docs/en/cli-reference>（`--tools` 行） | 2026-12-08 |
| 2.13 | Claude Code 经网关接非 Claude 模型作主推理：官方明确 "doesn't support routing Claude Code to non-Claude models through any gateway"；也不背书第三方网关 | 明确不支持 | <https://code.claude.com/docs/en/llm-gateway> | 2026-12-08 |
| 2.14 | 用 Claude 自己的模型做「无工具」推理：`-p` + `--tools ""` 有文档 | 已文档支持（无工具） | <https://code.claude.com/docs/en/headless>；<https://code.claude.com/docs/en/cli-reference> | 2026-12-08 |

### 2.3 OpenCode

| # | 结论 | 四态 | 出处 | 查阅日期 |
| --- | --- | --- | --- | --- |
| 2.15 | OpenCode 官方支持自定义 provider：`providers.<id>` 下用 `package`（如 `@opencode/ai/providers/openai-compatible`）、`settings.baseURL`、`models`，并支持 OpenAI 兼容端点 | 已文档支持 | <https://opencode.ai/docs/providers/> | 2026-12-08 |
| 2.16 | 自定义 provider 可作主模型：顶层 `model` 用 `provider/model` 格式选择，例如 `"model": "acme/qwen3-coder"`；文档示例也直接演示 `"model": "company/coder"` | 已文档支持 | <https://opencode.ai/docs/config/>；<https://opencode.ai/docs/providers/> | 2026-12-08 |
| 2.17 | `opencode run` 是官方非交互入口："Use `opencode run` to submit a prompt without opening the interactive interface."，面向脚本/CI | 已文档支持 | <https://opencode.ai/docs/cli/> | 2026-12-08 |
| 2.18 | 官方 permissions 可用 `"effect": "deny"` 拒绝 `edit`、`shell`、`webfetch` 等操作；任一 deny 即拒绝该操作 | 已文档支持 | <https://opencode.ai/docs/permissions/> | 2026-12-08 |
| 2.19 | OpenCode 是否有官方「只读模式」：文档没有这个模式；`plan` agent 只是「denies edits except files under `~/.opencode/plan`」，文档没有把它叫只读 | 明确不支持（没有官方只读模式） | <https://opencode.ai/docs/permissions/> | 2026-12-08 |
| 2.20 | 拒绝 shell/edit/webfetch 后，模型请求本身是否不再携带任何工具定义、是否仍会启动后台 provider/MCP/plugin 连接 | 未知 | 同 2.18；需按锁定版本 schema 与真实请求核对 | 2026-12-08 |

### 2.4 未文档化或不受支持的做法（三 CLI 共同）

| # | 做法 | 四态 | 依据 | 查阅日期 |
| --- | --- | --- | --- | --- |
| 2.21 | 在中间代理里伪造模型名/协议，让 Claude Code 实际走 Gemini 或其他非 Claude 模型 | 明确不支持 | Claude Code 官方网关页明确说不支持把 Claude Code 路由到非 Claude 模型（2.13） | 2026-12-08 |
| 2.22 | 把 Codex 的 `wire_api` 配成文档没有列出的格式，或假定任意 Chat Completions 服务都能直接用 | 未知（文档不一致，见 2.4） | 配置参考只列 responses；advanced 页提到 Chat Completions providers | 2026-12-08 |
| 2.23 | 把「拒绝工具」当成「模型请求里没有工具 schema/没有后台连接」 | 未知 | 三家文档都只说拒绝/沙箱，没有承诺请求面完全无工具；需按版本实测 | 2026-12-08 |
| 2.24 | Claude Code 在 `--tools ""` 后的请求是否只含纯文本、是否仍带系统提示/客户端上下文/其他默认内容 | 未知 | `--tools` 只描述工具面；官方文档没有承诺请求正文只有用户文本 | 2026-12-08 |

> 关键区分：**「CLI 能接外部模型」与「CLI 能只发纯文本、不给工具」是两件事。** Codex/OpenCode 的第一件事有官方文档；第二件事三家都没有文档化的保证，不能由第一件事推出来。

---

## 3. Polter 侧：插件提供模型的接入点

### 3.1 既有机制能承接什么

Polter 的角色机制本身已经带模型选择：角色里可以写 `"model": "sonnet"`（`dev-docs/poltergeist/roles.md:310`），角色的 CLI 条目也带 `clis.<cli>.model`、`.args`（`dev-docs/poltergeist/roles.md:1079`）。插件清单里的 `exec`、`network` **只是披露**，真正被执行的是 `events`、`groups`、`calls`（`dev-docs/poltergeist/plugins.md:690`）。没有 `exec` 的插件是 page 插件，不会常驻（`src/poltergeist/Plugin.zig:569`：`return if (self.exec == null) .page else .resident;`）。插件还可以用 `agent_cli` 段声明「我管理一个 agent CLI」，此时**插件的 `key` 就是该 CLI 在 `personas.json` 里的 key**（`dev-docs/poltergeist/plugins.md` 的 `agent_cli` 行）。

当前 `plugins/web-agent/plugin.json` 的 `wants.exec` 为空、`wants.network` 为 false，没有 `agent_cli`；扩展 manifest 只有 `nativeMessaging`、`activeTab`、`scripting`。也就是说：**现有 Web Agent 插件不是一个模型入口，也不具备自动启动 CLI 的能力。**

| # | 结论 | 四态 | 出处 | 查阅日期 |
| --- | --- | --- | --- | --- |
| 3.1 | 不改核心角色机制时，模型的入口仍在既有 CLI/角色：角色可写 `model` 与 `clis.<cli>.model/args` | 已文档支持（仓内文档） | `dev-docs/poltergeist/roles.md:310`、`:1079` | 2026-12-08 |
| 3.2 | 插件的 `exec`/`network` 只是披露，`calls`/`events` 才被执行；没有 `exec` 的插件是 page 插件、不常驻 | 已文档支持（仓内文档 + 代码） | `dev-docs/poltergeist/plugins.md:690`；`src/poltergeist/Plugin.zig:569` | 2026-12-08 |
| 3.3 | 当前 Web Agent 插件是 page-only、默认停用、无 resident、无 `exec`、无 `agent_cli` | 已文档支持（仓内文件） | `plugins/web-agent/plugin.json`；`plugins/web-agent/chrome-extension/manifest.json` | 2026-12-08 |
| 3.4 | 用 `agent_cli` 为 Web Agent 注册一个新 CLI，会让插件 `key` 变成角色库里的 CLI key，和现有 codex/claude-code/opencode 适配器并列 | 已文档支持（仓内文档） | `dev-docs/poltergeist/plugins.md` 的 `agent_cli` 行 | 2026-12-08 |
| 3.5 | 设计文档的核心结论仍成立：独立插件、默认关闭、不改 Polter 核心/角色/launcher、人工逐轮确认、API 不等于 Web、无组合达到「真实唯一主模型」门槛 | 已文档支持（仓内设计文档 + 本次外部文档复核） | `docs/polter-web-gateway-design_CN.md` §1、§3、§4、§7 | 2026-12-08 |
| 3.6 | 设计文档中 Claude Code 的组合结论仍成立：非 Claude 路由不被官方支持，组合保持阻塞 | 已文档支持 | 设计文档 §4；<https://code.claude.com/docs/en/llm-gateway> | 2026-12-08 |
| 3.7 | 设计文档中 Codex/OpenCode 的「有文档依据的候选」仍成立，但只能算到「模型入口有文档」，不能算到「无工具纯文本」 | 已文档支持（入口）；组合门槛见 3.8 | 设计文档 §4；§2 本文 | 2026-12-08 |
| 3.8 | 三个 CLI 组合的「无工具、纯文本、唯一主模型」全链路 | 未知（三家都没有文档化的无工具纯文本保证；Claude Code 这一路另有官方限制） | 本文 §2 | 2026-12-08 |
| 3.9 | 要让插件自动驱动 CLI（而不是人工交接），必须给插件新增 `exec` 并成为 resident 插件，同时明确披露它启动什么 | 需申请授权（插件能力变更，需用户批准；不改核心角色） | `dev-docs/poltergeist/plugins.md:690`；`src/poltergeist/Plugin.zig:569` | 2026-12-08 |
| 3.10 | 设计文档里的安装版本标识（Codex 0.173.0、Claude Code 2.1.330、OpenCode 2.1.4）与文档域名（developers.openai.com、ai.google.dev）是否仍对应当前安装 | 未知（本次只读公开文档，未运行 CLI、未读安装版本；域名已发生重定向） | 设计文档 §4；<https://learn.chatgpt.com/docs/config-file/config-reference>；<https://aistudio.google.com/docs> | 2026-12-08 |

### 3.2 接入点建议（不改核心角色机制）

1. **推荐：模型入口留在 CLI/角色层，插件只做纯文本。** Codex 用 `model_providers` + `model_provider`；OpenCode 用 `providers` + 顶层 `model`；这些配置都属于 CLI 自己的官方入口，Polter 角色只需要按现有 `clis.<cli>.model/args` 选择它们。Web Agent 插件负责生成/校验/保存纯文本契约，不拥有模型，也不改角色。
2. **不要为已有三家 CLI 新增 `agent_cli`。** 插件 `key` 会变成角色库里的 CLI key，等于再注册一个 CLI，和现有适配器重复，还会改变角色库可见的 CLI 清单。这属于「改核心可见面」，不是本任务允许的窄改。
3. **Gemini Web 没有模型入口。** 它只能以「用户亲自在普通 Chrome 里操作、逐轮确认、人工回贴」的方式存在；插件不自动打开页面、不自动提交、不采集回答。
4. **若将来要自动化，接入点放在插件的 `exec` + CLI 官方 headless 入口**（`codex exec`、`opencode run`、`claude -p`），而不是新增 Polter 全局 provider 或改角色机制。这个方案需要插件从 page 变成 resident，`exec` 必须按最大能力披露，并由用户明确批准；在批准前不成立。
5. **Claude Code 组合保持阻塞。** 不是配置问题，是官方明确不支持非 Claude 模型经网关作主推理；不要用伪造模型名/协议绕过。

### 3.3 对照设计文档：仍成立 / 已过时

| 设计文档中的结论 | 本次复核 | 判断 |
| --- | --- | --- |
| 独立插件、默认关闭、无 resident、不改核心 | 与当前 `plugin.json` 一致 | **仍成立** |
| Gemini Web 只做人工逐轮交接，不自动网页/不采集/不逆向 | 与 Google ToS 文面一致 | **仍成立** |
| Gemini API / Vertex 是不同授权面，不替代网页目标 | API 附加条款写明 "not for consumer use"，且未描述网页后端 | **仍成立**（并且更明确） |
| Claude Code 官方网关不支持非 Claude 模型 | 官方页面原文仍是 "doesn't support routing Claude Code to non-Claude models through any gateway" | **仍成立** |
| Codex 有 `model_providers` 自定义 provider，但纯文本/无工具门槛未证 | 自定义 provider、`wire_api=responses`、`codex exec` 只读沙箱均有文档；无工具纯文本仍无文档 | **仍成立**，但应把「模型入口」和「无工具」拆成两格 |
| OpenCode 有自定义 provider 与 permissions，候选但未证 | 自定义 provider 可作主模型、`opencode run`、deny 工具均有文档；无工具请求仍无文档；没有只读模式 | **仍成立**，候选证据更强 |
| 三 CLI 安装版本 0.173.0 / 2.1.330 / 2.1.4 | 本次未运行 CLI、未读安装版本；官方文档域名已迁移 | **需更新**：版本标识和域名不能当今天的证据 |
| 无任何组合达到「可开发真实主模型」门槛 | 三家都缺「无工具纯文本」的文档保证；Claude Code 还明确不支持非 Claude | **仍成立** |

---

## 4. 继续推进的前置条件

| 要什么 | 谁给 | 说明 |
| --- | --- | --- |
| 对「Gemini Web 自动化」的明确决定 | 用户（必要时法务） | 按本文条款文面，自动化不在 ToS 内；如果用户仍要做，需要 Google 的书面授权/企业协议，而这类授权是否存在记为**未知**，不能假定。 |
| Gemini API 的 API key | 用户 / Google AI Studio | 需接受 Gemini API Additional Terms；未付费层有数据使用限制，不能提交敏感/机密/个人信息。 |
| Vertex AI 的 GCP 项目、IAM、计费与配额 | 用户 / 组织管理员 | 需要 `roles/aiplatform.user`（或 admin）与 `aiplatform.endpoints.predict`；按地区和计费开通。 |
| Codex 的 Responses 端点与 key | 用户 / 组织 | `wire_api=responses`；`env_key` 放在机器级配置，不能靠项目配置覆盖。 |
| OpenCode 的 OpenAI 兼容端点与 key | 用户 / 组织 | `package` + `settings.baseURL` + `models`；锁定版本后核对 permissions schema。 |
| Claude Code 的非 Claude 入口 | Anthropic | **当前无解**：官方明确不支持；只能等官方支持或不用这条组合。 |
| 插件自动驱动 CLI 的授权 | 用户 | 需把插件从 page 改为 resident、新增 `exec` 并按最大能力披露；不改核心角色，但这是插件权限面的扩大。 |
| 真实验收环境 | 用户 | Gemini Web 实站验收必须由用户在普通 Chrome、自己的账号里亲自操作并逐轮确认；开发/审核席不登录、不操作 Chrome。 |

## 5. 仍未知项（没有官方出处，不补推测）

1. Gemini 消费者网页是否存在任何未公开的官方网页 API（1.7）。
2. 私有网页接口（`batchexecute` 一类）的当前协议、字段、稳定性与是否会被风控（1.9）——历史 PoC 不作为证据。
3. Codex 是否支持 Chat Completions 作为 `wire_api`（文档间有张力，2.4）。
4. Codex 是否有官方的「无工具、纯文本」模式（2.8）。
5. Claude Code 的请求在 `--tools ""` 后是否仍携带工具 schema 之外的客户端上下文（2.14）。
6. OpenCode 在 deny 工具后，模型请求是否真的不含任何工具定义、是否仍启动后台连接（2.20）。
7. 三家 CLI 当前安装版本与官方文档是否逐项对应（3.10）。
8. Google 是否为「已登录网页会话的自动化」提供任何书面授权渠道（4）。

## 6. 出处清单（全部查阅于 2026-12-08）

**Google**
- Google Terms of Service（生效日 2026-07-30，页面显示 Singapore 版本）：<https://policies.google.com/terms>
- Generative AI Prohibited Use Policy（Last Modified 2024-12-17；2027-01-05 更新）：<https://policies.google.com/terms/generative-ai/use-policy>
- `gemini.google.com/robots.txt`：<https://gemini.google.com/robots.txt>
- Gemini API / AI Studio 文档：<https://aistudio.google.com/docs>
- Gemini API Additional Terms of Service（生效日 2026-03-23）：<https://aistudio.google.com/docs/terms>
- Vertex AI Gemini 访问控制：<https://docs.cloud.google.com/vertex-ai/generative-ai/docs/access-control>
- Chrome 扩展 activeTab：<https://developer.chrome.com/docs/extensions/develop/concepts/activeTab>
- Chrome Native Messaging：<https://developer.chrome.com/docs/extensions/develop/concepts/native-messaging>

**OpenAI Codex**
- 配置参考：<https://learn.chatgpt.com/docs/config-file/config-reference>
- 配置进阶（自定义 provider / `--oss`）：<https://learn.chatgpt.com/docs/config-file/config-advanced>
- 非交互模式：<https://learn.chatgpt.com/docs/non-interactive-mode>
- 沙箱：<https://learn.chatgpt.com/docs/sandboxing>

**Anthropic Claude Code**
- LLM gateway：<https://code.claude.com/docs/en/llm-gateway>
- CLI reference：<https://code.claude.com/docs/en/cli-reference>
- Headless / 程序化运行：<https://code.claude.com/docs/en/headless>

**OpenCode**
- Providers：<https://opencode.ai/docs/providers/>
- Config：<https://opencode.ai/docs/config/>
- CLI：<https://opencode.ai/docs/cli/>
- Permissions：<https://opencode.ai/docs/permissions/>

**Polter 仓内**
- `docs/polter-web-gateway-design_CN.md`
- `dev-docs/poltergeist/plugins.md`（`exec`/`network` 披露、`agent_cli`）
- `dev-docs/poltergeist/roles.md`（角色 model/args）
- `src/poltergeist/Plugin.zig`（page vs resident）
- `plugins/web-agent/plugin.json`、`plugins/web-agent/chrome-extension/manifest.json`
