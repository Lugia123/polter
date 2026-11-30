<h1 align="center">
  <img src="images/icons/icon_256.png" alt="Polter Logo" width="128">
  <br>Polter
</h1>

<p align="center"><b>The Next-Gen Vibe Studio for Multi-Agent Orchestration</b><br>A local multi-agent workspace where a supervisor coordinates independent terminal agents, with tasks, group chat, files and worktrees in one workspace.</p>

[中文版](README_CN.md) · [Website and historical demo](https://lugia123.github.io/polter/?lang=en) · [Download](#download--installation) · [Quick start](#quick-start) · [User guide](#user-guide) · [Guided tour](#a-guided-tour) · [Screenshots](#screenshot-and-demo-gallery) · [FAQ](#frequently-asked-questions)

This guide describes **v0.11.2492 (source commit `76f9170f0`)**. Not every source feature has been tested individually on every platform.

## Download & Installation

[Version v0.11.2492](https://github.com/Lugia123/polter/releases/tag/v0.11.2492) · [Latest release](https://github.com/Lugia123/polter/releases/latest)

| Platform | Installation |
| --- | --- |
| macOS 13+ | Download `Polter-0.11.2492-macos-universal.zip` (Apple Silicon / Intel); extract and move Polter.app to Applications. |
| Windows 10+ x64 | Download `Polter-v0.11.2492-windows-x64.zip`; extract everything and run `polter-host.exe`, keeping DLLs, `share/` and `polter-cli.exe` alongside it. |
| Linux (GTK) | No official package; try [building from source](dev-docs/preview-manual.md). Feature parity with macOS/Windows is not promised. |

If the OS warns about the downloaded application, verify its source and version before deciding whether to run it. Install and sign in to your AI CLI of choice, then check that it starts in Polter. The CLI determines its own service fees and network connection.

### System requirements and installation details

macOS 13 or later is the application target; both Intel and Apple Silicon are packaged together. Windows 10 or later, x64, uses a portable archive. The Windows distribution includes the WebView2 loader, core DLLs, console CLI and shared resources; the host uses WebView2 for previews. Do not move the executable away from its resources. A usable agent CLI and its own account or API configuration are separate prerequisites.

The v0.11.2492 release archive records these SHA-256 digests:

| File | SHA-256 |
| --- | --- |
| `Polter-0.11.2492-macos-universal.zip` | `68ce76fd7754d32ffcd582c9d2d387d54b2d88c9e61ea440b1607fddb58752f8` |
| `Polter-v0.11.2492-windows-x64.zip` | `e8b0c89215290f7536a56d32827c86414bd8f2ccc6e422adcd0eb02c7d82697e` |

The release archive and previously recorded GitHub attachment digests agree; the online assets were not independently fetched during this documentation revision.

**macOS.** In the directory containing the downloaded ZIP, check it before extraction:

```sh
shasum -a 256 Polter-0.11.2492-macos-universal.zip
unzip Polter-0.11.2492-macos-universal.zip
```

The application is ad-hoc signed, not notarized. If you trust the matching archive and macOS blocks the extracted copy, the release instructions allow removing its download quarantine attribute:

```sh
xattr -dr com.apple.quarantine Polter.app
```

Move Polter.app into Applications and open it. In a new terminal check that your chosen CLI runs (for example `claude --version` or `codex --version`).

**Windows.** In PowerShell, check the downloaded archive:

```powershell
Get-FileHash .\Polter-v0.11.2492-windows-x64.zip -Algorithm SHA256
```

Compare the result, extract the entire archive to a folder you control, and run `polter-host.exe`. If previews fail, check the bundled files and availability of the WebView2 runtime. Use `polter-cli.exe` for command-line operations, not the GUI executable.

## Quick Start

1. Open Polter, navigate to your project and start an installed AI CLI (for example Claude Code or Codex).
2. Choose “Make This Terminal a Supervisor” from the terminal menu.
3. Ask the AI to call `me` and check that it returns a terminal ID. If the tool is missing, check the corresponding plugin, CLI availability and `poltergeist-register-mcp`, then restart the session.
4. Give the supervisor a task and acceptance criteria; ask it to create and dispatch tasks to independent worker sessions, using isolated worktrees when needed.
5. Review chat, tasks, statistics and project files in the control room. Check results before closing tasks; a worker reporting completion is not acceptance.

## User Guide

- **Supervisor and chat:** Read visible text in reachable terminals, send instructions, arrange panes and launch workers; chat and task records persist. Screen inactivity, tool silence and CLI hooks are status signals, not proof of a stall or completion.
- **Tasks and squads:** Task body, acceptance criteria, dispatch, progress, history and closure conclusion; roles and squad templates reuse launch settings, with CLI-specific role filtering. Git worktrees can be created per task as needed.
- **Adapters:** Separate plugins for Claude Code, Codex, OpenCode 1.x / 2.x and Antigravity (agy). Coverage and hooks vary by CLI and version. Other CLIs can still run in ordinary terminals.
- **Workspace:** macOS and Windows provide project saving/restoring of layouts, directories and history, not guaranteed restoration of live processes. Split panes, group directories, resource overview and file browsing help organize work.
- **File preview and editing:** Preview Markdown, images, CSV, spreadsheets and Word documents; edit text and source with save confirmation, refusing overwrite on conflict or file movement. Word and spreadsheet previews are read-only; formulas show saved values, not recalculation, and Word layout is not guaranteed. Resource statistics are local observations.
- **Screenshots (macOS/Windows):** Default shortcuts are macOS `⌘⇧0` and Windows `Ctrl+Shift+0`. macOS includes an interactive region/annotation editor. Windows has a separate capture implementation; the packaged release was verified on a real machine for GUI region capture, rectangle annotation, PNG export and its JSON sidecar. The full tool set and platform parity have not been verified item by item. MCP includes capture, annotation and long-capture operations on supported hosts. macOS Screen Recording/Accessibility permissions affect capture and auto-scroll; Windows shortcuts may conflict with input methods. Annotation metadata helps an AI read a picture, but does not guarantee correct recognition.
- **Controls and privacy:** Hold and shield are human-controlled. Disable proxy approval with `poltergeist-may-authorise = false` or restrict agent screenshots with `screenshot-agent-access`. The supervisor judges prompts; neither safety nor unattended completion is guaranteed. Polter state, chat and terminal records are local (Unix default `~/.local/state/polter/`; Windows uses local application data); external AI CLIs or plugins may still use the network. Treat records as potentially sensitive local history.

## A guided tour

### 1. From an objective to a task

Polter is not a model gateway or an in-process sub-agent framework. The supervisor and workers are separate terminal sessions, which can run different installed CLIs. The supervisor plans and judges; Polter records task and terminal state and supplies tools to coordinate them.

Try this in a disposable Git repository:

1. Open a terminal in the repository and start a supported AI CLI. Choose **Make This Terminal a Supervisor** and verify the `me` tool.
2. Tell it: “Create a group for this repository. Plan a documentation review task with its requirements and acceptance criteria. Launch a worker and dispatch the task to it. Do not commit anything; report findings in the task channel.”
3. Open the Control Room, select the group, and open Tasks. Inspect the task body, related tasks, acceptance criteria, assigned seat, actual dispatch instructions, state and messages.
4. Ask the worker to report progress when it starts, and to report completion or a blocker with evidence. A status of done is a report, not an automatic acceptance decision.
5. Review the submitted result, ask for corrections if needed, then have the supervisor close the task with a recorded conclusion.

The task channel belongs to that task, rather than mixing all worker conversations in the group. The task record retains execution history and the actual instruction delivered. Earlier records remain readable without invented requirements or dispatch history.

### 2. Roles, squads and worktrees

A role is a reusable launch profile: CLI, model/options, instructions and skills. Roles can be associated with a particular CLI so unrelated launch options are not offered accidentally. Squads combine several roles into named seats; the lead reports task progress, while other members report in the task channel.

An isolated Git worktree gives a worker a separate working copy and branch when the task needs it. Specify the repository and ask the supervisor to create or assign the task worktree; inspect its path in the task details and the Workdirs view. Worktrees are not a security sandbox; review edits and resolve conflicts before integrating branches. Closing a task is an explicit supervisor decision, not blanket permission to discard changes.

Closing a supervisor now closes worker terminals and panes it opened while preserving unrelated terminals. Save or review work before closing; do not treat terminal closure as proof of task completion.

### 3. Workdirs: examine work where it lives

Open the Control Room and choose a group; then open **Workdirs**. It aggregates group terminal working directories and task worktrees, rather than treating the entire home directory or disk as the project. Overly broad roots may be refused. Select a directory, browse the tree, and choose a file.

The preview panel supports multiple file tabs, pinning, context-menu actions and a compact status bar. Keep frequently consulted documents pinned; switch freely between files without throwing away an unsaved draft. Saving is explicit: choose Edit or a supported editing mode, make a change, select Save, inspect the proposed change, and confirm in the host. Canceling leaves the file unchanged. A conflicting, moved or read-only file may be refused instead of silently overwritten.

The close guard prompts for unsaved changes when the draft's own tab or relevant window is closed; it should not close unrelated windows or discard drafts. The final Windows package verified editing, saving, cancellation of close/quit with a draft, and closing an unrelated window. The separate Close All Windows action was not directly exercised.

### 4. What each preview format does

| Format | In-app capability | Limits |
| --- | --- | --- |
| Source / plain text | Syntax-aware view and confirmed text edit | Only files allowed by the core; conflicts and read-only files refused |
| Markdown | Render headings, lists, tables and fenced code; switch to source and edit | Links and images are text in this renderer; no external content loads. Unsaved source survives switching views. |
| CSV / TSV | Table, encoding selection, sort/filter, cell editing and confirmed save | Sort/filter change the view, not the file. Editable only for eligible UTF-8 files; other encodings, mixed line endings or oversized files are read-only. |
| XLSX / other supported spreadsheet files | Read-only sheet grid, headers, merged cells, formats, dates | Saved formula values only; no recalculation, no cell color/fill/border rendering, no editing. |
| DOCX / DOCM | Read-only local document rendering, headings, lists, tables, embedded images | No macro execution or external content loading; not Word-identical pagination. Old binary DOC not supported by this plugin. |
| PDF | Host's native web view can present the file; no separate PDF plugin | Earlier Windows real-machine rendering is recorded; final 2492 macOS PDF rendering was not individually verified. Not a PDF editor. |
| Images | Local image preview | Not an image editor. |

### 5. Stay informed without guessing

The Control Room retains group conversations, task states and resource observations. Screen stillness, tool silence and CLI hook events are evidence, not a diagnosis. A quiet worker may be thinking, running a build or waiting for you. Resource statistics help identify pressure on memory, CPU, swap and disk; they are measurements, not hard resource budgets.

Projects save layouts, directories and history so a workspace can be restored. They do not preserve arbitrary live processes or guarantee continuation of AI sessions. Use your CLI's own session-resume feature if supported.

## Screenshot and demo gallery

[Historical demonstration film (English)](https://lugia123.github.io/polter/?lang=en)

<p align="center"><a href="https://lugia123.github.io/polter/?lang=en"><img src="docs/poster-en.jpg" alt="Historical Polter demo poster" width="70%"></a></p>

The film and earlier screenshots document a prior interface, not the appearance of v0.11.2492. The images below are real-machine captures of the packaged v0.11.2492 release on macOS and Windows. Chat is demonstrated by the Windows capture.

### macOS release gallery

<p align="center"><a href="docs/screenshots/2492-macos-terminal.png"><img src="docs/screenshots/2492-macos-terminal.png" alt="Four terminal panes with supervisor flag" width="85%"></a><br>Four-pane terminal layout with the supervisor flag.</p>

<p align="center"><a href="docs/screenshots/2492-macos-control-room.png"><img src="docs/screenshots/2492-macos-control-room.png" alt="Control Room task and squad views" width="85%"></a><br>Control Room: task and squad information; see the Windows gallery for the actual Chat view.</p>

<p align="center"><a href="docs/screenshots/2492-macos-file-preview.png"><img src="docs/screenshots/2492-macos-file-preview.png" alt="Workdirs Markdown preview" width="85%"></a><br>Workdirs with a rendered Markdown file.</p>

<p align="center"><a href="docs/screenshots/2492-macos-stats.png"><img src="docs/screenshots/2492-macos-stats.png" alt="Performance and resource statistics" width="85%"></a><br>Performance and resource statistics.</p>

<p align="center"><a href="docs/screenshots/2492-macos-annotation.png"><img src="docs/screenshots/2492-macos-annotation.png" alt="Screenshot editor toolbar with red rectangle annotation" width="85%"></a><br>Screenshot editor with its toolbar and a real red rectangle annotation.</p>

### Windows release gallery

<p align="center"><a href="docs/screenshots/2492-windows-terminal.png"><img src="docs/screenshots/2492-windows-terminal.png" alt="Windows terminal" width="85%"></a><br>Windows terminal running on the packaged release.</p>

<p align="center"><a href="docs/screenshots/2492-windows-control-room.png"><img src="docs/screenshots/2492-windows-control-room.png" alt="Windows Control Room Chat with synthetic messages" width="85%"></a><br>Control Room Chat displaying synthetic demo messages actually sent in the app.</p>

<p align="center"><a href="docs/screenshots/2492-windows-tasks.png"><img src="docs/screenshots/2492-windows-tasks.png" alt="Windows queued task list" width="85%"></a><br>Tasks view showing queued demo tasks.</p>

<p align="center"><a href="docs/screenshots/2492-windows-stats.png"><img src="docs/screenshots/2492-windows-stats.png" alt="Windows resource statistics" width="85%"></a><br>Performance and resource statistics.</p>

<p align="center"><a href="docs/screenshots/2492-windows-file-preview.png"><img src="docs/screenshots/2492-windows-file-preview.png" alt="Windows Workdirs rendered PNG" width="85%"></a><br>Workdirs displaying a rendered PNG image, not just its filename.</p>

<p align="center"><a href="docs/screenshots/2492-windows-file-edit.png"><img src="docs/screenshots/2492-windows-file-edit.png" alt="Windows Workdirs with unsaved text edits" width="85%"></a><br>Editing a demo text file with unsaved changes (mixed-language UI: English and Chinese).</p>

<p align="center"><a href="docs/screenshots/2492-windows-file-edit-saved.png"><img src="docs/screenshots/2492-windows-file-edit-saved.png" alt="Windows Workdirs after saving text edits" width="85%"></a><br>The same file after saving; the status reads “已保存。” (Saved) in the mixed-language UI.</p>

<p align="center"><a href="docs/screenshots/2492-windows-annotation.png"><img src="docs/screenshots/2492-windows-annotation.png" alt="Windows exported rectangle annotation result, cropped region" width="245"></a><br>Supplement: exported result of a real GUI screenshot annotation action, showing a cropped region (245 × 530), not the complete editing interface.</p>

The annotation result does not establish Windows GUI annotation parity with macOS. A capture proving that cancelling the unsaved-changes dialog preserves the draft is not included.

### Capturing and annotating

The screenshot shortcut defaults to `⌘⇧0` on macOS and `Ctrl+Shift+0` on Windows. You can select a region or window; macOS also offers interactive text, arrow, box, number and mosaic annotations. Long capture can stitch scrolling content, but behavior depends on the application and permissions.

The alternate mouse trigger defaults to Command+Shift+click on macOS, Control+Shift+click on Windows. On macOS the click also reaches the application underneath; in Windows the matching click is intercepted. Change or disable this via `screenshot-mouse-trigger`. Windows input-method shortcuts may conflict with the keyboard trigger. The Windows region capture and rectangle annotation were verified through the GUI, not MCP `screenshot_annotate`; the full annotation tool set and parity with macOS remain unverified item by item.

Annotation metadata can accompany a captured image as text; it does not guarantee correct interpretation. Agent captures are stored locally under the configured screenshot directory; review pixels and any sidecar before sharing. For screenshot permissions, retention and agent access, see [Security](SECURITY.md#screenshots).

## Frequently asked questions

**My agent has no Polter tools.** Check that the intended CLI is installed and discoverable in Polter, its provisioning adapter is enabled, and `poltergeist-register-mcp` is enabled. Restart the agent session and ask it to call `me`. CLI settings can differ by version; see the [MCP reference](docs/mcp-terminal-control.md).

**My worker is silent. Is it stuck?** Not necessarily. Check screen content, hooks and resource state. If it is waiting for a permission decision, decide whether to approve; never equate idle time with a failure or success.

**How do I prevent a supervisor from answering prompts?** Set `poltergeist-may-authorise = false` or disable the per-terminal setting. Shield sensitive terminals; prompt settings are not a general isolation boundary. See [Security](SECURITY.md).

**Can I edit a spreadsheet or Word document?** No. XLSX and DOCX are read-only previews. For text, Markdown and eligible CSV, use Edit and confirm the proposed save. If save is refused, check permissions, conflicts, file movement and format limitations.

**Why is PDF blank?** PDF uses the host's native viewer, which can vary by platform and OS/runtime. Check that a simple local PDF renders; if not, use your usual PDF viewer and report the platform, release and document type.

**Does it run offline?** Local terminal operations and built-in file previews don't require a Polter cloud account. Your installed AI CLI, plugins and any explicitly network-enabled integrations may use network services. Local logs may contain sensitive content; check retention settings before sharing.

**Where can I report a problem?** Use [this fork's issues](https://github.com/Lugia123/polter/issues) and include release, OS, steps, and what actually happened. Do not post credentials, private transcripts, or vulnerability details publicly.

## What was checked for v0.11.2492

The archived release record identifies the source tag and records 6,827 passing Zig tests (33 skipped), 1,550 passing macOS logic tests in 142 suites, 121 passing release gates and three passing release-check cells. The packaged Windows app was exercised for chat, editing and saving, unsaved-change cancellation, and closing unrelated windows, as well as GUI region capture, rectangle annotation, PNG export and its JSON sidecar. The packaged macOS smoke test observed a shell, Control Room, group creation and page navigation in an isolated account; it did not check chat messages or file contents. Linux packages are not shipped. Tests and source inspection do not guarantee every feature on every machine.

## Further Reading

- [MCP terminal control](docs/mcp-terminal-control.md)
- [Security and safe use](SECURITY.md) · [Roadmap (including historical plans)](ROADMAP.md)
- [Historical README at the 2492 source snapshot](https://github.com/Lugia123/polter/blob/v0.11.2492/README.md): earlier comparison tables, marketing claims and screenshots remain in version history and are not evidence of current features or performance.
- [Issues](https://github.com/Lugia123/polter/issues) · [Contact](mailto:xugf@bestfunc.com)

Polter is distributed under the [MIT license](LICENSE). Thanks to the [LINUX DO](https://linux.do) community for feedback.
