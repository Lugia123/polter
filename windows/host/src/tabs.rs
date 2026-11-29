//! The tab model, and the window-state actions that come with it.
//!
//! **Why child windows.** A libghostty surface is bound to one HWND for its
//! whole life (`ghostty_surface_config_s.platform.win32.hwnd`), and
//! `wgl.zig` takes a `CS_OWNDC` device context for that window and keeps it
//! for the life of the GL context. So a tab cannot be a repaint of one
//! window -- each tab needs its own HWND. The top-level window becomes a
//! frame that owns a tab strip; each tab is a `WS_CHILD` window that fills
//! the rest and owns exactly one surface.
//!
//! **Why every mutation runs on the main thread.** `action_cb` is called
//! from whichever thread the core is on. Creating and destroying windows off
//! the owning thread is undefined in Win32, so an action that changes the
//! tab set is queued and a message is posted; `wndproc` drains the queue.
//! Actions that only read, or that Windows already marshals (`SetWindowText`),
//! are done inline.
//!
//! **Why the child windows take keyboard focus.** Keys and the IME belong to
//! whichever surface they are typed into, and the only thing that knows which
//! surface that is, is the window they arrived at. So the active tab's child
//! window holds the focus and its window procedure owns `WM_KEY*`, `WM_CHAR`
//! and the TSF document; the frame forwards focus down rather than handling
//! any of it. Keeping the keyboard on the frame instead would have meant a
//! second piece of state saying which surface a key was meant for -- one that
//! can disagree with the focus Windows already tracks.

use std::ffi::c_void;
use std::sync::Mutex;

use windows::core::{w, PCWSTR};
use windows::Win32::Foundation::{HWND, LPARAM, LRESULT, RECT, WPARAM};
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::UI::Input::KeyboardAndMouse::{GetFocus, SetFocus};
use windows::Win32::UI::Input::KeyboardAndMouse::{ReleaseCapture, SetCapture};
use windows::Win32::UI::WindowsAndMessaging::*;

use polter_control_room::rules::{self, Kind};
// What is being closed, and what the box says about it: macOS's words and
// buttons (task 1757).
use polter_settings_shell::close_confirm::{self, Subject};
use polter_split_tree::{Focus, NewSplit, PaneId, Placement, Rect as TreeRect, Side, Tree};

use crate::ffi::*;
use crate::i18n::tr;
use crate::{api, logf, plogf, wlogf};

/// Posted to the frame window when the action queue has something in it.
pub const WM_POLTER_OP: u32 = WM_APP + 1;

/// One leaf of a tab's split tree: a window, and the surface bound to it.
///
/// **A pane is a window because it has to be.** A libghostty surface is bound
/// to one HWND for its whole life, and `wgl.zig` keeps a `CS_OWNDC` device
/// context for that window -- so a split cannot be "one surface drawing two
/// regions". macOS can nest `NSView`s inside a single surface's view; Windows
/// cannot, and that is why the tree's leaves are HWNDs here.
pub struct Pane {
    /// Stable identity, and what the tree stores. **Never an index**: panes
    /// are reordered and removed, and an index would silently come to mean a
    /// different pane.
    pub id: PaneId,
    pub hwnd: isize,
    pub surface: usize,
    /// Whether **this pane's terminal** is shielded, as its own last
    /// `poltergeist_mark` said. `Tab::shielded` is the tab's badge and takes
    /// whichever pane's mark came last; a screenshot an agent takes must
    /// black out the shielded terminal and no other, so it reads this
    /// (`shielded_pane_hwnds`).
    ///
    /// `None` while not told yet: a pane restored from a project with its
    /// shield on, before the shield has been handed back to the core
    /// (`PaneMarks::waiting`). A project save keeps the file's word for it
    /// then, rather than writing "off" (task 1700).
    pub shielded: Option<bool>,
    /// What a person has marked on this pane's terminal, as the core last
    /// said (`poltergeist_pane`, task 1700), and whether this pane's own
    /// mark says it is the supervisor. **On the pane, not on the tab**: a
    /// colour is one terminal's, and the tab's dots are read off its panes.
    pub marks: PaneMarks,
    /// This pane's own last-reported `PWD` (`GHOSTTY_ACTION_PWD`), independent
    /// of `Tab::cwd`.
    ///
    /// **Added for project save (task 533), not a replacement for `Tab::cwd`.**
    /// Before this field existed, `set_cwd_for_surface` wrote only
    /// `tab.cwd`, keyed by surface for *routing* but landing on one field
    /// shared by every pane in the tab -- so a three-pane tab in three
    /// different directories remembered only whichever pane reported last,
    /// and the other two directories were never recorded anywhere, not
    /// merely un-read. `apply_pane_cwd`'s tests exercise exactly that case.
    /// `Tab::cwd` keeps being written the same way it always was (see
    /// `apply_pane_cwd`) -- reopen-a-single-tab still wants "wherever it was
    /// last", and nothing reading `Tab::cwd` today needed to change.
    pub cwd: Option<String>,
    /// This pane's own last-reported shell title, independent of
    /// `Tab::title`. Same reasoning as `cwd` above; see `apply_pane_title`.
    pub title: Option<String>,
    /// This pane's opaque command-history handle (`GHOSTTY_ACTION_HISTORY_FILENAME`,
    /// `Action.Key.history_filename`), for `project::SavedLeaf::history`.
    ///
    /// **Unlike `cwd`/`title`, there is no `Tab`-level fallback for this to
    /// preserve** -- this is new with task 533, not a fix for something that
    /// already existed at tab granularity. And unlike `cwd`, this has no
    /// "changes later" case to handle: per the action's doc comment it is
    /// "fixed at spawn and never changes", so once set it is set for the
    /// pane's whole life.
    ///
    /// **Always arrives before the `Pane` exists.** The action fires
    /// synchronously inside `ghostty_surface_new` (again per its doc
    /// comment) -- the same timing `pending_cwd`'s doc comment describes for
    /// the *first* `pwd`, except this one has no later report to fall back
    /// on if the first is missed. See `pending_history` (on `State`) and its
    /// three call sites in `create_pane`'s callers.
    pub history: Option<String>,
    /// This pane's scrollback snapshot in the project it was last saved into
    /// or loaded from. **The pane's for life** -- given the first time the
    /// pane is saved into a project (`project::Allocator`), handed back when
    /// a project restores it, and never derived from where the pane sits in
    /// the tree: two panes swapped would otherwise each save into the
    /// other's file.
    ///
    /// **A `Journaled`, not a bare `Slot`**: the only way to make one asks
    /// the core to keep this pane's scrollback written to that file as it
    /// runs (`journal::start`), so a pane cannot be given a name that
    /// nothing writes to after the save.
    pub scrollback: Option<crate::journal::Journaled>,
    /// The snapshot this pane was restored from, **not journaled yet**: a
    /// pane made from a project holds it here until the page it is on has
    /// been built whole (`begin_journals`), and a page taken back writes
    /// nothing (task 1609; `journal::Held`).
    pub held: Option<crate::journal::Held>,
    /// Whether the core was last told this terminal cannot be seen because
    /// it is stacked behind another (`ghostty_surface_set_occlusion`, task
    /// 1583). Set and cleared by `layout` only, so it is told once per
    /// change and not on every layout.
    pub behind_said: bool,
}

/// The flag a tab's cluster draws for the supervisor's pane
/// (`ghostty_poltergeist_flag_e`): none, raised (it is at work), lowered (it
/// has been quiet a long time).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Flag {
    None,
    Raised,
    Lowered,
}

/// What a person has marked on a pane's terminal, and what the host has
/// been told of it (`pane-color-interface.md` §3, §7.2).
///
/// **`None` is "not told yet", which is not the default.** A pane made the
/// ordinary way is told the defaults by the core as it is made, so it starts
/// with them. A pane restored from a project with marks on it starts with
/// `None` and waits (`waiting`): the core's first word on it is the
/// defaults, said before anything was handed back, and believing it would
/// write the defaults over the project at the next save.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct PaneMarks {
    /// The colour set, not the colour shown: a supervisor with none set is
    /// drawn purple, and that is the drawing's rule (`pane::badge_ground`).
    pub color: Option<polter_projectfile::PaneColor>,
    pub workers: Option<polter_projectfile::Workers>,
    pub flag: Flag,
    /// This pane's own last mark said it is the supervisor. What a project
    /// save takes the seat from (§7.1); `Tab::role` is the tab's, and is
    /// whichever pane's mark came last.
    pub supervisor: bool,
    pub waiting: polter_projects::handback::Waiting,
}

impl PaneMarks {
    /// A terminal just made: what the core's first word on it says.
    pub const NEW: PaneMarks = PaneMarks {
        color: Some(polter_projectfile::PaneColor::None),
        workers: Some(polter_projectfile::Workers::Allowed),
        flag: Flag::None,
        supervisor: false,
        waiting: polter_projects::handback::Waiting::No,
    };

    /// A terminal made from a project leaf with `marks` on it: told nothing
    /// until they have been handed back, when there are any.
    pub fn restored(marks: polter_projects::handback::Marks) -> PaneMarks {
        let waiting = polter_projects::handback::Waiting::for_restored(marks);
        match waiting {
            polter_projects::handback::Waiting::No => PaneMarks::NEW,
            polter_projects::handback::Waiting::ToHandBack(_) => PaneMarks { color: None, workers: None, waiting, ..PaneMarks::NEW },
        }
    }
}

/// A tab's identity. **Never an index, and never reused.**
///
/// A newtype rather than a bare `u64` because tab ids and pane ids come out
/// of the *same* counter: with two id spaces sharing one allocator, passing
/// one where the other belongs would not collide, it would just quietly find
/// nothing. This turns that into a compile error.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct TabId(pub u64);

/// What a terminal tab holds: a tree of panes, and which of them has focus.
pub struct Terminal {
    pub tree: Tree,
    pub panes: Vec<Pane>,
    pub focused: PaneId,
}

/// What the control room's tab holds: the one window its panel is drawn in.
/// **No surface, no pane, no tree** -- which is the whole reason `Body`
/// exists.
pub struct RoomTab {
    /// The panel's child window (`control_room.rs`). `isize` for the reason
    /// `Pane::hwnd` is.
    pub hwnd: isize,
}

/// What is inside a tab.
///
/// **`tree`, `panes` and `focused` used to be fields of `Tab`**, and every
/// one of the 87 places that read them assumed a tab is a terminal. They
/// moved in here so that none of those places compiles without saying what
/// it does for a tab that has no terminal in it
/// (`dev-docs/windows/control-room.md`, 2.1 has each of them by kind).
///
/// ⚠️ **Matched in full wherever it is matched**: no `_ =>`, no `if let`,
/// no `matches!`. A third kind of tab must be a compile error at every one
/// of them, not a quiet fall into whichever arm was written second.
/// `windows/tools/a-tab-body-is-matched-in-full.py` reads for that.
pub enum Body {
    Terminal(Terminal),
    ControlRoom(RoomTab),
}

/// What gets the keyboard and the content area when a tab is in front.
pub enum Front<'a> {
    /// The tab's focused pane.
    Pane(&'a Pane),
    /// The control room's panel.
    Room(isize),
    /// A terminal tab whose focused pane is not among its panes: a tab
    /// mid-teardown, or one whose last pane has gone.
    NoPane,
}

/// One tab: what is in it, and a label.
pub struct Tab {
    pub id: TabId,
    pub body: Body,
    pub title: String,
    /// What Poltergeist has made of this terminal, as the core last said.
    /// `ghostty_action_poltergeist_role_e`: 0 none, 1 supervisor, 2 watched.
    ///
    /// **Kept here rather than asked for on demand because there is nothing
    /// to ask.** The core announces a mark through `poltergeist_mark` and
    /// publishes no getter, so a menu item that wants to tick itself has to
    /// have been listening. Before this field the Windows host discarded the
    /// action entirely.
    pub role: u8,
    pub shielded: bool,
    /// The user is holding this terminal to its work.
    ///
    /// **Here for the same reason `role` and `shielded` are here, and it
    /// arrived late for a reason worth keeping**: until task 276 the core's
    /// `poltergeist_mark` did not carry it. The hold lived only in the
    /// prefix's glyphs, `set_mark_for_surface` did not keep the prefix, and
    /// so the hold row was the one toggle in the menu that could never show
    /// its own state.
    pub held: bool,
    /// The user has allowed a supervisor to answer this terminal's permission
    /// prompts. **No glyph on the tab**, unlike the three above: they are
    /// promises to the person sitting here, this is a permission they granted
    /// to somebody else, and it is shown in the menu it was granted from.
    /// The persona half of the same mark. **Beside the other bits, not in a
    /// second store**: this file's own comment on `mark_for_surface` records
    /// that every consumer which cached a mark separately became a second
    /// place for one fact to be right, and that shape has gone wrong here
    /// four times.
    ///
    /// `None` means no mark carrying a persona has arrived for this tab yet,
    /// which is **not** the same as "no persona chosen" -- the core says that
    /// with a `key` of null inside a persona that is always present.
    pub persona: Option<crate::personas::TabPersona>,
    pub may_authorise: bool,
    /// This terminal, **as a supervisor**, lets the workers it minds name
    /// each other directly rather than having those mentions rewritten to it.
    ///
    /// False on anything that is not a supervisor -- and false there means
    /// "nothing for this to be about", not "switched off". That is why the
    /// menus leave the row out on a worker instead of greying it: greyed
    /// says "not now", and on a worker the answer is never.
    pub worker_mentions: bool,
    /// The shell's working directory, as the core last reported it
    /// (`GHOSTTY_ACTION_PWD`). Kept so a reopened tab lands where the closed
    /// one was, which is the whole of what makes "reopen" different from
    /// "new tab".
    pub cwd: Option<String>,
    /// The name **the user gave this tab**, as opposed to the one the program
    /// inside it announced.
    ///
    /// **Two different facts that were one field, and that is the whole of the
    /// defect this exists to fix.** A reopened tab had its name restored and
    /// then lost it a moment later, because the freshly started `cmd` sends
    /// its own `OSC 0` and the host wrote it over the top -- leaving a log
    /// line claiming a title had been restored and a strip showing
    /// `C:\WINDOWS\system32\cmd.exe`. The log and the screen disagreed, and
    /// the log was the one that was wrong.
    ///
    /// macOS keeps the same split (`titleOverride` in
    /// `BaseTerminalController`) and is explicit about the precedence: "When
    /// set, this takes precedence over the computed title from the terminal."
    /// Only this field is worth remembering across a close; the program's own
    /// title belongs to the program that is gone.
    /// A name somebody chose for this tab, and who chose it.
    ///
    /// **`None` means nobody has, so the program's own title shows.** Set,
    /// it outranks the program from then on -- see `rename_tab`.
    pub title_override: Option<PinnedTitle>,
}

impl Tab {
    /// Which kind of tab this is, for the questions whose answer depends on
    /// it. The answers themselves are `polter_control_room::rules`.
    pub fn kind(&self) -> Kind {
        match &self.body {
            Body::Terminal(_) => Kind::Terminal,
            Body::ControlRoom(_) => Kind::ControlRoom,
        }
    }

    /// Whether this tab is the control room's. **Matched in full**: a third
    /// kind of tab has to answer here rather than falling quietly into "not
    /// the control room" at each caller, which is the shape `Body`'s own
    /// comment forbids and `a-tab-body-is-matched-in-full.py` reads for.
    pub fn is_control_room(&self) -> bool {
        match &self.body {
            Body::ControlRoom(_) => true,
            Body::Terminal(_) => false,
        }
    }

    /// **The terminals in this tab.** A control room has none, and that is
    /// the true answer for everything that looks a terminal up by its
    /// surface, its window or its id: it is not in there.
    pub fn panes(&self) -> &[Pane] {
        match &self.body {
            Body::Terminal(t) => &t.panes,
            Body::ControlRoom(_) => &[],
        }
    }

    pub fn panes_mut(&mut self) -> &mut [Pane] {
        match &mut self.body {
            Body::Terminal(t) => &mut t.panes,
            Body::ControlRoom(_) => &mut [],
        }
    }

    /// **The split tree, for whoever is about to split, zoom or resize.**
    /// `None` for a control room, and the caller has to say what it does
    /// then -- there is nothing here to fall back to.
    pub fn terminal(&self) -> Option<&Terminal> {
        match &self.body {
            Body::Terminal(t) => Some(t),
            Body::ControlRoom(_) => None,
        }
    }

    pub fn terminal_mut(&mut self) -> Option<&mut Terminal> {
        match &mut self.body {
            Body::Terminal(t) => Some(t),
            Body::ControlRoom(_) => None,
        }
    }

    /// What gets the keyboard and the content area when this tab is in
    /// front.
    pub fn front(&self) -> Front<'_> {
        match &self.body {
            Body::Terminal(t) => match t.panes.iter().find(|p| p.id == t.focused) {
                Some(p) => Front::Pane(p),
                None => Front::NoPane,
            },
            Body::ControlRoom(r) => Front::Room(r.hwnd),
        }
    }

    /// The focused pane's id; none in a control room.
    pub fn focused(&self) -> Option<PaneId> {
        self.terminal().map(|t| t.focused)
    }

    fn pane(&self, id: PaneId) -> Option<&Pane> {
        self.panes().iter().find(|p| p.id == id)
    }

    /// The focused pane of a terminal tab. **`None` covers two things** --
    /// a control room, and a terminal tab with no such pane -- so it is for
    /// callers that want a *terminal* and have nothing to do without one
    /// (a surface to send a binding to). Whoever is deciding where the
    /// keyboard goes asks `front`, which keeps the two apart.
    fn focused_pane(&self) -> Option<&Pane> {
        match self.front() {
            Front::Pane(p) => Some(p),
            Front::Room(_) => None,
            Front::NoPane => None,
        }
    }
}

pub enum Op {
    /// Where the new tab's shell starts (`None` means wherever the asking
    /// terminal is standing, which is what a keybinding means).
    NewTab(Option<String>),
    /// A new tab running `command` instead of the configured shell, in
    /// `cwd`: a row of the strip's shell list (task 1804). Named fields, for
    /// the reason `NewTab` the struct gives -- two strings side by side.
    NewTabRunning { command: String, cwd: Option<String> },
    /// Rearrange this tab's panes into a shape given from outside.
    ///
    /// **Queued like every other mutation**, and for the sharper of the two
    /// reasons: it makes windows, and `CreateWindowExW` sends `WM_CREATE`
    /// and `WM_SIZE` back into our own window procedure before it returns --
    /// so doing it anywhere the `STATE` lock might be held is a deadlock,
    /// not a race. Running it here means the lock is not held: `run_ops`
    /// takes it to dequeue and drops it before the arm runs.
    /// The shape, **the pane the call named**, and the cell to answer in.
    ///
    /// ⚠️ The pane is carried for one reason: it says **which tab**. Without
    /// it this landed on `win.active`, so opening a tab between the call and
    /// the op moved the layout to the new one -- task 407.
    ApplyLayout(crate::layout::Shape, Option<PaneId>, crate::layout::Outcome),
    /// A tool's layout (task 1571): `ApplyLayout` that may also name panes in
    /// other tabs and windows, and **moves** them -- or puts the shape in a
    /// new tab or window (`layout::Where`). Kept apart from `ApplyLayout`,
    /// which a saved project also queues, so that path is unchanged.
    ArrangeLayout(crate::layout::Shape, Option<PaneId>, crate::layout::Where, crate::layout::Outcome),
    /// `terminal_tab_move` (task 1571): the tab holding surface `.0` to
    /// place `.1`, in the window of surface `.2` (0: its own).
    MoveTabForTool(usize, usize, usize, crate::layout::Outcome),
    /// `terminal_stack` (task 1797, `poltergeist_move_pane`): the terminal
    /// of surface `.0` to where the terminal of surface `.1` is -- onto its
    /// place's stack, behind, or (`.2`) a place of its own to the right.
    MovePaneForTool(usize, usize, bool, crate::layout::Outcome),
    /// A second top-level window, with a tab in it.
    ///
    /// **Queued for the same reason `NewTab` is**, and it is the stronger
    /// case of the two: this one makes a frame *and* a surface, and both
    /// have to happen on the thread that owns windows.
    NewWindow,
    // ⚠️ **No `CloseTab(mode)` here, and that is the fix for issue #24.** It
    // carried the keyboard's `close_tab` into the queue undecided, and the
    // queue is the one place a confirmation cannot be asked (see `ask`), so
    // `ctrl+shift+w` closed busy tabs without a word. The action is now
    // decided on the window's thread (`close_tab_mode_asking`); a variant
    // that closes tabs by mode would be a way to skip that again.
    GotoTab(i32),
    /// Make one **named** tab active.
    ///
    /// **Carries a `TabId` and not an index, unlike `GotoTab`**, and the
    /// difference matters at exactly the moment this op exists for: it is
    /// queued by a UI Automation client on some other thread, and between the
    /// queueing and the running a tab can be closed, moved or dragged to
    /// another strip. An index resolved later would then name a different tab
    /// -- silently, and looking entirely correct.
    ActivateTab(TabId),
    /// Open the strip's root menu, as clicking its button does.
    ///
    /// **Queued rather than called**, for a reason stronger than the usual
    /// one: the menu is a `TrackPopupMenu`, which runs a modal message loop
    /// belonging to the thread that owns the window. Called from a UI
    /// Automation client's thread it would either fail or pump somebody
    /// else's messages.
    ShowRootMenu,
    /// What the core's `move_tab` action carries: a relative shift of the
    /// active tab. Kept faithful to the action rather than resolved at the
    /// call site, because the tab set can change between queueing and running.
    MoveTabBy(i64),
    ToggleFullscreen,
    ToggleMaximize,
    ResetWindowSize,
    /// A program announced its own title. **Carries the surface it came
    /// from**, because the tab it belongs to is not necessarily the tab in
    /// front: a build running in a background tab renames itself as it goes.
    ///
    /// A `usize` rather than a `Surface`, matching `Pane.surface`: this queue
    /// lives behind the `STATE` mutex, and a raw pointer in it would make the
    /// whole of `State` un-`Send`.
    /// A tab's name. **`explicit` is the whole of task 420**: the program's
    /// own title (OSC 0/2, arriving as `set_title`) and a name somebody chose
    /// (`set_tab_title`) used to queue the identical op, so this host could
    /// not tell them apart and the last writer won -- which is the program,
    /// every prompt, forever.
    SetTabTitle { surface: usize, title: String, explicit: bool },
    CopyTitleToClipboard,
    /// The core's `present_terminal`: bring **this surface** forward -- its
    /// window, its tab, and its place in a stack.
    ///
    /// **Carries the surface**, which it did not until task 1690: all it
    /// had was the window, so a terminal in a tab behind or stacked behind
    /// another was "presented" by raising a window that showed something
    /// else. A `usize` for the reason `SetTabTitle`'s is.
    PresentTerminal(usize),
    /// The core's `polter_highlight` (task 1690): light surface `.0` for
    /// `.1` seconds (0 ends it) with the label `.2`, and answer in `.3`.
    /// Queued and drained like `MoveTabForTool`, for its reason.
    Highlight(usize, u32, Option<String>, crate::layout::Outcome),
    /// `ghostty_action_split_direction_e`.
    /// The direction, where the new pane's shell starts (`None` means
    /// wherever the split source is standing), and **which pane to split**
    /// (`None` means the focused one, which is what a keybinding means).
    /// The last is whether it was asked with somewhere to write the answer
    /// -- an agent's, through the core -- rather than by a key
    /// (`lend::may_split`).
    NewSplit(i32, Option<String>, Option<PaneId>, bool),
    /// One of the stack's verbs (`pane_stack`, task 1583), on the place the
    /// pane it names is in (`None`: the focused one).
    PaneStack(polter_split_tree::stack::Verb, Option<PaneId>),
    /// A worker the core stacks in front in the place of the pane it names
    /// (`poltergeist_new_stacked`, task 1797): the directory it named
    /// (`None`: where the joined terminal is standing). The keyboard stays
    /// where it was (`stack::focus_after_new`).
    WorkerStacked(Option<String>, Option<PaneId>),
    /// `ghostty_action_goto_split_e`.
    /// The direction, and **which pane to move from** (`None` means the
    /// focused one, which is what a keybinding means).
    GotoSplit(i32, Option<PaneId>),
    /// amount in pixels, `ghostty_action_resize_split_direction_e`.
    /// The amount, the side, and **which pane to resize** (`None` means the
    /// focused one).
    ResizeSplit(u16, i32, Option<PaneId>),
    EqualizeSplits,
    /// **Which pane to zoom** (`None` means the focused one).
    ToggleSplitZoom(Option<PaneId>),
    /// A surface asked to be closed: its pane goes, and the tab with it if it
    /// was the last one. Carries the pane id, which is the surface userdata.
    ClosePane(PaneId),
    /// The quick terminal, which is not a tab and not a pane -- but the queue
    /// is how anything reaches the thread that owns windows, so it comes
    /// through here too.
    ToggleQuickTerminal,
    /// A tab whose surface is not the default one: the chat terminal, today.
    /// Queued like every other window-making request, because `create_tab`
    /// must run on the thread that owns windows.
    NewTabWith(NewTab),
    /// Put a closed tab back: its shell starts in `cwd`, it gets its old name
    /// back, and it goes back to `index` rather than onto the end.
    ///
    /// **Queued rather than done at the menu**, because it makes a window,
    /// and `create_tab` must run on the thread that owns them.
    ReopenTab {
        cwd: String,
        title: String,
        index: usize,
    },
    /// `poltergeist_close`: an agent asking, through the tool surface, for a
    /// tab or a window to go.
    ///
    /// **Carries the tab, not a mode.** The keyboard's `close_tab` resolves
    /// against the tab in front (`close_tab_mode_asking`), which is right for
    /// a key press and wrong here: the action names the surface it was sent for, and that surface's
    /// tab need not be the one in front -- an agent works in a background
    /// tab, which is the whole point of the tool. Closing "the active tab"
    /// would look completely normal and take the wrong terminal.
    PoltergeistClose {
        tab: TabId,
        /// `ghostty_action_poltergeist_close_scope_e`.
        scope: i32,
    },

    /// Take one tab out of this window and give it a window of its own.
    ///
    /// **Carries the tab's identity, not its index.** The queue can hold this
    /// behind other ops that reorder or close tabs, and "the third one" would
    /// by then name a different tab -- the trap `MoveTabBy` documents on its
    /// own payload and `move_tab_to` re-states.
    ///
    /// **Queued rather than done at the call site** for the strongest form of
    /// the reason `NewWindow` gives: it creates a frame *and* reparents live
    /// surface windows, both of which are the owning thread's work.
    MoveTabToNewWindow {
        tab: TabId,
    },

    /// `toggle_poltergeist_control_room`: go to the control room, opening it
    /// as this window's first tab when the application has none.
    ///
    /// **Queued**, for `NewTab`'s reason: opening it makes a window. The
    /// key binding arrives through the core on whichever thread it is on;
    /// the menu and the command palette queue the same op, so there is one
    /// way in.
    ToggleControlRoom,
}

impl Op {
    /// A short, stable name for the log.
    ///
    /// **Spelled out rather than derived from `Debug`.** `Debug` on these
    /// variants prints their payloads -- a whole `NewTab` struct, a title, a
    /// directory -- and the queue's lines are read by eye in pairs (`queued`
    /// then `running`), so they have to be short enough to compare at a
    /// glance and stable enough that a payload change does not rewrite them.
    pub fn name(&self) -> &'static str {
        match self {
            Op::NewTab(_) => "NewTab",
            Op::NewTabRunning { .. } => "NewTabRunning",
            Op::ApplyLayout(..) => "ApplyLayout",
            Op::ArrangeLayout(..) => "ArrangeLayout",
            Op::MoveTabForTool(..) => "MoveTabForTool",
            Op::MovePaneForTool(..) => "MovePaneForTool",
            Op::NewWindow => "NewWindow",
            Op::GotoTab(_) => "GotoTab",
            Op::ActivateTab(_) => "ActivateTab",
            Op::ShowRootMenu => "ShowRootMenu",
            Op::MoveTabBy(_) => "MoveTabBy",
            Op::ToggleFullscreen => "ToggleFullscreen",
            Op::ToggleMaximize => "ToggleMaximize",
            Op::ResetWindowSize => "ResetWindowSize",
            Op::SetTabTitle { .. } => "SetTabTitle",
            Op::CopyTitleToClipboard => "CopyTitleToClipboard",
            Op::PresentTerminal(_) => "PresentTerminal",
            Op::Highlight(..) => "Highlight",
            Op::NewSplit(..) => "NewSplit",
            Op::PaneStack(..) => "PaneStack",
            Op::WorkerStacked(..) => "WorkerStacked",
            Op::GotoSplit(..) => "GotoSplit",
            Op::ResizeSplit(..) => "ResizeSplit",
            Op::EqualizeSplits => "EqualizeSplits",
            Op::ToggleSplitZoom(_) => "ToggleSplitZoom",
            Op::ClosePane(_) => "ClosePane",
            Op::ToggleQuickTerminal => "ToggleQuickTerminal",
            Op::NewTabWith(_) => "NewTabWith",
            Op::ReopenTab { .. } => "ReopenTab",
            Op::PoltergeistClose { .. } => "PoltergeistClose",

            Op::MoveTabToNewWindow { .. } => "MoveTabToNewWindow",
            Op::ToggleControlRoom => "ToggleControlRoom",
        }
    }
}

/// Everything that belongs to **one window**.
///
/// **Only three fields, and the shortness is the point.** A second window
/// does not get a copy of `State`: `next_id` hands out `TabId`s and `PaneId`s
/// that are unique *in this process*, and a per-window copy of it would give
/// two windows each a `Tab(1)`. That is not merely confusing --
/// `windows/tools/window-tagged-logs.py` excuses any log line that mentions a
/// `TabId` on the grounds that an id is already unambiguous, and duplicating
/// the counter takes that premise away **while the checker carries on
/// reporting green**. `initial_input` is the same shape: copied, every new
/// window would replay `--polter-host-clock`'s text into its first shell.
///
/// So the split is by field, not by struct, and the fields that move are the
/// ones a window genuinely owns: which tabs are in it and which of them is in
/// front. The rest -- `scale`, `min_*`, `pre_fullscreen`, the op queue --
/// are still one copy between all windows, which is **wrong and known to be
/// wrong**; see `State`. Sorting those out is B1-a, and each has its own
/// answer rather than one blanket one.
pub struct WindowState {
    /// The frame's `HWND`. `isize` rather than `HWND` because `State` has to
    /// be `Send` and a raw pointer is not.
    pub frame: isize,
    /// This window's identity for `ghostty_action_poltergeist_grouping_s`
    /// (task 581/650) -- out of `take_id()`, the same never-reused counter
    /// `TabId`/`PaneId` come from, and for the same reason `HWND` cannot be
    /// used here: a frame's `HWND` is recycled by Windows once the window is
    /// destroyed, and a key that can come back for a different window is not
    /// a key, it is an alias waiting for two windows to collide under it.
    /// `take_id()` never goes backward, so this one cannot.
    pub id: u64,
    pub tabs: Vec<Tab>,
    pub active: usize,
    /// The window's own queue of pending mutations.
    ///
    /// **One queue per window, rather than one queue with a target on each
    /// op.** Both designs answer "whose op is this"; they differ on the day
    /// the window goes away before its op runs, and that difference is the
    /// whole reason to choose deliberately rather than by convenience:
    ///
    ///  - **Per window (this one).** The queue is part of the window, so it
    ///    goes when the window goes. There is no moment at which a live op
    ///    holds a dead window's handle, so there is nothing to resolve, and
    ///    therefore nothing that can resolve *wrongly*.
    ///  - **One queue, targets on the ops.** The op outlives its window and
    ///    has to be refused at the front of the queue. That is a correct
    ///    design, but it has a failure mode this one cannot have: the refusal
    ///    is a check somebody has to write, and if it is missing or wrong the
    ///    fallback is "run it on the current window" -- a tab from the window
    ///    you just closed silently appearing in another one.
    ///
    /// The cost of this choice is that dropping a closed window's ops is
    /// **normal completion here, not a defect**, which is worth saying next to
    /// E4 ("closing a window must do none of the things quitting does"):
    /// discarding that window's queue is part of the window closing, not part
    /// of anything shutting down.
    pub ops: Vec<QueuedOp>,
    /// From the `size_limit` action: the smallest the core says this window
    /// may be. Reported to Windows through `WM_GETMINMAXINFO`.
    ///
    /// **Per window because the message is.** `WM_GETMINMAXINFO` arrives at a
    /// frame and is answered for that frame; with one copy between them, a
    /// limit computed for window 2's cell grid became the floor window 1
    /// could not be dragged below.
    pub min_w: u32,
    pub min_h: u32,
    pub max_w: u32,
    pub max_h: u32,
    /// Saved frame state while fullscreen, so the toggle can undo itself.
    ///
    /// **The clearest of the lot.** One copy, two windows: window 2 goes
    /// fullscreen and overwrites the placement window 1 was going to be
    /// restored to, and window 1 comes out of fullscreen the size and place
    /// of window 2.
    pub pre_fullscreen: Option<(WINDOWPLACEMENT, isize)>,
    /// This window's content scale, from the DPI of the display it is on.
    ///
    /// **Structurally per window; not claimed as verified.** Two monitors of
    /// different DPI is the case this matters for, and the machine these are
    /// tested on has one screen -- where both windows necessarily report the
    /// same number, so "print both and compare" is a criterion that cannot
    /// fail. What is checked is that the two are separately addressable and
    /// that `WM_DPICHANGED` writes only the window it arrived at.
    pub scale: f64,
    /// The size this window's first surface asked for, for
    /// `reset_window_size`.
    pub initial: Option<(u32, u32)>,
    /// **The directory actually handed to `sc.working_directory`** by the
    /// last `create_pane` in this window, or `None` when none was.
    ///
    /// Written where the pointer is set, read by the restore log line. It
    /// exists because that line must report the value that was *used*, not
    /// the one the caller meant to use -- the same value right up until the
    /// moment worth catching, when the string could not be made into a
    /// `CString` and the shell quietly started somewhere else.
    ///
    /// **Per window, though it is only ever read immediately after being
    /// written.** "Only ever" is a property of today's call order, not of the
    /// field; a reopen in window 2 that reported window 1's directory would
    /// be a line that is wrong about the one thing it exists to be right
    /// about.
    pub last_pane_cwd: Option<String>,
    /// The shape the last layout pass gave this window, as text.
    ///
    /// **This exists so the per-pane layout lines can stop lying by
    /// omission.** Those lines are capped at the first 40 layouts of the
    /// process, and `dev-docs/windows/split-target-criteria.md` reads them back
    /// as its verdict for two of its three cells -- so on the 41st layout
    /// that criterion silently stops being able to fail, and "the panes were
    /// never moved" and "the cap ran out" produce the same empty search.
    ///
    /// Comparing this against the shape about to be applied gives the cap an
    /// escape that is true exactly when there is something new to say: a
    /// split, a close, a zoom, a tab switch and a resize all change it, while
    /// a window that is laid out again into the same rectangles stays quiet.
    ///
    /// **Text, not a hash.** A hash is shorter and would collide roughly
    /// never -- but "roughly never" buys a silent suppression of the one line
    /// somebody is reading, which is the entire fault being repaired here. A
    /// window has a handful of panes; the string is cheap.
    pub last_layout: Option<String>,
    /// The pane the control room is showing on its right-hand side: the
    /// selected group's supervisor, when that terminal is in a tab of this
    /// same window (`polter_control_room::lend`).
    ///
    /// **The pane does not leave its tab.** It stays in its tab's tree and
    /// its `panes`, so closing it, splitting beside it and saving its tab
    /// find it where they always did; all this changes is where `layout`
    /// puts its window while the control room's tab is in front. With any
    /// other tab in front this is not looked at -- see `shown_on_loan`.
    pub lent: Option<Lent>,
    /// The frames round the panes of the tab in front, as the last layout
    /// left them (`pane_frames.rs`): what the frame window paints where its
    /// panes are not, and what a change of the snapshot is compared with.
    pub pane_frames: crate::pane_frames::Frames,
}

/// One pane on loan to the control room.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Lent {
    pub pane: PaneId,
    /// The person clicked in it, so the keyboard is in the terminal and not
    /// on the list.
    pub keyboard: bool,
}

impl WindowState {
    /// The pane shown in the control room **right now**: one is on loan and
    /// the control room's tab is the one in front. Everything that treats a
    /// pane differently for being on loan asks this, so that a loan nobody
    /// has cleared yet means nothing once another tab is in front.
    pub fn shown_on_loan(&self) -> Option<Lent> {
        let lent = self.lent?;
        match self.tabs.get(self.active).map(|t| t.kind()) {
            Some(Kind::ControlRoom) => Some(lent),
            Some(Kind::Terminal) | None => None,
        }
    }

    /// The pane typing goes to: the front tab's focused pane, or -- with
    /// the control room in front -- the terminal shown in it, once the
    /// person has clicked there.
    fn typing_pane(&self) -> Option<&Pane> {
        if let Some(lent) = self.shown_on_loan() {
            if polter_control_room::lend::keyboard_in_terminal(true, lent.keyboard) {
                return self.tabs.iter().flat_map(|t| t.panes().iter()).find(|p| p.id == lent.pane);
            }
        }
        self.tabs.get(self.active).and_then(|t| t.focused_pane())
    }
}

impl WindowState {
    /// **Every field of this struct, as one line.**
    ///
    /// This is the reading E3 and G5 are taken from: two windows are put into
    /// different states, one dump is taken, and the two lines are compared
    /// field by field. A field missing from this line is a field those
    /// criteria silently do not cover -- and the way that goes wrong is the
    /// worst available, because the comparison still passes.
    ///
    /// **The destructuring is exhaustive and has no `..`, and that is the
    /// mechanism.** Add a field to `WindowState` and this stops compiling
    /// until the field is named here. The alternative on offer was a test
    /// asserting the line mentions every field; a test has to be run, and
    /// this cannot be got past at all. If a new field genuinely does not
    /// belong in the line, binding it to `_name` is a decision somebody has
    /// written down, which is the point -- as opposed to an omission, which
    /// looks like nothing.
    ///
    /// **Every value is rendered, not summarised.** `ops` prints its depth
    /// rather than its contents because the contents are timestamps and would
    /// differ between two dumps of an idle window -- but the depth is the
    /// part a criterion can be written against.
    pub fn state_fields(&self) -> String {
        let WindowState {
            frame,
            id,
            tabs,
            active,
            ops,
            min_w,
            min_h,
            max_w,
            max_h,
            pre_fullscreen,
            scale,
            initial,
            last_pane_cwd,
            last_layout,
            lent,
            pane_frames,
        } = self;
        let listed: Vec<String> = tabs
            .iter()
            .map(|t| format!("{}:{}", t.id.0, t.title))
            .collect();
        let active_id = tabs.get(*active).map(|t| t.id.0).unwrap_or(0);
        format!(
            "frame=0x{:x} id={} tabs=[{}] active={} n={} panes={} room={} lent={} ops={} min={}x{} max={}x{} \
             prefullscreen={} scale={:.2} initial={} lastcwd={} frames={} lastlayout={}",
            frame,
            id,
            listed.join(","),
            active_id,
            tabs.len(),
            tabs.get(*active).map(|t| t.panes().len()).unwrap_or(0),
            // How many of this window's tabs are the control room: 1 in at
            // most one window of the process, 0 everywhere else.
            tabs.iter()
                .filter(|t| match t.kind() {
                    Kind::Terminal => false,
                    Kind::ControlRoom => true,
                })
                .count(),
            // The pane on loan to the control room, and whether the
            // keyboard is in it: `none`, `7`, `7+kbd`.
            match lent {
                Some(l) => format!("{}{}", l.pane, if l.keyboard { "+kbd" } else { "" }),
                None => "none".to_string(),
            },
            ops.len(),
            min_w,
            min_h,
            max_w,
            max_h,
            match pre_fullscreen {
                // The saved style, not just "yes": two windows can both be
                // fullscreen and be restoring to different things.
                Some((_, style)) => format!("style=0x{style:x}"),
                None => "none".to_string(),
            },
            scale,
            match initial {
                Some((w, h)) => format!("{w}x{h}"),
                None => "none".to_string(),
            },
            match last_pane_cwd {
                Some(c) => c.as_str(),
                None => "none",
            },
            // The frames round the panes of the tab in front: `none` when
            // nothing there is framed, otherwise each showing pane and the
            // frame it wears (`7:supervisor,9:plain`).
            match pane_frames.ground {
                true => pane_frames
                    .panes
                    .iter()
                    .map(|p| format!("{}:{}", p.pane, p.drawn.as_ref().map_or("-", |d| d.wears.name())))
                    .collect::<Vec<_>>()
                    .join(","),
                false => "none".to_string(),
            },
            // Rendered whole rather than summarised, for the same reason the
            // tab list is: this is the value the per-pane layout lines are
            // gated against, so a dump that only said whether it was set
            // could not answer the question somebody is holding the dump to
            // ask -- "did this window's shape actually change".
            match last_layout {
                Some(shape) => shape.as_str(),
                None => "none",
            },
        )
    }
}

/// An op waiting to run, and the two facts the log needs about it.
pub struct QueuedOp {
    pub op: Op,
    /// When it was queued.
    ///
    /// **Read only by the `--polter-host-ops-delay` test hook**, which is what makes that
    /// hook a stopwatch rather than a detour: the delay is a comparison
    /// against this stamp at the front of the queue, so a delayed op takes
    /// exactly the path an undelayed one takes, later. Nothing about *which*
    /// code runs depends on it.
    pub at: std::time::Instant,
    /// Which call site queued it, for the log line. A `&'static str` so it
    /// cannot be built out of runtime data and cannot allocate on a path that
    /// runs from the core's thread.
    pub from: &'static str,
}

/// Everything that is genuinely one thing for the whole process.
///
/// **The window list is deliberately not in here.** It lives in the private
/// `Registry` alongside this, so that `shared()` -- the accessor allowed to
/// take no argument -- has no path to a window at all. Leaving `windows` on
/// this struct would mean that accessor could still reach window 1, and
/// "quietly reaches the first window" is the exact defect this cell removes.
pub struct State {
    /// Handed out to panes **and tabs**, never reused. One counter for both,
    /// so an id means exactly one thing in this process. Starts at 1 so that
    /// 0 can mean "no pane" in the C userdata pointer.
    ///
    /// **Shared on purpose, and it is the one field that must not be split.**
    /// A per-window counter would give two windows each a `Tab(1)` -- and
    /// beyond the confusion, `windows/tools/window-tagged-logs.py` excuses any
    /// log line that mentions a `TabId` on the grounds that an id is already
    /// unambiguous. Splitting this takes that premise away **while the checker
    /// carries on reporting green**, which is the failure this project keeps
    /// meeting: the reading does not change and the conclusion is already
    /// wrong.
    pub next_id: u64,
    /// Typed into the first shell as if the user had typed it (`--polter-host-clock`).
    /// Owned here because the core reads the pointer during `surface_new`.
    ///
    /// **Shared, and the consequence is written down rather than left to be
    /// discovered.** `create_pane` `take()`s it, so exactly one shell in the
    /// process ever receives it: the first tab of the first window. **A shell
    /// started in a second window does not replay `--polter-host-clock`'s text.** Split
    /// per window it would be typed again into every new window's first
    /// shell, which is not what a diagnostic flag for one terminal means.
    pub initial_input: Option<std::ffi::CString>,
    /// Working directories reported for a surface that has no `Tab` yet.
    ///
    /// **This exists because of an ordering, not as a cache.** The core emits
    /// `pwd` from inside `ghostty_surface_new`, and that call happens before
    /// the `Tab` holding the pane is pushed. Without somewhere to put it the
    /// first `pwd` of every tab is dropped -- and the symptom would be that
    /// reopening a tab you never `cd`'d in lands in the wrong place.
    ///
    /// **Shared, because at the moment it is written there is no window to
    /// file it under.** It is keyed by surface -- unique in the process -- and
    /// the write happens inside `ghostty_surface_new`, before the `Tab` and
    /// therefore before anything connects that surface to a frame. A
    /// per-window copy would need the answer this exists precisely because
    /// nobody has yet.
    pub pending_cwd: Vec<(usize, String)>,
    /// Same reasoning as `pending_cwd`, for `history_filename`: per
    /// `Action.Key.history_filename`'s doc comment it is "fired once,
    /// synchronously, at surface creation" -- the same synchronous-during-
    /// `surface_new` timing `pending_cwd`'s doc comment describes for `pwd`,
    /// so it needs the identical held-until-the-pane-exists treatment. See
    /// `Pane::history`'s doc comment for why every pane's first report of
    /// this, unlike `pwd`, has nowhere else to have come from.
    pub pending_history: Vec<(usize, String)>,
}

impl State {
    const fn new() -> Self {
        State {
            next_id: 1,
            initial_input: None,
            pending_cwd: Vec::new(),
            pending_history: Vec::new(),
        }
    }

}

/// The window list plus the process-wide fields, behind the one lock.
///
/// Private: nothing outside this file names it, and the three public ways in
/// (`win`, `shared`, `with_windows`) each expose one half or the other.
struct Registry {
    /// One entry per live window, in creation order -- the same order
    /// `winid::FRAMES` uses, so `windows[0]` is `w1`.
    ///
    /// **A `Vec` rather than a `HashMap`.** There are one or two of these,
    /// three if somebody is trying; a linear scan over that is not worth a
    /// hasher, and creation order is a property worth keeping rather than
    /// one to reconstruct.
    windows: Vec<WindowState>,
    shared: State,
}

impl Registry {
    const fn new() -> Self {
        Registry { windows: Vec::new(), shared: State::new() }
    }
}

static STATE: Mutex<Registry> = Mutex::new(Registry::new());

/// The one lock, with a tripwire that **names the holder**.
///
/// **The invariant this file lives by: never hold this across a Win32 call
/// that can dispatch a message.** `SetWindowPos`, `ShowWindow`, `SetFocus`,
/// `DestroyWindow` and friends call a window procedure *on this thread*
/// before they return, and every window procedure here needs the same lock.
/// A `std` mutex is not re-entrant, so doing it deadlocks the main thread --
/// silently, with a window that never responds and a log that simply stops.
/// Take a copy of what is needed, drop the guard, then call Windows.
///
/// **Three things went wrong with the first version of this tripwire, and all
/// three are fixed here:**
///
///  1. **It spun instead of waiting.** The fallback was written as a
///     recursive call, so a contended lock became an infinite retry at 100%
///     CPU. (That was not a design choice: a blanket regex meant to replace
///     the lock boilerplate at every call site also replaced the one inside
///     this function.)
///  2. **It logged on every turn of that spin** -- 100,000 identical lines
///     and 6.7 MB in two minutes. The difference between one line and a
///     hundred thousand is the difference between evidence and noise.
///  3. **Its text contradicted its behaviour**: it said "if the log stops
///     here it is re-entrant", while guaranteeing the log would never stop.
///
/// And it answered the wrong question. Knowing the lock is contended is
/// nearly useless; knowing **which line holds it** is the whole diagnosis.
/// `#[track_caller]` gets the waiter's location for free, and the guard
/// records the holder's, so a contended lock prints both.
struct Guard {
    inner: std::sync::MutexGuard<'static, Registry>,
}

impl std::ops::Deref for Guard {
    type Target = Registry;
    fn deref(&self) -> &Registry {
        &self.inner
    }
}
impl std::ops::DerefMut for Guard {
    fn deref_mut(&mut self) -> &mut Registry {
        &mut self.inner
    }
}
impl Drop for Guard {
    fn drop(&mut self) {
        HOLDER.store(0, std::sync::atomic::Ordering::Release);
    }
}

/// One window's state, with the lock held. Derefs to that window alone.
pub struct WinGuard {
    inner: Guard,
    at: usize,
}

impl std::ops::Deref for WinGuard {
    type Target = WindowState;
    fn deref(&self) -> &WindowState {
        &self.inner.windows[self.at]
    }
}
impl std::ops::DerefMut for WinGuard {
    fn deref_mut(&mut self) -> &mut WindowState {
        &mut self.inner.windows[self.at]
    }
}

/// The process-wide fields, with the lock held.
pub struct SharedGuard {
    inner: Guard,
}

impl std::ops::Deref for SharedGuard {
    type Target = State;
    fn deref(&self) -> &State {
        &self.inner.shared
    }
}
impl std::ops::DerefMut for SharedGuard {
    fn deref_mut(&mut self) -> &mut State {
        &mut self.inner.shared
    }
}

/// `&'static Location` of whoever holds the lock, or 0.
static HOLDER: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
/// How many times anyone has had to wait. Bounds the logging.
static CONTENDED: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);

fn claim(
    inner: std::sync::MutexGuard<'static, Registry>,
    here: &'static std::panic::Location<'static>,
) -> Guard {
    HOLDER.store(
        here as *const _ as usize,
        std::sync::atomic::Ordering::Release,
    );
    Guard { inner }
}

fn holder_str() -> String {
    let p = HOLDER.load(std::sync::atomic::Ordering::Acquire);
    if p == 0 {
        return "nobody (released between the failed try and this read)".to_string();
    }
    // Safe: only ever a `&'static Location` stored by `claim`.
    let loc = unsafe { &*(p as *const std::panic::Location<'static>) };
    format!("{}:{}", loc.file(), loc.line())
}

/// The lock itself. **Private, and that is the whole of G1.**
///
/// Every way in now says which window it means, or says out loud that it
/// means none of them:
///
///  - `window(frame)` -- one window's state. Most callers.
///  - `shared()` -- the three process-wide fields, and nothing else. It
///    cannot reach a window, so it cannot accidentally reach window 1.
///  - `with_windows` / `with_windows_mut` -- a scan across every window, for
///    lookups whose key (`HWND`, `Surface`, `PaneId`) is unique in the
///    process. Those are answering "where is this?", not choosing a window.
///
/// **There is deliberately no accessor that hands out "the state".** That
/// function existed, was called seventy-three times, and every one of those
/// calls was a place that had not been asked which window it meant -- while
/// reading exactly like a call that had.
#[track_caller]
fn reg() -> Guard {
    let here = std::panic::Location::caller();
    match STATE.try_lock() {
        Ok(g) => return claim(g, here),
        Err(std::sync::TryLockError::Poisoned(p)) => return claim(p.into_inner(), here),
        Err(std::sync::TryLockError::WouldBlock) => {}
    }

    // Contended. Say it once, with both ends of the story.
    let n = CONTENDED.fetch_add(1, std::sync::atomic::Ordering::Relaxed) + 1;
    // absence: depends -- the very first contention always speaks, so no
    // line at all means the lock was never contended. After that only every
    // ten-thousandth does: two lines in a log is not two contentions, and the
    // number in the line is the count, not the number of lines.
    if n == 1 || n % 10_000 == 0 {
        logf!(
            "[state] contended #{}: waiter {}:{}, holder {}",
            n,
            here.file(),
            here.line(),
            holder_str()
        );
    }

    // Wait, but not forever. A lock this file holds is never held for long,
    // so five seconds means it is never coming back -- and **a process that
    // dies saying who held the lock is worth more than one that spins**.
    //
    // The wait is timed and reported on the way out because the two illnesses
    // that produce a contended lock look identical in a log that only says
    // "contended". **One call stuck forever and ten thousand calls each
    // waiting a moment are different bugs, and the earlier version of this
    // line described only the first one** -- it read "if the log stops here it
    // is re-entrant", and then a real build printed it 24 MB of times without
    // ever stopping. Saying how long each one actually waited turns that
    // distinction into a reading instead of an inference from silence.
    let began = std::time::Instant::now();
    let deadline = began + std::time::Duration::from_secs(5);
    loop {
        let got = match STATE.try_lock() {
            Ok(g) => Some(claim(g, here)),
            Err(std::sync::TryLockError::Poisoned(p)) => Some(claim(p.into_inner(), here)),
            Err(std::sync::TryLockError::WouldBlock) => None,
        };
        if let Some(g) = got {
            let waited = began.elapsed();
            // absence: depends -- this rides the same `n` as the line above,
            // so the pair is either both printed or both silent. A contention
            // line with no resolution line after it is a wait that never
            // ended; a gap in the numbering is only the sampling.
            if n == 1 || n % 10_000 == 0 {
                logf!(
                    "[state] contended #{} resolved after {:.1}ms (churn, not a deadlock)",
                    n,
                    waited.as_secs_f64() * 1000.0
                );
            }
            return g;
        }
        if std::time::Instant::now() >= deadline {
            let msg = format!(
                "[state] DEADLOCK: {}:{} waited 5s; holder is {}",
                here.file(),
                here.line(),
                holder_str()
            );
            logf!("{}", msg);
            panic!("{}", msg);
        }
        std::thread::yield_now();
    }
}

/// One window's state, or `None` if there is no such window.
///
/// **`Option`, not a fallback.** A frame this does not know is a bug at the
/// caller -- a stale handle, or a pane's `HWND` where a frame's was meant --
/// and answering it with the first window's state would make that bug produce
/// a plausible screen and a plausible log.
#[track_caller]
pub fn window(frame: HWND) -> Option<WinGuard> {
    let key = frame.0 as isize;
    let g = reg();
    let at = g.windows.iter().position(|w| w.frame == key)?;
    Some(WinGuard { inner: g, at })
}

/// The process-wide fields: the id counter, the initial input, the pending
/// working directories. **It cannot reach a window from here**, which is the
/// point -- these three are shared because they are genuinely one thing, and
/// a caller reaching for them should not find a window in the same hand.
#[track_caller]
// window-free: the three process-wide fields, and it can reach no window at all
pub fn shared() -> SharedGuard {
    SharedGuard { inner: reg() }
}

/// Look across every window, for a key that is unique in the whole process.
///
/// **Not a way to get at "the windows"**: it is how `surface_of`,
/// `frame_of_pane` and their neighbours answer "which window is this thing
/// in?", which is a search, not a choice. The closure form keeps the borrow
/// from escaping across a Win32 call, the same reason `strip::with_ui` has it.
#[track_caller]
// window-free: a scan over every window, for a key that is unique in the process
pub fn with_windows<R>(f: impl FnOnce(&[WindowState]) -> R) -> R {
    let g = reg();
    f(&g.windows)
}

#[track_caller]
// window-free: a scan over every window, for a key that is unique in the process
pub fn with_windows_mut<R>(f: impl FnOnce(&mut Vec<WindowState>) -> R) -> R {
    let mut g = reg();
    f(&mut g.windows)
}

/// **The turn every test that can reach `STATE` waits for.**
///
/// It lives next to the lock rather than inside the test module that first
/// needed it, and that placement is the whole of what task 189 was:
///
/// > **The boundary of "one at a time" has to follow the object, not the
/// > module that happens to be writing about it.**
///
/// The serialiser this replaces was `deadlock_detector_tests`' own, with a
/// comment saying it stopped D2 from being an instrument that reddens other
/// people's tests. **It did not.** D2 holds `STATE` for 5.8 seconds; a turn
/// taken only inside that module leaves every *other* module that reaches
/// `reg()` free to run at the same time, wait out the five-second deadline
/// and panic -- and the panic names D2's holding thread, in somebody else's
/// subject:
///
/// ```text
/// ---- winid::invariant_floor::it_speaks_when_tabs_has_one_and_winid_has_none ----
/// panicked at tabs.rs:<L>:
/// [state] DEADLOCK: tabs.rs:<L> waited 5s; holder is tabs.rs:<H>
/// ```
///
/// **The two line numbers are elided on purpose.** `<L>` was the
/// `with_windows_mut` inside `remove_window` -- the waiter, reached from
/// `winid`'s cleanup -- and `<H>` was D2's deliberate holding thread. Copying
/// the digits across would pin this comment to the build that produced them
/// and say nothing on the day it stopped being right; **the payload is that
/// the holder named by the panic is in the other module's test, and the
/// subject named by the harness is this one.**
///
/// Three parallel runs of a healthy tree, three different sets of failures;
/// `--test-threads=1` gave 187 passed, and `--skip deadlock_detector_tests`
/// gave a clean floor in 0.09 seconds. **The tree was not red. The instrument
/// was.**
///
/// # Who has to take it, and how that was decided
///
/// **Two modules reach `STATE`: this file's `deadlock_detector_tests` and
/// `winid`'s `invariant_floor`.** That is measured, not assumed -- and the
/// first measurement was wrong in a way worth writing down, because its
/// error was invisible:
///
/// A scan for "test modules that call something reaching `reg()`" returned
/// six. Three were false: `strip`'s `menu_inset_tests` and
/// `close_affordance_tests` call **`strip`'s own pure `layout`**, which
/// shares nothing but a name with `tabs::layout`; `winid`'s `registry_tests`
/// and `numbering_tests` use **`winid`'s own `count` and `destroyed`**, which
/// touch `FRAMES` and never reach this file.
///
/// > **Had those been taken at face value, two modules that cannot reach this
/// > lock would have been given a turn to wait for -- and that surplus is
/// > green. Nobody would ever have found out it was unnecessary.**
///
/// `hud`'s tests reach no locker at all, which is what separates their
/// intermittent failures (a race of their own) from this one. **It also gives
/// a reading in the other direction: if this change makes `hud` go green,
/// something here is wrong.**
///
/// # Order, if a second lock is ever taken with this one
///
/// **This one first.** It is the outer, process-wide turn; a module's own
/// registry lock is taken inside it. Today only `winid::invariant_floor`
/// takes both, so no cycle is possible -- **and that is an accident of there
/// being one such place, not a rule**, which is why the rule is written here.
#[cfg(test)]
pub(crate) mod test_arena {
    use std::cell::Cell;
    use std::sync::Mutex;

    static ONE_AT_A_TIME: Mutex<()> = Mutex::new(());

    thread_local! {
        /// **Whether *this thread* holds the turn**, which is not the same
        /// question as whether anybody does.
        ///
        /// The floor in `winid::invariant_floor` asserts a module is wired up
        /// to this arena. Written as `ONE_AT_A_TIME.try_lock().is_err()` --
        /// "somebody holds it" -- that assertion **passes on an unfixed tree**
        /// whenever D2 happens to be holding the arena on another thread, and
        /// a floor that can pass without its subject being wired up is not a
        /// floor. This flag is per-thread, so it cannot answer for someone
        /// else's turn.
        static HAS_THE_TURN: Cell<bool> = const { Cell::new(false) };
    }

    /// A turn in the arena. **Bind it** -- `let _turn = exclusive();` --
    /// because `let _ = exclusive();` drops it on the spot and the test then
    /// runs unprotected, which looks like nothing at all.
    pub(crate) struct Turn {
        _inner: std::sync::MutexGuard<'static, ()>,
    }

    impl Drop for Turn {
        fn drop(&mut self) {
            HAS_THE_TURN.with(|c| c.set(false));
        }
    }

    /// Wait for the turn.
    ///
    /// **A poisoned lock is recovered from rather than propagated**: a test
    /// that panics while holding the turn is one failure, and propagating the
    /// poison would dress every test after it in a second one, each red on
    /// the lock instead of on its own subject. **D2 panics a thread on
    /// purpose**, so this is not hypothetical here.
    #[must_use]
    pub(crate) fn exclusive() -> Turn {
        let inner = ONE_AT_A_TIME.lock().unwrap_or_else(|e| e.into_inner());
        HAS_THE_TURN.with(|c| c.set(true));
        Turn { _inner: inner }
    }

    /// For a module's floor to assert it is wired up to this arena.
    pub(crate) fn this_thread_has_the_turn() -> bool {
        HAS_THE_TURN.with(|c| c.get())
    }
}

/// **Proving the deadlock detector speaks.** Four criteria, D0-D3.
///
/// # Why this exists
///
/// `reg()` has two ways to report a contended lock -- `resolved` on the way
/// out of a wait that ended, `DEADLOCK` on a wait that did not -- and until
/// this module was written **neither had ever been read back by anything.**
///
/// That is not a hypothetical cost. A hundred-second freeze was ruled *not* to
/// be a wait on this lock because no `DEADLOCK` line appeared in the log; then
/// all 23 logs on the test machine were searched and **not one contained it**,
/// with a positive control (the same search for `[build]`, 23 of 23) proving
/// the search reached the files. **A detector that has never been heard from
/// and a broken one leave the same log**, so that exclusion was withdrawn.
///
/// This is what `maybe_panic_test` does for the panic hook, brought over to
/// the other instrument in this file. **The shape is what is copied -- four
/// criteria, one of which proves the device itself is connected -- not the
/// delivery.** The panic hook can only be shown to speak in a real process,
/// so it needs a command-line switch; lock contention can be made right here,
/// and a switch would put a deliberate five-second hang in the shipped binary.
///
/// # What this covers, and what it does not
///
/// **It proves the detector speaks. It does not prove the process survives.**
/// Tests run unwinding -- `panic = "abort"` is set only on
/// `[profile.release]` -- so D2's reading that the waiting thread really
/// panicked comes from `JoinHandle::join` returning `Err`, **and that reading
/// does not exist under abort.**
///
/// **The half that is covered is the half an investigation uses**: the line is
/// written before `panic!`, and the line is the whole of what anybody reads
/// afterwards. Nothing here is evidence that "the deadlock detector is
/// verified" -- only that it is not mute.
///
/// # Where the asserted strings come from
///
/// **Off `reg()` and `holder_str()` as they are now, not off the log that
/// recorded a real deadlock.** That log (`status.md` item 45, 2026-09-02) came
/// from before G1, when there was a single `state()`: it padded `DEADLOCK:`
/// out with several spaces and named line numbers that no longer exist.
/// **A criterion quoting an older log goes red on a healthy build, and that
/// red is indistinguishable from a mute detector** -- which is the very
/// confusion this module is here to end.
#[cfg(test)]
mod left_button_pairing_tests {
    use super::*;

    /// **The pairing, which the gate beside it deliberately does not check.**
    /// `windows/tools/one-release-per-press.py` pins that every send goes
    /// through the pair; this pins what the pair then does.
    ///
    /// ⚠️ Runs on Windows only, like every test in this crate -- `polter-host`
    /// does not build for the machine the port is written on. Said out loud
    /// because a `#[test]` that never runs looks exactly like one that passes.
    ///
    /// `mouse_button` is not reached: the pane handle is not a window, so
    /// `surface_of` answers null and the forwarder returns before touching
    /// the core. What is under test is the bookkeeping, and that is the half
    /// that was wrong.
    #[test]
    fn a_press_is_released_once_and_the_capture_arm_finds_nothing_left() {
        let pane = HWND(0x1234 as *mut c_void);
        let other = HWND(0x5678 as *mut c_void);
        LEFT_DOWN_PANE.store(0, std::sync::atomic::Ordering::Release);

        // Nothing is down: the capture arm must stay quiet. Without this the
        // test below would pass against a `release_left` that always says yes.
        assert!(!release_left(pane), "released a button that was never pressed");

        press_left(pane);
        // **The ordinary click.** `WM_LBUTTONUP` releases, then
        // `ReleaseCapture` delivers `WM_CAPTURECHANGED`, which releases
        // again -- and the second one is the browser's second window.
        assert!(release_left(pane), "the first release did not happen");
        assert!(!release_left(pane), "the capture arm sent a second release");

        // **Capture taken instead of given back**, which is what that arm is
        // for: nothing else will send this release, so it must happen.
        press_left(pane);
        assert!(release_left(pane), "a stolen capture left the button down");

        // A release aimed at a pane that is not the one holding the button
        // changes nothing -- neither the answer nor the slot.
        press_left(pane);
        assert!(!release_left(other), "released on the wrong pane");
        assert!(release_left(pane), "the wrong-pane release consumed the slot");
    }
}

#[cfg(test)]
mod deadlock_detector_tests {
    use super::*;
    use std::time::Duration;

    /// Take the turn for this test, and reset the log throttle.
    ///
    /// **The turn is `super::test_arena`'s, not this module's**, and that
    /// sentence is the whole of task 189. This module used to own a private
    /// `ONE_AT_A_TIME`, under a comment reading *"without this, D2 is an
    /// instrument that reddens other people's tests"*.
    ///
    /// **With it, D2 was still that instrument.** The comment was right about
    /// the mechanism -- anything touching `STATE` while D2 holds it takes the
    /// contended path, and a test unlucky enough to wait out the deadline
    /// panics with `DEADLOCK` naming D2's holder, *a failure in someone
    /// else's subject, manufactured entirely here*. It was wrong about the
    /// reach: **a turn scoped to this module cannot serialise anything
    /// outside it, and the lock it is protecting is process-wide.**
    /// `winid::invariant_floor` reaches `reg()` too, and that is exactly the
    /// failure the comment described, in the module the comment was written
    /// in. See `super::test_arena` for the measurement and the rule.
    ///
    /// **Bind the result**: `let _serial = exclusive();`. Writing `let _ =
    /// exclusive();` drops the guard on the spot and the test runs
    /// unprotected, which looks like nothing at all.
    ///
    /// **Resetting `CONTENDED` is instrumentation, not a detour.** It changes
    /// what gets *printed* -- `reg()` reports a wait only on the first one and
    /// every ten-thousandth -- and changes nothing about which code a
    /// contended `reg()` runs through. It is here because the second
    /// contention in a process prints no `resolved` line at all, **and that
    /// silence is indistinguishable from the mute detector this module was
    /// written to rule out.** It is `#[cfg(test)]`, so in the product it is
    /// absent rather than merely uncalled.
    ///
    /// **Clearing on the way in and nowhere else**, for `reopen`'s reason: a
    /// promise made on the way out is one a panicking test cannot keep, and
    /// **D2 panics a thread on purpose.**
    ///
    /// Poison recovery lives in `test_arena::exclusive`, for `reopen`'s
    /// reason: otherwise one real failure here wears three false ones, each
    /// red on the lock instead of on its own subject.
    #[must_use]
    fn exclusive() -> super::test_arena::Turn {
        let serial = super::test_arena::exclusive();
        CONTENDED.store(0, std::sync::atomic::Ordering::Relaxed);
        serial
    }

    /// Run `body` with the log redirected, and hand back what was written.
    ///
    /// **The redirect is `crate::test_log`'s, not this module's**, and the
    /// comment that used to stand here is why it had to move. It said the
    /// copy was deliberate -- sharing a helper across two `#[cfg(test)]`
    /// modules "would make each module's floor depend on the other's, and a
    /// floor that can be broken from somewhere else is not one".
    ///
    /// **The independence it was protecting never existed.** These two copies
    /// set one process-wide variable between them, so each module's floor
    /// could already be broken from the other -- not through a shared helper,
    /// through the variable. Task 187. See `crate::test_log` for the trace it
    /// left and for why its criterion is a static one.
    fn logged(body: impl FnOnce()) -> String {
        crate::test_log::logged("deadlock-detector", body)
    }

    /// Spawn a thread that holds `STATE` for `hold`, and return only once it
    /// really has it.
    ///
    /// **The handshake is the point.** Sleeping in the caller and trusting the
    /// other thread to have got there first produces, on the runs where it did
    /// not, a `reg()` that took the lock on the first try: **no `contended`
    /// line, no `resolved` line, no `DEADLOCK` line.** That is precisely the
    /// reading a mute detector gives. D0 is what catches it; the handshake is
    /// what keeps it from happening.
    fn hold_the_lock_for(hold: Duration) -> std::thread::JoinHandle<()> {
        let (tx, rx) = std::sync::mpsc::channel();
        // unnamed-thread: a test helper. Naming is for sampling a hung
        // product process, and this thread only ever exists inside
        // `cargo test`, where the sampler is the test itself.
        let holder = std::thread::Builder::new()
            .name("state-lock-holder".into())
            .spawn(move || {
                let held = reg();
                tx.send(()).expect("the test asking for the lock is gone");
                std::thread::sleep(hold);
                drop(held);
            })
            .expect("could not spawn the lock-holding thread");
        rx.recv()
            .expect("the lock-holding thread died before it took the lock");
        holder
    }

    /// **D0 -- the premise, and it is not in the detector's code.**
    ///
    /// Two halves, and D1-D3 are unreadable without both.
    ///
    /// **(i) The redirect took.** Every assertion in this module is of the
    /// form "the log did (or did not) contain a string". If `logged` always
    /// returned an empty string -- a wrong path, a redirect that did not take,
    /// a file that could not be read -- **D3 would pass while proving
    /// nothing**, and D1/D2 would fail in a way that reads like a mute
    /// detector rather than a broken harness.
    ///
    /// **(ii) The contention device really contends.** When the two threads do
    /// not overlap, `reg()` takes the lock uncontended and says nothing --
    /// and "nothing" is the exact reading this module exists to tell apart
    /// from a broken detector.
    ///
    /// **D1 and D2 each re-assert (ii) for themselves**, which is how "D0 runs
    /// first" is honoured in a harness that picks its own order: there is no
    /// schedule in which D0 is red and D1 or D2 is green.
    #[test]
    fn d0_the_harness_and_the_contention_device_both_work() {
        let _serial = exclusive();

        // process-wide: a probe for the redirect itself, not a report about a
        // window -- it is written before any window exists and the whole of
        // its content is "the log path took".
        let out = logged(|| crate::plogf!("[floor] the redirect works"));
        assert!(
            out.contains("[floor] the redirect works"),
            "POLTER_HOST_LOG redirect did not take, which leaves every other \
             criterion in this module unreadable. Log was:\n{out}"
        );

        let out = logged(|| {
            let holder = hold_the_lock_for(Duration::from_millis(200));
            drop(reg());
            holder.join().expect("the lock-holding thread panicked");
        });
        assert!(
            out.contains("[state] contended #1: waiter "),
            "the two threads never overlapped, so nothing was contended and \
             D1/D2 would be reading silence rather than a detector. Log \
             was:\n{out}"
        );
        assert!(
            out.contains(", holder "),
            "the contended line must carry both ends of the story. Log \
             was:\n{out}"
        );
    }

    /// **D1 -- a wait that ends says how long it waited.**
    ///
    /// The everyday outcome, and **the half whose silence would go unnoticed
    /// the longest.** A mute `DEADLOCK` costs one withdrawn exclusion; a mute
    /// `resolved` removes the only reading that separates ten thousand
    /// momentary waits from one wait that never ends -- which is the
    /// distinction the line was added to make, after an earlier version of it
    /// described only the second and a real build printed 24 MB of the first.
    ///
    /// **`contended #1`, not `contended #`**, and the number is load-bearing:
    /// `resolved` is printed only for the first wait and every
    /// ten-thousandth, so this asserts the throttle's starting point instead
    /// of assuming `exclusive` reset it. **The premise is read here rather
    /// than trusted** -- if it were trusted and wrong, the missing `resolved`
    /// line would look exactly like the thing being tested for.
    #[test]
    fn d1_a_wait_that_ends_reports_the_time_it_waited() {
        let _serial = exclusive();
        let out = logged(|| {
            let holder = hold_the_lock_for(Duration::from_millis(300));
            drop(reg());
            holder.join().expect("the lock-holding thread panicked");
        });
        assert!(
            out.contains("[state] contended #1: waiter "),
            "D0(ii) does not hold in this run, so nothing below it can be \
             read. Log was:\n{out}"
        );
        assert!(
            out.contains("resolved after "),
            "the wait ended and the detector said nothing about it. **This is \
             the outcome the everyday path takes**, and a log that reports \
             only deadlocks cannot tell churn from a hang. Log was:\n{out}"
        );
        assert!(
            out.contains("(churn, not a deadlock)"),
            "the resolved line must say which of the two illnesses this was. \
             Log was:\n{out}"
        );
        assert!(
            !out.contains("DEADLOCK"),
            "a wait of 300ms was reported as a deadlock. Log was:\n{out}"
        );
    }

    /// **D2 -- a wait that times out names the holder.**
    ///
    /// The outcome the withdrawn exclusion rested on. Three separate readings,
    /// because the line has three jobs and any one of them can be mute while
    /// the others work:
    ///
    ///  * the `DEADLOCK` line is written at all,
    ///  * it says who was waiting and for how long,
    ///  * and **it names the holder** -- which is the whole of what it is
    ///    worth. `holder_str` answers `nobody (released between ...)` when the
    ///    holder let go between the failed try and the read, and a report that
    ///    cannot say who held the lock sends the next reader nowhere.
    ///
    /// **The waiting thread's panic is read from `join`, and only unwinding
    /// makes that readable** -- see this module's own note on which half is
    /// covered. The log line, which is written first, is the part the product
    /// relies on.
    #[test]
    fn d2_a_wait_that_times_out_names_the_holder() {
        let _serial = exclusive();
        let mut waiter_panicked = false;
        let out = logged(|| {
            // Held past the five-second deadline, with enough margin that the
            // release cannot race the timeout: a holder that let go first
            // would produce a `resolved` line and read as D2 failing.
            let holder = hold_the_lock_for(Duration::from_millis(5_800));
            // unnamed-thread: a test helper, as above -- it never runs in
            // the shipped host, so there is nothing to find it in.
            let waiter = std::thread::Builder::new()
                .name("state-lock-waiter".into())
                .spawn(|| drop(reg()))
                .expect("could not spawn the waiting thread");
            // **Taken here, asserted outside.** The reason has changed and
            // the practice has not: it used to be that an assertion failing
            // inside `logged` skipped the restore of `POLTER_HOST_LOG` and
            // sent every later line in the process to a temporary file.
            // `crate::test_log` restores in a `Drop` now, so that is no
            // longer true -- but the join handles below still have to be
            // waited on, and a panic through the middle of this closure
            // leaks the holder thread instead of the redirect.
            waiter_panicked = waiter.join().is_err();
            holder.join().expect("the lock-holding thread panicked");
        });
        assert!(
            out.contains("[state] contended #1: waiter "),
            "D0(ii) does not hold in this run, so nothing below it can be \
             read. Log was:\n{out}"
        );
        assert!(
            out.contains("[state] DEADLOCK: "),
            "the wait outlived the deadline and the detector said nothing. \
             **This is the reading a hundred-second freeze was excluded on.** \
             Log was:\n{out}"
        );
        assert!(
            out.contains(" waited 5s; holder is "),
            "the DEADLOCK line must say how long and whose lock. Log \
             was:\n{out}"
        );
        assert!(
            !out.contains("holder is nobody"),
            "the detector fired but could not name the holder, which is the \
             half that makes it worth having. Log was:\n{out}"
        );
        assert!(
            waiter_panicked,
            "the DEADLOCK line was written but the waiting thread carried on. \
             **Under unwinding the panic is what stops a hung caller**; this \
             says the detector reports and then returns into the hang."
        );
    }

    /// **D3 -- the negative control, and D1/D2 do not count without it.**
    ///
    /// An uncontended take says nothing at all. Without this, a `reg()` that
    /// printed `contended` and `DEADLOCK` unconditionally would pass both D1
    /// and D2, and a log full of deadlocks that never happened is worse than
    /// no line at all -- it is the noise that trains people to skip the line.
    ///
    /// **It carries its own floor, and it has to.** Every assertion here is
    /// "the log does *not* contain", and an empty string satisfies all of
    /// them. The marker line is what separates "nothing was logged because
    /// nothing was contended" from "nothing was logged".
    #[test]
    fn d3_an_uncontended_take_says_nothing() {
        let _serial = exclusive();
        let out = logged(|| {
            // process-wide: the floor for this criterion's own reading, not a
            // report about a window -- without it an empty log would satisfy
            // both assertions below.
            crate::plogf!("[floor] this run contended nothing");
            drop(reg());
            drop(reg());
            with_windows(|ws| ws.len());
        });
        assert!(
            out.contains("[floor] this run contended nothing"),
            "the log was not reaching the file, so 'it stayed quiet' below is \
             not a reading. Log was:\n{out}"
        );
        assert!(
            !out.contains("[state] contended"),
            "an uncontended take reported contention, which would put this \
             line in every log and end its usefulness. Log was:\n{out}"
        );
        assert!(
            !out.contains("DEADLOCK"),
            "an uncontended take reported a deadlock. Log was:\n{out}"
        );
    }
}

/// Queue an op and wake the main thread. Safe from any thread.
/// How long a queued op waits before it is allowed to run, in milliseconds.
///
/// **A stopwatch, not a detour.** Zero unless `--polter-host-ops-delay=N` was given, and
/// the only thing a non-zero value changes is the comparison in `run_ops`
/// that decides whether the op at the front is due yet. It does not change
/// which queue an op goes into, when it is enqueued, which code drains it, or
/// which arm runs it -- the op takes exactly the path it always takes, later.
///
/// **The variant of this hook that would be worth refusing** is one that
/// delays *enqueueing*. That reads the same at the call site and is the same
/// one-line change, and it destroys the two criteria the hook exists to make
/// possible: with nothing on the queue during the delay, "move the focus
/// between queueing and running" is measuring a window of time in which
/// nothing has been queued. Every experiment would pass, and pass vacuously.
/// So the delay is applied at the front of `run_ops` and nowhere else, and
/// `post_op` is written to be read alongside this paragraph.
static OPS_DELAY_MS: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

pub fn ops_delay_ms() -> u64 {
    OPS_DELAY_MS.load(std::sync::atomic::Ordering::Relaxed)
}

/// Turn the hook on. **Called once, from argument parsing, and silent at
/// zero**: a test hook that announces itself when it is off teaches people to
/// ignore the line, and a test hook that is on by default is not a test hook.
pub fn set_ops_delay(ms: u64) {
    OPS_DELAY_MS.store(ms, std::sync::atomic::Ordering::Relaxed);
    if ms > 0 {
        // process-wide: one hook for the process, set before any window has
        // queued anything
        crate::plogf!("[ops] delay={}ms (test hook)", ms);
    }
}

/// Queue a mutation **against a named window**, and wake that window.
///
/// **The target is a parameter and cannot be defaulted, and that is the whole
/// of C4.** This used to take only the op: it pushed onto one process-wide
/// queue and woke `frame_hwnd()`, so every action queued anywhere ran on the
/// first window. Nothing about the call sites said which window they meant,
/// because there was nothing to say. Making the window an argument means the
/// compiler asks all twenty of them, and a twenty-first cannot be added
/// without answering.
///
/// **A frame this does not know is refused, not redirected.** Falling back to
/// the first window is the one behaviour that must not exist here: it turns
/// "this op has no window" into "this op runs on somebody else's window",
/// which is invisible in every reading except the screen.
pub fn post_op(frame: HWND, op: Op, from: &'static str) {
    let name = op.name();
    let queued = {
        match window(frame) {
            Some(mut w) => {
                w.ops.push(QueuedOp { op, at: std::time::Instant::now(), from });
                Some(w.ops.len())
            }
            None => None,
        }
    };
    let Some(depth) = queued else {
        // process-wide: the op names no window this host is tracking, which is
        // the fact being reported; there is no window to attribute it to
        crate::plogf!(
            "[ops] {} from {} names no live window ({:?}); not queued",
            name,
            from,
            frame.0
        );
        return;
    };
    // **The target is in the line, and so is where it came from.** Which
    // window an op ran on can be read from its effect, but "it happened to
    // land on the focused window" and "it was addressed to that window" leave
    // the same effect behind -- so the address is recorded when it is chosen,
    // not inferred afterwards from where it arrived.
    wlogf!(frame, "[ops] queued {} for {} (from {}); {} in this window's queue",
        name, crate::winid::tag(frame), from, depth);
    unsafe {
        let _ = PostMessageW(Some(frame), WM_POLTER_OP, WPARAM(0), LPARAM(0));
    }
}

/// Start tracking a window. Called by `create_frame`, once per frame.
///
/// **Explicit, and for the same reason `winid::created` is explicit.** A
/// registry that grows a window the first time somebody asks about one cannot
/// tell "a window exists" from "somebody asked about a handle", and both of
/// the questions this file has to answer -- how many windows, and whose tabs
/// -- turn on that difference.
/// **Called only by `winid::created`, which registers the other half.**
///
/// A window is recorded in two registries and they must be written as one
/// act: a frame that is in `tabs` and not in `winid` (or the reverse) is a
/// state every reader can observe and none of them expects, and the gap
/// between two statements is where somebody later adds a third.
/// `winid::created` is that one act; see its documentation for what the gap
/// used to cost and why nothing goes red when it comes back.
///
/// `pub(crate)` is as narrow as Rust goes here -- it stops other crates, not
/// other modules -- so "only `winid::created` calls this" is a sentence and
/// not a rule the compiler keeps. It is written down because an unwritten
/// convention and an unnoticed second caller look the same from here.
pub(crate) fn add_window(frame: HWND) {
    let key = frame.0 as isize;
    // Taken before the closure below, not inside it: `take_id()` locks the
    // same `STATE` mutex `with_windows_mut` already holds there, and this
    // file's rule -- stated a few lines down, next to `wlogf!`'s own case of
    // it -- is that no guard is held across a call that can take one. This
    // one self-deadlocked on a real machine before the rule was followed.
    let id = take_id();
    let n = with_windows_mut(|ws| {
        if ws.iter().any(|w| w.frame == key) {
            return None;
        }
        ws.push(WindowState {
            frame: key,
            id,
            tabs: Vec::new(),
            active: 0,
            ops: Vec::new(),
            min_w: 0,
            min_h: 0,
            max_w: 0,
            max_h: 0,
            pre_fullscreen: None,
            // Replaced by the real DPI in `create_frame`, which measures the
            // window it has just made. 1.0 is what a window's scale is before
            // anybody has asked, not a guess at what it will turn out to be.
            scale: 1.0,
            initial: None,
            last_pane_cwd: None,
            last_layout: None,
            lent: None,
            pane_frames: Default::default(),
        });
        Some(ws.len())
    });
    // **Logged outside the closure**, because `wlogf!` takes the same lock:
    // `winid::tag` reads the frame registry and this file's rule is that no
    // guard is held across a call that can take one.
    match n {
        Some(n) => wlogf!(frame, "[win] state registered; {} window(s) tracked", n),
        // Not silently ignored: a second registration means two things think
        // they created this window, and the count is what the shutdown rule
        // reads.
        None => wlogf!(frame, "[win] add_window: already registered"),
    }
}

/// Stop tracking a window, once Windows has destroyed it.
///
/// **Idempotent, like `winid::destroyed` and for the same reason**: more than
/// one route can reach it, and the second one must not be able to change an
/// answer the first one already gave correctly.
pub fn remove_window(frame: HWND) {
    // **Here rather than in `WM_DESTROY`**, so the caption store empties on
    // the same event the window model does. A stale entry does nothing
    // visible until Windows hands the same `HWND` value to a new frame, at
    // which point a window inherits a dead one's name -- the shape
    // `free_pane` states for `mouse::forget` and surface pointers.
    crate::wintitle::forget(frame);
    let key = frame.0 as isize;
    let (dropped, pending, after) = with_windows_mut(|ws| {
        let before = ws.len();
        // **What was still queued for it, counted before it goes.** Dropping
        // a closed window's ops is this design's normal completion rather
        // than a fault (see `WindowState::ops`), and normal or not it is work
        // the user asked for that will not happen -- so it is said out loud
        // with a number, not left as the absence of a line.
        let pending: Vec<&'static str> = ws
            .iter()
            .find(|w| w.frame == key)
            .map(|w| w.ops.iter().map(|q| q.op.name()).collect())
            .unwrap_or_default();
        ws.retain(|w| w.frame != key);
        (before != ws.len(), pending, ws.len())
    });
    if !dropped {
        return;
    }
    forget_activated(frame);
    if !pending.is_empty() {
        wlogf!(
            frame,
            "[ops] dropped {} queued op(s) with {}: {}",
            pending.len(),
            crate::winid::tag(frame),
            pending.join(", ")
        );
    }
    wlogf!(frame, "[win] state dropped; {} window(s) tracked", after);
}

/// The frame that was activated most recently. 0 when none has been.
///
/// **This is what the fifteen panel call sites were waiting for.** They spent
/// one cell calling `frame_hwnd()` -- the first window -- each with its own
/// inline comment about it. Concentrating that into one named function was
/// the whole value of the previous cell: the fix is a function body, and not
/// one of the fifteen changes.
///
/// **There is no longer a `frame_hwnd` beside this.** There was, returning the
/// first window, and the two were kept apart on the argument that some callers
/// genuinely mean the first one. After the conversion none did: all fifteen
/// wanted the window in front. A second function that returns the same value
/// and has no callers is not a distinction, it is a place for the next person
/// to land by accident.
///
/// **Ours, recorded in `WM_ACTIVATE`, and that is a choice among three.**
/// Win32 offers at least three answers to "which window is the user on", and
/// the two obvious ones are wrong here for the same reason -- they are right
/// about the *window* and wrong about the *terminal window*:
///
///  - **`GetForegroundWindow()`** is whatever is in front on the whole
///    desktop, which is frequently not ours at all. Alt-tab to a browser and
///    it answers with the browser; a panel that centred itself on that would
///    be centred on another program's rectangle, and `own_and_place` would
///    set `GWLP_HWNDPARENT` to a window in another process.
///  - **`GetFocus()`** is this thread's focused *control*, so inside our own
///    process it answers with whatever has the caret -- a pane's child window,
///    the settings page's edit box, the command palette's input. **And that is
///    exactly the moment this function is asked**: the settings page calls it
///    while showing itself, so `GetFocus` would hand the page back its own
///    handle and it would become its own owner.
///
/// Only a record we keep ourselves answers the question actually being asked,
/// which is "which of *our terminal windows* was the person last looking at".
/// It survives a panel taking the focus for free -- panels are not frames, so
/// they never enter this record. The frame class `PolterHost` is used by
/// `create_frame` and by nothing else, so the `WM_ACTIVATE` that writes this
/// can only ever be a frame's.
static ACTIVE_FRAME: std::sync::atomic::AtomicIsize = std::sync::atomic::AtomicIsize::new(0);

/// A frame has been activated. Called from its `WM_ACTIVATE`.
pub fn note_activated(frame: HWND) {
    let key = frame.0 as isize;
    if ACTIVE_FRAME.swap(key, std::sync::atomic::Ordering::Release) != key {
        wlogf!(frame, "[win] activated; panels now open over this window");
    }
}

/// Forget a frame that is going away.
///
/// **Not strictly required, because `overlay_frame` validates.** Kept because
/// leaving a dead handle in a variable named "the active frame" makes the next
/// reader's job harder than it needs to be, and because a stale record that is
/// only ever corrected on the way out is a fact with two states of truth.
fn forget_activated(frame: HWND) {
    let key = frame.0 as isize;
    let _ = ACTIVE_FRAME.compare_exchange(
        key,
        0,
        std::sync::atomic::Ordering::AcqRel,
        std::sync::atomic::Ordering::Relaxed,
    );
}

// window-free: it answers "which window is the person on", which is a property
// of the process rather than an argument any caller could supply
/// The window a **floating panel** should attach itself to: the terminal
/// window the person was last on.
///
/// **Validated against the live registry on every call, and that is the whole
/// of the degenerate path.** The recorded handle can name a window that has
/// since been destroyed -- close the focused window and a panel can be asked
/// for before any other frame reports activation -- and **handing a destroyed
/// `HWND` back would be worse than handing back nothing**. Nothing is
/// checkable: every caller already tests `is_null`. A dead handle is not: it
/// passes that test, and then `GetWindowRect` fails and is ignored, or
/// `SetWindowLongPtrW(GWLP_HWNDPARENT)` succeeds against a handle Windows has
/// recycled for somebody else's window.
///
/// So the order is: the recorded frame **if it is still one of ours**, else
/// any live window, else null.
///
/// **The middle step is deliberate rather than tidy.** Falling straight to
/// null when the record is stale would leave a panel ownerless for the moment
/// between one window closing and the next being activated -- which is a real
/// moment, because closing a window is exactly when something else gets shown.
/// A live window is a worse answer than the right window and a much better one
/// than no window.
pub fn overlay_frame() -> HWND {
    let want = ACTIVE_FRAME.load(std::sync::atomic::Ordering::Acquire);
    let picked = with_windows(|ws| {
        let live: Vec<isize> = ws.iter().map(|w| w.frame).collect();
        pick_overlay(want, &live)
    });
    HWND(picked as *mut c_void)
}

/// The whole of the choice `overlay_frame` makes, as arithmetic.
///
/// **Split out so it can be run on the machine the port is written on.**
/// Everything around it is Win32 and only executes on the target, and the part
/// worth testing is not the Win32 -- it is the degenerate path: what happens
/// when the remembered window has been destroyed, and when there is no window
/// at all. Those are the two cases nobody produces by accident while clicking
/// around, and they are the two where a wrong answer is a recycled `HWND`
/// rather than a visible mistake.
///
/// `0` means "no window", which is what `HWND(null)` is on the other side.
fn pick_overlay(want: isize, live: &[isize]) -> isize {
    // The remembered one, but **only if it is still one of ours**. This is the
    // line that stops a destroyed handle being handed out.
    if want != 0 && live.contains(&want) {
        return want;
    }
    // Any live window beats no window: closing a window is exactly when
    // something else gets shown, and the moment between that close and the
    // next activation is real.
    live.first().copied().unwrap_or(0)
}

#[cfg(test)]
mod overlay_tests {
    use super::pick_overlay;

    #[test]
    fn the_remembered_window_wins_while_it_is_alive() {
        assert_eq!(pick_overlay(20, &[10, 20, 30]), 20);
    }

    /// **The case this function exists for.** The remembered window has been
    /// destroyed; handing its handle back would pass every `is_null` check the
    /// callers make and then fail inside Windows, or land on whatever window
    /// has been given that handle since.
    #[test]
    fn a_destroyed_window_is_never_handed_out() {
        assert_eq!(pick_overlay(20, &[10, 30]), 10);
    }

    #[test]
    fn nothing_remembered_yet_falls_back_to_a_live_window() {
        assert_eq!(pick_overlay(0, &[10, 30]), 10);
    }

    /// No windows at all: `0`, which becomes a null `HWND`. **Null is a
    /// checkable answer and every caller checks it**; a stale handle is not.
    #[test]
    fn no_windows_is_no_window() {
        assert_eq!(pick_overlay(0, &[]), 0);
        assert_eq!(pick_overlay(20, &[]), 0);
    }
}

use crate::strip::strip_h;

/// **This window's** content scale, for turning unscaled sizes into pixels.
///
/// **The window is a parameter now, and that is G7's structural half.** There
/// was one `scale` for the process, so every caller got the DPI of whichever
/// window was measured last. On one screen that is always the right number,
/// which is exactly why it survived: the defect needs two displays of
/// different DPI to show, and the machine this is tested on has one. What can
/// be checked without a second monitor is that the two are separately
/// addressable and that `WM_DPICHANGED` writes only the window it arrived at
/// -- **not** "print both and compare", which on one screen cannot fail.
///
/// 1.0 for a window this does not know: a scale of 1 draws something the
/// right shape at the wrong size, where 0 would divide by zero and a panic
/// would take the process down over a repaint.
pub fn scale_of(frame: HWND) -> f64 {
    window(frame).map(|w| w.scale).unwrap_or(1.0)
}

/// Put the active tab's child window over the client area below the strip,
/// and hide every other one.
/// The area a tab's panes live in: the client area minus the strip.
pub fn content_bounds(frame: HWND, sh: i32) -> Option<TreeRect> {
    let mut rc = RECT::default();
    unsafe {
        if GetClientRect(frame, &mut rc).is_err() {
            return None;
        }
    }
    let w = rc.right - rc.left;
    let h = (rc.bottom - rc.top - sh).max(0);

    // **A layout with no height is not a layout.**
    //
    // The frame was once observed reporting a 160x30 client area for about
    // seven seconds, and every pane created during it was dutifully placed at
    // `160x0` -- `SetWindowPos` reported success each time, because moving a
    // window to zero height is a legal thing to ask for. The panes were
    // invisible and the strip showed three tabs out of seventeen.
    //
    // Refusing here keeps the last good geometry instead of replacing it with
    // a meaningless one, and **says so**: the window rect and the window's
    // state go in the line, because "the client area is wrong" and "our
    // arithmetic is wrong" are two different bugs and this is the input that
    // separates them.
    if h == 0 || w <= 0 {
        let mut wr = RECT::default();
        unsafe {
            let _ = GetWindowRect(frame, &mut wr);
            // **The HWND is in the line too.** Two hypotheses survive for a
            // 160-pixel client area, and they are told apart by identity, not
            // by geometry: either the frame really is that small, or this was
            // handed a window that is not the frame. Printing both the handle
            // we measured and the one the model calls the frame answers that
            // without another round trip.
            //
            // The frame comes from an atomic, not from the lock: this runs
            // inside `layout`'s critical section.
            let expect = crate::frame_hwnd_cached();
            wlogf!(frame, 
                "[layout] refusing: hwnd={:?} (frame={:?}, same={}) client {}x{} (strip {}), \
                 window {}x{} at {},{} zoomed={} iconic={}",
                frame.0,
                expect.0,
                frame.0 == expect.0,
                w,
                rc.bottom - rc.top,
                sh,
                wr.right - wr.left,
                wr.bottom - wr.top,
                wr.left,
                wr.top,
                IsZoomed(frame).as_bool(),
                IsIconic(frame).as_bool()
            );
        }
        return None;
    }

    Some(TreeRect::new(0.0, sh as f64, w as f64, h as f64))
}

/// Place every pane of the active tab where the tree says, and hide the rest.
///
/// **The tree does the geometry, this does the windows.** `Tree::layout` is a
/// pure function over rectangles -- it is what the 42 tests in
/// `windows/split-tree` cover, on whatever machine the port is written on --
/// and nothing below the call knows what a split is. Keeping Win32 out of the
/// algorithm is the whole reason it is a separate crate.
///
/// **The strip's pixels never enter the tree.** It is handed a content rect;
/// `STRIP_H` is added and subtracted here. When the strip becomes a drawn,
/// draggable thing, none of the tree code changes.
pub fn layout(frame: HWND) {
    // Which terminal each pane is, and whether panes wear frames at all:
    // asked of the core before the lock is taken, not under it.
    let asked = crate::pane_frames::Asked::ask(frame);
    // How far the lent terminal sits below the supervisor's title bar for
    // what is said about the group's project (task 1714): asked before the
    // lock too -- working it out reads the snapshot, the projects and the
    // panel's geometry, and the panel's geometry is this lock's.
    let notice_h = crate::control_room::notice_height();
    // Whether the control room's right side has its supervisor's page in
    // front (task 2015, Q6): on any other page the lent terminal is hidden,
    // not given back, and the page is drawn where it was. Asked before the
    // lock, as the line above is, and for the same reason.
    let terminal_page = crate::control_room::shows_terminal();
    // The terminals whose being stacked behind another changed, for the
    // core: `(pane, surface, visible)`. Worked out under the lock, said
    // after it.
    let mut occlusion: Vec<(PaneId, usize, bool)> = Vec::new();
    // Pure work under the lock, Windows calls after it: `SetWindowPos` sends
    // WM_SIZE back into this thread, which takes the same lock.
    #[allow(clippy::type_complexity)]
    let (place, hide, orphans, shape_changed, room, lent_placed, chat_rect): (
        Vec<(PaneId, HWND, TreeRect)>,
        Vec<(PaneId, HWND)>,
        Vec<PaneId>,
        bool,
        Option<(HWND, Option<TreeRect>)>,
        Option<HWND>,
        Option<TreeRect>,
    ) = {
        let mut orphans: Vec<PaneId> = Vec::new();
        // The dividers' width, for the panes to keep clear of (#58). Asked of
        // the window, not of this lock: it is the number `divider::sync`
        // places them with.
        let thickness = crate::divider::scaled_thickness(frame) as f64;
        let Some(mut win) = window(frame) else {
            return;
        };
        let sh = strip_h(win.scale);
        let Some(bounds) = content_bounds(frame, sh) else {
            return;
        };
        let mut place = Vec::new();
        let mut hide = Vec::new();
        let mut room: Option<(HWND, Option<TreeRect>)> = None;
        // The pane on loan to the control room, and where it goes: the
        // place `scene::terminal_rect` gives a terminal inside the right
        // side `Room` gives, in this window's pixels. The same two the
        // panel draws its frame from, so the frame and the terminal cannot
        // disagree about where the terminal is.
        let on_loan = win.shown_on_loan();
        let loan_rect: Option<TreeRect> = on_loan.filter(|_| terminal_page).and_then(|_| {
            use polter_control_room::{layout::Room, scene};
            let scale = win.scale.max(0.1);
            // Narrower while the group's brief is open beside it (task 1661).
            let side = Room::new(bounds.w / scale, bounds.h / scale).with_note(crate::control_room::note_open()).right;
            // Lower by what is said about the group's project, when the
            // frame says anything (task 1714).
            let t = scene::terminal_rect_with(side.w, side.h, notice_h);
            let px = |v: f64| (v * scale).round();
            let (w, h) = (px(t.w), px(t.h));
            // A side too narrow for a terminal shows none.
            (w >= 1.0 && h >= 1.0).then(|| TreeRect::new(bounds.x + px(side.x + t.x), bounds.y + px(side.y + t.y), w, h))
        });
        // Where the right side's page goes (task 2015): the chat page's
        // terminal is put there, when the control room is in front
        // (`chat_page::place`, after the lock). The same arithmetic as the
        // lent terminal's, with nothing said about a project above it --
        // that is the supervisor's page's.
        let page_rect: Option<TreeRect> = {
            use polter_control_room::{layout::Room, scene};
            let scale = win.scale.max(0.1);
            let side = Room::new(bounds.w / scale, bounds.h / scale).with_note(crate::control_room::note_open()).right;
            let t = scene::terminal_rect(side.w, side.h);
            let px = |v: f64| (v * scale).round();
            let (w, h) = (px(t.w), px(t.h));
            (w >= 1.0 && h >= 1.0).then(|| TreeRect::new(bounds.x + px(side.x + t.x), bounds.y + px(side.y + t.y), w, h))
        };
        let mut lent_placed: Option<HWND> = None;
        // The frames of the tab in front; none when that is not a
        // terminal's tab.
        let mut frames = crate::pane_frames::Frames::default();
        // **This window's tabs, not every tab in the process.** While there
        // was one window the two were the same list, and iterating all of
        // them was correct by accident. With two, the accident becomes a
        // window-move call on the *other* window's panes -- laying window 1's
        // terminal out inside window 2's client rectangle.
        //
        // (The move call is deliberately not named here. This block is inside
        // the state guard, and `borrow-across-dispatch.py` matches the
        // names of dispatching calls against the guard's whole scope as raw
        // text -- so writing one in a comment reports a deadlock that is not
        // there. Worth knowing before wording the next comment in a critical
        // section.)
        for (i, tab) in win.tabs.iter().enumerate() {
            let term = match &tab.body {
                Body::Terminal(term) => term,
                // The control room's panel fills the content area when its
                // tab is in front and is hidden when it is not. It is not a
                // pane and goes in neither list: those carry a `PaneId` and
                // end in a call to the core about a surface.
                Body::ControlRoom(r) => {
                    room = Some((HWND(r.hwnd as *mut c_void), (i == win.active).then_some(bounds)));
                    continue;
                }
            };
            if i != win.active {
                for p in term.panes.iter() {
                    let hw = HWND(p.hwnd as *mut c_void);
                    // The one pane the control room is showing goes where
                    // its right-hand side has a place for a terminal; every
                    // other pane of a tab that is not in front is hidden.
                    match on_loan.filter(|l| l.pane == p.id).and(loan_rect) {
                        Some(r) => {
                            place.push((p.id, hw, r));
                            lent_placed = Some(hw);
                        }
                        None => hide.push((p.id, hw)),
                    }
                }
                continue;
            }
            let laid = term.tree.layout(bounds);
            // **A pane that wears a frame is moved out of its title's way.**
            // The tree still tiles the whole of `bounds`; where each pane's
            // window goes inside the cell the tree gave it is
            // `polter_control_room::pane`, and with nothing framed that is
            // the cell itself.
            let own = |id: PaneId| term.panes.iter().find(|p| p.id == id).and_then(|p| p.title.clone()).unwrap_or_else(|| tab.title.clone());
            // A place holding a stack hands its frame every terminal in it,
            // in the order of the tabs (task 1583).
            let showing: Vec<(PaneId, TreeRect, String, Option<crate::pane_frames::Stacked>)> = laid
                .iter()
                .filter_map(|(id, at)| {
                    let cell = at.rect()?;
                    let stack = term
                        .tree
                        .stack_of(*id)
                        .map(|s| asked.stacked(s.members.iter().map(|m| (*m, own(*m))).collect(), s.shown));
                    Some((*id, cell, own(*id), stack))
                })
                .collect();
            let (worked_out, windows) = asked.work_out(&showing, bounds, win.scale.max(0.1), thickness);
            frames = worked_out;
            for p in term.panes.iter() {
                let hw = HWND(p.hwnd as *mut c_void);
                match laid.iter().find(|(id, _)| *id == p.id) {
                    Some((_, Placement::Visible(r))) => {
                        let at = windows.iter().find(|(id, _)| *id == p.id).map_or(*r, |(_, w)| *w);
                        place.push((p.id, hw, at))
                    }
                    Some((_, Placement::Hidden)) => hide.push((p.id, hw)),

                    // **Absent is not the same as hidden**, and the previous
                    // version could not tell them apart: it read every miss as
                    // "a zoom is covering this" and hid it. A pane the tree
                    // does not know about is not covered, it is a disagreement
                    // between `panes` and `tree` -- and `close_pane` removes
                    // from both together, so reaching here means they drifted.
                    //
                    // Hidden anyway, so a stale window does not sit on screen,
                    // but never silently: the old behaviour made this
                    // indistinguishable from normal zoom.
                    //
                    // **Destruction deliberately does not happen here.**
                    // `close_pane` owns it, this loop runs under `STATE`, and
                    // `ghostty_surface_free` is precisely the call that must
                    // not be made from inside a layout pass.
                    None => {
                        orphans.push(p.id);
                        hide.push((p.id, hw));
                    }
                }
            }
        }

        // **The shape of this layout, as the escape for the line cap below.**
        //
        // Built from the two lists that are about to be applied, so it is the
        // same decision the per-pane lines report and not a second opinion
        // about it: the placed panes with their rectangles in the order the
        // tree gave them, then the hidden ones. Anything that moves, resizes,
        // adds, removes, zooms or reorders a pane changes this string; laying
        // the same window out again into the same rectangles does not.
        //
        // **Truncated to whole pixels the way the lines below print them,
        // and clamped the way they do not.** The window call underneath
        // raises a zero side to one; the printed rectangle does not, and
        // neither does this. Clamping here would have made a pane collapsing
        // from one pixel to none produce an identical shape -- silencing the
        // line for the one layout where a degenerate rectangle is exactly
        // what somebody would want to see.
        let shape = {
            let mut out = String::new();
            for (id, _, r) in &place {
                out.push_str(&format!(
                    "{}@{},{},{},{};",
                    id, r.x as i32, r.y as i32, r.w as i32, r.h as i32
                ));
            }
            out.push('h');
            for (id, _) in &hide {
                out.push_str(&format!(":{id}"));
            }
            // The control room's panel is part of the shape too: switching
            // to its tab and back changes what is on screen and no pane.
            match &room {
                Some((_, Some(r))) => {
                    out.push_str(&format!(";room@{},{},{},{}", r.x as i32, r.y as i32, r.w as i32, r.h as i32))
                }
                Some((_, None)) => out.push_str(";room:h"),
                None => {}
            }
            out
        };
        // **A terminal stacked behind another cannot be seen, and the core
        // is told so** (task 1583; macOS's `ownTabReports`): every tab of the
        // window, not only the one in front, since a stack changes in a tab
        // behind too (an agent's layout, a close). Only the change is said.
        // **The one the control room is showing is seen, wherever it sits in
        // its stack** (task 1611, `Tree::behind_for_core`): it used to be
        // skipped here, so one lent from behind was never told it could be
        // seen and the control room's side showed what was there before.
        // Given back, it is behind again and told so; and so it is while
        // another page of the right side is in front (task 2015, Q6).
        let lent = win.shown_on_loan().filter(|_| terminal_page).map(|l| l.pane);
        for tab in win.tabs.iter_mut() {
            let Some(term) = tab.terminal_mut() else { continue };
            let tree = term.tree.clone();
            for p in term.panes.iter_mut() {
                let behind = tree.behind_for_core(p.id, Some(p.id) == lent);
                if behind != p.behind_said {
                    p.behind_said = behind;
                    occlusion.push((p.id, p.surface, !behind));
                }
            }
        }
        let shape_changed = win.last_layout.as_deref() != Some(shape.as_str());
        win.last_layout = Some(shape);
        win.pane_frames = frames;

        // Only with the control room in front.
        let chat_rect = match room {
            Some((_, Some(_))) => page_rect,
            Some((_, None)) | None => None,
        };
        (place, hide, orphans, shape_changed, room, lent_placed, chat_rect)
    };

    for id in orphans {
        logf!(
            "[layout] BUG pane {} is in tabs.panes but not in the tree; hidden, not destroyed",
            id
        );
    }
    for (id, surface, visible) in occlusion {
        if surface != 0 {
            unsafe { (api().surface_set_occlusion)(surface as Surface, visible) };
        }
        wlogf!(frame, "[stack] pane {} {}; told the core visible={}", id, if visible { "came to the front" } else { "is stacked behind" }, visible);
    }

    // **Every window call here is logged with its pane and its result.**
    // The previous version logged only that a `WM_SIZE` had happened, with no
    // pane in the line -- and when two panes disagreed about their size, that
    // log could not say which one had been moved and which had been skipped.
    // A layout is a decision per pane; the log is now one line per decision.
    let n = LAYOUTS.fetch_add(1, std::sync::atomic::Ordering::Relaxed) + 1;
    // absence: depends -- this window was laid out into the rectangles it was
    // already in. A layout that changed anything always speaks, for the life
    // of the process, so a shape that did change and printed nothing is a
    // defect; a repeat that printed nothing is normal.
    //
    // **The cap has an escape, and the escape is why the absence can be
    // read.** `LAYOUTS` is process-wide and never reset, so `n <= 40` alone
    // is spent by ordinary use -- open two tabs, split once, drag the
    // divider, and it is gone. Every later layout was then silent, and
    // `dev-docs/windows/split-target-criteria.md`, which reads these lines back
    // as the verdict for two of its three cells, could not tell "the panes
    // were never moved" from "the cap ran out". That criterion was green
    // partly because it was run early.
    //
    // With `shape_changed` in the condition, a layout that had anything new
    // to say always says it, for the life of the process. What the cap still
    // buys is the *first* 40, including the repeats -- the startup sequence
    // where the same shape is applied several times is worth seeing once.
    //
    // ⚠️ So the silence now means one thing: this window was laid out into
    // the rectangles it was already in. **It does not mean nothing ran** --
    // that case is the `[layout] refusing:` line further up, which is not
    // capped.
    let verbose = n <= 40 || shape_changed;
    unsafe {
        // Hide before showing, so a zoom toggle does not flash both.
        //
        // # Hiding a *visible* pane ends any composition it is carrying
        //
        // TSF ends the composition synchronously inside `ShowWindow`, and the
        // handler in `tsf.rs` would then commit the half-typed text into the
        // terminal -- so pressing a keybinding while composing opened the tab
        // **and** typed the syllable. `with_host_shuffle` marks this window so
        // that ending is discarded instead.
        //
        // **The trigger is hiding, not opening a tab.** Two earlier attempts
        // guarded the focus change further down this function, and both missed
        // it: the composition was already over 38ms before that ran. Anything
        // that rearranges panes reaches this loop -- splitting, zooming,
        // closing a tab -- so guarding the loop covers them all, while
        // guarding the caller covers one.
        //
        // # What is actually known, and what was believed for one afternoon
        //
        // The log line below carries `ShowWindow`'s return value, which is
        // exactly "was it visible", and one real run put the two cases side by
        // side inside a single layout pass:
        //
        // ```text
        // [layout #6] pane 1 -> hide (was visible: false)
        // [ime] OnEndComposition commit="ni"
        // [layout #6] pane 3 -> hide (was visible: true)
        // ```
        //
        // That reads as "hiding a *visible* pane is what ends it", and it was
        // written down here as exactly that. **It is not true.** Splitting a
        // pane mid-composition ends the composition too, and in that run
        // **both** hidden panes reported `was visible: false`.
        //
        // So the honest statement is narrower than the one that fits:
        //
        //   * the composition ends somewhere inside this loop -- measured, in
        //     two different runs;
        //   * *which* `ShowWindow` does it, and on what condition, **is not
        //     known**. Visibility was the first hypothesis and it is refuted.
        //
        // **This guard therefore works by covering the whole loop, not by
        // knowing the trigger.** That is a real difference and it has a
        // consequence for whoever edits this function: the floor that proves
        // the guard is not simply always-on (`H5`: type a word normally and
        // watch it commit) **belongs to this code, not to the guard**. Move a
        // `ShowWindow` out of this loop, or add a path around it, and that
        // floor has to be run again -- the guard cannot tell you it stopped
        // covering something.
        //
        // The open question is recorded in `dev-docs/windows/status.md`; it is a
        // debt, not a blocker, because the wide guard is safe.
        crate::with_host_shuffle(|| {
            for (id, hw) in hide {
                let ok = ShowWindow(hw, SW_HIDE).as_bool();
                // absence: depends -- see `verbose` above: this window was
                // laid out into the shape it was already in. A layout that
                // changed anything speaks for the life of the process.
                if verbose {
                    logf!("[layout #{}] pane {} -> hide (was visible: {})", n, id, ok);
                }
            }
        });
        for (id, hw, r) in place {
            let res = SetWindowPos(
                hw,
                None,
                r.x as i32,
                r.y as i32,
                (r.w as i32).max(1),
                (r.h as i32).max(1),
                SWP_NOZORDER | SWP_SHOWWINDOW,
            );
            // absence: depends -- see `verbose` above: this window was laid
            // out into the shape it was already in. A layout that changed
            // anything speaks for the life of the process.
            if verbose {
                logf!(
                    "[layout #{}] pane {} -> {}x{}+{}+{} ({})",
                    n,
                    id,
                    r.w as i32,
                    r.h as i32,
                    r.x as i32,
                    r.y as i32,
                    if res.is_ok() { "ok" } else { "SetWindowPos FAILED" }
                );
            }

            // **Told that its pixels are stale, because nothing else will.**
            //
            // ⚠️ Moving a window does not make Windows think its contents are
            // wrong. A pane that kept its size gets no `WM_SIZE`, so the core
            // is told nothing at all; the pane's own `WM_PAINT` only arrives
            // if something invalidates *it*, and the `InvalidateRect` below
            // is on the frame, which does not reach children. So after a
            // rearrangement a pane could sit showing the frame it drew for
            // where it used to be -- right tree, right geometry, right
            // `terminal_read`, **stale screen** -- until it happened to be
            // typed into or focused.
            //
            // `surface_refresh` *schedules* a render (`queueRender` in the
            // core). **Not `surface_draw`**, which renders on the calling
            // thread and is the `--polter-host-draw-on-paint` experiment.
            let s = surface_of_pane(id as u64);
            if !s.is_null() {
                unsafe { (crate::api().surface_refresh)(s) };
            }
        }
        // The control room's panel, which is a window of ours and no
        // surface: placed or hidden, and told to paint, and that is all.
        match room {
            Some((hw, Some(r))) => {
                let res = SetWindowPos(
                    hw,
                    None,
                    r.x as i32,
                    r.y as i32,
                    (r.w as i32).max(1),
                    (r.h as i32).max(1),
                    SWP_NOZORDER | SWP_SHOWWINDOW,
                );
                // absence: depends -- see `verbose` above.
                if verbose {
                    logf!(
                        "[layout #{}] control room -> {}x{}+{}+{} ({})",
                        n,
                        r.w as i32,
                        r.h as i32,
                        r.x as i32,
                        r.y as i32,
                        if res.is_ok() { "ok" } else { "SetWindowPos FAILED" }
                    );
                }
                let _ = InvalidateRect(Some(hw), None, false);
            }
            Some((hw, None)) => {
                let was = ShowWindow(hw, SW_HIDE).as_bool();
                // absence: depends -- see `verbose` above.
                if verbose {
                    logf!("[layout #{}] control room -> hide (was visible: {})", n, was);
                }
            }
            None => {}
        }
        // The terminal shown in the control room is a sibling of its panel
        // and lies inside it: it goes on top, and the panel -- which clips
        // its siblings -- does not paint where it is.
        if let Some(hw) = lent_placed {
            let _ = SetWindowPos(hw, Some(HWND_TOP), 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
        }
        let _ = InvalidateRect(Some(frame), None, false);
    }
    // The chat page's terminal, over the panel like the lent one; or every
    // chat hidden. With the lock dropped: placing one may make it.
    crate::chat_native::place(frame, chat_rect);

    // The window's caption follows the tab in front, and the control room
    // in and out of the front. From here for the dividers' reason just
    // below: every way a tab comes to the front ends in a layout.
    sync_caption(frame);
    crate::wintitle::set_control_room(
        frame,
        match room {
            Some((_, Some(_))) => Some(tr(rules::msg::WINDOW_TITLE)),
            Some((_, None)) => None,
            None => None,
        },
    );

    // **The dividers follow the panes, from here and nowhere else.**
    //
    // This was originally hooked to the frame's `WM_SIZE`, which is one of
    // ten call sites of this function -- and not one of the ones that matter:
    // splitting, closing and zooming all change the layout without changing
    // the frame's size, so a split produced panes with no divider between
    // them. Putting it at the end of the one function every layout change
    // goes through is the structure; hooking each caller was a rule, and nine
    // callers did not know about it.
    //
    // Safe here specifically because the `STATE` guard above has already been
    // dropped: `sync` takes that lock itself.
    crate::divider::sync(frame);
    // The veils and the handles' dots are over the panes, so they follow
    // them from the same place (task 1549).
    crate::panedrag::sync(frame);
    // So do the scrollbar and the link bar: they are drawn over one pane,
    // and another tab coming to the front hides that pane (#1552).
    crate::hud::on_panes_moved();
    // And the panes are asked to draw once more after the shape settles.
    if shape_changed {
        repaint_soon(frame);
    }
}

/// The frame timer that asks the panes to draw again after a layout.
const TIMER_REPAINT: usize = 0x5E1A;
/// How long after the last change of shape. Short enough to read as part of
/// the switch; long enough that a divider drag, which changes the shape on
/// every move, asks once when it stops rather than on every move.
const REPAINT_AFTER_MS: u32 = 80;

/// Ask every pane of `frame` to draw again, a moment from now (#1552).
///
/// **Why a second time.** `layout` already refreshes each pane it places,
/// and the test machine still showed white blocks -- the rectangles where
/// the previous tab's panes had been -- after switching tabs and going in and
/// out of fullscreen, until a key or the pointer made the terminal draw.
/// Those are the parts of the new pane that were uncovered *by hiding its
/// siblings*, and the draw that `layout` asks for ran in the same moment as
/// that hiding. ⚠️ **Which step loses that draw is not measured**; what is
/// measured is that a later draw puts it right. This is that later draw,
/// through `WM_PAINT` (which refreshes the surface), for the panes and for
/// whatever else is a child of the frame.
fn repaint_soon(frame: HWND) {
    unsafe {
        let _ = SetTimer(Some(frame), TIMER_REPAINT, REPAINT_AFTER_MS, Some(repaint_tick));
    }
}

unsafe extern "system" fn repaint_tick(frame: HWND, _msg: u32, id: usize, _time: u32) {
    unsafe {
        let _ = KillTimer(Some(frame), id);
        let _ = RedrawWindow(Some(frame), None, None, RDW_INVALIDATE | RDW_ALLCHILDREN);
    }
    static SAID: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
    // absence: depends -- the first 40 only. Past that, a repaint that ran
    // and one that never did are both silent.
    if SAID.fetch_add(1, std::sync::atomic::Ordering::Relaxed) < 40 {
        wlogf!(frame, "[layout] asked every pane to draw again, {}ms after the shape changed", REPAINT_AFTER_MS);
    }
}

/// Create one pane: a child window at the rectangle the tree gave it, plus
/// the surface bound to that window.
///
/// **The window is created at its final size and shown before
/// `ghostty_surface_new`.** That is not tidiness: the renderer sizes itself
/// from `GetClientRect` of this HWND inside `surface_new`, and a surface built
/// on a placeholder-sized window renders black with no error anywhere. See
/// dev-docs/windows/development.md section 5.2, item 4.
#[allow(clippy::too_many_arguments)]
fn create_pane(
    frame: HWND,
    app: App,
    hinst: windows::Win32::Foundation::HINSTANCE,
    id: PaneId,
    r: TreeRect,
    spec: NewTab,
) -> Option<Pane> {
    let scale = scale_of(frame);
    let (x, y) = (r.x as i32, r.y as i32);
    let (w, h) = ((r.w as i32).max(1), (r.h as i32).max(1));

    let child = unsafe {
        CreateWindowExW(
            WINDOW_EX_STYLE::default(),
            w!("PolterSurface"),
            PCWSTR::null(),
            WS_CHILD | WS_CLIPSIBLINGS | WS_VISIBLE,
            x,
            y,
            w,
            h,
            Some(frame),
            None,
            Some(hinst),
            None,
        )
    };
    let child = match child {
        Ok(c) => c,
        Err(e) => {
            logf!("[pane] CreateWindowExW failed: {:?}", e);
            return None;
        }
    };
    logf!("[pane] {} hwnd = {:?} at {}x{}+{}+{}", id, child.0, w, h, x, y);

    // The size the `surface_set_size` below will pass, so the terminal (and a
    // restored scrollback) is built at it rather than at a placeholder (#35).
    let mut sc: SurfaceConfig = unsafe { (api().surface_config_new)() }.with_size(w as u32, h as u32);
    sc.platform_tag = PLATFORM_WIN32;
    sc.platform_hwnd = child.0 as *mut c_void;
    sc.scale_factor = scale;
    // The surface carries its own pane id: `close_surface_cb` is handed this
    // back and nothing else, so without it a shell exiting in one pane could
    // only be answered by guessing which pane it was.
    sc.userdata = id as *mut c_void;

    // Taken, not borrowed: only the first pane gets it, and the CString has
    // to outlive `surface_new`, which is what this binding is for.
    let initial_input = shared().initial_input.take();
    if let Some(cmd) = &initial_input {
        sc.initial_input = cmd.as_ptr();
    }
    // Same lifetime rule as `initial_input`: the core reads the pointer
    // during `surface_new`, so the CString has to outlive that call.
    let cwd_c = match spec.cwd {
        None => None,
        Some(c) => match std::ffi::CString::new(c.clone()) {
            Ok(c) => Some(c),
            Err(_) => {
                // An interior NUL. Said out loud, because the alternative is a
                // shell that starts somewhere else for a reason nothing records.
                logf!("[pane] {} cwd {:?} has an interior NUL; using the default directory", id, c);
                None
            }
        },
    };
    // **Written where the pointer is set.** This is what the restore line
    // reports, so that line cannot say `cwd=X` while the surface got nothing.
    if let Some(mut w) = window(frame) {
        w.last_pane_cwd = cwd_c.as_ref().map(|c| c.to_string_lossy().to_string());
    }
    if let Some(c) = &cwd_c {
        sc.working_directory = c.as_ptr();
        logf!("[pane] {} starting in {:?}", id, c);
    }
    // **Same lifetime rule as `working_directory` and `initial_input`**: the
    // core reads the pointer during `surface_new`, so the `CString` has to
    // outlive that call. Declared here, not inside the `if`, for exactly that.
    let command_c = match &spec.command {
        None => None,
        Some(c) => match std::ffi::CString::new(c.clone()) {
            Ok(c) => Some(c),
            Err(_) => {
                // Refused rather than dropped: a chat surface that silently
                // starts a plain shell looks like a chat window that does not
                // answer, and nothing would say which of the two it was.
                logf!("[pane] {} command {:?} has an interior NUL; not starting it", id, c);
                return None;
            }
        },
    };
    if let Some(c) = &command_c {
        sc.command = c.as_ptr();
    }
    // A bool, so no lifetime question -- but it is the whole of what makes
    // this surface a chat surface, so it is logged with the command.
    sc.poltergeist_chat = spec.chat;
    if spec.chat || command_c.is_some() {
        logf!(
            "[pane] {} command={:?} poltergeist_chat={}",
            id,
            spec.command.as_deref().unwrap_or(""),
            spec.chat
        );
    }
    // **Same lifetime rule as `working_directory`/`command`/`initial_input`
    // above.** Only ever set by task 533's project loader (see `NewTab::history`);
    // every other caller leaves `spec.history` `None` and `sc.history_restore`
    // stays null, same as before this field existed. **Passed through
    // unread** -- see `ghostty_surface_config_s.history_restore`'s doc
    // comment in `include/ghostty.h`; this file does not decide whether it
    // is a HISTFILE-compatible filename or a fish session name.
    let history_c = match &spec.history {
        None => None,
        Some(h) => match std::ffi::CString::new(h.clone()) {
            Ok(h) => Some(h),
            Err(_) => {
                logf!("[pane] {} history {:?} has an interior NUL; restoring with no history", id, h);
                None
            }
        },
    };
    if let Some(h) = &history_c {
        sc.history_restore = h.as_ptr();
        logf!("[pane] {} history_restore set ({} bytes)", id, h.as_bytes().len());
    }
    // Same lifetime rule again, and the same "only a project load sets it".
    // The path is logged whole: when a restored pane comes back empty, the
    // first question is which file it was pointed at.
    let scrollback_c = match &spec.scrollback {
        None => None,
        Some(p) => match std::ffi::CString::new(p.clone()) {
            Ok(p) => Some(p),
            Err(_) => {
                logf!("[pane] {} scrollback {:?} has an interior NUL; restoring with no scrollback", id, p);
                None
            }
        },
    };
    if let Some(p) = &scrollback_c {
        sc.scrollback_restore = p.as_ptr();
        logf!("[pane] {} scrollback_restore set {:?}", id, p);
    }

    let s = unsafe { (api().surface_new)(app, &sc) };
    if s.is_null() {
        logf!("[pane] ghostty_surface_new returned null -- destroying the window");
        unsafe {
            let _ = DestroyWindow(child);
        }
        return None;
    }
    // **The other half of the pair `[mouse] divisor=` is compared against.**
    // These two numbers come from the same expression at two different
    // moments; if they ever differ, the round trip through the core does not
    // cancel and a pointer lands somewhere a person did not point. They were
    // equal the first time anybody looked -- which is how a suspected DPI
    // defect turned out to be a mis-measurement rather than a fault here.
    logf!("[pane] {} content_scale={} (told to the core at creation)", id, scale);
    unsafe {
        (api().surface_set_content_scale)(s, scale, scale);
        (api().surface_set_size)(s, w as u32, h as u32);
        // Bracketed like the two focus arms, and for the same reason: this
        // is the same core call, and a pane that never finishes being created
        // should not be harder to diagnose than one that never changes focus.
        logf!("[focus] pane {} taking focus (at creation)", id);
        (api().surface_set_focus)(s, true);
        logf!("[focus] pane {} took focus (at creation)", id);
    }
    // A window TSF has never seen has no document until it is told, and the
    // failure is silent: the IME looks switched on and nothing composes.
    crate::ime_attach(child);
    // Dropped files land on a pane, so the drop target is registered per
    // pane, the same as the IME document above. `quick.rs` does this for its
    // own surface already; the tabs' panes were the ones nobody had wired.
    crate::dnd::attach(child);
    logf!("[pane] {} surface = {:?}", id, s);

    // **Taken here, once, right after the surface exists -- not at each of
    // this function's three call sites.** `pwd`'s first report and
    // `history_filename` both fire synchronously inside `surface_new` above,
    // before this function returns and therefore before any caller has a
    // `Pane` to write them onto directly. Draining the pending queues here
    // means every caller gets an already-populated `Pane` for free, rather
    // than needing its own copy of this dance -- see `Pane::history`'s doc
    // comment for why `history` in particular has no second chance if this
    // is skipped.
    let pending_cwd = take_pending_cwd(s as usize);
    let pending_history = take_pending_history(s as usize);
    // What the core said of its marks inside `surface_new` reached no pane;
    // what it said is the defaults, which is what a pane made the ordinary
    // way starts with. A restored one waits for its hand-back.
    let marks = match spec.marks {
        Some(m) => PaneMarks::restored(m),
        None => PaneMarks::NEW,
    };

    Some(Pane {
        id,
        hwnd: child.0 as isize,
        surface: s as usize,
        // A new terminal is not shielded until a mark says so -- and one
        // restored with its shield on is not known to be either way until
        // the shield has been handed back.
        shielded: if marks.waiting.accept() { Some(false) } else { None },
        marks,
        cwd: pending_cwd,
        title: None,
        history: pending_history,
        // A new terminal is shown, which is what the core assumes.
        behind_said: false,
        // A pane made from a saved project keeps the snapshot it was made
        // from, so saving it again writes to the same file -- and journals
        // to it, **once its page has been built** (`begin_journals`, task
        // 1609): the first write rewrites the file from the restored state,
        // and a page refused half-built must leave the file as it was.
        scrollback: None,
        held: spec
            .scrollback
            .as_deref()
            .and_then(crate::project::Slot::from_restore_path)
            .map(|slot| crate::journal::hold(id, s as usize, slot)),
    })
}

/// An identity for a chat on the control room's chat page (`chat_page.rs`):
/// from the same counter as panes and tabs, because it is what
/// `cb_close_surface` is handed, and it must not be any pane's.
pub(crate) fn chat_id() -> u64 {
    take_id()
}

/// The next identity. Shared by panes and tabs; see `TabId`.
fn take_id() -> u64 {
    let mut st = shared();
    let id = st.next_id;
    st.next_id += 1;
    id
}

/// Create one tab: a tree with a single pane in it.
///
/// Returns false and logs if either half fails. The caller keeps running --
/// a tab that could not be made is not a reason to lose the ones that exist.
pub fn create_tab(frame: HWND, app: App, hinst: windows::Win32::Foundation::HINSTANCE) -> bool {
    create_tab_in(frame, app, hinst, None)
}

/// What a new tab's surface should be, beyond the defaults.
///
/// **A value rather than three more parameters.** `cwd` and `command` are both
/// `Option<String>` and would sit next to each other in the argument list,
/// where swapping them compiles and produces a shell started in a directory
/// named `polter +chat`. Named fields cannot be swapped silently, and the
/// callers that want none of it say `NewTab::default()`.
#[derive(Clone, Default, Debug)]
pub struct NewTab {
    /// Where the shell starts. Only a reopened tab passes one.
    pub cwd: Option<String>,
    /// `ghostty_surface_config_s.history_restore` (`Project.Leaf.history`)
    /// for this pane, or `None` for every caller but task 533's project
    /// loader. Passed through to `create_pane` unread, same as `cwd`.
    pub history: Option<String>,
    /// `ghostty_surface_config_s.scrollback_restore`: the absolute path of
    /// the scrollback snapshot saved with this pane, or `None` for every
    /// caller but a project load. Passed through unread: the core decides
    /// whether the file is there and usable, and removes it when it is not.
    pub scrollback: Option<String>,
    /// What to run instead of the configured shell: `polter +chat` for the
    /// chat surface, and a row of the strip's shell list (task 1804).
    pub command: Option<String>,
    /// **What makes a chat surface different from any other terminal**: it
    /// tells the core that requests from this surface speak for the person at
    /// the keyboard (`embedded.zig:684`). Set where we know why the surface is
    /// being opened, and nowhere else -- the same rule `Ghostty.App.swift`'s
    /// `openChat` states.
    pub chat: bool,
    /// What a pane restored from a project hands back to the core once it
    /// is made (task 1700): `None` for every caller but a project load.
    pub marks: Option<polter_projects::handback::Marks>,
    /// The tab is added to its window **without being brought in front**:
    /// the person is looking at the control room and stays there
    /// (`polter_control_room::rules::new_tab`). Its strip shows it; it is
    /// laid out and takes the keyboard when it is clicked.
    pub behind: bool,
    /// In front in its window, but **the keyboard is not given to it** (task
    /// 1835): a page of a project the core opened in a window of its own.
    /// Focusing it activated that window over whatever the person was using.
    pub quiet: bool,
}

/// What `rules::new_tab` asks about the window a tab was asked from: whether
/// the control room is showing that terminal, and whether a window still
/// holds it.
// window-free: a scan over every window for a surface, which is unique in the process
pub fn asker_facts(surface: Surface) -> (bool, bool) {
    with_windows(|ws| {
        for w in ws.iter() {
            if let Some(p) = w.tabs.iter().flat_map(|t| t.panes().iter()).find(|p| p.surface == surface as usize) {
                return (w.shown_on_loan().is_some_and(|l| l.pane == p.id), true);
            }
        }
        (false, false)
    })
}

/// What `rules::new_tab` asks when the application itself wants a tab.
pub struct NewTabFacts {
    /// The window whose tab in front is the control room, when there is one.
    pub control_room: Option<HWND>,
    /// That window has a terminal tab beside the control room.
    pub tabs_beside: bool,
    /// Some window has a terminal tab.
    pub any_terminal_window: bool,
}

// window-free: a scan over every window for the control room, of which the process has one
pub fn new_tab_facts() -> NewTabFacts {
    with_windows(|ws| {
        let is_terminal = |t: &Tab| match t.kind() {
            Kind::Terminal => true,
            Kind::ControlRoom => false,
        };
        let room = ws.iter().find(|w| w.tabs.get(w.active).is_some_and(|t| !is_terminal(t)));
        NewTabFacts {
            control_room: room.map(|w| HWND(w.frame as *mut c_void)),
            tabs_beside: room.is_some_and(|w| w.tabs.iter().any(is_terminal)),
            any_terminal_window: ws.iter().any(|w| w.tabs.iter().any(is_terminal)),
        }
    })
}

/// Whether a supervisor may answer a new terminal's prompts until the core
/// says otherwise: the configuration's `poltergeist-may-authorise`, which
/// is what the core starts every terminal with.
///
/// **A new tab used to start with this off**, and the menu item that shows
/// it is drawn from the tab: so until the terminal's first
/// `poltergeist_mark` arrived -- which can be never, for a shell no agent
/// runs in -- "Let a Supervisor Answer Prompts Here" was unticked while the
/// core had it on (task 1444, defect 4). Off when the setting cannot be
/// read, which is what it was.
fn may_authorise_until_marked() -> bool {
    let cfg = crate::config_handle();
    let Some(api) = crate::api_opt() else { return false };
    if cfg.is_null() {
        return false;
    }
    let mut on = false;
    let key = "poltergeist-may-authorise";
    let read = unsafe { (api.config_get)(cfg, &mut on as *mut bool as *mut c_void, key.as_ptr(), key.len()) };
    read && on
}

/// A new tab whose shell starts in `cwd`. `create_tab` is this with `None`.
pub fn create_tab_in(
    frame: HWND,
    app: App,
    hinst: windows::Win32::Foundation::HINSTANCE,
    cwd: Option<String>,
) -> bool {
    create_tab_with(frame, app, hinst, NewTab { cwd, ..Default::default() })
}

pub fn create_tab_with(
    frame: HWND,
    app: App,
    hinst: windows::Win32::Foundation::HINSTANCE,
    spec: NewTab,
) -> bool {
    let sh = strip_h(scale_of(frame));
    let Some(bounds) = content_bounds(frame, sh) else {
        wlogf!(frame, "[tab] no client area yet; not creating a tab");
        return false;
    };
    // **Both identities are taken before the guard is.** `take_id` locks, so
    // calling it inside the block below re-enters a non-re-entrant mutex --
    // and it is easy to miss there because it is not a statement, it is one
    // field's initialiser inside a struct literal. That is exactly what
    // deadlocked the host on startup: a lock taken *inside a value being
    // constructed* while the guard for that value's destination was held.
    let id = take_id();
    let tab_id = TabId(take_id());
    let behind = spec.behind;
    let spec_quiet = spec.quiet;
    let may_authorise = may_authorise_until_marked();
    let Some(pane) = create_pane(frame, app, hinst, id, bounds, spec) else {
        return false;
    };
    // **Read from the pane, not re-taken from the pending queue.**
    // `create_pane` already drained `pending_cwd`/`pending_history` for this
    // surface into `pane.cwd`/`pane.history` before returning -- both are
    // keyed by surface and removed on take, so taking again here would find
    // nothing. `tab.cwd` below is a clone of the same value, kept for
    // `reopen.rs`'s sake (see `Pane::cwd`'s doc comment); it is computed
    // before `pane` moves into the struct literal, not fetched separately,
    // so there is only one source of truth for what this pane's starting
    // directory was.
    let initial_cwd = pane.cwd.clone();
    {
        // **The tab goes into the window it was asked for.** Nothing else
        // here changed when windows became plural; this line is the whole of
        // where a new tab decides which strip it appears on.
        let Some(mut win) = window(frame) else {
            wlogf!(frame, "[tab] created a pane for a window that is not tracked; dropping it");
            return false;
        };
        win.tabs.push(Tab {
            id: tab_id,
            body: Body::Terminal(Terminal { tree: Tree::with_pane(id), panes: vec![pane], focused: id }),
            title: "shell".to_string(),
            role: 0,
            shielded: false,
            held: false,
            may_authorise,
            worker_mentions: false,
            persona: None,
            cwd: initial_cwd,
            title_override: None,
        });
        // Behind: the tab in front stays in front. The new one is at the
        // end, so the index of the one in front has not moved.
        if !behind {
            win.active = win.tabs.len() - 1;
        }
    }
    layout(frame);
    // Behind takes the keyboard from nobody, not even to hand it back to
    // the tab in front (task 1823): `SetFocus` on a window that is not in
    // front can bring it forward.
    if polter_control_room::rules::new_tab_takes_keyboard(behind) && !spec_quiet {
        focus_active(frame);
    }
    wlogf!(frame, "[tab] created{}; count now {}", if behind { " behind the tab in front" } else { "" }, count(frame));
    // **After the guard above is gone, and that is load-bearing.** Raising a
    // UIA event can call straight back into `uia.rs`, which takes this
    // module's lock -- and taking it twice on one thread hangs rather than
    // panics. See the rule at the head of `uia.rs`'s events section;
    // `borrow-across-dispatch.py` enforces it.
    crate::uia::tabs_changed(frame);
    true
}

/// Split the focused pane of the active tab.
///
/// The new tree is computed **before** the window exists, because that is
/// what says how big the new pane is -- and a pane has to be created at its
/// final size (see `create_pane`).
/// `cwd` is where the new pane's shell starts, or `None` for "wherever the
/// split source is standing" -- which is what a keybinding asks for and what
/// this did before the field existed.
///
/// ⚠️ **A caller that named a directory is told whether it got one**, through
/// the `result` cell the core passes in; see the `ACTION_NEW_SPLIT` arm. This
/// function can always honour it, because `create_pane` takes a `NewTab` and
/// `NewTab` carries a `cwd`.
/// Put a whole shape in place of the active tab's tree.
///
/// **Nothing is changed until every new pane exists.** A shape that fails
/// half way would leave a tab whose tree names panes that were never made,
/// which is worse than refusing: the tree is what `layout` places from, so
/// the tab would draw wrong and nothing would say why.
fn apply_layout(
    frame: HWND,
    app: App,
    hinst: windows::Win32::Foundation::HINSTANCE,
    shape: &crate::layout::Shape,
    at: Option<PaneId>,
) -> Result<String, String> {
    let (bounds, tab_idx, current) = {
        let Some(win) = window(frame) else {
            return Err("that window is gone".into());
        };
        let sh = strip_h(win.scale);
        let Some(bounds) = content_bounds(frame, sh) else {
            return Err("that window has no content area to lay out".into());
        };
        // **The tab holding the pane the call named**, not whichever is in
        // front -- see `acting_tab`. Task 407: a tab opened between the call
        // and this op moved the layout onto it.
        let idx = acting_tab(&win, at);
        let Some(tab) = win.tabs.get(idx) else {
            return Err("that window has no tab to lay out".into());
        };
        if tab.terminal().is_none() {
            return Err("the tab in front is the control room, which has no panes to lay out".into());
        }
        // **Both numberings, taken together.** The shape names surfaces --
        // the only handle the caller has -- and the tree is built from pane
        // ids, so the pairing has to come from one snapshot: two lookups a
        // moment apart can straddle a close and describe two different panes.
        (
            bounds,
            idx,
            tab.panes().iter().map(|p| (p.id, p.surface)).collect::<Vec<(PaneId, usize)>>(),
        )
    };

    // Surfaces to pane ids, and a caller naming something not in this tab is
    // told which one rather than left to compare two lists.
    let mut named = Vec::new();
    crate::layout::existing(shape, &mut named);
    let mut named_panes: Vec<PaneId> = Vec::with_capacity(named.len());
    for key in &named {
        match current.iter().find(|(_, s)| s == key) {
            Some((id, _)) => named_panes.push(*id),
            None => {
                return Err(format!(
                    "0x{key:x} is not a terminal in this tab. Every cell must name a \
                     terminal that is already here, or ask for a new one with \
                     {{\"new\": …}}."
                ))
            }
        }
    }

    // **Every pane that is here must be in the shape, and nothing else.**
    // ⚠️ Rearranging is not a way to close a terminal: a shape that leaves one
    // out would destroy it, turning a layout change into something
    // irreversible that the caller did not say out loud. Closing is its own
    // verb and has its own confirmation.
    for (id, key) in &current {
        if !named_panes.contains(id) {
            return Err(format!(
                "the layout leaves out terminal 0x{key:x}, which is in this tab. \
                 Rearranging never closes a terminal: close it first with \
                 close_surface, then send the layout you want for what is left."
            ));
        }
    }
    if named_panes.len() != current.len() {
        // Which one, as "leaves out" says which (task 1578).
        let twice_key = named.iter().enumerate().find(|(i, k)| named[..*i].contains(k)).map(|(_, k)| *k).unwrap_or(0);
        return Err(twice(twice_key));
    }

    // Ids first, then the tree, then the windows -- so the rectangles the
    // panes are made at come from the finished shape rather than from a tree
    // that is still being built.
    let mut wanted = Vec::new();
    crate::layout::fresh(shape, &mut wanted);
    let ids: Vec<PaneId> = wanted.iter().map(|_| take_id()).collect();
    let mut it = ids.clone().into_iter();
    let by_surface = |k: usize| current.iter().find(|(_, s)| *s == k).map(|(id, _)| *id);
    let tree = crate::layout::to_tree(shape, &mut it, &by_surface)?;

    let mut made: Vec<Pane> = Vec::new();
    // Kept so the reply can name the new panes by surface: after `made` is
    // drained into the tab, the pairs are gone from here.
    let mut fresh_pairs: Vec<(PaneId, usize)> = Vec::new();
    // The restored panes with marks to hand back, by surface: handed back
    // once they are in the tab, so the core's answer finds them.
    let mut handing_back: Vec<(usize, polter_projects::handback::Marks)> = Vec::new();
    for (id, cell) in ids.iter().zip(wanted.iter()) {
        // **Where its place is, on screen or not** (task 1597): a member of
        // a stack that is not in front is `Hidden` in the layout, and was
        // refused here. `layout` hides it once the tree is installed.
        let Some(r) = tree.rect_to_make(*id, bounds) else {
            // Undo: a pane already made for this shape must not be left
            // behind, because nothing would ever refer to it again.
            for p in made.drain(..) {
                free_pane(p.id, p.hwnd, p.surface);
            }
            return Err(format!("pane {id} has no place in that layout"));
        };
        let spec = NewTab {
            cwd: cell.cwd.clone(),
            history: cell.history.clone(),
            scrollback: cell.scrollback.clone(),
            marks: *cell.marks,
            ..NewTab::default()
        };
        match create_pane(frame, app, hinst, *id, r, spec) {
            Some(p) => {
                if let Some(m) = cell.marks.filter(|m| !m.is_default()) {
                    handing_back.push((p.surface, m));
                }
                fresh_pairs.push((p.id, p.surface));
                made.push(p);
            }
            None => {
                for p in made.drain(..) {
                    free_pane(p.id, p.hwnd, p.surface);
                }
                return Err("a pane could not be created; nothing was changed".into());
            }
        }
    }

    {
        let Some(mut win) = window(frame) else {
            for p in made.drain(..) {
                free_pane(p.id, p.hwnd, p.surface);
            }
            return Err("that window went while the layout was being built".into());
        };
        // The same tab the shape was checked against, by index taken then.
        let Some(tab) = win.tabs.get_mut(tab_idx) else {
            for p in made.drain(..) {
                free_pane(p.id, p.hwnd, p.surface);
            }
            return Err("that tab went while the layout was being built".into());
        };
        // Checked to be a terminal tab when the shape was read; a tab that
        // is not one now is a different tab at that index.
        let Some(term) = tab.terminal_mut() else {
            for p in made.drain(..) {
                free_pane(p.id, p.hwnd, p.surface);
            }
            return Err("that tab went while the layout was being built".into());
        };
        for p in made.drain(..) {
            term.panes.push(p);
        }
        term.tree = tree.clone();
    }
    hand_back(&handing_back);

    layout(frame);
    // **The reply is in the caller's namespace**, which is the whole point of
    // the call: the ids it hands back have to be the ones that can be fed to
    // `terminal_read` and `terminal_send`. The panes just made are looked up
    // from what was built, not from the registry, so the answer describes the
    // tree that was installed rather than whatever it has become since.
    let surface_of = |p: PaneId| -> Option<usize> {
        current
            .iter()
            .find(|(id, _)| *id == p)
            .map(|(_, s)| *s)
            .or_else(|| fresh_pairs.iter().find(|(id, _)| *id == p).map(|(_, s)| *s))
    };
    let reply = serde_json::json!({
        "layout": crate::layout::describe(&tree, &surface_of)
    });
    wlogf!(frame, "[layout] applied; {} pane(s) made", ids.len());
    Ok(reply.to_string())
}

/// The refusal for a layout that names one terminal in two cells, naming it
/// (task 1578) -- by its surface handle, which the core turns into the
/// terminal id the caller wrote.
fn twice(key: usize) -> String {
    format!("the layout names terminal 0x{key:x} twice. Each terminal goes in one cell.")
}

/// Where one terminal a tool layout names is now (task 1571).
#[derive(Clone, Copy)]
struct Found {
    frame: isize,
    tab: TabId,
    pane: PaneId,
}

/// Put a tool's shape in place, **moving** any terminal it names from
/// another tab or window (task 1571; the macOS host's
/// `TerminalController.applyToolLayout`).
///
/// **A move, never a rebuild.** Each pane keeps its window and its surface --
/// `take_pane` out of its tab, `rehome_pane` into the destination frame --
/// for the reason `move_tab_to_new_window` gives: a terminal rebuilt would be
/// a close and a reopen, and the session in it would be gone. A tab a move
/// leaves empty is retired; a window left with no tab closes.
///
/// **All or nothing.** Every named terminal is found, and every refusal
/// asked, before anything is made or moved: a terminal that is not open, one
/// named twice, one shown in the control room (`Lent`), a pane of the
/// destination tab the shape leaves out.
///
/// A shape that names nothing outside the tab it replaces, with no `into`,
/// is the old call and goes to `apply_layout` unchanged.
fn arrange_layout(
    frame: HWND,
    app: App,
    hinst: windows::Win32::Foundation::HINSTANCE,
    shape: &crate::layout::Shape,
    at: Option<PaneId>,
    into: crate::layout::Where,
) -> Result<String, String> {
    use crate::layout::Where;

    let mut named = Vec::new();
    crate::layout::existing(shape, &mut named);

    // Where everything is, from one reading.
    let reading: Result<(Vec<Found>, Option<(isize, TabId, Vec<PaneId>)>, Option<(isize, usize)>), String> =
        with_windows(|ws| {
            let find = |key: usize| -> Option<(Found, bool)> {
                ws.iter().find_map(|w| {
                    w.tabs.iter().find_map(|t| {
                        t.panes().iter().find(|p| p.surface == key).map(|p| {
                            let lent = w.shown_on_loan().is_some_and(|l| l.pane == p.id);
                            (Found { frame: w.frame, tab: t.id, pane: p.id }, lent)
                        })
                    })
                })
            };
            let mut found: Vec<Found> = Vec::with_capacity(named.len());
            for key in &named {
                let Some((f, lent)) = find(*key) else {
                    return Err(format!(
                        "0x{key:x} is not a terminal this host has open. Every cell must name a \
                         terminal terminal_list gives you, or ask for a new one with {{\"new\": …}}."
                    ));
                };
                if found.iter().any(|g| g.pane == f.pane) {
                    return Err(twice(*key));
                }
                // ⚠️ **Asked of every terminal named, the destination's own
                // included**: the person is looking at it in the control room.
                if lent {
                    return Err(crate::layout::coded(
                        "Lent",
                        &format!(
                            "terminal 0x{key:x} is being shown in the control room, and nothing was \
                             moved. It goes back to its own pane when the person looks at something \
                             else there; try again then."
                        ),
                    ));
                }
                found.push(f);
            }
            let dest = match into {
                Where::Here => {
                    let w = ws.iter().find(|w| w.frame == frame.0 as isize).ok_or("that window is gone")?;
                    let t = w.tabs.get(acting_tab(w, at)).ok_or("that window has no tab to lay out")?;
                    if t.terminal().is_none() {
                        return Err("the tab in front is the control room, which has no panes to lay out".into());
                    }
                    Some((w.frame, t.id, t.panes().iter().map(|p| p.id).collect()))
                }
                Where::NewTabBeside(_) | Where::NewWindow => None,
            };
            let beside = match into {
                Where::NewTabBeside(key) => {
                    let (f, _) = find(key).ok_or_else(|| format!("0x{key:x} is not a terminal in a tab"))?;
                    let w = ws.iter().find(|w| w.frame == f.frame).ok_or("that window is gone")?;
                    let i = w.tabs.iter().position(|t| t.id == f.tab).ok_or("that tab is gone")?;
                    Some((f.frame, i + 1))
                }
                Where::Here | Where::NewWindow => None,
            };
            Ok((found, dest, beside))
        });
    let (found, dest, beside) = reading?;

    if let Some((_, _, members)) = &dest {
        // ⚠️ Rearranging is not a way to close a terminal; see `apply_layout`.
        if let Some(left_out) = members.iter().find(|m| !found.iter().any(|f| f.pane == **m)) {
            let key = with_windows(|ws| {
                ws.iter().flat_map(|w| w.tabs.iter()).flat_map(|t| t.panes().iter()).find(|p| p.id == *left_out).map(|p| p.surface)
            })
            .unwrap_or(0);
            return Err(format!(
                "the layout leaves out terminal 0x{key:x}, which is in this tab. Rearranging never \
                 closes a terminal: close it first with close_surface, then send the layout you \
                 want for what is left."
            ));
        }
        // Nothing comes from elsewhere: the old call, by the old path.
        if found.iter().all(|f| members.contains(&f.pane)) {
            return apply_layout(frame, app, hinst, shape, at);
        }
    }

    // The window the shape goes into: an existing one, or one made now --
    // after every check, so a refusal never leaves an empty window behind.
    let (dest_frame, made_window) = match (into, &dest, beside) {
        (Where::Here, Some((f, _, _)), _) => (HWND(*f as *mut c_void), false),
        (Where::NewTabBeside(_), _, Some((f, _))) => (HWND(f as *mut c_void), false),
        (Where::NewWindow, _, _) => match crate::create_frame_secondary(hinst) {
            Some(f) => (f, true),
            None => return Err("no window could be made for the layout; nothing was moved".into()),
        },
        _ => return Err("the layout has nowhere to go".into()),
    };
    let fail = |why: String| -> Result<String, String> {
        if made_window {
            crate::winid::close_window_now(dest_frame);
        }
        Err(why)
    };

    // Ids first, then the tree, then the windows, as `apply_layout` does.
    let mut wanted = Vec::new();
    crate::layout::fresh(shape, &mut wanted);
    let ids: Vec<PaneId> = wanted.iter().map(|_| take_id()).collect();
    let mut it = ids.clone().into_iter();
    let pane_of = |k: usize| named.iter().position(|n| *n == k).map(|i| found[i].pane);
    let tree = match crate::layout::to_tree(shape, &mut it, &pane_of) {
        Ok(t) => t,
        Err(why) => return fail(why),
    };

    let Some(bounds) = content_bounds(dest_frame, strip_h(scale_of(dest_frame))) else {
        return fail("that window has no content area to lay out".into());
    };
    let mut made: Vec<Pane> = Vec::new();
    for (id, cell) in ids.iter().zip(wanted.iter()) {
        // Where its place is, on screen or not (task 1597; see `apply_layout`).
        let Some(r) = tree.rect_to_make(*id, bounds) else {
            for p in made.drain(..) {
                free_pane(p.id, p.hwnd, p.surface);
            }
            return fail(format!("pane {id} has no place in that layout"));
        };
        let spec = NewTab { cwd: cell.cwd.clone(), history: cell.history.clone(), ..NewTab::default() };
        match create_pane(dest_frame, app, hinst, *id, r, spec) {
            Some(p) => made.push(p),
            None => {
                for p in made.drain(..) {
                    free_pane(p.id, p.hwnd, p.surface);
                }
                return fail("a pane could not be created; nothing was moved".into());
            }
        }
    }
    let fresh_pairs: Vec<(PaneId, usize)> = made.iter().map(|p| (p.id, p.surface)).collect();

    // **Everything moves under one lock**, after every pane is checked to be
    // where it was read: there is no instant with a pane in two tabs or none.
    let new_tab = TabId(take_id());
    let may_authorise = may_authorise_until_marked();
    let dest_tab_id = dest.as_ref().map(|(_, t, _)| *t);
    // Handed back on a refusal, so the panes made for this shape are freed
    // rather than left as windows nothing refers to.
    let mut unplaced = Some(made);
    let moved: Result<(Vec<(isize, isize, usize, Option<TabId>)>, usize), &'static str> = with_windows_mut(|ws| {
        for f in &found {
            let ok = ws.iter().any(|w| w.frame == f.frame && w.tabs.iter().any(|t| t.id == f.tab && t.pane(f.pane).is_some()));
            if !ok {
                return Err("a terminal moved while the layout was being built");
            }
        }
        let di = ws.iter().position(|w| w.frame == dest_frame.0 as isize).ok_or("the window went while the layout was being built")?;
        // The destination tab, checked before anything is taken: past this
        // point nothing refuses, so nothing is left half moved.
        let dest_at = match dest_tab_id {
            Some(t) => {
                let i = ws[di].tabs.iter().position(|x| x.id == t).ok_or("that tab went while the layout was being built")?;
                ws[di].tabs[i].terminal().ok_or("that tab is not a terminal's")?;
                Some(i)
            }
            None => None,
        };
        let made = unplaced.take().unwrap_or_default();
        let mut taken: Vec<Pane> = Vec::new();
        let mut gone: Vec<(isize, isize, usize, Option<TabId>)> = Vec::new();
        for f in &found {
            if Some(f.tab) == dest_tab_id {
                continue;
            }
            let si = ws.iter().position(|w| w.frame == f.frame).ok_or("its window is gone")?;
            let (p, emptied) = take_pane(ws, si, f.pane, false)?;
            gone.push((f.frame, p.hwnd, p.surface, emptied));
            taken.push(p);
        }
        let first = tree.shown_panes().first().copied().unwrap_or(0);
        let at_index = match (into, dest_at) {
            (_, Some(i)) => {
                let Some(term) = ws[di].tabs[i].terminal_mut() else { unreachable!("checked above") };
                term.panes.extend(taken);
                term.panes.extend(made);
                term.tree = tree.clone();
                i
            }
            (into, None) => {
                let title = taken.first().and_then(|p| p.title.clone()).unwrap_or_default();
                let cwd = taken.first().and_then(|p| p.cwd.clone());
                let mut panes = taken;
                panes.extend(made);
                let i = match (into, beside) {
                    (Where::NewTabBeside(_), Some((_, i))) => i.min(ws[di].tabs.len()),
                    _ => ws[di].tabs.len(),
                };
                ws[di].tabs.insert(
                    i,
                    Tab {
                        id: new_tab,
                        body: Body::Terminal(Terminal { tree: tree.clone(), panes, focused: first }),
                        title,
                        role: 0,
                        shielded: false,
                        held: false,
                        may_authorise,
                        worker_mentions: false,
                        persona: None,
                        cwd,
                        title_override: None,
                    },
                );
                i
            }
        };
        ws[di].active = at_index;
        Ok((gone, at_index))
    });
    let (gone, at_index) = match moved {
        Ok(m) => m,
        Err(why) => {
            // Refused before anything was taken: the panes made for the shape
            // are still ours (`unplaced`), and are freed.
            for p in unplaced.take().unwrap_or_default() {
                free_pane(p.id, p.hwnd, p.surface);
            }
            return fail(why.into());
        }
    };

    // Outside the lock: windows are re-parented, emptied tabs retired, and a
    // window left with no tab closed.
    let mut sources: Vec<isize> = Vec::new();
    for (src, hwnd, surface, emptied) in &gone {
        let src_frame = HWND(*src as *mut c_void);
        if src_frame != dest_frame {
            rehome_pane(src_frame, dest_frame, *hwnd, *surface);
        }
        if let Some(tab) = emptied {
            retire_emptied_tab(src_frame, *tab);
        }
        if !sources.contains(src) {
            sources.push(*src);
        }
    }
    for src in &sources {
        let src_frame = HWND(*src as *mut c_void);
        forget_a_loan_that_went(src_frame);
        if src_frame == dest_frame {
            continue;
        }
        // absence: means it was not reached -- the window it left still has a tab, and stays.
        if count(src_frame) == 0 {
            wlogf!(src_frame, "[layout] its last pane left; closing the window");
            crate::winid::close_window_now(src_frame);
        } else {
            set_active(src_frame, active_index(src_frame));
            crate::uia::tabs_changed(src_frame);
        }
    }
    crate::project_session::note(polter_projects::autosave::Change::Pages);
    layout(dest_frame);
    set_active(dest_frame, at_index);
    crate::uia::tabs_changed(dest_frame);
    focus_active(dest_frame);
    crate::control_room::request_sync();

    // The reply in the caller's namespace, as `apply_layout`'s is.
    let surface_of = |p: PaneId| -> Option<usize> {
        named
            .iter()
            .zip(found.iter())
            .find(|(_, f)| f.pane == p)
            .map(|(k, _)| *k)
            .or_else(|| fresh_pairs.iter().find(|(id, _)| *id == p).map(|(_, s)| *s))
    };
    let reply = serde_json::json!({
        "layout": crate::layout::describe(&tree, &surface_of)
    });
    wlogf!(
        dest_frame,
        "[layout] arranged; {} terminal(s) moved in, {} pane(s) made",
        gone.len(),
        ids.len()
    );
    Ok(reply.to_string())
}

/// `terminal_tab_move` (task 1571): the tab holding `surface` to `index` in
/// its strip, or in the strip of `window`'s window (0: its own). Answers the
/// reply's text, or the refusal -- `{"code","message"}` for `Lent`.
///
/// A move: `move_tab_to` / `move_tab_to_window` keep every pane's window and
/// surface, and a window left with no tab closes.
// window-free: keyed by surface, which is unique in the process -- this turns
// such a key into the window and tab it names
fn move_tab_for_tool(surface: usize, index: usize, window: usize) -> Result<String, String> {
    let read = with_windows(|ws| {
        let at = |key: usize| {
            ws.iter().find_map(|w| {
                w.tabs.iter().find(|t| t.panes().iter().any(|p| p.surface == key)).map(|t| {
                    let lent = w.shown_on_loan().and_then(|l| t.pane(l.pane).map(|p| p.surface));
                    (w.frame, t.id, lent)
                })
            })
        };
        (at(surface), if window == 0 { None } else { at(window) })
    });
    let (Some((src, id, lent)), dst) = read else {
        return Err("that terminal is not in a tab this host has open".into());
    };
    if let Some(key) = lent {
        return Err(crate::layout::coded(
            "Lent",
            &format!("terminal 0x{key:x} in that tab is being shown in the control room, and nothing was moved."),
        ));
    }
    let src_frame = HWND(src as *mut c_void);
    let dst_frame = match (window, dst) {
        (0, _) => src_frame,
        (_, Some((f, _, _))) => HWND(f as *mut c_void),
        (_, None) => return Err("the terminal named as the window is not in a tab this host has open".into()),
    };
    if dst_frame == src_frame {
        move_tab_to(src_frame, id, index);
    } else if !move_tab_to_window(src_frame, id, dst_frame, index) {
        return Err("that window would not take the tab; nothing was moved".into());
    }
    Ok("{}".into())
}

/// `terminal_stack` (task 1797): the terminal of `surface` to where the one
/// of `onto` is, by `move_pane_by_tool`. Refused as `Lent` when either is
/// the one the control room shows, as a tab move is.
// window-free: keyed by surface, which is unique in the process -- this turns
// such a key into the window and pane it names
fn move_pane_for_tool(surface: usize, onto: usize, split_right: bool) -> Result<String, String> {
    let read = with_windows(|ws| {
        let at = |key: usize| {
            ws.iter().find_map(|w| {
                w.tabs.iter().find_map(|t| t.panes().iter().find(|p| p.surface == key).map(|p| p.id)).map(|pane| {
                    let lent = w.shown_on_loan().is_some_and(|l| l.pane == pane);
                    (w.frame, pane, lent)
                })
            })
        };
        (at(surface), at(onto))
    });
    let (Some((src, pane, lent_src)), Some((dst, place, lent_dst))) = read else {
        return Err("that terminal, or the one it goes to, is not in a tab this host has open".into());
    };
    if lent_src || lent_dst {
        return Err(crate::layout::coded("Lent", "that terminal is being shown in the control room, and nothing was moved."));
    }
    move_pane_by_tool(HWND(src as *mut c_void), pane, HWND(dst as *mut c_void), place, split_right).map_err(|why| why.to_string())?;
    Ok("{}".into())
}

/// Put `pane` where `place` is (task 1797, `terminal_stack`): onto its
/// place's stack, behind, at the end, or into a place of its own to the
/// right (`Tree::taking_in`) -- from this tab, another tab or another
/// window, leaving where it was the way a dragged pane does. Unlike a drag,
/// **nothing is brought forward**: no tab is switched to, no window raised,
/// and the keyboard stays where it was -- except on `pane` itself when it
/// goes behind, which gives it to what its new place shows.
fn move_pane_by_tool(src: HWND, pane: PaneId, dst: HWND, place: PaneId, split_right: bool) -> Result<(), &'static str> {
    if pane == place {
        return Err("a terminal cannot be moved onto itself");
    }
    let moved: Result<Option<PaneMoved>, &'static str> = with_windows_mut(|ws| {
        let si = ws.iter().position(|w| w.frame == src.0 as isize).ok_or("its window is gone")?;
        let di = ws.iter().position(|w| w.frame == dst.0 as isize).ok_or("the window it goes to is gone")?;
        let st = ws[si].tabs.iter().position(|t| t.pane(pane).is_some()).ok_or("no tab in its window has it")?;
        let dt = ws[di].tabs.iter().position(|t| t.pane(place).is_some()).ok_or("the terminal it goes to is gone")?;
        let dst_tab = ws[di].tabs[dt].id;
        if si == di && st == dt {
            let term = ws[si].tabs[st].terminal_mut().ok_or("its tab is not a terminal's")?;
            if !split_right && term.tree.stack_of(place).is_some_and(|s| s.members.contains(&pane)) {
                return Ok(None);
            }
            let had = term.focused == pane;
            // Out of its stack, or -- the only terminal of its place -- out of the tree.
            let without = if term.tree.stack_of(pane).is_some() {
                term.tree.removing_member(pane).map_err(|_| "the tree refused to let it go")?
            } else {
                term.tree.remove(pane)
            };
            let tree = without.taking_in(pane, place, split_right).map_err(|_| "the tree refused to take it there")?;
            if had && !tree.shown_panes().contains(&pane) {
                term.focused = tree.shown_for(place).unwrap_or(place);
            }
            term.tree = tree;
            return Ok(None);
        }
        // Into the other tree first: if that refuses, nothing has moved.
        let into = ws[di].tabs[dt].terminal().ok_or("the tab it goes to is not a terminal's")?.tree.taking_in(pane, place, split_right).map_err(|_| "the tree it goes to refused it")?;
        let (p, emptied) = take_pane(ws, si, pane, false)?;
        let (hwnd, surface) = (p.hwnd, p.surface);
        let dt = ws[di].tabs.iter().position(|t| t.id == dst_tab).ok_or("the tab it goes to is gone")?;
        let Some(term) = ws[di].tabs[dt].terminal_mut() else { return Err("the tab it goes to is not a terminal's") };
        term.tree = into;
        term.panes.push(p);
        Ok(Some(PaneMoved { hwnd, surface, emptied }))
    });
    let moved = match moved {
        Ok(m) => m,
        Err(why) => {
            wlogf!(src, "[stack] pane {} not moved to place {} (split_right={}): {}", pane, place, split_right, why);
            return Err(why);
        }
    };
    crate::project_session::note(polter_projects::autosave::Change::Layout);
    let Some(m) = moved else {
        wlogf!(src, "[stack] pane {} moved to place {} in its tab (split_right={})", pane, place, split_right);
        layout(src);
        focus_active(src);
        crate::uia::tabs_changed(src);
        return Ok(());
    };
    if src != dst {
        rehome_pane(src, dst, m.hwnd, m.surface);
    }
    wlogf!(src, "[stack] pane {} moved to place {} in {} (split_right={})", pane, place, crate::winid::tag(dst), split_right);
    if let Some(tab) = m.emptied {
        retire_emptied_tab(src, tab);
    }
    forget_a_loan_that_went(src);
    if src != dst {
        // absence: means it was not reached -- the window it left still has a tab, and stays.
        if count(src) == 0 {
            wlogf!(src, "[stack] its last pane left; closing the window");
            crate::winid::close_window_now(src);
        } else {
            set_active(src, active_index(src));
            crate::uia::tabs_changed(src);
        }
    }
    // The tab it went to is laid out where it is; which tab is in front is
    // not changed, and no window is raised.
    layout(dst);
    crate::uia::tabs_changed(dst);
    crate::control_room::request_sync();
    Ok(())
}

/// Where the tab holding `surface` stands in its strip, and its title (task
/// 1571: `terminal_list`'s `tab_index` and `tab_title`).
// window-free: keyed by surface, which is unique in the process
pub fn tab_info_of_surface(surface: Surface) -> Option<(usize, String)> {
    let key = surface as usize;
    with_windows(|ws| {
        ws.iter().find_map(|w| {
            w.tabs
                .iter()
                .position(|t| t.panes().iter().any(|p| p.surface == key))
                .map(|i| (i, w.tabs[i].title.clone()))
        })
    })
}

/// Drain this window's queue so a caller can read what an op wrote.
///
/// ⚠️ **It empties the queue, it does not run one op**, and it cannot: `C6`
/// forbids reordering, so skipping ahead to somebody's op would be exactly
/// the thing that rule stops. Any op queued before theirs runs too. Named
/// separately from `run_ops` so the call site says why it is draining.
pub fn drain_for_layout(frame: HWND) {
    let app = crate::app_handle();
    let hinst: windows::Win32::Foundation::HINSTANCE =
        unsafe { windows::Win32::System::LibraryLoader::GetModuleHandleW(None) }
            .map(|h| h.into())
            .unwrap_or_default();
    run_ops(frame, app, hinst);
}

/// Split one pane in two. **`false` means no split happened**, and every path
/// that answers `false` has said why on the line above it.
///
/// # Why the return value is not decoration
///
/// The failures here used to be silent, and the shape that made them
/// expensive was not the silence on its own -- it was the silence *next to a
/// line that says the action started*. `run_ops` prints `[ops] running
/// NewSplit` before every op, unconditionally; a reader who greps for a
/// missing split therefore finds proof that the host received it and nothing
/// at all after that, which reads as "the host did its part and the core did
/// not draw". **That is the same shape as task 440**, and for one afternoon
/// it was being read as evidence for it.
///
/// So this follows `create_tab_with`: a line at the exit that names the
/// reason, **and** a value the caller turns into a second line naming the
/// outcome. One layer would have been cheaper and would not have helped --
/// the reason and the outcome are read by different people at different
/// times.
fn split_pane(
    frame: HWND,
    app: App,
    hinst: windows::Win32::Foundation::HINSTANCE,
    dir: NewSplit,
    cwd: Option<String>,
    at: Option<PaneId>,
    asked_by_core: bool,
) -> bool {
    let (bounds, tab_idx, focused, tree) = {
        let Some(win) = window(frame) else {
            wlogf!(frame, "[split] refused: that window is gone");
            return false;
        };
        let sh = strip_h(win.scale);
        // **The commonest way to reach this is a minimised window**, whose
        // client area is 0x0. `content_bounds` writes its own line about the
        // geometry, but that line does not name the split -- so without this
        // one, a split swallowed by a minimise is a `[layout] refusing:` with
        // nothing to connect it to.
        let Some(bounds) = content_bounds(frame, sh) else {
            wlogf!(frame, "[split] refused: that window has no content area to split");
            return false;
        };
        let idx = acting_tab(&win, at);
        let Some(tab) = win.tabs.get(idx) else {
            wlogf!(frame, "[split] refused: tab {} is not in this window", idx);
            return false;
        };
        // The same answer the action was given when it was asked for
        // (`split_answer`), asked again now that its turn has come: the
        // control room may have taken the pane in between.
        let (answer, acting) = split_answer_in(&win, at, asked_by_core);
        let (Some(term), true) = (tab.terminal(), answer.will()) else {
            wlogf!(frame, "[split] refused: {}", split_refusal(answer, acting));
            return false;
        };
        let acting = acting_pane(term, at);
        (bounds, idx, acting, term.tree.clone())
    };

    let id = take_id();
    let new_tree = match tree.insert(id, focused, dir) {
        Ok(t) => t,
        Err(e) => {
            wlogf!(frame, "[split] insert failed: {:?}", e);
            return false;
        }
    };
    // Only `Visible` is acceptable for a pane being created: a brand new pane
    // that the tree reports as `Hidden` would be a tree bug, and building a
    // window for it would hide that bug behind an invisible window.
    let Some((_, Placement::Visible(r))) =
        new_tree.layout(bounds).into_iter().find(|(p, _)| *p == id)
    else {
        wlogf!(frame, "[split] the new pane is not in the layout; refusing to create it");
        return false;
    };

    let spec = NewTab { cwd: cwd.clone(), ..NewTab::default() };
    // `create_pane` writes its own line for the ways it can fail (a window
    // that would not create, a surface the core refused). This one says which
    // *action* died there, which is the half that line cannot know.
    let Some(pane) = create_pane(frame, app, hinst, id, r, spec) else {
        wlogf!(frame, "[split] refused: the new pane could not be created");
        return false;
    };
    {
        // **Both of these were `if let` with no `else`**, which is the same
        // swallow as a bare `return` and is invisible to a checker that only
        // reads `let ... else`. A split that reached here with its window or
        // its tab gone would have created a pane, dropped it on the floor,
        // and reported success.
        match window(frame) {
            // The tab chosen when the split was worked out, not whichever is
            // active now -- the same rule the read above used.
            Some(mut win) => match win.tabs.get_mut(tab_idx).and_then(|t| t.terminal_mut()) {
                Some(term) => {
                    let surface = pane.surface;
                    term.tree = new_tree;
                    term.panes.push(pane);
                    // A worker the core split off leaves the keyboard where
                    // it was (task 1834); a person's split takes it there.
                    let had = term.focused;
                    term.focused = polter_split_tree::stack::focus_after_split(had, id, !asked_by_core);
                    if term.focused != id {
                        unfocus_made(frame, surface);
                        wlogf!(frame, "[split] pane {} made for the core; the keyboard stays on pane {}", id, had);
                    }
                }
                None => {
                    wlogf!(
                        frame,
                        "[split] pane {} was created but tab {} went away; it is orphaned",
                        id, tab_idx
                    );
                    return false;
                }
            },
            None => {
                wlogf!(
                    frame,
                    "[split] pane {} was created but the window went away; it is orphaned",
                    id
                );
                return false;
            }
        }
    }
    layout(frame);
    focus_active(frame);
    // **Tagged with the window, and naming the tab it acted on.**
    //
    // It was a bare `logf!` naming only the new pane. That is exempt under
    // `window-tagged-logs.py`'s third rule -- a pane id is process-unique, so
    // the line is unambiguous about the pane. It was not unambiguous about
    // the *tab*, and the tab is what the rest of the sentence counts. The
    // exemption was true and the line was still unreadable.
    match tab_pane_count(frame, tab_idx) {
        Some((tab, panes)) => wlogf!(
            frame,
            "[split] {:?} -> pane {} in tab {:?} (cwd {}); {} pane(s) in that tab",
            dir,
            id,
            tab,
            cwd.as_deref().unwrap_or("inherited"),
            panes
        ),
        // Not folded into a zero on the line above: "the tab holds no panes"
        // and "there is no such tab" are different facts, and the split just
        // pushed a pane into that tab, so the second one is a defect.
        None => wlogf!(
            frame,
            "[split] {:?} -> pane {} (cwd {}); tab index {} names no tab, so its \
             pane count is unknown",
            dir,
            id,
            cwd.as_deref().unwrap_or("inherited"),
            tab_idx
        ),
    }
    true
}

/// Whether the stack's `verb` has anything to do on the place `at` is in
/// (the focused one when none): `polter_split_tree::stack::offers`, asked
/// of this window's tab as it is now. False for the control room's tab and
/// for the terminal the control room is showing, which this window does not
/// lay out.
pub fn pane_stack_offers(frame: HWND, verb: polter_split_tree::stack::Verb, at: Option<PaneId>) -> bool {
    let Some(win) = window(frame) else { return false };
    let Some(term) = win.tabs.get(acting_tab(&win, at)).and_then(|t| t.terminal()) else { return false };
    let pane = acting_pane(term, at);
    if win.shown_on_loan().is_some_and(|l| l.pane == pane) {
        return false;
    }
    let stacked = term.tree.stack_of(pane).is_some();
    polter_split_tree::stack::offers(verb, stacked, term.tree.shown_panes().len(), false)
}

/// A pane just made that is not getting the keyboard (task 1834).
/// `create_pane` tells the core every new surface is focused, which is right
/// for the person's own new pane; one that never takes the keyboard never
/// sees a `WM_KILLFOCUS` to take that back, and its program would be told
/// it has focus while the person types elsewhere.
fn unfocus_made(frame: HWND, surface: usize) {
    // Bracketed like the other `set_focus` calls (`create_pane`).
    wlogf!(frame, "[focus] surface 0x{:x} made without the keyboard; telling the core", surface);
    unsafe { (api().surface_set_focus)(surface as Surface, false) };
    wlogf!(frame, "[focus] surface 0x{:x} told it has no focus", surface);
}

/// Who asked for a stack's `New`: the person -- a key, the menu, the
/// strip's "+" -- or the core stacking a worker (task 1797), with the
/// directory it named.
#[derive(Clone, Debug)]
enum StackNewBy {
    Person,
    Core(Option<String>),
}

/// Carry out one of the stack's verbs (task 1583; macOS's
/// `perform(stack:at:)`). **False means nothing changed**, and the line
/// above it says why. `by` matters to `New` only.
fn pane_stack(
    frame: HWND,
    app: App,
    hinst: windows::Win32::Foundation::HINSTANCE,
    verb: polter_split_tree::stack::Verb,
    at: Option<PaneId>,
    by: StackNewBy,
) -> bool {
    use polter_split_tree::stack::Verb;
    if !pane_stack_offers(frame, verb, at) {
        wlogf!(frame, "[stack] {:?} refused: nothing to do on that place now", verb);
        return false;
    }
    let (bounds, tab_idx, pane, focused, tree, cwd) = {
        let Some(win) = window(frame) else { return false };
        let Some(bounds) = content_bounds(frame, strip_h(win.scale)) else {
            wlogf!(frame, "[stack] {:?} refused: that window has no content area", verb);
            return false;
        };
        let idx = acting_tab(&win, at);
        let Some(term) = win.tabs.get(idx).and_then(|t| t.terminal()) else { return false };
        let pane = acting_pane(term, at);
        let cwd = term.panes.iter().find(|p| p.id == pane).and_then(|p| p.cwd.clone());
        (bounds, idx, pane, term.focused, term.tree.clone(), cwd)
    };
    // The new tree, the new pane when the verb makes one, and where the
    // keyboard goes.
    let (new_tree, made, focus) = match verb {
        Verb::New => {
            let id = take_id();
            let new_tree = match tree.stacking(id, pane) {
                Ok(t) => t,
                Err(e) => {
                    wlogf!(frame, "[stack] new on pane {} refused: {:?}", pane, e);
                    return false;
                }
            };
            let Some((_, Placement::Visible(r))) = new_tree.layout(bounds).into_iter().find(|(p, _)| *p == id) else {
                wlogf!(frame, "[stack] new: the new pane is not in the layout; refusing to create it");
                return false;
            };
            // Where the terminal it joins is standing, as a split's does --
            // or where the core said, for a worker.
            let (dir, by_person) = match &by {
                StackNewBy::Person => (cwd.clone(), true),
                StackNewBy::Core(named) => (named.clone().or_else(|| cwd.clone()), false),
            };
            let spec = NewTab { cwd: dir, ..NewTab::default() };
            let Some(made) = create_pane(frame, app, hinst, id, r, spec) else {
                wlogf!(frame, "[stack] new: the new pane could not be created");
                return false;
            };
            // A worker takes the keyboard from nobody (task 1797).
            let behind = tree.shown_for(pane).unwrap_or(pane);
            (new_tree, Some(made), polter_split_tree::stack::focus_after_new(focused, id, behind, by_person))
        }
        Verb::Next | Verb::Previous => {
            let step = if verb == Verb::Next { 1 } else { -1 };
            let Some(to) = tree.stack_neighbour(pane, step) else { return false };
            let Ok(t) = tree.showing(to) else { return false };
            // The one coming forward takes the keyboard when the one going
            // behind had it (`TerminalPresence.focus`).
            let focus = if tree.shown_for(pane) == Some(focused) { to } else { focused };
            (t, None, focus)
        }
        Verb::Out => match tree.unstacking(pane, NewSplit::Right) {
            Ok(t) => (t, None, pane),
            Err(e) => {
                wlogf!(frame, "[stack] out on pane {} refused: {:?}", pane, e);
                return false;
            }
        },
        Verb::OntoNext | Verb::OntoPrevious => {
            let f = if verb == Verb::OntoNext { Focus::Next } else { Focus::Previous };
            let Some(shown) = tree.shown_for(pane) else { return false };
            let Some(target) = tree.focus_target(f, shown).filter(|t| *t != shown) else { return false };
            match tree.stacking_onto(pane, target) {
                Ok(t) => (t, None, pane),
                Err(e) => {
                    wlogf!(frame, "[stack] {:?} on pane {} refused: {:?}", verb, pane, e);
                    return false;
                }
            }
        }
    };
    {
        let Some(mut win) = window(frame) else { return false };
        let Some(term) = win.tabs.get_mut(tab_idx).and_then(|t| t.terminal_mut()) else {
            wlogf!(frame, "[stack] {:?}: tab {} went away; nothing changed", verb, tab_idx);
            return false;
        };
        term.tree = new_tree;
        if let Some(p) = made {
            // Made without the keyboard (task 1834): the core is told so.
            if focus != p.id {
                unfocus_made(frame, p.surface);
            }
            term.panes.push(p);
        }
        term.focused = focus;
    }
    layout(frame);
    focus_active(frame);
    let said = window(frame)
        .and_then(|w| w.tabs.get(tab_idx).and_then(|t| t.terminal()).and_then(|t| t.tree.stack_of(focus).map(|s| (s.members.clone(), s.shown))));
    wlogf!(frame, "[stack] {:?} on pane {} -> keyboard on {}; its place: {:?}", verb, pane, focus, said);
    true
}

/// Bring `pane`, stacked behind another, to the front of its place: a
/// click on its tab (task 1583). The keyboard goes with it when the one it
/// covers had it.
pub fn show_member(frame: HWND, pane: PaneId) -> bool {
    let done = {
        let Some(mut win) = window(frame) else { return false };
        let Some(term) = win.tabs.iter_mut().filter_map(|t| t.terminal_mut()).find(|t| t.tree.contains(pane)) else {
            return false;
        };
        let was = term.tree.shown_for(pane);
        match term.tree.showing(pane) {
            Ok(t) => {
                term.tree = t;
                if was == Some(term.focused) {
                    term.focused = pane;
                }
                true
            }
            Err(e) => {
                drop(win);
                wlogf!(frame, "[stack] show pane {} refused: {:?}", pane, e);
                return false;
            }
        }
    };
    layout(frame);
    focus_active(frame);
    wlogf!(frame, "[stack] pane {} brought to the front", pane);
    done
}

/// Close one pane. The tab goes with it when it was the last one.
///
/// **`false` means the pane is still there**, and the line above the return
/// says which of the three ways it was. See `split_pane` for why the value
/// and the line are both needed rather than either alone.
fn close_pane(frame: HWND, id: PaneId) -> bool {
    let (hwnd, surface, tab_empty, tab_idx) = {
        let Some(mut win) = window(frame) else {
            wlogf!(frame, "[pane] close {} refused: that window is gone", id);
            return false;
        };
        // **Not the same question as the next one.** This asks whether any
        // tab in this window owns the pane; the next asks where it sits in
        // the tab that does. They fail for different reasons -- an id from
        // another window, against `panes` and `tree` having drifted apart --
        // and one message for both would name the wrong one half the time.
        let Some((idx, _)) = win
            .tabs
            .iter()
            .enumerate()
            .find(|(_, t)| t.pane(id).is_some())
        else {
            wlogf!(frame, "[pane] close {} refused: no tab in this window has it", id);
            return false;
        };
        // A tab that holds a pane is a terminal tab; `pane` above found it
        // through `panes()`, which is empty for anything else.
        let Some(tab) = win.tabs[idx].terminal_mut() else {
            wlogf!(frame, "[pane] close {} BUG: tab {} owns it but is not a terminal tab", id, idx);
            return false;
        };
        let Some(pos) = tab.panes.iter().position(|p| p.id == id) else {
            wlogf!(
                frame,
                "[pane] close {} BUG: tab {} owns it but `panes` does not list it",
                id, idx
            );
            return false;
        };
        let pane = tab.panes.remove(pos);
        let before = tab.tree.clone();
        tab.tree = tab.tree.remove(id);
        if tab.focused == id {
            tab.focused = successor(&before, &tab.tree, id);
        }
        let empty = tab.panes.is_empty();
        (pane.hwnd, pane.surface, empty, idx)
    };

    free_pane(id, hwnd, surface);
    logf!("[pane] {} closed", id);
    forget_a_loan_that_went(frame);

    if tab_empty {
        destroy_tab_at(frame, tab_idx);
        if count(frame) == 0 {
            wlogf!(frame, "[tab] last tab closed");
            // Through the one point, so every route leaves the same record the
            // window's own X does -- and it **destroys** the window, which the
            // direct `window_finished` call that used to be here never did: it
            // recorded the window as finished and left it on the screen. See
            // `winid::close_window_now`.
            crate::winid::close_window_now(frame);
            return true;
        }
        set_active(frame, active_index(frame));
        return true;
    }
    layout(frame);
    focus_active(frame);
    true
}

/// Close every tab in a window, on the way to closing the window itself.
///
/// **Nothing did this before, and with one window nothing needed to.** The
/// window's X went straight to `DefWindowProc`, Windows destroyed the frame
/// and its children, and the process exited a moment later -- so the surfaces
/// were never freed and it never showed. Close the second of two windows and
/// the same code leaks a surface per tab: `ghostty_surface_free` is what
/// joins the core's io and renderer threads and tears the ConPTY down, and
/// the shells in that window would carry on running with no window attached.
///
/// **Back to front**, so each removal is from the end and no index shifts
/// under the loop.
pub fn close_all_tabs_of(frame: HWND) {
    if !may_close_window_of(frame) {
        wlogf!(frame, "[close] window kept: the control room has unsaved work");
        return;
    }
    let n = count(frame);
    // **Before the tabs go, not after** (task 3242): this is the one route
    // that empties the tab model before the frame is destroyed (the window's
    // X), and the exit line has nowhere else to learn how many tabs were open
    // when the window was asked to go. Recorded even when it is 0 -- the
    // window going away is the event, and 0 is its answer.
    crate::exit_tabs::AT_EXIT.remember(n);
    if n == 0 {
        return;
    }
    wlogf!(frame, "[tab] closing {} tab(s) with the window", n);
    for i in (0..n).rev() {
        destroy_tab_at(frame, i);
    }
}

/// What the strip needs to draw itself: identity and label, in order, plus
/// which one is active.
///
/// **A snapshot, taken per paint, never cached.** The moment the strip keeps
/// its own `Vec` of labels there are two orderings that can disagree, and the
/// symptom is tabs whose order is right and whose contents are not.
///
/// **Takes the window it is drawing.** The strip paints from a frame's
/// `WM_PAINT`, so it always knew which window it was; it just had nowhere to
/// say so, and the one tab list answered every frame. Two windows sharing one
/// snapshot is E3's failure exactly: an action in window 2 changes what
/// window 1 draws.
pub fn strip_snapshot(frame: HWND) -> (Vec<(TabId, String)>, usize) {
    match window(frame) {
        Some(w) => (
            w.tabs.iter().map(|t| (t.id, t.title.clone())).collect(),
            w.active,
        ),
        None => (Vec::new(), 0),
    }
}

/// Make a tab active by identity.
pub fn activate_tab(frame: HWND, id: TabId) {
    let idx = {
        window(frame).and_then(|w| w.tabs.iter().position(|t| t.id == id))
    };
    if let Some(idx) = idx {
        set_active(frame, idx);
    }
}

/// `activate_tab` without giving the tab the keyboard (task 1835): the tab
/// in front of a window the core opened behind the person. Focusing a pane
/// in it would activate that window.
pub fn activate_tab_quietly(frame: HWND, id: TabId) {
    let found = {
        let Some(mut win) = window(frame) else { return };
        match win.tabs.iter().position(|t| t.id == id) {
            Some(idx) => {
                win.active = idx;
                true
            }
            None => false,
        }
    };
    if found {
        crate::project_session::note(polter_projects::autosave::Change::Front);
        layout(frame);
        wlogf!(frame, "[tab] active -> {} of {}, the keyboard left where it was", active_index(frame) + 1, count(frame));
    }
}

/// Close a tab by identity, with every pane in it.
// ------------------------------------------- closing something that is busy
//
// **The core already decides this**, and until task 422 the host threw the
// answer away twice over:
//
//  * `ghostty_surface_needs_confirm_quit` was never resolved from the DLL, so
//    the host's own close paths (the strip's cross, the tab menu, the window's
//    X) never asked;
//  * and `cb_close_surface` -- the path a keybinding or the core takes --
//    **received the answer as its second argument and ignored it**, spelled
//    `_confirm`. That is the same family as tasks 408 and 420: the concept was
//    already in the code, wired to nothing.
//
// ⚠️ **Asking is not the hard part; asking the right number of times is.**
// Closing a tab closes every pane in it, and a version that raises one dialog
// per pane looks exactly like the correct one in a screenshot of the first
// dialog. `dialogs_for` is the whole rule and it is tested.

/// How many confirmations to raise for a group of surfaces being closed
/// together. **Zero or one, never more.**
///
/// ⚠️ The number, not the decision, is what this returns -- because "did it
/// ask" and "did it ask the right number of times" are two different
/// questions and only the second one catches four dialogs for four panes.
pub fn dialogs_for(needing: &[bool]) -> u32 {
    if needing.iter().any(|b| *b) {
        1
    } else {
        0
    }
}

/// Does the core want a confirmation before this surface goes?
///
/// ⚠️ **A null surface answers `false`.** A pane whose surface is already gone
/// has nothing left to lose, and asking about it would put a dialog in front
/// of somebody for a shell that is not there.
fn surface_needs_confirm(surface: usize) -> bool {
    if surface == 0 {
        return false;
    }
    unsafe { (crate::api().surface_needs_confirm_quit)(surface as Surface) }
}

/// The per-surface answers for one tab, in tree order.
fn tab_confirm_flags(frame: HWND, id: TabId) -> Vec<bool> {
    let Some(win) = window(frame) else { return Vec::new() };
    let Some(tab) = win.tabs.iter().find(|t| t.id == id) else { return Vec::new() };
    tab.panes().iter().map(|p| surface_needs_confirm(p.surface)).collect()
}

/// The per-surface answers for every tab in a window.
fn window_confirm_flags(frame: HWND) -> Vec<bool> {
    let Some(win) = window(frame) else { return Vec::new() };
    win.tabs
        .iter()
        .flat_map(|t| t.panes().iter())
        .map(|p| surface_needs_confirm(p.surface))
        .collect()
}

/// Put the question in front of the person: the question, the sentence
/// under it, and a button that says what it does beside Cancel -- not the
/// system's Yes and No (task 1757). `true` means go ahead.
///
/// ⚠️ **Called from a window procedure, never from the op queue.** A modal box
/// runs its own message loop; raising one while draining ops would stop the
/// pump in the middle of a queue this host has already deadlocked once by
/// other means. Every caller below is a user gesture or a posted message, and
/// what reaches the queue is an op that has **already been decided**.
fn ask(frame: HWND, what: Subject) -> bool {
    let w = close_confirm::words(what);
    let buttons = close_confirm::buttons(what, &|s| tr(s));
    let pressed = crate::projects_ui::ask_with_default(frame, "[close]", &tr(w.main), &tr(w.body), &buttons, close_confirm::DEFAULT, true);
    let yes = close_confirm::confirmed(pressed);
    wlogf!(frame, "[close] asked about {} -> {}", what.log_key(), if yes { "yes" } else { "no" });
    yes
}

/// Whether an agent's `poltergeist_close` of `scope` around `tab` is refused
/// (#989): `confirm` is the core's "this would need the user's consent", and
/// the rule is `close_scope::tool_close_refused` -- refused when a tab it
/// takes has something running, never asked about. `None` when the tab has
/// gone.
pub fn tool_close_refused(frame: HWND, tab: TabId, scope: i32, confirm: bool) -> Option<bool> {
    let (at, busy) = {
        let win = window(frame)?;
        let at = win.tabs.iter().position(|t| t.id == tab)?;
        let busy: Vec<bool> =
            win.tabs.iter().map(|t| t.panes().iter().any(|p| surface_needs_confirm(p.surface))).collect();
        (at, busy)
    };
    let going = crate::close_scope::tool_victims(scope, at, busy.len());
    Some(crate::close_scope::tool_close_refused(confirm, &going, &busy))
}

/// Close a tab **after asking**, if the core says something would be lost.
///
/// The user-gesture entry point: the strip's cross and the tab menu. The
/// keybinding and tool paths do not come through here -- they go through the
/// core, which answers the same question itself and hands it to
/// `cb_close_surface`.
///
/// `false` when the person said no and nothing was closed, so a caller's log
/// can say which of the two happened instead of "handled".
pub fn close_tab_asking(frame: HWND, id: TabId) -> bool {
    // **The one pre-check** (task 3492): a control room tab's unsaved work
    // is asked about before any other question, so Cancel changes nothing.
    if is_control_room_tab(frame, id) && !crate::control_room::may_close_control_room(frame) {
        wlogf!(frame, "[close] control room tab {:?} kept: unsaved work", id);
        return false;
    }
    let flags = tab_confirm_flags(frame, id);
    let busy = dialogs_for(&flags) == 1;
    // A page of a project is saved already, and is asked its own question
    // below; offering to save it as a project would be asking the wrong one.
    let page = crate::project_session::project_of_tab(id).is_some();
    // §6.3: one busy tab is offered a save instead of the plain warning.
    if !page && crate::project_ui::should_offer_save_as_project(busy) {
        if !offer_save_before_close(frame, id, false) {
            return false;
        }
    // not-gated: the condition is the event -- one dialog was shown and the
    // person said no. Silence here is a tab that was not kept.
    } else if busy && !ask(frame, Subject::Tab) {
        wlogf!(frame, "[close] tab {:?} kept", id);
        return false;
    }
    // Closing a page is not taking it out of its project: whether to take it
    // out as well is asked, where the answer could be wanted
    // (`page_rules::close_step`).
    if !crate::project_ui::closing_a_page(frame, id) {
        wlogf!(frame, "[close] tab {:?} kept: the question about its project was declined", id);
        return false;
    }
    close_tab(frame, id);
    true
}

/// Whether anything is running in any of these tabs that closing would
/// kill: what "Close Project" asks about, once.
pub fn any_busy(these: &[(HWND, TabId)]) -> bool {
    these.iter().any(|(frame, id)| dialogs_for(&tab_confirm_flags(*frame, *id)) == 1)
}

/// "Save as a Project Before Closing?" (settings.md §6.3) for tab `id`, or
/// for its whole window when `whole_window` (a window of one tab). `true`
/// means close it now. **Save closes nothing yet**: it opens the project
/// picker, and the tab -- or window -- closes when the save in it has worked
/// (`project_picker::open_save_then_close`).
fn offer_save_before_close(frame: HWND, id: TabId, whole_window: bool) -> bool {
    use polter_settings_shell::projects::CloseChoice;
    let choice = crate::projects_ui::ask_save_before_close(frame);
    wlogf!(frame, "[close] save-as-project offer for tab {:?} (whole_window={}) -> {:?}", id, whole_window, choice);
    match choice {
        CloseChoice::CloseWithoutSaving => true,
        CloseChoice::KeepOpen => false,
        CloseChoice::Save => {
            crate::project_picker::open_save_then_close(frame, id, whole_window);
            false
        }
    }
}

/// The core's `quit`: every window, **after asking once** if anything in any
/// of them is running -- macOS asks "Quit Polter?" the same way
/// (task 1551). Then the settings window too, if it is open, so the process
/// really ends: closing the last terminal leaves it standing by design
/// (#896 D3), and "quit" is not "close the terminals".
///
/// ⚠️ **On the window's own thread, outside the op drain** -- the same rule
/// as `ask`; `WM_ASK_QUIT` is how it gets here.
pub fn quit_asking(frame: HWND) -> bool {
    if !may_close_all_windows() {
        wlogf!(frame, "[close] quit declined: the control room has unsaved work");
        return false;
    }
    let frames = crate::winid::all();
    let busy = frames.iter().any(|f| dialogs_for(&window_confirm_flags(*f)) == 1);
    // not-gated: the condition is the event -- one dialog was shown and the
    // person said no. Silence here is a quit that did not happen.
    if busy && !ask(frame, Subject::App) {
        wlogf!(frame, "[close] quit declined; every window kept");
        return false;
    }
    let closed = crate::winnav::close_all();
    crate::settings_win::close_for_quit();
    closed
}

/// Whether this tab is the control room's (task 3492).
fn is_control_room_tab(frame: HWND, id: TabId) -> bool {
    window(frame)
        .and_then(|w| w.tabs.iter().find(|t| t.id == id).map(|t| t.is_control_room()))
        .unwrap_or(false)
}

/// Whether this window holds the control room as one of its tabs.
pub fn has_control_room_tab(frame: HWND) -> bool {
    window(frame).is_some_and(|w| w.tabs.iter().any(|t| t.is_control_room()))
}

/// The one pre-check for a whole-window close (task 3492): the control
/// room's draft is asked about **before** any project save or terminal
/// question, so a Cancel changes nothing at all.
fn may_close_window_of(frame: HWND) -> bool {
    !has_control_room_tab(frame) || crate::control_room::may_close_control_room(frame)
}

/// The same pre-check for a quit or a "Close All Windows" (task 3492):
/// asked once, before any window goes, so Cancel leaves every window.
pub fn may_close_all_windows() -> bool {
    // The control room is one panel for the process, in one window: ask that
    // window's guard, never a frame this caller does not have.
    match crate::winid::all().into_iter().find(|f| has_control_room_tab(*f)) {
        Some(frame) => crate::control_room::may_close_control_room(frame),
        None => true,
    }
}

/// Close every tab in a window **after asking once**, however many panes it
/// holds.
pub fn close_all_tabs_of_asking(frame: HWND) -> bool {
    if !may_close_window_of(frame) {
        wlogf!(frame, "[close] window kept: the control room has unsaved work");
        return false;
    }
    let flags = window_confirm_flags(frame);
    // §6.3: a window of one busy tab is that tab, and is offered a save.
    let only = window(frame).filter(|w| w.tabs.len() == 1).map(|w| w.tabs[0].id);
    if let Some(id) = only {
        if crate::project_ui::should_offer_save_as_project(dialogs_for(&flags) == 1) {
            if !offer_save_before_close(frame, id, true) {
                return false;
            }
            close_all_tabs_of(frame);
            return true;
        }
    }
    // not-gated: the condition is the event -- one dialog was shown and the
    // person said no. Silence here is a window that was not kept.
    if dialogs_for(&flags) == 1 && !ask(frame, Subject::Window) {
        wlogf!(frame, "[close] window kept");
        return false;
    }
    close_all_tabs_of(frame);
    true
}

/// Close the tabs `scope` takes around `anchor` **after asking once**, if
/// anything in *those* tabs is busy (issue #24).
///
/// Every tab-closing gesture a person makes with more than the strip's cross
/// comes through here: the keyboard's `close_tab` in all three modes
/// (`close_tab_mode_asking`) and the strip menu's "Close Other Tabs" / "Close
/// Tabs to the Right". The rule itself -- which tabs, whether to ask, at most
/// once -- is `close_scope::decide`, tested off Windows.
///
/// **What is closed is what was asked about, by identity.** The tabs are
/// named before the box goes up, and the box runs a message loop: by the time
/// the person answers, ops may have moved or added tabs. Closing "everything
/// to the right" as it stands *then* could take a tab nobody was asked about;
/// closing the named ones cannot.
///
/// ⚠️ **On the window's own thread, outside the op drain** -- the same rule
/// as `ask`. Nothing that reaches the op queue closes tabs by mode any more.
///
/// `false` when nothing was closed: the person said no, or `anchor` is gone.
pub fn close_tabs_asking(frame: HWND, anchor: TabId, scope: crate::close_scope::Scope) -> bool {
    use crate::close_scope::Scope;
    // One tab is the one the strip's cross closes, and is offered the same
    // save (§6.3).
    if scope == Scope::This {
        return close_tab_asking(frame, anchor);
    }
    let (at, ids, busy) = {
        let Some(win) = window(frame) else { return false };
        let Some(at) = win.tabs.iter().position(|t| t.id == anchor) else { return false };
        let ids: Vec<TabId> = win.tabs.iter().map(|t| t.id).collect();
        let busy: Vec<bool> =
            win.tabs.iter().map(|t| t.panes().iter().any(|p| surface_needs_confirm(p.surface))).collect();
        (at, ids, busy)
    };
    // **Does this scope take the control room?** (task 3492) If it does, the
    // draft is asked about once, before any tab goes or any other question
    // is put; Cancel leaves every tab as it was.
    let control = window(frame).and_then(|w| w.tabs.iter().position(|t| t.is_control_room()));
    let takes_control = match scope {
        Scope::Others => control.is_some_and(|i| ids[i] != anchor),
        Scope::Right => control.is_some_and(|i| i > at),
        Scope::This => false,
    };
    if takes_control && !crate::control_room::may_close_control_room(frame) {
        wlogf!(frame, "[close] around tab {:?}: the control room is kept for its unsaved work", anchor);
        return false;
    }
    let subject = match scope {
        Scope::This => Subject::Tab,
        Scope::Others => Subject::OtherTabs,
        Scope::Right => Subject::RightTabs,
    };
    let Some(going) = crate::close_scope::decide(scope, at, &busy, || ask(frame, subject)) else {
        // not-gated: the condition is the event -- one dialog was shown and
        // the person said no. Silence here is tabs that were not kept.
        wlogf!(frame, "[close] {} around tab {:?} kept", subject.log_key(), anchor);
        return false;
    };
    wlogf!(frame, "[close] {} around tab {:?}: closing {} tab(s)", subject.log_key(), anchor, going.len());
    for i in going {
        // One at a time through the single-tab close, which also closes the
        // window when the last tab goes and keeps the active index valid.
        close_tab(frame, ids[i]);
    }
    if scope == Scope::Others {
        // The one that stays is the one the person was looking at.
        activate_tab(frame, anchor);
    }
    true
}

/// The keyboard's `close_tab` action, on the window's thread: resolve the
/// mode against the tab in front **now**, then `close_tabs_asking`.
///
/// `mode` is `ghostty_action_close_tab_mode_e`; anything this build does not
/// know is treated as `this`, which is what the op it replaces did.
pub fn close_tab_mode_asking(frame: HWND, mode: i32) {
    use crate::close_scope::Scope;
    let scope = match mode {
        CLOSE_TAB_OTHER => Scope::Others,
        CLOSE_TAB_RIGHT => Scope::Right,
        _ => Scope::This,
    };
    let anchor = window(frame).and_then(|w| w.tabs.get(w.active).map(|t| t.id));
    match anchor {
        Some(anchor) => {
            close_tabs_asking(frame, anchor, scope);
        }
        None => wlogf!(frame, "[close] close_tab mode={} with no tab in front; nothing to close", mode),
    }
}

/// Close several terminals of one stack after asking **once**, if any of
/// them has something running (task 1583; macOS's `polterCloseStacked`):
/// a tab's «Close Others», «Close to the Right», «Close to the Left».
/// False when the person said no and nothing was closed.
pub fn close_members_asking(frame: HWND, members: &[PaneId]) -> bool {
    let surfaces: Vec<usize> = {
        let Some(win) = window(frame) else { return false };
        win.tabs.iter().flat_map(|t| t.panes().iter()).filter(|p| members.contains(&p.id)).map(|p| p.surface).collect()
    };
    let busy = surfaces.iter().any(|s| surface_needs_confirm(*s));
    if busy && !ask(frame, Subject::Pane) {
        wlogf!(frame, "[close] stacked {:?} kept", members);
        return false;
    }
    for id in members {
        post_op(frame, Op::ClosePane(*id), "stack close");
    }
    wlogf!(frame, "[close] stacked {:?} closing (asked={})", members, busy);
    true
}

/// Close one pane **after asking**, for the path where the core already
/// answered the question and the host is only carrying it.
pub fn close_pane_asking(frame: HWND, id: PaneId) {
    // The core asks only about a close the person asked for. Asked of the
    // terminal the control room is showing, what closes is the control
    // room's tab: the terminal goes home with its program running, and
    // there is nothing to ask about (`lend::close_of`).
    let on_loan = window(frame).is_some_and(|w| w.shown_on_loan().is_some_and(|l| l.pane == id));
    match polter_control_room::lend::close_of(on_loan, true) {
        polter_control_room::lend::CloseOf::TheControlRoom => {
            let room = window(frame).and_then(|w| w.tabs.get(w.active).map(|t| t.id));
            wlogf!(frame, "[close] pane {} is shown in the control room: closing the control room's tab instead; the terminal goes home", id);
            if let Some(room) = room {
                close_tab(frame, room);
            }
            return;
        }
        polter_control_room::lend::CloseOf::ThePane => {}
    }
    if !ask(frame, Subject::Pane) {
        wlogf!(frame, "[close] pane {} kept", id);
        return;
    }
    post_op(frame, Op::ClosePane(id), "close_surface confirmed");
}

pub fn close_tab(frame: HWND, id: TabId) {
    // **The safety net for a direct caller** (task 3492): the asking
    // entries above have already put the question; this one catches a route
    // that reaches the removal without them. Cancel leaves the tab.
    if is_control_room_tab(frame, id) && !crate::control_room::may_close_control_room(frame) {
        wlogf!(frame, "[close] control room tab {:?} kept: unsaved work", id);
        return;
    }
    let idx = {
        window(frame).and_then(|w| w.tabs.iter().position(|t| t.id == id))
    };
    let Some(idx) = idx else { return };
    destroy_tab_at(frame, idx);
    if count(frame) == 0 {
        wlogf!(frame, "[tab] last tab closed");
        // Through the one point, so every route leaves the same record the
        // window's own X does -- and it **destroys** the window, which the
        // direct `window_finished` call that used to be here never did: it
        // recorded the window as finished and left it on the screen. See
        // `winid::close_window_now`.
        crate::winid::close_window_now(frame);
        return;
    }
    set_active(frame, active_index(frame));
}

/// Record the snapshot a pane was just saved under -- see `Pane::scrollback`.
/// A pane that has gone since the save started is nothing to record on.
pub fn set_scrollback_slot(frame: HWND, pane: PaneId, slot: crate::journal::Journaled) {
    let Some(mut win) = window(frame) else { return };
    for t in win.tabs.iter_mut() {
        if let Some(p) = t.panes_mut().iter_mut().find(|p| p.id == pane) {
            p.scrollback = Some(slot);
            return;
        }
    }
}

/// The tab most recently added to `frame`: the last one.
pub fn last_tab_id(frame: HWND) -> Option<TabId> {
    window(frame).and_then(|w| w.tabs.last().map(|t| t.id))
}

/// Every terminal tab of a window, in the order of the strip: its id, the
/// title the strip shows, how many panes it has, and whether it is the one
/// showing. What "Save as Project" lists.
pub fn terminal_tabs_of(frame: HWND) -> Vec<(TabId, String, usize, bool)> {
    window(frame)
        .map(|w| {
            w.tabs
                .iter()
                .enumerate()
                .filter(|(_, t)| t.terminal().is_some())
                .map(|(at, t)| (t.id, t.title.clone(), t.panes().len(), at == w.active))
                .collect()
        })
        .unwrap_or_default()
}

/// The title the strip shows for a tab, wherever it is; empty for a tab
/// that is nowhere any more.
// window-free: keyed by a tab's id, which is unique in the process
pub fn title_of_tab(id: TabId) -> String {
    with_windows(|ws| ws.iter().flat_map(|w| w.tabs.iter()).find(|t| t.id == id).map(|t| t.title.clone())).unwrap_or_default()
}

/// The name somebody gave a tab -- by hand, through `set_tab_title` or
/// `set_surface_title`, or put back -- wherever it is; `None` for a tab
/// nobody named, or one that is nowhere any more. **Not the title the strip
/// shows**, which for a tab nobody named is the program's: that is not a
/// name a project puts back (task 1722).
// window-free: keyed by a tab's id, which is unique in the process
pub fn chosen_name_of_tab(id: TabId) -> Option<String> {
    with_windows(|ws| ws.iter().flat_map(|w| w.tabs.iter()).find(|t| t.id == id).and_then(|t| t.title_override.as_ref().map(|p| p.text.clone())))
}

/// How many panes the tab `id` has, wherever it is; zero for one that is
/// nowhere any more (task 1714: "Replace…" says how many it replaces with).
// window-free: keyed by a tab's id, which is unique in the process
pub fn panes_of_tab(id: TabId) -> usize {
    with_windows(|ws| ws.iter().flat_map(|w| w.tabs.iter()).find(|t| t.id == id).map_or(0, |t| t.panes().len()))
}

/// The tab the terminal the core names `key` is in, and its window.
// window-free: keyed by a terminal's id, which is unique in the process
pub fn tab_of_terminal(key: &str) -> Option<(HWND, TabId)> {
    // The surfaces first, then the question to the core with the lock gone.
    let panes: Vec<(isize, TabId, usize)> = with_windows(|ws| {
        ws.iter()
            .flat_map(|w| w.tabs.iter().flat_map(move |t| t.panes().iter().map(move |p| (w.frame, t.id, p.surface))))
            .collect()
    });
    panes
        .into_iter()
        .find(|(_, _, s)| *s != 0 && rules::key(unsafe { (api().surface_poltergeist_id)(*s as Surface) }) == key)
        .map(|(frame, tab, _)| (HWND(frame as *mut c_void), tab))
}

/// Which window a tab is in, where it stands among that window's tabs, and
/// whether it is the one showing there. Every window is asked: a tab can be
/// moved to another, and its identity goes with it. None for a tab that is
/// nowhere any more.
pub fn locate_tab(id: TabId) -> Option<(HWND, usize, bool)> {
    with_windows(|ws| {
        ws.iter().find_map(|w| {
            let at = w.tabs.iter().position(|t| t.id == id)?;
            Some((HWND(w.frame as *mut c_void), at, at == w.active))
        })
    })
}

/// Where a tab sits right now, and how many there are.
///
/// **Resolved at the moment it is asked, never cached.** Everything that
/// prints "tab 3 of 5" goes through here, including the line printed at the
/// point an action actually runs -- that line is the only external evidence
/// that the identity travelled the whole way instead of degenerating into
/// "the current one" somewhere in the middle.
pub fn index_of(frame: HWND, id: TabId) -> Option<(usize, usize)> {
    let win = window(frame)?;
    let n = win.tabs.len();
    win.tabs.iter().position(|t| t.id == id).map(|i| (i, n))
}

/// The surface of the focused pane of **a named tab** -- not the active one.
///
/// `active_surface` is the right answer for "where typing goes" and the wrong
/// answer for everything a context menu does, because the tab that was
/// right-clicked is usually not the tab that has focus.
pub fn surface_of_tab(frame: HWND, id: TabId) -> Surface {
    let found = window(frame).and_then(|w| {
        w.tabs
            .iter()
            .find(|t| t.id == id)
            .and_then(|t| t.focused_pane())
            .map(|p| p.surface)
    });
    match found {
        Some(surface) => surface as Surface,
        None => std::ptr::null_mut(),
    }
}

/// One tab, as the UIA provider needs to see it: identity first, then the
/// things that are only true right now.
///
/// **Every field is owned, and the lock is not held when this is returned.**
/// That is the point of the type rather than a convenience: `uia.rs` must
/// call into libghostty to read the screen, and libghostty takes the core's
/// renderer lock -- so the registry lock has to be gone by then. See the lock
/// rule at the top of `uia.rs`.
pub struct TabInfo {
    pub id: TabId,
    pub title: String,
    /// The tab's focused pane. **Carried so the provider can name a pane by
    /// identity** rather than holding a `Surface` pointer across calls: a
    /// pane can be closed between one UIA call and the next, and a stale
    /// `Surface` is the one mistake here that is not recoverable.
    ///
    /// **This field answers "where is the caret", and only that.** It used to
    /// be the *only* pane a caller could see, which is how a split tab came
    /// to have one accessible document that moved from half to half as focus
    /// did; `panes` below is what a caller enumerating the tab must use.
    ///
    /// `None` for the control room's tab, which has no pane at all.
    pub pane: Option<PaneId>,
    /// **Every pane of this tab**, not just the focused one.
    ///
    /// In `Tab::panes` order, which is the order they were created in. Not
    /// the order they are laid out in, deliberately: the tree and the pane
    /// list can disagree (`layout` logs that as a BUG and hides the pane),
    /// and a list built from the tree would then be missing a window that
    /// exists. Every entry here has a real `HWND` because it came from the
    /// list that owns them.
    ///
    /// **Nothing may read a position out of this.** It is a set with an
    /// order, and the order is only here so that two calls a moment apart
    /// list the same panes the same way; identity is `PaneInfo::id`.
    pub panes: Vec<PaneInfo>,
}

/// One pane of a tab, as a caller that cannot hold the lock needs to see it.
///
/// **The id and the window in one snapshot**, and that pairing is the whole
/// reason this is a struct: looked up separately, a moment apart, the two can
/// straddle a pane being closed and then describe two different panes while
/// looking like one.
///
/// **This replaces a `TabInfo::pane_hwnd` that held the focused pane's
/// window.** It was removed rather than left beside this list: it is the
/// field every rectangle in `uia.rs` used to be computed from, and leaving a
/// convenient "the pane's window" on a per-tab struct is leaving the way back
/// into the defect open.
pub struct PaneInfo {
    pub id: PaneId,
    pub hwnd: isize,
}

/// Every tab of one window, and which of them is active.
///
/// The twin of `strip_snapshot`, which the strip uses to paint. Kept
/// separate rather than widened because the strip's version is called on
/// every `WM_PAINT` and has no business growing a field for a caller that
/// runs when a screen reader asks.
pub fn tab_infos(frame: HWND) -> (Vec<TabInfo>, usize) {
    match window(frame) {
        Some(w) => (
            w.tabs
                .iter()
                .map(|t| TabInfo {
                    id: t.id,
                    // The name the user gave wins over the one the program
                    // announced -- the same precedence the strip paints with.
                    title: t
                        .title_override
                        .as_ref()
                        .map(|p| p.text.clone())
                        .unwrap_or_else(|| t.title.clone()),
                    pane: t.focused(),
                    panes: t
                        .panes()
                        .iter()
                        .map(|p| PaneInfo { id: p.id, hwnd: p.hwnd })
                        .collect(),
                })
                .collect(),
            w.active,
        ),
        None => (Vec::new(), 0),
    }
}

/// Resolve a `(frame, tab, pane)` triple to a live surface, or null.
///
/// **All three have to still agree**, which is what makes this different
/// from `surface_of_pane`: a pane id is unique in the process, so looking it
/// up alone would happily answer for a pane that has since been moved into
/// another window -- and the UIA provider would then read window 2's
/// terminal while claiming to be window 1's. Checking the whole triple is
/// how "this element is gone" stays distinguishable from "this element now
/// means something else".
///
/// A null return is the provider's cue to answer `UIA_E_ELEMENTNOTAVAILABLE`.
/// **Not an empty string**: a terminal that has been closed and a terminal
/// showing nothing are different facts, and a screen reader that is told the
/// second one will sit reading a blank document that no longer exists.
pub fn surface_of_tab_pane(frame: HWND, tab: TabId, pane: PaneId) -> Surface {
    let found = window(frame).and_then(|w| {
        w.tabs
            .iter()
            .find(|t| t.id == tab)
            .and_then(|t| t.panes().iter().find(|p| p.id == pane))
            .map(|p| p.surface)
    });
    match found {
        Some(surface) => surface as Surface,
        None => std::ptr::null_mut(),
    }
}

/// Every terminal of a tab -- in the tree's order, each place's whole stack
/// -- with its surface and the title it shows (the tab's when it has none of
/// its own). Empty for a tab that has gone or holds no terminal. What the
/// tab menu's «Copy Terminal ID» lists (task 1643).
pub fn terminals_of_tab(frame: HWND, tab: TabId) -> Vec<(Surface, String)> {
    let Some(win) = window(frame) else { return Vec::new() };
    let Some(t) = win.tabs.iter().find(|t| t.id == tab) else { return Vec::new() };
    let Some(term) = t.terminal() else { return Vec::new() };
    term.tree
        .members()
        .iter()
        .filter_map(|id| term.panes.iter().find(|p| p.id == *id))
        .map(|p| (p.surface as Surface, p.title.clone().unwrap_or_else(|| t.title.clone())))
        .collect()
}

/// Send a core binding action to a **named tab's** surface.
///
/// The twin of `crate::binding`, which sends to whichever surface has focus.
/// A menu that was opened on tab 3 and dispatches through `crate::binding`
/// acts on tab 1, silently, and looks entirely correct while doing it.
pub fn binding_on_tab(frame: HWND, id: TabId, name: &str) -> bool {
    let s = surface_of_tab(frame, id);
    if s.is_null() {
        return false;
    }
    unsafe { (api().surface_binding_action)(s, name.as_ptr(), name.len()) }
}

/// Close every tab except one, **named by identity**.
///
/// **Named by identity, never "the active tab".** A menu can be opened on a
/// tab that does not have focus, and an agent works in a background tab; both
/// name the tab they mean. The keyboard's `close_tab:other` resolves "the tab
/// in front" once, on the window's thread, and then comes here by identity
/// too (`close_tabs_asking`).
///
/// ⚠️ **Does not ask.** A person's gesture reaches this through
/// `close_tabs_asking`; `Op::PoltergeistClose` (an agent's) calls it directly,
/// and whether that should ask is undecided (issue #24).
pub fn close_other_tabs(frame: HWND, id: TabId) {
    let victims: Vec<usize> = {
        let Some(win) = window(frame) else { return };
        let keep = win.tabs.iter().position(|t| t.id == id);
        match keep {
            None => return,
            Some(keep) => (0..win.tabs.len()).rev().filter(|i| *i != keep).collect(),
        }
    };
    for i in victims {
        destroy_tab_at(frame, i);
    }
    set_active(frame, 0);
    logf!("[tab] closed all but {:?}; count now {}", id, count(frame));
}

/// Close every tab to the right of one, **named by identity**. Same reason.
pub fn close_tabs_right_of(frame: HWND, id: TabId) {
    // **The control room to the right is a draft too** (task 3492).
    let takes_control = window(frame)
        .and_then(|w| {
            w.tabs.iter().position(|t| t.id == id).map(|at| {
                w.tabs.iter().skip(at + 1).any(|t| t.is_control_room())
            })
        })
        .unwrap_or(false);
    if takes_control && !crate::control_room::may_close_control_room(frame) {
        wlogf!(frame, "[close] tabs to the right of {:?}: the control room is kept for its unsaved work", id);
        return;
    }
    let victims: Vec<usize> = {
        let Some(win) = window(frame) else { return };
        match win.tabs.iter().position(|t| t.id == id) {
            None => return,
            Some(at) => (at + 1..win.tabs.len()).rev().collect(),
        }
    };
    let n = victims.len();
    for i in victims {
        destroy_tab_at(frame, i);
    }
    set_active(frame, active_index(frame).min(count(frame).saturating_sub(1)));
    logf!("[tab] closed {} tabs right of {:?}; count now {}", n, id, count(frame));
}

/// Record the working directory the core reported for a surface.
///
/// **Keyed on the surface the action was targeted at, never on the active
/// tab.** A background tab's shell changes directory as freely as the focused
/// one; writing every `pwd` onto whichever tab is in front would quietly give
/// tab A's directory to tab B, and the only place it would ever show is a
/// reopened tab landing somewhere the user never was.
// window-free: keyed by surface, which is unique in the process
pub fn set_cwd_for_surface(surface: Surface, cwd: String) -> bool {
    let key = surface as usize;
    // **Every window, because a surface names itself.** The lookup key is
    // globally unique, so searching all windows is not a widening of scope --
    // it is the same question asked where the answer can now be.
    let landed = with_windows_mut(|ws| {
        for win in ws.iter_mut() {
            if apply_pane_cwd(&mut win.tabs, key, &cwd) {
                return true;
            }
        }
        false
    });
    if landed {
        crate::project_session::note(polter_projects::autosave::Change::PaneDetail);
        return true;
    }
    // No tab yet: it is still being built. Held until `create_tab` collects it.
    let mut st = shared();
    st.pending_cwd.retain(|(s, _)| *s != key);
    st.pending_cwd.push((key, cwd));
    false
}

/// Take whatever `pwd` arrived for a surface before its tab existed.
fn take_pending_cwd(surface: usize) -> Option<String> {
    let mut st = shared();
    let at = st.pending_cwd.iter().position(|(s, _)| *s == surface)?;
    Some(st.pending_cwd.remove(at).1)
}

/// The pure decision `set_cwd_for_surface` delegates to: find the pane with
/// this surface among `tabs`, and record `cwd` on *that pane* -- not only on
/// its tab. Returns whether a pane was found.
///
/// `tab.cwd` is still written too, unconditionally, exactly as before this
/// field existed -- see `Pane::cwd`'s doc comment for why neither the field
/// nor its callers change: `reopen.rs` (a single pane) still wants "wherever
/// this tab was last", and this only adds the fact that a project (many
/// panes, each its own directory) needs and did not have anywhere to go.
fn apply_pane_cwd(tabs: &mut [Tab], surface: usize, cwd: &str) -> bool {
    for tab in tabs.iter_mut() {
        if let Some(pane) = tab.panes_mut().iter_mut().find(|p| p.surface == surface) {
            pane.cwd = Some(cwd.to_string());
            tab.cwd = Some(cwd.to_string());
            return true;
        }
    }
    false
}

/// A live pane's own last-reported directory, or `None` if it never reported
/// one. **This is what task 533's project save reads** -- `Tab::cwd` cannot
/// answer this question for any pane but whichever reported most recently.
// window-free: a scan over every window, for a `PaneId`, which `take_id` hands out
// once per process
pub fn cwd_of_pane(id: PaneId) -> Option<String> {
    with_windows(|ws| {
        ws.iter()
            .flat_map(|w| w.tabs.iter())
            .flat_map(|t| t.panes().iter())
            .find(|p| p.id == id)
            .and_then(|p| p.cwd.clone())
    })
}

/// Take whatever `history_filename` arrived for a surface before its `Pane`
/// existed. Mirrors `take_pending_cwd`; see `pending_history`'s doc comment
/// on `State` for why this one, unlike `pwd`, has no later chance to land if
/// missed here.
fn take_pending_history(surface: usize) -> Option<String> {
    let mut st = shared();
    let at = st.pending_history.iter().position(|(s, _)| *s == surface)?;
    Some(st.pending_history.remove(at).1)
}

/// Record the command-history handle the core reported for a surface, once,
/// at surface creation. Mirrors `set_cwd_for_surface`'s two outcomes (found
/// live, or held pending until `create_pane` collects it) with one
/// difference: there is no tab-level field to also write, because there was
/// nothing at tab granularity to preserve here in the first place (see
/// `Pane::history`'s doc comment).
// window-free: keyed by surface, which is unique in the process
pub fn set_history_filename_for_surface(surface: Surface, filename: String) -> bool {
    let key = surface as usize;
    let landed = with_windows_mut(|ws| {
        for win in ws.iter_mut() {
            for tab in win.tabs.iter_mut() {
                if let Some(pane) = tab.panes_mut().iter_mut().find(|p| p.surface == key) {
                    pane.history = Some(filename.clone());
                    return true;
                }
            }
        }
        false
    });
    if landed {
        return true;
    }
    let mut st = shared();
    st.pending_history.retain(|(s, _)| *s != key);
    st.pending_history.push((key, filename));
    false
}

/// A live pane's own command-history handle, or `None` if it never got one
/// (history capture is off by default -- see `Config.ShellIntegrationFeatures`
/// -- so this is the common case, not a bug). Mirrors `cwd_of_pane`; this is
/// what task 533's project save reads for `SavedLeaf::history`.
// window-free: a scan over every window, for a `PaneId`, which `take_id` hands out
// once per process
pub fn history_of_pane(id: PaneId) -> Option<String> {
    with_windows(|ws| {
        ws.iter()
            .flat_map(|w| w.tabs.iter())
            .flat_map(|t| t.panes().iter())
            .find(|p| p.id == id)
            .and_then(|p| p.history.clone())
    })
}

/// Teach `reopen.rs` how to build a tab. Called once, at startup.
///
/// **The stack is `reopen.rs`'s and tab creation is this file's**, and this
/// is the one line where they meet. The first version of this kept a second
/// stack here -- the same fact stored twice, and the two already disagreed
/// about the bound (20 there, 10 here) before either had run once.
pub fn install_reopen_opener() {
    crate::reopen::set_opener(|frame, e| {
        post_op(
            frame,
            Op::ReopenTab {
                cwd: e.cwd.clone(),
                title: e.chosen_title.clone(),
                index: e.index,
            },
            "reopen stack",
        );
        true
    });
}

/// Record a `poltergeist_pane` against **the surface it was sent for**
/// (task 1700): the colour set on it, whether workers may start in it, and
/// the flag its tab draws for it. `false` when no pane shows that surface --
/// the core's first word on a terminal arrives from inside `surface_new`,
/// before there is one, and says the defaults a new pane starts with.
///
/// **Not believed while the pane waits for its hand-back**: then it is the
/// core speaking before it was told, and the pane keeps "not told yet"
/// (`PaneMarks`). The flag is believed either way -- it is the core's own
/// fact about who is at work, nothing a project hands back.
// window-free: keyed by surface, which is unique in the process
pub fn set_pane_for_surface(surface: Surface, color: polter_projectfile::PaneColor, workers: polter_projectfile::Workers, flag: Flag) -> PaneTold {
    let key = surface as usize;
    let told = with_windows_mut(|ws| {
        for win in ws.iter_mut() {
            for tab in win.tabs.iter_mut() {
                if let Some(pane) = tab.panes_mut().iter_mut().find(|p| p.surface == key) {
                    pane.marks.flag = flag;
                    if !pane.marks.waiting.accept() {
                        return PaneTold::NotBelieved;
                    }
                    let changed = pane.marks.color != Some(color) || pane.marks.workers != Some(workers);
                    pane.marks.color = Some(color);
                    pane.marks.workers = Some(workers);
                    return PaneTold::Kept { frame: win.frame, changed };
                }
            }
        }
        PaneTold::NoPane
    });
    if let PaneTold::Kept { frame, changed } = told {
        if changed {
            crate::project_session::note(polter_projects::autosave::Change::PaneDetail);
        }
        // The tab's dots and the pane's badge are drawn from this; an edge
        // gained or lost moves the terminal.
        let frame = HWND(frame as *mut _);
        if changed {
            crate::pane_frames::colours_changed(frame);
        }
        unsafe {
            let _ = InvalidateRect(Some(frame), None, false);
        }
    }
    told
}

/// What became of a `poltergeist_pane`: what the log line says.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PaneTold {
    /// No pane shows that surface (yet).
    NoPane,
    /// The pane waits for its hand-back; only the flag was taken.
    NotBelieved,
    Kept { frame: isize, changed: bool },
}

/// Hand back to the core what a pane restored from a project had marked on
/// it (`pane-color-interface.md` §7.2), **after** the pane has been put in
/// its tab and no lock is held: the core answers each action at once, from
/// inside the call, and the answer has to find the pane.
///
/// The pane stops waiting first, so that answer is believed; it is the first
/// word that is.
// window-free: keyed by surface, which is unique in the process
pub fn hand_back(made: &[(usize, polter_projects::handback::Marks)]) {
    for (surface, marks) in made {
        let stopped = with_windows_mut(|ws| {
            ws.iter_mut().flat_map(|w| w.tabs.iter_mut()).find_map(|t| t.panes_mut().iter_mut().find(|p| p.surface == *surface).map(|p| {
                p.marks.waiting = polter_projects::handback::Waiting::No;
            }))
        });
        if stopped.is_none() {
            // process-wide: a pane made a moment ago and gone already.
            plogf!("[pane] hand-back: surface {:#x} has no pane any more; nothing handed back", surface);
            continue;
        }
        for action in marks.actions() {
            let ok = unsafe { (api().surface_binding_action)(*surface as Surface, action.as_ptr(), action.len()) };
            // not-gated: once per mark per restored pane, and a refusal here
            // is a colour or a shield the project had and the terminal has not.
            // process-wide: keyed by surface; the pane's window is not asked
            // for one line.
            plogf!("[pane] hand-back {} surface {:#x} ok={}", action, surface, ok);
        }
    }
}

/// The marks of the pane showing `surface`, wherever it is.
// window-free: keyed by surface, which is unique in the process
pub fn pane_marks_for_surface(surface: Surface) -> Option<PaneMarks> {
    let key = surface as usize;
    with_windows(|ws| ws.iter().flat_map(|w| w.tabs.iter()).find_map(|t| t.panes().iter().find(|p| p.surface == key).map(|p| p.marks)))
}

/// The marks of every pane of a tab, in **reading order** -- the tree's
/// order, left and top first, a stack's members in their order -- with the
/// pane's own title (`pane-color-interface.md` §4). What the tab's dots and
/// their tooltip are drawn from.
pub fn pane_marks_of_tab(frame: HWND, id: TabId) -> Vec<(PaneMarks, String)> {
    let Some(w) = window(frame) else { return Vec::new() };
    let Some(tab) = w.tabs.iter().find(|t| t.id == id) else { return Vec::new() };
    let Some(term) = tab.terminal() else { return Vec::new() };
    // Each place in tree order; a stack is its members, in their order.
    term.tree
        .members()
        .into_iter()
        .filter_map(|pid| term.panes.iter().find(|p| p.id == pid))
        .map(|p| (p.marks, p.title.clone().unwrap_or_default()))
        .collect()
}

/// What Poltergeist has made of a tab: `(role, shielded)`.
pub fn tab_mark(frame: HWND, id: TabId) -> Mark {
    window(frame)
        .and_then(|w| {
            w.tabs.iter().find(|t| t.id == id).map(|t| Mark {
                role: t.role,
                shielded: t.shielded,
                held: t.held,
                may_authorise: t.may_authorise,
                worker_mentions: t.worker_mentions,
                workers_refused: t.focused_pane().is_some_and(|p| p.marks.workers == Some(polter_projectfile::Workers::Refused)),
            })
        })
        .unwrap_or_default()
}

/// What Poltergeist has made of one terminal, as a set of **named** fields.
///
/// **It was a tuple until a fifth bit arrived, and that is the whole reason
/// this type exists.** The readers destructured positionally, and one of them
/// said `Some((.., a)) if a` -- `..` binds the *last* element, so widening the
/// tuple moved that read from `may_authorise` to the new field. It still
/// compiled. A permission granted to a supervisor would have been drawn from
/// a different bit entirely, and nothing anywhere would have said so.
///
/// Named fields make that failure impossible rather than unlikely: a reader
/// that wants the permission asks for `may_authorise`, and a sixth bit cannot
/// move what it reads.
#[derive(Clone, Copy, Default, PartialEq, Eq, Debug)]
pub struct Mark {
    /// 0 none, 1 supervisor, 2 watched.
    pub role: u8,
    pub shielded: bool,
    pub held: bool,
    pub may_authorise: bool,
    pub worker_mentions: bool,
    /// The person has said no worker is to be started in this terminal
    /// (task 1700). **The pane's**, from its `poltergeist_pane`, not the
    /// tab's: not told yet reads as not refused -- it is a tick, and the
    /// core is what refuses.
    pub workers_refused: bool,
}

/// What Poltergeist has made of the terminal in a **particular surface**.
///
/// Exported so that nothing else has to keep its own copy of this. The mark
/// arrives once, as an action, and every consumer that cached it separately
/// would be a second place for it to be right -- which is the shape that has
/// gone wrong four times tonight (the menu's target, the close batch, the
/// mark's landing tab, and the button width), each time by two stores of one
/// fact drifting apart with nothing to report it.
// window-free: keyed by surface, which is unique in the process
pub fn mark_for_surface(surface: Surface) -> Option<Mark> {
    let key = surface as usize;
    // Every window: a surface is unique in the process, so the window it is
    // in is an answer rather than a parameter.
    with_windows(|ws| {
        ws.iter()
            .flat_map(|w| w.tabs.iter())
            .find(|t| t.panes().iter().any(|p| p.surface == key))
            .map(|t| Mark {
                role: t.role,
                shielded: t.shielded,
                held: t.held,
                may_authorise: t.may_authorise,
                worker_mentions: t.worker_mentions,
                workers_refused: t.panes().iter().any(|p| p.surface == key && p.marks.workers == Some(polter_projectfile::Workers::Refused)),
            })
    })
}

/// The windows of the panes whose terminal is shielded, for a screenshot an
/// agent takes: what is in them must not be in the picture.
///
/// **The shielded panes, not every pane of a tab that has one.** A mark is
/// about one terminal. This used to go by `Tab::shielded`, which a mark for
/// any pane of the tab sets, so with two panes side by side and one of them
/// shielded both were painted black -- the agent's own terminal included
/// (the test machine, 94bf0b56a: `redacted` held both rectangles).
///
/// Wherever the pane is. Whether it is on screen is the caller's to ask of
/// the window itself; whether something covers it is deliberately asked by
/// nobody (screenshot.md §10.1).
// window-free: a scan over every window, on purpose -- the question is about
// all of them
pub fn shielded_pane_hwnds() -> Vec<isize> {
    with_windows(|ws| shielded_hwnds_of(ws.iter().flat_map(|w| w.tabs.iter())))
}

/// `shielded_pane_hwnds` over the tabs it is given.
fn shielded_hwnds_of<'a>(tabs: impl Iterator<Item = &'a Tab>) -> Vec<isize> {
    tabs.flat_map(|t| t.panes().iter()).filter(|p| p.shielded == Some(true)).map(|p| p.hwnd).filter(|h| *h != 0).collect()
}

/// Record on the pane showing `surface` what its own mark says: whether
/// its terminal is shielded and whether it is the supervisor. `false` when
/// no pane of `tab` shows it.
///
/// **The shield is not believed while the pane waits for its hand-back**
/// (`PaneMarks::waiting`): what the core says then is from before it was
/// told, and a project save would write it over the file.
fn mark_pane(tab: &mut Tab, surface: usize, shielded: bool, supervisor: bool) -> bool {
    match tab.panes_mut().iter_mut().find(|p| p.surface == surface) {
        Some(pane) => {
            if pane.marks.waiting.accept() {
                if pane.shielded != Some(shielded) {
                    crate::project_session::note(polter_projects::autosave::Change::PaneDetail);
                }
                pane.shielded = Some(shielded);
            }
            pane.marks.supervisor = supervisor;
            true
        }
        None => false,
    }
}

/// The persona half of the mark for one surface.
///
/// `None` is a **third state**: no mark carrying a persona has reached this
/// tab. It is not "no persona chosen" -- the core says that with a null `key`
/// inside a persona that is always present -- and the menu draws the two
/// differently, so collapsing them here would collapse them on screen.
// window-free: keyed by surface, which is unique in the process
pub fn persona_for_surface(surface: Surface) -> Option<crate::personas::TabPersona> {
    let key = surface as usize;
    with_windows(|ws| {
        ws.iter()
            .flat_map(|w| w.tabs.iter())
            .find(|t| t.panes().iter().any(|p| p.surface == key))
            .and_then(|t| t.persona.clone())
    })
}

/// Record the persona half of a mark against **the surface it was sent for**,
/// for the same reason `set_mark_for_surface` does.
// window-free: keyed by surface, which is unique in the process
pub fn set_persona_for_surface(
    surface: Surface,
    persona: Option<crate::personas::TabPersona>,
) -> bool {
    let key = surface as usize;
    with_windows_mut(|ws| {
        for win in ws.iter_mut() {
            for tab in win.tabs.iter_mut() {
                if tab.panes().iter().any(|p| p.surface == key) {
                    tab.persona = persona;
                    return true;
                }
            }
        }
        false
    })
}

/// Record a `poltergeist_mark` against **the surface it was sent for**.
///
/// **The surface, not the active tab.** `set_tab_title` and its neighbours
/// queue an `Op` that lands on whichever tab is active when the queue runs,
/// which is right for a title the focused shell just set and wrong here: a
/// mark can be made on a tab that is not in front (from this very menu, or
/// from a supervisor elsewhere), and applying it to the active tab would put
/// the tick on the wrong row while looking completely normal.
// window-free: keyed by surface, which is unique in the process
pub fn set_mark_for_surface(
    surface: Surface,
    role: u8,
    shielded: bool,
    held: bool,
    may_authorise: bool,
    worker_mentions: bool,
) -> bool {
    let key = surface as usize;
    with_windows_mut(|ws| {
        for win in ws.iter_mut() {
            for tab in win.tabs.iter_mut() {
                if mark_pane(tab, key, shielded, role == 1) {
                    tab.role = role;
                    tab.shielded = shielded;
                    tab.held = held;
                    tab.may_authorise = may_authorise;
                    tab.worker_mentions = worker_mentions;
                    return true;
                }
            }
        }
        false
    })
}

/// Rename a tab **because the user said so** -- the in-place editor, the tab
/// menu's rename, or a restored name.
///
/// **This outranks the program's own title from here on.** The comment that
/// used to sit here said the opposite ("the shell can still overwrite it,
/// which is the same rule macOS follows"), and that sentence was wrong about
/// macOS: `BaseTerminalController` says of `titleOverride`, "When set, this
/// takes precedence over the computed title from the terminal." The host was
/// built to a mis-stated rule, which is why a renamed tab lost its name at the
/// next `cd`.
pub fn rename_tab(frame: HWND, id: TabId, title: String, by: NamedBy) {
    // **Whether the rename actually landed**, taken inside the block and read
    // outside it. Announcing a name that was never stored -- because the tab
    // had gone -- would tell a client to re-read a property that has not
    // changed, which is a smaller lie than the alternative but still a lie.
    let renamed = {
        if let Some(mut w) = window(frame) {
            match w.tabs.iter_mut().find(|t| t.id == id) {
                // The control room's name is fixed; nothing offers to
                // change it, and a rename that arrives anyway is refused
                // (the line is below, outside the guard).
                Some(tab) if !rules::can_be_renamed(tab.kind()) => false,
                Some(tab) => {
                    tab.title = title.clone();
                    tab.title_override = Some(PinnedTitle { text: title.clone(), by });
                    true
                }
                None => false,
            }
        } else {
            false
        }
    };
    unsafe {
        let _ = InvalidateRect(Some(frame), None, false);
    }
    // Outside the block, same rule as the other four.
    if !renamed {
        // not-gated: the condition is the event. Either the tab went, or it
        // is the control room, whose name is not anybody's to change.
        wlogf!(frame, "[tab] rename of {:?} not applied: the tab is gone, or it is the control room", id);
    }
    if renamed {
        crate::uia::tab_renamed(frame, id, &title);
        sync_caption(frame);
        // A project page's name is in its file (task 1722). The strip's
        // rename box comes straight here, not through `run_ops`'s note.
        crate::project_session::note(polter_projects::autosave::Change::PaneDetail);
    }
}

/// Take a tab's chosen name back (task 1735): it shows the title the
/// program in `surface` said last, and follows the program from here on --
/// the other half of `rename_tab`, which the core asks for with an empty
/// `set_surface_title` (the terminal's own title box, cleared).
pub fn clear_tab_name(frame: HWND, id: TabId, surface: usize) {
    let cleared = {
        if let Some(mut w) = window(frame) {
            match w.tabs.iter_mut().find(|t| t.id == id) {
                Some(tab) if tab.title_override.is_some() => {
                    tab.title_override = None;
                    let said = tab.panes().iter().find(|p| p.surface == surface).and_then(|p| p.title.clone());
                    if let Some(said) = said {
                        tab.title = said;
                    }
                    Some(tab.title.clone())
                }
                _ => None,
            }
        } else {
            None
        }
    };
    unsafe {
        let _ = InvalidateRect(Some(frame), None, false);
    }
    match cleared {
        Some(title) => {
            wlogf!(frame, "[tab] chosen name cleared on {:?}; it shows the program's {:?} again", id, title);
            crate::uia::tab_renamed(frame, id, &title);
            sync_caption(frame);
            crate::project_session::note(polter_projects::autosave::Change::PaneDetail);
        }
        // not-gated: the condition is the event.
        None => wlogf!(frame, "[tab] clear of {:?}'s name: it had none, or the tab is gone; nothing changed", id),
    }
}

/// What the window's caption says of the tab in front of `tabs`
/// (`active`): the name somebody gave it, or else the title of the terminal
/// it has the keyboard on -- in a stack, the member shown. None for the
/// control room's tab (`wintitle::set_control_room` names that) and for a
/// tab nothing has named yet.
///
/// **It follows the tab and the terminal in front** (task 1600 ③; macOS,
/// where the window is the tab and its title is the focused terminal's).
/// It was whichever terminal of the window announced a title last: brought
/// to the front of a stack, M2 left the caption saying M3, and a closed
/// tab's "C:\Users" stayed up after it had gone (#1593).
fn front_caption(tabs: &[Tab], active: usize) -> Option<String> {
    let tab = tabs.get(active)?;
    if let Some(pinned) = &tab.title_override {
        return Some(pinned.text.clone());
    }
    let term = tab.terminal()?;
    term.panes
        .iter()
        .find(|p| p.id == term.focused)
        .and_then(|p| p.title.clone())
        .or_else(|| (!tab.title.is_empty()).then(|| tab.title.clone()))
}

/// Put the tab in front's title on `frame`'s caption (`front_caption`). The
/// guard is gone before the caption is written: `SetWindowTextW` sends
/// `WM_SETTEXT` to this thread's window procedure.
pub fn sync_caption(frame: HWND) {
    let caption = window(frame).and_then(|w| front_caption(&w.tabs, w.active));
    if let Some(t) = caption {
        crate::wintitle::set_program(frame, &t);
    }
}

/// The program inside a tab announced its own title (`OSC 0` / `OSC 2`).
///
/// **Ignored while the user has given the tab a name of their own.** Every
/// `cd` in a shell sends one of these, so without the guard a name the user
/// typed survives until their next command.
/// A tab name somebody chose, and which "somebody".
///
/// ⚠️ **The two are one value on purpose.** They were nearly two fields, and
/// two fields that must agree are the shape this file has now been bitten by
/// three times -- see `rename_tab` for the tally.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PinnedTitle {
    pub text: String,
    pub by: NamedBy,
}

/// Who pinned a tab's name.
///
/// **Recorded because the log has to say it.** The line that reports a
/// program's title being turned away used to read *"the user named it"* --
/// and once a supervisor could pin a name too, that sentence was wrong in the
/// one place somebody would go to find out what happened. A reader would
/// conclude a person had done it and stop looking.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NamedBy {
    /// Typed into the rename box on the strip.
    User,
    /// Set through the `set_tab_title` action -- a keybinding, or a tool call
    /// from a supervisor naming a worker so a person can find it.
    Tool,
    /// Put back when a closed tab was reopened. Whoever chose it originally
    /// is not remembered across the close; what is remembered is that it was
    /// chosen.
    Restored,
}

impl NamedBy {
    fn describe(self) -> &'static str {
        match self {
            NamedBy::User => "the person at the keyboard named it",
            NamedBy::Tool => "it was named through the set_tab_title action",
            NamedBy::Restored => "it was named before it was closed, and the name came back",
        }
    }
}

/// What happened to a title a program announced.
///
/// **Both outcomes carry the window as well as the index**, because a title
/// arrives named by its surface and a surface can be in any window. The
/// caller draining the queue knows which window *it* is; it does not know
/// which window the title landed in, and a line that assumed they were the
/// same would report window 2's rename as window 1's -- exactly the class of
/// unreadable-but-green line the tag exists to prevent.
pub enum ShellTitle {
    /// `(frame, index in that window, how many tabs that window has)`
    Applied(isize, usize, usize),
    /// Somebody named this tab; the program does not get to rename it.
    /// `(frame, index, how many, who named it)`
    Overridden(isize, usize, usize, NamedBy),
    /// No tab owns that surface. **Distinct from the other two on purpose**:
    /// "the title went to the wrong tab" and "the title went nowhere" are
    /// different failures and used to produce the same silence.
    NoSuchSurface,
}

/// The pure decision `set_shell_title` delegates to, for the tabs of *one*
/// window: find the pane with this surface, record the pane's own title
/// unconditionally, and separately decide whether the tab's displayed title
/// changes. `None` if this window does not own the surface.
///
/// **The pane is written regardless of the override.** An override decides
/// what the *tab strip* shows; it says nothing about what this pane's own
/// program is actually called, and task 533's project save wants the
/// latter -- a saved leaf's `title` should be what the shell said, not
/// whatever the strip happened to display because a different pane in the
/// same tab had focus and a name (see `Pane::title`'s doc comment).
fn apply_pane_title(tabs: &mut [Tab], surface: usize, title: &str) -> Option<(usize, Option<NamedBy>)> {
    let idx = tabs.iter().position(|t| t.panes().iter().any(|p| p.surface == surface))?;
    let tab = &mut tabs[idx];
    // A console's first title is the path of what was started in it.
    let title = rules::shown_title(title);
    if let Some(pane) = tab.panes_mut().iter_mut().find(|p| p.surface == surface) {
        pane.title = Some(title.to_string());
    }
    if let Some(pinned) = &tab.title_override {
        return Some((idx, Some(pinned.by)));
    }
    tab.title = title.to_string();
    Some((idx, None))
}

// window-free: keyed by surface; it reports which window it landed in
fn set_shell_title(surface: usize, title: String) -> ShellTitle {
    // Every window, same reasoning as `set_cwd_for_surface`: the surface
    // names itself, so searching all of them is the same question asked
    // where the answer can now be, not a widening of scope.
    with_windows_mut(|ws| {
        for win in ws.iter_mut() {
            if let Some((idx, blocked)) = apply_pane_title(&mut win.tabs, surface, &title) {
                let (owner, n) = (win.frame, win.tabs.len());
                return match blocked {
                    Some(by) => ShellTitle::Overridden(owner, idx, n, by),
                    None => ShellTitle::Applied(owner, idx, n),
                };
            }
        }
        ShellTitle::NoSuchSurface
    })
}

/// A live pane's own last-reported shell title, or `None` if it never
/// reported one (or reported one before this field existed in the running
/// process). Mirrors `cwd_of_pane`; see `Pane::title`'s doc comment.
// window-free: a scan over every window, for a `PaneId`, which `take_id` hands out
// once per process
pub fn title_of_pane(id: PaneId) -> Option<String> {
    with_windows(|ws| {
        ws.iter()
            .flat_map(|w| w.tabs.iter())
            .flat_map(|t| t.panes().iter())
            .find(|p| p.id == id)
            .and_then(|p| p.title.clone())
    })
}

#[cfg(test)]
mod pane_metadata_tests {
    use super::*;

    fn test_pane(id: u64, surface: usize) -> Pane {
        Pane { id, hwnd: 0, surface, shielded: Some(false), marks: PaneMarks::NEW, cwd: None, title: None, history: None, scrollback: None, held: None, behind_said: false }
    }

    /// The test machine, 94bf0b56a: two panes side by side, the right one
    /// shielded, and a screenshot the left one's agent took had both painted
    /// black. A mark is about one terminal.
    #[test]
    fn only_the_shielded_pane_is_kept_out_of_an_agents_screenshot() {
        let mut left = test_pane(1, 0x10);
        left.hwnd = 0x100;
        let mut right = test_pane(2, 0x20);
        right.hwnd = 0x200;
        let mut other = test_pane(3, 0x30);
        other.hwnd = 0x300;
        let mut tabs = vec![test_tab(vec![left, right]), test_tab(vec![other])];

        assert!(shielded_hwnds_of(tabs.iter()).is_empty());
        assert!(mark_pane(&mut tabs[0], 0x20, true, false));
        assert_eq!(shielded_hwnds_of(tabs.iter()), [0x200], "the pane beside it is not shielded");
        // A mark for the other pane of the same tab, saying it is not
        // shielded, does not take the first one's away.
        assert!(mark_pane(&mut tabs[0], 0x10, false, false));
        assert_eq!(shielded_hwnds_of(tabs.iter()), [0x200]);
        assert!(mark_pane(&mut tabs[1], 0x30, true, false));
        assert_eq!(shielded_hwnds_of(tabs.iter()), [0x200, 0x300]);
        assert!(mark_pane(&mut tabs[0], 0x20, false, false));
        assert_eq!(shielded_hwnds_of(tabs.iter()), [0x300]);
        // A surface this tab does not show is not this tab's to mark.
        assert!(!mark_pane(&mut tabs[0], 0x30, false, false));
        assert_eq!(shielded_hwnds_of(tabs.iter()), [0x300]);
        // A pane with no window yet has nothing to paint over.
        tabs[1].panes_mut()[0].hwnd = 0;
        assert!(shielded_hwnds_of(tabs.iter()).is_empty());
    }

    /// A pane restored from a project with its shield on does not take the
    /// core's first word -- "not shielded", said before the shield was
    /// handed back -- and says "not told" until it has been (task 1700).
    #[test]
    fn a_pane_waiting_for_its_hand_back_does_not_believe_the_shield_is_off() {
        let marks = polter_projects::handback::Marks { shielded: true, ..polter_projects::handback::Marks::DEFAULT };
        let mut waiting = test_pane(1, 0x10);
        waiting.marks = PaneMarks::restored(marks);
        waiting.shielded = None;
        let mut tabs = vec![test_tab(vec![waiting])];
        assert!(mark_pane(&mut tabs[0], 0x10, false, true));
        assert_eq!(tabs[0].panes()[0].shielded, None, "not believed while waiting");
        assert!(tabs[0].panes()[0].marks.supervisor, "the role is the core's own and is believed");
        tabs[0].panes_mut()[0].marks.waiting = polter_projects::handback::Waiting::No;
        assert!(mark_pane(&mut tabs[0], 0x10, true, true));
        assert_eq!(tabs[0].panes()[0].shielded, Some(true));
        // And a pane restored with nothing to hand back starts told.
        assert_eq!(PaneMarks::restored(polter_projects::handback::Marks::DEFAULT), PaneMarks::NEW);
    }

    fn test_tab(panes: Vec<Pane>) -> Tab {
        Tab {
            id: TabId(0),
            body: Body::Terminal(Terminal { tree: Tree::new(), focused: 0, panes }),
            title: String::new(),
            role: 0,
            shielded: false,
            held: false,
            may_authorise: false,
            worker_mentions: false,
            persona: None,
            cwd: None,
            title_override: None,
        }
    }

    /// **The case task 533 exists to fix.** Before `Pane::cwd`, the only
    /// place a directory could be read back from was `tab.cwd` -- one field
    /// for the whole tab -- so a three-pane split in three different
    /// directories remembered only whichever pane reported last. This is
    /// the permanent, green regression test for the fix in this file; the
    /// actual red-then-green run (same setup, `tab.cwd` read swapped for
    /// `pane.cwd`) was done in a throwaway crate outside this repo, because
    /// this file cannot be built to a runnable binary on the machine this
    /// was written on, and its output is quoted in the task report rather
    /// than reproduced as a test here that would need the old, buggy
    /// `apply_pane_cwd` kept around on purpose just to fail.
    #[test]
    fn three_panes_in_three_directories_each_keep_their_own() {
        let mut tabs = vec![test_tab(vec![test_pane(1, 10), test_pane(2, 20), test_pane(3, 30)])];

        assert!(apply_pane_cwd(&mut tabs, 10, "/repo/a"));
        assert!(apply_pane_cwd(&mut tabs, 20, "/repo/b"));
        assert!(apply_pane_cwd(&mut tabs, 30, "/repo/c"));

        assert_eq!(tabs[0].panes()[0].cwd.as_deref(), Some("/repo/a"));
        assert_eq!(tabs[0].panes()[1].cwd.as_deref(), Some("/repo/b"));
        assert_eq!(tabs[0].panes()[2].cwd.as_deref(), Some("/repo/c"));

        // tab.cwd is unchanged behaviour, not this fix's job: still
        // whichever pane reported last, for `reopen.rs`'s sake.
        assert_eq!(tabs[0].cwd.as_deref(), Some("/repo/c"));
    }

    #[test]
    fn a_surface_nobody_owns_is_not_found() {
        let mut tabs = vec![test_tab(vec![test_pane(1, 10)])];
        assert!(!apply_pane_cwd(&mut tabs, 999, "/nowhere"));
    }

    /// Task 1600 ③: the caption is the tab in front's -- its name if it
    /// has one, else the title of the terminal it has the keyboard on --
    /// not whichever terminal announced a title last.
    #[test]
    fn the_caption_names_the_terminal_in_front_of_the_tab_in_front() {
        let mut tabs = vec![test_tab(vec![test_pane(1, 10), test_pane(2, 20), test_pane(3, 30)]), test_tab(vec![test_pane(4, 40)])];
        let focus = |tabs: &mut Vec<Tab>, t: usize, p: PaneId| {
            if let Some(term) = tabs[t].terminal_mut() {
                term.focused = p;
            }
        };
        focus(&mut tabs, 0, 2);
        focus(&mut tabs, 1, 4);
        apply_pane_title(&mut tabs, 10, "M1");
        apply_pane_title(&mut tabs, 20, "M2");
        apply_pane_title(&mut tabs, 30, "M3");
        apply_pane_title(&mut tabs, 40, "C:\\Users");
        // M3 spoke last; M2 has the keyboard.
        assert_eq!(front_caption(&tabs, 0).as_deref(), Some("M2"));
        focus(&mut tabs, 0, 3);
        assert_eq!(front_caption(&tabs, 0).as_deref(), Some("M3"));
        // The other tab in front: its terminal, whoever spoke last.
        apply_pane_title(&mut tabs, 10, "M1 again");
        assert_eq!(front_caption(&tabs, 1).as_deref(), Some("C:\\Users"));
        // Gone, the tab after it names the window.
        tabs.remove(1);
        assert_eq!(front_caption(&tabs, 0).as_deref(), Some("M3"));
        assert_eq!(front_caption(&tabs, 1), None);
        // A terminal that has said nothing yet: the tab's title; a name
        // somebody gave the tab outranks both.
        focus(&mut tabs, 0, 9);
        assert_eq!(front_caption(&tabs, 0).as_deref(), Some("M1 again"));
        tabs[0].title_override = Some(PinnedTitle { by: NamedBy::User, text: "my build".to_string() });
        assert_eq!(front_caption(&tabs, 0).as_deref(), Some("my build"));
    }

    /// Same case, for title: three panes running three different programs
    /// each keep the name their own shell announced, independent of
    /// whichever one the tab strip happens to be showing.
    #[test]
    fn three_panes_running_three_programs_each_keep_their_own_title() {
        let mut tabs = vec![test_tab(vec![test_pane(1, 10), test_pane(2, 20), test_pane(3, 30)])];

        assert_eq!(apply_pane_title(&mut tabs, 10, "vim"), Some((0, None)));
        assert_eq!(apply_pane_title(&mut tabs, 20, "make -j8"), Some((0, None)));
        assert_eq!(apply_pane_title(&mut tabs, 30, "ssh box"), Some((0, None)));

        assert_eq!(tabs[0].panes()[0].title.as_deref(), Some("vim"));
        assert_eq!(tabs[0].panes()[1].title.as_deref(), Some("make -j8"));
        assert_eq!(tabs[0].panes()[2].title.as_deref(), Some("ssh box"));

        // tab.title, same as tab.cwd above, is still "whichever reported
        // last" -- unchanged behaviour for the strip to show.
        assert_eq!(tabs[0].title, "ssh box");
    }

    /// The pane's own title is recorded **even when an override blocks the
    /// tab strip from showing it** -- that is exactly the case task 533
    /// needs (a user-renamed tab should not erase what the program inside
    /// each pane is actually called for the purposes of saving a project).
    #[test]
    fn an_override_blocks_the_strip_but_not_the_panes_own_title() {
        let mut tab = test_tab(vec![test_pane(1, 10)]);
        tab.title_override = Some(PinnedTitle { by: NamedBy::User, text: "my build".to_string() });
        let mut tabs = vec![tab];

        let result = apply_pane_title(&mut tabs, 10, "vim");
        assert_eq!(result, Some((0, Some(NamedBy::User))));
        assert_eq!(tabs[0].title_override.as_ref().unwrap().text, "my build");
        assert_eq!(tabs[0].panes()[0].title.as_deref(), Some("vim"));
    }
}

/// Move one tab to a position, **by identity**.
///
/// This is the primitive; the core's relative `move_tab` action resolves into
/// it. Dragging a tab will call it directly -- a drag is a state machine that
/// spans dozens of frames (`WM_LBUTTONDOWN` -> many `WM_MOUSEMOVE` ->
/// `WM_LBUTTONUP`) and any frame in between can reorder, so the thing being
/// dragged needs a name that an intervening reorder cannot invalidate. It
/// needs no queued `Op`: mouse messages already arrive on the thread that
/// owns the windows.
///
/// **The whole `Tab` moves**, and a `Tab` owns its tree, its panes and its
/// title -- there is no second array keyed by position for them to fall out
/// of step with. That is what makes "the order is right but the contents are
/// wrong" not expressible here: it is a bug of parallel arrays, and there are
/// none. The acceptance check for it (three tabs, move the first to third,
/// the contents follow) therefore tests the model, not this function.
pub fn move_tab_to(frame: HWND, id: TabId, to: usize) {
    move_tab(frame, id, to, true);
}

/// `move_tab_to`, leaving the tab that was showing the one showing: for a
/// move the person did not make (a project's pages gathered as it opens,
/// task 1796), which must not take them off the tab they are on.
pub fn move_tab_keeping_front(frame: HWND, id: TabId, to: usize) {
    move_tab(frame, id, to, false);
}

fn move_tab(frame: HWND, id: TabId, to: usize, follow: bool) {
    let moved = {
        let Some(mut win) = window(frame) else { return };
        let Some(from) = win.tabs.iter().position(|t| t.id == id) else {
            logf!("[tab] move: {:?} no longer exists", id);
            return;
        };
        let n = win.tabs.len();
        if n < 2 {
            return;
        }
        let to = to.min(n - 1);
        if to == from {
            return;
        }
        let showing = win.tabs.get(win.active).map(|t| t.id);
        let tab = win.tabs.remove(from);
        win.tabs.insert(to, tab);
        // Follow the tab that moved, not the position it left -- or, not
        // the person's move, the tab that was showing.
        win.active = if follow { to } else { showing.and_then(|s| win.tabs.iter().position(|t| t.id == s)).unwrap_or(to) };
        (from, to)
    };
    layout(frame);
    logf!("[tab] moved {:?} from {} to {}", id, moved.0, moved.1);
    // A reorder **is** a structure change: the children come back in a
    // different order, and a client holding the old order is holding a wrong
    // one. Outside the block above, for the reason written there.
    crate::uia::tabs_changed(frame);
}

/// Take one tab out of `frame` and give it a window of its own.
///
/// **The panes keep their HWNDs.** A libghostty surface is bound to one window
/// for its whole life (`Pane`'s own note says why), so a "move" that destroyed
/// and rebuilt them would be a close and a new tab wearing the moved tab's
/// name -- the shell would be a different shell, the scrollback would be gone,
/// and the only evidence would be the person's memory of what had been on
/// screen. `SetParent` moves the window Windows knows about and leaves the
/// surface bound to exactly what it was bound to.
///
/// **Refused when it is the only tab**, which is not a special case but the
/// whole of what this action means: a lone tab is already in a window of its
/// own, and the "move" would be destroying a frame and building an identical
/// one around the same panes. GTK's `moveTabToNewWindow` has the same shape;
/// what is not copied from macOS is the `NSWindow` tab-group machinery, which
/// this host has none of -- its tabs are its own strip.
///
/// Answers whether the tab ended up somewhere else.
fn move_tab_to_new_window(
    frame: HWND,
    hinst: windows::Win32::Foundation::HINSTANCE,
    id: TabId,
) -> bool {
    move_tab_out(frame, hinst, id).is_some()
}

/// `move_tab_to_new_window`, answering with the window the tab went to, so a
/// tab dragged out of its strip can put that window where it was let go.
pub fn move_tab_out(
    frame: HWND,
    hinst: windows::Win32::Foundation::HINSTANCE,
    id: TabId,
) -> Option<HWND> {
    // **Asked before the window is built and asked again after.** Building a
    // frame pumps messages, so the tab set can change underneath -- and the
    // second answer is the one that acts. The first exists so the ordinary
    // refusal does not leave an empty window on screen for the time it takes
    // to notice.
    match index_of(frame, id) {
        None => {
            wlogf!(frame, "[tab] move to new window: {:?} is not in this window", id);
            return None;
        }
        Some((_, 1)) => {
            wlogf!(
                frame,
                "[tab] move to new window: {:?} is the only tab, so it already has one",
                id
            );
            return None;
        }
        Some(_) => {}
    }

    let Some(dest) = crate::create_frame_secondary(hinst) else {
        wlogf!(frame, "[tab] move to new window: no frame created; {:?} stays put", id);
        return None;
    };

    // Everything that has to happen while nothing else can look: the tab
    // leaves one window's list and joins the other's, in one critical section,
    // so there is no instant in which it is in both or in neither.
    let moved: Option<(Vec<isize>, usize)> = with_windows_mut(|ws| {
        let src = ws.iter().position(|w| w.frame == frame.0 as isize)?;
        let at = ws[src].tabs.iter().position(|t| t.id == id)?;
        if ws[src].tabs.len() < 2 {
            return None;
        }
        let tab = ws[src].tabs.remove(at);
        if ws[src].active >= ws[src].tabs.len() && !ws[src].tabs.is_empty() {
            ws[src].active = ws[src].tabs.len() - 1;
        }
        // Every child window the tab owns moves with it: a terminal tab's
        // panes, or the control room's one panel.
        let hwnds: Vec<isize> = match &tab.body {
            Body::Terminal(t) => t.panes.iter().map(|p| p.hwnd).collect(),
            Body::ControlRoom(r) => vec![r.hwnd],
        };
        let n = ws[src].tabs.len();
        let Some(dst) = ws.iter().position(|w| w.frame == dest.0 as isize) else {
            // The frame was made but never registered. Put the tab back
            // rather than leave it referenced by nothing -- its panes are
            // still alive and still children of `frame`.
            ws[src].tabs.insert(at, tab);
            return None;
        };
        ws[dst].tabs.push(tab);
        ws[dst].active = 0;
        Some((hwnds, n))
    });

    let Some((hwnds, left)) = moved else {
        wlogf!(
            frame,
            "[tab] move to new window: {:?} could not be handed over; closing the empty frame",
            id
        );
        crate::winid::close_window_now(dest);
        return None;
    };

    // **Outside the guard**, because `SetParent` sends `WM_*` to both windows'
    // procedures on this thread and every one of them wants the same lock.
    for h in &hwnds {
        let pane = HWND(*h as *mut c_void);
        if let Err(e) = unsafe { SetParent(pane, Some(dest)) } {
            // Not fatal and not hidden: the pane is now a child of one window
            // while the model says the other, which is a state worth a line
            // even though the layout below will put it right or leave it
            // invisible.
            wlogf!(dest, "[tab] move to new window: SetParent failed for pane {:?}: {e:?}", h);
        }
    }

    // The two windows can be on displays with different DPI, and the core
    // learns about scale only when it is told (`WM_DPICHANGED` is the other
    // teller). Without this the moved terminal renders at the old window's
    // scale in the new one: legible, wrongly sized, and with nothing in any
    // log to say why.
    let (from_scale, to_scale) = (scale_of(frame), scale_of(dest));
    if from_scale != to_scale {
        let surfaces: Vec<usize> = window(dest)
            .and_then(|w| w.tabs.first().map(|t| t.panes().iter().map(|p| p.surface).collect()))
            .unwrap_or_default();
        for s in surfaces {
            unsafe {
                (api().surface_set_content_scale)(s as Surface, to_scale, to_scale);
            }
        }
        wlogf!(dest, "[tab] move to new window: content scale {} -> {}", from_scale, to_scale);
    }

    layout(frame);
    set_active(frame, active_index(frame));
    layout(dest);
    set_active(dest, 0);
    crate::uia::tabs_changed(frame);
    crate::uia::tabs_changed(dest);
    // The control room, or the terminal it was showing, may now be in the
    // other window: a terminal is shown only from a tab of the control
    // room's own.
    crate::control_room::request_sync();
    wlogf!(
        frame,
        "[tab] moved {:?} out to {}; {} tab(s) left here",
        id,
        crate::winid::tag(dest),
        left
    );
    Some(dest)
}

/// What a pane being moved left behind it, worked out under the lock and
/// acted on after it.
struct PaneMoved {
    hwnd: isize,
    surface: usize,
    /// The tab it came out of, when that tab has no pane left.
    emptied: Option<TabId>,
}

/// Where the keyboard goes when `gone`, which had it, leaves `before`
/// (now `after`): the terminal that takes its place when it was the shown
/// one of a stack (Swift's `stackSuccessor`), otherwise the first pane in
/// tree order -- as good a choice as any, and at least deterministic.
pub fn successor(before: &Tree, after: &Tree, gone: PaneId) -> PaneId {
    let stacked = before.stack_of(gone).map(|s| s.members.clone()).unwrap_or_default();
    stacked
        .into_iter()
        .filter(|m| *m != gone)
        .find_map(|m| after.shown_for(m))
        .or_else(|| after.shown_panes().first().copied())
        .unwrap_or(0)
}

/// Take `pane` out of whichever tab of `ws[si]` has it. **Refused, with the
/// model untouched, when `must_stay_split` and its tab is not split** -- a
/// pane alone in its tab does not leave for a window of its own.
///
/// ⚠️ A pane stacked behind another is taken out of its stack and nothing
/// on screen moves; the shown one of a stack is followed in its place by the
/// next of the stack (`Tree::remove`, task 1583).
fn take_pane(ws: &mut [WindowState], si: usize, pane: PaneId, must_stay_split: bool) -> Result<(Pane, Option<TabId>), &'static str> {
    let st = ws[si].tabs.iter().position(|t| t.pane(pane).is_some()).ok_or("no tab in that window has it")?;
    let tab_id = ws[si].tabs[st].id;
    let term = ws[si].tabs[st].terminal_mut().ok_or("its tab is not a terminal's")?;
    // Alone is one terminal in the tab: a place of one stack is not split
    // and holds several (task 1583).
    if must_stay_split && term.tree.len() < 2 {
        return Err("it is alone in its tab");
    }
    let pos = term.panes.iter().position(|p| p.id == pane).ok_or("its tab does not list it")?;
    let p = term.panes.remove(pos);
    let before = term.tree.clone();
    term.tree = term.tree.remove(pane);
    if term.focused == pane {
        term.focused = successor(&before, &term.tree, pane);
    }
    Ok((p, term.panes.is_empty().then_some(tab_id)))
}

/// Move `pane` next to `onto`, on the side `dir` says: in the same tab, in
/// another tab of its window, or into another window (task 1549, the macOS
/// host's `splitDidDrop`).
///
/// **The pane keeps its window and its surface**, for the reason
/// `move_tab_to_new_window` gives: a move that rebuilt it would be a close
/// and a new terminal. Across windows the window is re-parented.
///
/// A tab the pane leaves empty goes; a window left with no tab closes.
/// Answers whether the pane moved.
pub fn move_pane(src: HWND, pane: PaneId, dst: HWND, onto: PaneId, dir: NewSplit) -> bool {
    let moved: Result<Option<PaneMoved>, &'static str> = with_windows_mut(|ws| {
        let si = ws.iter().position(|w| w.frame == src.0 as isize).ok_or("its window is gone")?;
        let di = ws.iter().position(|w| w.frame == dst.0 as isize).ok_or("the window it was let go over is gone")?;
        let st = ws[si].tabs.iter().position(|t| t.pane(pane).is_some()).ok_or("no tab in its window has it")?;
        let dt = ws[di].tabs.iter().position(|t| t.pane(onto).is_some()).ok_or("the pane it was let go on is gone")?;
        let dst_tab = ws[di].tabs[dt].id;
        if si == di && st == dt {
            let term = ws[si].tabs[st].terminal_mut().ok_or("its tab is not a terminal's")?;
            term.tree = term.tree.moving(pane, onto, dir).map_err(|_| "the tree refused the move")?;
            term.focused = pane;
            ws[si].active = st;
            return Ok(None);
        }
        // Into the other tree first: if that refuses, nothing has moved.
        let into = ws[di].tabs[dt].terminal().ok_or("the tab it was let go on is not a terminal's")?.tree.insert(pane, onto, dir).map_err(|_| "the target tree refused it")?;
        let (p, emptied) = take_pane(ws, si, pane, false)?;
        let (hwnd, surface) = (p.hwnd, p.surface);
        // Found again by identity: the source tab is still there (it is
        // taken away below, after the lock), so no index has moved, but the
        // rule here is that a tab is named, never counted.
        let dt = ws[di].tabs.iter().position(|t| t.id == dst_tab).ok_or("the tab it was let go on is gone")?;
        let Some(term) = ws[di].tabs[dt].terminal_mut() else { return Err("the tab it was let go on is not a terminal's") };
        term.tree = into;
        term.panes.push(p);
        term.focused = pane;
        ws[di].active = dt;
        Ok(Some(PaneMoved { hwnd, surface, emptied }))
    });
    let moved = match moved {
        Ok(m) => m,
        Err(why) => {
            wlogf!(src, "[drag] pane {} not moved onto {}: {}", pane, onto, why);
            return false;
        }
    };
    let Some(m) = moved else {
        wlogf!(src, "[drag] pane {} moved {:?} of pane {} in its tab", pane, dir, onto);
        crate::project_session::note(polter_projects::autosave::Change::Layout);
        layout(src);
        focus_active(src);
        crate::uia::tabs_changed(src);
        return true;
    };
    if src != dst {
        rehome_pane(src, dst, m.hwnd, m.surface);
    }
    wlogf!(src, "[drag] pane {} moved {:?} of pane {} in {}", pane, dir, onto, crate::winid::tag(dst));
    settle_after_move(src, dst, m.emptied);
    true
}

/// Put `pane` into the stack of the place `place` shows, at tab `index`, in
/// front: a terminal let go on a stack's strip (task 1583; macOS's
/// `polterDrop(_:onStackOf:at:)`). One of that same stack is moved along it
/// (`index` counts the tab itself; `panestack::reorder_to`); one from
/// elsewhere -- this tab, another tab, another window -- joins there and
/// leaves where it was the way a dragged pane always has. A place of one
/// becomes a stack of two. Answers whether anything changed.
pub fn stack_member_into(src: HWND, pane: PaneId, dst: HWND, place: PaneId, index: usize) -> bool {
    let moved: Result<Option<PaneMoved>, &'static str> = with_windows_mut(|ws| {
        let si = ws.iter().position(|w| w.frame == src.0 as isize).ok_or("its window is gone")?;
        let di = ws.iter().position(|w| w.frame == dst.0 as isize).ok_or("the window it was let go over is gone")?;
        let st = ws[si].tabs.iter().position(|t| t.pane(pane).is_some()).ok_or("no tab in its window has it")?;
        let dt = ws[di].tabs.iter().position(|t| t.pane(place).is_some()).ok_or("the place it was let go on is gone")?;
        let dst_tab = ws[di].tabs[dt].id;
        if si == di && st == dt {
            let term = ws[si].tabs[st].terminal_mut().ok_or("its tab is not a terminal's")?;
            let same = term.tree.stack_of(place).is_some_and(|s| s.members.contains(&pane));
            if same {
                let from = term.tree.stack_of(place).and_then(|s| s.members.iter().position(|m| *m == pane)).unwrap_or(0);
                let Some(to) = polter_control_room::panestack::reorder_to(from, index) else { return Err("let go where it already is") };
                term.tree = term.tree.reordering(pane, to).map_err(|_| "the tree refused the move")?;
                return Ok(None);
            }
            if place == pane {
                return Err("let go on its own place");
            }
            let without = term.tree.removing_member(pane).map_err(|_| "the tree refused to let it go")?;
            // Taking it out may have changed what the place shows.
            let target = without.shown_for(place).ok_or("the place went with it")?;
            term.tree = without.stacking_at(pane, target, index).map_err(|_| "the tree refused the stack")?;
            term.focused = pane;
            ws[si].active = st;
            return Ok(None);
        }
        // Into the other tree first: if that refuses, nothing has moved.
        let into = ws[di].tabs[dt].terminal().ok_or("the tab it was let go on is not a terminal's")?.tree.stacking_at(pane, place, index).map_err(|_| "the target tree refused it")?;
        let (p, emptied) = take_pane(ws, si, pane, false)?;
        let (hwnd, surface) = (p.hwnd, p.surface);
        let dt = ws[di].tabs.iter().position(|t| t.id == dst_tab).ok_or("the tab it was let go on is gone")?;
        let Some(term) = ws[di].tabs[dt].terminal_mut() else { return Err("the tab it was let go on is not a terminal's") };
        term.tree = into;
        term.panes.push(p);
        term.focused = pane;
        ws[di].active = dt;
        Ok(Some(PaneMoved { hwnd, surface, emptied }))
    });
    let moved = match moved {
        Ok(m) => m,
        Err(why) => {
            wlogf!(src, "[drag] pane {} not stacked onto place {} at {}: {}", pane, place, index, why);
            return false;
        }
    };
    let Some(m) = moved else {
        wlogf!(src, "[drag] pane {} stacked onto place {} at tab {} in its tab", pane, place, index);
        crate::project_session::note(polter_projects::autosave::Change::Layout);
        layout(src);
        focus_active(src);
        crate::uia::tabs_changed(src);
        return true;
    };
    if src != dst {
        rehome_pane(src, dst, m.hwnd, m.surface);
    }
    wlogf!(src, "[drag] pane {} stacked onto place {} at tab {} in {}", pane, place, index, crate::winid::tag(dst));
    settle_after_move(src, dst, m.emptied);
    true
}

/// Whether the tab `id` of `src` may go into the pane `onto` of `dst`, and
/// why not: `polter_split_tree::drag::tab_into_pane_refusal`, asked of the
/// windows as they are now. None for a pane or tab that has gone too.
pub fn tab_into_pane_refusal(src: HWND, id: TabId, dst: HWND, onto: PaneId) -> Result<(), &'static str> {
    use polter_split_tree::drag::{tab_into_pane_refusal as rule, TabIntoPane};
    let (room, lent, own) = {
        let Some(win) = window(src) else { return Err("its window is gone") };
        let Some(tab) = win.tabs.iter().find(|t| t.id == id) else { return Err("it is not in its window any more") };
        let room = match tab.kind() {
            Kind::ControlRoom => true,
            Kind::Terminal => false,
        };
        let lent = win.shown_on_loan().is_some_and(|l| tab.pane(l.pane).is_some());
        (room, lent, tab.pane(onto).is_some())
    };
    let gone = window(dst).is_none_or(|w| !w.tabs.iter().any(|t| t.pane(onto).is_some()));
    if gone {
        return Err("the pane it is over is gone");
    }
    match rule(room, lent, own) {
        None => Ok(()),
        Some(TabIntoPane::ControlRoom) => Err("it is the control room's tab, which holds no terminal"),
        Some(TabIntoPane::Lent) => Err("a terminal of it is on the control room's side"),
        Some(TabIntoPane::OwnTab) => Err("the pane is its own"),
    }
}

/// Every terminal of the window tab `id` made one new place beside the pane
/// `onto`, on the side `dir` says, stacked and showing the one the tab had
/// the keyboard on (task 1583; macOS's `giveTerminals(to:beside:zone:)`,
/// task 1558). The tab's splits are not kept. The tab goes; a window left
/// with no tab closes. Answers whether it went in.
pub fn tab_into_pane(src: HWND, id: TabId, dst: HWND, onto: PaneId, dir: NewSplit) -> bool {
    if let Err(why) = tab_into_pane_refusal(src, id, dst, onto) {
        wlogf!(src, "[drag] tab {:?} not put into pane {}: {}", id, onto, why);
        return false;
    }
    let moved: Result<(Vec<isize>, Vec<usize>, PaneId), &'static str> = with_windows_mut(|ws| {
        let si = ws.iter().position(|w| w.frame == src.0 as isize).ok_or("its window is gone")?;
        let di = ws.iter().position(|w| w.frame == dst.0 as isize).ok_or("the window it was let go over is gone")?;
        let at = ws[si].tabs.iter().position(|t| t.id == id).ok_or("it is not in its window any more")?;
        let dt = ws[di].tabs.iter().position(|t| t.pane(onto).is_some()).ok_or("the pane it was let go on is gone")?;
        let dst_tab = ws[di].tabs[dt].id;
        let (from_tree, shown) = {
            let term = ws[si].tabs[at].terminal().ok_or("it holds no terminal")?;
            let shown = term.tree.shown_for(term.focused).or_else(|| term.tree.shown_panes().first().copied()).ok_or("it has no terminal")?;
            (term.tree.clone(), shown)
        };
        // Into the other tree first: if that refuses, nothing has moved.
        let into = ws[di].tabs[dt].terminal().ok_or("the tab it was let go on is not a terminal's")?.tree.inserting_tab(&from_tree, shown, onto, dir).map_err(|_| "the target tree refused it")?;
        let front = ws[si].tabs.get(ws[si].active).map(|t| t.id);
        let tab = ws[si].tabs.remove(at);
        ws[si].active = front.and_then(|f| ws[si].tabs.iter().position(|t| t.id == f)).unwrap_or(at.min(ws[si].tabs.len().saturating_sub(1)));
        let term = match tab.body {
            Body::Terminal(t) => t,
            // Refused above (`tab_into_pane_refusal`); the tab is gone from
            // its window by now, so this would lose it.
            Body::ControlRoom(_) => return Err("it holds no terminal"),
        };
        let hwnds: Vec<isize> = term.panes.iter().map(|p| p.hwnd).collect();
        let surfaces: Vec<usize> = term.panes.iter().map(|p| p.surface).collect();
        let dt = ws[di].tabs.iter().position(|t| t.id == dst_tab).ok_or("the tab it was let go on is gone")?;
        let Some(dterm) = ws[di].tabs[dt].terminal_mut() else { return Err("the tab it was let go on is not a terminal's") };
        dterm.tree = into;
        dterm.panes.extend(term.panes);
        dterm.focused = shown;
        ws[di].active = dt;
        Ok((hwnds, surfaces, shown))
    });
    let (hwnds, surfaces, shown) = match moved {
        Ok(m) => m,
        Err(why) => {
            wlogf!(src, "[drag] tab {:?} not put into pane {}: {}", id, onto, why);
            return false;
        }
    };
    if src != dst {
        for h in &hwnds {
            if let Err(e) = unsafe { SetParent(HWND(*h as *mut c_void), Some(dst)) } {
                wlogf!(dst, "[drag] SetParent failed for {:?}: {e:?}", h);
            }
        }
        let (from, to) = (scale_of(src), scale_of(dst));
        if from != to {
            for s in &surfaces {
                unsafe { (api().surface_set_content_scale)(*s as Surface, to, to) };
            }
        }
    }
    crate::project_session::tab_left(id);
    wlogf!(src, "[drag] tab {:?} put into pane {} {:?} in {}: {} terminal(s), showing {}", id, onto, dir, crate::winid::tag(dst), hwnds.len(), shown);
    crate::project_session::note(polter_projects::autosave::Change::Pages);
    if src != dst {
        // absence: means it was not reached -- the window it left still has a tab, and stays.
        if count(src) == 0 {
            wlogf!(src, "[drag] its only tab left; closing the window");
            crate::winid::close_window_now(src);
        } else {
            set_active(src, active_index(src));
            crate::uia::tabs_changed(src);
        }
    }
    set_active(dst, active_index(dst));
    crate::uia::tabs_changed(dst);
    unsafe {
        let _ = SetForegroundWindow(dst);
    }
    focus_active(dst);
    crate::control_room::request_sync();
    true
}

/// Give a pane's window to another frame, and tell its surface the scale
/// there.
fn rehome_pane(src: HWND, dst: HWND, hwnd: isize, surface: usize) {
    if let Err(e) = unsafe { SetParent(HWND(hwnd as *mut c_void), Some(dst)) } {
        wlogf!(dst, "[drag] SetParent failed for pane window {:?}: {e:?}", hwnd);
    }
    let (from, to) = (scale_of(src), scale_of(dst));
    if from != to {
        unsafe { (api().surface_set_content_scale)(surface as Surface, to, to) };
        wlogf!(dst, "[drag] content scale {} -> {}", from, to);
    }
}

/// After a pane left `src` for `dst`: the tab it emptied goes, a window left
/// with none closes, and both are laid out again with the pane focused.
fn settle_after_move(src: HWND, dst: HWND, emptied: Option<TabId>) {
    if let Some(tab) = emptied {
        retire_emptied_tab(src, tab);
    }
    forget_a_loan_that_went(src);
    crate::project_session::note(polter_projects::autosave::Change::Layout);
    if src != dst {
        // absence: means it was not reached -- the window it left still has a tab, and stays.
        if count(src) == 0 {
            wlogf!(src, "[drag] its last pane left; closing the window");
            crate::winid::close_window_now(src);
        } else {
            set_active(src, active_index(src));
            crate::uia::tabs_changed(src);
        }
    }
    set_active(dst, active_index(dst));
    crate::uia::tabs_changed(dst);
    unsafe {
        let _ = SetForegroundWindow(dst);
    }
    focus_active(dst);
    crate::control_room::request_sync();
}

/// Take back a tab that was made for something that then failed -- a
/// project's page whose layout was refused (task 1597): its panes are freed
/// and it goes, **as if it had never been made**. Not `close_tab`: nothing
/// was closed by anybody, so it is not remembered for reopening, and the
/// window is left to the caller, which knows whether it made that too.
pub fn retract_tab(frame: HWND, id: TabId) {
    // What its panes held of a project's snapshots: written to by none of
    // them, since nothing is journaled before the page is built (task 1609)
    // -- counted, so the log says the files were left alone, and a pane
    // that was journaled after all says so.
    let (doomed, held, journaled): (Vec<(PaneId, isize, usize)>, usize, usize) = {
        let Some(mut win) = window(frame) else { return };
        let Some(at) = win.tabs.iter().position(|t| t.id == id) else { return };
        let front = win.tabs.get(win.active).map(|t| t.id);
        let tab = win.tabs.remove(at);
        win.active = front.and_then(|f| win.tabs.iter().position(|t| t.id == f)).unwrap_or(at.min(win.tabs.len().saturating_sub(1)));
        (
            tab.panes().iter().map(|p| (p.id, p.hwnd, p.surface)).collect(),
            tab.panes().iter().filter(|p| p.held.is_some()).count(),
            tab.panes().iter().filter(|p| p.scrollback.is_some()).count(),
        )
    };
    for (pane, hwnd, surface) in &doomed {
        free_pane(*pane, *hwnd, *surface);
    }
    wlogf!(
        frame,
        "[tab] {:?} taken back: {} pane(s) freed, {} tab(s) left; {} snapshot(s) it was restored from left as they were, {} journaled",
        id,
        doomed.len(),
        count(frame),
        held,
        journaled
    );
    if count(frame) > 0 {
        set_active(frame, active_index(frame));
    }
    crate::uia::tabs_changed(frame);
}

/// The page tab `id` of `frame` holds has been built whole: every pane in it
/// made from a project's snapshot is journaled there from now on
/// (`journal::begin`, task 1609). Answers how many.
///
/// ⚠️ **The core is asked outside the window lock** (`journal::start`): the
/// held slots are taken out under it, asked for with it dropped, and put
/// back on the panes that are still there.
pub fn begin_journals(frame: HWND, id: TabId) -> usize {
    let held: Vec<crate::journal::Held> = {
        let Some(mut win) = window(frame) else { return 0 };
        let Some(tab) = win.tabs.iter_mut().find(|t| t.id == id) else { return 0 };
        tab.panes_mut().iter_mut().filter_map(|p| p.held.take()).collect()
    };
    let begun: Vec<(PaneId, crate::journal::Journaled)> = held.into_iter().map(|h| (h.pane(), crate::journal::begin(h))).collect();
    let n = begun.len();
    if let Some(mut win) = window(frame) {
        if let Some(tab) = win.tabs.iter_mut().find(|t| t.id == id) {
            for (pane, j) in begun {
                if let Some(p) = tab.panes_mut().iter_mut().find(|p| p.id == pane) {
                    p.scrollback = Some(j);
                }
            }
        }
    }
    n
}

/// Take away a tab that a move left with no pane. **Not `destroy_tab_at`**:
/// there is nothing to free, and the tab is not *closed* -- what was in it
/// is still open somewhere else, so it is not remembered for reopening, and
/// its project is not saved one last time with nothing in it.
fn retire_emptied_tab(frame: HWND, id: TabId) {
    let gone = {
        let Some(mut win) = window(frame) else { return };
        let Some(at) = win.tabs.iter().position(|t| t.id == id) else { return };
        let front = win.tabs.get(win.active).map(|t| t.id);
        win.tabs.remove(at);
        win.active = front.and_then(|f| win.tabs.iter().position(|t| t.id == f)).unwrap_or(at.min(win.tabs.len().saturating_sub(1)));
        true
    };
    if gone {
        crate::project_session::tab_left(id);
        wlogf!(frame, "[drag] tab {:?} has no pane left; taken away", id);
    }
}

/// Give `pane` a window of its own, its top left at `at` on the screen
/// (`ghosttySurfaceDragEndedNoTarget`). **Only from a tab that is split**;
/// a pane alone in its tab already has one.
pub fn pane_to_new_window(src: HWND, pane: PaneId, at: windows::Win32::Foundation::POINT, hinst: windows::Win32::Foundation::HINSTANCE) -> bool {
    let split = window(src).is_some_and(|w| w.tabs.iter().any(|t| t.pane(pane).is_some() && t.terminal().is_some_and(|x| x.tree.len() > 1)));
    if !split {
        wlogf!(src, "[drag] pane {} not given a window: it is alone in its tab", pane);
        return false;
    }
    let Some(dest) = crate::create_frame_secondary(hinst) else {
        wlogf!(src, "[drag] pane {} not given a window: no frame was created", pane);
        return false;
    };
    // Taken before the lock: `take_id` takes it too.
    let tab_id = TabId(take_id());
    let may_authorise = may_authorise_until_marked();
    let moved: Result<PaneMoved, &'static str> = with_windows_mut(|ws| {
        let si = ws.iter().position(|w| w.frame == src.0 as isize).ok_or("its window is gone")?;
        let title = ws[si].tabs.iter().find(|t| t.pane(pane).is_some()).map(|t| t.title.clone()).unwrap_or_default();
        let di = ws.iter().position(|w| w.frame == dest.0 as isize).ok_or("the new window was never registered")?;
        let (p, emptied) = take_pane(ws, si, pane, true)?;
        let (hwnd, surface) = (p.hwnd, p.surface);
        let cwd = p.cwd.clone();
        let own = p.title.clone();
        ws[di].tabs.push(Tab {
            id: tab_id,
            body: Body::Terminal(Terminal { tree: Tree::with_pane(pane), panes: vec![p], focused: pane }),
            title: own.unwrap_or(title),
            role: 0,
            shielded: false,
            held: false,
            may_authorise,
            worker_mentions: false,
            persona: None,
            cwd,
            title_override: None,
        });
        ws[di].active = 0;
        Ok(PaneMoved { hwnd, surface, emptied })
    });
    let m = match moved {
        Ok(m) => m,
        Err(why) => {
            wlogf!(src, "[drag] pane {} not given a window: {}; closing the empty one", pane, why);
            crate::winid::close_window_now(dest);
            return false;
        }
    };
    rehome_pane(src, dest, m.hwnd, m.surface);
    place_at(dest, at);
    wlogf!(src, "[drag] pane {} given a window of its own: {}", pane, crate::winid::tag(dest));
    settle_after_move(src, dest, m.emptied);
    true
}

/// Make `pane` a tab of its own in `dst`'s strip at `index`, in front (a
/// pane let go in a gap of a strip, task 1557). From a split tab it leaves
/// the tree; a pane alone in its tab takes its tab along, as a tab dragged
/// there would (`TabStripDrop` on macOS refuses only its own strip, and the
/// rule says so before this is reached). A window left with no tab closes.
pub fn pane_to_new_tab(src: HWND, pane: PaneId, dst: HWND, index: usize) -> bool {
    let alone = window(src).and_then(|w| w.tabs.iter().find(|t| t.pane(pane).is_some()).map(|t| (t.id, t.terminal().is_some_and(|x| x.tree.len() < 2))));
    match alone {
        None => {
            wlogf!(src, "[drag] pane {} not made a tab: no tab in its window has it", pane);
            return false;
        }
        Some((id, true)) => return move_tab_to_window(src, id, dst, index),
        Some((_, false)) => {}
    }
    let tab_id = TabId(take_id());
    let may_authorise = may_authorise_until_marked();
    let moved: Result<PaneMoved, &'static str> = with_windows_mut(|ws| {
        let si = ws.iter().position(|w| w.frame == src.0 as isize).ok_or("its window is gone")?;
        let di = ws.iter().position(|w| w.frame == dst.0 as isize).ok_or("the window it was let go over is gone")?;
        let title = ws[si].tabs.iter().find(|t| t.pane(pane).is_some()).map(|t| t.title.clone()).unwrap_or_default();
        let (p, emptied) = take_pane(ws, si, pane, true)?;
        let (hwnd, surface) = (p.hwnd, p.surface);
        let cwd = p.cwd.clone();
        let own = p.title.clone();
        let index = index.min(ws[di].tabs.len());
        ws[di].tabs.insert(
            index,
            Tab {
                id: tab_id,
                body: Body::Terminal(Terminal { tree: Tree::with_pane(pane), panes: vec![p], focused: pane }),
                title: own.unwrap_or(title),
                role: 0,
                shielded: false,
                held: false,
                may_authorise,
                worker_mentions: false,
                persona: None,
                cwd,
                title_override: None,
            },
        );
        ws[di].active = index;
        Ok(PaneMoved { hwnd, surface, emptied })
    });
    let m = match moved {
        Ok(m) => m,
        Err(why) => {
            wlogf!(src, "[drag] pane {} not made a tab in {}: {}", pane, crate::winid::tag(dst), why);
            return false;
        }
    };
    if src != dst {
        rehome_pane(src, dst, m.hwnd, m.surface);
    }
    wlogf!(src, "[drag] pane {} made a tab of its own in {} at {}", pane, crate::winid::tag(dst), index);
    crate::project_session::note(polter_projects::autosave::Change::Pages);
    settle_after_move(src, dst, m.emptied);
    true
}

/// Put a window's top left at a point on the screen, keeping its size,
/// then inside the work area of the screen that point is on.
pub fn place_at(frame: HWND, at: windows::Win32::Foundation::POINT) {
    unsafe {
        let _ = SetWindowPos(frame, None, at.x, at.y, 0, 0, SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
    }
    // Inside the work area of the screen it was let go on (task 1600 ④).
    crate::session::clamp_onto_a_monitor(frame, Some(at));
}

/// Move tab `id` of `src` into `dst`'s strip at `index` (a tab dragged onto
/// another window). A window left with no tab closes. Answers whether it
/// moved.
pub fn move_tab_to_window(src: HWND, id: TabId, dst: HWND, index: usize) -> bool {
    if src == dst {
        move_tab_to(src, id, index);
        return true;
    }
    let moved: Result<(Vec<isize>, Vec<usize>), &'static str> = with_windows_mut(|ws| {
        let si = ws.iter().position(|w| w.frame == src.0 as isize).ok_or("its window is gone")?;
        let di = ws.iter().position(|w| w.frame == dst.0 as isize).ok_or("the window it was let go over is gone")?;
        let at = ws[si].tabs.iter().position(|t| t.id == id).ok_or("it is not in its window any more")?;
        let front = ws[si].tabs.get(ws[si].active).map(|t| t.id);
        let tab = ws[si].tabs.remove(at);
        ws[si].active = front.and_then(|f| ws[si].tabs.iter().position(|t| t.id == f)).unwrap_or(at.min(ws[si].tabs.len().saturating_sub(1)));
        let hwnds: Vec<isize> = match &tab.body {
            Body::Terminal(t) => t.panes.iter().map(|p| p.hwnd).collect(),
            Body::ControlRoom(r) => vec![r.hwnd],
        };
        let surfaces: Vec<usize> = tab.panes().iter().map(|p| p.surface).collect();
        let index = index.min(ws[di].tabs.len());
        ws[di].tabs.insert(index, tab);
        ws[di].active = index;
        Ok((hwnds, surfaces))
    });
    let (hwnds, surfaces) = match moved {
        Ok(m) => m,
        Err(why) => {
            wlogf!(src, "[drag] tab {:?} not moved to {}: {}", id, crate::winid::tag(dst), why);
            return false;
        }
    };
    for h in &hwnds {
        if let Err(e) = unsafe { SetParent(HWND(*h as *mut c_void), Some(dst)) } {
            wlogf!(dst, "[drag] SetParent failed for {:?}: {e:?}", h);
        }
    }
    let (from, to) = (scale_of(src), scale_of(dst));
    if from != to {
        for s in surfaces {
            unsafe { (api().surface_set_content_scale)(s as Surface, to, to) };
        }
    }
    wlogf!(src, "[drag] tab {:?} moved into {} at {}", id, crate::winid::tag(dst), index);
    crate::project_session::note(polter_projects::autosave::Change::Pages);
    // absence: means it was not reached -- the window it left still has a tab, and stays.
    if count(src) == 0 {
        wlogf!(src, "[drag] its only tab left; closing the window");
        crate::winid::close_window_now(src);
    } else {
        set_active(src, active_index(src));
        crate::uia::tabs_changed(src);
    }
    set_active(dst, active_index(dst));
    crate::uia::tabs_changed(dst);
    unsafe {
        let _ = SetForegroundWindow(dst);
    }
    crate::control_room::request_sync();
    true
}

/// Any terminal's surface in the application, null when there is none. For
/// an app-scoped action, which any of them performs alike.
// window-free: any terminal in the process will do; that is the point
pub fn any_surface() -> Surface {
    let found = with_windows(|ws| {
        ws.iter()
            .flat_map(|w| w.tabs.iter())
            .flat_map(|t| t.panes().iter())
            .map(|p| p.surface)
            .find(|s| *s != 0)
    });
    match found {
        Some(s) => s as Surface,
        None => std::ptr::null_mut(),
    }
}

/// Every terminal's surface in every window, collected so the caller can
/// call into the core **after** the registry lock is released (task 1778's
/// colour scheme: each call comes back as a reload request).
// window-free: every surface in the process is the answer being asked for
pub fn all_surfaces() -> Vec<Surface> {
    with_windows(|ws| {
        ws.iter()
            .flat_map(|w| w.tabs.iter())
            .flat_map(|t| t.panes().iter())
            .map(|p| p.surface)
            .filter(|s| *s != 0)
            .map(|s| s as Surface)
            .collect()
    })
}

/// Do one of the host's own actions on `frame`: what a key, a menu row or a
/// palette entry asks for when there is no terminal in front to ask the
/// core through (`polter_control_room::reach`).
///
/// **On the window's thread.** Each arm goes where the same action from a
/// terminal ends up: the tab ops through the queue, closing through the
/// paths that ask.
pub fn perform_hosted(frame: HWND, what: polter_control_room::reach::Host, from: &'static str) {
    use polter_control_room::reach::Host;
    match what {
        Host::GotoTab(n) => post_op(frame, Op::GotoTab(n.min(i32::MAX as u32) as i32), from),
        Host::LastTab => post_op(frame, Op::GotoTab(GOTO_TAB_LAST), from),
        Host::NextTab => post_op(frame, Op::GotoTab(GOTO_TAB_NEXT), from),
        Host::PreviousTab => post_op(frame, Op::GotoTab(GOTO_TAB_PREVIOUS), from),
        Host::NewTab => post_op(frame, Op::NewTab(None), from),
        // The tab in front, asking first if anything in it would be lost --
        // for the control room's own tab nothing would.
        Host::CloseTab => {
            crate::winid::close_requested(frame, crate::winid::CloseVia::Menu);
            close_tab_mode_asking(frame, CLOSE_TAB_THIS);
        }
        // The window's own close, so it asks exactly as its X does.
        Host::CloseWindow => unsafe {
            let _ = PostMessageW(Some(frame), WM_CLOSE, WPARAM(0), LPARAM(0));
        },
        Host::NewWindow => post_op(frame, Op::NewWindow, from),
        Host::CommandPalette => crate::palette::request_toggle(Some(frame)),
        Host::ControlRoom => post_op(frame, Op::ToggleControlRoom, from),
    }
}

/// Where the terminal the core names `key` is: its window and its pane.
// window-free: keyed by a terminal's id, which is unique in the process
pub fn place_of_terminal(key: &str) -> Option<(HWND, PaneId)> {
    // The surfaces first, then the question to the core with the lock gone.
    let panes: Vec<(isize, PaneId, usize)> = with_windows(|ws| {
        ws.iter()
            .flat_map(|w| w.tabs.iter().flat_map(|t| t.panes().iter()).map(move |p| (w.frame, p.id, p.surface)))
            .collect()
    });
    panes
        .into_iter()
        .find(|(_, _, s)| *s != 0 && rules::key(unsafe { (api().surface_poltergeist_id)(*s as Surface) }) == key)
        .map(|(frame, pane, _)| (HWND(frame as *mut c_void), pane))
}

/// A pane has just been freed. If it was the one on loan to the control
/// room, the loan names nothing now: it is dropped here, at once, so that
/// nothing between this and the control room's own reckoning can go
/// looking for a pane that is gone -- and the control room is told to
/// reckon again (`lend`'s "its home went").
fn forget_a_loan_that_went(frame: HWND) {
    let went = match window(frame) {
        Some(mut win) => match win.lent {
            Some(lent) if !win.tabs.iter().flat_map(|t| t.panes().iter()).any(|p| p.id == lent.pane) => {
                win.lent = None;
                true
            }
            Some(_) | None => false,
        },
        None => false,
    };
    if went {
        wlogf!(frame, "[control-room] the pane on loan was closed; the loan is dropped");
    }
    crate::control_room::request_sync();
}

/// Put a pane of this window on loan to the control room, or take the loan
/// away (`None`). The keyboard starts on the list. Only the model changes;
/// the caller lays the window out.
pub fn set_lent(frame: HWND, pane: Option<PaneId>) {
    if let Some(mut win) = window(frame) {
        let keyboard = match (win.lent, pane) {
            // The same pane again keeps where the keyboard was.
            (Some(was), Some(now)) if was.pane == now => was.keyboard,
            _ => false,
        };
        win.lent = pane.map(|pane| Lent { pane, keyboard });
    }
}

/// The control room's panel took the keyboard: it is on the list, not in
/// the terminal shown beside it.
pub fn keyboard_on_the_list(frame: HWND) {
    if let Some(mut win) = window(frame) {
        if let Some(lent) = win.lent {
            win.lent = Some(Lent { keyboard: false, ..lent });
        }
    }
}

/// Whether the control room of this window is showing a terminal right now.
pub fn shows_lent(frame: HWND) -> bool {
    window(frame).is_some_and(|w| w.shown_on_loan().is_some())
}

/// The tab "Save as Project" saves: the one in front, or -- with the
/// control room in front -- the tab of the terminal it is showing. Which of
/// the two, or neither, is `rules::project_tab`; this only finds the tab.
pub fn tab_saved_as_project(frame: HWND) -> Option<TabId> {
    let w = window(frame)?;
    let front = w.tabs.get(w.active)?;
    let lent = w.shown_on_loan();
    match rules::project_tab(front.kind(), lent.is_some()) {
        rules::ProjectTab::Front => Some(front.id),
        rules::ProjectTab::OfTheLentTerminal => {
            let pane = lent?.pane;
            w.tabs.iter().find(|t| t.panes().iter().any(|p| p.id == pane)).map(|t| t.id)
        }
        rules::ProjectTab::None => None,
    }
}

/// Whether the terminal the control room of this window is showing has the
/// keyboard.
pub fn keyboard_in_lent(frame: HWND) -> bool {
    window(frame).is_some_and(|w| w.shown_on_loan().is_some_and(|l| l.keyboard))
}

/// Every control-room tab in the application, as `(frame, tab)`.
///
/// **There is at most one, and this is how that is known rather than
/// assumed**: it is looked for across every window each time, under the one
/// lock, instead of being remembered in a variable that a moved or closed
/// tab would leave pointing at nothing.
// window-free: the control room is one per process; finding which window
// holds it is the question
pub fn control_rooms() -> Vec<(HWND, TabId)> {
    with_windows(|ws| {
        let mut found = Vec::new();
        for w in ws.iter() {
            for t in w.tabs.iter() {
                match t.kind() {
                    Kind::Terminal => {}
                    Kind::ControlRoom => found.push((HWND(w.frame as *mut c_void), t.id)),
                }
            }
        }
        found
    })
}

/// `toggle_poltergeist_control_room`, on the window's thread: what
/// `rules::trigger` says, done.
fn toggle_control_room(frame: HWND, hinst: windows::Win32::Foundation::HINSTANCE) {
    let open = control_rooms();
    match rules::trigger(open.len()) {
        rules::Trigger::Select => select_control_room(frame, &open),
        rules::Trigger::OpenAsFirstTab => {
            let sh = strip_h(scale_of(frame));
            let Some(bounds) = content_bounds(frame, sh) else {
                wlogf!(frame, "[control-room] not opened: this window has no content area yet");
                return;
            };
            let tab_id = TabId(take_id());
            let Some(panel) = crate::control_room::create(frame, hinst, bounds) else {
                wlogf!(frame, "[control-room] not opened: its panel could not be created");
                return;
            };
            // **Asked again with the panel in hand.** Making a window pumps
            // messages, and the rule is one in the application: the answer
            // that acts is the one taken in the same critical section that
            // inserts the tab.
            let inserted = with_windows_mut(|ws| {
                let already = ws.iter().flat_map(|w| w.tabs.iter()).any(|t| match t.kind() {
                    Kind::Terminal => false,
                    Kind::ControlRoom => true,
                });
                if already {
                    return false;
                }
                let Some(win) = ws.iter_mut().find(|w| w.frame == frame.0 as isize) else {
                    return false;
                };
                let at = rules::OPENS_AT.min(win.tabs.len());
                win.tabs.insert(
                    at,
                    Tab {
                        id: tab_id,
                        body: Body::ControlRoom(RoomTab { hwnd: panel.0 as isize }),
                        title: tr(rules::msg::TAB_TITLE),
                        role: 0,
                        shielded: false,
                        held: false,
                        may_authorise: false,
                        worker_mentions: false,
                        persona: None,
                        cwd: None,
                        title_override: None,
                    },
                );
                win.active = at;
                true
            });
            if !inserted {
                wlogf!(
                    frame,
                    "[control-room] not opened: one appeared while its panel was being made, or this \
                     window went; destroying the spare panel and going to the one there is"
                );
                crate::control_room::destroy(panel);
                select_control_room(frame, &control_rooms());
                return;
            }
            layout(frame);
            focus_active(frame);
            wlogf!(frame, "[control-room] opened as {:?}, tab 1 of {}", tab_id, count(frame));
            crate::uia::tabs_changed(frame);
            unsafe {
                let _ = InvalidateRect(Some(frame), None, false);
            }
        }
    }
}

/// Go to the control room that is already open, wherever it is.
fn select_control_room(asked_in: HWND, open: &[(HWND, TabId)]) {
    let Some((home, tab)) = open.first().copied() else {
        wlogf!(asked_in, "[control-room] nothing to go to: it is not open");
        return;
    };
    if open.len() > 1 {
        wlogf!(asked_in, "[control-room] BUG: {} control rooms are open; going to the first", open.len());
    }
    activate_tab(home, tab);
    if home != asked_in {
        unsafe {
            let _ = ShowWindow(home, SW_RESTORE);
            let _ = SetForegroundWindow(home);
        }
    }
    wlogf!(asked_in, "[control-room] already open as {:?} in {}; went to it", tab, crate::winid::tag(home));
}

/// Go to the terminal the core names `key` (a snapshot's `steward`): bring
/// its window forward, make its tab active, and give its pane the keyboard.
/// False when no terminal here has that name.
// window-free: keyed by a terminal's id, which is unique in the process
pub fn go_to_terminal(key: &str) -> bool {
    // The surfaces first, then the question to the core with the lock gone:
    // this file holds its lock across no call into the core.
    let surfaces: Vec<(usize, isize)> = with_windows(|ws| {
        ws.iter()
            .flat_map(|w| w.tabs.iter())
            .flat_map(|t| t.panes().iter())
            .map(|p| (p.surface, p.hwnd))
            .collect()
    });
    let found = surfaces.into_iter().find(|(s, _)| {
        *s != 0 && rules::key(unsafe { (api().surface_poltergeist_id)(*s as Surface) }) == key
    });
    let Some((_, hwnd)) = found else {
        // process-wide: the terminal named is in no window, which is the report
        plogf!("[control-room] go to terminal {}: no pane here is that terminal", key);
        return false;
    };
    let pane = HWND(hwnd as *mut c_void);
    if let Some((frame, _, _)) = pane_of(pane) {
        unsafe {
            let _ = ShowWindow(frame, SW_RESTORE);
            let _ = SetForegroundWindow(frame);
        }
    }
    // Makes the pane's tab active and focuses the pane, the way a click on
    // it does -- and, shown in the control room, takes it back to its tab
    // (task 1611).
    focus_pane_reached(pane, polter_control_room::lend::Reach::GoneTo);
    true
}

/// Every terminal [`go_to_terminal`] can go to, in the order of the windows
/// and their strips: its key, its own title (the tab's when it never
/// reported one) and its directory. What the command palette lists as
/// "Focus: …" (task 1604, as the macOS palette's `jumpOptions`).
// window-free: a scan over every window
pub fn terminals_to_go_to() -> Vec<(String, String, Option<String>)> {
    // The surfaces first, then the question to the core with the lock gone,
    // as `go_to_terminal` does.
    let panes: Vec<(usize, String, Option<String>)> = with_windows(|ws| {
        ws.iter()
            .flat_map(|w| w.tabs.iter())
            .filter(|t| t.terminal().is_some())
            .flat_map(|t| {
                t.panes()
                    .iter()
                    .map(move |p| (p.surface, p.title.clone().unwrap_or_else(|| t.title.clone()), p.cwd.clone()))
            })
            .collect()
    });
    panes
        .into_iter()
        .filter(|(s, _, _)| *s != 0)
        .map(|(s, title, cwd)| (rules::key(unsafe { (api().surface_poltergeist_id)(s as Surface) }), title, cwd))
        .collect()
}

/// Which tab this is, and how many panes it holds.
///
/// # Why the tab is a parameter
///
/// ⚠️ **This replaced `pane_count(frame)`, which answered about the *active*
/// tab and had exactly one caller: the line that announces a split.** A split
/// does not have to happen in the active tab -- `acting_tab` finds the tab
/// containing the pane the caller named, and `terminal_action(id=A, ...)`
/// against a pane in a background tab is not a corner case, it is the shape
/// `dev-docs/windows/split-target-criteria.md` exists to test. So the line said
/// how many panes were in *some other* tab and called it "this tab".
///
/// **A count with no subject cannot be wrong out loud.** The number was
/// plausible, of the right order, and changed when panes changed; nothing
/// about it said it was answering a different question from the one the
/// sentence asked. Naming the tab in the signature is what makes the two
/// impossible to drift apart -- the caller now has to say which, and the
/// answer carries the tab's identity so a reader can check it against the
/// `[layout #N]` lines for the same tab.
///
/// `None` means the index names no tab, which is worth a different sentence
/// at the call site rather than a zero folded into the same one.
pub fn tab_pane_count(frame: HWND, tab_idx: usize) -> Option<(TabId, usize)> {
    window(frame).and_then(|w| w.tabs.get(tab_idx).map(|t| (t.id, t.panes().len())))
}

/// Give the keyboard, and with it the IME, to the active tab.
///
/// Three things have to agree about which surface is being typed into: Win32
/// focus, the core's own focus flag, and the window TSF measures the caret
/// against. They are set together here so they cannot drift apart.
/// Put the keyboard on the active tab's focused pane.
///
/// **No return value, and it is the same judgement as `destroy_tab_at`**:
/// nine call sites, none of which has anywhere to put an answer. What the one
/// caller that needs to know does instead is *read the result back* -- see
/// `Op::GotoSplit`, which asks `focus_verdict` rather than believing this
/// function. A reading is worth more than a returned claim here anyway: it
/// covers the ways focus can fail to move that this function never sees.
/// What actually happened to the focus, read back rather than assumed.
///
/// # Why this exists at all
///
/// `[split] focus -> pane N` used to be printed unconditionally after
/// `focus_active`, and there are three separate ways for that line to be a
/// lie: the model update above it is inside an `if let` with no `else`, and
/// `focus_active` gives up early when there is no pane to focus. **For one
/// investigation that line was the only record of a focus change, and it
/// could not be trusted in the direction people wanted to use it.**
///
/// Its absence was still evidence -- a line that was never printed means the
/// code never got that far, and that is exactly how a hang in `focus_active`
/// was located. **What was missing was the other direction**: being able to
/// say, from the log, that a focus change *did* land.
///
/// # Two answers, because they fail separately
///
/// `model` is what this host believes; `win32` is what Windows believes.
/// They come apart in both directions -- `SetFocus` can be refused while the
/// model happily records the new pane, and a foreign window can take the
/// focus away afterwards while the model stays right. **A single boolean
/// would have to pick one of those to hide.**
///
/// ⚠️ `GetFocus` answers for **this thread's** focus, which is what is wanted
/// here (the pane belongs to this thread) and is not the same question as
/// `GetForegroundWindow`. A window that is not in the foreground still has a
/// focused child by this reckoning.
fn focus_verdict(frame: HWND, want: PaneId) -> (bool, bool) {
    let model = window(frame)
        .and_then(|w| w.tabs.get(w.active).map(|t| t.focused() == Some(want)))
        .unwrap_or(false);
    let wanted_hwnd = window(frame).and_then(|w| {
        w.tabs
            .get(w.active)
            .and_then(|t| t.panes().iter().find(|p| p.id == want).map(|p| p.hwnd))
    });
    let win32 = match wanted_hwnd {
        Some(h) => unsafe { GetFocus() }.0 as isize == h,
        None => false,
    };
    (model, win32)
}

pub fn focus_active(frame: HWND) {
    // A supervisor's frame says whether the keyboard is in it, and every
    // way the keyboard moves between panes ends here -- and the caption
    // names the terminal the keyboard is in (task 1600).
    crate::pane_frames::repaint(frame);
    sync_caption(frame);
    // What is in front, as an owned answer: the guard must be gone before
    // any window call below.
    enum Target {
        Pane(isize),
        Room(isize),
        Nothing,
    }
    // The chat in front, when the keyboard was last in it (task 2015).
    // Asked before the guard: it is another module's state.
    let chat = crate::chat_native::keyboard_hwnd();
    let target = match window(frame) {
        Some(w) => match w.tabs.get(w.active).map(|t| t.front()) {
            Some(Front::Pane(p)) => Target::Pane(p.hwnd),
            // With the chat page in front and the keyboard last in its
            // chat, the chat's; with a terminal shown in the control room
            // and the person having clicked in it, the terminal's.
            Some(Front::Room(hwnd)) => match chat {
                Some(c) => Target::Pane(c),
                // **A native chat page does not fall back to a lent
                // supervisor** (task 2802, W2b): its reading area is not a
                // terminal, and a key meant for it must not be sent into a
                // terminal nobody can see.
                None if crate::control_room::chat_group().is_some() => Target::Room(hwnd),
                None => match w.shown_on_loan().filter(|l| l.keyboard).and_then(|_| w.typing_pane()) {
                    Some(p) => Target::Pane(p.hwnd),
                    None => Target::Room(hwnd),
                },
            },
            Some(Front::NoPane) => Target::Nothing,
            None => Target::Nothing,
        },
        None => Target::Nothing,
    };
    let child = {
        match target {
            // **The control room's panel takes the keyboard itself.** It is
            // a window with its own procedure and no surface, so none of
            // what is below applies: no terminal to tell it has focus, and
            // the input method's document is handed back by the panel's own
            // `WM_SETFOCUS` (the contract `palette.rs` writes down).
            Target::Room(hwnd) => {
                wlogf!(frame, "[focus] the control room's panel taking focus");
                unsafe {
                    let _ = SetFocus(Some(HWND(hwnd as *mut c_void)));
                }
                return;
            }
            Target::Pane(hwnd) => HWND(hwnd as *mut c_void),
            // **The quiet one.** Every caller carries on as if the keyboard
            // moved, and one of them then prints a line saying it did. There
            // is no pane to focus here -- a tab mid-teardown, or a window
            // whose last pane has gone -- and saying so is what stops the
            // line downstream from being the only record.
            Target::Nothing => {
                wlogf!(
                    frame,
                    "[focus] nothing to focus: the active tab has no focused pane; \
                     the keyboard stays where it was"
                );
                return;
            }
        }
    };
    // **Wrapped, because this focus move can end somebody's composition --
    // but a real machine says it is not the only thing that does, and not the
    // first.**
    //
    // `SetFocus` re-enters TSF, which ends any composition in flight and calls
    // back into `tsf.rs` with the half-typed text still in the buffer; without
    // the guard that text is committed to the terminal.
    //
    // **That was written as the explanation of the whole symptom, and the
    // timestamps refuted it**: pressing a keybinding mid-composition still
    // typed the syllable, and the composition had ended 38ms *before* this
    // function ran -- 5ms before the tab it opens even existed. So something
    // earlier, on the interception path itself, ends it first. `main.rs`'s
    // `trace_intercept` is there to say which step, and until that reading
    // exists this guard is known to be **insufficient, not wrong**: it still
    // covers a real focus change, it just is not where the reported symptom
    // comes from.
    crate::with_host_shuffle(|| {
        crate::ime_set_window(child);
        unsafe {
            let _ = SetFocus(Some(child));
        }
    });
    let s = active_surface(frame);
    if !s.is_null() {
        // **The third `set_focus` one focus change makes**, after the old
        // pane's `WM_KILLFOCUS` and the new pane's `WM_SETFOCUS` -- both of
        // which `SetFocus` above dispatched synchronously on this thread. It
        // duplicates the second, and it is left in place rather than removed
        // because the two arms only run when Windows actually moved the
        // focus, and this runs when the host asked.
        //
        // Bracketed because it is a candidate for the block being chased in
        // 443: by the readings of 2026-09-09 the window thread stops inside
        // one of these three, and without a pair here the third one would be
        // the one nobody could see.
        // The pane `active_surface` is: with the control room in front and
        // the keyboard in the terminal it shows, that one -- the tab in
        // front has no pane, and this line used to say "pane 0" for it,
        // which read on a real machine as the keyboard being taken away
        // (#1610 K8, task 1611).
        let id = window(frame).and_then(|w| w.typing_pane().map(|p| p.id)).unwrap_or(0);
        wlogf!(frame, "[focus] pane {} taking focus (host asked)", id);
        unsafe { (api().surface_set_focus)(s, true) };
        wlogf!(frame, "[focus] pane {} took focus (host asked)", id);
    }
    // The veil moves off the pane that has the keyboard now (task 1549).
    crate::panedrag::sync(frame);
}

pub fn set_initial_input(cmd: &str) {
    shared().initial_input = std::ffi::CString::new(cmd).ok();
}

/// The window of the active tab, or a null HWND when there is none.
pub fn active_hwnd(frame: HWND) -> HWND {
    let found = window(frame).and_then(|w| w.typing_pane().map(|p| p.hwnd));
    match found {
        Some(hwnd) => HWND(hwnd as *mut c_void),
        None => HWND(std::ptr::null_mut()),
    }
}

/// What kind of tab `id` is; none when this window has no such tab.
pub fn kind_of(frame: HWND, id: TabId) -> Option<Kind> {
    window(frame).and_then(|w| w.tabs.iter().find(|t| t.id == id).map(|t| t.kind()))
}

/// What kind of tab is in front of this window; none when it has no tabs.
pub fn front_kind(frame: HWND) -> Option<Kind> {
    window(frame).and_then(|w| w.tabs.get(w.active).map(|t| t.kind()))
}

/// How many tabs are in **one window**.
pub fn count(frame: HWND) -> usize {
    window(frame).map(|w| w.tabs.len()).unwrap_or(0)
}

/// Where a pane window is (#1012): its terminal window, and whether its tab is
/// that window's active one -- i.e. whether it is on screen. `None` for a
/// window that is not one of our panes.
pub fn pane_place(hwnd: HWND) -> Option<(HWND, bool)> {
    let key = hwnd.0 as isize;
    with_windows(|ws| {
        ws.iter().find_map(|w| {
            w.tabs
                .iter()
                .position(|t| t.panes().iter().any(|p| p.hwnd == key))
                // On screen: its tab is in front, or it is the pane the
                // control room is showing.
                .map(|i| {
                    let lent = w.shown_on_loan().is_some_and(|l| w.tabs[i].panes().iter().any(|p| p.id == l.pane && p.hwnd == key));
                    (HWND(w.frame as *mut c_void), i == w.active || lent)
                })
        })
    })
}

/// Where the find bar's terminal is (task 1610). This replaced
/// `surface_showing`, which said only whether its tab was in front (#1016):
/// a stack member behind another, or a pane under a zoom, is in a tab in
/// front and still not seen. `None` when the surface is in no window -- it
/// was closed.
// window-free: keyed by surface, which is unique in the process -- this finds
// the window it is in
pub fn find_owner_at(surface: usize) -> Option<polter_control_room::hud::FindOwnerAt> {
    with_windows(|ws| {
        ws.iter().find_map(|w| {
            w.tabs.iter().enumerate().find_map(|(i, t)| {
                let p = t.panes().iter().find(|p| p.surface == surface)?;
                let tree = t.terminal().map(|term| &term.tree);
                Some(polter_control_room::hud::FindOwnerAt {
                    tab_in_front: i == w.active,
                    lent: w.shown_on_loan().is_some_and(|l| l.pane == p.id),
                    shown_in_its_stack: tree.is_none_or(|tr| !tr.contains(p.id) || tr.is_shown(p.id)),
                    zoomed_over: tree.and_then(|tr| tr.zoomed()).is_some_and(|z| z != p.id),
                })
            })
        })
    })
}

/// Whether `hwnd` is one of our terminal windows (a frame, not a pane).
pub fn is_frame(hwnd: HWND) -> bool {
    let key = hwnd.0 as isize;
    with_windows(|ws| ws.iter().any(|w| w.frame == key))
}

/// Where the pane typing goes to in `frame` last said it was standing: what
/// a tab opened from this window's strip starts in (task 1804). None when
/// the tab in front is not a terminal's, or its shell never said.
pub fn typing_cwd(frame: HWND) -> Option<String> {
    window(frame).and_then(|w| w.typing_pane().and_then(|p| p.cwd.clone()))
}

/// The pane window of the focused pane of `frame`'s active tab -- where typing
/// goes in that window (#1012).
pub fn active_pane_hwnd(frame: HWND) -> Option<HWND> {
    window(frame)
        .and_then(|w| w.typing_pane().map(|p| p.hwnd))
        .filter(|h| *h != 0)
        .map(|h| HWND(h as *mut c_void))
}

/// The active pane of the first terminal window that is on screen, for when
/// the current one is gone (#1012).
// window-free: scans every window on purpose -- it is asked exactly when the
// window that was named has gone, and any visible one will do
pub fn any_visible_active_pane() -> Option<HWND> {
    let frames: Vec<isize> = with_windows(|ws| ws.iter().map(|w| w.frame).collect());
    frames
        .into_iter()
        .map(|f| HWND(f as *mut c_void))
        .filter(|f| unsafe { windows::Win32::UI::WindowsAndMessaging::IsWindowVisible(*f) }.as_bool())
        .find_map(active_pane_hwnd)
}

/// The surface of the focused pane of the active tab -- "where typing goes".
pub fn active_surface(frame: HWND) -> Surface {
    let found = window(frame).and_then(|w| w.typing_pane().map(|p| p.surface));
    match found {
        Some(surface) => surface as Surface,
        None => std::ptr::null_mut(),
    }
}

/// Which window a pane is in.
///
/// **The key `close_surface` has.** That callback is handed a pane id and no
/// `Target` at all, so it is the one queueing site that cannot go through
/// `origin_window`. A pane id comes out of the one process-wide counter, so
/// it names exactly one pane wherever that pane is.
// window-free: keyed by pane id, which is unique in the process -- this is the
// function that turns such a key *into* a window
pub fn frame_of_pane(pane: PaneId) -> Option<HWND> {
    with_windows(|ws| {
        ws.iter()
            .find(|w| w.tabs.iter().any(|t| t.panes().iter().any(|p| p.id == pane)))
            .map(|w| HWND(w.frame as *mut c_void))
    })
}

/// Which window a surface is in.
///
/// **This is what an action's target can be turned into**, and it is the
/// answer `close_window` needed and did not have: the core says *which
/// surface* an action was sent for, and the window that owns it is a lookup,
/// not a guess. The alternative on offer was `frame_hwnd()` -- the first
/// window -- which is right exactly once and silently wrong for every window
/// opened after it. Every queued op now reaches its window through here.
// window-free: keyed by surface -- this is the function that turns such a key
// *into* a window
pub fn frame_of_surface(surface: Surface) -> Option<HWND> {
    let key = surface as usize;
    with_windows(|ws| {
        ws.iter()
            .find(|w| {
                w.tabs
                    .iter()
                    .any(|t| t.panes().iter().any(|p| p.surface == key))
            })
            .map(|w| HWND(w.frame as *mut c_void))
    })
}

/// Which window **and which tab** a surface is in.
///
/// The lookup `poltergeist_close` needs: the action names a surface, every
/// scope it can ask for is expressed relative to that surface's *tab*, and
/// `frame_of_surface` alone answers only half of it. `None` is a real answer
/// -- the quick terminal's surface is not in a tab at all -- and callers
/// refuse rather than fall back to the active tab, which is the substitution
/// this port has now paid for five times.
// window-free: keyed by surface, which is unique in the process -- this is the
// function that turns such a key *into* a window
pub fn tab_of_surface(surface: Surface) -> Option<(HWND, TabId)> {
    let key = surface as usize;
    with_windows(|ws| {
        ws.iter().find_map(|w| {
            w.tabs
                .iter()
                .find(|t| t.panes().iter().any(|p| p.surface == key))
                .map(|t| (HWND(w.frame as *mut c_void), t.id))
        })
    })
}

/// Whether this surface's pane has the keyboard of the window in front --
/// the person is in that terminal now. A notification it raises is then
/// not shown, as on macOS (task 1551). Asked of the foreground thread
/// (`GetGUIThreadInfo(0)`), so it answers the same from any thread.
// window-free: keyed by surface, which is unique in the process
pub fn surface_has_keyboard(surface: usize) -> bool {
    use windows::Win32::UI::WindowsAndMessaging::{GetGUIThreadInfo, GUITHREADINFO};
    let pane = with_windows(|ws| {
        ws.iter()
            .flat_map(|w| w.tabs.iter())
            .flat_map(|t| t.panes().iter())
            .find(|p| p.surface == surface)
            .map(|p| p.hwnd)
    });
    let Some(pane) = pane.filter(|h| *h != 0) else { return false };
    let mut gui = GUITHREADINFO { cbSize: std::mem::size_of::<GUITHREADINFO>() as u32, ..Default::default() };
    unsafe { GetGUIThreadInfo(0, &mut gui) }.is_ok() && gui.hwndFocus.0 as isize == pane
}

/// Whether the tab this surface is in holds more than one pane -- whether
/// «Close Split» means a split (task 1551). `false` for a surface in no tab.
// window-free: keyed by surface, which is unique in the process
pub fn surface_is_split(surface: Surface) -> bool {
    let key = surface as usize;
    with_windows(|ws| {
        ws.iter().any(|w| w.tabs.iter().any(|t| t.panes().len() > 1 && t.panes().iter().any(|p| p.surface == key)))
    })
}

/// Which window and which tab a surface is in, as the two opaque keys
/// `ghostty_action_poltergeist_grouping_s` wants (task 581/650).
///
/// **`WindowState::id`, not `frame_of_surface`'s `HWND`.** The core's
/// contract for this action says a key only has to be unique and comparable
/// *right now*; an `HWND` meets that until the window closes and Windows
/// hands the value to the next one created, which is exactly the alias the
/// contract's "not stable across anything" warning is about. `WindowState::id`
/// and `TabId` both come out of `take_id()`, which never goes backward, so
/// two windows or two tabs never compare equal by accident.
// window-free: keyed by surface, which is unique in the process -- this is the
// function that turns such a key *into* a window
pub fn grouping_of_surface(surface: Surface) -> Option<(u64, u64)> {
    let key = surface as usize;
    with_windows(|ws| {
        ws.iter().find_map(|w| {
            w.tabs
                .iter()
                .find(|t| t.panes().iter().any(|p| p.surface == key))
                .map(|t| (w.id, t.id.0))
        })
    })
}

/// The pane a surface is bound to, by tree id.
///
/// **The twin of `pane_hwnd_of_surface`, for the tree rather than the window
/// manager.** Actions name a surface; the tree names a `PaneId`; this is the
/// one place that turns one into the other, so an action can act on the pane
/// it was aimed at rather than on whichever one happens to have focus.
// window-free: keyed by surface, which is unique in the process
pub fn pane_id_of_surface(surface: Surface) -> Option<PaneId> {
    let key = surface as usize;
    with_windows(|ws| {
        ws.iter()
            .flat_map(|w| w.tabs.iter())
            .flat_map(|t| t.panes().iter())
            .find(|p| p.surface == key)
            .map(|p| p.id)
    })
}

/// Whether a split aimed at `at` in `win` will be made, and from which pane
/// (none when the tab it would go in has no pane).
fn split_answer_in(win: &WindowState, at: Option<PaneId>, asked_by_core: bool) -> (polter_control_room::lend::SplitAnswer, Option<PaneId>) {
    use polter_control_room::lend::SplitAnswer;
    let acting = win.tabs.get(acting_tab(win, at)).and_then(|t| t.terminal()).map(|term| acting_pane(term, at));
    let on_loan = acting.is_some_and(|p| win.shown_on_loan().is_some_and(|l| l.pane == p));
    (SplitAnswer::to(acting.is_some(), on_loan, asked_by_core), acting)
}

/// The line that says why a split was not made.
fn split_refusal(answer: polter_control_room::lend::SplitAnswer, acting: Option<PaneId>) -> String {
    use polter_control_room::lend::SplitAnswer;
    match (answer, acting) {
        (SplitAnswer::OnLoan, Some(p)) => {
            format!("pane {} is shown in the control room; a split would open in its own tab, out of sight", p)
        }
        _ => "the tab in front is the control room, which has no pane to split \
              (not passed on to another tab: the split would open where nobody is looking)"
            .to_string(),
    }
}

/// What to answer an action that asks for a split in `frame`, aimed at
/// `at`: decided now, from the window as it is, so that the core is not
/// told "will split" about a split that is going to be refused
/// (`lend::SplitAnswer`). The second value is the line for the log when the
/// answer is no.
pub fn split_answer(frame: HWND, at: Option<PaneId>, asked_by_core: bool) -> (polter_control_room::lend::SplitAnswer, Option<String>) {
    let Some(win) = window(frame) else {
        // No such window: the op would find none either, and says so.
        return (polter_control_room::lend::SplitAnswer::Will, None);
    };
    let (answer, acting) = split_answer_in(&win, at, asked_by_core);
    (answer, (!answer.will()).then(|| split_refusal(answer, acting)))
}

/// The pane an op should act on: the one it named, or the focused one.
///
/// **One rule, in one place, for every action that acts on a pane.** They all
/// used `tab.focused` and so all had the same defect -- a tool call naming a
/// pane took effect on whichever pane had focus, and every log line said it
/// had worked. Fixing them one at a time would have left the fixed one making
/// the family look handled.
///
/// `None` means the action named no surface, and a named pane that is not in
/// this tree means it has gone since the op was queued. Both fall back to the
/// focused pane, which is what every caller did before -- and what a
/// keybinding means, since a keybinding names the surface it came from and
/// that surface is the focused one.
fn acting_pane(tab: &Terminal, at: Option<PaneId>) -> PaneId {
    at.filter(|p| tab.tree.contains(*p)).unwrap_or(tab.focused)
}

/// Whether the tab in front of `frame` is the control room -- and if it is,
/// the line that says an action on a split was refused there.
///
/// **Refused, not passed on to the nearest terminal** (暂定,
/// `dev-docs/windows/control-room.md` 2.1): a split made that way opens in a
/// tab nobody is looking at.
fn front_has_no_splits(frame: HWND, what: &str) -> bool {
    let room = window(frame)
        .and_then(|w| {
            w.tabs.get(w.active).map(|t| match t.kind() {
                Kind::Terminal => false,
                Kind::ControlRoom => true,
            })
        })
        .unwrap_or(false);
    if room {
        wlogf!(frame, "[split] {} refused: the tab in front is the control room, which has no splits", what);
    }
    room
}

/// Which tab an action lands on: **the one holding the pane it named**, and
/// the active one only when it named nothing.
///
/// ⚠️ **The other half of the rule `acting_pane` is one half of.** Task 382
/// fixed "the tool names a pane and the effect lands on whichever pane has
/// focus" -- and fixed it *within a tab*, because every caller had already
/// picked `win.active` before asking. So the same defect survived one level
/// up: name a pane in one tab, open another, and the action lands on the new
/// tab's focused pane with nothing saying so. Task 407, measured: `new_tab`
/// then a layout naming a pane of the old tab was refused for leaving out a
/// pane that was in the *new* one.
///
/// **Both halves are here now**, and callers ask this first. A caller that
/// picks `win.active` itself is the shape this exists to stop.
fn acting_tab(win: &WindowState, at: Option<PaneId>) -> usize {
    if let Some(p) = at {
        if let Some(i) = win.tabs.iter().position(|t| t.terminal().is_some_and(|term| term.tree.contains(p))) {
            return i;
        }
    }
    win.active
}

/// How many panes share a tab with `surface`.
///
/// **A fact, not a judgement.** The core asks this because it cannot see the
/// layout -- `App.zig` says as much where it refuses to decide `close_tab` --
/// and then applies its own budget to the answer. **No number that belongs to
/// that budget may appear in this file**: a second copy of it here would put
/// two platforms' placements out of step while every log line read the same.
///
/// `None` when the surface is in no tab (the quick terminal, or a surface
/// still being created). The caller reports that as "did not answer" rather
/// than as a count, because a tab holding this surface always holds at least
/// it.
// window-free: keyed by surface, which is unique in the process
pub fn panes_in_tab_of_surface(surface: Surface) -> Option<usize> {
    let key = surface as usize;
    with_windows(|ws| {
        ws.iter()
            .flat_map(|w| w.tabs.iter())
            .find(|t| t.panes().iter().any(|p| p.surface == key))
            .map(|t| t.panes().len())
    })
}

/// The **pane window** a surface is bound to, for anything that has to post a
/// message to it.
///
/// The twin of `frame_of_surface`, one level down. `None` is a real answer and
/// not a gap: the quick terminal's surface is not a pane, and a surface still
/// inside `ghostty_surface_new` has no `Tab` yet. Callers refuse rather than
/// pick a window -- posting a pane's message to the frame would be delivered
/// to a window procedure that has never heard of it.
// window-free: keyed by surface, which is unique in the process
pub fn pane_hwnd_of_surface(surface: Surface) -> Option<HWND> {
    let key = surface as usize;
    with_windows(|ws| {
        ws.iter()
            .flat_map(|w| w.tabs.iter())
            .flat_map(|t| t.panes().iter())
            .find(|p| p.surface == key)
            .map(|p| HWND(p.hwnd as *mut c_void))
    })
}

/// The surface bound to a particular pane window, for that window's wndproc.
pub fn surface_of(hwnd: HWND) -> Surface {
    let key = hwnd.0 as isize;
    // Every window: an HWND is unique in the process, so this is a lookup,
    // not a scope decision.
    let found = with_windows(|ws| {
        ws.iter()
            .flat_map(|w| w.tabs.iter())
            .flat_map(|t| t.panes().iter())
            .find(|p| p.hwnd == key)
            .map(|p| p.surface)
    });
    if let Some(surface) = found {
        return surface as Surface;
    }
    // A chat on the control room's chat page is in no tab either, and is the
    // same window class (task 2015).
    let chat = crate::chat_native::surface_of(hwnd);
    if !chat.is_null() {
        return chat;
    }
    // The quick terminal's surface lives in its own module but uses this same
    // window class and window procedure, so the lookup falls through to it.
    crate::quick::surface_of(hwnd)
}

/// The pane that owns a window, so a click can move focus to it: which frame
/// it is in, which tab of that frame, and the pane's identity.
///
/// **The frame is returned rather than taken.** A click arrives at a pane's
/// own window procedure, which knows the pane and not the frame -- and asking
/// the caller to supply a frame would mean asking it to guess, which is how a
/// click in window 2 comes to activate a tab in window 1.
///
/// # It answers `None` for an ordinary pane, at a moment you will meet
///
/// A pane enters the model when `create_tab_with` pushes the finished `Tab`
/// -- **after** `create_pane` has returned. Windows sends `WM_SIZE`, and the
/// drop target is attached, *during* `CreateWindowExW` inside `create_pane`.
/// So at those moments this function answers `None` for a pane that is
/// perfectly normal and about to be perfectly registered.
///
/// That makes it the wrong thing to base a decision on there, and the failure
/// is the quiet kind: the `None` branch is usually worded as "this pane is in
/// no window", which is a true-sounding sentence that runs **every time**. Two
/// call sites have already been written that way and corrected -- `dnd::attach`
/// and the surface window's `WM_SIZE` line.
///
/// **Use `winid::frame_of_window` when the question is only "which frame".**
/// It walks to the root window and checks *that* against the registry, and a
/// frame is registered before it is ever shown -- so it is right from the
/// first message a pane receives. Reach for `pane_of` when you genuinely need
/// the tab index or the `PaneId`, and then treat `None` as "not yet", not as
/// "not ours".
/// The window of pane `pane` of `frame`, when that window has it.
pub fn pane_hwnd(frame: HWND, pane: PaneId) -> Option<HWND> {
    let win = window(frame)?;
    win.tabs.iter().flat_map(|t| t.panes().iter()).find(|p| p.id == pane).map(|p| HWND(p.hwnd as *mut c_void))
}

pub fn pane_of(hwnd: HWND) -> Option<(HWND, usize, PaneId)> {
    let key = hwnd.0 as isize;
    with_windows(|ws| {
        for win in ws.iter() {
            for (i, tab) in win.tabs.iter().enumerate() {
                for p in tab.panes().iter() {
                    if p.hwnd == key {
                        return Some((HWND(win.frame as *mut c_void), i, p.id));
                    }
                }
            }
        }
        None
    })
}

/// Focus follows the click: the pane clicked becomes the focused one, and its
/// tab the active one.
/// **The frame comes from the pane, not from the caller.** The parameter that
/// used to be here was the caller's idea of which window the click was in,
/// and every caller got it from the same single global -- so a click on
/// window 2's pane moved window 1's active tab.
/// Move the model's idea of "where the user is typing" to the pane that was
/// clicked.
///
/// # This is the one in the family that could destroy something
///
/// Every other swallowed action in this file leaves the user looking at a
/// screen that did not change, which is annoying and obvious. **This one
/// leaves the screen looking exactly as if it had worked.** The click landed
/// on the pane the user meant; what did not move is which surface the
/// keystrokes go to. The next command they type is executed in a terminal
/// they are not looking at -- and by the standard this repository uses for
/// the 0.6 line, "will the user lose something they made?", a command in the
/// wrong terminal is a yes.
///
/// It was also the least reachable failure in the whole family: it does not
/// go through the op queue, so there was not even an `[ops] running` line to
/// say a click had happened. **Both exits below are supposed to be
/// impossible**, which is exactly why they are worth a line each -- an
/// impossible thing that happens silently is indistinguishable from the
/// keyboard being broken.
///
/// No return value: the only caller is a window procedure, which has nobody
/// to hand a result to. Adding one that nothing reads would be the *shape* of
/// the two-layer fix without its substance -- see `split_pane`, where the
/// second layer exists because `run_ops` is a real second reader.
pub fn focus_pane_at(hwnd: HWND) {
    focus_pane_reached(hwnd, polter_control_room::lend::Reach::Clicked);
}

/// `focus_pane_at`, for a pane given the keyboard `reach`'s way: clicked,
/// or gone to (`go_to_terminal`), which takes a terminal the control room
/// is showing back to its own tab (task 1611).
fn focus_pane_reached(hwnd: HWND, reach: polter_control_room::lend::Reach) {
    // A chat on the control room's chat page is in no tab (task 2015): its
    // own module gives it the keyboard.
    if crate::chat_native::owns(hwnd) {
        crate::chat_native::take_keyboard(hwnd);
        return;
    }
    let Some((frame, tab_idx, id)) = pane_of(hwnd) else {
        // process-wide: without `pane_of` there is no frame to tag the line
        // with, and which window this pane belonged to is exactly the fact
        // that has gone missing.
        plogf!(
            "[pane] click on {:?} went nowhere: that window is in no tab; \
             keystrokes still go wherever they went before",
            hwnd.0
        );
        return;
    };
    // **Confirmed, then committed -- in that order, and the order is the
    // whole of the fix.**
    //
    // This used to write `win.active = tab_idx` first and only then look the
    // tab up, with an `if let` that had no `else`. When the lookup missed,
    // the window was already pointing at a tab index that does not exist,
    // and `layout` reads exactly that: `if i != win.active` is true for every
    // tab, so every tab is hidden, `place` comes out empty, and **the whole
    // window goes blank**. The only trace was `focus_active`'s
    // "nothing to focus", which says the active tab has no focused pane --
    // true, and about the wrong thing. A reader chasing a blank window is
    // told the tab has no focus, not that the tab is missing and that this
    // click is what pointed at it.
    //
    // ⚠️ **An `else` arm would not have fixed it.** The write had already
    // happened; a line there only annotates the blank window. Doing the
    // lookup first means "`win.active` names a tab that is not there" stops
    // being a state this function can produce at all.
    //
    // **Not reachable today, and that is not the reason to leave it.** The
    // gap it needs is `tabs` changing between `pane_of` and `window(frame)`,
    // and today nothing off this thread writes `tabs` -- every entry marked
    // "Safe from any thread" either posts a message or touches a table of its
    // own. That is a property of the rest of the file, not of this function,
    // and it is not one this function can check.
    let outcome: Option<bool> = 'commit: {
        let Some(mut win) = window(frame) else {
            wlogf!(
                frame,
                "[pane] click on pane {} went nowhere: that window is gone; \
                 keystrokes still go wherever they went before",
                id
            );
            return;
        };
        let was = (win.active, win.tabs.get(win.active).and_then(|t| t.focused()));
        // `pane_of` found this pane in this tab, so it is a terminal tab; a
        // tab at that index that is not one is a different tab.
        // **A pane shown in the control room is clicked where the control
        // room is.** Making its own tab the active one, which is what a
        // click on a pane otherwise means, would switch away from the
        // control room the moment the person clicked into the terminal it
        // is showing. The keyboard goes into the terminal and the tab in
        // front stays the control room's.
        //
        // **Gone to, it goes to its own tab instead** (task 1611,
        // `lend::stays_in_the_room`): the control room goes behind, the
        // terminal is home, and a member lent from behind its stack comes to
        // its front below, as any other does.
        if let Some(lent) = win
            .shown_on_loan()
            .filter(|l| l.pane == id && polter_control_room::lend::stays_in_the_room(true, reach))
        {
            let had = lent.keyboard;
            win.lent = Some(Lent { pane: id, keyboard: true });
            if let Some(tab) = win.tabs.get_mut(tab_idx).and_then(|t| t.terminal_mut()) {
                tab.focused = id;
            }
            break 'commit Some(!had);
        }
        let Some(tab) = win.tabs.get_mut(tab_idx).and_then(|t| t.terminal_mut()) else {
            break 'commit None;
        };
        // **A terminal stacked behind another is brought to the front
        // first** (task 1610): the palette's "Focus: …", the control room
        // and a notification all come here, and the keyboard used to go
        // into the member nobody could see.
        let revealed = tab.tree.revealing(id);
        let brought = revealed.is_some();
        if let Some(t) = revealed {
            tab.tree = t;
        }
        tab.focused = id;
        win.active = tab_idx;
        if brought {
            drop(win);
            wlogf!(frame, "[stack] pane {} was behind its stack; brought to the front to take the keyboard", id);
        }
        Some(brought || was != (tab_idx, Some(id)))
    };
    // **Said out here, with the guard dropped.** `wlogf!` reaches
    // `winid::tag`, which takes a lock of its own, and this file's rule is
    // that no guard is held across a call that can take one.
    let Some(changed) = outcome else {
        wlogf!(
            frame,
            "[pane] click on pane {} went nowhere: tab {} is no longer in this \
             window, so nothing was made active; keystrokes still go wherever \
             they went before",
            id,
            tab_idx
        );
        return;
    };
    if changed {
        layout(frame);
    }
    focus_active(frame);
    // The frame the control room draws round a terminal it is showing says
    // whether the keyboard is in it.
    crate::control_room::repaint();
}

/// The core's `present_terminal` (task 1690): the window restored and
/// brought forward, then the terminal's tab made active and, stacked behind
/// another, brought to the front of its place -- with the keyboard, as the
/// macOS host's `ghosttyDidPresentTerminal` gives it.
///
/// **Reached as a click, not as a going-to.** A terminal shown in the
/// control room is presented there (macOS: `homeComesForward(lent:)` is
/// false for a lent one, and the window brought forward is the one it is
/// shown in); `Reach::Clicked` is the reach that keeps it there, and for a
/// terminal that is not on loan the two reaches are the same.
fn present_terminal(frame: HWND, surface: usize) {
    let Some(pane) = pane_hwnd_of_surface(surface as Surface) else {
        wlogf!(frame, "[win] present_terminal: surface {:#x} is in no pane of this window; nothing presented", surface);
        return;
    };
    let before = pane_of(pane).and_then(|(_, tab_idx, id)| {
        window(frame).map(|w| {
            let behind = w.tabs.get(tab_idx).and_then(|t| t.terminal()).is_some_and(|t| t.tree.revealing(id).is_some());
            (w.active != tab_idx, behind)
        })
    });
    let (ok, front) = unsafe {
        let _ = ShowWindow(frame, SW_RESTORE);
        let ok = SetForegroundWindow(frame).as_bool();
        (ok, GetForegroundWindow() == frame)
    };
    focus_pane_reached(pane, polter_control_room::lend::Reach::Clicked);
    // **What was switched is read before, what is in front after** -- the
    // second is a reading, not the request's return value.
    let (tab, stack) = before.unwrap_or((false, false));
    wlogf!(
        frame,
        "[win] present_terminal surface {:#x}: tab switched={} stack switched={}; SetForegroundWindow ok={} -- in front: {}",
        surface,
        tab as u8,
        stack as u8,
        ok as u8,
        front as u8
    );
}

/// Bring `pane` of `frame` into view for a highlight (task 1690): its tab
/// made active and, stacked behind another, brought to the front of its
/// place. Says whether each happened: `(tab, stack)`.
///
/// **Unlike [`present_terminal`] the keyboard is not the point.** It moves
/// only when it has to: with the tab, because the one it was in is no
/// longer on screen, or with the stack when the member it was in is the one
/// now covered (`show_member`'s rule). The supervisor's pane in the same tab
/// keeps it from start to end (the design's "键盘").
///
/// A terminal shown in the control room is lit there: nothing switches.
pub fn reveal_for_highlight(frame: HWND, pane: PaneId) -> (bool, bool) {
    let (idx, tab, stack, keyboard) = {
        let Some(mut win) = window(frame) else { return (false, false) };
        if win.shown_on_loan().is_some_and(|l| l.pane == pane) {
            return (false, false);
        }
        let Some(idx) = win.tabs.iter().position(|t| t.panes().iter().any(|p| p.id == pane)) else {
            return (false, false);
        };
        let tab = idx != win.active;
        let Some(term) = win.tabs.get_mut(idx).and_then(|t| t.terminal_mut()) else {
            return (false, false);
        };
        let covered = term.tree.shown_for(pane);
        let revealed = term.tree.revealing(pane);
        let stack = revealed.is_some();
        if let Some(t) = revealed {
            term.tree = t;
        }
        let keyboard = polter_control_room::highlight::keyboard_moves(tab, stack, covered == Some(term.focused));
        if keyboard {
            term.focused = pane;
        }
        (idx, tab, stack, keyboard)
    };
    if tab {
        // Lays out and focuses.
        set_active(frame, idx);
    } else if stack {
        layout(frame);
        if keyboard {
            focus_active(frame);
        }
    }
    wlogf!(frame, "[highlight] pane {}: tab switched={} stack switched={} keyboard moved={}", pane, tab as u8, stack as u8, keyboard as u8);
    (tab, stack)
}

fn set_active(frame: HWND, idx: usize) {
    {
        let Some(mut win) = window(frame) else { return };
        if win.tabs.is_empty() {
            return;
        }
        win.active = idx.min(win.tabs.len() - 1);
    }
    // Which page is in front is part of a project.
    crate::project_session::note(polter_projects::autosave::Change::Front);
    layout(frame);
    // **One line, and it exists to split a dark stretch.** A main-thread
    // freeze on a tab click left `[strip] click -> activate` and then the
    // watchdog, with nothing in between -- and the two calls either side of
    // this line are both known to be able to stop: `layout` once deadlocked
    // by holding the window lock across `SetWindowPos`, and `focus_active`
    // re-enters TSF synchronously through `SetFocus`. Without a mark here,
    // telling those two apart costs a second run and a differential.
    //
    // **Present means `layout` returned**; missing with the click line above
    // it means the freeze is inside `layout`. It says nothing about
    // `focus_active`, which is what the line below it is for.
    //
    // It records and does nothing else -- no lock, no ordering change, no
    // timeout -- because what it is used to catch is timing-dependent, and
    // an instrument that shifts the timing is not measuring this bug. For
    // the same reason it is one line and not four.
    wlogf!(frame, "[tab] layout returned; focusing");
    focus_active(frame);
    // A find bar over the tab just left belongs to a terminal no longer on
    // screen (#1016). Posted: nothing here may move its windows.
    crate::search::tab_changed();
    wlogf!(frame, "[tab] active -> {} of {}", active_index(frame) + 1, count(frame));
    // **A property change, not a structure change**: switching tabs does not
    // alter the shape of the tree, only which element has focus. The identity
    // is read back here rather than carried down from the block above, so the
    // announcement is about the tab that ended up active -- `idx` was clamped.
    let now = {
        let (tabs_now, active) = tab_infos(frame);
        tabs_now.get(active).map(|t| (t.id, t.pane))
    };
    if let Some((id, pane)) = now {
        crate::uia::active_tab_changed(frame, id, pane);
    }
    // Another tab in front may be another background (task 1550).
    crate::shell::recolor(frame);
}

pub fn active_index(frame: HWND) -> usize {
    window(frame).map(|w| w.active).unwrap_or(0)
}

/// Destroy a whole tab: every pane's surface and window.
/// Free a surface and destroy its window, **saying how long each half took**.
///
/// Closing a tab hung the main thread for minutes with no lock contention and
/// no deadlock panic -- so it was not waiting on `STATE`, it was inside a call
/// that does not touch it. There are exactly two candidates here and they
/// belong to different owners: `ghostty_surface_free` joins the core's io and
/// renderer threads and tears down the ConPTY, while `DestroyWindow` is ours.
/// **A log line on each side of both names which one, and a duration says
/// whether it was slow or stopped.**
fn free_pane(id: PaneId, hwnd: isize, surface: usize) {
    // **Before `DestroyWindow`, not after.** `RevokeDragDrop` reaches OLE,
    // which is holding a reference to the drop target, which is holding this
    // HWND. Destroy the window first and OLE is left clutching a dead handle
    // -- and nothing says so at the time.
    crate::dnd::detach(HWND(hwnd as *mut c_void));
    // **Before the surface is freed, and not for tidiness.** Surface pointers
    // are heap addresses and the allocator reuses them; a row left behind is
    // one the next surface at that address inherits, opening a fresh pane with
    // a closed one's pointer shape -- or with its pointer hidden.
    crate::mouse::forget(surface);
    let t0 = std::time::Instant::now();
    logf!("[close] pane {} -> ghostty_surface_free …", id);
    unsafe {
        (api().surface_free)(surface as Surface);
    }
    let t1 = std::time::Instant::now();
    logf!("[close] pane {} surface_free done in {} ms", id, (t1 - t0).as_millis());

    logf!("[close] pane {} -> DestroyWindow …", id);
    unsafe {
        let _ = DestroyWindow(HWND(hwnd as *mut c_void));
    }
    logf!(
        "[close] pane {} DestroyWindow done in {} ms",
        id,
        t1.elapsed().as_millis()
    );
}

/// Destroy the tab at `idx`, freeing its panes.
///
/// **No return value, and that is a judgement rather than an oversight.**
/// There are eight call sites, all of them inside this file's own close
/// paths, and none of them has anywhere to put an answer -- they are already
/// committed to the tab being gone by the time they call. Threading a boolean
/// through eight callers that would each write `let _ =` would be the two
/// layer fix in shape only. The lines below are the whole of it.
///
/// ⚠️ The second exit is the interesting one: `idx >= len` means somebody
/// computed a tab index and the tabs moved underneath it. That is a bug in
/// the caller, and it used to close no tab and say nothing.
fn destroy_tab_at(frame: HWND, idx: usize) {
    // **Before anything is taken apart, and outside every lock**: a tab that
    // is a page of a project is written one last time while its panes are
    // there, and then stops being a page that is open
    // (`project_session::tab_closing`). Its page stays in the project.
    //
    // ⚠️ The id is read in a statement of its own: written inside the `if
    // let`, the window guard would live for the whole block, and the save
    // asks the tab model for the tab's tree -- the non-reentrant lock taken
    // twice (`project_ui::tab_tree`'s doc comment has the run that did it).
    let closing = window(frame).and_then(|w| w.tabs.get(idx).map(|t| t.id));
    if let Some(id) = closing {
        crate::project_session::tab_closing(frame, id);
    }
    // Both come out of the one critical section: the panes to free, and what
    // `reopen.rs` should be told once the guard is gone.
    #[allow(clippy::type_complexity)]
    let (doomed, room, remembered): (Vec<(PaneId, isize, usize)>, Option<isize>, Option<(TabId, String, String)>) = {
        let Some(mut win) = window(frame) else {
            wlogf!(frame, "[tab] destroy at {} refused: that window is gone", idx);
            return;
        };
        if idx >= win.tabs.len() {
            wlogf!(
                frame,
                "[tab] destroy at {} refused: this window has {} tab(s); \
                 the caller's index is stale",
                idx,
                win.tabs.len()
            );
            return;
        }
        let tab = win.tabs.remove(idx);
        // Taken while the tab is still whole; handed to `reopen.rs` below,
        // **after this guard is dropped** -- `remember` takes its own lock and
        // logs, and this file's rule is that `STATE` is held across neither.
        // **The user's name, not the program's.** A reopened tab gets a fresh
        // shell, and that shell announces its own title within a moment of
        // starting -- so restoring the program's old title produces a name
        // that is visibly wrong for one frame and then gone. Only a name the
        // person chose is theirs to get back.
        //
        // **Not the control room.** It has no directory to come back in,
        // and it comes back through its own menu item; `remember` would
        // refuse it for the empty cwd, loudly, on every close.
        let remembered = rules::remembered_when_closed(tab.kind()).then(|| {
            (
                tab.id,
                tab.title_override.as_ref().map(|p| p.text.clone()).unwrap_or_default(),
                tab.cwd.clone().unwrap_or_default(),
            )
        });
        if win.active >= win.tabs.len() && !win.tabs.is_empty() {
            win.active = win.tabs.len() - 1;
        }
        let room = match &tab.body {
            Body::Terminal(_) => None,
            Body::ControlRoom(r) => Some(r.hwnd),
        };
        (
            tab.panes().iter().map(|p| (p.id, p.hwnd, p.surface)).collect(),
            room,
            remembered,
        )
    };
    if let Some((id, title, cwd)) = remembered {
        // `remember` refuses an empty cwd, loudly: a tab that reopens in the
        // wrong directory is worse than one that does not reopen at all.
        crate::reopen::remember(frame, Some(id), idx, &title, &cwd);
    }
    logf!("[close] tab index {} -> {} pane(s)", idx, doomed.len());
    for (id, hwnd, surface) in doomed {
        free_pane(id, hwnd, surface);
    }
    forget_a_loan_that_went(frame);
    if let Some(hwnd) = room {
        // The panel is a window of ours with no surface behind it. What it
        // showed is the core's and is asked for again when it reopens;
        // which group was selected is kept by `control_room.rs`, not here.
        wlogf!(frame, "[close] tab index {} is the control room; destroying its panel", idx);
        crate::control_room::destroy(HWND(hwnd as *mut c_void));
    }
    logf!("[close] tab index {} panes gone; laying out", idx);
    layout(frame);
    // The terminal the control room was showing may have been in this tab.
    crate::control_room::request_sync();
    wlogf!(frame, "[tab] closed index {}; count now {}", idx, count(frame));
    // Same rule as the creation side: the critical section ended far above.
    crate::uia::tabs_changed(frame);
}

/// `CF_UNICODETEXT`. Spelled numerically because the constant lives behind a
/// feature this crate does not otherwise need.
const CF_UNICODETEXT: u32 = 13;

/// Put text on the Windows clipboard.
///
/// **Returns why, not just whether.** The defect this was pulled out of was
/// precisely a clipboard write that reported success and did nothing, so
/// "tried" and "succeeded" have to be two different readings, and a failure
/// that cannot say which of four calls failed is barely better than a `false`.
pub fn copy_to_clipboard(text: &str) -> Result<(), &'static str> {
    use windows::Win32::System::DataExchange::*;
    use windows::Win32::System::Memory::*;
    let mut wide: Vec<u16> = text.encode_utf16().collect();
    wide.push(0);
    let bytes = wide.len() * 2;
    unsafe {
        // The clipboard is a machine-wide resource and another process can be
        // holding it. This is the failure a user actually hits, and it is
        // transient, so it has to be distinguishable from the rest.
        if OpenClipboard(None).is_err() {
            return Err("OpenClipboard denied (another process holds it)");
        }
        let _ = EmptyClipboard();
        let h = match GlobalAlloc(GMEM_MOVEABLE, bytes) {
            Ok(h) => h,
            Err(_) => {
                let _ = CloseClipboard();
                return Err("GlobalAlloc failed");
            }
        };
        let p = GlobalLock(h);
        if p.is_null() {
            // **`GlobalFree` before returning.** Ownership of `h` passes to
            // the clipboard only when `SetClipboardData` succeeds; on every
            // path before that it is still ours, and the previous version
            // dropped it -- leaking one block per failed copy.
            let _ = windows::Win32::Foundation::GlobalFree(Some(h));
            let _ = CloseClipboard();
            return Err("GlobalLock failed");
        }
        std::ptr::copy_nonoverlapping(wide.as_ptr(), p as *mut u16, wide.len());
        let _ = GlobalUnlock(h);
        let ok = SetClipboardData(CF_UNICODETEXT, Some(windows::Win32::Foundation::HANDLE(h.0)))
            .is_ok();
        if !ok {
            // Same rule: it did not take ownership, so it is still ours.
            let _ = windows::Win32::Foundation::GlobalFree(Some(h));
        }
        let _ = CloseClipboard();
        if ok {
            Ok(())
        } else {
            Err("SetClipboardData failed")
        }
    }
}

/// Read text off the Windows clipboard.
///
/// `CF_UNICODETEXT` only: Windows synthesises it from `CF_TEXT` for us, so
/// asking for the one format covers both without a conversion of our own.
pub fn read_clipboard_text() -> Result<String, &'static str> {
    use windows::Win32::System::DataExchange::*;
    use windows::Win32::System::Memory::*;
    unsafe {
        if !IsClipboardFormatAvailable(CF_UNICODETEXT).is_ok() {
            // Not an error worth alarming about -- an image on the clipboard
            // reaches here -- but it is a different outcome from a failure to
            // open, and the log has to say which.
            return Err("clipboard has no CF_UNICODETEXT");
        }
        if OpenClipboard(None).is_err() {
            return Err("OpenClipboard denied (another process holds it)");
        }
        let h = match GetClipboardData(CF_UNICODETEXT) {
            Ok(h) => h,
            Err(_) => {
                let _ = CloseClipboard();
                return Err("GetClipboardData failed");
            }
        };
        let hg = windows::Win32::Foundation::HGLOBAL(h.0);
        let p = GlobalLock(hg) as *const u16;
        if p.is_null() {
            let _ = CloseClipboard();
            return Err("GlobalLock failed");
        }
        // **The handle belongs to the clipboard, not to us**: it is locked and
        // unlocked, never freed, and it must not be read after CloseClipboard.
        let mut n = 0usize;
        while *p.add(n) != 0 {
            n += 1;
        }
        let text = String::from_utf16_lossy(std::slice::from_raw_parts(p, n));
        let _ = GlobalUnlock(hg);
        let _ = CloseClipboard();
        Ok(text)
    }
}

/// The surface belonging to a pane id.
///
/// **Both clipboard callbacks are handed a pane id**, because `embedded.zig`
/// passes the *surface's* userdata (`self.userdata`), not the runtime's --
/// which is null. So a paste can be completed against the surface that asked
/// for it, and neither callback has to fall back to "whichever surface has
/// focus". That fallback would be wrong in exactly the way tonight's other
/// three defects were wrong, and here it costs nothing to avoid.
// window-free: keyed by pane id, which is unique in the process
pub fn surface_of_pane(pane: u64) -> Surface {
    // Every window: a `PaneId` comes out of one process-wide counter, so it
    // names exactly one pane wherever that pane is.
    with_windows(|ws| {
        ws.iter()
            .flat_map(|w| w.tabs.iter())
            .flat_map(|t| t.panes().iter())
            .find(|p| p.id == pane)
            .map(|p| p.surface as Surface)
            .unwrap_or(std::ptr::null_mut())
    })
}

fn go_fullscreen(frame: HWND) {
    // Same rule as `layout`: every call below re-enters this thread's window
    // procedures, which take the lock. The saved placement is taken out and
    // put back in short critical sections around them, never held across one.
    let saved = { window(frame).and_then(|mut w| w.pre_fullscreen.take()) };
    unsafe {
        if let Some((wp, style)) = saved {
            SetWindowLongPtrW(frame, GWL_STYLE, style);
            let _ = SetWindowPlacement(frame, &wp);
            let _ = SetWindowPos(
                frame,
                None,
                0,
                0,
                0,
                0,
                SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_FRAMECHANGED,
            );
            wlogf!(frame, "[win] fullscreen OFF");
            return;
        }

        let mut wp = WINDOWPLACEMENT {
            length: std::mem::size_of::<WINDOWPLACEMENT>() as u32,
            ..Default::default()
        };
        let _ = GetWindowPlacement(frame, &mut wp);
        let style = GetWindowLongPtrW(frame, GWL_STYLE);

        let mon = MonitorFromWindow(frame, MONITOR_DEFAULTTONEAREST);
        let mut mi = MONITORINFO {
            cbSize: std::mem::size_of::<MONITORINFO>() as u32,
            ..Default::default()
        };
        if !GetMonitorInfoW(mon, &mut mi).as_bool() {
            wlogf!(frame, "[win] fullscreen: GetMonitorInfoW failed, staying windowed");
            return;
        }

        // Recorded before the window changes, so a re-entrant layout during
        // SetWindowPos sees the state that matches the window it is laying out.
        if let Some(mut w) = window(frame) {
            w.pre_fullscreen = Some((wp, style));
        }

        let r = mi.rcMonitor;
        SetWindowLongPtrW(
            frame,
            GWL_STYLE,
            (style & !(WS_OVERLAPPEDWINDOW.0 as isize)) | (WS_POPUP.0 as isize),
        );
        let _ = SetWindowPos(
            frame,
            Some(HWND_TOP),
            r.left,
            r.top,
            r.right - r.left,
            r.bottom - r.top,
            SWP_NOOWNERZORDER | SWP_FRAMECHANGED,
        );
        wlogf!(
            frame,
            "[win] fullscreen ON  monitor {}x{}",
            r.right - r.left,
            r.bottom - r.top
        );
    }
}

/// How many times a drain found no window state. Counted rather than logged
/// every time, for the reason written at the use site.
static NO_TAB_STATE: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// Drain the queue. Called on the main thread only.
pub fn run_ops(frame: HWND, app: App, hinst: windows::Win32::Foundation::HINSTANCE) {
    let delay = ops_delay_ms();
    loop {
        let (op, from, behind) = {
            let Some(mut w) = window(frame) else {
                // The window went while its own pump was draining. Nothing
                // left to run for it, and its queue went with it.
                //
                // **Said out loud, because the way in already says it.**
                // `post_op` names this same condition -- a frame that is in
                // no tab state -- and refuses with a line. Leaving the way
                // out silent is what makes the two halves of the queue's
                // record disagree: the line written when work was accepted
                // has no answering line to pair with, and that gap reads as
                // a pump that stopped dispatching.
                //
                // **The wording is the way in's, with the verb changed**, so
                // the two refusals are told apart by one word and a reader
                // needs no new vocabulary. ⚠️ **The words themselves are not
                // repeated in this comment**: a checker that reads the file
                // as text would find them here and stay green with the line
                // below deleted. ⚠️ **It deliberately does
                // not borrow the vocabulary of the line that announces work
                // starting** -- a refusal that reads like a start would move
                // the ambiguity one step later instead of removing it, and
                // that ambiguity is the whole reason this line exists.
                //
                // **Throttled the way `reg` throttles.** The main loop
                // reaches here once per tick per window, so an unthrottled
                // line would be a flood in exactly the state that most needs
                // reading. ⚠️ **A line here proves it happened; the absence
                // of one proves nothing**, because the throttle drops all
                // but the first and every ten-thousandth.
                let n = NO_TAB_STATE.fetch_add(1, std::sync::atomic::Ordering::Relaxed) + 1;
                // absence: proves nothing -- said again in the vocabulary
                // the checker reads, because the paragraph above already
                // says it in prose and prose is not what it scans.
                if n == 1 || n % 10_000 == 0 {
                    // process-wide: the frame is in no window state, so there
                    // is nothing for this line to be tagged against
                    crate::plogf!(
                        "[ops] #{}: {:?} names no live window; not run",
                        n,
                        frame.0
                    );
                }
                return;
            };
            let Some(head) = w.ops.first() else {
                return;
            };
            // **Not yet due: stop, do not skip.** Skipping to the next op
            // that *is* due would reorder the queue, which is exactly what
            // C6 forbids -- and it would do it only while the hook is on, so
            // the reordering would be invisible in every ordinary run.
            if delay > 0 && (head.at.elapsed().as_millis() as u64) < delay {
                return;
            }
            let q = w.ops.remove(0);
            (q.op, q.from, w.ops.len())
        };

        // **The target is on this line too, and it is the target rather than
        // "the window we are running on".** They are the same window here by
        // construction -- that is what the queue being the window's own
        // means -- and printing it anyway is what makes the pair of lines
        // comparable: a reader matches `queued X for w2` against `running X
        // for w2` without having to know which pump produced the second.
        // The provenance is repeated from the `queued` line so the two can be
        // paired by eye when several ops are in flight -- three `NewTab`s for
        // one window are otherwise three identical lines.
        wlogf!(frame, "[ops] running {} for {}; {} queued behind it (queued from {})",
            op.name(), crate::winid::tag(frame), behind, from);

        // **Every way a tab's tree, the tabs of a window or their order
        // change is an op**, so this is the one place an open project hears
        // of all of them. Told for every op, whatever it is: a write that
        // changes nothing is not made (`project_session::note`). Told
        // *before* the op runs, because several arms below leave the loop
        // body early -- and the write it asks for is a second off at the
        // soonest, by when the op has run.
        //
        // A title is the one thing that arrives here many times a second
        // for as long as an agent works, and is worth least: it may wait
        // longest.
        crate::project_session::note(if matches!(op, Op::SetTabTitle { .. }) {
            polter_projects::autosave::Change::PaneDetail
        } else {
            polter_projects::autosave::Change::Layout
        });

        match op {
            Op::NewTab(cwd) => {
                create_tab_in(frame, app, hinst, cwd);
            }
            Op::NewTabRunning { command, cwd } => {
                wlogf!(frame, "[tab] new tab running {command:?} in {cwd:?}");
                create_tab_with(frame, app, hinst, NewTab { command: Some(command), cwd, ..Default::default() });
            }
            Op::NewWindow => {
                // **A window and then a tab in it, and the log says which of
                // the two failed.** An empty frame on screen and no frame at
                // all are different outcomes with different causes, and a
                // single "new_window failed" could not tell them apart.
                match crate::create_frame_secondary(hinst) {
                    None => wlogf!(frame, "[win] new_window: no frame created"),
                    Some(w2) => {
                        let ok = create_tab(w2, app, hinst);
                        wlogf!(w2, "[win] new_window: frame up, first tab created={}", ok as u8);
                        if !ok {
                            // Nothing to show and nothing to close it with:
                            // an empty frame is the E6 symptom whatever made
                            // it, so it goes the same way a closed one does.
                            wlogf!(w2, "[win] new_window: no tab, so no window");
                            crate::winid::close_window_now(w2);
                        }
                    }
                }
            }
            Op::NewTabWith(spec) => {
                let chat = spec.chat;
                let ok = create_tab_with(frame, app, hinst, spec);
                wlogf!(frame, "[tab] new tab (chat={}) created={}", chat, ok as u8);
            }
            Op::ReopenTab { cwd, title, index } => {
                if !create_tab_in(frame, app, hinst, Some(cwd.clone())) {
                    // Back on the stack: `reopen_last` already popped it, and
                    // an entry dropped here would make the next undo reopen
                    // the wrong tab with nothing to say why.
                    wlogf!(frame, "[reopen] could not create the tab; putting {:?} back", title);
                    // **`None`: there is no tab.** The one this entry names
                    // was destroyed when it was closed, and the replacement
                    // was just refused -- so nothing here has an identity to
                    // give, and saying so is the honest half of the line.
                    crate::reopen::remember(frame, None, index, &title, &cwd);
                    continue;
                }
                // `create_tab_in` appends and activates, so the tab just made
                // is the last one -- and it is picked up **by identity here**,
                // before anything else can reorder, so the rename and the move
                // below cannot land on a different tab.
                let Some(id) = window(frame).and_then(|w| w.tabs.last().map(|t| t.id)) else {
                    continue;
                };
                // **Only if there is one to restore**, and the log below says
                // which happened. Renaming to the empty string would put a
                // blank tab on the strip; renaming to the old shell title
                // would be overwritten by the new shell a moment later, and
                // the line claiming it had been restored would be describing
                // something nobody could see.
                if !title.is_empty() {
                    rename_tab(frame, id, title.clone(), NamedBy::Restored);
                }
                // Back where it was. Clamped by `move_tab_to` itself: the tab
                // list is shorter now than when it was closed, and index 7 of
                // a 3-tab strip has to mean "the end", not "nowhere".
                move_tab_to(frame, id, index);
                // **Both halves are read back, not intended.** The index is
                // where the tab actually is after the move, and the directory
                // is the one `create_pane` actually handed to the surface --
                // W3's K1 floor compares this line against the `cd` output on
                // screen, and a line printed from the copy on the stack would
                // agree with itself while the shell stood somewhere else.
                let used = window(frame)
                    .and_then(|w| w.last_pane_cwd.clone())
                    .unwrap_or_default();
                let at = index_of(frame, id).map(|(i, _)| i).unwrap_or(0);
                // **The log claims only what is on the strip.** These two
                // lines are different claims, and the reason they are two is
                // that a single line saying `restored "tab-alpha"` was true of
                // the host's intent and false of the screen a moment later.
                if title.is_empty() {
                    wlogf!(
                        frame,
                        "[reopen] restored cwd={:?} at index {} of {}; no user title to restore, \
                         the shell names it",
                        used,
                        at,
                        count(frame)
                    );
                } else {
                    wlogf!(
                        frame,
                        "[reopen] restored {:?} cwd={:?} at index {} of {}",
                        title,
                        used,
                        at,
                        count(frame)
                    );
                }
                // **Armed here, not in `reopen_last`.** The tab exists only
                // now; up there it was a queued intention that this arm has a
                // refusal path for.
                crate::reopen::note_reopened(frame, id);
            }
            Op::MoveTabToNewWindow { tab } => {
                move_tab_to_new_window(frame, hinst, tab);
            }
            Op::ToggleControlRoom => toggle_control_room(frame, hinst),
            // The scoped close an agent asked for. Every branch names the
            // tab by identity; see the variant's own note for why.
            Op::PoltergeistClose { tab, scope } => match scope {
                crate::ffi::POLTERGEIST_CLOSE_OTHER_TABS => close_other_tabs(frame, tab),
                crate::ffi::POLTERGEIST_CLOSE_TABS_TO_THE_RIGHT => close_tabs_right_of(frame, tab),
                crate::ffi::POLTERGEIST_CLOSE_WINDOW => {
                    // Through the one terminus, so this leaves the same record
                    // the window's own X does -- and so the log says who asked.
                    crate::winid::close_requested(frame, crate::winid::CloseVia::AgentTool);
                    crate::winid::close_window_now(frame);
                }
                // `this_tab`, and anything the core grows later: closing the
                // named tab is the conservative answer, and it is the one the
                // scope enum's first member asks for.
                _ => close_tab(frame, tab),
            },
            Op::GotoTab(v) => {
                let n = count(frame);
                if n == 0 {
                    continue;
                }
                let cur = active_index(frame);
                let idx = match v {
                    GOTO_TAB_PREVIOUS => (cur + n - 1) % n,
                    GOTO_TAB_NEXT => (cur + 1) % n,
                    GOTO_TAB_LAST => n - 1,
                    // The C enum is 1-based for explicit indices.
                    x if x >= 1 => ((x as usize) - 1).min(n - 1),
                    _ => cur,
                };
                set_active(frame, idx);
            }
            Op::ActivateTab(id) => {
                // `activate_tab` is a no-op for a tab that has gone, which is
                // the right answer here: the client asked for a tab that no
                // longer exists, and inventing a neighbour would be worse
                // than doing nothing.
                activate_tab(frame, id);
            }
            Op::ShowRootMenu => {
                // **The button's rectangle is read here, on this thread, not
                // carried in the op.** A rectangle put into the queue would
                // be where the button was when the client asked; the window
                // can be moved or resized before the op runs, and the menu
                // would then open away from the button that opened it.
                crate::menu::show_root_menu(frame, crate::strip::menu_button_rect(frame));
            }
            Op::MoveTabBy(delta) => {
                // Resolve to an identity here, on the main thread, and hand
                // the rest to the primitive.
                let target = {
                    let Some(win) = window(frame) else { continue };
                    let n = win.tabs.len() as i64;
                    if n < 2 {
                        None
                    } else {
                        let cur = win.active as i64;
                        // Wrap, the way macOS does, so move_tab:1 on the last
                        // tab brings it to the front rather than doing nothing.
                        let mut to = (cur + delta) % n;
                        if to < 0 {
                            to += n;
                        }
                        win.tabs.get(win.active).map(|t| (t.id, to as usize))
                    }
                };
                if let Some((id, to)) = target {
                    move_tab_to(frame, id, to);
                }
            }
            Op::ToggleFullscreen => go_fullscreen(frame),
            Op::ToggleMaximize => unsafe {
                let zoomed = IsZoomed(frame).as_bool();
                let _ = ShowWindow(frame, if zoomed { SW_RESTORE } else { SW_MAXIMIZE });
                wlogf!(frame, "[win] maximize {} -> {}", zoomed, !zoomed);
            },
            Op::ResetWindowSize => {
                // **This window's own first size.** One copy for the
                // process meant `reset_window_size` in window 2 restored the
                // size window 1's first surface had asked for.
                let init = window(frame).and_then(|w| w.initial);
                if let Some((w, h)) = init {
                    unsafe {
                        let _ = ShowWindow(frame, SW_RESTORE);
                        let _ = SetWindowPos(
                            frame,
                            None,
                            0,
                            0,
                            w as i32,
                            h as i32,
                            SWP_NOMOVE | SWP_NOZORDER,
                        );
                    }
                    wlogf!(frame, "[win] reset_window_size -> {}x{}", w, h);
                }
            }
            Op::SetTabTitle { surface, title, explicit } => {
                // **A name somebody asked for outranks the one the program
                // announces, from here on.**
                //
                // Same shape as the `set_window_title` rule: what was said
                // explicitly is what counts, and what a program keeps
                // announcing is only a default for tabs nobody has named.
                // Tabs nobody named are untouched -- they still follow the
                // program, which is what makes a fresh tab show what is
                // running in it.
                //
                // ⚠️ **The cost, chosen rather than overlooked**: once a tab
                // is named, what the program wants to display there never
                // appears again. A supervisor naming a worker so a person can
                // find it on the strip is trading "what is running" for "who
                // this is", deliberately.
                //
                // **`explicit` is what tells the two apart now, not which
                // action this arrived as (task 540).** `set_tab_title`
                // always carries `explicit: true` -- it never comes from a
                // program. `set_title` carries whatever core's own
                // `is_explicit` said: `false` for a program's OSC 0/2 (the
                // common case, still just a default for a tab nobody has
                // named), but `true` when it came from `set_surface_title`
                // -- an agent or a person explicitly naming this terminal,
                // per `src/apprt/action.zig`'s doc comment on
                // `SetTitle.explicit`. Before main.rs read that bit, every
                // `set_title` arrived here as `explicit: false` regardless,
                // and a name set through `set_surface_title` had no
                // protection at all: a real run confirmed the very next OSC
                // 0/2 from the shell silently overwrote it.
                if explicit {
                    match tab_of_surface(surface as Surface) {
                        // Empty: the name somebody chose ends, and the tab
                        // follows the program again (task 1735).
                        Some((owner, id)) if rules::chosen_title(&title) == rules::ChosenTitle::Unpin => {
                            clear_tab_name(owner, id, surface);
                            continue;
                        }
                        Some((owner, id)) => {
                            rename_tab(owner, id, title.clone(), NamedBy::Tool);
                            wlogf!(owner, "[tab] set_tab_title {:?} pinned; the program's own title will not replace it", title);
                            unsafe {
                                let _ = InvalidateRect(Some(frame), None, false);
                            }
                            continue;
                        }
                        None => {
                            // process-wide: the surface is in no tab, so there
                            // is no window this could belong to
                            plogf!("[tab] set_tab_title {:?}: surface {} is in no tab; nothing named", title, surface);
                            continue;
                        }
                    }
                }
                let outcome = set_shell_title(surface, title.clone());
                unsafe {
                    let _ = InvalidateRect(Some(frame), None, false);
                }
                // The caption, of the window the title landed in: it changes
                // only if that is the terminal in front (task 1600).
                if let ShellTitle::Applied(owner, ..) | ShellTitle::Overridden(owner, ..) = outcome {
                    sync_caption(HWND(owner as *mut c_void));
                }
                // **One line, and it says which of the three happened, and to
                // which tab.** The line that used to be here read
                // `set_tab_title "..."` whatever the outcome and never named a
                // tab -- so a title landing on the wrong one looked exactly
                // like a title landing on the right one.
                // **The window in the tag is the one the title landed in**,
                // which is not necessarily the one draining the queue: a
                // background shell in window 2 renames itself while window 1
                // is the one being pumped.
                match outcome {
                    ShellTitle::Applied(owner, i, n) => {
                        let owner = HWND(owner as *mut c_void);
                        wlogf!(owner, "[tab] set_tab_title {:?} on tab {} of {}", title, i + 1, n)
                    }
                    ShellTitle::Overridden(owner, i, n, by) => {
                        let owner = HWND(owner as *mut c_void);
                        wlogf!(owner,
                            "[tab] the program's title {:?} was turned away on tab {} of {}; {}",
                            title,
                            i + 1,
                            n,
                            by.describe()
                        )
                    }
                    // process-wide: no tab in any window owns this surface,
                    // so there is no window this line belongs to. **`frame` is
                    // in scope and is the wrong answer**: it is the window
                    // draining the queue, and the two arms above deliberately
                    // tag with the window the title *landed* in for exactly
                    // that reason. Naming the pump here would read like a
                    // window that dropped a title, which no window did.
                    ShellTitle::NoSuchSurface => plogf!(
                        "[tab] set_tab_title {:?} dropped: no tab owns surface {:?}",
                        title,
                        surface as *const std::ffi::c_void
                    ),
                }
            }
            Op::CopyTitleToClipboard => {
                let title = {
                    window(frame)
                        .and_then(|w| w.tabs.get(w.active).map(|t| t.title.clone()))
                        .unwrap_or_default()
                };
                let ok = copy_to_clipboard(&title).is_ok();
                wlogf!(frame, "[win] copy_title_to_clipboard {:?} -> {}", title, ok);
            }
            Op::ApplyLayout(shape, at, outcome) => {
                let answer = apply_layout(frame, app, hinst, &shape, at);
                if let Ok(mut cell) = outcome.lock() {
                    *cell = Some(answer);
                }
            }
            Op::ArrangeLayout(shape, at, into, outcome) => {
                let answer = arrange_layout(frame, app, hinst, &shape, at, into);
                if let Ok(mut cell) = outcome.lock() {
                    *cell = Some(answer);
                }
            }
            Op::MoveTabForTool(surface, index, window, outcome) => {
                let answer = move_tab_for_tool(surface, index, window);
                if let Ok(mut cell) = outcome.lock() {
                    *cell = Some(answer);
                }
            }
            Op::MovePaneForTool(surface, onto, split_right, outcome) => {
                let answer = move_pane_for_tool(surface, onto, split_right);
                if let Ok(mut cell) = outcome.lock() {
                    *cell = Some(answer);
                }
            }
            Op::NewSplit(dir, cwd, at, asked_by_core) => {
                // `ghostty_action_split_direction_e`
                let d = match dir {
                    1 => NewSplit::Down,
                    2 => NewSplit::Left,
                    3 => NewSplit::Up,
                    _ => NewSplit::Right,
                };
                // **The outcome line, next to the `[ops] running NewSplit`
                // that is already unconditional.** A start with no end is
                // what made a swallowed split read as a core that would not
                // draw; see `split_pane`.
                let ok = split_pane(frame, app, hinst, d, cwd, at, asked_by_core);
                wlogf!(frame, "[ops] NewSplit finished: split={}", ok as u8);
            }
            Op::PaneStack(verb, at) => {
                let ok = pane_stack(frame, app, hinst, verb, at, StackNewBy::Person);
                wlogf!(frame, "[ops] PaneStack {:?} finished: done={}", verb, ok as u8);
            }
            Op::WorkerStacked(cwd, at) => {
                let ok = pane_stack(frame, app, hinst, polter_split_tree::stack::Verb::New, at, StackNewBy::Core(cwd));
                wlogf!(frame, "[ops] WorkerStacked finished: done={}", ok as u8);
            }
            Op::GotoSplit(v, at) => {
                if front_has_no_splits(frame, "goto_split") {
                    continue;
                }
                // `ghostty_action_goto_split_e`
                let f = match v {
                    0 => Focus::Previous,
                    1 => Focus::Next,
                    2 => Focus::Spatial(Side::Up),
                    3 => Focus::Spatial(Side::Left),
                    4 => Focus::Spatial(Side::Down),
                    _ => Focus::Spatial(Side::Right),
                };
                let target = {
                    window(frame).and_then(|w| {
                        w.tabs
                            .get(w.active)
                            .and_then(|t| t.terminal())
                            .and_then(|t| t.tree.focus_target(f, acting_pane(t, at)))
                    })
                };
                match target {
                    Some(id) => {
                        // **Both of these were `if let` with no `else`.** That
                        // is the swallow shape the 448 census named and did
                        // not cover -- it only read `let .. else` -- and it
                        // was sitting in the function the investigation was
                        // standing in. Either miss leaves `tab.focused`
                        // pointing at the old pane while everything below
                        // carries on as though it had moved.
                        let recorded = match window(frame) {
                            Some(mut win) => {
                                let a = win.active;
                                match win.tabs.get_mut(a).and_then(|t| t.terminal_mut()) {
                                    Some(tab) => {
                                        tab.focused = id;
                                        true
                                    }
                                    None => {
                                        wlogf!(
                                            frame,
                                            "[split] focus -> pane {} not recorded: \
                                             this window has no tab {}",
                                            id, a
                                        );
                                        false
                                    }
                                }
                            }
                            None => {
                                wlogf!(
                                    frame,
                                    "[split] focus -> pane {} not recorded: that window is gone",
                                    id
                                );
                                false
                            }
                        };
                        focus_active(frame);
                        // **Read back, not assumed.** This line used to be
                        // printed unconditionally, and three separate paths
                        // could make it a lie. Its *absence* was still good
                        // evidence -- that is how a hang inside `focus_active`
                        // was found -- but nobody could use it the other way
                        // round, and "no positive record of a focus change
                        // that worked" cost this investigation a day.
                        //
                        // `model` and `win32` are printed separately because
                        // they fail separately; see `focus_verdict`.
                        let (model, win32) = focus_verdict(frame, id);
                        logf!(
                            "[split] focus -> pane {}: recorded={} model={} win32={}",
                            id,
                            recorded as u8,
                            model as u8,
                            win32 as u8
                        );
                    }
                    // No pane that way. Doing nothing is the honest answer;
                    // wrapping would put focus somewhere the user did not aim.
                    None => wlogf!(frame, "[split] no pane {:?} of the focused one", f),
                }
            }
            Op::ResizeSplit(amount, dir, at) => {
                if front_has_no_splits(frame, "resize_split") {
                    continue;
                }
                // `ghostty_action_resize_split_direction_e`
                let side = match dir {
                    0 => Side::Up,
                    1 => Side::Down,
                    2 => Side::Left,
                    _ => Side::Right,
                };
                let out = {
                    let Some(win) = window(frame) else { continue };
                    let sh = strip_h(win.scale);
                    let cur = win.tabs.get(win.active).and_then(|t| t.terminal());
                    match (content_bounds(frame, sh), cur) {
                        (Some(b), Some(tab)) => {
                            let p = acting_pane(tab, at);
                            Some((tab.tree.resize(p, amount, side, b), p))
                        }
                        _ => None,
                    }
                };
                if let Some((res, focused)) = out {
                    match res {
                        Ok(t) => {
                            {
                                if let Some(mut win) = window(frame) {
                                    let a = win.active;
                                    if let Some(tab) = win.tabs.get_mut(a).and_then(|t| t.terminal_mut()) {
                                        tab.tree = t;
                                    }
                                }
                            }
                            layout(frame);
                            wlogf!(frame, "[split] resize pane {} by {} {:?}", focused, amount, side);
                        }
                        Err(e) => wlogf!(frame, "[split] resize refused: {:?}", e),
                    }
                }
            }
            Op::EqualizeSplits => {
                if front_has_no_splits(frame, "equalize_splits") {
                    continue;
                }
                {
                    if let Some(mut win) = window(frame) {
                        let a = win.active;
                        if let Some(tab) = win.tabs.get_mut(a).and_then(|t| t.terminal_mut()) {
                            tab.tree = tab.tree.equalize();
                        }
                    }
                }
                layout(frame);
                wlogf!(frame, "[split] equalized");
            }
            Op::ToggleSplitZoom(at) => {
                if front_has_no_splits(frame, "toggle_split_zoom") {
                    continue;
                }
                let zoomed = {
                    // **The toggle happens inside the closure**, because the
                    // guard owns the lock and a `&mut Tab` cannot leave it.
                    window(frame)
                        .and_then(|mut w| {
                            let a = w.active;
                            w.tabs.get_mut(a).and_then(|t| t.terminal_mut()).map(|tab| {
                                tab.tree = tab.tree.toggle_zoom(acting_pane(tab, at));
                                tab.tree.zoomed()
                            })
                        })
                        .flatten()
                };
                layout(frame);
                wlogf!(frame, "[split] zoom -> {:?}", zoomed);
            }
            Op::ClosePane(id) => {
                let ok = close_pane(frame, id);
                wlogf!(frame, "[ops] ClosePane {} finished: closed={}", id, ok as u8);
            }
            Op::ToggleQuickTerminal => crate::quick::toggle(app, hinst),
            Op::PresentTerminal(surface) => present_terminal(frame, surface),
            Op::Highlight(surface, seconds, label, outcome) => {
                let answer = crate::highlight::light_up(frame, surface, seconds, label);
                if let Ok(mut o) = outcome.lock() {
                    *o = Some(answer);
                }
            }
        }
    }
}

/// `WM_GETMINMAXINFO`: turn the core's cell-derived limit into a frame size.
///
/// The core reports a *client* minimum (cells x cell size); Windows asks
/// about the whole window, so the non-client area and the tab strip have to
/// be added back or the terminal ends up one row short of what the core
/// asked for.
/// **Answered for the frame the message arrived at.** `WM_GETMINMAXINFO` is
/// per window, and the limits used to be one set for the process -- so a
/// floor computed from window 2's cell grid became the size window 1 could
/// not be dragged below.
pub fn apply_min_max(frame: HWND, mmi: *mut MINMAXINFO) {
    let Some((min_w, min_h, max_w, max_h, scale)) = window(frame)
        .map(|w| (w.min_w, w.min_h, w.max_w, w.max_h, w.scale))
    else {
        return;
    };
    if min_w == 0 && min_h == 0 && max_w == 0 && max_h == 0 {
        return;
    }
    // **No `AdjustWindowRectEx` any more.** With the custom frame the client
    // area *is* the window rect (see shell.rs), so there is no caption or
    // border to add back. Asking Windows for the non-client size of a
    // `WS_OVERLAPPEDWINDOW` would add a caption that is not there and make
    // the minimum a titlebar too tall -- a wrong number that nothing would
    // ever report.
    let sh = strip_h(scale);
    unsafe {
        if min_w > 0 || min_h > 0 {
            (*mmi).ptMinTrackSize.x = min_w as i32;
            (*mmi).ptMinTrackSize.y = min_h as i32 + sh;
        }
        // A zero maximum means "no maximum" -- that is what the core sends
        // today, and clamping to zero would make the window unresizable.
        if max_w > 0 && max_h > 0 {
            (*mmi).ptMaxTrackSize.x = max_w as i32;
            (*mmi).ptMaxTrackSize.y = max_h as i32 + sh;
        }
    }
}

/// How many layouts have run, so the per-pane lines can be bounded.
static LAYOUTS: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);

/// How many times the surface was resized and told the core.
static SIZES: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);

/// Which wheel a notch came from. The conversion is identical on both axes;
/// only the system setting and which offset the core is handed differ.
#[derive(Clone, Copy, PartialEq, Eq)]
enum WheelAxis {
    Vertical,
    Horizontal,
}

impl WheelAxis {
    /// The per-axis system preference. **Both are "how far one notch goes",
    /// set by the user**, and both are read rather than assumed for the same
    /// reason: on this platform the wheel speed a person expects is the one
    /// they set in Windows.
    fn setting(self) -> windows::Win32::UI::WindowsAndMessaging::SYSTEM_PARAMETERS_INFO_ACTION {
        match self {
            WheelAxis::Vertical => {
                windows::Win32::UI::WindowsAndMessaging::SPI_GETWHEELSCROLLLINES
            }
            WheelAxis::Horizontal => {
                windows::Win32::UI::WindowsAndMessaging::SPI_GETWHEELSCROLLCHARS
            }
        }
    }

    fn name(self) -> &'static str {
        match self {
            WheelAxis::Vertical => "vertical",
            WheelAxis::Horizontal => "horizontal",
        }
    }
}

/// How many wheel notches have been forwarded, so the first few can be logged
/// without a line per notch for the life of the process.
static WHEELS: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);

/// How many WM_PAINT the surface window has been sent.
static PAINT_MSGS: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);

/// The window that owns one surface: a child of the frame, or -- under
/// `--toplevel` -- a top-level window of its own.
/// Tell the core where the pointer is.
///
/// # The one conversion that is wrong invisibly
///
/// `LPARAM` carries client coordinates, and in a per-monitor-aware process
/// those are **physical pixels**. The core wants **unscaled** ones: its
/// `cursorPosCallback` multiplies by the content scale itself
/// (`embedded.zig`'s `cursorPosToPixels`), using the very scale this host
/// passed to `ghostty_surface_set_content_scale`.
///
/// So the two have to be divided back out here. **At 100% the bug is
/// invisible** -- scale is 1 and the wrong version is the right version --
/// and it only appears on a display where somebody would report it as "the
/// selection is offset", which points at the selection code rather than at
/// this line.
///
/// The scale is taken from the window rather than measured from anything
/// drawn: a screenshot's reported scale on the test machine is not the real
/// one, and geometry read back from an image would inherit that.
fn mouse_pos(pane: HWND, lp: LPARAM) {
    let s = surface_of(pane);
    if s.is_null() {
        return;
    }
    let Some(frame) = crate::winid::frame_of_window(pane) else {
        return;
    };
    let scale = scale_of(frame).max(0.01);
    let x = (lp.0 & 0xFFFF) as i16 as f64;
    let y = ((lp.0 >> 16) & 0xFFFF) as i16 as f64;
    unsafe { (api().surface_mouse_pos)(s, x / scale, y / scale, crate::keys::mods()) };

    // **This is not here for a defect. It is here because two causes would
    // have produced the same screen, and the reading told them apart.**
    //
    // A selection was reported landing at exactly 1.5x the pointer on a 150%
    // display. That single observation has two causes with opposite fixes:
    // the conversion is inverted and should multiply, or the conversion is
    // right and this divisor is 1.0 -- dividing by nothing while the core
    // goes on multiplying by its own 1.5. Flipping the arithmetic would make
    // the second *look* fixed at 150% and be wrong at every other scale
    // (1.56x at 125%, 3.06x at 175%), so the number was printed before
    // anything was changed.
    //
    // **The real machine then said `content_scale=1.5` and `divisor=1.5`,
    // and `31 / 1.5 * 1.5 = 31`.** The conversion here was never wrong.
    //
    // The 1.5 was in the measurement: the probe injecting the coordinates was
    // a DPI-unaware process, so Windows scaled everything it asked for by 1.5
    // on the way to the desktop, and it then compared the coordinates *it had
    // asked for* against a screenshot in physical pixels. The highlight had
    // been under the pointer the whole time.
    //
    // **So these two lines stay, and what they are for has changed**: they
    // are not evidence of a fault, they are what makes this arithmetic
    // checkable the next time somebody suspects it -- and the next suspicion
    // is likely, because everything here is invisible at 100%.
    //
    // # The rule that would have caught it at the source
    //
    // **Any probe that injects mouse coordinates must make its own process
    // DPI-aware first, and must read the position back with `GetCursorPos`
    // after `SetCursorPos`.** A read-back that does not equal the request
    // means the probe is working in a different coordinate space from the
    // thing it is measuring, and every number it produces afterwards is
    // consistent, plausible, and about something else.
    //
    // **Once per drag, not once per move.** A line per `WM_MOUSEMOVE` is
    // thousands of lines a second and would push the interesting ones out of
    // reach; the divisor cannot change within one drag, so the first sample
    // after each press says everything a whole drag would.
    if MOUSE_SAMPLE.swap(false, std::sync::atomic::Ordering::Relaxed) {
        wlogf!(
            frame,
            "[mouse] pos client=({},{}) divisor={} -> sent=({:.2},{:.2})",
            x, y, scale, x / scale, y / scale
        );
    }
}

/// Set on each button press so the next motion reports its arithmetic once.
///
/// **An instrument, and it changes only what is visible**: nothing reads it
/// to decide where a message goes, and clearing it cannot alter a coordinate.
static MOUSE_SAMPLE: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(true);

/// Tell the core a button went down or came up.
///
/// **Position first, always.** The core resolves a click against wherever it
/// last believes the pointer is, so a button reported before the position it
/// happened at selects from the previous point. Every caller here sends
/// `mouse_pos` immediately before -- except the capture-lost arm, which has
/// `WM_MOUSEWHEEL`: hand the notch to the core as wheel ticks.
///
/// # Three different features come out of this one call
///
/// It is worth knowing before touching it, because "the wheel works now" can
/// be true of one of them and false of the other two:
///
///   1. scrolling the scrollback, when nothing else claims the wheel;
///   2. **mouse reporting** -- with `?1000h` and friends on, `scrollCallback`
///      turns each notch into a button-4/5 report, which is how a mouse-aware
///      full-screen program sees the wheel;
///   3. **alternate scroll** -- on the alt screen with no reporting enabled,
///      the same call turns notches into cursor keys, which is what makes the
///      wheel work in `less`, `man` and `vim`.
///
/// All three are on the far side of `ghostty_surface_mouse_scroll`, so none
/// of them existed while this was unwired, and all three arrive together.
///
/// # What Windows gives, and what the core wants
///
/// `wDelta` arrives as a multiple of `WHEEL_DELTA` (120), so dividing by 120
/// gives notches; a high-resolution wheel sends less than 120 at a time and
/// the fraction is passed through, which the core supports.
///
/// **The core wants ticks and multiplies by the cell height and the user's
/// `mouse-scroll-multiplier` itself**, so neither of those is applied here.
///
/// # Why the system setting *is* applied here, and where that diverges
///
/// `SPI_GETWHEELSCROLLLINES` is the number of lines Windows says one notch
/// moves -- three by default, and **the user sets it**. Ghostty's own model is
/// one notch equals one cell times its own multiplier, so on other platforms
/// that system preference plays no part.
///
/// **This host applies it, and that is a deliberate divergence from the other
/// platforms**, on the same grounds as the eight keybindings this fork adds:
/// a terminal on Windows is a Windows program, and the wheel speed a person
/// expects is the one they set in Windows. Without it the wheel is three times
/// slower than every other window on the machine and the setting they changed
/// does nothing.
///
/// **The two multipliers are not the same quantity**: the system setting is
/// the platform convention (notch -> lines), `mouse-scroll-multiplier` is the
/// person's preference about *this* application. Applying both is correct;
/// applying either one twice is not.
///
/// **Divergences are fine, silent divergences are not**, which is why this
/// paragraph is here and why the value is logged the first few times.
///
/// # `WHEEL_PAGESCROLL`
///
/// That setting can be `WHEEL_PAGESCROLL` (`0xFFFF_FFFF`), meaning "one notch
/// scrolls a screenful". **It is a real option in the Windows mouse control
/// panel, not a theoretical edge**, and multiplying by it as if it were a line
/// count gives four billion lines per notch. It gets its own branch, and a log
/// line, because a wheel that scrolls to the end of the buffer on one notch
/// would otherwise look like a scrolling bug rather than a setting.
///
/// # Horizontal, and a wrong reason that was nearly kept
///
/// `WM_MOUSEHWHEEL` goes through here too, on the other axis.
///
/// **It was first left out, and the argument for leaving it out was itself
/// unverified**: "almost no mouse can produce one, so it would be code that
/// ships without ever being run". Nobody measured that. It is false --
/// **Windows precision touchpads send `WM_MOUSEHWHEEL` for a two-finger
/// sideways swipe**, and tilt wheels send it too; on a laptop it is ordinary
/// input.
///
/// The reasoning is worth keeping because of *which* lesson it misused. The
/// rule about code that is written and never run demands **finding out
/// whether it runs**; it was used instead to justify *assuming* it does not.
/// **A reason that sounds sufficient is the thing that stops the checking.**
///
/// The machine these are tested on is a desktop with an external mouse, so
/// the horizontal path most likely cannot be exercised there. It is written
/// anyway, and the criteria say **"cannot be verified here"** rather than
/// leaving the row out: an item marked unverifiable and an item that is
/// missing look different on a list, and only the second one gets read as
/// done.
fn mouse_wheel(pane: HWND, wp: WPARAM, axis: WheelAxis) {
    let s = surface_of(pane);
    if s.is_null() {
        return;
    }
    let delta = ((wp.0 >> 16) & 0xFFFF) as i16 as f64;
    let notches = delta / 120.0;

    let mut lines_raw: u32 = 3;
    let ok = unsafe {
        windows::Win32::UI::WindowsAndMessaging::SystemParametersInfoW(
            axis.setting(),
            0,
            Some(&mut lines_raw as *mut u32 as *mut std::ffi::c_void),
            windows::Win32::UI::WindowsAndMessaging::SYSTEM_PARAMETERS_INFO_UPDATE_FLAGS(0),
        )
    };
    if ok.is_err() {
        // Not fatal and not silent: three is Windows' own default, so the
        // wheel still behaves like the rest of the system, but a reader
        // comparing speeds needs to know the setting was never read.
        crate::hlogf!(
            pane,
            "[mouse] {} wheel: SystemParametersInfoW failed; falling back to 3 per notch",
            axis.name()
        );
        lines_raw = 3;
    }

    const WHEEL_PAGESCROLL: u32 = u32::MAX;
    // **Anything past this is treated as a mistake rather than a preference.**
    // The documented sentinel is handled by name below; this catches the rest
    // -- a value that is neither the sentinel nor plausible. Without it, one
    // unexpected number turns every notch into a jump to the end of the
    // buffer, and that reads as a scrolling bug rather than as a setting.
    const ABSURD: u32 = 100;
    let (lines, paged) = if lines_raw == WHEEL_PAGESCROLL {
        // "One screenful per notch." Sent as a large-but-sane number rather
        // than the sentinel; the core scrolls by rows and has no page concept
        // at this entry point.
        (25.0_f64, true)
    } else if lines_raw > ABSURD {
        crate::hlogf!(
            pane,
            "[mouse] {} wheel: the system says {} per notch, which is past anything \
             plausible; using 3. (Not silently: a wheel behaving oddly should be \
             traceable to the number it was given.)",
            axis.name(),
            lines_raw
        );
        (3.0_f64, false)
    } else {
        (lines_raw as f64, false)
    };

    let off = notches * lines;
    let n = WHEELS.fetch_add(1, std::sync::atomic::Ordering::Relaxed) + 1;
    if n <= 5 || paged {
        crate::hlogf!(
            pane,
            "[mouse] wheel axis={} delta={} notches={:.3} per_notch={}{} -> off={:.3}",
            axis.name(),
            delta,
            notches,
            lines,
            if paged { " (WHEEL_PAGESCROLL: one screenful per notch, sent as 25)" } else { "" },
            off
        );
    }

    // **Signs pass straight through on both axes.** Win32: a positive
    // vertical delta is away from the user, a positive horizontal delta is to
    // the right. The core: positive is up, positive is right. No negation --
    // and a negation added "to be safe" would be invisible to any criterion
    // that only asks whether the view moved.
    let (xoff, yoff) = match axis {
        WheelAxis::Vertical => (0.0, off),
        WheelAxis::Horizontal => (off, 0.0),
    };
    unsafe { (api().surface_mouse_scroll)(s, xoff, yoff, 0) };
}

/// Which pane the core has been told is holding the left button, or 0.
///
/// **One `PRESS` gets exactly one `RELEASE`, and this is what enforces it.**
/// Capture on Win32 ends in two ways that look the same from here: we give it
/// back with `ReleaseCapture`, or something takes it. **Both send
/// `WM_CAPTURECHANGED` to the window that had it** -- so the ordinary click
/// path was
///
///   `WM_LBUTTONUP` -> release -> `ReleaseCapture()` -> `WM_CAPTURECHANGED`
///   -> release
///
/// and the core got two. It was measured on the real machine as a strict
/// doubling: four Ctrl+clicks on a link, eight `open_url` dispatches, the
/// browser called twice each time. The core opens a link inside
/// `if (button == .left and action == .release)` and opens it once per
/// release, so nothing on that side could tell the two apart either.
///
/// A single slot rather than one per pane because Win32 gives capture to one
/// window at a time on a thread, and it stores *which* pane rather than a
/// bare flag so a release can never be attributed to a pane that was not the
/// one holding the button.
static LEFT_DOWN_PANE: std::sync::atomic::AtomicIsize = std::sync::atomic::AtomicIsize::new(0);

/// Tell the core the left button went down on this pane, and remember it.
fn press_left(pane: HWND) {
    LEFT_DOWN_PANE.store(pane.0 as isize, std::sync::atomic::Ordering::Release);
    mouse_button(pane, crate::ffi::MOUSE_PRESS, crate::ffi::MOUSE_LEFT);
}

/// Tell the core the left button came up on this pane -- **at most once per
/// press.** Returns whether the release was actually sent.
///
/// The exchange is what makes it at-most-once: whichever of the two arms runs
/// first takes the slot, and the other finds it empty and says nothing. They
/// run on the same thread, so this could have been a plain load and store;
/// it is an exchange because "only one of these two may win" is the whole
/// property, and writing it as one operation is cheaper than a comment
/// promising the ordering.
fn release_left(pane: HWND) -> bool {
    let key = pane.0 as isize;
    if LEFT_DOWN_PANE
        .compare_exchange(
            key,
            0,
            std::sync::atomic::Ordering::AcqRel,
            std::sync::atomic::Ordering::Acquire,
        )
        .is_err()
    {
        return false;
    }
    mouse_button(pane, crate::ffi::MOUSE_RELEASE, crate::ffi::MOUSE_LEFT);
    true
}

/// Which pane the core has been told is holding the middle button, or 0.
///
/// **The same one-press-one-release slot as `LEFT_DOWN_PANE`, for a different
/// reason.** The middle button takes no capture (see `WM_MBUTTONDOWN`), so
/// its `WM_MBUTTONUP` goes to whichever pane is under the pointer by then --
/// not necessarily the one the press went to. The slot is what sends the
/// release to the pane that saw the press, and sends nothing for a release
/// whose press no pane saw.
static MIDDLE_DOWN_PANE: std::sync::atomic::AtomicIsize = std::sync::atomic::AtomicIsize::new(0);

/// Tell the core the middle button went down on this pane, and remember it.
fn press_middle(pane: HWND) {
    MIDDLE_DOWN_PANE.store(pane.0 as isize, std::sync::atomic::Ordering::Release);
    mouse_button(pane, crate::ffi::MOUSE_PRESS, crate::ffi::MOUSE_MIDDLE);
}

/// Tell the core the middle button came up -- **on the pane that saw the
/// press, at most once per press**, whichever pane the release arrived at.
/// Nothing at all when no pane saw a press.
fn release_middle() {
    let key = MIDDLE_DOWN_PANE.swap(0, std::sync::atomic::Ordering::AcqRel);
    if key != 0 {
        mouse_button(HWND(key as *mut _), crate::ffi::MOUSE_RELEASE, crate::ffi::MOUSE_MIDDLE);
    }
}

/// Which pane the core has been told is holding the right button, or 0,
/// and whether the core took that press (`RIGHT_TAKEN`).
///
/// **The right button goes to the core first, as on macOS** (task 1603;
/// `SurfaceView_AppKit.swift`, `rightMouseDown`). Before this the host
/// handled no right-button message: `DefWindowProcW` turned every release
/// into `WM_CONTEXTMENU`, so `right-click-action`, the word selected under a
/// right click, and a program reporting the mouse (vim, tmux) never saw the
/// button at all. Now the menu is what happens only when the core declines
/// the press -- `polter_control_room::hud::right_up` is the rule.
///
/// The same one-press-one-release slot as `MIDDLE_DOWN_PANE`, and no capture
/// for the same reason: the left arms own it.
static RIGHT_DOWN_PANE: std::sync::atomic::AtomicIsize = std::sync::atomic::AtomicIsize::new(0);
static RIGHT_TAKEN: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

/// Tell the core the right button went down on this pane, and remember it
/// and the core's answer.
fn press_right(pane: HWND) -> bool {
    let taken = mouse_button(pane, crate::ffi::MOUSE_PRESS, crate::ffi::MOUSE_RIGHT);
    RIGHT_TAKEN.store(taken, std::sync::atomic::Ordering::Release);
    RIGHT_DOWN_PANE.store(pane.0 as isize, std::sync::atomic::Ordering::Release);
    taken
}

/// The right button came up over `up_on`. Sends the release to the pane
/// that saw the press -- at most once per press -- and answers whether the
/// terminal's menu should open over `up_on`.
fn release_right(up_on: HWND) -> bool {
    let key = RIGHT_DOWN_PANE.swap(0, std::sync::atomic::Ordering::AcqRel);
    let taken = RIGHT_TAKEN.swap(false, std::sync::atomic::Ordering::AcqRel);
    let press = (key != 0).then_some((key as usize, taken));
    let up = polter_control_room::hud::right_up(press, up_on.0 as usize);
    if let Some(p) = up.release_to {
        mouse_button(HWND(p as *mut _), crate::ffi::MOUSE_RELEASE, crate::ffi::MOUSE_RIGHT);
    }
    up.menu
}

/// Tell the core about a button, and return what it said: `true` when it
/// took the click. Only the right button asks -- a taken right press is
/// what keeps the menu shut. `false` when the pane has no surface, which has
/// no position to report and must not invent one.
fn mouse_button(pane: HWND, state: i32, button: i32) -> bool {
    let s = surface_of(pane);
    if s.is_null() {
        return false;
    }
    unsafe { (api().surface_mouse_button)(s, state, button, crate::keys::mods()) }
}

pub extern "system" fn surface_wndproc(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    unsafe {
        match msg {
            // Same contract as the frame had in M1: we own every pixel.
            WM_ERASEBKGND => LRESULT(1),

            // **The half that makes a pointer shape stick.** The core
            // announces a shape once; Windows asks this question again on
            // every pointer movement, and `DefWindowProcW` answers it with the
            // window class's `IDC_ARROW`. Answering it here -- and returning
            // `1` so nothing downstream gets to answer it again -- is what
            // turns "the shape was recorded" into "the shape is on screen".
            //
            // **`HTCLIENT` only.** The low word is the hit-test code, and a
            // pane is a child window that is almost always client area; the
            // guard is there so that a resize border or a scroll bar, if one
            // ever appears, keeps the cursor Windows chose for it.
            //
            // `false` from `mouse::apply` means the core has not said anything
            // about this surface yet. That falls through rather than defaulting
            // to an arrow here, so the class cursor stays the single place the
            // default is written.
            WM_SETCURSOR => {
                // Over the pane's handle, the move cursor (task 1549).
                if (lp.0 & 0xFFFF) as u32 == HTCLIENT as u32 && crate::panedrag::handle_cursor(hwnd) {
                    return LRESULT(1);
                }
                if (lp.0 & 0xFFFF) as u32 == HTCLIENT as u32 {
                    let s = surface_of(hwnd);
                    if !s.is_null() && crate::mouse::apply(hwnd, s as usize) {
                        return LRESULT(1);
                    }
                }
                DefWindowProcW(hwnd, msg, wp, lp)
            }

            // The core changed the pointer's visibility. Posted rather than
            // done in the action, because `SetCursor` belongs to the thread
            // that owns the window and the action arrives on whichever thread
            // the core is on. See `mouse::on_visibility_message` for why the
            // pointer's position is consulted before anything is hidden.
            crate::mouse::WM_POLTER_MOUSE_VISIBILITY => {
                let s = surface_of(hwnd);
                if !s.is_null() {
                    crate::mouse::on_visibility_message(hwnd, s as usize);
                }
                LRESULT(0)
            }

            WM_PAINT => {
                // Logged whether or not we draw: "the surface window is being
                // asked to paint" and "the main thread drew" are two different
                // claims, and only the second one has a counter today.
                let m = PAINT_MSGS.fetch_add(1, std::sync::atomic::Ordering::Relaxed) + 1;
                if m <= 5 {
                    logf!("[paint] surface window got WM_PAINT #{}", m);
                }
                let s = surface_of(hwnd);
                if !s.is_null() {
                    if crate::draw_on_paint() {
                        let n = crate::paint_tick();
                        // Log generously but bounded: during a resize these
                        // land inside the window where the main loop is
                        // blocked, which is exactly the evidence we are after.
                        if n <= 400 {
                            logf!("[paint] #{} main-thread surface_draw", n);
                        }
                        (api().surface_draw)(s);
                    } else {
                        // **A paint request is answered, not swallowed.**
                        //
                        // ⚠️ This used to fall straight through to
                        // `ValidateRect`: Windows was told the pixels were
                        // fine, and nothing had drawn them. That is the
                        // general form of the defect that showed up after a
                        // rearrangement -- `layout` now refreshes the panes it
                        // moves, but any *other* reason Windows has to ask
                        // (a window uncovered, a monitor change) landed here
                        // and was thrown away just the same.
                        //
                        // `surface_refresh` schedules a render rather than
                        // performing one, so this stays off the drawing path
                        // that `--polter-host-draw-on-paint` exists to experiment with.
                        (api().surface_refresh)(s);
                    }
                }
                let _ = ValidateRect(Some(hwnd), None);
                LRESULT(0)
            }

            WM_SIZE => {
                let w = (lp.0 & 0xFFFF) as u32;
                let h = ((lp.0 >> 16) & 0xFFFF) as u32;
                let s = surface_of(hwnd);
                if !s.is_null() && w > 0 && h > 0 {
                    (api().surface_set_size)(s, w, h);
                    let n = SIZES.fetch_add(1, std::sync::atomic::Ordering::Relaxed) + 1;
                    if n <= 10 {
                        // **The frame is looked up, not assumed from `hwnd`.**
                        // `hwnd` here is a *pane's* window; `wlogf!(hwnd, ..)`
                        // compiles, and then `winid` issues it a window number
                        // of its own -- a window that appears in the log and
                        // has never existed.
                        //
                        // **`winid::frame_of_window`, not `pane_of`.** The
                        // obvious version of this asks the tab model which
                        // pane owns the handle -- and a pane is only in that
                        // model *after* `create_pane` returns, while `WM_SIZE`
                        // arrives during `CreateWindowExW` inside it. So
                        // `pane_of` answers `None` for a perfectly ordinary
                        // pane at exactly the moment this line is written.
                        // Walking to the root window and checking *that*
                        // against the registry works from the frame's
                        // creation, because the frame is registered before it
                        // is shown.
                        match crate::winid::frame_of_window(hwnd) {
                            Some(frame) => wlogf!(
                                frame,
                                "[win] surface {:?} WM_SIZE {}x{} -> set_size (#{})",
                                hwnd.0, w, h, n
                            ),
                            // process-wide: the handle belongs to no
                            // registered frame -- the quick terminal's surface,
                            // or a pane whose window has already gone
                            None => plogf!(
                                "[win] surface {:?} WM_SIZE {}x{} -> set_size (#{}); \
                                 in no tracked window",
                                hwnd.0, w, h, n
                            ),
                        }
                    }
                }
                // The composition is somewhere else on screen now even though
                // its text did not change. TSF does not come back to ask.
                crate::ime_layout_changed();
                LRESULT(0)
            }

            // Keys, and the IME, belong to the surface they were typed into.
            WM_KEYDOWN | WM_SYSKEYDOWN | WM_KEYUP | WM_SYSKEYUP => {
                let s = surface_of(hwnd);
                if s.is_null() {
                    return DefWindowProcW(hwnd, msg, wp, lp);
                }
                crate::keys::handle_key_message(hwnd, msg, wp, lp, s)
            }

            // Fallback for anything the core did not consume as a key.
            // The right button. **The host handled no right-button message at
            // all before this**; a person who selected text and reached for it
            // got nothing back, which is the whole of what
            // `discoverability.md` D2 asks about.
            //
            // `WM_CONTEXTMENU` rather than `WM_RBUTTONUP`: it is the message
            // Windows sends for *every* way of asking for a context menu,
            // including the keyboard's menu key, and handling the mouse one
            // alone would leave that path silent.
            WM_CONTEXTMENU => {
                crate::ctxmenu::on_context_menu(hwnd, lp.0);
                LRESULT(0)
            }

            // The colour rows in that menu are owner-drawn, and its owner is
            // this window (`ctxmenu::show`), so their measuring and drawing
            // come here -- the frame's procedure does the same for the
            // strip's menu (task 1758).
            WM_MEASUREITEM | WM_DRAWITEM | WM_MENUSELECT if crate::swatch_menu::on_owner_message(msg, wp, lp).is_some() => LRESULT(1),

            // **The core first** (task 1603). The press goes to it with the
            // position, and its answer decides the release: taken -- a
            // program reporting the mouse, or a `right-click-action` other
            // than `context-menu` -- and the release is all that follows;
            // declined, and the release goes on to `DefWindowProcW`, whose
            // `WM_CONTEXTMENU` is the arm above. The keyboard's menu key never
            // comes through here and opens the menu as before.
            //
            // No focus change, as on macOS and as the menu has always been:
            // a right click on another pane acts on that pane without asking
            // it to be typed into.
            WM_RBUTTONDOWN => {
                mouse_pos(hwnd, lp);
                let taken = press_right(hwnd);
                // Not rate-gated: a person right-clicks at the speed of a
                // person, and "the core took it" is the line that tells a
                // missing menu apart from a broken one.
                crate::hlogf!(
                    hwnd,
                    "[mouse] right press on {:?}: {}",
                    hwnd.0,
                    if taken { "the core took it, so no menu" } else { "the core left it to the menu" }
                );
                LRESULT(0)
            }
            WM_RBUTTONUP => {
                // A position only for the pane it arrived at; see `WM_MBUTTONUP`.
                if RIGHT_DOWN_PANE.load(std::sync::atomic::Ordering::Acquire) == hwnd.0 as isize {
                    mouse_pos(hwnd, lp);
                }
                if release_right(hwnd) {
                    DefWindowProcW(hwnd, msg, wp, lp)
                } else {
                    LRESULT(0)
                }
            }

            WM_CHAR => {
                let s = surface_of(hwnd);
                let c = wp.0 as u16;
                if !s.is_null() && (c >= 0x20 || c == 0x08 || c == 0x0D || c == 0x09) {
                    let mut buf = [0u8; 8];
                    let txt: &str = char::from_u32(c as u32)
                        .map(|ch| &*ch.encode_utf8(&mut buf))
                        .unwrap_or("");
                    if !txt.is_empty() {
                        (api().surface_text)(s, txt.as_ptr() as *const _, txt.len());
                    }
                }
                LRESULT(0)
            }

            // Clicking a pane is how a user says "type here". With splits
            // that is also how focus moves between them, so it goes through
            // the model rather than straight to SetFocus.
            WM_LBUTTONDOWN => {
                // **The handle is pressed here, in the terminal's own
                // window**: its dots are drawn by a click-through layer
                // above it (`panedrag.rs`). A press on it picks the pane up
                // and the terminal is told nothing -- no selection starts.
                if crate::panedrag::handle_press(hwnd, (lp.0 & 0xFFFF) as i16 as i32, ((lp.0 >> 16) & 0xFFFF) as i16 as i32) {
                    return LRESULT(0);
                }
                // **No frame argument any more, and that is the fix.** This
                // passed `frame_hwnd()` -- the first window -- for a click
                // that arrived at a pane which may belong to any window.
                // `focus_pane_at` now works the frame out from the pane.
                focus_pane_at(hwnd);

                // **Capture, so a drag that leaves the window keeps arriving.**
                // Without it the pointer crossing into the next pane stops
                // sending us `WM_MOUSEMOVE` and the selection freezes where it
                // was, which reads as "selection stops halfway".
                let _ = SetCapture(hwnd);
                MOUSE_SAMPLE.store(true, std::sync::atomic::Ordering::Relaxed);
                mouse_pos(hwnd, lp);
                press_left(hwnd);
                LRESULT(0)
            }

            WM_MOUSEMOVE => {
                mouse_pos(hwnd, lp);
                crate::panedrag::pane_pointer(hwnd);
                LRESULT(0)
            }

            // Asked for by `panedrag::pane_pointer`, for the handle's dots.
            windows::Win32::UI::Controls::WM_MOUSELEAVE => {
                crate::panedrag::pane_pointer_left(hwnd);
                LRESULT(0)
            }

            // **No `mouse_pos` first here, unlike the button arms.**
            // `WM_MOUSEWHEEL`'s lParam is in *screen* coordinates, not client
            // ones -- passing it to `mouse_pos`, which assumes client, would
            // move the core's idea of the pointer to somewhere off the pane.
            WM_MOUSEWHEEL => {
                mouse_wheel(hwnd, wp, WheelAxis::Vertical);
                LRESULT(0)
            }

            // The other axis: precision touchpads send this for a two-finger
            // sideways swipe, and tilt wheels for a tilt.
            WM_MOUSEHWHEEL => {
                mouse_wheel(hwnd, wp, WheelAxis::Horizontal);
                LRESULT(0)
            }

            WM_LBUTTONUP => {
                mouse_pos(hwnd, lp);
                // **The release goes first and `WM_CAPTURECHANGED` finds the
                // slot already empty.** `ReleaseCapture` below sends that
                // message synchronously, so the order here is not a style
                // choice: reversing it would let the capture arm report the
                // release from a position `mouse_pos` had not yet updated.
                release_left(hwnd);
                let _ = ReleaseCapture();
                LRESULT(0)
            }

            // **The middle button. The host forwarded none of it before
            // this**, so `middle-click-action` -- whose Windows default is
            // `clipboard-paste` precisely because this host has no selection
            // clipboard -- was a setting that could never run. The core does
            // the paste itself on the press (`Surface.mouseButtonCallback`);
            // all this has to do is say where and which button, the same two
            // calls the left arms make.
            //
            // ⚠️ **No focus change and no capture, on purpose.** Focus: a
            // middle click on another pane pastes into *that* pane, as on
            // mac, without also asking it to be typed into. Capture: there is
            // one capture per thread and the left arms already own its
            // bookkeeping (`LEFT_DOWN_PANE`, `WM_CAPTURECHANGED`); a middle
            // press taking it would let the middle release end a left drag.
            // `MIDDLE_DOWN_PANE` is what stands in for capture here.
            WM_MBUTTONDOWN => {
                mouse_pos(hwnd, lp);
                press_middle(hwnd);
                LRESULT(0)
            }
            WM_MBUTTONUP => {
                // `lp` is in *this* window's client coordinates, so it is a
                // position only for the pane it arrived at. A release that
                // belongs to another pane goes out without one rather than
                // with a point measured against the wrong window.
                let pressed = MIDDLE_DOWN_PANE.load(std::sync::atomic::Ordering::Acquire);
                if pressed == hwnd.0 as isize {
                    mouse_pos(hwnd, lp);
                }
                release_middle();
                LRESULT(0)
            }

            // **Capture taken away from us, rather than given back.**
            //
            // Windows sends this when something else claims the mouse, when
            // the window is destroyed under a held button, and when an
            // Alt+Tab or a modal steals it. **The button is never released as
            // far as the core is concerned**, so without this arm a drag
            // interrupted that way leaves the core believing the button is
            // still down: every later pointer movement goes on extending a
            // selection nobody is dragging.
            //
            // `ReleaseCapture` is deliberately **not** called here -- capture
            // is already gone, and asking for it back is how the pair stops
            // meaning anything.
            WM_CAPTURECHANGED => {
                // **Only when the button is still down as far as the core is
                // concerned.** This arm exists for capture being *taken* --
                // an Alt+Tab, a modal, the window going away under a held
                // button -- and in that case nothing else will ever send the
                // release. But `ReleaseCapture` in the arm above sends this
                // same message, and an unconditional release here is how one
                // click became two.
                if release_left(hwnd) {
                    wlogf!(
                        frame_of_surface(surface_of(hwnd)).unwrap_or_default(),
                        "[win] capture taken while the left button was down; released it for the core"
                    );
                }
                LRESULT(0)
            }

            // # Two lines, not one, and the pair is the point
            //
            // `ghostty_surface_set_focus` is the only call in these two arms
            // that leaves the host, and on 2026-09-09 it is the last surviving
            // candidate for a permanent block: three separate field captures
            // show `MAIN THREAD BLOCKED` with the ping unanswered and not one
            // `PUMP BUSY`, which rules out the thread still dispatching inside
            // somebody's nested pump.
            //
            // **A single line before the call proves arrival and nothing
            // else** -- a thread that reached it and died in the *next*
            // statement leaves the same log. The pair is what turns the
            // reading into "went in and did not come out", which is the shape
            // the whole `goto_split` diagnosis was built on: two exits in
            // `Op::GotoSplit`, neither line printed.
            //
            // ⚠️ Not rate-gated on purpose. Focus moves at the speed a person
            // clicks, not at the speed of `WM_MOUSEMOVE` -- so unlike the
            // divider drag line, absence here is evidence.
            WM_SETFOCUS => {
                // Whether the keyboard is now in a chat of the control
                // room's (task 2015), or has left one.
                crate::chat_native::focus_went_to(hwnd, HWND(wp.0 as *mut c_void));
                crate::ime_set_window(hwnd);
                // ⚠️ `ime_focus` ends in `ITfThreadMgr::SetFocus`, which is
                // unbounded. **By the readings of 2026-09-09 it is not in the
                // suspect list** (see above); that is a statement about what
                // three captures showed, not a claim that TSF cannot block.
                crate::ime_focus(true);
                let s = surface_of(hwnd);
                if !s.is_null() {
                    let (owner, id) = match pane_of(hwnd) {
                        Some((f, _, id)) => (f, id),
                        None => (GetAncestor(hwnd, GA_ROOT), 0),
                    };
                    wlogf!(owner, "[focus] pane {} taking focus", id);
                    (api().surface_set_focus)(s, true);
                    wlogf!(owner, "[focus] pane {} took focus", id);
                    // The pane in front is what the window's colours follow.
                    crate::shell::recolor(owner);
                    // Its toasts leave the notification centre, as macOS's do.
                    crate::toast::withdraw((api().surface_poltergeist_id)(s));
                    // Used in its own tab, it may be the control room's
                    // supervisor being taken back (task 1758).
                    crate::control_room::pane_took_focus(s);
                }
                LRESULT(0)
            }
            WM_KILLFOCUS => {
                let s = surface_of(hwnd);
                if !s.is_null() {
                    // **This is the one `goto_split` reaches first.** Moving
                    // focus to another pane kills the old pane's focus before
                    // the new one gets it, so of the three `set_focus` calls
                    // one action makes, this is the earliest -- and the first
                    // place a full mailbox would stop the thread.
                    let (owner, id) = match pane_of(hwnd) {
                        Some((f, _, id)) => (f, id),
                        // A pane whose model entry has already gone still has
                        // a window, and the frame it lives in is the only
                        // name left to tag the line with.
                        None => (GetAncestor(hwnd, GA_ROOT), 0),
                    };
                    wlogf!(owner, "[focus] pane {} losing focus", id);
                    (api().surface_set_focus)(s, false);
                    wlogf!(owner, "[focus] pane {} lost focus", id);
                }
                LRESULT(0)
            }

            _ => DefWindowProcW(hwnd, msg, wp, lp),
        }
    }
}

#[cfg(test)]
mod close_confirmation_tests {
    use super::dialogs_for;

    /// ⚠️ **The rule that is easy to get wrong and impossible to see wrong.**
    /// A tab with four busy panes must raise **one** box, not four -- and a
    /// screenshot of the first box looks the same either way.
    #[test]
    fn one_dialog_however_many_panes_are_busy() {
        assert_eq!(dialogs_for(&[true, true, true, true]), 1);
        assert_eq!(dialogs_for(&[true]), 1);
        assert_eq!(dialogs_for(&[false, true, false]), 1);
    }

    /// **The negative control, and it is the load-bearing one.** Without it,
    /// "always asks" passes every test that "asks correctly" passes -- and
    /// "always asks" is the version a user switches off, which brings the
    /// defect back wearing a fixed label.
    #[test]
    fn nothing_busy_asks_nothing() {
        assert_eq!(dialogs_for(&[false, false, false]), 0);
        assert_eq!(dialogs_for(&[false]), 0);
    }

    /// A tab with no panes left is not a question.
    #[test]
    fn nothing_at_all_asks_nothing() {
        assert_eq!(dialogs_for(&[]), 0);
    }
}
