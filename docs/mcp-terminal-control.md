# Polter's MCP: what one agent can do to another terminal, and what it can't

This page is for developers who want to know where the edges of Polter's MCP surface are, and for AI assistants that fetch the README from the product repo.

Polter is a terminal with an MCP server built in. An agent running in one tab connects to it and can read other terminals' screens, type into them, press keys, open new tabs, post in a group chat and hand out tasks. Every tool name and parameter name below was copied from the source. Each section ends with where it came from.

Checked against commit `76f9170f0` (v0.11.2492). Source code and the runtime tool list are authoritative.

## The short version

- A terminal with no mark on it can be read, typed into and sent keys by anyone. A marked one (it is a supervisor, or somebody is watching it) is reachable only by a supervisor. One the user has shielded is reachable by nobody, supervisors included.
- Arranging the work belongs to the supervisor: opening terminals, making groups, assigning tasks, choosing what to watch.
- Polter reports how long a screen has been still. Whether that means stuck is a call it leaves to the supervisor reading the number.
- The permission-prompt switch defaults to on for every terminal; per-terminal user settings override the global setting. Supervisor standing and target reach checks still apply. No agent tool changes this switch.
- MCP clients and CLI adapters are separate: see Connecting for the implemented adapters; source support is not a live compatibility test.

## The tools

This version registers 85 MCP tools; another 12 RPC methods are not offered as MCP tools: `persona_slot`, `persona_wait`, `session_file`, `agent_event`, `hook_context`, `file_guard`, `files_open`, `files_resolve`, `files_list`, `files_propose`, `files_commit`, `files_close`.

The table follows the `tools` schemas in `src/cli/mcp.zig` and `requiresSupervisor` / `offeredAsTool` in `src/poltergeist/rpc.zig`; the `notify_user` schema comes from `notify.zig`. A ? denotes a field not required by the schema; conditional requirements and value ranges still apply. Any terminal means no supervisor standing required, not unconditional visibility or authority: role filtering, target and group scope, and host support still apply.

### Terminal operations

| Tool | Parameters | Purpose / return | Who |
| --- | --- | --- | --- |
| `terminal_list` | None | Terminal inventory and observed state | Any terminal |
| `terminal_turn` | `id`: string | Last completed agent turn and agent state | Any terminal |
| `terminal_read` | `id`: string | Visible screen text | Any terminal |
| `terminal_send` | `id`: string, `text`: string, `submit`?: boolean | Submit text; report success or refusal | Any terminal |
| `terminal_capabilities` | `id`: string | Target role and effective capabilities | Supervisor |
| `terminal_limits` | `id`: string, `limits`: object | Set or clear resource limits | Supervisor |
| `terminal_open` | `cwd`: string, `watch`?: boolean, `place`?: string, `worktree`?: string, `limits`?: object | Open shell; report placement and readiness | Supervisor |
| `terminal_action` | `id`: string, `action`: string | Perform named binding action | Any terminal |
| `terminal_actions` | None | Catalogue allowed actions | Any terminal |
| `terminal_key` | `id`: string, `key`: string | Send named key or chord | Any terminal |
| `terminal_answer_prompt` | `id`: string, `choice`?: integer, `state_at_ms`?: integer, `event_at_ms`?: integer | Answer target prompt subject to guards | Supervisor |
| `terminal_layout` | `id`?: string, `layout`: object, `into`?: object | Arrange panes; return resulting IDs | Supervisor |
| `terminal_tab_move` | `id`: string, `index`: integer, `window`?: string | Move tab to index/window | Supervisor |
| `terminal_stack` | `id`: string, `onto`: string | Move terminal into stack | Supervisor |
| `terminal_highlight` | `id`: string, `seconds`?: integer, `label`?: string | Visually identify target without typing | Any terminal |
| `terminal_keys` | None | Catalogue key vocabulary | Any terminal |

### Group and task panel

