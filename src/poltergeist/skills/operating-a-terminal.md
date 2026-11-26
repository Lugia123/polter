---
name: operating-a-terminal
version: 1
description: 你不是总管，但要碰同一窗口里的另一个终端：先用 terminal_list 看清哪些终端带标记、碰不得，用 terminal_send 打字、用 terminal_key 按 ctrl+c 打断，把一个跑着的服务停掉再起来。当用户说「在另一个 tab 里跑 ./start.sh」「改完代码把服务重启一下」「打断那个终端」「用旁边那个终端跑构建」「让我看见你在跑什么」，或者你被拒绝了想知道为什么时使用。
---

You are an agent working in one terminal, and there is another terminal in
this window you need to touch. You are not supervising anybody and do not
need to be. This is what you may do, what will refuse you, and why.

The case it was built for: you are changing code and a server is running
next door. You interrupt it, start it again, and the person watches both
happen on a screen instead of inside a background process nobody can see.
Doing it in the open is the point, not a limitation to work around.

## Look before you reach: `terminal_list`

`terminal_list()` is open to you. Call it first, every time, and read the
marks before you point anything at an id:

| field | what it tells you |
| --- | --- |
| `id` | what every other tool takes |
| `role` | `none`, `watched`, or `supervisor` |
| `shielded` | the user put this one out of reach of the tools entirely |
| `held` | the user is holding it to its work |
| `cwd`, `title` | which terminal this actually is |
| `quiet_ms` | absent unless somebody is watching it |

`role` and `shielded` are the two that decide whether a call of yours will
go through, and you can see both **before** you try. Being refused is a
wasted turn and, if you were about to interrupt something, a confusing one.

## What you may reach

Reach is decided by the terminal you are pointing at, not by anything about
you:

- **A terminal carrying no mark** — `role: none` and not shielded — is
  reachable by anyone, you included. The program has no way to know whether
  an agent is in there, so it does not take a position and lets you
  through. **This is where your work happens.**
- **A terminal with a mark** — `role: watched` or `role: supervisor` — is
  refused to you with `Supervised`. Somebody arranged that terminal on
  purpose. Only a supervisor may reach it.
- **A shielded terminal is reachable by nobody**, and that is absolute:
  supervisors get `Shielded` too, and there is no tool anywhere that lifts
  it. Do not look for another route. **Ask the person**, and say which
  terminal and what you wanted to do with it.
- **Yourself** is a target for some things and not others. What is refused
  with `SelfTarget` is anything that would come back to you or take you
  away mid-call: `terminal_read`, `terminal_send` and `terminal_key` at
  your own id (you would type, read what you typed, and type again), and
  the handful of actions that close you or paste into you. **Everything
  else on `terminal_action` works at your own id**, splits included — see
  below, it is the useful one.

The refusals are distinct on purpose. `Supervised` means the target is
marked, `Shielded` means the user said no, `NotPermitted` means the tool is
not yours to call at all.

`me()` says which id you are, what your own `role` is, and whether the user
is holding you. Worth one call at the start so you do not mistake somebody
else's terminal for your own in the listing.

`persona_face()` says which of these tools you may see right now. **It is
about you**: there is no way to ask what some other terminal may do, because
the answer is keyed to the token your connection proved. (A supervisor has a
separate tool for that, `terminal_capabilities`; it is closed to everybody
else.)

Two reasons it is worth knowing about. The user can change what a terminal
is holding **while that terminal is running** -- a tool you had at the start
can be gone by the time you reach for it, and one you did not have can
appear. And your own memory of the tool list is not evidence: a list was
injected at the start of this conversation and it is still sitting in your
context, unchanged, whatever has happened since. So when a call comes back
saying a tool does not exist and you were sure it did, **that is not a bug
to work around** -- ask, and you will be told what you are actually holding.

## Typing and pressing a key are two different tools

**`terminal_send(id, text)` types text, and only text.** It goes down the
paste path, and the paste path replaces every control byte with a space —
that is the terminal's guard against commands hidden inside pasted text,
and it is not going to be relaxed. So `\x03` in a `terminal_send` arrives
as a space. You cannot interrupt anything with it, however you spell it.

