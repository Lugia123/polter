#!/usr/bin/env python3
"""Find Win32 calls that dispatch messages while a `RefCell` borrow is live.

This is a lint, not a proof. It exists because the rule it checks had been
rediscovered independently in `tabs.rs` and `tsf.rs` and then, in `palette.rs`,
was not known at all: `SetWindowTextW` inside `borrow_mut` sends `WM_SETTEXT`
synchronously to a subclassed window procedure whose first line borrows, and the
palette panicked the first time a user ever opened it.

`palette.rs` and `search.rs` no longer rely on the rule -- their window handles
live outside the `RefCell`, so a borrow hands out no window to call anything on.
The modules listed below still do rely on it, and this script is how that
reliance stays visible.

**A hit is not automatically a bug.** Whether one is depends on two facts that
are not at the call site: whether the target window is subclassed, and whether
that subclass borrows the same cell. Both were checked by hand on 2026-09-01;
the notes below record the answers, and a *new* hit means nobody has checked.

Run:  python3 windows/tools/borrow-across-dispatch.py
Exit: 0 if the hits match KNOWN exactly, 1 otherwise.
"""

import glob
import os
import re
import sys

# Win32 calls that deliver a message synchronously before returning. The read
# side matters as much as the write side: `GetWindowTextW` sends `WM_GETTEXT`.
DISPATCH = [
    "SetWindowTextW", "GetWindowTextW", "GetWindowTextLengthW", "SendMessageW",
    "SendDlgItemMessageW", "SetFocus", "SetWindowPos", "ShowWindow",
    "EnableWindow", "DestroyWindow", "CreateWindowExW", "SetParent",
    "MoveWindow", "UpdateWindow", "SetWindowLongPtrW", "TrackPopupMenu",
    "CallWindowProcW", "RedrawWindow", "SetCapture", "ReleaseCapture",
    "SetMenu", "SetWindowRgn",
    # **A modal box runs a message loop, and since task 1671 that loop ticks
    # the core** (`main.rs::modal_tick`): every callback the core makes can
    # run inside one of these, so a borrow held across one meets them all.
    # Checked when they were added: no hit.
    "TaskDialogIndirect", "MessageBoxW", "TrackPopupMenuEx", "GetOpenFileNameW",
    "GetSaveFileNameW", "DoDragDrop",
    # **Raising a UI Automation event is a dispatching call**, and it is the
    # newest member of this list rather than an odd one out: UIAutomationCore
    # answers by calling straight back into the provider to read properties,
    # and every provider method in `uia.rs` takes the `tabs` registry lock.
    #
    # **The failure it produces is not the one the rest of this list produces,
    # and the difference is why it is worth naming here.** A `RefCell` double
    # borrow aborts the process and leaves a stack with both call sites in it;
    # a `Mutex` taken twice on one thread **hangs**. And the hang looks exactly
    # like one this host has already spent a round on -- closing a tab freezing
    # the main thread for minutes -- so whoever meets it will begin where they
    # began last time, which is not in `uia.rs`.
    "UiaRaiseStructureChangedEvent",
    "UiaRaiseAutomationPropertyChangedEvent",
    "UiaRaiseAutomationEvent",
]

