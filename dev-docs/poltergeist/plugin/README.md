# 随构建装出去的插件

> 基准：v0.11.2492（`76f9170f0`）。实际安装清单来自 `src/build/GhosttyResources.zig` 的 shipped 数组，能力和默认开关取自对应 `plugin.json` / `settings.json`，不以目录名或旧注释猜测。

| 插件 | 用途 | 随包默认 |
| --- | --- | --- |
| [archive](archive.md) | 订阅 chat，独立归档；不代替核心记录 | 开 |
| [claude-code](provisioning.md) | 注册、skill 与 CLI adapter | 开 |
| codex、antigravity | 注册及 CLI adapter | 关 |
| opencode、opencode-v2 | 分别服务 OpenCode 1.x、2.x | 关 |
| edit-text | 文本/代码预览与有条件编辑 | 开 |
| view-markdown | Markdown 渲染及源文编辑 | 开 |
| view-csv | CSV/TSV 表格预览及有条件单元格编辑 | 开 |
| view-doc | DOCX/DOCM 文档预览，只读；不是旧 .doc | 开 |
| view-image | 图片预览，只读 | 开 |
| view-sheet | Excel/OpenDocument 表格预览，只读 | 开 |

另随包安装 `_sdk` 辅助目录，不算一个可启用插件。六个预览插件的现行编辑边界见 [editing.md](../editing.md)；manifest 声明 edits 不等于文件本次可编辑，必须经核心与宿主的保存确认。

注册的落点及缺省启用见 [provisioning.md](provisioning.md)。旧 Qwen/Kimi/DeepSeek 插件在 2026-10-25 移除。没有随包通知插件；框架、权限、凭据、常驻协议和用户插件见 [plugins.md](../plugins.md)。

现行 [MCP 工具面](../../../docs/mcp-terminal-control_CN.md) / [English](../../../docs/mcp-terminal-control.md)；完整 [版本审核](../../audit-v0.11.2492.md)。
