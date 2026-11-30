# Polter 开发文档索引

> 现行索引基准：`76f9170f0`（v0.11.2492）。各篇历史设计和实测保留各自版本；以源码为准。

面向本仓开发人员及 coding agent。仓库贡献流程见 [CONTRIBUTING.md](../CONTRIBUTING.md)，执行命令前读仓根 [AGENTS.md](../AGENTS.md) 与最近的子目录规则。

## 现行入口

| 读什么 | 内容 |
| --- | --- |
| [MCP 中文参考](../docs/mcp-terminal-control_CN.md) / [English](../docs/mcp-terminal-control.md) | 85 项实际注册工具、参数类型、权限、平台差异 |
| [工具使用提示](tools_CN.md) / [English](tools.md) | 常用操作提示，非完整工具清单 |
| [开发预览手册](preview-manual.md) / [English](en/preview-manual.md) | 构建、运行、测试、日志及调试；按 AGENTS.md 执行 |
| [架构](architecture.md) / [English](en/architecture.md) | 继承的 Ghostty 核心与 Polter 监督层、Windows Rust 宿主 |
| [Poltergeist 能力层](poltergeist/README.md) | 当前监督、群聊、任务记录 v2、小队、工作树、角色、插件及预览入口 |
| [v0.11.2492 逐文件审核](audit-v0.11.2492.md) | 源码证据、改动、静态验证、历史及未验证边界 |
| [English index](en/README.md) | 英文索引和术语表 |

## 核心与宿主

- [终端核心与 libghostty-vt](terminal-core.md)、[渲染与字体](rendering-and-font.md)、[运行时/配置/输入](platform-and-config.md)：继承层的结构；旧规模和行号属于原基线。
- [项目自动保存](project-scrollback.md)：设计与历史论证；mac/Windows 已有项目会话和 scrollback 接线，当前分别查 ProjectScrollback.swift 与 project_session.rs。
- [Windows 设计](windows/design.md)、[Windows 开发](windows/development.md)、[Windows 状态台账](windows/status.md)：移植选型与操作；不能将早期的「屏幕尚未画出」当成当前状态。宿主在 `windows/host/`，使用 embedded apprt。
- [Windows 键位](windows/keys.md)、[UIA](windows/uia.md)、[macOS 驱动](macos/driving-the-mac-app.md)：当前源码入口与历史测量。各宿主的实测以其被测版本为准。
- [布局判据](windows/layout-criteria.md)、[跨标签整理](windows/arrange-criteria.md)、[分屏目标](windows/split-target-criteria.md)、[worker 落位](windows/worker-placement-criteria.md)、[键绑定页](windows/keybinds-page-criteria.md)、[Windows 项目](windows/projects.md)、[C API 绑定盘点](windows/c-api-surface-bindings.md)：判据与静态结构，不等于本版真机全绿。
- [禁用测试](disabled-tests.md)：旧表及本版静态复核；不要用 skipped 总数代替禁用分类。
- [Linux 打包](linux-packaging.md)：继承上游的说明，不是本仓 Linux 正式包公告。

## 记录与规范

- [历史缺口](poltergeist/gaps.md)、[路线史](roadmap-history.md)、[README 评审历史](readme-reviews/README.md)、[上游文档清理](upstream-cleanup.md)：保留原始设计及测量，不作当前待办清单。
- [写作规范](_conventions.md)、[Poltergeist 规范](poltergeist/_spec.md)、[英文术语](en/GLOSSARY.md)。

新增或修改前检查最近的 AGENTS.md；引用应标明事实源及版本，未运行的实验不得写为通过。