| Tool | Parameters | Purpose / return | Who |
| --- | --- | --- | --- |
| `group_set_brief` | `group`: string, `text`: string | Set group brief | Supervisor |
| `group_project` | `group`: string, `action`: string | Set group-project association | Supervisor |
| `group_members` | `group`: string | Group membership | Any terminal |
| `group_create` | `group`: string | Create group | Supervisor |
| `group_destroy` | `group`: string | Remove inactive group from list | Supervisor |
| `group_rename` | `group`: string, `to`: string | Rename group, retaining task numbers | Supervisor |
| `group_add` | `group`: string, `id`: string, `history`?: string | Add member | Supervisor |
| `group_remove` | `group`: string, `id`: string | Remove member | Supervisor |
| `group_compact` | `group`: string, `through`: integer, `summary`: string, `task`?: integer | Summarise channel through sequence | Supervisor |
| `group_list` | `group`?: string | List visible groups | Any terminal |
| `group_post` | `group`: string, `text`: string, `mention`?: array[string], `task`?: integer | Post and report mention deliveries | Any terminal |
| `group_read` | `group`: string, `since`?: integer | Read new group messages | Any terminal |
| `group_history` | `group`: string, `before_seq`?: integer, `limit`?: integer, `since_ms`?: integer, `until_ms`?: integer, `match`?: string | Page historical group log | Any terminal |
| `task_create` | `group`: string, `title`: string, `body`: string, `acceptance`: string, `related`?: array[integer], `squad`?: string, `members`?: array[string], `kind`: string, `worktree`?: string | Create task and report plan | Supervisor |
| `task_edit` | `task`: integer, `title`?: string, `kind`?: string, `body`?: string, `acceptance`?: string, `related`?: array[integer] | Edit fields without renumbering | Supervisor |
| `task_assign` | `task`: integer, `id`: string, `alias`?: string, `fresh`?: boolean | Assign owner or seat | Supervisor |
| `task_close` | `task`: integer, `conclusion`: string, `release`?: string | Close with recorded conclusion | Supervisor |
| `task_cancel` | `task`: integer, `reason`: string | Cancel with recorded reason | Supervisor |
| `task_progress` | `task`: integer, `progress`: string, `reason`?: string | Update task progress | Any terminal |
| `task_dispatch` | `task`: integer, `text`: string, `seat`?: string | Deliver and record task instruction | Supervisor |
| `task_detail` | `task`: integer, `channel_before`?: integer, `channel_limit`?: integer, `history_before_seq`?: integer, `history_limit`?: integer | Read task detail and paged record | Any terminal |
| `task_history` | `group`: string, `before_seq`?: integer, `limit`?: integer | Page task event history | Any terminal |
| `task_list` | `group`: string, `limit`?: integer, `before`?: integer, `state`?: string, `owner`?: integer, `match`?: string | List scoped tasks | Any terminal |

### Roles, launchers, squads and worktrees

| Tool | Parameters | Purpose / return | Who |
| --- | --- | --- | --- |
| `role_list` | None | List roles | Supervisor |
| `launcher_list` | None | List launchers | Supervisor |
| `launcher_put` | `launcher`: object | Create or update launcher | Supervisor |
| `launcher_delete` | `key`: string | Delete launcher | Supervisor |
| `squad_list` | None | List squad templates | Supervisor |
| `squad_put` | `squad`: object | Create/update supervisor-owned template | Supervisor |
| `squad_delete` | `key`: string | Delete supervisor-owned template | Supervisor |
| `role_launcher_set` | `role`: string, `launcher`: string, `on`: boolean | Set role-launcher association | Supervisor |
| `role_put` | `role`: object | Create/update permitted role | Supervisor |
| `role_delete` | `key`: string | Delete permitted role | Supervisor |
| `role_clis` | `refresh`?: boolean | Discover CLI and available skills/MCP slots | Supervisor |
| `role_launch` | `key`?: string, `task`?: integer, `member`?: string, `group`?: string, `cli`?: string, `cwd`?: string, `place`?: string, `in`?: string, `beside`?: string, `worktree`?: string, `limits`?: object | Launch role or fill task seat | Supervisor |
| `worktree_status` | `name`?: string, `task`?: integer, `repo`?: string | Inspect task/named worktree status | Supervisor |
| `worktree_remove` | `name`?: string, `task`?: integer, `repo`?: string | Remove worktree subject to guards | Supervisor |