# Sites checked by hand and found safe, with the reason. The reason is the
# point: it is what a new reader would otherwise have to re-derive.
KNOWN = {
    "quick.rs": "with_quick holds `borrow_mut` across the slide's SetWindowPos "
                "(quick_proc borrows on WM_TIMER, WM_ACTIVATE and WM_SETFOCUS). "
                "Safe today, and **the safety is one flag**: SWP_NOSIZE means "
                "DefWindowProc raises no WM_SIZE from the WM_WINDOWPOSCHANGED "
                "it does send, SWP_NOACTIVATE means no WM_ACTIVATE, and "
                "everything actually delivered falls to DefWindowProc. Drop "
                "SWP_NOSIZE, or give quick_proc a WM_WINDOWPOSCHANGED arm that "
                "borrows, and it panics. **Nobody had ever checked this site** "
                "-- it went through `with_quick`, and the old rule matched "
                "neither `.with(` nor the word `borrow` at the call.",
    "tabs.rs": "apply_layout. The two `free_pane` calls the probe sees are in "
               "`let ... else` arms -- they run only when `window(frame)` "
               "could **not** be taken, so no guard is alive on either path. "
               "`layout(frame)` is outside the block that borrows, one line "
               "after it closes, which is deliberate: the tree is installed "
               "with the lock held and the panes are placed with it dropped. "
               "⚠️ What would make this unsafe is moving `layout(frame)` up "
               "into that block -- it moves child windows and every message "
               "that raises comes back through `wnd_proc`, which borrows.",
    "divider.rs": "div_proc handles only WM_SETCURSOR/WM_LBUTTONDOWN/"
                  "WM_MOUSEMOVE; nothing sent during create or move reaches "
                  "it, so it all falls to DefWindowProc. Adding a WM_SIZE or "
                  "WM_WINDOWPOSCHANGED arm that borrows makes this a crash.",
    "shot.rs": "show_toast: the `borrow_mut` that stores the toast is its own "
               "statement and has ended before `ShowWindow`; toast_proc's "
               "WM_PAINT takes a shared `borrow`, which nothing live conflicts "
               "with. Moving the ShowWindow/SetTimer into the `with` closure "
               "would make the paint a double borrow.",
    "logs_ui.rs": "Log Management (task 1511). Both sites the probe sees -- after "
                  "`reload`'s last `ST.with` and in `scroll_to` -- are one-statement "
                  "borrows that have ended before `layout()`, which takes its own "
                  "shared borrow, lets go, and only then moves controls. Every other "
                  "dispatch in the file (CreateWindowExW, DestroyWindow, SetWindowText, "
                  "the TaskDialog) is likewise after the borrow it read from. The "
                  "re-entrant case is handled differently: a reload asked for from a "
                  "control's own notification (EN_KILLFOCUS, Return, BN_CLICKED) is "
                  "posted (`reload_later`), because it destroys that control.",
    # Task 3508. `close_search` holds `CHATS`'s `try_borrow_mut` across
    # `destroy_search_edit` (`DestroyWindow` on the search EDIT) and
    # `SetFocus(hwnd)` (the page). Checked 2026-11-29 against
    # `search_edit_proc`, `wndproc` and every arm reachable from those two
    # dispatches:
    #
    #  - the EDIT is a stock `EDIT` with one subclass, `search_edit_proc`,
    #    which acts only on WM_KEYDOWN and hands everything else to
    #    `DefSubclassProc`; it never touches `CHATS`.
    #  - the parent path is `wndproc`. It has no WM_PARENTNOTIFY / WM_NOTIFY /
    #    WM_DRAWITEM arm, so anything a destroy or a focus change raises that
    #    it does not handle falls to `DefWindowProcW`.
    #  - `SetFocus` sends WM_KILLFOCUS then WM_SETFOCUS; `wndproc`'s two arms
    #    for those set `KEYBOARD` (and read `HIDING`), not `CHATS`.
    #  - `WM_COMMAND` acts only on EN_CHANGE (id `SEARCH_EDIT_ID`, note 0x0300)
    #    and goes through `on_search_edit_changed`'s own `try_borrow_mut`;
    #    every other note is `DefWindowProcW`.
    #  - `WM_CTLCOLOREDIT` is the one arm that does read `CHATS`, through
    #    `search_edit_hwnd`'s `try_borrow`, and a destroy paints nothing.
    #
    # **The safety is two facts**: the box stays a plain subclassed EDIT, and
    # `wndproc` grows no WM_SETFOCUS / WM_KILLFOCUS / WM_PARENTNOTIFY /
    # WM_COMMAND arm that borrows `CHATS`. Either change makes this a double
    # borrow. A re-entrant `try_borrow_mut` here returns `Err` and the nested
    # handler returns early, so today's worst case is a lost notification
    # rather than the abort a plain `borrow_mut` gives -- which is why no
    # product change was made, and why the gate still needs the entry.
    "chat_native.rs": "close_search (task 3508). The `CHATS` guard is a "
                      "`try_borrow_mut`, and neither dispatch under it reaches "
                      "a procedure that borrows `CHATS`: the search box is a "
                      "stock `EDIT` whose only subclass (`search_edit_proc`) "
                      "acts on WM_KEYDOWN and passes everything else to "
                      "`DefSubclassProc`; the page's `wndproc` has no "
                      "WM_PARENTNOTIFY/WM_NOTIFY/WM_DRAWITEM arm, its "
                      "WM_SETFOCUS/WM_KILLFOCUS arms touch `KEYBOARD` and "
                      "`HIDING` (not `CHATS`), `WM_COMMAND` acts only on "
                      "EN_CHANGE through another `try_borrow_mut`, and "
                      "`WM_CTLCOLOREDIT` is the one `CHATS` reader -- reached "
                      "through `search_edit_hwnd`'s `try_borrow` -- and a "
                      "destroy paints nothing. **The safety is two facts**: "
                      "the box stays a plain subclassed EDIT, and `wndproc` "
                      "grows no focus/parent arm that borrows `CHATS`.",
}

