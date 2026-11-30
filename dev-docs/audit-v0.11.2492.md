# v0.11.2492 开发文档独立审核（#3511）

基准 `76f9170f03da11580e49c76430fce07797a05f9c`，tag `v0.11.2492`。本轮从源代码、固定 Git 对象、构建/平台入口复核现行说明；旧设计、任务测量、历史版本及当时判断保留其时间归属。不是对历史实验的重新运行，也不是运行时完全性证明。

## 交付

- 原始范围 82 文件：dev-docs 80 个、MCP 双语 2 个。修改 76 个原始文件（其中 dev-docs 74 个，含 5 个内部 README）并增加本盘点；根 README 不属于这条任务。站点、截图、代码均未改。
- MCP 由 60 条历史列表订正为 85 条真实注册表，参数类型、required、权限和 22 个显式 enum/范围/嵌套字段同步。新增任务正文、派单、任务频道、关闭结论、工作树、CLI hooks、角色/小队/启动器、资源和记录权限等现行契约。
- 产品与 ABI 名分开：Polter.app、polter、`src/build/bundle_id.zig` 定义的 Bundle ID、config.polter；Xcode target/scheme、C ABI、shell integration、资源目录等沿用源码中仍使用的 Ghostty 名。
- 命令：更新当前点名测试、watchdog、基线、后台优先级、test-build 编译入口；废弃旧测试命令标为历史。修正可复制示例的无效 shell / PowerShell 占位；不把 JSON 片段/JSONL 或历史控制台输出伪成完整 JSON。
- 根 README、站点、实际截图无改动；未 stage、commit、merge、push。

## 可复核证据与验证

| 检查 | 实际读数 | 边界 |
| --- | --- | --- |
| `git rev-parse HEAD` 与 `git rev-parse v0.11.2492^{commit}` | 均为 76f9170f03da11580e49c76430fce07797a05f9c | 固定源码，无代码修改 |
| `git show 76f9170f0:src/cli/mcp.zig` / rpc.zig 的 Method、offeredAsTool、requiresSupervisor；notify.zig:user_schema | RPC 97；隐藏 12；公开 85；两表各 85；参数名、类型、schema required 和权限匹配；22 项值域匹配 | 不是动态 tools/list 或全部 RPC 返回字段的实测 |
| `src/build/GhosttyResources.zig` 与五注册插件 settings.json、adapter.py | 五包，唯一默认启用 Claude Code；五个 adapter 有 hook 设置路径 | 不是各 CLI 真机兼容性证据 |
| `git diff --check` | exit 0 | 文档 diff |
| Markdown 字面相对链接（剥离 fragment，非围栏） | 原始 82 文件，0 路径未命中 | 另按 Markdown 标题 slug 近似检查非 README 的 fragment，0 个疑似不匹配；未访问外链 |
| 围栏脚本语法 | 104 sh：bash -n；3 PowerShell：本机 pwsh Parser.ParseInput；16 JSON + 1 JSONL + 1 JSON 文件：Python json.loads；0 解析错误 | 另 3 console 为历史会话记录不执行；第二轮（内部索引调整前）内联命令启发式识别 412 条（排除 MCP method 名），392 通过 bash -n、20 为占位模板；占位/反例/JSON 片段明示 text。不是语义或运行权限验证 |
| 版本与配置 | Zig min 0.16.0；Polter Suite 4 class/1 record/4 enum/16 command；persona current v3, read 1–3 | 文件直接解析/读源码 |
| Windows 文本判据 | acting_pane 9 匹配行；unwrap_or(tab.focused) 1 行；C 头文件 53 个 surface API，宿主源字面出现 34 | 文本匹配不能证明运行、调用或绑定 |
| 命令存在和配置字段 | build.zig/build Config 中查 -D 选项、CLI Action、watchdog/release/mac-logic 脚本；Config.zig 中实际 poltergeist-/screenshot- 字段 | 围栏 sh 中 tools/macos/windows/plugins/src/nix 开头的字面相对路径无未命中（排除产物占位）；非命令执行，历史占位与截图名称例外 |
| 测试/构建 | 未跑大构建、真机或阶段动态测试 | 用户明示无需大构建/真机；不将历史读数提升为当前验证 |

## 逐文件盘点

