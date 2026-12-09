# Web Agent 插件交接

## 2026-12-09 长期审核席的多文件测试

Polter 小队的「审核测试」席使用 `codex web agent gemini`。派单格式和可读取的提交、文件及行范围见 [shim 说明](../tools/web-agent/shim/README.md)。Worker 的本机服务按派单读取 Git 对象，为片段加行号后发送给 Gemini；私有工作树改动不作为审核输入。部署时把 `POLTER_WEB_REVIEW_REPO` 指向经批准的仓库。

- #3669 在提交 `3190b78a2` 读取 Swift 第 100–147 行和 Rust 第 153–211 行。审核回执 27790 准确指出最新页自身含重复编号时，Swift 使用合并前的集合，Rust 每次插入前检查当前列表。第二轮回执 27791 对指定提交中不存在的路径报告 `missing`；读取字节数为零。
- #3670 在全新 Codex 会话中复用同一启动项。回执 27794 列出两条 Rust 测试的实际断言，指出它们覆盖跨页去重，但输入页内部均无重复，并给出能区分两种实现的回归用例。结论是对指定代码和测试的静态审核。三条回执均由对应 Worker 自动写入其任务频道。

## 2026-12-09 Codex Worker 端到端验收

Polter 在 macOS 上给 Codex 0.174.0 Worker 派发了带流水号的算术题。Codex 通过本机 `/v1/responses` 请求普通 Chrome 的 Gemini 页面。页面返回的 `M3664-K8 443` 与 Codex 最终回答一致，Worker 的本地完成钩子把相同原文自动写入 #3664 的任务频道（记录 27763）。

首次试验中 Codex 已经回答，但任务频道没有回执。最终实现用同一轮的 `UserPromptSubmit` 和 `Stop` 钩子核对派单，逐页查找当前 Worker 可见的任务。已实测单个任务负责人、纯文本回答；回执发送到频道，关单由总管验收后执行。复现步骤见[单次启动和回执](../tools/web-agent/shim/CODEX-TASK-LAUNCH.md)。

## 2026-12-08 普通 Chrome 验收

在源码版本 `47ec46a2b`，#3591 已通过普通 Chrome 的人工交接验收。总管用 macOS 辅助功能操作真实页面，测试席独立复核了界面记录和下载文件。

- 两张卡使用不同 worker、任务、会话标签和请求号。未勾选确认及修改正文后沿用旧确认，两次均被拒绝。
- 两个新 Gemini 对话分别回答「青石A已核」和「竹叶B已核」。将 B 的 worker 填入 A 卡时，界面提示「请求、正文或会话不匹配」。改回 A 后仍需重新确认。各卡最终仅显示自己的回答。
- A 卡下载的 UTF-8 纯文本回执与界面逐字一致，SHA-256 为 `5727ba02b27beedf1364d76ed0f80f773e323a2ab825d7a1e76b0fd96212d593`。A 归档后恢复为空草稿并获得新请求号，B 的回执保持完整。两卡元数据显式保存后在新页面载入，均为归档且无正文。测试元数据已清除，复查为零条。
- Chrome 扩展详情显示 0.4.1，列出的加载目录为 `zig-out/Polter/…/chrome-extension`，该目录的磁盘清单为 0.4.0。此次实测的工作区 HTML、CSS 和四个 JavaScript 文件与源码逐字节相同。另一个 `zig-out/Polter.app` 候选包的整个扩展目录与源码一致。

#3610 的 macOS OpenCode 纯文本 PoC 已验收。#3638 验证实际网页回答，#3639 验证多轮历史，#3640 验证两个不同首句的会话在独立 Chrome 标签中完成 A/B/A。相同首句会共用会话键。Polter 派单后的真实 Worker 全链路及 Codex 接入另行验证。

## 早期交接记录（0.4.0 阶段）

以下章节保留当时的功能范围、工作树及待验事项，供追溯早期构建和审核证据。

## 1. 产品目标和明确未交付的需求