# `settings_ui.rs` used to be in KNOWN. **Its reason was wrong, and the page
# aborted the first time a user opened it with any plugin installed.** The
# reason said:
#
#     "the targets are stock EDIT/COMBOBOX/BUTTON controls and this file
#      subclasses nothing, so the messages go to the system's procedures,
#      which never touch ST."
#
# Every clause of that is true. The conclusion does not follow, and the gap is
# worth naming because it is the gap a reader will fall into again:
#
#   **a message does not have to reach a subclass to reach us.** A custom-drawn
#   BUTTON sends `WM_NOTIFY`/`NM_CUSTOMDRAW` to its **parent**, and the parent
#   is our window procedure. `SetWindowTextW` on such a button therefore ran
#   `draw_button`, which borrowed `ST`, while `rebuild_fields` held
#   `borrow_mut`. `panic = abort`; the process went.
#
# So when writing a reason here, "who is subclassed" is only half the
# question. The other half is **what this window's own procedure handles** --
# `WM_NOTIFY`, `WM_DRAWITEM`, `WM_MEASUREITEM`, `WM_CTLCOLOR*`, `WM_COMMAND`
# are all messages a *stock* child sends to *us*.
#
# The entry is gone rather than corrected because the code no longer relies on
# the rule: `settings_ui.rs` sends every message with the cell released, and
# the one value the drawing path needs (`font`) was taken out of the cell
# altogether, so a borrow is not something the paint can meet.
#
# `divider.rs` below is reasoned the same way ("div_proc handles only ...").
# **That reason is about the child's own procedure and does not consider the
# parent path either** -- it happens to hold today only because
# `NM_CUSTOMDRAW` appears nowhere outside `settings_ui.rs` and no parent
# touches `divider.rs`'s cell. It has not been re-certified against the
# question above; the day a frame grows a `WM_NOTIFY` arm, it needs to be.