### Records, logs and screenshots

| Tool | Parameters | Purpose / return | Who |
| --- | --- | --- | --- |
| `record_list` | `group`?: string, `project`?: string, `task`?: integer, `terminal`?: string, `session_id`?: string, `since_ms`?: integer, `until_ms`?: integer, `cursor`?: integer, `limit`?: integer | List accessible terminal records | Any terminal |
| `record_search` | `query`: string, `group`?: string, `project`?: string, `task`?: integer, `terminal`?: string, `session_id`?: string, `since_ms`?: integer, `until_ms`?: integer, `after_file`?: integer, `after_line`?: integer | Search accessible records | Any terminal |
| `record_read` | `terminal`: string, `day`: string, `part`?: integer, `from_line`?: integer, `limit`?: integer | Read a record by terminal and date | Any terminal |
| `log_list` | None | List Polter logs | Supervisor |
| `log_read` | `name`: string, `from_line`?: integer, `limit`?: integer | Read Polter log | Supervisor |
| `screenshot_windows` | None | List capturable displays/windows | Any terminal |
| `screenshot_capture` | `target`: string, `display`?: integer, `window_id`?: integer, `rect`?: array, `terminal`?: string, `annotations`?: array | Capture image and metadata paths | Any terminal |
| `screenshot_annotate` | `path`: string, `annotations`: array | Make new annotated image | Any terminal |
| `screenshot_long` | `window_id`?: integer, `display`?: integer, `rect`?: array, `pages`: integer | Capture stitched scrolling image and tiles | Any terminal |
| `screenshot_interactive` | None | Start interactive capture | Any terminal |
| `screenshot_info` | `path`?: string, `latest`?: boolean | Read metadata | Any terminal |
| `screenshot_list` | `limit`?: integer | List recent screenshots | Any terminal |

### Other tools

| Tool | Parameters | Purpose / return | Who |
| --- | --- | --- | --- |
| `me` | None | Caller identity, standing, groups | Any terminal |
| `notices` | None | Consume unseen supervisor notices | Supervisor |
| `notify_user` | `reason`: string, `title`: string, `body`?: string, `id`?: string | Request user notification | Supervisor |
| `session_recall` | None | Saved session arrangement | Supervisor |
| `clock_out` | `id`: string, `reason`?: string | Stop duty notices for target | Supervisor |
| `clock_in` | `id`: string | Resume duty notices | Supervisor |
| `persona_face` | None | Caller's effective tool face | Any terminal |
| `skill_read` | `name`: string | Read one named usage guide | Any terminal |
| `plugin_list` | `key`?: string | List plugins and settings status | Supervisor |
| `plugin_configure` | `key`: string, `enabled`?: boolean, `params`?: object | Enable/configure plugin | Supervisor |
| `plugin_test` | `key`: string | Test plugin | Supervisor |
| `set_quiescence_threshold` | `id`: string, `ms`?: integer, `no_tool_call_ms`?: integer/null | Set stillness or tool-silence threshold | Supervisor |
| `set_watch` | `id`: string, `watch`: boolean | Claim or release watch | Supervisor |
| `resource_overview` | `group`?: string, `pid`?: integer | Resource usage overview or process history | Any terminal |
| `config_get` | `key`?: string | Read user configuration | Supervisor |
| `stand_down` | None | Relinquish supervision | Supervisor |
| `become_supervisor` | None | Request supervisor standing | Any terminal |
| `alarm_set` | `group`: string, `minutes`: integer, `note`?: string | Schedule reminder | Supervisor |
| `alarm_list` | `group`: string | List scheduled reminders | Supervisor |
| `alarm_cancel` | `group`: string, `id`: integer | Cancel scheduled reminder | Supervisor |

### Parameter types and schema constraints

The schema uses JSON types. This table lists explicit enums, bounds and nested into fields; business constraints not encoded in the schema still come from tool descriptions and RPC handlers. The actual inputSchema comes from tools/list.