用户要求将 Web Agent 作为独立 Polter 插件，首先支持已登录普通 Chrome 的 Gemini Web，未来可扩展其他 Web AI；希望兼容 Codex、Claude Code、OpenCode，作为 Worker 的主推理模型，用于审核、设计等任务。模型相关协议应归属插件，不改 Polter 核心角色机制，不以 Gemini CLI 或 MCP 副模型替代目标。希望多 Worker 独立会话、页面顶部明确提示关联状态，无需重复人工交接。完整原始设计见 `docs/polter-web-gateway-design_CN.md`。

截至交接，以下三项仍未实现，不能将固定探针、人工文本记录或网页标记认作完成：

- Gemini Web 自动问答。
- Polter 实际模型接入。
- Codex / Claude Code / OpenCode 实际主模型协议适配及独立 Worker 真机端到端验收。

此前只验证过独立的合成 PoC 和本地人工文本协议，不证明真实模型接入。当前开发环境不支持交付无人值守网页问答与自主执行工具的 CLI 链路；这是未交付的边界，并非 Chrome 未登录或构建卡死。真实服务的使用条件、权限及接口支持仍需独立确认，不应把未验证的兼容性或权限当成已满足。

## 2. 已交付的功能

| 功能 | 状态 |
|---|---|
| 独立插件、Manifest V3、打包与可信资源清单 | 已实现 |
| 固定 Native Host version/status 探测 | 已有普通 Chrome 实测应答；仅探针，不代表模型连接 |
| 本地文本 / JSON 交接 | 已实现，人工确认；非 CLI wire protocol |
| 会话及请求身份、关联、取消、过期、归档 | 已实现本地记录；非实际 Worker 生命周期 |
| 网页顶部本地关联标记 | 已实现用户主动操作；未完成真实网页验收，不代表已接管模型 |
| 0.4.0 正式弹窗、六分类设置、会话工作区 | 已实现，离线验收通过，真实 Chrome GUI 待验 |
| 移除模拟页、夹具和调试入口 | 正式 0.4.0 发行资源已移除；测试保留于 tools |

## 3. 位置、源码与版本

- 主仓当前分支 `feature/v0.11`，HEAD `f07ac4192`（此前已提交本地纯文本转换与会话集成）。
- **0.4.0 还未 Git 提交**：#3626 验收补丁已应用至当前工作区，原独立工作树 `wt-3626` 保留；不要清理、覆盖或误提交其他工作。完整补丁 `/tmp/web-agent-3626-review-diff.9hv3ZV`（临时路径，可能被系统清理），SHA-256 `5c638300eb7467f798e12729482fdc959dfa3e1c76558f205f2b4b07634acd1e`。原树在相邻 `ghostty-wt/polter/wt-3626`。
- 主设计：`docs/polter-web-gateway-design_CN.md`。
- 插件：`plugins/web-agent/`，扩展源码 `chrome-extension/`；`popup.html`、`settings.html`、`workspace.html`；`src/text-record.js`、`src/manual.js`、`src/page-marker.js`、`src/probe.js`、`src/ui-store.js`；`ui/` 提供正式页面脚本及样式。
- 插件固定探针宿主：`plugins/web-agent/native-host/`；协议 1，组件版本 0.1.0。现有探针只有固定版本与状态应答，不包含模型通信能力。
- 测试、验包及开发夹具：`tools/web-agent/README.md`、`tests/`、`offline-fixtures/`、`pack.py`、`test_pack.py`、`test_probe_install.py`、`test_release_inventory.py`。
- 既有未跟踪 `.agents/skills/` 别名不属于本轮，不要整体 `git add -A`。

## 4. 为什么刷新 Chrome 没更新

截至 2026-12-08 实际读取三个目录的 manifest：

| 目录（主仓相对路径，另注明绝对路径） | 版本 |
|---|---|
| `zig-out/Polter/Contents/Resources/ghostty/polter/plugins/web-agent/chrome-extension` | **0.4.0，已验包** |
| `zig-out/Polter.app/Contents/Resources/ghostty/polter/plugins/web-agent/chrome-extension` | 0.3.0 |
| `/Applications/Polter.app/Contents/Resources/ghostty/polter/plugins/web-agent/chrome-extension` | 0.2.0 |

