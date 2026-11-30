# Contributing to Polter

Polter is a local multi-agent terminal workspace, forked from [Ghostty](https://github.com/ghostty-org/ghostty). Before
anything else, the split, because it decides where your change should go:

| | |
| --- | --- |
| The terminal itself — rendering, fonts, escape sequences, keybindings, configuration, `libghostty` | **Inherited from Ghostty.** Report issues in this fork first; maintainers will determine whether they belong upstream. Do not file against the upstream tracker under this project’s name. |
| Supervising & Vibe Studio layer — `src/poltergeist/`, MCP server & tools, the group chat TUI (`src/cli/chat.zig`), the task panel, resource telemetry (`resource_overview`), the AI screenshot engine, workdirs & file browser, roles/launchers, the plugin host, `plugins/`, `windows/` | **This fork's.** Here. |

If you are not sure, open an issue using the issue tracker linked in [the README](README.md#further-reading) and ask. Security reports should use the private channel in [SECURITY.md](SECURITY.md).

## Getting set up

Use Zig 0.16.0 (see `build.zig.zon`). Start with the
[preview manual](dev-docs/preview-manual.md), [architecture](dev-docs/architecture.md)
and [AGENTS.md](AGENTS.md); read any nested AGENTS.md for your subtree.

For routine changes, use a targeted test filter and a baseline:

```sh
taskpolicy -b nice -n 19 tools/zig-test-watchdog -- zig build test -j4 -Dtest-filter=zz-nothing --summary all
taskpolicy -b nice -n 19 tools/zig-test-watchdog -- zig build test -j4 -Dtest-filter='<name>' --summary all
```

These examples are for macOS; on other systems use the equivalent low-priority
execution available there. Compare the counts: an unmatched filter still runs
baseline tests and may exit successfully. A filtered test does not compile all
unselected tests. For a relevant core build, follow the documented build
ownership rules; a development worker should not cold-build the whole app.
Full tests and release gates are reserved for release/integration,
and a shared tree must not be modified during a build. Format only changed files
with the appropriate formatter.

For documentation changes, check both language versions, links, examples,
platform differences, and the source/release baseline. No private user records
or fabricated screenshots should be used in examples.

## What a good change looks like here

This codebase has an unusual amount of prose in it, and that is deliberate.

**Say why, not just what.** A comment that repeats the code earns nothing. A
comment that says what was tried first and why it did not work stops the next
person from putting it back. Most of the comments here are of the second kind;
please write that kind.

**A claim needs a reading behind it.** "This is faster" wants a number. "This
fixes the race" wants the failure it now survives. If you could not verify
something, write that down — an honest "not tested: this only shows itself
when the machine sleeps" is worth more than silence, and it is a normal thing
for a patch to contain.

**Show that a new test can fail.** A test that has only ever been seen to pass
has not been shown to test anything. The cheapest version: break the thing on
purpose, watch the test go red, put it back. Say in the commit message that you
did.

## AI assistance, and understanding your own code

Polter is itself written with heavy AI assistance, and says so. That is not an
exemption from anything below: these rules apply to this fork's own commits as
much as to a patch from a stranger. They are inherited from upstream Ghostty's
AI policy and kept because they are right.

**Disclose it.** Say which tool you used (Claude Code, OpenCode, Codex, agy, Cursor, and so on) and
how much of the work was AI-assisted. All AI use, in any form.

**You must be able to explain what your change does, and how it interacts with
the rest of the system, without an AI tool in front of you.** Using AI to write
code is fine — interrogate an agent about the codebase until you understand the
edge cases. Submitting code you cannot explain is not fine, and it is visible
almost immediately in review.

**Issues and discussions need a person in the loop too.** Text an AI produced
has to be read and edited by you before you post it. AI is verbose; trim it to
what you actually found.

**No AI-generated media** — art, images, video, audio. Text and code only.

None of this is an anti-AI stance. Whoever reads your pull request is a person,
and unchecked work moves the cost of checking it onto them.

## Commits

Look at `git log` before writing one. The style is a sentence that says what
happened — `A click in the group list chose the group above the one under it` —
followed by prose explaining why the old way was wrong. Not `fix: off-by-one`.

The reason is that a fix removes its own evidence: six months later the code
looks obviously correct, and the only record of why it is written that way is
the message. Reverted reasoning has to be written down or it comes back.

## The one design rule

**Polter measures. It does not judge.**

It reports screen inactivity, tool silence, and supported CLI hook events. It does not decide
that this means the agent is stuck — because a still screen also means
thinking, waiting for a build, or waiting for a person, and answering that
question wrong is worse than not answering it. The call belongs to whoever is
reading.

This is not a preference. It is the reason several things here are shaped the
way they are, and a change that quietly crosses the line — a tool that reports
a conclusion instead of a measurement, a threshold that decides something on
the user's behalf — will be asked to move the judgement back out to the
caller. There is a worked example in the history: `UserPresent measured a
keystroke and reported a person`.

## Pull requests

Open an issue first for anything large; it is cheaper than finding out after
you have written it. Small fixes can go straight to a PR.

Fill in the template. "What was run" is the part people actually read. State the exact tested version or commit, platform, baseline and observed results; list anything unverified. Keep actual user data, credentials and private vulnerability details out of public issues or PRs.

## Licence

Polter is MIT, the same as upstream. By contributing you agree your work is
released under it. Keep the existing copyright lines in `LICENSE` as they are
and do not add per-file copyright headers — this tree does not use them.