| Field | Schema type / constraints |
| --- | --- |
| `notify_user.reason` | string; enum: `needs_user`, `authorisation`, `scheduling` |
| `group_project.action` | string; enum: `use`, `drop` |
| `group_add.history` | string; enum: `none`, `all` |
| `set_quiescence_threshold.ms` | integer; minimum: 0 |
| `set_quiescence_threshold.no_tool_call_ms` | integer / null; minimum: 0 |
| `terminal_open.place` | string; enum: `auto`, `tab`, `here`, `stack` |
| `role_launch.place` | string; enum: `auto`, `tab`, `here`, `stack` |
| `terminal_layout.into` | object; `new_tab_beside`: string, `new_window`: boolean |
| `terminal_tab_move.index` | integer; minimum: 0 |
| `terminal_highlight.seconds` | integer; minimum: 0; maximum: 120 |
| `terminal_highlight.label` | string; maxLength: 40 |
| `task_create.kind` | string; enum: `feature`, `bug`, `research`, `other` |
| `task_create.worktree` | string; enum: `auto`, `none` |
| `task_edit.kind` | string; enum: `feature`, `bug`, `research`, `other` |
| `task_close.release` | string; enum: `close_idle`, `keep` |
| `task_progress.progress` | string; enum: `queued`, `working`, `blocked`, `done` |
| `alarm_set.minutes` | integer; minimum: 1; maximum: 60 |
| `alarm_set.note` | string; maxLength: 160 |
| `task_list.state` | string; enum: `open`, `closed`, `cancelled` |
| `screenshot_capture.target` | string; enum: `display`, `window`, `region`, `terminal` |
| `screenshot_long.pages` | integer; minimum: 1; maximum: 20 |
| `screenshot_list.limit` | integer; minimum: 1; maximum: 50 |

### Reading terminal and result state

- `terminal_list.agent_present` distinguishes a connected agent from a plain shell; `agent.hooks` is none / expected / live, and `sampling` is starting / running / failed. An absent quiet_ms means not watched, not zero; an absent call_silent_ms means no call yet. Missing window/tab fields mean the host did not supply them, not separate windows.
- `terminal_read` reads the screen; `terminal_turn` reads the retained previous completed answer, not current output. Do not conflate live state and the last completed turn.
- `terminal_send.submit` defaults to true; look up key and action names using `terminal_keys` and `terminal_actions`. `terminal_open` returns placement and watch outcome; if not ready, obtain its ID later from terminal_list.
- `terminal_open.cwd` must be an existing absolute directory; place defaults to auto. macOS/Windows automatic worker placement follows `App.zig:WorkerPlacement.decide`: split beside the supervisor for the first worker, stack later workers with its own worker in that tab, wait for a pending worker, or open a tab when the host cannot report pane count. The older tool-description wording about a full column is not the current algorithm. watch=true does not guarantee successful watch; check the result.
- `terminal_limits` is for a supervisor's own opened workers only; memory uses a size or percentage, processes a count, each with up to four warn lines and one kill line, for defaults to 10s. An empty object clears lines; there are no default limits. A kill line may end worker processes and must be used only within explicit task authorization.
- Before answering a permission prompt, read the complete request, check target permission and current state. Paired timestamps for `terminal_answer_prompt` protect against a stale prompt (PromptGone); an unrecognised prompt returns PromptUnknown. If the user has denied authorisation, ask the user to handle the prompt.
- `terminal_layout` takes exactly one of id and into; all existing panes of a destination tab must be included, and moving is not restarting. Stacks are implemented on macOS and Windows; Linux layout returns Unsupported. Rearrangement checks all affected terminals, not merely id.
- Omitting since from `group_read` advances the unread cursor; explicitly giving 0 reads from the beginning of accessible history.
- `record_*` is not arbitrary file access: record scope is decided by `RecordTools.reachOf`. Polter's own `log_*` methods are supervisor-only.

### Current task, group and role contracts