# How a lock guard is spelled in this host, today -- and which spellings keep
# the guard alive past the statement.
#
# **The version that shipped looked for `state()`, and `state()` no longer
# exists.** G1 made the lock private and replaced the single accessor with
# `window(frame)`, `shared()` and `with_windows`; nothing updated this pattern,
# so the mutex half of this gate matched zero lines in the whole tree and
# reported clean for as long as that stayed true. **It was not finding
# nothing; it was looking for nothing** -- which is the failure this file
# exists to prevent, one level up, and is indistinguishable from a clean tree
# by exit code alone. The self-test now pins the old spelling *and* the
# current ones, so the day these are renamed again the gate fails instead of
# going quiet.
#
# Three shapes, because they have three different lifetimes, and a check that
# got the lifetime wrong produced six hits in this tree of which six were
# wrong. A gate that cries wolf is not a stricter gate, it is an ignored one.
#
#   LET_ELSE   `let Some(mut w) = window(f) else { return };`
#              Lives to the end of the enclosing block.
#   PLAIN      `let mut st = state();`
#              Same. Kept for the old spelling, which is what the self-test
#              uses to prove this half still works at all.
#   IF_LET     `if let Some(mut w) = window(f) { ... }`
#              Lives only to the closing brace of that `if let`. Four of the
#              six false hits were this: the dispatching call was *after* the
#              block, which is the correct pattern, and flagging it would have
#              taught people that the correct pattern is what this gate
#              complains about.
#
# **A guard used as a temporary is not matched at all** -- `shared().x.take()`,
# `window(f).and_then(..)`. The guard dies at the semicolon, so there is no
# span for a dispatching call to sit inside. The `(?![.?])` below is what says
# so: a call followed by a dot is a temporary, not a binding.
#
# `with_windows` and `with_windows_mut` take a closure and are the same shape
# the `RefCell` half already handles; they are matched there, not here.
_ACCESSOR = r"(?:tabs::)?(?:window\([^)]*\)|shared\(\))(?![.?])"
# `tree.layout(bounds)` is not our `layout`. Without this, the wrapper
# resolution reads every method call sharing a wrapper's name as a call to the
# wrapper -- which is how `fn layout` came to be reported as dispatching to
# itself.
# What opens a scope in which something is borrowed. Three spellings, and the
# reason each is here was measured on 2026-09-08 rather than imagined:
#
#   `x.with(|`        -- 109 sites. What the first version matched, and only
#                        when the `(|` was on the same line as the `.with`.
#   `x.with(` alone   -- the same thing written across two lines. **0 sites
#                        today**: a hole in the rule with no instances, which
#                        is worth closing precisely because nothing goes red
#                        when somebody opens the first one.
#   `with_xxx(|…|)`   -- 33 sites, and **entirely invisible to the old rule**:
#                        a helper that takes the borrow itself, so neither
#                        `.with(` nor the word `borrow` appears at the call
#                        site. One of the 33 dispatches while borrowed
#                        (`quick.rs`), and nobody had ever looked at it,
#                        because nothing could show it to them.
#
# The old rule also skipped any block not containing the literal word
# `borrow`. Measured: 19 blocks skipped, 0 of them dispatching -- so it cost
# nothing *today*, and it is gone anyway, because "costs nothing today" is the
# state every one of these holes was in the day before it cost something.
def borrowing_wrappers(src: str) -> set:
    """`with_xxx` helpers **in this file** whose own body borrows a `RefCell`.

    Derived rather than listed, for the reason the sibling gate states about
    its lockers: a hand-written list is what let the original defect through.
    A helper added next week that borrows is in scope the day it is written.

    **Same file only**, and that is a stated limit rather than an oversight:
    every one of these helpers today sits beside the `thread_local!` it
    borrows, because that is the only place it can see it.
    """
    found = set()
    for m in re.finditer(r"\bfn\s+(with_\w+)\s*[(<]", src):
        brace = src.find("{", m.end() - 1)
        if brace < 0:
            continue
        depth, k = 0, brace
        while k < len(src):
            if src[k] == "{":
                depth += 1
            elif src[k] == "}":
                depth -= 1
                if depth == 0:
                    break
            k += 1
        if "borrow" in src[brace : k + 1]:
            found.add(m.group(1))
    return found


OPENS_A_BORROW = re.compile(r"\b\w+\.with\(|\bwith_\w+\s*\(\s*\|\w")

NOT_A_METHOD = r"(?<![.\w])"

LET_ELSE = re.compile(r"let\s+Some\(\s*(?:mut\s+)?(\w+)\s*\)\s*=\s*" + _ACCESSOR + r"\s*else")
PLAIN = re.compile(r"let (?:mut )?(\w+)\s*=\s*(?:tabs::)?state\(\);")
IF_LET = re.compile(r"if let\s+Some\(\s*(?:mut\s+)?(\w+)\s*\)\s*=\s*" + _ACCESSOR)


