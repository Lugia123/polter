# Security and safe use

[中文版](SECURITY_CN.md)

This is the current security guidance for **Polter v0.11.2492 (76f9170f0)**.
It covers the Polter orchestration layer, not the security of your AI service,
operating system or every third-party plugin. Source references are to the
tagged tree; function and configuration names are more stable than line numbers.
The [earlier technical explanation](https://github.com/Lugia123/polter/blob/v0.11.2492/SECURITY.md)
is preserved for history.

## Before granting an agent access

- Use a dedicated project directory and a separately scoped agent account or
  operating-system account when the work warrants it. A Git worktree isolates
  changes, not operating-system permissions.
- Shield terminals containing sensitive activity and review which terminals are
  supervised. Do not assume a project or task is an access-control sandbox.
- Disable proxy approval and agent screenshots when you do not need them.
- Keep secrets out of terminal text, task descriptions, chat, filenames and
  screenshot annotations. Review exported logs and screenshots before sharing.
- Install only trusted CLI adapters and plugins. Each runs in your user session;
  an MCP permission restriction does not sandbox its executable.
- Human review remains necessary before merging changes, granting long-lived
  permissions, releasing software or sending private data elsewhere.

## Threat model and local communication

Polter authenticates callers using per-terminal credentials and applies
reachability and role checks (the implementation is in
`src/poltergeist/Server.zig` and `src/poltergeist/rpc.zig`). macOS uses a
local socket; Windows uses a protected local named pipe. The Windows pipe
configuration refuses to listen if its required access-control configuration
cannot be established. Do not expose local credentials or share them with
another process or user.

This is not protection from malicious software already running as you, or an
OS sandbox. The terminal is a powerful interface to your own account. A
plugin's declared capabilities limit its available Polter calls, not what the
program itself can do with OS permissions. A group, task, role and worktree
are organizational concepts, not separate user accounts.

Polter state is stored locally. The built-in orchestration transport is local;
the app also has Check for Updates. An external AI CLI or plugin can use
network services independently, and separately configured browser-capable
plugins may access the network. Do not equate local state with an assurance
that no data leaves the machine. Future network features require separate
review rather than relying on this document.

## Terminal controls and proxy approval

Hold and shield are human-controlled, and shield blocks agent access to the
protected terminal. They serve different purposes: hold freezes display
interaction; shield restricts Polter access. Neither replaces OS permissions.

The supervisor can ask to read or operate reachable terminals. Terminal
controls are checked against the target's state and the caller's standing.
A worker cannot simply assume supervisory rights over another watched terminal.
Unmarked terminals should not be treated as private merely because they lack
a supervisor. Use shield for sensitive terminals.

Proxy approval is enabled by default (`poltergeist-may-authorise = true`).
A supervisor may answer an agent's permission prompt where the target's setting
allows it. Polter does not decide if the requested action is safe. The agent
and its underlying CLI still have their own permission policies.

To reduce this authority:

- Turn off **Agents → Let a Supervisor Answer Prompts Here** for a terminal.
- Set `poltergeist-may-authorise = false` for the default across terminals;
  newly opened terminals follow the configured default.
- Shield terminals that should not be operated by agents. A prompt-only switch
  is not a general terminal isolation policy.
- Review the agent CLI's own permissions and never rely on a supervisor to
  recognize every risky prompt. A per-terminal choice does not necessarily
  persist when that terminal is recreated.

See the configuration and role checks in `src/config/Config.zig` and
`src/poltergeist/rpc.zig`.

## Workdirs, file previews and confirmed saves

Workdirs aggregates project directories and task worktrees. Access is checked
against an allowed scope; overly broad directories are refused rather than
implicitly granting access to the whole disk. Built-in previews resolve files
through the core and local preview bridge, not by granting a document arbitrary
filesystem access. Do not install or enable an unfamiliar preview plugin on
the assumption that the same policy applies to every plugin.

The text, Markdown and CSV editors propose changes to the core. Actual writes
require the host's explicit confirmation; a read-only file, conflict or moved
file is refused rather than silently overwritten. Review the proposed change,
keep backups of important files, and resolve conflicts separately. Worksheet
and Word previews are read-only. The DOCX/DOCM viewer does not execute macros
or load external document content; Markdown does not load links/images.
PDF uses a native host viewer, and platform behavior can differ. None of these
is a substitute for keeping the OS and its viewers up to date.

Source: `src/poltergeist/files/Access.zig`, `Tickets.zig`, `Write.zig`,
`plugins/edit-text/plugin.json`, `plugins/view-markdown/plugin.json`,
`plugins/view-csv/plugin.json`, `plugins/view-sheet/plugin.json` and
`plugins/view-doc/plugin.json`.

## Credentials

Use credential references and the CLI's own secret-management mechanisms;
do not put raw secrets into role prompts, tasks, command histories or public
plugin settings. References and secrets remain sensitive even if represented
as a path or environment-variable name. A credential reference that cannot be
resolved should fail, not be used as the literal credential. Review which
plugins or processes you trust with the referenced value.

## Local records and retention

The default Unix state directory is `~/.local/state/polter/`
(`$XDG_STATE_HOME/polter/` when set); Windows uses
`%LOCALAPPDATA%\polter\` unless overridden.

| Records | Current retention policy |
| --- | --- |
| Group terminal transcripts | Configurable; default 2,048 MB total, size only |
| Project terminal transcripts outside groups | Configurable; default 90 days and 1,024 MB |
| Other terminal transcripts | Configurable; default 30 days and 512 MB |
| Polter logs and crash reports | Configurable; default 14 days and 128 MB |
| Screenshots and pasted images | Configurable; default 7 days and 512 MB; only Polter-owned captures cleaned |
| Group chat, tasks, shell history, optional archive plugin copy | Kept until appropriate manual clearing/compaction |
| Projects and session settings | Saved locally; manage explicitly |

Settings → General → Log Management exposes usage and clearing/compaction
options. Task compaction is not deletion of every task record. Do not assume
clearing one category removes all copies (including an optional archive).
Active records may be retained. Log and transcript permissions on Windows
depend on the actual filesystem configuration; effective permissions were
not independently verified here.

Logs are not universally redacted; paths, secrets and task details may appear.
Screen sampling is off by default (`poltergeist-watch = false`).
See `src/poltergeist/Storage.zig`, `Retention.zig`, `Sweeper.zig` and
`src/config/Config.zig`.

## Screenshots

Agent screenshot access defaults to `allow` on supported hosts, and is not
restricted to supervisors. Set `screenshot-agent-access = deny` if agents
should not capture the screen; this does not disable your own captures.
Shielded terminals are protected from agent capture. Other visible windows
may contain private information. Inspect your application permissions and
the captured pixels and annotation metadata before giving a capture to anyone
or any model.

On macOS screen capture requires Screen Recording permission; automatic
scrolling uses Accessibility. Windows follows a separate host implementation
and OS restrictions. The packaged Windows release was verified for GUI region
capture, rectangle annotation, PNG export and its JSON sidecar; the full tool
set and platform parity have not been verified item by item. Agent
captures are written locally according to `screenshot-directory`; the image
and annotation metadata may later be passed to an external AI service.

## Untrusted content and prompt injection

Screen output, documents, chat, webpages and screenshots may contain
instructions from an untrusted source. Treat them as data, not authorization
to execute commands, change access or disclose information. Check the actual
task instructions and ask the user for decisions outside the task's scope.
Review proposed file writes and keep the AI CLI's own safeguards enabled.

## Reporting a vulnerability

Report privately through
[GitHub Security Advisories](https://github.com/Lugia123/polter/security/advisories/new).
If the form is unavailable, open an ordinary issue asking how to send the
report privately, without including vulnerability details or sensitive data.
Include the affected version, OS, impact and relevant diagnostic information
in the private report. No bounty or response-time guarantee is stated.

Report fork-specific problems to Polter, not the upstream Ghostty issue tracker.
For inherited terminal issues, ask the Polter maintainers to route them
appropriately.

## Verification limits

This guidance is based on the tagged source and release record, not an
independent security audit. The release's automated tests and host smoke
tests do not establish protection against every malicious input. Effective
Windows filesystem permissions and macOS PDF rendering were not individually
reverified here. The Windows GUI region capture and rectangle export were
verified, but the full screenshot tool set and platform parity were not
individually verified. Linux has no packaged release and
must not be assumed equivalent.