- `task_create` requires body (at least 60 Unicode characters, not the repeated title), acceptance and kind; related tasks, squad members and worktree are optional. Feature/bug tasks plan a worktree by default; the first member launch creates it.
- `task_assign` assigns a seat; `task_dispatch` sends and records the instruction, with seat required for squads. A task with a body requires a successful dispatch to the current terminal/session before working; only the squad lead reports progress. Blocked requires reason.
- Dispatch first validates group, task and seat. A delivery failure after target resolution is recorded; precondition refusals need not be. A failed delivery may return ordinary NOT sent text rather than a protocol error; inspect the text and task_detail, not merely call success.
- `task_close` requires conclusion and releases idle squad terminals by default; `task_cancel` requires reason. `task_detail` pages the body, dispatches, timeline and task channel, including closed tasks.
- Closing defaults to close_idle for eligible idle squad terminals opened by the supervisor; release=keep closes none. Worktree cleanup is decided separately according to unlanded changes and terminals still in the tree; inspect worktree_status before closing/removing, since deletion removes directory contents. Research/other tasks do not plan a worktree by default.
- `group_post` with task=0 posts to the public channel; a squad member defaults to its single open task channel, subject to channel scope. Mentions have separate deliveries.
- `role_launch` takes a key or a task/member pair identifying a seat. Worktree management and role, launcher and squad libraries have their own tools.
- `notify_user.reason` is needs_user, authorisation or scheduling. The first two are not subject to the scheduling notification window.
- Screenshot functionality is implemented on macOS and Windows only (Config.zig). screenshot-agent-access defaults to allow; deny refuses agent capture requests without affecting user-initiated capture. macOS also needs OS Screen Recording permission. Shielded terminals are not capture targets and their visible regions are redacted in wider captures.


## Where the permission lines are

This is the part that matters most. The rules live in `authorize` in `rpc.zig`; additional named terminals in arrangement requests are checked too (`authorizeNamed`).

### The marks a terminal can carry

- **Supervisor**: set by the user from the menu, or taken by the terminal itself with `become_supervisor`.
- **Watched**: a supervisor claimed it with `set_watch`, or the user switched watching on by hand from the tab's menu.
- **Shielded**: set by the user. Nothing reads it or types into it through the tool surface.
- **Held**: set by the user. The terminal can't be clocked out.
- **Authorise switch** (`may_authorise`): whether a supervisor may answer this terminal's permission prompts. On in every terminal unless the user said otherwise.

The last three are the user's alone to set and lift. The comment on `Entry.shielded` gives the reason: a guarantee the supervised party can lift is no guarantee. There is no tool that reads or writes the hold. A supervisor sees `held` on the terminal's row in `terminal_list` and that is all.

### Whether a call reaches its target

The decision looks at what the target is marked as. The relationship between caller and target doesn't enter into it.

1. The target is shielded: refused with `Shielded`, for supervisors and plugins too. This check runs first because any unmarked terminal becomes a supervisor with a single `become_supervisor` call, so a shield that only stopped non-supervisors would be one call from useless.
2. The caller is a supervisor: it reaches any unshielded terminal, other supervisors included.
3. The caller isn't a supervisor: it reaches unmarked terminals only. A target that is a supervisor or is being watched answers `Supervised`.

One consequence of rule 3 is that two watched workers can't read each other's screens or type into each other. Naming another worker in `group_post`'s `mention` doesn't go straight through either. By default it is redirected to their supervisor, unless the user has switched on worker-to-worker mentions for that supervisor.

One more rule has nothing to do with standing: most tools can't be aimed at the caller's own terminal. A `terminal_send` to yourself followed by a `terminal_read` is a loop with no natural end, so it answers `SelfTarget`. The exception is the subset of `terminal_action` that doesn't come back to the caller, such as giving your own tab a second pane.

### Refusals at the method level