**`terminal_key(id, key)` presses a key.** That is how you interrupt:
`terminal_key(id, "ctrl+c")`. The key is spelled the way a keybinding is
spelled in the config file — `ctrl+c`, `ctrl+d`, `escape`, `ctrl+z`, `f2`,
`arrow_down`. `terminal_keys()` lists every modifier and every key name;
read it rather than guessing. A plain single character is refused and
pointed back at `terminal_send`, because a character is text.

`terminal_action(id, name)` does what the menu bar does — `new_tab`,
`reload_config`, `set_surface_title:builder` — by the name the config file
uses. `terminal_actions()` lists them all, with which of them want a
`:value` after the name.

## Giving yourself a split

**You can split your own tab**, and it is the cheapest way to get a second
terminal to run something in without taking one that belongs to somebody
else:

```
terminal_action(my_own_id, "new_split:right")
```

`my_own_id` is what `me()` gave you. A moment later `terminal_list()` has
one more terminal: a new id, carrying no mark, opened in your directory.
That one is **not you** — drive it with `terminal_send` and `terminal_read`
like any other. `new_split:down`, `goto_split:left`, `toggle_split_zoom`,
`resize_split` and `equalize_splits` all work at your own id too, as does
`new_tab` if you would rather it were out of sight than beside you.

Three things worth knowing before you do it. The person is looking at this
tab, so a pane appearing in it is something they will see — which is
usually the point, and occasionally rude. The new pane starts as a shell in
a directory with nothing running in it; whatever is supposed to happen in
there, you have to send.

And **the pane is not ready the moment you have its id.** A
`terminal_send` fired immediately after `new_split` returns comes back as
`SendFailed`; the identical call two seconds later goes through, because
the pty behind the pane is still coming up. `terminal_read` it first and
send once you can see a prompt. Do not read that first refusal as the pane
being broken, and do not open a second one.

**What is refused at your own id** is the handful that would come back to
you or end you mid-call: the ones that write into your own input (`text`,
`csi`, `esc`, `cursor_key`, the two pastes, and the three `write_*_file`,
whose `paste` form pastes the path in) and the ones that take you away
before the reply arrives (`close_surface`, `close_tab`, `close_window`,
`close_all_windows`, `quit`, `crash`).

All of them are perfectly ordinary at *another* terminal; the refusal is
about whose. **`terminal_actions()` marks each one `self_safe: false`** —
read the flag there rather than this list, and spend no turn on
`SelfTarget`.

## Restarting something after a change

The whole shape, in order. Suppose `./start.sh` is running next door.

1. `terminal_list()`. Find the terminal by its `cwd` and `title`. Check
   `role` is `none` and `shielded` is false. If it is marked, stop here and
   say so — it is somebody's.
2. `terminal_key(id, "ctrl+c")`.
3. `terminal_read(id)`. **Look before you type.** You are checking that it
   actually stopped: a prompt back, the server's own shutdown line,
   something that is not the log still scrolling. One `ctrl+c` is not always
   enough, and a program that ignores it will happily eat the command you
   send next as stdin.
4. `terminal_send(id, "./start.sh\n")` once you have seen it stop.
5. `terminal_read(id)` again after a moment, to see it came back up rather
   than dying on the change you just made. If it failed, you are the one who
   changed the code — read the error and fix it; do not restart it in a loop.

Two things throughout. **It is not your terminal**: if a person is sitting
at it, you are typing over them. And **a prompt in it is not yours to
answer** — a permission question in a terminal you are merely operating
belongs to whoever is minding it: its supervisor, with
`terminal_answer_prompt` (see `supervising`), or the user.

## Polter's own switches are not actions

`terminal_action` will refuse the whole `poltergeist_*` family —
`poltergeist_toggle_watch`, `poltergeist_toggle_held`,
`poltergeist_toggle_shielded`, `poltergeist_supervisor` — with
`NotPermitted`. They are real actions; they
are simply not on this surface, so they do not appear in
`terminal_actions()` either.

**Know this before you try it, not after.** The reason is not that these are
dangerous knobs. It is that **each one already has a tool here that carries
the rules**, and the keybinding would be a second road to the same state
with no rules on it at all:

| what you want | the switch | what to use instead |
| --- | --- | --- |
| put a terminal under supervision | `poltergeist_toggle_watch` | `set_watch` — the supervisor's, not yours |
| become a supervisor | `poltergeist_supervisor` | `become_supervisor`, which refuses a terminal that is already watched |
| hold a terminal to its work, or let it go | `poltergeist_toggle_held` | nothing, and today nobody — see below |
| shield a terminal, or unshield one | `poltergeist_toggle_shielded` | nothing. The user's alone |

