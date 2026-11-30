# Developer documentation (English)

> Current index baseline: `76f9170f0` (v0.11.2492).
> How to check: `git log -1 --format='%H %h %ad %s'`

These documents are for **people working in this repository**, coding agents
included. They are not an end-user manual; the user-facing configuration
reference lives on the upstream Ghostty site.

**The code is always the authority.** Documentation lags behind it and can
point at the wrong line number after a refactor. Where a document and the
source disagree, the source wins — and while you are there, update the commit
stamp at the top of the document.

## Current references (v0.11.2492)

The source baseline is `76f9170f0`. Chinese and English references coexist; historical measurements keep their original versions.

| English | Chinese | Scope |
| --- | --- | --- |
| [MCP reference](../../docs/mcp-terminal-control.md) | [中文](../../docs/mcp-terminal-control_CN.md) | All 85 registered tools, parameter types, constraints and permissions |
| [Operating notes](../tools.md) | [中文](../tools_CN.md) | Common tools, not an exhaustive inventory |
| [Development preview manual](preview-manual.md) | [中文](../preview-manual.md) | Build, run and debugging; follow repository AGENTS.md |
| [Architecture](architecture.md) | [中文](../architecture.md) | Ghostty core, Polter supervision layer and native hosts |
| [Glossary](GLOSSARY.md) | — | Shared vocabulary |
| — | [Per-file audit](../audit-v0.11.2492.md) | Source evidence and static verification, with limits |

The Chinese index is [../README.md](../README.md). Prefer source over either translation.
The Chinese [Poltergeist index](../poltergeist/README.md) links to task records v2, roles, squads, plugins and preview/editing. Its design history is not a current feature-gap list. Windows development and historical readings are in [design](../windows/design.md), [development](../windows/development.md) and [status](../windows/status.md).

## Where to start

- First time here, want to get it running → [`preview-manual.md`](preview-manual.md)
- Want to understand how a keypress becomes a character on screen →
  [`architecture.md`](architecture.md)
- Working on escape-sequence parsing, screen data structures or libghostty-vt →
  [`../terminal-core.md`](../terminal-core.md) (Chinese)
- Working on drawing, shaders, fonts or glyphs →
  [`../rendering-and-font.md`](../rendering-and-font.md) (Chinese)
- Working on the macOS or GTK side, configuration or keybindings →
  [`../platform-and-config.md`](../platform-and-config.md) (Chinese)
- Working on Poltergeist, the multi-agent supervision layer →
  [`../poltergeist/README.md`](../poltergeist/README.md) (Chinese)

## Relationship to the rest of the repository

- The root [`AGENTS.md`](../../AGENTS.md) (`CLAUDE.md` is a symlink to it) is
  the entry index for agents. It carries only the shortest path and points at
  `dev-docs/` for everything else. It is in English.
- [`CONTRIBUTING.md`](../../CONTRIBUTING.md) says which half of this tree is
  this fork's and which half is upstream Ghostty's, and states the one design
  rule. English.
- Subdirectories carry their own `AGENTS.md`, whose rules apply to that subtree:
  [`macos/AGENTS.md`](../../macos/AGENTS.md),
  [`src/benchmark/AGENTS.md`](../../src/benchmark/AGENTS.md),
  [`src/inspector/AGENTS.md`](../../src/inspector/AGENTS.md),
  [`src/terminal/c/AGENTS.md`](../../src/terminal/c/AGENTS.md),
  [`src/terminal/snapshot/AGENTS.md`](../../src/terminal/snapshot/AGENTS.md),
  [`src/terminal/compress/AGENTS.md`](../../src/terminal/compress/AGENTS.md),
  [`src/terminal/apc/glyph/AGENTS.md`](../../src/terminal/apc/glyph/AGENTS.md),
  [`test/fuzz-libghostty/AGENTS.md`](../../test/fuzz-libghostty/AGENTS.md).
  Read the nearest one before editing.