def strip_comments(src):
    """Blank out comments, keeping every newline so line numbers survive.

    **This file matches Win32 call names as raw text**, and a comment is raw
    text. Two ways that bites, and this repository has met the second one
    already in another gate:

      - a comment *inside* a borrow that names `SetWindowTextW` while
        explaining why the call was moved out reports a hit that is not there;
      - and the wrapper resolution below would read that same comment as a
        function body and register the enclosing function as a dispatcher.

    Both make the gate say something false about code that is right, which
    costs more than a miss: a reader who checks one and finds nothing stops
    believing the others.
    """
    out, i, n = [], 0, len(src)
    while i < n:
        if src.startswith("//", i):
            j = src.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
            i = j
        elif src.startswith("/*", i):
            j = src.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append("".join(ch if ch == "\n" else " " for ch in src[i:j]))
            i = j
        elif src[i] == '"':
            j = i + 1
            while j < n and src[j] != '"':
                j += 2 if src[j] == "\\" else 1
            j = min(j + 1, n)
            out.append(src[i:j])
            i = j
        else:
            out.append(src[i])
            i += 1
    return "".join(out)


def local_dispatchers(src):
    """Functions in this file that dispatch, so a call to one counts as one.

    **The gate was blind to exactly this, and it is the call that crashed.**
    `settings_ui.rs` wraps `SetWindowTextW` in a three-line `set_text`, and
    `set_text(e, "Enabled")` inside a `borrow_mut` is what aborted the
    process. The block was reported only because an unrelated `SendMessageW`
    happened to sit beside it; with the wrapper alone, this file printed a
    clean report. Measured, not assumed -- see the self-test below.

    **Any local function that reaches a dispatching call counts**, not only
    short ones. A size cut-off would put new code outside the check by
    default, and "the new thing is exempt until someone notices" is how a
    whitelist comes to describe the past rather than the present.
    """
    names = set()
    for m in re.finditer(r"\bfn\s+(\w+)\s*(?:<[^>]*>)?\s*\(", src):
        name = m.group(1)
        brace = src.find("{", m.end())
        if brace < 0:
            continue
        depth, end = 0, len(src)
        for q in range(brace, len(src)):
            if src[q] == "{":
                depth += 1
            elif src[q] == "}":
                depth -= 1
                if depth == 0:
                    end = q
                    break
        body = src[brace:end]
        if any(re.search(NOT_A_METHOD + d + r"\b", body) for d in DISPATCH):
            names.add(name)
    return sorted(names)


def scan_mutex_guard(src, path, dispatch=None):
    """The same rule for `tabs::state()`, whose guard is a `MutexGuard`.

    **A third shape, and neither tool saw it.** `lock-reentry.py` asks whether
    the guard outlives a call that takes the lock *again*, matched by function
    name -- and `SetWindowPos` is not such a function, it is a call that
    delivers `WM_SIZE` to a window procedure on this thread which then takes
    it. The check above asks the same question of `RefCell`, but keys on the
    literal word `borrow`, which a `MutexGuard` does not contain, so it never
    looked. Between the two, a `state()` guard held across a dispatching call
    was checked by nobody.

    That is not a hypothetical: it is one of the two deadlocks this host
    already had (`layout()` holding `STATE` across `SetWindowPos`). It is
    safe there today only because someone hand-arranged that function as
    "pure work under the lock, Windows calls after it" -- a structure with
    nothing testing that it stays that way. Reinstating that exact shape and
    running both tools produced two clean reports.
    """
    lines = src.split("\n")
    for i, line in enumerate(lines):
        m = LET_ELSE.search(line) or PLAIN.search(line)
        if_let = None if m else IF_LET.search(line)
        if not m and not if_let:
            continue
        guard = (m or if_let).group(1)
        pos = sum(len(x) + 1 for x in lines[:i])

        if if_let is not None:
            # The guard dies at the closing brace of this `if let`, not at the
            # end of the function. Walk forward from the block's opening brace.
            brace = src.find("{", pos + if_let.end())
            if brace < 0:
                continue
            depth, end = 0, len(src)
            for q in range(brace, len(src)):
                if src[q] == "{":
                    depth += 1
                elif src[q] == "}":
                    depth -= 1
                    if depth == 0:
                        end = q
                        break
        else:
            # Out to the enclosing block, then forward to its close: the guard
            # is alive over that span. Same walk as `lock-reentry.py` does.
            depth, k = 0, pos
            while k > 0:
                if src[k] == "}":
                    depth -= 1
                elif src[k] == "{":
                    depth += 1
                    if depth == 1:
                        break
                k -= 1
            depth, end = 0, len(src)
            for q in range(k, len(src)):
                if src[q] == "{":
                    depth += 1
                elif src[q] == "}":
                    depth -= 1
                    if depth == 0:
                        end = q
                        break
        scope = src[pos:end]

        # `drop(guard)` ends it early; this is how `surface_of` reaches into
        # another module safely, and how `layout` is meant to be read.
        dm = re.search(r"drop\(\s*%s\s*\)" % re.escape(guard), scope)
        if dm:
            scope = scope[: dm.start()]

        hits = sorted({d for d in (dispatch or DISPATCH) if re.search(NOT_A_METHOD + d + r"\b", scope)})
        if hits:
            yield (path, i + 1, hits)