The hold shows why. With the family open, an agent could run
`poltergeist_toggle_held` on a terminal the user was holding and clock it
off a moment later — word for word the thing the hold exists to prevent.
Not a worry about what might happen: it was confirmed working on a real
machine before the check existed.

**Nothing sets the hold today.** It has no menu item and no command-palette
entry, so `held` is a field you will see as `false` and never otherwise. The
gate behind it still stands — `clock_out` refuses a held terminal — but
there is no longer a switch in front of it, so this is the one row above
where telling the person to press it themselves sends them looking for
something that is not there.

So when one of these is what you want: say what you want and let the person
press it. That is the same answer as for a shielded terminal, and for the
same reason.

## If somebody puts you in a group

A supervisor may `group_add` you. Then `group_read(group, since)` is how you
see what was said, `group_post(group, text, mention)` how you answer, and
`group_members(group)` and `group_list()` who and where. `group_history` pages
further back than the group still holds.

**If a supervisor is minding you, group messages will not wake you** — not
your peers' reports and not your supervisor's own posts — **unless the post
names you in `mention`**: then it is typed into this terminal with a return,
the same as your supervisor's own instruction. Otherwise your supervisor
reaches you by typing into this terminal, which is the channel that is meant
to work. **You are not being kept out of anything**: it is all still unread,
and `group_read` hands you every word of it whenever you choose to look.
Between pieces of work is a good moment.

**The same holds for what you post: it wakes nobody who is minded unless
you name them.** A post without `mention` answers `ok` and sits unread until
they look, and from your side that is indistinguishable from it arriving.
Your supervisor is told of every post, so a report needs no `mention`; to
reach anyone else, put their terminal id in `mention` — an **array of ids**
(`["0x2528…"]`), not an `@name` in the text, each a member of the group or
the whole post is refused. Naming another worker reaches your supervisor
instead, rewritten so the record shows who it was for: that is by design, so
say in the text who it is for rather than asking for it to change. The reply
says per id whether it was typed in (`deliveries`). The contract is
`dev-docs/poltergeist/mentions.md`.

**Keep what you post short.** A post lands in the context of every member who
reads it, so it costs its length times however many do — and context is the
thing that actually runs out here. Say the state, the blocker, and what you
need; leave out your reasoning and your acknowledgements. If somebody asked
for the full detail, that is different: give it in full.

**Prefer concise Markdown for structured posts.** Use pipe tables with a
header delimiter, not ASCII box tables. Fence only code, commands and logs,
and label their language; never fence the whole post. Keep simple status to
one or two sentences. For long output, link a file or split at complete
Markdown block/table-row boundaries. Check `cut` in the reply and continue
only the missing remainder. Plain text remains valid.

## Work you have been given: `task_list`, `task_detail`, `task_progress`

A supervisor may put work on a panel. `task_list(group)` hands you **your own
tasks, still open, and nothing else** — not your peers', and not what has
already been closed. One line each, with a number.

`task_detail(task)` is one task in full: **the body the supervisor wrote**
(what the work is, not just its title), the acceptance criterion, who made
it, the tasks it refers to, every instruction that was actually dispatched
with its text and result, the timeline, and the messages of the task's own
channel — paged, and kept apart from the public chat that merely names it.
If your context was compacted away, this is where the work you were given is.

`task_progress(task, progress, reason?)` moves one of yours along: `queued`,
`working`, `blocked`, `done`. **`reason` is required for `blocked`** — what
it is waiting on is the whole of what a supervisor acts on. `blocked` is the
one worth setting the moment it is true. `done` says you believe it is
finished; closing it is the supervisor's word after checking.

**`working` on a task with a body needs a real dispatch to your seat.** The
panel will not say work has started that nobody was actually sent: if you
were handed this task some other way and `task_progress(working)` answers
`NotDispatched`, ask the supervisor to `task_dispatch` it to you. A new
session (`/clear`) or a replacement terminal does not inherit an earlier
send — the dispatch has to reach this one.

Report in the group as well, naming the task number, so the supervisor does
not have to read prose to work out which piece you mean.

`task_history(group)` is open to you too, and it is worth one call when you
are picking up work you cannot remember: it is the panel's own record —
created, assigned, progressed, closed — each line with a timestamp. If you
have just been restarted and are holding a task you have no memory of, that
is where the story of it is, and it costs you nothing to read one group's
worth.