用户指定的第一条路径没有 `.app`，已单独交付资源包，不等于新的签名 App 已构建或覆盖安装。普通 Chrome 实际引用哪个目录尚未独立核实；仅刷新原目录无法更新不同目录的资源。用户自行在 `chrome://extensions/` 加载第一条路径并确认 0.4.0。不要直接改已签名 App 内部资源。新版只有 popup/settings/workspace 三张 HTML，旧 `app.html`、`test-page.html` 和模拟夹具均不在正式包。

## 5. 0.4.0 验证证据

原样隔离副本、普通账户（UID 501），不使用 poltertest 或测试 Chrome。#3627 独审及 #3628 离线测试已关闭。

- Node 总计 122/122，空过滤基线 13 个文件级结果（增量109），退出码0。
- Python pack 15/15、installer 24/24、inventory 16/16；空过滤 0 项退出码5。installer 初次因 /private/tmp 祖先权限失败，改用普通账号私有系统 TMPDIR 隔离后通过，未改守卫。
- 5项纯 UI 负向断言分别实际失败（计数、读取错误、按钮恢复、摘要、导航），恢复后全套122/122通过。
- 独立包 create/verify 成功：22 SHA-256 载荷 + manifest。`PACKAGED.json` SHA-256 `7adb0df72b7f2d3875861a540c0f4dd905ce3bae0123ef8a4335b0e129b5d28e`；指定目标目录与 fresh 包逐文件相同，`manifest.json` SHA-256 `bf1da79fe34e85c3f587d593e179694eea2cfab0daed32f6a756b7ab752ae0a7`。
- 日志 `/tmp/web-agent-3626-mac.vE1rcc/logs/`，含 `rc.txt`、`fresh-sha256.txt` 及各测试原始日志（临时路径）。
- 没有真实 Chrome GUI 检查、实际模型请求、CLI 运行验收或新签名 App 构建；不得外推。

## 6. 剩余事项与接手注意

1. **0.4.0 实际使用验收**：先确认普通 Chrome 加载目录及 manifest 版本，查看真实弹窗、六类设置、会话空状态；核对固定探针正常/异常提示、用户主动显示和移除网页标记、人工记录导入导出与归档，不接触真实账号凭据或泄露聊天正文。验收实际功能，禁止以模拟记录冒充连接。用户已明确普通 Chrome 已登录 Gemini，不使用测试 Chrome。
2. **源码收尾**：复查 0.4.0 未提交改动与已审补丁一致，按仓库 AGENTS.md 和用户授权处理局部提交、构建及清理；未提交版本或未落地树不得删除。若需要新的完整 App，使用项目现有正式构建/签名流程，不将独立扩展资源包冒充 App。
3. **原始主目标仍未完成**：三个 CLI 的实际可行性、真实 Web AI 访问、Polter 连接与端到端运行均未验。不得把历史合成 POC、本地 JSON 记录、Native Host 探针或网页标记用作这些验收的替代证据。本项目按用户决定以本地自用方式推进，不再把条款审查作为前置条件；能力边界只由工程约束与本机授权决定。
4. **任务面板**：#3610 主任务仍 open；#3591 人工交接待真实 Chrome 验收；#3626 0.4 开发/离线交付 done、工作树仍保留；#3627 审核及 #3628 测试 closed。历史任务 #3535/#3538 属于探索，不是生产接入。不要重复创建同一外围开发任务。
5. **小队约定**：`squad-polter`，开发/测试 GPT-6.2 Sol low，审核 medium，只有一个 mac 专席；不改全局角色，不让 Worker Git 写，构建/测试遵守 AGENTS.md，主线由总管核验。用户自己更新普通 Chrome；未授权不要修改其他浏览器、真实账号或安装目录。