def scan(src, path):
    src = strip_comments(src)
    # The file's own wrappers, added to the names looked for. Computed per
    # file on purpose: a wrapper is a fact about one module, and a global
    # list would need editing every time somebody writes another one.
    dispatch = sorted(set(DISPATCH) | set(local_dispatchers(src)))
    borrowing = borrowing_wrappers(src)
    yield from scan_mutex_guard(src, path, dispatch)
    lines = src.split("\n")
    for i, line in enumerate(lines):
        if not OPENS_A_BORROW.search(line):
            continue
        depth, body = 0, []
        for j in range(i, min(i + 120, len(lines))):
            body.append(lines[j])
            depth += lines[j].count("(") - lines[j].count(")")
            if j > i and depth <= 0:
                break
        text = "\n".join(body)
        opener = OPENS_A_BORROW.search(line)
        wrapper = re.match(r"with_\w+", opener.group(0)) if opener else None
        if "borrow" not in text and not (wrapper and wrapper.group(0) in borrowing):
            # Neither this block nor the helper it goes through touches a
            # `RefCell`. `WINDOWS.with(|w| w.set(...))` is a `Cell`: there is
            # no guard, so there is nothing to be holding when a message goes
            # out. **Derived, not listed** -- `borrowing` is computed from the
            # tree, so a helper written next week is in scope the day it is
            # written, which is the property the literal-word filter this
            # replaces did not have.
            continue
        # **The borrow may be inside the wrapper rather than in this block.**
        # `with_quick(|q| …)` borrows in `with_quick`; the block that dispatches
        # contains no such word. So the whole block is the subject when the
        # opener is one of those, and only a `.with(|` block is trimmed to the
        # part after its own `borrow`.
        tail = text[text.find("borrow"):] if "borrow" in text else text
        # **A call, not a mention.** `edit_proc` is a local dispatcher *and* a
        # struct field; without the `(` this matched
        # `Windows { edit_proc: edit_proc_old }` in `palette.rs` and
        # `search.rs` and reported two windows being *stored* as two windows
        # being *messaged*. Measured: both went away with this one character.
        hits = sorted({d for d in dispatch
                       if re.search(NOT_A_METHOD + d + r"\s*\(", tail)})
        if hits:
            yield (path, i + 1, hits)


# Negative control. A probe that cannot see the bug it was written for reports
# a clean tree for the wrong reason, so prove it can before trusting a zero.
CANARY = '''
fn f() {
    STATE.with(|c| {
        if let Some(st) = c.borrow_mut().as_mut() {
            let _ = SetWindowTextW(st.edit, w!(""));
        }
    });
}
'''
if not list(scan(CANARY, "<canary>")):
    print("FAIL: the probe cannot see the panic it was written for.")
    sys.exit(1)