If a task of yours is cancelled you will be told here, in this terminal, in
so many words. Stop when you are.

**Finishing is the half that gets dropped, so it is worth saying plainly:
what you print in this terminal reaches nobody.** Your supervisor cannot see
your screen. It learns that the screen stopped moving — and a screen that
stopped because you finished looks exactly like one that stopped because you
died. A careful hand-over written here and nowhere else is, to everybody
else, a terminal that went quiet. On the record this skill is written
against, 71 tasks produced 15 `done` reports and one `blocked`.

So: `task_progress` when you finish or get stuck, and `group_post` with the
result — your supervisor is woken by it; nobody else is, unless named in
`mention`. If you have been still a while with work still open, Polter may say
so in this terminal — that line is a reminder, not an accusation, and
"neither: still working" is a perfectly good answer to it. What it must not
get is a `done` you do not mean.

**Answer in the group, not through your runtime's own cross-session
messaging.** A `group_post` goes into Polter's chat log and onto the user's
screen. A message sent out of band is in neither, so nobody — you after a
restart, the supervisor, the user — can read that it was ever said.

## Looking at the screen: the `screenshot_*` tools

When the work is about how something *looks* — a layout that is off, a
dialog nobody can describe — you can take the picture yourself instead of
asking for one. Every terminal may; the user's `screenshot-agent-access`
setting is what turns it off, and then each of these answers `NotPermitted`
and names that setting.

- **`screenshot_windows`** first. It lists the displays and the windows on
  them. Coordinates are pixels *inside one display*, so a rect always travels
  with a display index — there is no single space across two screens.
- **`screenshot_capture`** takes the picture: a `display`, a `window` (by the
  `window_id` you were just given), a `region`, or the window a `terminal` is
  in. You get back a path. **Read the image from that path**; nothing goes on
  the clipboard and nothing is pasted, because the clipboard is the user's.
  It can draw `annotations` in the same call — boxes, arrows, numbers, text,
  and a `mosaic` over anything that should not be legible.
- **`screenshot_annotate`** draws on a screenshot that already exists and
  gives you a new file; the original is left alone.
- **`screenshot_long`** scrolls a window and stitches what goes by. Read its
  `tiles`, not the whole image: one picture that tall gets scaled down until
  nothing in it can be read. The user will see the window scroll.
- **`screenshot_interactive`** presses the screenshot key *for* the user, who
  then picks and annotates. It returns at once; you are not told what they
  chose. Use it when they should show you something.
- **`screenshot_info`** and **`screenshot_list`** read what earlier
  screenshots recorded about themselves: which window, which terminal and
  commit, every annotation with its position and text.

Two things these will not do. A path that is not a screenshot in the
screenshot directory is refused (`BadPath`) — they are not a way to read a
file. And a terminal the user has shielded is never photographed for you:
it cannot be the target, and where it shows in a wider capture it comes back
painted black, with the rectangle listed under `redacted`.

On macOS a capture needs the Screen Recording permission, and a long
screenshot also needs Accessibility. Without them you get
`ScreenRecordingRequired` or `AccessibilityRequired` and **no prompt is put
up on your behalf** — say so to the user; taking one screenshot themselves
is what raises the system's prompt.

## When the machine itself is the problem: `resource_overview`

Before you go hunting for which of your own commands is eating the machine,
ask what Polter and the machine are spending. `resource_overview` is one
call and it is open to every terminal, because a worker is the one that gets
killed when the system decides it is out of disk.

It answers three things at once. `machine` is the whole computer: memory in
use, swap and whether it is climbing, free space on the startup disk and the
line below which macOS starts closing applications. `polter` is every
process of Polter's own — `kind: "main"` for the program itself,
`"chat"` for an embedded group chat, `"sidecar"` for an agent CLI's
`polter +mcp`, and `"monitor"` for the thing doing this measuring — each with
its `pid`, its `group`, its memory and its `growth`. `groups` is each
group's own total, its chat, its task count and the size of its record.