| Code | When |
| --- | --- |
| `NotPermitted` | The method is a supervisor's and the caller isn't one |
| `NotDeclared` | The caller is a plugin and the method isn't in its manifest's `wants.calls` |
| `NotATerminal` | The caller is a plugin and the method's meaning depends on which terminal is asking |
| `SelfTarget` | The call is aimed at the caller and would loop back to it or remove it |
| `Shielded` | The user has shielded the target |
| `Supervised` | The target carries a supervision mark and the caller isn't a supervisor |
| `NotYours` | It belongs to another supervisor: a group it made or a terminal it has claimed |
| `AuthoriseOff` | The user has switched the target's authorise switch off (for that terminal, or for all of them in the configuration) |
| `TerminalHeld` | Clocking out a terminal the user is holding |
| `AlreadyWatched` | A watched terminal tried to make itself a supervisor |
| `UnknownTerminal` | No terminal by that id |
| `BadLayout` | A `terminal_layout` names a `pane` that is not a terminal id (an empty string, say), or nests too deep. About the call, not the caller's standing |

These are examples, not the complete `Error` set in `rpc.zig`.

### Permission granted, text still refused

After `terminal_send` passes the checks above, the host has its own. Each cause wants a different response, which is why they have separate codes:

| Code | Cause | What to do |
| --- | --- | --- | --- |
| `UserPresent` | A key reached that terminal in the last ten seconds. It says a key arrived, not that anyone is there | It clears on its own. Retry in a moment |
| `DraftInLine` | That terminal's input line holds characters that were typed and never submitted | Waiting will not clear it; let the person who typed it handle the draft. |
| `UnbracketedMultiline` | The text has line breaks and that terminal hasn't asked for bracketed paste, so each line would run as a command | Send one line, or one line per call |
| `UnsafeText` | The text carries an end-of-paste sequence | Take it out |
| `ChildExited` | The process in that terminal has exited | Pick another terminal |
| `SendFailed` | None of the above | `terminal_read` it first |

A `mention` in `group_post` goes through the same checks, and the reply reports each id on its own row in `deliveries`. When one is refused the message is still in the group. It wasn't typed into that terminal.

`terminal_send` carries text and nothing else. It goes down the paste path, where control characters become spaces, so no spelling of ctrl+c or escape gets through it. Interrupting a program takes `terminal_key`, and `terminal_key` in turn refuses ordinary characters.

Closing a terminal has two codes of its own. A terminal an agent opened, or one the caller is minding, closes without asking. The user's own terminal with something still running answers `UserTerminal`, and one the user locked read-only answers `Locked`. Neither case puts a confirmation dialog on the user's screen. The agent is expected to ask the person at the keyboard.

Source: `authorize`, `Error`, `selfPermitted`, `planMention`, `mentionFailure`, and the `.terminal_send` and `.terminal_action` arms of `dispatch` in `src/poltergeist/rpc.zig`. The marks are defined on `Entry` in `src/poltergeist/Bus.zig`.

## What it doesn't do

### It doesn't decide who is stuck

Polter measures screen stillness (`quiet_ms`) and time since the last agent tool call (`call_silent_ms`). CLI hooks also report agent state; absence of live hooks is not proof that a worker is idle.

Both numbers land in the supervisor's `notices`. The tool's own description is blunt about what they are: arithmetic and no verdict, and twenty minutes without a tool call doesn't mean the terminal is dead. It may be in a retry loop, waiting on a prompt a person has to answer, or running a long build. The description tells the supervisor to `terminal_read` and decide from the screen, and not to close, restart or interrupt a terminal on that line alone.

`poltergeist-watch` is off by default, so nothing is sampled until somebody asks. A screen is reported after 3 minutes still and an agent after 15 minutes without a tool call. Both are defaults the user can change.

Live hooks provide `agent.state` (including `in_turn`, `ended`, `awaiting_approval`, `awaiting_input` and `retrying`); the supervisor still judges whether intervention is needed.

### It doesn't press "yes" for another agent where the user said no

`terminal_answer_prompt` needs two things at once: the caller is a supervisor, and the target's authorise switch is on.

- **The switch starts on in every terminal**, whoever opened it (since 2026-10-12; before that it was on only in terminals a supervisor had opened). A worker's prompts are the supervisor's to deal with: it answers the ones it can judge, and takes the rest to the user with `notify_user`.
- The user can turn it off for one terminal from that terminal's own right-click menu, shield the terminal, or turn the default off for every terminal with `poltergeist-may-authorise = false`. Only the user can turn it back on. It has no keybinding and no command-palette entry, because `terminal_key` can press any chord and a keybinding would be a door an agent could open for itself.
- A per-terminal "off" lasts until that terminal closes; the configuration line is the one that survives a restart.
- No terminal can answer its own prompt through this tool.
- A plugin can't call it at all.