每行描述本轮可证的事实与变更。不改变历史结论的文档保留原文；有原日期/版本的实验和列表不是本版逐条动态验收。字面源码路径扫描中剩下未命中均属于旧源名、占位或历史片段（例如 register.zig、TerminalTabColor.swift、PersonaEditorSnapshotTests.swift 已删除/替换，已注明）。

| 文件 | 处理状态 | 源码或依据 |
| --- | --- | --- |
| `dev-docs/README.md` | 已改 / 入口或历史边界 | 现行中文索引：85 项参考、英文、审核表、任务/平台入口；删去旧“屏幕未画”“项目未绑定”的现时判断 |
| `dev-docs/_conventions.md` | 既有历史或写作规范 / 未改 | 原日期/规范边界清楚；不作为 v0.11.2492 功能验收或命令发布入口 |
| `dev-docs/architecture.md` | 已改 / 静态订正或历史边界 | src/poltergeist/main.zig; Bus/Chat/Tasks/ControlRoom/rpc.zig; src/apprt/runtime.zig; Windows Rust host; 当前产物命名 |
| `dev-docs/disabled-tests.md` | 已改 / 静态订正或历史边界 | discovery.zig: coretext sorting; iterm2.zig: Copy passes invalid base64 through unchecked; Command.zig; harfbuzz.zig; apprt/surface.zig 两个待修判据 |
| `dev-docs/en/GLOSSARY.md` | 已改 / 静态订正或历史边界 | Tasks.zig, SquadStore.zig, worktree.zig, terminal_list, persona.zig；更新任务、席位、工作树、派单、终端、监督术语 |
| `dev-docs/en/README.md` | 已改 / 入口或历史边界 | 现行英文索引：双语参考、术语、审计；不再把历史缺口当现状或声称四十项完整清单 |
| `dev-docs/en/architecture.md` | 已改 / 静态订正或历史边界 | 同中文版，旧规模计数固定原基线 |
| `dev-docs/en/preview-manual.md` | 已改 / 静态订正或历史边界 | 同中文版；双语同步命令、产物路径和命令政策 |
| `dev-docs/linux-packaging.md` | 已改 / 静态订正或历史边界 | exe_name.zig, build.zig.zon; Linux 打包文章仍是继承上游的手册 |
| `dev-docs/macos/driving-the-mac-app.md` | 已改 / 静态订正或历史边界 | tools/mac-drive.sh usage；占位用法从 sh 标为 text，已有实测日期保留 |
| `dev-docs/platform-and-config.md` | 已改 / 静态订正或历史边界 | file_load.zig: defaultXdgPath/defaultAppSupportPath; xdg.zig: config/dir; CLI Action; XML 解析 Polter Suite 4 class、1 record、4 enum、16 command |
| `dev-docs/poltergeist/README.md` | 已改 / 入口或历史边界 | 原设计保留；P1/P2/P7 当前结论、任务 v2、工作树、两宿主、插件与预览入口更新 |
| `dev-docs/poltergeist/_spec.md` | 既有历史或写作规范 / 未改 | 原日期/规范边界清楚；不作为 v0.11.2492 功能验收或命令发布入口 |
| `dev-docs/poltergeist/adapters.md` | 已改 / 静态订正或历史边界 | agent_cli.zig: Launch/HooksHeard; 五个 plugins/*/adapter.py |
| `dev-docs/poltergeist/boundary.md` | 已改 / 静态订正或历史边界 | 历史 register.zig 已删除，随包插件现行事实源 GhosttyResources.zig |
| `dev-docs/poltergeist/chatui.md` | 已改 / 静态订正或历史边界 | src/cli/chat.zig; ControlRoomChatPage.swift; windows/host/src/control_room.rs |
| `dev-docs/poltergeist/control-room.md` | 已改 / 静态订正或历史边界 | Tasks.zig; ControlRoomTasks.swift; Windows tasks.rs；字面路径未命中：src/a.zig（可能为示例、历史或相对路径） |
| `dev-docs/poltergeist/cross-process-authz.md` | 已改 / 静态订正或历史边界 | 历史安全边界记录；当前授权以 Server.zig/rpc.zig 为准 |
| `dev-docs/poltergeist/editing.md` | 已改 / 静态订正或历史边界 | files_* 非 MCP；PreviewBridge.swift / preview_page.rs / edit-text/page/index.html 的 confirmSave |
| `dev-docs/poltergeist/gaps.md` | 已改 / 静态订正或历史边界 | agent_cli.zig; notify.zig; ResourceSampler.zig |
| `dev-docs/poltergeist/mcp.md` | 已改 / 静态订正或历史边界 | src/cli/mcp.zig; rpc.zig: offeredAsTool/requiresSupervisor |
| `dev-docs/poltergeist/mentions.md` | 已改 / 静态订正或历史边界 | rpc.zig; group_post/task_detail schema |
| `dev-docs/poltergeist/personas-contract.md` | 已改 / 静态订正或历史边界 | persona.zig: supported_version=3, versionKnown, parsePersonaLeaky, mergeLegacy |
| `dev-docs/poltergeist/personas-ui-checklist.md` | 已改 / 静态订正或历史边界 | macos/Tests/Personas/; macos/Tests/Roles/RoleLibraryTests.swift；字面路径未命中：macos/Tests/Personas/PersonaEditorSnapshotTests.swift（可能为示例、历史或相对路径） |
| `dev-docs/poltergeist/personas.example.json` | 兼容样例 / 未改 | JSON 语法通过；persona.zig: versionKnown 接受 v1，字段 name/key/skills/mcp/tools/hint 仍被 parser 读取；是兼容样例，不是 v3 模板 |
| `dev-docs/poltergeist/plugin/README.md` | 已改 / 入口或历史边界 | GhosttyResources.zig shipped + 12 个 manifest/settings；五注册、六预览、archive，_sdk 为辅助 |
| `dev-docs/poltergeist/plugin/archive.md` | 已改 / 静态订正或历史边界 | GhosttyResources.zig 仍随包 archive；旧 JSON fragment 非完整文档 |
| `dev-docs/poltergeist/plugin/provisioning.md` | 已改 / 静态订正或历史边界 | GhosttyResources.zig; 五个 settings.json |
| `dev-docs/poltergeist/plugins.md` | 已改 / 静态订正或历史边界 | Plugin.zig:load; Resident.zig; GhosttyResources.zig; JSON fragment 明示 |
| `dev-docs/poltergeist/projects.md` | 已改 / 静态订正或历史边界 | ProjectLink.swift: project_orders; App.zig: projectsWork |
| `dev-docs/poltergeist/provisioning.md` | 已改 / 静态订正或历史边界 | GhosttyResources.zig; 五个 settings.json |
| `dev-docs/poltergeist/roles.md` | 已改 / 静态订正或历史边界 | PersonaStore.zig; Launchers.zig; SquadStore.zig; role_launch |
| `dev-docs/poltergeist/screenshot.md` | 已改 / 静态订正或历史边界 | screenshot.zig; ShotAgentHost.swift; shot_agent.rs |
| `dev-docs/poltergeist/sensing.md` | 已改 / 静态订正或历史边界 | Config.zig 的 3min/15min 默认；terminal_list 的 sampling/hook/缺失字段语义 |
| `dev-docs/poltergeist/settings-checklist.md` | 已改 / 静态订正或历史边界 | SettingsWindow.swift; SettingsRootView.swift; settings_win.rs/general_ui.rs；历史验收保持版本归属 |
| `dev-docs/poltergeist/settings.md` | 已改 / 静态订正或历史边界 | SettingsWindow.swift; SettingsRootView.swift; settings_win.rs/general_ui.rs |
| `dev-docs/poltergeist/stats.md` | 已改 / 静态订正或历史边界 | src/cli/chat.zig:drawStats; ResourceSampler.zig; resource_overview |
| `dev-docs/poltergeist/storage.md` | 已改 / 静态订正或历史边界 | RecordTools.zig:reachOf/read/list/search; Config.zig 保留量 30/90 天、512/1024/2048 MB；TaskLog v2 |
| `dev-docs/poltergeist/supervisor.md` | 已改 / 静态订正或历史边界 | rpc.zig:authorize/authorizeNamed; Bus.zig:mayAuthorise; Config.zig 默认 true |
| `dev-docs/poltergeist/surface.md` | 已改 / 静态订正或历史边界 | src/cli/mcp.zig tools |
| `dev-docs/poltergeist/tabs.md` | 已改 / 静态订正或历史边界 | PaneColor.swift: PaneColor; ghostty_poltergeist_pane_color_e；字面路径未命中：macos/Sources/Features/Terminal/TerminalTabColor.swift（可能为示例、历史或相对路径） |
| `dev-docs/poltergeist/task-records-v2-contract.md` | 已改 / 静态订正或历史边界 | Tasks.zig: markDispatched/setProgress; ControlRoomTasks.swift; windows/control-room/src/tasks.rs |
| `dev-docs/poltergeist/tasks.md` | 已改 / 静态订正或历史边界 | Tasks.zig; rpc.zig; 第 3499 组测试源码 |
| `dev-docs/poltergeist/transcript.md` | 已改 / 静态订正或历史边界 | Transcript.zig:record/flush/finish; RecordTools.zig:reachOf |
| `dev-docs/poltergeist/v0.10.md` | 已改 / 静态订正或历史边界 | 历史读数；MCP 清单 |
| `dev-docs/preview-manual.md` | 已改 / 静态订正或历史边界 | AGENTS.md; build.zig test-build/test-lib-vt-build/test-lib-vt-schema; exe_name.zig; bundle_id.zig; GhosttyXcodebuild.zig; Xcode pbxproj; Tasks.zig 和 row.zig 实际 filter 名；静态语法 |
| `dev-docs/project-scrollback.md` | 已改 / 静态订正或历史边界 | ProjectScrollback.swift; project_session.rs; ProjectLink.swift |
| `dev-docs/readme-reviews/README.md` | 已改 / 入口或历史边界 | 仅标 2026-09-06 历史索引；不重做原读者评审 |
| `dev-docs/readme-reviews/round-1.md` | 既有历史或写作规范 / 未改 | 原日期/规范边界清楚；不作为 v0.11.2492 功能验收或命令发布入口 |
| `dev-docs/readme-reviews/round-2.md` | 既有历史或写作规范 / 未改 | 原日期/规范边界清楚；不作为 v0.11.2492 功能验收或命令发布入口 |
| `dev-docs/rendering-and-font.md` | 已改 / 静态订正或历史边界 | renderer.zig:Renderer; renderer/backend.zig; Metal/OpenGL/WebGL |
| `dev-docs/research/0.11-approval-box-wrap.md` | 已改 / 静态订正或历史边界 | 保留 a8887eac8 与原 CLI 版本研究 |
| `dev-docs/research/0.11-handoff-and-teams.md` | 已改 / 静态订正或历史边界 | 保留 df00a498e 和原研究版本；不升级未决项 |
| `dev-docs/roadmap-history.md` | 已改 / 静态订正或历史边界 | 修正相对链接 windows/status.md；字面路径未命中：windows/status.md（可能为示例、历史或相对路径） |
| `dev-docs/terminal-core.md` | 已改 / 静态订正或历史边界 | include/ghostty/vt/; src/terminal/c/row.zig:get wrap; AGENTS.md sentinel 与 watchdog 规则 |
| `dev-docs/tools.md` | 已改 / 静态订正或历史边界 | src/cli/mcp.zig; rpc.zig; Tasks.zig |
| `dev-docs/tools_CN.md` | 已改 / 静态订正或历史边界 | 同英文版 |
| `dev-docs/upstream-cleanup.md` | 既有历史或写作规范 / 未改 | 原日期/规范边界清楚；不作为 v0.11.2492 功能验收或命令发布入口 |
| `dev-docs/windows/arrange-criteria.md` | 已改 / 静态订正或历史边界 | tabs.rs:arrange_layout/move_tab_for_tool; layout.rs:parse_envelope/perform_tab_move; MCP into |
| `dev-docs/windows/c-api-surface-bindings.md` | 已改 / 静态订正或历史边界 | include/ghostty.h 53 个 GHOSTTY_API ghostty_surface_*；windows/host/src/*.rs 中 34 个名字出现（不是已绑定） |
| `dev-docs/windows/control-room.md` | 已改 / 静态订正或历史边界 | windows/host/src/control_room.rs; control_room_source.rs |
| `dev-docs/windows/design.md` | 已改 / 静态订正或历史边界 | windows/host; src/apprt/embedded.zig; include/ghostty.h；历史选型边界 |
| `dev-docs/windows/development.md` | 已改 / 静态订正或历史边界 | AGENTS.md; tools/zig-test-watchdog；字面路径未命中：src/main.rs（可能为示例、历史或相对路径） |
| `dev-docs/windows/discoverability.md` | 已改 / 静态订正或历史边界 | 旧人因测量资料，不升级为本版验收 |
| `dev-docs/windows/hang-readings.md` | 已改 / 静态订正或历史边界 | 2026-09-03 仪器实测，保持历史边界 |
| `dev-docs/windows/keybinds-page-criteria.md` | 已改 / 静态订正或历史边界 | uia.rs: KeybindsRoot/KeybindsItem; general_ui.rs: kb_row_rect/count/row |
| `dev-docs/windows/keys.md` | 已改 / 静态订正或历史边界 | keys.rs:handle_key_message/accelerator; Config.zig:Keybinds.init；PowerShell 占位改变量，真实解析器通过 |
| `dev-docs/windows/layout-criteria.md` | 已改 / 静态订正或历史边界 | layout.rs; tabs.rs:drain_for_layout; 当前 terminal_layout id/into 与 stack |
| `dev-docs/windows/menu-i18n-map.md` | 已改 / 静态订正或历史边界 | ctxmenu.rs; PaneColor.swift: englishName/localizedName；字面路径未命中：macos/Sources/Features/Terminal/TerminalTabColor.swift, windows/host/src/settings_ui.rs（可能为示例、历史或相对路径） |
| `dev-docs/windows/new-tab-shells.md` | 已改 / 静态订正或历史边界 | shell_profiles.rs:profiles; shell_menu.rs:detected; default_shell.zig:pick; Config.zig 回退 cmd.exe |
| `dev-docs/windows/per-window.md` | 已改 / 静态订正或历史边界 | tabs.rs:WindowState/State 仍分离 |
| `dev-docs/windows/personas-checklist.md` | 已改 / 静态订正或历史边界 | personas.rs; 角色/启动器/小队 MCP 参考，旧编辑器条目历史 |
| `dev-docs/windows/projects.md` | 已改 / 静态订正或历史边界 | Projects.zig; ProjectLink.swift；mac 已接线 |
| `dev-docs/windows/s4.md` | 已改 / 静态订正或历史边界 | 原 S4 历史台账 |
| `dev-docs/windows/source-text-readers.md` | 已改 / 静态订正或历史边界 | 旧检查事故记录，现行两组闸以源码目录为准 |
| `dev-docs/windows/split-target-criteria.md` | 已改 / 静态订正或历史边界 | tabs.rs acting_pane 9 匹配行，unwrap_or(tab.focused) 1 行 |
| `dev-docs/windows/status.md` | 已改 / 静态订正或历史边界 | 本版只区分历史读数与当前契约 |
| `dev-docs/windows/terminal-send-not-submitted.md` | 已改 / 静态订正或历史边界 | 原 368 实测边界；当前调用以 MCP 注册 schema 为准 |
| `dev-docs/windows/uia.md` | 已改 / 静态订正或历史边界 | uia.rs:read_viewport/runtime_id; main.rs:WM_GETOBJECT; uia-tree-dump.ps1 ValidateSet；PowerShell 语法通过 |
| `dev-docs/windows/worker-placement-criteria.md` | 已改 / 静态订正或历史边界 | App.zig:WorkerPlacement.decide，四分支与身份优先；仅静态 |
| `docs/mcp-terminal-control.md` | 现行参考 / 已改 | 85 项名称、参数类型、必填、方法权限与源码机械相等；22 项显式值域；业务条件和平台说明 |
| `docs/mcp-terminal-control_CN.md` | 现行参考 / 已改 | 85 项名称、参数类型、必填、方法权限与源码机械相等；22 项显式值域；业务条件和平台说明 |

## 最后一轮：按总管明确的高影响范围核验

| 范围 | 当前结论和具体事实源 |
| --- | --- |
| 任务、小队、派单 | Tasks.zig:min_body_chars/max_body_bytes/max_acceptance_bytes/max_related；markDispatched、dispatchCovers、setProgress：新任务正文 60 Unicode 标量、8 KiB，验收 4 KiB，related 16；仅 lead 写进度；working 绑定 seat/terminal/session。rpc.zig:task_dispatch 与 App.zig:taskDispatch：前置拒绝不同于实际送达失败，后者可返回 NOT sent 文本；已同时订正中英和 v2 冻结契约。 |
| 关闭/工作树 | rpc.zig:closeTask 在群所有权及非空 conclusion 后才释放；release=keep 不关闭终端；默认 close_idle 仅符合条件的空闲成员。Tasks.zig 默认 feature/bug planned，研究/其他 none。worktree.zig 的 closeout 测试源码表明未落地不移除。已明确工作树移除有删除目录的后果，不等于文件沙盒。 |
| 权限 | rpc.zig:requiresSupervisor/authorize/authorizeReach/authorizeNamed、Bus.zig:mayAuthorise、Config.zig:poltergeist-may-authorise：角色筛选、总管身份、目标标记、任务/群范围、用户开关分别守卫；默认 true，不是无限授权。拒绝时遵守用户意图。ScreenshotAgentAccess 默认 allow，但只实现 macOS/Windows；deny 不影响用户主动截图。 |
| 预览与编辑 | GhosttyResources.zig 旧 CSV 注释说只读，但实际 view-csv/plugin.json edits=true 且页面有 propose/confirmSave；view-markdown、edit-text 同为编辑型。view-doc、view-sheet、view-image manifest 没有 edits。rpc.zig:openPreview 从匹配 manifest bindEdit，独立 Tickets.open 默认无编辑资格；Tickets.propose 拒绝 read_only/not_editable/stale_base，commit 重新检查并在 changed 时返回新 proposal；Text.edit_limit=1 MiB；mac PreviewSave.swift、Win preview_page.rs 走确认。已在编辑文档、Polter 总览和插件索引纠正。 |
| 插件安装 | GhosttyResources.zig shipped 共 13 个目录：12 个实际插件及 _sdk；五注册（仅 Claude Code 默认开）、archive 和六预览（各自 settings.json 默认开）。Plugin.zig:searchBases/settingsPaths：用户目录优先；SHIPPED 识别旧 bundled 残留；用户 key.json 优先随包 settings。Opencode 1.x/2.x 分开，目录存在不等于启用。 |
| 配置与平台 | Config.zig 已核对 MCP/register/watch/3min/15min/authorise/notify-window/worktree-location/control-room/screenshot 默认值；file_load.zig、os/xdg.zig、os/macos.zig:commonDir 确认 config.polter、LOCALAPPDATA 回退及 Application Support bundle path；exe_name.zig/bundle_id.zig/Xcode 工程确认产品名。Windows 命名管道、POSIX socket；Linux layout Unsupported，不推断所有宿主功能等价。 |
| 可复制命令 | build.zig 当前 test/build step、GhosttyXcodebuild.zig、macos/build.nu、watchdog 源码、AGENTS.md 交叉核对；mac app 路径、优先级、zig -j4、点名基线、完整编译与运行区别已纠正。104 个 sh、3 PowerShell、16 JSON、1 JSONL、1 JSON 文件静态解析通过，字面相对文件链接 0 未命中；历史输出、参数模板不当作可执行成品。 |
| 内部入口 | 五个 dev-docs README 全部更新（历史评审索引只标历史）；根 README、网站、图像不动。 |

## 非阻塞的证据边界

以下按最后一轮明确范围保留，不作为关单的未完工程：

- 历史实验、真机画面、性能及旧测试计数均保留原版本；本轮不重跑。低影响旧行号、旧技术方案、各 provider 的细粒度历史行为通过原日期/源码基线标注，不声明是本版新读数。
- MCP 参数及显式约束机械相等；没有把静态源码核验写成全部 RPC 行为、返回字节或平台运行结果。外链只保留原来源，未访问全网；本地链接路径及近似标题 slug 校验无异常。
- 两处源码说明滞后于实现：terminal_open 的旧满格开 tab 说明与 App.zig:WorkerPlacement.decide；GhosttyResources.zig 对 CSV 的旧只读注释与插件 manifest/页面不符。文档以实际实现订正，不改源码。
- 不执行会创建或删除任务/工作树、改变用户设置、发送输入的示例。未运行大构建或真机，按用户明确边界。

**关单判断：这条可以关。** 本轮已覆盖用户明确的高影响现行事实与内部入口；剩余低影响及历史细节有来源边界，不延伸为无限审计。