# The mutex half, in both directions. The bad one is the shape `layout()`
# already had once; the good one is the shape it has now, and without it
# "the drop is honoured" would be an assumption about our own code rather
# than something this file checks.
CANARY_MUTEX_BAD = '''
fn layout() {
    let mut st = state();
    st.dirty = true;
    unsafe { SetWindowPos(hw, None, 0, 0, 1, 1, SWP_NOZORDER); }
}
'''
CANARY_MUTEX_OK = '''
fn layout() {
    let place = {
        let st = state();
        st.places.clone()
    };
    unsafe { SetWindowPos(hw, None, 0, 0, 1, 1, SWP_NOZORDER); }
}
'''
if not list(scan_mutex_guard(CANARY_MUTEX_BAD, "<canary>")):
    print("FAIL: the probe cannot see a STATE guard held across a dispatching call.")
    sys.exit(1)
if list(scan_mutex_guard(CANARY_MUTEX_OK, "<canary>")):
    print("FAIL: the probe fires on work that takes its copy and drops the guard first.")
    sys.exit(1)

# The wrapper the gate used to be blind to. **This is the shape that crashed**:
# `settings_ui.rs` called `set_text` -- three lines around `SetWindowTextW` --
# inside a `borrow_mut`, and with the literal name nowhere in the block this
# file printed a clean report. The block was flagged only because an unrelated
# `SendMessageW` sat beside it, so the report was right by accident.
CANARY_WRAPPER = '''
fn set_text(h: HWND, s: &str) {
    let _ = unsafe { SetWindowTextW(h, PCWSTR(w.as_ptr())) };
}

fn rebuild() {
    ST.with(|c| {
        let mut st = c.borrow_mut();
        set_text(st.save_btn, "Save");
    });
}
'''
if not list(scan(CANARY_WRAPPER, "<canary>")):
    print("FAIL: the probe cannot see a dispatching call made through this file's "
          "own wrapper -- which is the call that crashed the settings page.")
    sys.exit(1)

# And the other direction. A comment is raw text to a regex, so a note *about*
# a dispatching call -- the kind written next to one that was deliberately
# moved out -- must not read as the call itself. A gate that fires on its own
# explanation teaches people to ignore it.
CANARY_COMMENT = '''
fn rebuild() {
    ST.with(|c| {
        let mut st = c.borrow_mut();
        // SetWindowTextW used to be here; it is below, with nothing borrowed.
        st.save_btn = b;
    });
}
'''
if list(scan(CANARY_COMMENT, "<canary>")):
    print("FAIL: the probe fires on a comment that merely names a dispatching call.")
    sys.exit(1)

# The guard spelling this host actually uses. **Without this canary the mutex
# half was green for one reason only: it was looking for a name that had been
# renamed.** Measured before the fix: the old spelling gave one hit, this one
# gave zero.
CANARY_TODAY_GUARD = '''
fn layout(frame: HWND) {
    let Some(mut win) = window(frame) else { return };
    win.dirty = true;
    unsafe { SetWindowPos(hw, None, 0, 0, 1, 1, SWP_NOZORDER); }
}
'''
if not list(scan_mutex_guard(CANARY_TODAY_GUARD, "<canary>")):
    print("FAIL: the probe cannot see a `window()` guard held across a dispatching "
          "call -- the spelling this host uses today.")
    sys.exit(1)

# An `if let` guard dies at its own closing brace. The dispatching call below
# is **after** it, which is the correct pattern; flagging it would teach people
# that doing it right is what this gate complains about. Four of the six hits
# the first draft produced were this.
CANARY_IF_LET_OK = '''
fn go(frame: HWND) {
    if let Some(mut w) = window(frame) {
        w.scale = scale;
    }
    unsafe { let _ = ShowWindow(hwnd, SW_SHOW); }
}
'''
if list(scan_mutex_guard(CANARY_IF_LET_OK, "<canary>")):
    print("FAIL: the probe fires on a dispatching call made after an `if let` "
          "guard has already been dropped.")
    sys.exit(1)