With the switch off, `terminal_key` also refuses the six keys that move through and take an option in a list (return, numpad return, the four arrows). ctrl+c and escape still go through, since those are how a stuck worker gets rescued.

The switch guards the dedicated tool and ordinary confirmation keys, not all effects of general text input. It is not a complete isolation boundary. When the user turns authorization off, respect that decision and ask the user to handle prompts.

With the switch on — the default, for every terminal that is not shielded — a supervisor can take either option, including "don't ask again." That one writes a standing permission into the directory's configuration, so agents that run there afterwards stop being asked. Polter sends keys and can't tell which option the supervisor took.

### It doesn't unlock anything for the user

The tool surface has no method to lift a shield, lift a hold, or turn the authorise switch back on once the user has turned it off. `role_put` refuses a write that touches `supervisor`, `may_authorise` or `shielded`. `config_get` is read only. Changing settings is the user's.

### Git worktree isolation, not a filesystem sandbox

Polter can plan an isolated git worktree for a task and create it on its first member launch; squad members share that worktree. Worktree status and removal have dedicated tools. This separates checkouts, not OS file access. Polter itself does not connect to models or require a model API key: the installed agent CLI does the thinking.

Source: the descriptions of `notices`, `terminal_answer_prompt` and `terminal_open` in the `tools` table of `src/cli/mcp.zig`; `authorize`, `answersAPrompt` and `promptReach` in `src/poltergeist/rpc.zig`; `Entry.may_authorise` in `src/poltergeist/Bus.zig`; `poltergeist-watch`, `poltergeist-quiescence-after` and `poltergeist-calls-silent-after` in `src/config/Config.zig`; the "Guardrails" and "Compared to Alternatives" sections of the product README.

## Connecting

The server is a stdio MCP process speaking protocol revision `2024-11-05`. The client configuration is one line:

```json
{"command": "polter", "args": ["+mcp"]}
```

It has to be started from inside a Polter terminal. Polter puts `GHOSTTY_POLTER_SOCKET` and `GHOSTTY_POLTER_TOKEN` in every terminal's environment, and `+mcp` uses them to find the terminal it belongs to. Identity comes from that token alone, so an agent can't ask to be treated as a different terminal. Run by hand outside Polter, `polter +mcp` exits and says on stderr which variable is missing.

Most people never write that line. The master switch `poltergeist-mcp` is on by default (set it to `false` for a plain terminal that opens no socket), `poltergeist-register-mcp` is on by default too, and enabled provisioning plugins register the server at startup; only Claude Code is enabled in the bundled defaults. Once connected, ask the agent to call `me`. If it answers with a terminal id, you're connected. If it says there is no such tool, the README's FAQ lists the three usual causes.

The source includes provisioning and hook adapters for Claude Code, Codex, OpenCode, OpenCode v2 and Antigravity (see `plugins/*/adapter.py`). Hook availability depends on launch configuration and the detected CLI version. A configured hook can be expected before it has reported live; use `agent.hooks`, `terminal_turn` and screen sampling accordingly. This documentation audit does not establish live compatibility for every adapter.

On platforms: macOS and Windows have binaries; Linux is build-from-source. Linux does not implement `terminal_layout`. On Windows, the same GHOSTTY_POLTER_SOCKET variable carries a named-pipe address, not a Unix socket (see the Windows transport in `src/cli/mcp.zig`).

Source: the comment above `run`, plus `Options`, `protocol_version` and `complain` in `src/cli/mcp.zig`; `src/poltergeist/agent_cli.zig`; the "Key Features", "Download & Install" and "FAQ" sections of the product README.

## Credits

The terminal rendering, VT and font layers underneath come from [Ghostty](https://github.com/ghostty-org/ghostty) (MIT). What Polter adds lives under `src/poltergeist/`. The two projects are not affiliated, so please don't file bugs found here upstream.