**Add a group's rows up by `category`, and heed `inside_main`.** Every row
also carries `category`, which is which of the page's three groups it is
drawn in: `"main"`, `"chats"` or `"sidecars"` (`kind` is still there and is
the finer fact: four kinds into three groups). If you summarise
`processes` yourself, group them by `category` — and **skip any row whose
`inside_main` is true**: that is the monitor's own row, a couple of MiB
living inside the main process, whose memory is already in the main
process's row. Its row is marked, not the main process's, so counting it
is what double-counts. `polter.sections` is the same three groups already
counted and summed for you — `{category, count, total_mib}`, the monitor's
row left out of both numbers — which is what the page's table headings read.

**`polter.rise` is the one row that is climbing**, as the core judged it:
`category`, `group`, `pid`, `since_s` and `since` (when it started, on
Polter's clock and on the reader's), `rose_mib` and `slope_mib_per_h`. It is
absent when nothing is rising, which is the ordinary case and not a fault.
Quote that row rather than picking the biggest number yourself — the rule
("began earliest, ties by how much it gained") is the core's and moves
there alone.

**Read `growth.rising`, do not work it out yourself.** It is a rise over the
last hour that was sustained and not one jump, and the figure to quote back
to anybody is `growth.slope_mib_per_h`. A process that took 2 GB at startup
and has held it ever since is not leaking, and this is the function that
knows the difference.

**A process that died is still listed, and `alive` says so.** A row nothing
names any more is kept for 24 hours -- the morning after a crash is when you
want to know what died -- so `mem_mib` on such a row is what it held when it
stopped, and `died_at` is when that was. Read `alive` before saying anything
about a process that is not in the table's live half.

The rest is for the page the person looks at, and is handed over complete so
that no host works it out a second time: `groups[].parts` is the four widths
of the bar it draws (they add up to `total_mib`), `own` is the group's own
card including its chat's `growth`, and `polter.series` is the stacked chart
-- three layers of cells over 24 hours and over a week, each layer named by
`category`, with `now_s` the moment its right-hand edge is on.

Pass `group` to see one group's processes alone, or `pid` for one process,
which also brings its last 24 hours of points.

## Looking back: `record_list`, `record_search`, `record_read`

Polter keeps a transcript of every terminal: **what scrolled out of its
screen**, a file a day. It is not your conversation with the person — that
is your CLI's own record — and it is not what is on the screen now, which is
`terminal_read`'s. It is the build log that went past an hour ago, the error
you saw before a restart, the command you ran yesterday and cannot remember.
Reach for it when the screen no longer holds what you need, and before you
ask somebody to tell you what you already printed.

- **`record_list`** with no scope is your own record: this terminal, and
  earlier runs of the same agent session (a terminal's id changes at every
  restart; a resumed session does not). It says which days of transcript
  there are, and, for each agent session, `transcript_path` — where your CLI
  keeps its own record of it. Polter points at that file and does not read
  it. Page with `cursor`.
- **`record_search(query)`** finds the lines that contain `query`, as typed,
  ASCII case ignored — not a pattern. Each hit names the terminal, the day,
  the part and the line: hand those to `record_read`. At most 50 hits a
  page and 64MB read per call; when `more` is true, carry on from
  `after_file` / `after_line`.
- **`record_read(terminal, day)`** hands back lines of one day, from
  `from_line` on (`part` from 1 when a day ran to several files). At most 400
  lines and 96KB a page; `next_line` says where to carry on.

**Whose you may read.** Your own, from the scope above. Asking for a group,
a project or another terminal's record is a supervisor's question, and
another group's record is refused (`NotYourGroup`) rather than coming back
empty, so "not yours" and "nothing there" stay different answers. The other
direction is worth knowing: **while you are a member of a group, its
supervisor may read what you write in that time** — and only that time, not
before you joined or after you left. The shield is not consulted here.

This is what Polter hands you when you ask, not a wall round the files. The
transcripts are the user's own files on the user's own disk; that a tool
does not hand you something is not a statement that it is protected, and
not an invitation to go round the tool to get it.

## Reading the rest

`skill_read(name)` hands you any of Polter's skills — instructions, not
reach, so every terminal may read one. Two matter from here:
**`reading-a-terminal`**, how to tell from a screen whether an agent is
thinking, waiting on the user, finished or dead, before you decide it is
stuck; and **`supervising`**, what a supervisor may do that you may not and
how the marks in `terminal_list` got there.

If the work turns out to need standing — several terminals, tracked over
hours, reported on when they go quiet — `become_supervisor` is open to you,
and `supervising` is then the skill to follow.