# ...and the same shape with the call *inside* must still be seen, or the arm
# above would be a way to hide from this gate by choosing a different `if`.
CANARY_IF_LET_BAD = '''
fn go(frame: HWND) {
    if let Some(mut w) = window(frame) {
        w.scale = scale;
        unsafe { let _ = ShowWindow(hwnd, SW_SHOW); }
    }
}
'''
if not list(scan_mutex_guard(CANARY_IF_LET_BAD, "<canary>")):
    print("FAIL: the probe cannot see a dispatching call inside an `if let` guard.")
    sys.exit(1)

# A guard used as a temporary is released at the semicolon. `shared().x.take()`
# and `window(f).and_then(..)` are how this host reads one field, and they were
# two more of the six false hits.
CANARY_TEMPORARY = '''
fn go(frame: HWND) {
    let init = window(frame).and_then(|w| w.initial);
    unsafe { let _ = ShowWindow(hwnd, SW_SHOW); }
}
'''
if list(scan_mutex_guard(CANARY_TEMPORARY, "<canary>")):
    print("FAIL: the probe treats a guard used as a temporary as one that is "
          "still alive.")
    sys.exit(1)

# The reason this half was extended at all: raising a UIA event dispatches into
# our own provider, which takes this very lock.
CANARY_UIA = '''
fn go(frame: HWND) {
    let Some(mut win) = window(frame) else { return };
    win.tabs.push(tab);
    crate::uia::raise();
    unsafe { let _ = UiaRaiseStructureChangedEvent(&p, t, id.as_mut_ptr(), 5); }
}
'''
if not list(scan_mutex_guard(CANARY_UIA, "<canary>")):
    print("FAIL: the probe cannot see a UIA event raised while a guard is held -- "
          "which hangs the main thread rather than panicking.")
    sys.exit(1)

root = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "host", "src")
sources = sorted(glob.glob(os.path.join(root, "*.rs")))

# **A gate that scanned nothing exits 0 and reads as green.**
# Measured, not assumed: pointed at a tree where `windows/host/src/` is empty,
# this gate printed `scanned 0 files` and then its own all-clear, and returned
# 0. **The count was already on the screen -- nothing acted on it.**
#
# `ps1-parses.py` is the model. What has to be non-empty is the *subject set*,
# not the hit count: zero hits is a real pass, zero files is not an answer.
if not sources:
    print(f"FAIL: no .rs file under {root}; this gate is looking in the wrong "
          f"place. It did not find a clean tree -- it found nothing to look "
          f"at, and those two exit the same way unless this line exists.")
    sys.exit(1)

found, unexpected = {}, []
for path in sources:
    name = os.path.basename(path)
    with open(path, encoding="utf-8") as fh:
        for _, ln, hits in scan(fh.read(), name):
            found.setdefault(name, []).append((ln, hits))

print("probe self-test: OK (RefCell borrow; guards spelled `state()`, "
      "`let ... else` and `if let`; temporaries ignored; UIA raises seen; "
      "local wrappers; comments ignored)")
print(f"scanned {len(sources)} files")  # the list above, not a second glob
# **Printed with the result, every run.** The narrowness of this gate was never
# the defect; the unqualified all-clear was. See the reach note in the header.
print("  reach: windows/host/src/*.rs only. `src/` (the Zig core) is NOT scanned "
      "and this result says nothing about it -- measured: 0 `RefCell` there, and "
      "DISPATCH is all Win32, so this rule has no subject on that side.\n")
for name, sites in sorted(found.items()):
    note = KNOWN.get(name)
    for ln, hits in sites:
        print(f"  {name}:{ln}  {', '.join(hits)}")
    if note:
        print(f"    checked, safe: {note}\n")
    else:
        unexpected.append(name)
        print("    *** NOT IN THE CHECKED LIST -- someone must check it ***\n")

if unexpected:
    print(f"FAIL: {len(set(unexpected))} unchecked file(s): {sorted(set(unexpected))}")
    sys.exit(1)
missing = sorted(set(KNOWN) - set(found))
if missing:
    print(f"note: {missing} no longer hit; drop them from KNOWN.")
print("OK: every hit is one that was checked by hand.")
