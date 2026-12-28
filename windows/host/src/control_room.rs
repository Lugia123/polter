//! The control room's panel: the one window inside the control room's tab.
//!
//! **This file paints and passes things on. It works nothing out.** What is
//! drawn, where, in which face, weight and colour is
//! `polter_control_room::scene` -- a list of rectangles, words and glyphs --
//! and everything below is the walk over that list into GDI. Which row a
//! click lands on is `ListLayout::row_at`; where the arrow keys go is
//! `list::move_selection`; when looking at a group counts as having seen it
//! is `act::SeenMarker`. The host cannot be run off Windows, so anything
//! here that could be wrong without looking wrong belongs in that crate,
//! where it has tests. `tools/control-room-hosts-do-not-decide.py` reads
//! this file for a row being compared, counted or sorted.
//!
//! **A child window of the frame, like a pane, and not a surface.** The tab
//! model holds it as `tabs::Body::ControlRoom`; `tabs::layout` places it
//! over the content area when its tab is in front and hides it otherwise,
//! and `tabs::focus_active` gives it the keyboard. There is at most one in
//! the application (`tabs::control_rooms`).
//!
//! **Main thread only**: every entry here is a window procedure or is called
//! from one, so the state is a `thread_local` and there is no lock.
//!
//! # Not done in this file yet
//!
//!  * **UI Automation reaches the rows and nothing else** (`uia.rs`): each
//!    group is a list item with what it says and whether it is selected.
//!    The headers, the time band and the right side are not in the tree,
//!    and no event is raised when the selection or a row changes.
//!  * **A supervisor in another window is not shown here**, only pointed
//!    at: moving a terminal between frames is not built. One in a tab of
//!    this window is shown, by `tabs::layout` putting its pane where
//!    `scene::terminal_rect` says.
//!  * **No soft shadows, and no refraction on the chip**: GDI has no blur.
//!    The chip's shadow is flat pieces (`tabstrip::shadow`), and what the
//!    slide has is place, size, lift and the two ways a row is written
//!    (`scene::Lit`).
//!  * **The selection is kept for the life of the process only**, not across
//!    a restart.

use std::cell::{Cell, RefCell};
use std::ffi::c_void;
use std::sync::atomic::{AtomicBool, AtomicIsize, Ordering};
use std::sync::Mutex;

use windows::core::{w, PCWSTR};
use windows::Win32::Foundation::{COLORREF, HINSTANCE, HWND, LPARAM, LRESULT, POINT, RECT, SIZE, WPARAM};
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::UI::HiDpi::GetDpiForWindow;
use windows::Win32::UI::Input::KeyboardAndMouse::{GetFocus, SetFocus, TrackMouseEvent, TME_LEAVE, TRACKMOUSEEVENT, VK_DOWN, VK_ESCAPE, VK_RETURN, VK_TAB, VK_UP};
use windows::Win32::UI::WindowsAndMessaging::*;

use polter_control_room::act::{self, Dwell, SeenMarker};
use polter_control_room::glyph::{self, Outline};
use polter_control_room::layout::{self, ListLayout, Rect, Room};
use polter_control_room::lend::{Detail, Effect, Event, Lending, Place};
use polter_control_room::list::{self, List, Selection};
use polter_control_room::look::{self, selection, side, status, Rgba, Theme};
use polter_control_room::rules;
use polter_control_room::overall;
use polter_control_room::perf::{self, Span};
use polter_control_room::perf_scene::{self, Draw};
use polter_control_room::pulse;
use polter_control_room::{tasks, tasks_scene};
use polter_control_room::rightpage::{self, Page};
use polter_control_room::workdirs;
use polter_control_room::workdirs_scene::{self, RowWhat};
use polter_control_room::scene::{self, Align, Face, Item, Lit, Part, Piece, Side, Style, View};
use polter_control_room::slide;
use polter_control_room::snapshot::Shown;

use polter_split_tree::Rect as TreeRect;

use crate::control_room_source::{self as source, Data};
use crate::i18n::tr;
use crate::{plogf, wlogf};

const CLASS: PCWSTR = w!("PolterControlRoom");

/// The chip's slide: one frame every 16 ms while it is in the air.
const TIMER_SLIDE: usize = 1;
/// The wait before a selected, unseen group counts as seen. One shot.
const TIMER_SEEN: usize = 2;
/// Once a second while a line under a row is due to fold away (task 1661).
const TIMER_UNDER: usize = 3;
/// The performance page asks the core again (task 2015, Q8): every
/// `period_ms` of its answer, two seconds, only while the page is in front.
const TIMER_PERF: usize = 4;
const TIMER_WEB_DEBUGGER: usize = 5;
const ID_WEB_DEBUGGER: u16 = 0x7105;

/// How many mask pixels a device pixel is drawn from, each way. GDI's
/// shapes have hard edges; a shape drawn this much larger and averaged down
/// has soft ones.
const SS: i32 = 4;

/// A slide in progress. Where it ends is not kept: it ends on the selected
/// row, wherever the list has that row at the frame being drawn.
struct Slide {
    from: Rect,
    started: std::time::Instant,
    /// How many times its timer has fired, for the line that says it stopped.
    ticks: u32,
}

struct State {
    hwnd: isize,
    slide: Option<Slide>,
    seen: SeenMarker,
    dwell: Option<Dwell>,
    /// Which group is selected and whose choice that was
    /// (`list::Selection` has the whole rule).
    selection: Selection,
    /// An Alt chord was just performed here, so the `WM_SYSCHAR` that
    /// follows it is not an unknown menu mnemonic to beep at.
    swallow_syschar: bool,
    /// Which terminal is shown on the right, and what the right side says
    /// when none is (`polter_control_room::lend`).
    lending: Lending,
}

/// One row as a UI Automation client is told about it.
///
/// **Owned, and behind a lock rather than in the `thread_local` above**:
/// a provider is called on UI Automation's own thread, where this window's
/// state does not exist. The list is rewritten at the end of every paint,
/// so what a client reads is what is on screen.
#[derive(Clone)]
pub struct UiaRow {
    /// The group's name, which is its identity -- never its place.
    pub group: String,
    /// What the row says when read out (`scene::spoken`).
    pub name: String,
    pub selected: bool,
    /// In the panel's client pixels: left, top, right, bottom -- the part
    /// of the row that is seen, when it is scrolled half out of the list's
    /// room.
    pub rect: (i32, i32, i32, i32),
    /// Scrolled wholly out of the list's room (task 1657): no rectangle,
    /// and `IsOffscreen` says so.
    pub offscreen: bool,
}

static UIA_ROWS: Mutex<Vec<UiaRow>> = Mutex::new(Vec::new());
/// The panel's window, for a provider's thread; 0 when there is none.
static PANEL: AtomicIsize = AtomicIsize::new(0);

/// Whether the panel there is now has finished a paint (`paint` says so in
/// the log, once a panel).
static PAINTED: AtomicBool = AtomicBool::new(false);
/// The group a client asked to have selected, on its way to the window's
/// thread.
static UIA_SELECT: Mutex<Option<String>> = Mutex::new(None);

/// Posted to the panel when `UIA_SELECT` has something in it.
const WM_ROOM_SELECT: u32 = WM_APP + 61;
/// Posted to the panel when what it shows on the right may have to change:
/// see `request_sync`.
const WM_ROOM_SYNC: u32 = WM_APP + 63;
/// A terminal took the keyboard in its own tab while the control room was
/// out of sight (`pane_took_focus`); the terminal is in `RECLAIMED`.
const WM_ROOM_RECLAIM: u32 = WM_APP + 69;

/// The terminal `WM_ROOM_RECLAIM` is about, kept here because a message
/// carries no string. The last one wins: only the latest keyboard matters.
static RECLAIMED: Mutex<Option<String>> = Mutex::new(None);
/// Where the person is may have changed: a window came to the front or
/// left it (task 1505). Posted by `presence_may_have_changed`.
const WM_ROOM_PRESENCE: u32 = WM_APP + 66;

/// Something happened that may change which terminal the control room
/// shows: its tab came to the front or left it, a pane or a tab was closed,
/// a tab was moved to another window.
///
/// **Posted, never done in place.** Most callers are inside `tabs::layout`
/// or a close path, and what this leads to is another layout. Safe from any
/// thread; nothing when there is no panel.
pub fn request_sync() {
    let panel = PANEL.load(Ordering::Acquire);
    if panel != 0 {
        let _ = unsafe { PostMessageW(Some(HWND(panel as *mut c_void)), WM_ROOM_SYNC, WPARAM(0), LPARAM(0)) };
    }
}

/// A pane took the keyboard (`tabs.rs`, `WM_SETFOCUS`). **With the control
/// room out of sight only**, that is the person using a terminal in its own
/// tab -- and if it is the supervisor the control room just put back as it
/// went out of sight, that is taking it back (task 1758,
/// `lend::Event::Reclaimed`; macOS sends the same event from the
/// placeholder in the terminal's own tab, which this host never shows,
/// because here the two are never both in front). With the control room in
/// front a pane taking the keyboard is the person clicking into the
/// terminal shown on its right, which takes nothing back.
///
/// Posted, never done in place: this runs inside a focus change.
pub fn pane_took_focus(surface: crate::ffi::Surface) {
    let Some(hwnd) = panel() else { return };
    if unsafe { IsWindowVisible(hwnd) }.as_bool() || surface.is_null() {
        return;
    }
    let key = rules::key(unsafe { (crate::api().surface_poltergeist_id)(surface) });
    if key.is_empty() {
        return;
    }
    if let Ok(mut r) = RECLAIMED.lock() {
        *r = Some(key);
    }
    let _ = unsafe { PostMessageW(Some(hwnd), WM_ROOM_RECLAIM, WPARAM(0), LPARAM(0)) };
}

/// The terminal shown on the right took or gave up the keyboard: the frame
/// round it says which, so it is drawn again.
pub fn repaint() {
    if let Some(hwnd) = panel() {
        let _ = unsafe { InvalidateRect(Some(hwnd), None, false) };
    }
}

fn detail() -> Detail {
    STATE.with(|s| s.borrow().as_ref().map(|st| st.lending.detail().clone()).unwrap_or(Detail::NothingSelected))
}

/// Tell the lending what is selected now and where its supervisor is, and
/// do what it says: which pane of this window the layout shows on the
/// right, if any.
///
/// **Everything it is told is asked for fresh**: whether the panel is
/// showing, the selection, the supervisor the core names for it, and which
/// window that terminal is in. So it can be called after anything, any
/// number of times; with nothing changed the lending says "nothing to do".
fn sync_loan(hwnd: HWND) {
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    let showing = unsafe { IsWindowVisible(hwnd) }.as_bool();
    let group = selection();
    let supervisor = source::with(|data| match data {
        Data::Ready(r) => group.as_deref().and_then(|id| r.list.row(id)).and_then(|row| row.steward.clone()),
        Data::NotYet => None,
        Data::Unreadable(_) => None,
    });
    let place = match supervisor.as_deref().and_then(crate::tabs::place_of_terminal) {
        Some((home, _)) if home == frame => Place::Here,
        Some(_) => Place::Elsewhere,
        None => Place::Gone,
    };
    // Another tab of this window in front, or not shown yet: nothing is
    // borrowed, and the right side still says what is selected (task 1441
    // -- it used to be told "closing", and forgot).
    let event = if showing { Event::Selected { group, supervisor, place } } else { Event::OutOfSight { group, supervisor, place } };
    lend(hwnd, event);
}

/// Tell the lending `event` and do what it says, in order. Copied out of
/// `STATE` before anything is done: what follows lays the window out.
fn lend(hwnd: HWND, event: Event) {
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    let showing = unsafe { IsWindowVisible(hwnd) }.as_bool();
    let effects = STATE.with(|s| s.borrow_mut().as_mut().map(|st| st.lending.handle(event)).unwrap_or_default());
    if effects.is_empty() {
        return;
    }
    for effect in &effects {
        match effect {
            // The pane never left its tab, so "back" is the layout no
            // longer putting it here; with its home gone there is nothing
            // to put anywhere.
            Effect::GiveBack { terminal, to_home, focus: _ } => {
                // The last frame it showed here, kept for the side to draw
                // under "it is in its own tab" (task 1758) -- taken off the
                // screen, so only while this panel is the thing on it.
                if *to_home && showing {
                    if let Some((home, pane)) = crate::tabs::place_of_terminal(terminal) {
                        if let Some(pane_hwnd) = crate::tabs::pane_hwnd(home, pane) {
                            crate::elsewhere_frame::capture(frame, pane_hwnd, terminal);
                        }
                    }
                }
                crate::tabs::set_lent(frame, None);
                wlogf!(frame, "[control-room] gave back terminal {} (home still there: {})", terminal, to_home);
            }
            Effect::Borrow(loan) => match crate::tabs::place_of_terminal(&loan.terminal) {
                Some((home, pane)) if home == frame => {
                    crate::tabs::set_lent(frame, Some(pane));
                    wlogf!(frame, "[control-room] showing terminal {} (pane {}) for {:?}", loan.terminal, pane, loan.group);
                }
                // It went between the asking and the doing; the next sync
                // says so.
                _ => wlogf!(frame, "[control-room] terminal {} for {:?} is not in this window any more; not shown", loan.terminal, loan.group),
            },
        }
    }
    if showing {
        crate::tabs::layout(frame);
    }
    unsafe {
        let _ = InvalidateRect(Some(hwnd), None, false);
    }
}

/// The rows as they were last painted. Safe from any thread.
pub fn uia_rows() -> Vec<UiaRow> {
    UIA_ROWS.lock().map(|g| g.clone()).unwrap_or_default()
}

/// Where a group's row was last painted, in the panel's client pixels;
/// none for a group that is not listed. **The one place a client's
/// rectangle comes from**: it is the rectangle the paint drew the row in.
pub fn uia_row_rect(group: &str) -> Option<RECT> {
    let rows = UIA_ROWS.lock().ok()?;
    let r = rows.iter().find(|r| r.group == group && !r.offscreen)?;
    Some(RECT { left: r.rect.0, top: r.rect.1, right: r.rect.2, bottom: r.rect.3 })
}

/// Whether row `group` is scrolled wholly out of sight; false for a group
/// not listed, which is gone rather than off screen.
pub fn uia_row_offscreen(group: &str) -> bool {
    UIA_ROWS.lock().ok().is_some_and(|rows| rows.iter().any(|r| r.group == group && r.offscreen))
}

/// The groups listed just before and just after `group`, by name. Found by
/// walking the list for the group itself, never by adding to a position:
/// the list is re-sent whenever anything changes, and a position is only
/// right for the list it was taken from.
pub fn uia_neighbours(group: &str) -> Option<(Option<String>, Option<String>)> {
    let rows = UIA_ROWS.lock().ok()?;
    let mut before: Option<&UiaRow> = None;
    let mut it = rows.iter();
    while let Some(row) = it.next() {
        if row.group == group {
            return Some((before.map(|r| r.group.clone()), it.next().map(|r| r.group.clone())));
        }
        before = Some(row);
    }
    None
}

/// Go to the control room with `group` selected: a click on a notification
/// it raised (task 1505). Opening it, when it is closed, starts on the kept
/// selection, so that is set first; an open one is told to select it. On
/// the window thread, where the balloon's click arrives.
pub fn go_to(group: &str) {
    KEPT.with(|k| *k.borrow_mut() = Some(group.to_string()));
    let _ = uia_select(group);
    let frame = crate::tabs::overlay_frame();
    crate::tabs::post_op(frame, crate::tabs::Op::ToggleControlRoom, "control_room_alert click");
}

/// Select a group for a UI Automation client. Safe from any thread: the
/// selecting happens on the window's own, by a posted message. False when
/// there is no panel to tell.
pub fn uia_select(group: &str) -> bool {
    let panel = PANEL.load(Ordering::Acquire);
    if panel == 0 {
        return false;
    }
    if let Ok(mut pending) = UIA_SELECT.lock() {
        *pending = Some(group.to_string());
    }
    unsafe { PostMessageW(Some(HWND(panel as *mut c_void)), WM_ROOM_SELECT, WPARAM(0), LPARAM(0)) }.is_ok()
}

thread_local! {
    static STATE: RefCell<Option<State>> = const { RefCell::new(None) };
    /// The group the person last selected, by name. **Outside `State` on
    /// purpose**: closing the control room's tab destroys the panel, and
    /// opening it again should find the same group selected. A selection
    /// the core made for them is not kept: a control room reopened with no
    /// choice of the person's own starts on the core's group again.
    static KEPT: RefCell<Option<String>> = const { RefCell::new(None) };
    /// How far the rows are scrolled up, in points (task 1657). **Not in
    /// `State`**: `list_layout` reads it, and is called from inside
    /// borrows of `STATE`.
    static SCROLLED: std::cell::Cell<f64> = const { std::cell::Cell::new(0.0) };
    /// The row the rows were last scrolled to bring into sight: a
    /// selection that is not this one -- made here, by the core, or by a
    /// screen reader -- is brought into sight at the next paint.
    static REVEALED: RefCell<Option<(String, Option<(f64, f64)>)>> = const { RefCell::new(None) };
    /// Which page of the right side each group has in front (task 2015,
    /// Q6; `polter-artifacts/2015/API.md` §4): the host's, by the group's
    /// name, for the life of the process -- never the core's. A group not
    /// in here is on its supervisor's page. **Not in `State`**, for the
    /// reason `SCROLLED` is not: `tabs::layout` asks it.
    static PAGES: RefCell<std::collections::HashMap<String, Page>> = RefCell::new(std::collections::HashMap::new());
}

// ------------------------------------------------- the right side's pages

/// The page `group` has in front.
fn page_of(group: &str) -> Page {
    PAGES.with(|p| p.borrow().get(group).copied().unwrap_or_default())
}

/// Whether the right side's page in front is the one that shows the
/// supervisor's terminal: what `tabs::layout` asks before it places the
/// lent pane, which it hides on any other page. With nothing selected, or a
/// terminal on its own, there are no pages, and a lent terminal is shown.
pub(crate) fn shows_terminal() -> bool {
    selection().is_none_or(|g| page_of(&g).shows_terminal())
}

/// What the pages are told for the selected group: its page, how wide each
/// tab wants to be in the fonts the painter draws with, and the dot's
/// level from the snapshot.
fn page_view(hwnd: HWND, scale: f64, theme: &Theme, group: &str, level: polter_control_room::level::Level) -> rightpage::View {
    let page = page_of(group);
    let mut wants = [0.0; 5];
    let dc = unsafe { GetDC(Some(hwnd)) };
    for p in Page::ALL {
        let label = tr(p.label());
        let style = rightpage::label_style(theme, p == page);
        let w = unsafe { measure_words(dc, scale, &[(label.as_str(), style)]) }.first().copied().unwrap_or(0.0);
        wants[p.index()] = rightpage::want(w, rightpage::mark(p, level, theme, p == page).is_some());
    }
    unsafe { ReleaseDC(Some(hwnd), dc) };
    rightpage::View { page, wants, level }
}

/// The right side as it is drawn and pressed: `rightpage::build` with the
/// selected group's pages. **Every place that asks where something on the
/// right is -- the paint, a press, the take-over button -- asks this**, so
/// that the strip moving the side down cannot move it for one and not the
/// others.
#[allow(clippy::too_many_arguments)]
fn right_paged(
    hwnd: HWND,
    g: &Geometry,
    detail: &Detail,
    row: Option<&list::Row>,
    snapshot: &polter_control_room::snapshot::Snapshot,
    theme: &Theme,
    in_terminal: bool,
    translate: &dyn Fn(&str) -> String,
    notice: Option<&polter_control_room::project_notice::Band>,
) -> rightpage::Paged {
    let view = row.map(|r| page_view(hwnd, g.scale, theme, &r.id, snapshot.resource_level(&r.id)));
    rightpage::build(detail, row, g.room.right.w, g.room.right.h, theme, g.scale, in_terminal, translate, notice, view.as_ref())
}

// ------------------------------------------------- the performance page

/// What the performance page has (task 2015, Q8): the group it is open on,
/// the span its grid shows, the last answer and the curves kept across
/// answers (`perf::Curves`), how far it is scrolled, the cell the pointer
/// is on, and where the last paint put it.
struct Perf {
    group: String,
    span: Span,
    data: Option<perf::Resources>,
    /// The group's own cost, from the same `overall` page the overall view
    /// reads (task 3167). **None is "no strip"**, not an empty one: a core
    /// that has no group yet draws the page exactly as it did.
    overall: Option<overall::Group>,
    /// Why the last `overall` ask had no answer, said once until it changes.
    said_overall: Option<String>,
    curves: perf::Curves,
    scroll: f64,
    hovered: Option<(usize, usize)>,
    /// The page's rectangle in the panel's points and its layout, as the
    /// last paint drew them: what the pointer is measured against.
    drawn: Option<(Rect, perf_scene::Layout)>,
    /// The timer runs, at this period.
    armed: Option<u32>,
    /// Why the last ask had no answer, said once until it changes.
    said: Option<String>,
    /// What the last answer lacked, as last said (`perf_fetch`).
    said_missing: Vec<String>,
    /// The last `perf_scene::drew_line` written (`paint_perf`).
    drew: Option<String>,
}

thread_local! {
    static PERF: RefCell<Option<Perf>> = const { RefCell::new(None) };
}

/// The group whose performance page is in front, when one is: selected,
/// a group, on that page, with the panel showing.
fn perf_group(hwnd: HWND) -> Option<String> {
    if !unsafe { IsWindowVisible(hwnd) }.as_bool() {
        return None;
    }
    let group = selection()?;
    if page_of(&group) != Page::Performance {
        return None;
    }
    let pages = source::with(|data| match data {
        Data::Ready(r) => r.list.row(&group).is_some_and(|row| rightpage::has_pages(&detail(), Some(row))),
        Data::NotYet | Data::Unreadable(_) => false,
    });
    pages.then_some(group)
}

/// Start the page's timer, or stop it, for what is in front now; a group
/// it was not open on starts again from nothing and is asked at once. Any
/// number of times: with nothing changed, nothing is done.
fn perf_sync(hwnd: HWND) {
    let want = perf_group(hwnd);
    let Some(group) = want else {
        let was = PERF.with(|p| p.borrow_mut().as_mut().and_then(|p| p.armed.take()));
        if was.is_some() {
            let _ = unsafe { KillTimer(Some(hwnd), TIMER_PERF) };
            wlogf!(unsafe { GetAncestor(hwnd, GA_ROOT) }, "[control-room] performance page out of sight; its timer is stopped");
        }
        return;
    };
    let start = PERF.with(|p| {
        let mut p = p.borrow_mut();
        let span = p.as_ref().map(|x| x.span).unwrap_or_default();
        match p.as_mut() {
            Some(x) if x.group == group => x.armed.is_none(),
            _ => {
                *p = Some(Perf { group: group.clone(), span, data: None, overall: None, said_overall: None, curves: perf::Curves::default(), scroll: 0.0, hovered: None, drawn: None, armed: None, said: None, said_missing: Vec::new(), drew: None });
                true
            }
        }
    });
    if start {
        perf_arm(hwnd, 2000);
        wlogf!(unsafe { GetAncestor(hwnd, GA_ROOT) }, "[control-room] performance page of {:?} in front; asking every 2 s", group);
        perf_fetch(hwnd);
    }
}

fn perf_arm(hwnd: HWND, period: u32) {
    let period = period.max(250);
    let again = PERF.with(|p| p.borrow_mut().as_mut().map(|x| x.armed.replace(period) != Some(period)).unwrap_or(false));
    if again {
        unsafe { SetTimer(Some(hwnd), TIMER_PERF, period, None) };
    }
}

/// Ask the core for the page now, and keep what it says. Not while the
/// window is behind another (API.md §2.1: "窗口在前台时"); the timer goes
/// on, and the next tick in front asks.
/// What an answer lacked, as one line: the first dozen paths and how many
/// more (`reader`).
fn missing_words(missing: &[String]) -> String {
    const SHOWN: usize = 12;
    let mut out = missing.iter().take(SHOWN).cloned().collect::<Vec<_>>().join(", ");
    if missing.len() > SHOWN {
        out.push_str(&format!(" and {} more", missing.len() - SHOWN));
    }
    out
}

fn perf_fetch(hwnd: HWND) {
    if !in_front(hwnd) {
        return;
    }
    let Some((ask, overall_ask)) = PERF.with(|p| {
        p.borrow()
            .as_ref()
            .map(|x| (perf::request(&x.group, x.span, x.curves.since), overall::request(&x.group)))
    }) else {
        return;
    };
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    let answer = source::page(&ask).and_then(|text| perf::decode(&text).map_err(|e| format!("{e:?}")));
    // **The strip's numbers are a second reader of the `overall` page**
    // (task 3167): the same request the overall view asks, about this group.
    // A core with nothing to say leaves the strip out -- it does not empty
    // it -- and what it said is written down once.
    let overall_answer = source::page(&overall_ask)
        .and_then(|text| overall::decode(&text).map_err(|e| format!("{e:?}")));
    let period = PERF.with(|p| {
        let mut p = p.borrow_mut();
        let x = p.as_mut()?;
        match overall_answer {
            Ok(group) => {
                // **Only this group's block**: a selection that moved between
                // asking and now leaves a stale answer, and the mac host
                // filters by name (`ControlRoomOverall.group(_:named:)`).
                x.overall = group.filter(|g| g.group == x.group);
                x.said_overall = None;
            }
            Err(why) => {
                if x.said_overall.as_deref() != Some(why.as_str()) {
                    wlogf!(frame, "[control-room] performance page of {:?}: no overall answer ({})", x.group, why);
                    x.said_overall = Some(why);
                }
                x.overall = None;
            }
        }
        match answer {
            // An answer about another group -- the selection moved between
            // asking and now -- is not this page's.
            Ok(r) if r.group == x.group => {
                // What the core left out, said when it changes (group seq
                // 309): those items are not drawn, and the rest is.
                // absence: means the last answer lacked nothing, or lacked
                // what the line before said -- it is written on a change.
                if r.missing != x.said_missing {
                    if !r.missing.is_empty() {
                        wlogf!(frame, "[control-room] performance page of {:?}: the answer is missing {}; those are not drawn", x.group, missing_words(&r.missing));
                    }
                    x.said_missing = r.missing.clone();
                }
                x.curves.take(&r);
                let period = r.period_ms as u32;
                x.data = Some(r);
                x.said = None;
                Some(period)
            }
            Ok(_) => None,
            Err(why) => {
                if x.said.as_deref() != Some(why.as_str()) {
                    wlogf!(frame, "[control-room] performance page of {:?}: no answer ({})", x.group, why);
                    x.said = Some(why);
                }
                None
            }
        }
    });
    if let Some(period) = period {
        perf_arm(hwnd, period);
    }
    let _ = unsafe { InvalidateRect(Some(hwnd), None, false) };
}

/// The pointer, at (x, y) in the panel's pixels or gone: the cell it is
/// on, and the panel drawn again when that changed.
fn perf_hover(hwnd: HWND, at: Option<(i32, i32)>) {
    if at.is_some() {
        let mut track = TRACKMOUSEEVENT { cbSize: std::mem::size_of::<TRACKMOUSEEVENT>() as u32, dwFlags: TME_LEAVE, hwndTrack: hwnd, dwHoverTime: 0 };
        let _ = unsafe { TrackMouseEvent(&mut track) };
    }
    let scale = geometry(hwnd).scale;
    let changed = PERF.with(|p| {
        let mut p = p.borrow_mut();
        let Some(x) = p.as_mut() else { return false };
        let cell = match (at, &x.drawn, &x.data) {
            (Some((px, py)), Some((page, lay)), Some(r)) => lay.cell_at(px as f64 / scale - page.x, py as f64 / scale - page.y, r.grid.cells),
            _ => None,
        };
        let changed = cell != x.hovered;
        x.hovered = cell;
        changed
    });
    if changed {
        let _ = unsafe { InvalidateRect(Some(hwnd), None, false) };
    }
}

/// The wheel over the page scrolls it, a notch three rows of the grid.
/// Whether it was over the page.
fn perf_wheel(hwnd: HWND, x: i32, y: i32, delta: i32) -> bool {
    let scale = geometry(hwnd).scale;
    let moved = PERF.with(|p| {
        let mut p = p.borrow_mut();
        let x_ = p.as_mut()?;
        let (page, lay) = x_.drawn.as_ref()?;
        let (px, py) = (x as f64 / scale, y as f64 / scale);
        if px < page.x || px >= page.x + page.w || py < page.y || py >= page.y + page.h {
            return None;
        }
        let by = polter_control_room::panestack::scroll(0, delta, WHEEL_ROWS * polter_control_room::look::perf_grid::ROW_HEIGHT);
        x_.scroll = (x_.scroll + by).clamp(0.0, lay.max_scroll(page.h));
        x_.hovered = None;
        Some(())
    });
    if moved.is_some() {
        let _ = unsafe { InvalidateRect(Some(hwnd), None, false) };
    }
    moved.is_some()
}

/// A press on the span buttons: the grid shows the other span, from
/// nothing -- the curves too, since `since` was the old span's. Whether it
/// was on one.
fn perf_press(hwnd: HWND, x: i32, y: i32) -> bool {
    let scale = geometry(hwnd).scale;
    let picked = PERF.with(|p| {
        let mut p = p.borrow_mut();
        let x_ = p.as_mut()?;
        let (page, lay) = x_.drawn.as_ref()?;
        let span = lay.span_at(x as f64 / scale - page.x, y as f64 / scale - page.y)?;
        if span != x_.span {
            x_.span = span;
            x_.curves.clear();
            x_.data = None;
            x_.hovered = None;
        }
        Some(span)
    });
    let Some(span) = picked else { return false };
    wlogf!(unsafe { GetAncestor(hwnd, GA_ROOT) }, "[control-room] performance page shows {}", span.name());
    perf_fetch(hwnd);
    true
}

/// The performance page, inside `page` of the right side `at`, when it is
/// the page in front and there is an answer to draw. Clipped to the page:
/// the page scrolls under its edges.
unsafe fn paint_perf(dc: HDC, at: Px, page: Rect, theme: &Theme) {
    if selection().map(|g| page_of(&g)) != Some(Page::Performance) {
        // Not in front: where it was last drawn is no longer anywhere, so
        // the wheel, a press and the pointer go to the page that is
        // (0x4881, group seq 221: the task page did not scroll because the
        // performance page, drawn earlier, took the wheel).
        PERF.with(|p| {
            if let Some(x) = p.borrow_mut().as_mut() {
                x.drawn = None;
                x.hovered = None;
            }
        });
        return;
    }
    let scale = at.scale;
    let measuring = RefCell::new(Fonts { dpi: (scale * 96.0).round() as i32, made: Vec::new() });
    let measure = |text: &str, style: &Style| -> f64 {
        if !scene::draws(text) {
            return 0.0;
        }
        let font = measuring.borrow_mut().get(style);
        unsafe { text_width(dc, font, text) as f64 / scale.max(0.1) }
    };
    let origin = Px { scale, ox: at.ox + at.len(page.x), oy: at.oy + at.len(page.y) };
    // The host's `tr`, as the task page has it (task 3157): the strip's
    // words are this host's msgids, marked with `n_` in the crate.
    let translate = |s: &str| tr(s);
    let mut fonts = Fonts { dpi: (scale * 96.0).round() as i32, made: Vec::new() };
    PERF.with(|p| {
        let mut p = p.borrow_mut();
        let Some(x) = p.as_mut() else { return };
        let Some(r) = x.data.as_ref() else {
            x.drawn = None;
            return;
        };
        let lay = perf_scene::layout(r, page.w, x.scroll, theme, &measure, x.overall.as_ref());
        // A page grown shorter scrolls no further than its end.
        let max = lay.max_scroll(page.h);
        let lay = if x.scroll > max {
            x.scroll = max;
            perf_scene::layout(r, page.w, x.scroll, theme, &measure, x.overall.as_ref())
        } else {
            lay
        };
        // What the core sent of the grid and what is laid out of it, as the
        // mac host writes it (group seq 315), when it changes.
        // absence: means it has not changed since the line before.
        let drew = perf_scene::drew_line(r, &lay);
        if x.drew.as_deref() != Some(drew.as_str()) {
            // process-wide: the control room's panel, of which the process has one; a paint names no frame
            plogf!("[control-room] performance page of {:?}: {}", x.group, drew);
            x.drew = Some(drew);
        }
        let draws = perf_scene::build(r, &x.curves, &lay, theme, scale, x.hovered, &measure, x.overall.as_ref(), &translate);
        let clip = origin.rect(Rect { x: 0.0, y: 0.0, w: page.w, h: page.h });
        unsafe {
            let saved = SaveDC(dc);
            IntersectClipRect(dc, clip.left, clip.top, clip.right, clip.bottom);
            paint_draws(dc, origin, &draws, &mut fonts);
            let _ = RestoreDC(dc, saved);
        }
        // Where it was drawn, in the panel's points.
        let right = Rect { x: at.ox as f64 / scale, y: at.oy as f64 / scale, w: 0.0, h: 0.0 };
        x.drawn = Some((Rect { x: right.x + page.x, y: right.y + page.y, ..page }, lay));
    });
}

/// `perf_scene`'s list: its items by the scene's painter, and the arcs and
/// lines that only the page has, with GDI's geometric pens -- round at the
/// ends, as the design's strokes are.
unsafe fn paint_draws(dc: HDC, at: Px, draws: &[Draw], fonts: &mut Fonts) {
    let pen = |color: Rgba, width: f64, dash: Option<(f64, f64)>| unsafe {
        let brush = LOGBRUSH { lbStyle: BS_SOLID, lbColor: rgb(color), lbHatch: 0 };
        let w = (width * at.scale).round().max(1.0) as u32;
        match dash {
            Some((on, off)) => {
                let pattern = [(on * at.scale).round().max(1.0) as u32, (off * at.scale).round().max(1.0) as u32];
                ExtCreatePen(PS_GEOMETRIC | PS_USERSTYLE | PS_ENDCAP_FLAT, w, &brush, Some(&pattern))
            }
            None => ExtCreatePen(PS_GEOMETRIC | PS_SOLID | PS_ENDCAP_ROUND | PS_JOIN_ROUND, w, &brush, None),
        }
    };
    let px = |p: (f64, f64)| POINT { x: at.ox + at.len(p.0), y: at.oy + at.len(p.1) };
    for d in draws {
        match d {
            Draw::Item(item) => unsafe { paint_items(dc, at, std::slice::from_ref(item), fonts, 0.0) },
            // `AngleArc` counts up anticlockwise and draws a line to where
            // the arc starts from where the pen is: the pen is put there
            // first, and the angles are turned round for a screen.
            Draw::Arc { centre, radius, from, sweep, width, color } => unsafe {
                let pen = pen(*color, *width, None);
                let old = SelectObject(dc, pen.into());
                let start = perf_scene::on_circle(*centre, *radius, *from);
                let c = px(*centre);
                let s = px(start);
                let _ = MoveToEx(dc, s.x, s.y, None);
                let _ = AngleArc(dc, c.x, c.y, at.len(*radius).max(0) as u32, -(*from as f32), -(*sweep as f32));
                SelectObject(dc, old);
                let _ = DeleteObject(pen.into());
            },
            Draw::Stroke { points, width, color, dash } => unsafe {
                let pen = pen(*color, *width, *dash);
                let old = SelectObject(dc, pen.into());
                let pts: Vec<POINT> = points.iter().map(|p| px(*p)).collect();
                let _ = Polyline(dc, &pts);
                SelectObject(dc, old);
                let _ = DeleteObject(pen.into());
            },
            // A row of device pixels at a time, each a little less of the
            // colour than the one nearer the edge (#2083).
            Draw::Fade { rect, color, from_top } => unsafe {
                let r = at.rect(*rect);
                let h = (r.bottom - r.top).max(0);
                for i in 0..h {
                    let amount = 1.0 - (i as f64 + 0.5) / h as f64;
                    let y = if *from_top { r.top + i } else { r.bottom - 1 - i };
                    blend(dc, r.left, y, r.right - r.left, 1, *color, amount, &|m| {
                        let _ = PatBlt(m, 0, 0, (r.right - r.left) * SS, SS, WHITENESS);
                    });
                }
            },
            Draw::Area { points, color } => unsafe {
                let brush = CreateSolidBrush(rgb(*color));
                let old_brush = SelectObject(dc, brush.into());
                let old_pen = SelectObject(dc, GetStockObject(NULL_PEN));
                let pts: Vec<POINT> = points.iter().map(|p| px(*p)).collect();
                let _ = Polygon(dc, &pts);
                SelectObject(dc, old_pen);
                SelectObject(dc, old_brush);
                let _ = DeleteObject(brush.into());
            },
        }
    }
}

// ------------------------------------------------------- the task page

/// What the task page has (task 2015, Q10): the group it is open on, the
/// task the arrow keys are on and whether its detail is open, whether the
/// closed ones are listed, the last answer, how far it is scrolled, where
/// the last paint put it, and whether the keys are the page's.
struct TaskPage {
    group: String,
    selected: Option<u64>,
    /// The task whose detail is open: not always the selected one
    /// (`tasks_scene::after_return`).
    open_task: Option<u64>,
    closed: bool,
    data: Option<tasks::Tasks>,
    scroll: f64,
    drawn: Option<(Rect, tasks_scene::Layout)>,
    /// The person pressed on the page, or chose its tab (task 2142): ↑↓,
    /// Enter, c and f are its, until they press on the list.
    keys: bool,
    /// Asked since the page last came in front.
    asked: bool,
    said: Option<String>,
    /// What the last answer lacked, as last said (`tasks_fetch`).
    said_missing: Vec<String>,
    /// What is typed in the filter box: "" while it is open and empty,
    /// none with no box (#2083). **The core filters**: it goes in the
    /// request, asked again at every change.
    filter: Option<String>,
    /// What the pointer is on (#2083).
    hover: Option<tasks_scene::Hover>,
    /// The selected task to be brought back into sight at the next paint,
    /// a line's room round it: the filter cleared, the list back whole
    /// (round 6, F5: it was left wherever the shorter list had been).
    reveal: bool,
    /// The open task's channel, every page read so far (record v2, #3500).
    /// The merge -- duplicates at a page boundary, an older page in front,
    /// a stale page for another task -- is `tasks::ChannelPages`, where it
    /// is tested without a host.
    channel: tasks::ChannelPages,
    /// The cursor of the older page asked for, while one is in flight:
    /// **one shot**, cleared when the answer is merged.
    channel_before: Option<u64>,
}

/// The filter box's text control (#2083), as the name field's
/// (`NameField`): kept apart from `TASKS`, which its procedure would
/// otherwise borrow on every message while the page's code holds it.
struct FilterField {
    edit: isize,
    font: isize,
    brush: isize,
    old_proc: isize,
}

thread_local! {
    static TASKS: RefCell<Option<TaskPage>> = const { RefCell::new(None) };
    /// The task page's tab was chosen: the page has the keys once it is in
    /// front (`tasks_sync`), which may be a page made for another group.
    static TASKS_KEYS_COMING: Cell<bool> = const { Cell::new(false) };
    static FILTER_FIELD: RefCell<Option<FilterField>> = const { RefCell::new(None) };
    /// The input method is composing in the filter box (task 2124): the box
    /// holds no text yet, and its words are not to be drawn over what is
    /// being composed. From `WM_IME_STARTCOMPOSITION` to `WM_IME_ENDCOMPOSITION`.
    static FILTER_COMPOSING: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

/// The filter box said Escape (0), Return (1), ↑ (2) or ↓ (3). Posted, so
/// that the field is not destroyed inside its own procedure.
const WM_ROOM_FILTER: u32 = WM_APP + 73;
/// The filter box's control id, for its `EN_CHANGE`.
const ID_FILTER_FIELD: u16 = 0x7104;

fn filter_edit() -> Option<isize> {
    FILTER_FIELD.with(|f| f.borrow().as_ref().map(|x| x.edit))
}

/// The box's control goes; what it held is let go of.
fn drop_filter_field() {
    let Some(field) = FILTER_FIELD.with(|f| f.borrow_mut().take()) else { return };
    FILTER_COMPOSING.with(|c| c.set(false));
    unsafe {
        let _ = DestroyWindow(HWND(field.edit as *mut c_void));
        let _ = DeleteObject(HFONT(field.font as *mut c_void).into());
        let _ = DeleteObject(HBRUSH(field.brush as *mut c_void).into());
    }
}

/// f: the filter box opens, empty, with the keyboard; the page is asked
/// with it. Its control is put where the layout says at the next paint.
fn begin_filter(hwnd: HWND) {
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    TASKS.with(|t| {
        if let Some(p) = t.borrow_mut().as_mut() {
            if p.filter.is_none() {
                p.filter = Some(String::new());
            }
        }
    });
    if filter_edit().is_none() {
        let g = geometry(hwnd);
        unsafe {
            let hinst: HINSTANCE = windows::Win32::System::LibraryLoader::GetModuleHandleW(None).map(Into::into).unwrap_or_default();
            let made = CreateWindowExW(
                WINDOW_EX_STYLE(0),
                w!("EDIT"),
                PCWSTR::null(),
                WS_CHILD | WS_VISIBLE | WINDOW_STYLE(ES_AUTOHSCROLL as u32),
                0,
                0,
                1,
                1,
                Some(hwnd),
                Some(HMENU(ID_FILTER_FIELD as usize as *mut c_void)),
                Some(hinst),
                None,
            );
            let edit = match made {
                Ok(h) => h,
                Err(e) => {
                    wlogf!(frame, "[control-room] task page: the filter box could not be made: {e:?}");
                    return;
                }
            };
            let dpi = (g.scale * 96.0).round() as i32;
            let font = crate::uifont::make(dpi, look::font::BODY.round() as i32, look::font::WEIGHT_BODY.round() as i32, crate::uifont::ui_face());
            SendMessageW(edit, WM_SETFONT, Some(WPARAM(font.0 as usize)), Some(LPARAM(1)));
            let brush = CreateSolidBrush(rgb(look::theme(dark(hwnd)).terminal_background));
            let old_proc = GetWindowLongPtrW(edit, GWLP_WNDPROC);
            FILTER_FIELD.with(|f| *f.borrow_mut() = Some(FilterField { edit: edit.0 as isize, font: font.0 as isize, brush: brush.0 as isize, old_proc }));
            let proc_: unsafe extern "system" fn(HWND, u32, WPARAM, LPARAM) -> LRESULT = filter_proc;
            SetWindowLongPtrW(edit, GWLP_WNDPROC, proc_ as usize as isize);
        }
    }
    if let Some(edit) = filter_edit() {
        unsafe {
            let _ = SetFocus(Some(HWND(edit as *mut c_void)));
        }
    }
    wlogf!(frame, "[control-room] task page: filter box opened");
    tasks_fetch(hwnd);
}

/// Esc, or the key beside the box: the box goes, and what it found with
/// it; the keys come back to the page.
fn end_filter(hwnd: HWND) {
    let had = TASKS.with(|t| {
        let mut t = t.borrow_mut();
        let p = t.as_mut()?;
        p.keys = true;
        p.reveal = true;
        p.filter.take()
    });
    drop_filter_field();
    unsafe {
        let _ = SetFocus(Some(hwnd));
    }
    if had.is_some() {
        wlogf!(unsafe { GetAncestor(hwnd, GA_ROOT) }, "[control-room] task page: filter cleared");
        tasks_fetch(hwnd);
    }
}

/// What is typed changed: the page is asked again with it.
fn filter_changed(hwnd: HWND) {
    let Some(edit) = filter_edit() else { return };
    let mut buf = [0u16; 256];
    let n = unsafe { GetWindowTextW(HWND(edit as *mut c_void), &mut buf) }.max(0) as usize;
    let text = String::from_utf16_lossy(&buf[..n.min(buf.len())]);
    let changed = TASKS.with(|t| {
        let mut t = t.borrow_mut();
        let p = t.as_mut()?;
        (p.filter.as_deref() != Some(text.as_str())).then(|| {
            p.filter = Some(text);
            // The list the words leave is shorter: the selected one is
            // brought back into sight with it (round 7b, b2').
            p.reveal = true;
        })
    });
    if changed.is_some() {
        tasks_fetch(hwnd);
    }
}

unsafe extern "system" fn filter_proc(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    let old = FILTER_FIELD.with(|f| f.borrow().as_ref().map(|x| x.old_proc));
    let parent = unsafe { GetParent(hwnd) }.unwrap_or_default();
    unsafe {
        if msg == WM_KEYDOWN {
            if wp.0 as u16 == VK_TAB.0 && web_debugger_focus() {
                return LRESULT(0);
            }
            let said = match wp.0 as u16 {
                k if k == VK_ESCAPE.0 => Some(0),
                k if k == VK_RETURN.0 => Some(1),
                k if k == VK_UP.0 => Some(2),
                k if k == VK_DOWN.0 => Some(3),
                _ => None,
            };
            if let Some(said) = said {
                let _ = PostMessageW(Some(parent), WM_ROOM_FILTER, WPARAM(said), LPARAM(0));
                return LRESULT(0);
            }
        }
        // The translated character still targets this edit after focus moves.
        if msg == WM_CHAR && wp.0 == 9 && web_debugger_button().is_some_and(|button| GetFocus() == button) {
            return LRESULT(0);
        }
        // Otherwise the edit control beeps on Return and Escape.
        if msg == WM_CHAR && (wp.0 == 0x0D || wp.0 == 0x1B) {
            return LRESULT(0);
        }
        const WM_IME_STARTCOMPOSITION: u32 = 0x010D;
        const WM_IME_ENDCOMPOSITION: u32 = 0x010E;
        let r = match old {
            Some(old) => CallWindowProcW(std::mem::transmute::<isize, WNDPROC>(old), hwnd, msg, wp, lp),
            None => DefWindowProcW(hwnd, msg, wp, lp),
        };
        if msg == WM_IME_STARTCOMPOSITION || msg == WM_IME_ENDCOMPOSITION {
            FILTER_COMPOSING.with(|c| c.set(msg == WM_IME_STARTCOMPOSITION));
            // The words go (or come back) at once: the box is drawn again.
            let _ = InvalidateRect(Some(hwnd), None, true);
        }
        // The empty box says what goes in it -- the core's words -- painted
        // as the name field's is (`paint_name_placeholder`); **not while the
        // input method is composing** (task 2124: its words stood under the
        // pinyin).
        if msg == WM_PAINT && GetWindowTextLengthW(hwnd) == 0 && !FILTER_COMPOSING.with(|c| c.get()) {
            paint_filter_prompt(hwnd, parent);
        }
        if (msg == WM_CHAR || msg == WM_PASTE || msg == WM_KEYDOWN) && GetWindowTextLengthW(hwnd) <= 1 {
            let _ = InvalidateRect(Some(hwnd), None, true);
        }
        r
    }
}

/// The core's «按标题筛选», in the page's tertiary text, where typing begins.
fn paint_filter_prompt(edit: HWND, panel: HWND) {
    let font = FILTER_FIELD.with(|f| f.borrow().as_ref().map(|x| x.font));
    let prompt = TASKS.with(|t| t.borrow().as_ref().and_then(|p| p.data.as_ref()).and_then(|d| d.filter.as_ref()).map(|f| f.prompt.clone()));
    let (Some(font), Some(prompt)) = (font, prompt) else { return };
    unsafe {
        let mut rc = RECT::default();
        SendMessageW(edit, windows::Win32::UI::Controls::EM_GETRECT, None, Some(LPARAM(&mut rc as *mut RECT as isize)));
        let dc = GetDC(Some(edit));
        if dc.is_invalid() {
            return;
        }
        SetBkMode(dc, TRANSPARENT);
        draw_text(dc, HFONT(font as *mut c_void), look::theme(dark(panel)).text_tertiary, &prompt, rc, DT_LEFT | DT_SINGLELINE | DT_NOPREFIX);
        ReleaseDC(Some(edit), dc);
    }
}

/// ↑ or ↓ on the page or in its filter box: the selection moves, and the
/// list scrolls to keep a line's room past it (#2083).
fn tasks_step(hwnd: HWND, down: bool) {
    let moved = TASKS.with(|t| {
        let mut t = t.borrow_mut();
        let p = t.as_mut()?;
        let data = p.data.as_ref()?;
        p.selected = tasks_scene::step(data, p.selected, down);
        if let (Some(id), Some((_, lay))) = (p.selected, p.drawn.as_ref()) {
            p.scroll = lay.follow(id, p.scroll);
        }
        Some(())
    });
    if moved.is_some() {
        tasks_fetch(hwnd);
    }
}

/// Return on the page or in its filter box: the selected task opened or
/// shut (`tasks_scene::after_return`).
fn tasks_return(hwnd: HWND) {
    let said = TASKS.with(|t| {
        let mut t = t.borrow_mut();
        let p = t.as_mut()?;
        let data = p.data.as_ref()?;
        (p.selected, p.open_task) = tasks_scene::after_return(p.selected, p.open_task, tasks_scene::step(data, None, true));
        p.selected.map(|s| format!("Return: task #{s} {}", if p.open_task == Some(s) { "opened" } else { "shut" }))
    });
    if let Some(said) = said {
        wlogf!(unsafe { GetAncestor(hwnd, GA_ROOT) }, "[control-room] task page: {}", said);
        tasks_fetch(hwnd);
    }
}

/// The pointer, at (x, y) in the panel's pixels or gone: what of the task
/// page it is on (#2083), drawn again when that changed.
fn tasks_hover(hwnd: HWND, at: Option<(i32, i32)>) {
    let scale = geometry(hwnd).scale;
    let changed = TASKS.with(|t| {
        let mut t = t.borrow_mut();
        let Some(p) = t.as_mut() else { return false };
        let now = match (at, p.drawn.as_ref()) {
            (Some((x, y)), Some((page, lay))) => lay.hover_at(x as f64 / scale - page.x, y as f64 / scale - page.y),
            _ => None,
        };
        let changed = now != p.hover;
        p.hover = now;
        changed
    });
    if changed {
        let _ = unsafe { InvalidateRect(Some(hwnd), None, false) };
    }
}

/// The group whose task page is in front, when one is.
fn tasks_group(hwnd: HWND) -> Option<String> {
    if !unsafe { IsWindowVisible(hwnd) }.as_bool() {
        return None;
    }
    let group = selection()?;
    if page_of(&group) != Page::Tasks {
        return None;
    }
    let pages = source::with(|data| match data {
        Data::Ready(r) => r.list.row(&group).is_some_and(|row| rightpage::has_pages(&detail(), Some(row))),
        Data::NotYet | Data::Unreadable(_) => false,
    });
    pages.then_some(group)
}

#[derive(Clone, PartialEq, Eq)]
enum WebDebuggerAction {
    Review { id: u64, candidates: Vec<(u64, String)> },
    Cancel(u64),
    Stop(u64),
}

impl WebDebuggerAction {
    fn label(&self) -> String {
        match self {
            Self::Review { .. } => tr("Review Page Error Count Share"),
            Self::Cancel(_) => tr("Cancel Pending Share"),
            Self::Stop(_) => tr("Stop Sharing Page Error Count"),
        }
    }
}

thread_local! {
    // The request outlives the panel and its button.
    static WEB_DEBUGGER_APPROVED: Cell<Option<u64>> = const { Cell::new(None) };
    static WEB_DEBUGGER_ACTION: RefCell<Option<WebDebuggerAction>> = const { RefCell::new(None) };
    static WEB_DEBUGGER_BUTTON: Cell<Option<(isize, isize)>> = const { Cell::new(None) };
    static WEB_DEBUGGER_TIMER: Cell<bool> = const { Cell::new(false) };
}

fn web_debugger_action() -> Option<WebDebuggerAction> {
    let api = crate::api_opt()?;
    let pending = api.app_web_debugger_pending?;
    let status = api.app_web_debugger_status?;
    api.app_web_debugger_confirm?;
    api.app_web_debugger_revoke?;
    let app = crate::app_opt();
    if app.is_null() {
        return None;
    }
    if let Some(id) = WEB_DEBUGGER_APPROVED.with(Cell::get) {
        match unsafe { status(app, id) } {
            2 => return Some(WebDebuggerAction::Cancel(id)),
            3 => return Some(WebDebuggerAction::Stop(id)),
            _ => WEB_DEBUGGER_APPROVED.with(|approved| approved.set(None)),
        }
    }
    let need = unsafe { pending(app, std::ptr::null_mut(), 0) };
    if need == 0 || need > 1_048_576 {
        return None;
    }
    let mut buffer = vec![0u8; need + 1];
    let wrote = unsafe { pending(app, buffer.as_mut_ptr(), buffer.len()) };
    if wrote == 0 || wrote > need {
        return None;
    }
    let Ok(snapshot) = serde_json::from_slice::<serde_json::Value>(&buffer[..wrote]) else { return None };
    let Some(id) = snapshot["request_id"].as_u64().filter(|id| *id != 0) else { return None };
    let Some(rows) = snapshot["candidates"].as_array() else { return None };
    let mut candidates = Vec::new();
    for row in rows {
        let (Some(candidate), Some(task), Some(seat), Some(terminal), Some(session), Some(_dispatch)) = (
            row["candidate_id"].as_u64().filter(|id| *id != 0),
            row["task"].as_u64(), row["seat"].as_str(), row["terminal"].as_u64(),
            row["session_generation"].as_u64(), row["dispatch_generation"].as_u64(),
        ) else { return None };
        let seat = if seat.is_empty() { tr("Task owner") } else { seat.to_owned() };
        let label = format!("#{task} · {seat} · {} {terminal} · {} {session}", tr("Terminal"), tr("Session"));
        candidates.push((candidate, label));
    }
    if candidates.is_empty() || unsafe { status(app, id) } != 1 {
        return None;
    }
    Some(WebDebuggerAction::Review { id, candidates })
}

fn web_debugger_sync(hwnd: HWND, visible: bool) {
    let action = if visible { web_debugger_action() } else { None };
    let changed = WEB_DEBUGGER_ACTION.with(|current| {
        let mut current = current.borrow_mut();
        let changed = *current != action;
        *current = action;
        changed
    });
    if changed {
        let _ = unsafe { InvalidateRect(Some(hwnd), None, false) };
    }
    if WEB_DEBUGGER_TIMER.with(Cell::get) != visible {
        if visible {
            let timer = unsafe { SetTimer(Some(hwnd), TIMER_WEB_DEBUGGER, 1000, None) };
            WEB_DEBUGGER_TIMER.with(|running| running.set(timer != 0));
        } else {
            let _ = unsafe { KillTimer(Some(hwnd), TIMER_WEB_DEBUGGER) };
            WEB_DEBUGGER_TIMER.with(|running| running.set(false));
        }
    }
    if WEB_DEBUGGER_ACTION.with(|action| action.borrow().is_none()) {
        web_debugger_place(hwnd, None);
    }
}

fn web_debugger_button() -> Option<HWND> {
    WEB_DEBUGGER_BUTTON.with(Cell::get).map(|(handle, _)| HWND(handle as *mut c_void))
}

fn web_debugger_focus() -> bool {
    if let Some(button) = web_debugger_button().filter(|button| unsafe { IsWindowVisible(*button) }.as_bool()) {
        let _ = unsafe { SetFocus(Some(button)) };
        return true;
    }
    false
}

fn web_debugger_place(hwnd: HWND, rect: Option<RECT>) {
    let label = WEB_DEBUGGER_ACTION.with(|action| action.borrow().as_ref().map(WebDebuggerAction::label));
    let (Some(rect), Some(label)) = (rect, label) else {
        if let Some(button) = web_debugger_button() {
            unsafe {
                if GetFocus() == button {
                    let _ = SetFocus(Some(hwnd));
                }
                let _ = ShowWindow(button, SW_HIDE);
            }
        }
        return;
    };
    unsafe {
        let text = wide(&label);
        let button = match web_debugger_button() {
            Some(button) => button,
            None => {
                let instance: HINSTANCE = windows::Win32::System::LibraryLoader::GetModuleHandleW(None)
                    .map(Into::into).unwrap_or_default();
                let Ok(button) = CreateWindowExW(
                    WINDOW_EX_STYLE(0), w!("BUTTON"), PCWSTR(text.as_ptr()),
                    WS_CHILD | WS_TABSTOP | WINDOW_STYLE(BS_PUSHBUTTON as u32),
                    rect.left, rect.top, rect.right - rect.left, rect.bottom - rect.top,
                    Some(hwnd), Some(HMENU(ID_WEB_DEBUGGER as usize as *mut c_void)), Some(instance), None,
                ) else { return };
                let old = SetWindowLongPtrW(button, GWLP_WNDPROC, web_debugger_button_proc as *const () as isize);
                if old == 0 {
                    let _ = DestroyWindow(button);
                    return;
                }
                WEB_DEBUGGER_BUTTON.with(|slot| slot.set(Some((button.0 as isize, old))));
                SendMessageW(button, WM_SETFONT, Some(WPARAM(GetStockObject(DEFAULT_GUI_FONT).0 as usize)), None);
                button
            }
        };
        if GetWindowTextLengthW(button) != (text.len() - 1) as i32 || {
            let mut current = vec![0; text.len()];
            let _ = GetWindowTextW(button, &mut current);
            current != text
        } {
            let _ = SetWindowTextW(button, PCWSTR(text.as_ptr()));
        }
        let mut current = RECT::default();
        if GetWindowRect(button, &mut current).is_ok() {
            let mut top = POINT { x: current.left, y: current.top };
            let _ = ScreenToClient(hwnd, &mut top);
            if top.x != rect.left || top.y != rect.top
                || current.right - current.left != rect.right - rect.left
                || current.bottom - current.top != rect.bottom - rect.top
            {
                let _ = MoveWindow(button, rect.left, rect.top, rect.right - rect.left, rect.bottom - rect.top, true);
            }
        }
        let _ = ShowWindow(button, SW_SHOWNA);
    }
}

unsafe extern "system" fn web_debugger_button_proc(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    unsafe {
        let parent = GetParent(hwnd).unwrap_or_default();
        if msg == WM_SETFOCUS {
            crate::ime_focus(false);
        }
        if msg == WM_KEYDOWN {
            if wp.0 as u16 == VK_TAB.0 || wp.0 as u16 == VK_ESCAPE.0 {
                let _ = SetFocus(Some(parent));
                return LRESULT(0);
            }
            if wp.0 as u16 == VK_RETURN.0 {
                if lp.0 & (1 << 30) == 0 {
                    SendMessageW(hwnd, BM_CLICK, None, None);
                }
                return LRESULT(0);
            }
        }
        if msg == WM_CHAR && matches!(wp.0, 9 | 13 | 27) {
            return LRESULT(0);
        }
        let old = WEB_DEBUGGER_BUTTON.with(Cell::get);
        if msg == WM_NCDESTROY {
            WEB_DEBUGGER_BUTTON.with(|slot| slot.set(None));
        }
        match old {
            Some((_, old)) => CallWindowProcW(std::mem::transmute::<isize, WNDPROC>(old), hwnd, msg, wp, lp),
            None => DefWindowProcW(hwnd, msg, wp, lp),
        }
    }
}

fn web_debugger_activate(hwnd: HWND, button: HWND) {
    if tasks_group(hwnd).is_none() {
        return;
    }
    let displayed = WEB_DEBUGGER_ACTION.with(|action| action.borrow().clone());
    let Some(action) = displayed.filter(|shown| web_debugger_action().as_ref() == Some(shown)) else {
        web_debugger_sync(hwnd, true);
        return;
    };
    let Some(api) = crate::api_opt() else { return };
    let (Some(status), Some(confirm), Some(revoke)) = (
        api.app_web_debugger_status, api.app_web_debugger_confirm, api.app_web_debugger_revoke,
    ) else { return };
    let app = crate::app_opt();
    if app.is_null() {
        return;
    }
    match action {
        WebDebuggerAction::Cancel(id) | WebDebuggerAction::Stop(id) => {
            let _ = unsafe { revoke(app, id) };
        }
        WebDebuggerAction::Review { id, candidates } => {
            let mut rect = RECT::default();
            if unsafe { GetWindowRect(button, &mut rect) }.is_err() {
                return;
            }
            let mut labels: Vec<_> = candidates.iter().map(|(_, label)| label.clone()).collect();
            labels.push(tr("Decline Page Error Count Share"));
            let picked = web_debugger_popup(hwnd, rect.left, rect.bottom, &labels);
            if picked == labels.len() {
                let _ = unsafe { revoke(app, id) };
            } else if let Some((candidate, label)) = picked.checked_sub(1).and_then(|i| candidates.get(i)) {
                if unsafe { status(app, id) } == 1 {
                    let body = format!("{}\n\n{label}", tr("Share only the current page’s error count with the selected task session."));
                    let answer = unsafe {
                        MessageBoxW(Some(hwnd), PCWSTR(wide(&body).as_ptr()), PCWSTR(wide(&tr("Share Error Count")).as_ptr()),
                                    MB_YESNO | MB_DEFBUTTON2 | MB_ICONQUESTION)
                    };
                    if answer == IDNO {
                        let _ = unsafe { revoke(app, id) };
                    } else if answer == IDYES && WEB_DEBUGGER_APPROVED.with(Cell::get).is_none()
                        && unsafe { confirm(app, id, *candidate) }
                    {
                        WEB_DEBUGGER_APPROVED.with(|approved| approved.set(Some(id)));
                    }
                }
            }
        }
    }
    web_debugger_sync(hwnd, tasks_group(hwnd).is_some());
}

fn web_debugger_popup(hwnd: HWND, x: i32, y: i32, labels: &[String]) -> usize {
    unsafe {
        let Ok(menu) = CreatePopupMenu() else { return 0 };
        for (index, label) in labels.iter().enumerate() {
            let label = wide(&label.replace('&', "&&"));
            let _ = AppendMenuW(menu, MF_STRING, index + 1, PCWSTR(label.as_ptr()));
        }
        let picked = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_LEFTBUTTON, x, y, None, hwnd, None);
        let _ = DestroyMenu(menu);
        picked.0 as usize
    }
}

/// The page came in front, or another group's did: asked once. Out of
/// sight, it is asked again the next time it comes back.
fn tasks_sync(hwnd: HWND) {
    let group = tasks_group(hwnd);
    if WEB_DEBUGGER_TIMER.with(Cell::get) != group.is_some() {
        web_debugger_sync(hwnd, group.is_some());
    }
    let Some(group) = group else {
        TASKS_KEYS_COMING.with(|c| c.set(false));
        TASKS.with(|t| {
            if let Some(t) = t.borrow_mut().as_mut() {
                t.asked = false;
                t.keys = false;
                t.filter = None;
            }
        });
        // Out of sight, the filter box goes, and the filter with it.
        drop_filter_field();
        return;
    };
    let (ask, another) = TASKS.with(|t| {
        let mut t = t.borrow_mut();
        match t.as_mut() {
            Some(x) if x.group == group => (!x.asked, false),
            _ => {
                *t = Some(TaskPage {
                    group,
                    selected: None,
                    open_task: None,
                    closed: false,
                    data: None,
                    scroll: 0.0,
                    drawn: None,
                    keys: false,
                    asked: false,
                    said: None,
                    said_missing: Vec::new(),
                    filter: None,
                    hover: None,
                    reveal: false,
                    channel: tasks::ChannelPages::default(),
                    channel_before: None,
                });
                (true, true)
            }
        }
    });
    // Its tab just chosen: the keys are the page's (task 2142).
    // absence: means the page is in front without its tab chosen just now
    // -- it was already, or another group came to it -- and the keys are
    // where they were.
    if TASKS_KEYS_COMING.with(|c| c.replace(false)) {
        TASKS.with(|t| {
            if let Some(x) = t.borrow_mut().as_mut() {
                x.keys = true;
            }
        });
        wlogf!(unsafe { GetAncestor(hwnd, GA_ROOT) }, "[control-room] task page: its tab chosen, the keys are its");
    }
    // Another group's page: its filter box goes with the old one -- with
    // `TASKS` let go, since destroying the box sends messages back here.
    if another {
        drop_filter_field();
    }
    if ask {
        tasks_fetch(hwnd);
    }
}

/// How many channel messages one answer asks for (#3500). The core's
/// default is its own; this is what the page asks for.
const CHANNEL_PAGE: u64 = 30;

/// Keep the page of the open task's channel the answer carried. The merge
/// itself is `tasks::ChannelPages` (tested without a host); this only
/// says which task the answer was asked for, so that **a page that comes
/// back after the person opened another task is dropped** rather than
/// merged into the new one's history.
fn merge_channel(x: &mut TaskPage, r: &mut tasks::Tasks, requested: Option<u64>, older: bool) {
    let Some(open) = x.open_task else { return };
    if requested != Some(open) {
        return;
    }
    let Some(task) = r.open.iter_mut().chain(r.closed.iter_mut()).find(|t| t.id == open) else { return };
    let Some(detail) = task.detail.as_mut() else { return };
    // A core before record v2: no channel to keep (`channel_visible` is
    // none and the section is not drawn).
    if !detail.record_v2 {
        return;
    }
    let page = tasks::ChannelPage {
        visible: detail.channel_visible,
        entries: std::mem::take(&mut detail.channel),
        more: detail.channel_more,
    };
    x.channel.merge(requested, page, older);
    detail.channel = x.channel.entries.clone();
    detail.channel_more = x.channel.more;
}

/// Ask the core for the page as it is set now, when it is in front; keep
/// what it says. The task asked open that the core no longer has is shut.
fn tasks_fetch(hwnd: HWND) {
    if tasks_group(hwnd).is_none() {
        return;
    }
    let Some((ask, requested)) = TASKS.with(|t| {
        let mut t = t.borrow_mut();
        let x = t.as_mut()?;
        // A different task open: its channel starts at its newest page.
        x.channel.reset(x.open_task);
        let ask = tasks::request(&x.group, x.open_task, x.closed, x.filter.as_deref(), x.selected, x.channel_before, x.channel_before.map(|_| CHANNEL_PAGE));
        Some((ask, x.open_task))
    }) else { return };
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    let answer = source::page(&ask).and_then(|text| tasks::decode(&text).map_err(|e| format!("{e:?}")));
    TASKS.with(|t| {
        let mut t = t.borrow_mut();
        let Some(x) = t.as_mut() else { return };
        x.asked = true;
        match answer {
            Ok(mut r) if r.group == x.group => {
                let older = x.channel_before.take().is_some();
                merge_channel(x, &mut r, requested, older);
                let was = x.selected;
                // A task the core no longer has is neither selected nor open;
                // while filtering, the first it found is selected (#2083) --
                // **only when the selected one is not found** (group seq 35).
                x.selected = tasks_scene::reselect(&r, x.selected, x.filter.is_some());
                if x.open_task.is_some_and(|s| !r.in_order().any(|task| task.id == s)) {
                    x.open_task = None;
                }
                // **And the list goes to it** (round 7b, b2': the selection
                // moved to the first result and the list stayed where it
                // was) -- the list follows the selected one, always.
                if x.filter.is_some() && x.selected != was {
                    x.reveal = true;
                }
                // Which answer moved the selection, said when one does
                // (round 7d, 4: it went off #104 to the first found while
                // #104 was still on the list).
                // absence: means no answer moved it; the arrow keys, a
                // press and Return move it without an answer's say.
                if x.selected != was {
                    wlogf!(frame, "[control-room] task page: the answer to {:?} moved the selection {:?} -> {:?} ({} found)", x.filter, was, x.selected, r.in_order().count());
                }
                // What the core left out, said when it changes (group seq 309).
                // absence: means the last answer lacked nothing, or what the
                // line before said -- it is written on a change.
                if r.missing != x.said_missing {
                    if !r.missing.is_empty() {
                        wlogf!(frame, "[control-room] task page of {:?}: the answer is missing {}; those are not drawn", x.group, missing_words(&r.missing));
                    }
                    x.said_missing = r.missing.clone();
                }
                x.data = Some(r);
                x.said = None;
            }
            Ok(_) => {}
            Err(why) => {
                if x.said.as_deref() != Some(why.as_str()) {
                    wlogf!(frame, "[control-room] task page of {:?}: no answer ({})", x.group, why);
                    x.said = Some(why);
                }
            }
        }
    });
    let _ = unsafe { InvalidateRect(Some(hwnd), None, false) };
}

/// A press on the page: on a task, it is selected and its detail opened --
/// or shut, pressed again; on the closed tasks' line, they are listed or
/// folded. Any press on the page gives it the keys; one anywhere else takes
/// them back. Whether it was on the page.
fn tasks_press(hwnd: HWND, x: i32, y: i32) -> bool {
    let scale = geometry(hwnd).scale;
    let had_keys = TASKS.with(|t| t.borrow().as_ref().is_some_and(|p| p.keys));
    let mut clear_filter = false;
    let what = TASKS.with(|t| {
        let mut t = t.borrow_mut();
        let p = t.as_mut()?;
        let Some((page, lay)) = p.drawn.as_ref() else {
            p.keys = false;
            return None;
        };
        let (px, py) = (x as f64 / scale - page.x, y as f64 / scale - page.y);
        if px < 0.0 || py < 0.0 || px >= page.w || py >= page.h {
            p.keys = false;
            return None;
        }
        p.keys = true;
        if lay.on_clear(px, py) {
            return Some("clear".to_string());
        }
        // The channel's "older" control: one more page, by the oldest
        // message already read (#3500).
        if lay.on_channel_older(px, py) {
            if p.channel.more {
                if let Some(seq) = p.channel.entries.first().map(|c| c.seq) {
                    p.channel_before = Some(seq);
                    return Some("channel: asked for the older page".to_string());
                }
            }
            return Some(String::new());
        }
        // A related task's chip: open it. A filter that would hide it is
        // cleared, and the closed ones are listed when that is where it
        // is (`related[].state`), so the open task is on the page it
        // asks for.
        if let Some(id) = lay.related_at(px, py) {
            if p.open_task == Some(id) {
                return Some(String::new());
            }
            let state = p
                .data
                .as_ref()
                .and_then(|r| r.open.iter().chain(r.closed.iter()).find(|t| Some(t.id) == p.open_task))
                .and_then(|t| t.detail.as_ref())
                .and_then(|d| d.related.iter().find(|x| x.id == id))
                .map_or(String::new(), |x| x.state.clone());
            clear_filter = p.filter.take().is_some();
            // Anything not open is behind the closed ones' line.
            p.closed = state != "open";
            p.selected = Some(id);
            p.open_task = Some(id);
            return Some(format!("task #{id} opened from a related chip"));
        }
        if lay.on_section(px, py) || lay.on_hint_closed(px, py) {
            p.closed = !p.closed;
            return Some(format!("closed tasks {}", if p.closed { "listed" } else { "folded" }));
        }
        if let Some(id) = lay.task_at(px, py) {
            (p.selected, p.open_task) = tasks_scene::after_press(id, p.open_task);
            return Some(format!("task #{id} {}", if p.open_task == Some(id) { "opened" } else { "shut" }));
        }
        Some(String::new())
    });
    // The filter box goes with the filter it carried -- after the borrow,
    // since destroying it sends messages back here (`tasks_sync`).
    if clear_filter {
        drop_filter_field();
    }
    // **The keys coming or going is drawn at once** (round 7, C2: a press
    // off the page left the chip lit until something else drew the page
    // again): the chip and its outline are what says where the keys are.
    if TASKS.with(|t| t.borrow().as_ref().is_some_and(|p| p.keys)) != had_keys {
        let _ = unsafe { InvalidateRect(Some(hwnd), None, false) };
    }
    let Some(what) = what else { return false };
    if what == "clear" {
        end_filter(hwnd);
        return true;
    }
    if !what.is_empty() {
        wlogf!(unsafe { GetAncestor(hwnd, GA_ROOT) }, "[control-room] task page: {}", what);
        tasks_fetch(hwnd);
    }
    true
}

/// ↑↓ move among the tasks, keeping a line's room past the selected one
/// in sight; Enter opens or shuts the selected one's detail; c lists or
/// folds the closed ones; f opens the filter box and Esc clears it
/// (API.md §2.2, #2083). Only once the page has the keys. Whether it took
/// the key.
fn tasks_key(hwnd: HWND, key: u16) -> bool {
    const VK_C: u16 = b'C' as u16;
    const VK_F: u16 = b'F' as u16;
    let (keys, filtering) = TASKS.with(|t| t.borrow().as_ref().map_or((false, false), |p| (p.keys && p.data.is_some(), p.filter.is_some())));
    if !keys {
        return false;
    }
    if key == VK_UP.0 || key == VK_DOWN.0 {
        tasks_step(hwnd, key == VK_DOWN.0);
    } else if key == VK_RETURN.0 {
        tasks_return(hwnd);
    } else if key == VK_C {
        TASKS.with(|t| {
            if let Some(p) = t.borrow_mut().as_mut() {
                p.closed = !p.closed;
            }
        });
        tasks_fetch(hwnd);
    } else if key == VK_F {
        begin_filter(hwnd);
    } else if key == VK_ESCAPE.0 && filtering {
        end_filter(hwnd);
    } else {
        return false;
    }
    true
}

fn tasks_wheel(hwnd: HWND, x: i32, y: i32, delta: i32) -> bool {
    let scale = geometry(hwnd).scale;
    let moved = TASKS.with(|t| {
        let mut t = t.borrow_mut();
        let p = t.as_mut()?;
        let (page, lay) = p.drawn.as_ref()?;
        let (px, py) = (x as f64 / scale, y as f64 / scale);
        if px < page.x || px >= page.x + page.w || py < page.y || py >= page.y + page.h {
            return None;
        }
        let by = polter_control_room::panestack::scroll(0, delta, WHEEL_ROWS * polter_control_room::look::task_page::ROW_HEIGHT);
        p.scroll = (p.scroll + by).clamp(0.0, lay.max_scroll());
        Some(())
    });
    if moved.is_some() {
        let _ = unsafe { InvalidateRect(Some(hwnd), None, false) };
    }
    moved.is_some()
}

/// The task page, inside `page` of the right side `at`, when it is the page
/// in front and there is an answer to draw.
unsafe fn paint_tasks(hwnd: HWND, dc: HDC, at: Px, mut page: Rect, theme: &Theme) {
    if selection().map(|g| page_of(&g)) != Some(Page::Tasks) {
        // Not in front: as `paint_perf` says.
        TASKS.with(|t| {
            if let Some(x) = t.borrow_mut().as_mut() {
                x.drawn = None;
            }
        });
        return;
    }
    const BUTTON_ROW: f64 = 34.0;
    let action = WEB_DEBUGGER_ACTION.with(|action| action.borrow().is_some());
    if action && page.w > 16.0 && page.h >= BUTTON_ROW {
        let rect = at.rect(Rect { x: page.x + 8.0, y: page.y + 4.0, w: page.w - 16.0, h: 26.0 });
        web_debugger_place(hwnd, Some(rect));
        page.y += BUTTON_ROW;
        page.h -= BUTTON_ROW;
    } else {
        web_debugger_place(hwnd, None);
    }
    let scale = at.scale;
    let measuring = RefCell::new(Fonts { dpi: (scale * 96.0).round() as i32, made: Vec::new() });
    let measure = |text: &str, style: &Style| -> f64 {
        if !scene::draws(text) {
            return 0.0;
        }
        let font = measuring.borrow_mut().get(style);
        unsafe { text_width(dc, font, text) as f64 / scale.max(0.1) }
    };
    let origin = Px { scale, ox: at.ox + at.len(page.x), oy: at.oy + at.len(page.y) };
    // **The host's `tr`, handed to the page** (task 3157): the card labels,
    // the seats' and the worktree's words are msgids `tasks_scene` marks
    // with `n_`; without this the screen shows the English msgid even
    // though `po/` has the translation. It is passed to `layout`, which is
    // where those words are made and measured -- `build` only draws words
    // the core sent and the detail `layout` already worked out.
    let translate = |s: &str| tr(s);
    let mut fonts = Fonts { dpi: (scale * 96.0).round() as i32, made: Vec::new() };
    let mut typed_at: Option<RECT> = None;
    TASKS.with(|t| {
        let mut t = t.borrow_mut();
        let Some(p) = t.as_mut() else { return };
        let Some(data) = p.data.as_ref() else {
            p.drawn = None;
            return;
        };
        let mut lay = tasks_scene::layout(data, page.w, page.h, p.scroll, theme, scale, &measure, &translate);
        let max = lay.max_scroll();
        if p.scroll > max {
            p.scroll = max;
            lay = tasks_scene::layout(data, page.w, page.h, p.scroll, theme, scale, &measure, &translate);
        }
        if std::mem::take(&mut p.reveal) {
            if let Some(id) = p.selected {
                let to = lay.reveal(id, p.scroll);
                if to != p.scroll {
                    p.scroll = to;
                    lay = tasks_scene::layout(data, page.w, page.h, p.scroll, theme, scale, &measure, &translate);
                }
            }
        }
        // Where the filter box's control goes: moved once `TASKS` is let
        // go, since moving it sends messages back here (`filter_proc`
        // reads the page for its prompt).
        let edit = filter_edit().map(|e| HWND(e as *mut c_void));
        typed_at = lay.filter.as_ref().map(|f| origin.rect(f.typed));
        let keys = p.keys || edit.is_some_and(|e| unsafe { GetFocus() } == e);
        let draws = tasks_scene::build(data, &lay, theme, scale, p.selected, keys, p.hover, &measure);
        let clip = origin.rect(Rect { x: 0.0, y: 0.0, w: page.w, h: page.h });
        unsafe {
            let saved = SaveDC(dc);
            IntersectClipRect(dc, clip.left, clip.top, clip.right, clip.bottom);
            paint_draws(dc, origin, &draws, &mut fonts);
            let _ = RestoreDC(dc, saved);
        }
        let right = (at.ox as f64 / scale, at.oy as f64 / scale);
        p.drawn = Some((Rect { x: right.0 + page.x, y: right.1 + page.y, ..page }, lay));
    });
    if let (Some(edit), Some(r)) = (filter_edit(), typed_at) {
        unsafe {
            let _ = MoveWindow(HWND(edit as *mut c_void), r.left, r.top, (r.right - r.left).max(1), (r.bottom - r.top).max(1), true);
        }
    }
}

// ------------------------------------------------------- the chat page

/// The group whose chat page is in front, when one is: what
/// `chat_native::place` puts a chat in front for. Asked by `tabs::layout`
/// after its lock.
pub(crate) fn chat_group() -> Option<String> {
    let hwnd = panel()?;
    if !unsafe { IsWindowVisible(hwnd) }.as_bool() {
        return None;
    }
    let group = selection()?;
    if page_of(&group) != Page::Chat {
        return None;
    }
    let pages = source::with(|data| match data {
        Data::Ready(r) => r.list.row(&group).is_some_and(|row| rightpage::has_pages(&detail(), Some(row))),
        Data::NotYet | Data::Unreadable(_) => false,
    });
    pages.then_some(group)
}

/// Before a paint: when the chat that should be in front is not the one
/// that is -- another group selected on its chat page -- the window is laid
/// out again, which places it.

// ------------------------------------------------ the working-directories page
//
// Task 3148, `#2140` W2. The page's rules are `polter_control_room::workdirs`
// and where everything is is `workdirs_scene`; **what is here is the core's
// answers asked for, and the file put in the preview slot** -- and that only.
//
// A level is asked for when the directory is opened and kept in the crate's
// `Levels`, so a redraw never reads a directory; a level that could not be
// read is kept as a refusal beside it and not asked for again (`Levels`
// says why). The ticket is one per root (`workdirs::ROOT_SCOPE`) and minted
// once; a file clicked in the workbench gets a ticket of its own on itself
// (`workdirs::FILE_SCOPE`), and that ticket belongs to the preview slot
// (`preview_page`) until another file replaces it or the page goes.

struct Opened {
    token: String,
    /// The core's `plugin` descriptor, handed to `preview_page::show`
    /// untouched: this host does not decide which view a file gets.
    plugin: Option<serde_json::Value>,
    /// The box it was last shown in, in the panel's pixels. A repaint at the
    /// same box does not ask again; a resize does.
    rect: Option<(i32, i32, i32, i32)>,
}

/// What the working-directories page knows, for the group in front.
struct Workdirs {
    group: String,
    page: workdirs::Page,
    /// The page's answer has been asked for since it came in front.
    asked: bool,
    /// Why the last ask had no answer, said once until it changes.
    said: Option<String>,
    /// The person pressed on the page, or chose its tab: ↑↓ and Enter are
    /// its, until they press on the list.
    keys: bool,
    scroll: f64,
    /// The row the pointer is on.
    hover: Option<String>,
    /// Where the page was drawn: its origin **in the panel's points** and
    /// the layout in the page's own. One value answers a press, a hover and
    /// the wheel (task 3158).
    drawn: Option<(workdirs_scene::At, workdirs_scene::Layout)>,
    /// **The workbench's open files** (task 3492): paths, pinned, unsaved.
    /// The rules are `workdirs::Tabs`'s; this host only acts on them.
    tabs: workdirs::Tabs,
    /// The first tab the strip draws (the strip is a window; the wheel
    /// moves it).
    tab_start: usize,
    /// The selected tab's live page: the ticket that shows it.
    open: Option<Opened>,
    /// Why the last file pressed was not opened.
    open_said: Option<String>,
}

thread_local! {
    static WORKDIRS: RefCell<Option<Workdirs>> = const { RefCell::new(None) };
    /// The working-directories tab was chosen: the page has the keys once it
    /// is in front (as the task page's, task 2142).
    static WORKDIRS_KEYS_COMING: Cell<bool> = const { Cell::new(false) };
}

/// The group whose working-directories page is in front, when one is.
fn workdirs_group(hwnd: HWND) -> Option<String> {
    if !unsafe { IsWindowVisible(hwnd) }.as_bool() {
        return None;
    }
    let group = selection()?;
    if page_of(&group) != Page::Workdirs {
        return None;
    }
    let pages = source::with(|data| match data {
        Data::Ready(r) => r.list.row(&group).is_some_and(|row| rightpage::has_pages(&detail(), Some(row))),
        Data::NotYet | Data::Unreadable(_) => false,
    });
    pages.then_some(group)
}

/// The page came in front, another group's did, or it went: asked once,
/// and its preview let go when it is no longer the page's.
fn workdirs_sync(hwnd: HWND) {
    let Some(group) = workdirs_group(hwnd) else {
        WORKDIRS_KEYS_COMING.with(|c| c.set(false));
        let had = WORKDIRS.with(|w| w.borrow_mut().take());
        if had.is_some() {
            // **The file's ticket goes with the page**: a ticket is the
            // core's capability, and one left behind is a live capability
            // for a file no view is showing.
            crate::preview_page::close(&crate::preview_page::SlotKey::workdir(hwnd));
        }
        return;
    };
    let (ask, changed) = WORKDIRS.with(|w| {
        let mut w = w.borrow_mut();
        match w.as_mut() {
            Some(x) if x.group == group => {
                let ask = !x.asked;
                x.asked = true;
                (ask, false)
            }
            _ => {
                *w = Some(Workdirs {
                    group: group.clone(),
                    page: workdirs::Page::new(&group),
                    asked: true,
                    said: None,
                    keys: false,
                    scroll: 0.0,
                    hover: None,
                    drawn: None,
                    tabs: workdirs::Tabs::default(),
                    tab_start: 0,
                    open: None,
                    open_said: None,
                });
                (true, true)
            }
        }
    });
    if changed {
        // Another group's file, or the first answer for this one: the old
        // view is closed before anything is drawn under it.
        crate::preview_page::close(&crate::preview_page::SlotKey::workdir(hwnd));
    }
    if WORKDIRS_KEYS_COMING.with(|c| c.replace(false)) {
        WORKDIRS.with(|w| {
            if let Some(x) = w.borrow_mut().as_mut() {
                x.keys = true;
            }
        });
    }
    if ask {
        workdirs_fetch(hwnd);
    }
}

/// Ask the core for the page as it is set now, when it is in front; keep
/// what it says. The levels of open directories are asked for after it.
fn workdirs_fetch(hwnd: HWND) {
    if workdirs_group(hwnd).is_none() {
        return;
    }
    let Some(ask) = WORKDIRS.with(|w| w.borrow().as_ref().map(|x| workdirs::request(&x.group))) else { return };
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    let answer = source::page(&ask);
    let mut kept = false;
    WORKDIRS.with(|w| {
        let mut w = w.borrow_mut();
        let Some(x) = w.as_mut() else { return };
        x.asked = true;
        match answer {
            Ok(text) => match workdirs::read(&text) {
                Ok(a) if a.group == x.group => {
                    x.page.set_answer(a);
                    x.said = None;
                    kept = true;
                }
                // Another group's answer: not this page's to draw.
                Ok(_) => {}
                Err(f) => {
                    let said = workdirs_failure_words(&f);
                    if x.said.as_deref() != Some(said.as_str()) {
                        wlogf!(frame, "[control-room] workdirs page of {:?}: no answer ({})", x.group, said);
                        x.said = Some(said);
                    }
                }
            },
            Err(why) => {
                if x.said.as_deref() != Some(why.as_str()) {
                    wlogf!(frame, "[control-room] workdirs page of {:?}: no answer ({})", x.group, why);
                    x.said = Some(why);
                }
            }
        }
    });
    if kept {
        workdirs_read_open();
    }
    let _ = unsafe { InvalidateRect(Some(hwnd), None, false) };
}

/// Every open directory whose level nobody has asked for yet, in the order
/// the page draws them: a root first, then what is open under it. Bounded by
/// the rows there are -- each answer marks its directory asked, refused or
/// not.
fn workdirs_read_open() {
    loop {
        let next = WORKDIRS.with(|w| {
            let w = w.borrow();
            let x = w.as_ref()?;
            for dir in x.page.dirs() {
                if !x.page.tree.is_open(&dir.id) {
                    continue;
                }
                // **The core says which rows may not be read** (`Workdirs.Why
                // .too_wide`: `/`, the home directory and above). A ticket
                // for one is refused; stored as a "failure", it is not a
                // level, so `nodes` drew nothing and the open root looked
                // empty for good. The scene draws the core's reason under the
                // row (task 3492 diagnosis); nothing is asked here.
                if !dir.readable {
                    continue;
                }
                if !x.page.levels.has_asked(&dir.path) {
                    return Some((dir.id.clone(), dir.path.clone(), String::new()));
                }
                for node in x.page.rows(dir) {
                    if node.is_dir && x.page.levels.is_open(&node.path) && !x.page.levels.has_asked(&node.path) {
                        return Some((dir.id.clone(), node.path.clone(), node.rel.clone()));
                    }
                }
            }
            None
        });
        let Some((dir_id, path, rel)) = next else { break };
        let answer = match workdirs_ticket(&dir_id) {
            Ok(token) => crate::preview_page::ask_raw(&workdirs::listing_request(&token, &rel)),
            Err(why) => Err(why),
        };
        WORKDIRS.with(|w| {
            let mut w = w.borrow_mut();
            let Some(x) = w.as_mut() else { return };
            match answer {
                Ok(text) => match workdirs::read_listing(&text) {
                    Ok(level) => x.page.levels.keep(&path, level),
                    Err(f) => {
                        // **Said, not only stored**: a failed read used to be
                        // invisible (a root's failure has no row), and the
                        // log is where the test seat can see which door
                        // refused it (task 3492 diagnosis).
                        // process-wide: the workdirs page is the single
                        // WORKDIRS state for the process and this read loop
                        // has no window; the path is in the line.
                        plogf!("[workdirs] listing {:?}: {}", path, f.why().unwrap_or("no sentence from the core"));
                        x.page.levels.keep_failure(&path, f);
                    }
                },
                Err(why) => {
                    // process-wide: one WORKDIRS state for the process; this
                    // read loop has no window, and the path is in the line.
                    plogf!("[workdirs] ticket/read for {:?}: {}", path, why);
                    x.page.levels.keep_failure(&path, workdirs::Failure::Unavailable(why));
                }
            }
        });
    }
}

/// The ticket a root's tree is listed with: the one already kept, or a fresh
/// one (`.workdir` scope -- a tree shows what is *under* a directory, which a
/// `.file` ticket would not reach). One per root and minted once.
fn workdirs_ticket(dir_id: &str) -> Result<String, String> {
    if let Some(token) = WORKDIRS.with(|w| {
        w.borrow()
            .as_ref()
            .and_then(|x| x.page.levels.ticket(dir_id).map(str::to_string))
    }) {
        return Ok(token);
    }
    let root = WORKDIRS.with(|w| {
        w.borrow()
            .as_ref()
            .and_then(|x| x.page.dir(dir_id).map(|d| d.path.clone()))
    });
    let Some(root) = root else {
        return Err(crate::i18n::tr("Polter could not prepare the preview."));
    };
    let text = crate::preview_page::ask_raw(&workdirs::open_request(dir_id, &root, workdirs::ROOT_SCOPE))?;
    let v: serde_json::Value = serde_json::from_str(&text)
        .map_err(|_| crate::i18n::tr("Polter could not prepare the preview."))?;
    if v.get("refused").is_some() {
        // The core's own sentence for why no ticket was minted.
        return Err(v
            .get("why")
            .and_then(|w| w.as_str())
            .map(str::to_string)
            .unwrap_or_else(|| crate::i18n::tr("The core is not answering")));
    }
    let Some(token) = v.get("token").and_then(|t| t.as_str()) else {
        return Err(crate::i18n::tr("Polter could not prepare the preview."));
    };
    WORKDIRS.with(|w| {
        if let Some(x) = w.borrow_mut().as_mut() {
            x.page.levels.keep_ticket(dir_id, token);
        }
    });
    Ok(token.to_string())
}

/// A row was pressed or Enter was on it: a root or a directory opens or
/// shuts, a file is put in the workbench.
fn workdirs_act(hwnd: HWND, key: &str, what: RowWhat) {
    match what {
        RowWhat::Root => WORKDIRS.with(|w| {
            if let Some(x) = w.borrow_mut().as_mut() {
                let path = x.page.dir(key).map(|d| d.path.clone());
                x.page.tree.toggle(key);
                // **A click that opens a root retries a read that failed**
                // (task 3492): a failure is not an answer, and before this
                // the stored failure made `read_open` skip the root for
                // ever. A level that answered -- even empty -- stays.
                if x.page.tree.is_open(key) {
                    if let Some(path) = path {
                        x.page.levels.retry(&path);
                    }
                }
            }
        }),
        RowWhat::Dir => WORKDIRS.with(|w| {
            if let Some(x) = w.borrow_mut().as_mut() {
                x.page.levels.toggle(key);
            }
        }),
        RowWhat::File => workdirs_open_file(hwnd, key),
        RowWhat::Note => {}
    }
    // A directory just opened has a level nobody has read: asked here, once.
    workdirs_read_open();
    let _ = unsafe { InvalidateRect(Some(hwnd), None, false) };
}

/// A file was clicked in the tree: select the tab it already has, or open it
/// as a new one. **A file already in front with a live page is left alone**,
/// so a second click does not re-read it (the macOS host's early return).
fn workdirs_open_file(hwnd: HWND, path: &str) {
    let same = WORKDIRS.with(|w| {
        w.borrow()
            .as_ref()
            .is_some_and(|x| x.tabs.is_selected(path) && x.open.is_some())
    });
    if same {
        return;
    }
    let found = WORKDIRS.with(|w| {
        let w = w.borrow();
        let x = w.as_ref()?;
        let dir = workdirs::dir_holding(x.page.answer.as_ref()?, path)?;
        let rel = workdirs::rel_of(&dir.path, path).unwrap_or_default();
        Some((dir.id.clone(), rel))
    });
    let Some((dir_id, rel)) = found else {
        // **The last file's view goes with the failure -- after the draft
        // question**, because the page being dropped is somebody's unsaved
        // text. A workbench that said why this file could not be opened
        // while still showing the one before it would be two answers to one
        // press (task 3492).
        workdirs_leave_current(hwnd, move || {
            crate::preview_page::close(&crate::preview_page::SlotKey::workdir(hwnd));
            WORKDIRS.with(|w| {
                if let Some(x) = w.borrow_mut().as_mut() {
                    x.open = None;
                    x.open_said = Some(crate::i18n::tr("The file is not in the group's working directory, or it is gone."));
                }
            });
            let _ = unsafe { InvalidateRect(Some(hwnd), None, false) };
        });
        return;
    };
    let tab = workdirs::Tab::new(&dir_id, path, &rel);
    workdirs_leave_current(hwnd, move || workdirs_show_tab(hwnd, tab));
}

/// Select a tab already in the strip: the same draft gate a new file has,
/// then the file is re-read into the one live slot.
fn workdirs_select_tab(hwnd: HWND, path: &str) {
    let same = WORKDIRS.with(|w| {
        w.borrow()
            .as_ref()
            .is_some_and(|x| x.tabs.is_selected(path) && x.open.is_some())
    });
    if same {
        return;
    }
    let tab = WORKDIRS.with(|w| w.borrow().as_ref().and_then(|x| x.tabs.tab(path).cloned()));
    let Some(tab) = tab else { return };
    workdirs_leave_current(hwnd, move || workdirs_show_tab(hwnd, tab));
}

/// Put `tab` in the workbench and its file in the one live preview slot.
///
/// **The old page is closed before the new one is decided**: a ticket that
/// could not be minted must not leave the last file's page on screen under a
/// new name, and one live slot is what the ticket ledger was built for (the
/// macOS host's `PreviewSlot`). The tab is kept even when the ticket is
/// refused, selected, with the core's sentence in the body -- the same
/// answer the macOS host gives.
fn workdirs_show_tab(hwnd: HWND, tab: workdirs::Tab) {
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    let path = tab.path.clone();
    let text = crate::preview_page::ask_raw(&workdirs::open_request(
        &tab.workdir_id,
        &tab.path,
        workdirs::FILE_SCOPE,
    ));
    let parsed = text.and_then(|t| {
        serde_json::from_str::<serde_json::Value>(&t).map_err(|e| format!("the core's answer is not JSON: {e}"))
    });
    let mut opened = None;
    let mut said = None;
    match parsed {
        Ok(v) if v.get("refused").is_some() => {
            said = Some(
                v.get("why")
                    .and_then(|w| w.as_str())
                    .map(str::to_string)
                    .unwrap_or_else(|| crate::i18n::tr(workdirs_scene::msg::NOT_OPENED)),
            );
        }
        Ok(v) => match v.get("token").and_then(|t| t.as_str()) {
            Some(token) => {
                opened = Some(Opened {
                    token: token.to_string(),
                    plugin: v.get("plugin").cloned(),
                    rect: None,
                });
            }
            None => said = Some(crate::i18n::tr(workdirs_scene::msg::NOT_OPENED)),
        },
        Err(why) => {
            wlogf!(frame, "[control-room] workdirs page: files_open gave no ticket: {why}");
            said = Some(crate::i18n::tr(workdirs_scene::msg::NOT_OPENED));
        }
    }
    crate::preview_page::close(&crate::preview_page::SlotKey::workdir(hwnd));
    WORKDIRS.with(|w| {
        if let Some(x) = w.borrow_mut().as_mut() {
            x.tabs.open(tab);
            x.open = opened;
            x.open_said = said;
            // Keep the tab that was just opened in the strip's window. **The
            // count is the model's now**, not the last paint's: a tab was
            // just added, and a `Layout` built before that would move the
            // window by the old count.
            let index = x.tabs.files().iter().position(|t| t.path == path);
            let count = x.tabs.files().len();
            let capacity = x.drawn.as_ref().map(|(_, lay)| lay.tab_capacity).unwrap_or(0);
            if let Some(i) = index {
                x.tab_start = workdirs_scene::follow_tab_index(i, x.tab_start, count, capacity);
            }
        }
    });
    let _ = unsafe { InvalidateRect(Some(hwnd), None, false) };
}

/// **May the live page be replaced?** A clean page always may; one with
/// unsaved changes asks Save / Discard / Cancel, **Cancel is the default**,
/// and only an explicit Discard lets the page go (task 3492; the
/// supervisor's ruling of 2026-11-27).
/// **May the live page be replaced?** A clean page always may -- `leave`
/// runs now and this returns true. One with unsaved text asks Save /
/// Discard / Cancel, **Cancel is the default**; Discard runs `leave`, a
/// successful, same-page Save runs it later, and anything else leaves
/// `leave` uncalled (task 3492). False means "not now": the caller must not
/// do anything else.
fn workdirs_leave_current(hwnd: HWND, leave: impl FnOnce() + 'static) -> bool {
    workdirs_sync_dirty(hwnd);
    let path = WORKDIRS.with(|w| {
        w.borrow()
            .as_ref()
            .and_then(|x| x.tabs.current().map(|t| t.path.clone()))
    });
    match path {
        Some(path) => workdirs_ask_draft(hwnd, &path, leave),
        None => {
            leave();
            true
        }
    }
}

/// **The one pre-check every entry that can destroy the working-directories
/// page calls** (task 3492): a tab close, a tab-group close, the window's X,
/// a "Close All Windows", the core's `close_window` action.
///
/// This is the synchronous face of the guard for callers whose close cannot
/// wait (the OS close entries pass no continuation here): a clean page or an
/// explicit Discard lets the close go on; a Save is **started** and the close
/// stays for this attempt -- once it succeeds the tab is clean and the
/// person's retry goes through. **Nothing changes on false** -- no tab, no
/// ticket, no dirty flag, no undo entry.
///
/// **`frame` is the window whose close is being decided.** The panel is one
/// for the process, but the close is of one window: asked about a window that
/// does not hold the control room, there is nothing of the page's to lose,
/// and it must not be held up by another window's draft (task 3508 -- every
/// caller used to pass no frame at all, so the guard and the thing it was
/// guarding were only related by the caller's own pre-check).
pub fn may_close_control_room(frame: HWND) -> bool {
    let Some(hwnd) = panel() else {
        // No panel is "no control room" unless a state outlived it; a state
        // we cannot ask about is a close we hold, not wave through.
        return WORKDIRS.with(|w| w.borrow().is_none());
    };
    // The panel's root is the window that holds it. A close of any *other*
    // window has no control room in it, whatever this state says. A root we
    // cannot read falls through to the guard: a state we cannot place is a
    // close we hold, not wave through.
    if let Some(root) = frame_of_panel() {
        if root != frame {
            return true;
        }
    }
    workdirs_leave_current(hwnd, || {})
}

/// **The page's own answer about unsaved changes, onto the selected tab.**
/// The flag lives once, in the preview slot (`preview_page::dirty`), and the
/// tab is the copy that survives the page being destroyed (task 3492). Called
/// by the paint and by the leave guard, so a press between the page's word
/// and the next paint does not find the tab still clean.
fn workdirs_sync_dirty(hwnd: HWND) {
    if let Some(dirty) = crate::preview_page::dirty(&crate::preview_page::SlotKey::workdir(hwnd)) {
        WORKDIRS.with(|w| {
            let mut w = w.borrow_mut();
            if let Some(x) = w.as_mut() {
                if let Some(selected) = x.tabs.selected().map(str::to_string) {
                    x.tabs.set_dirty(&selected, dirty);
                }
            }
        });
    }
}

/// **3493's save, as the leave guard calls it** (task 3492; the frozen
/// contract in `polter-artifacts/3493/seam/SAVE-PAGE-CONTRACT.md` §4).
///
/// One request, bound to the selected tab's path and the slot's ticket; the
/// completion runs **at most once**. `true` only when the page saved, the
/// host saw its own `written`, and the same tab/path/ticket is still in
/// front -- in which case the tab's dirty is cleared here. A cancel, a
/// failure, or a page that moved underneath is `false` and changes nothing.
fn workdirs_save_current(hwnd: HWND, done: impl FnOnce(bool) + 'static) {
    workdirs_sync_dirty(hwnd);
    let key = crate::preview_page::SlotKey::workdir(hwnd);
    let Some(token) = crate::preview_page::showing(&key) else {
        wlogf!(frame_of(hwnd), "[workdirs] save: no live page to save");
        return done(false);
    };
    let Some(path) = WORKDIRS.with(|w| {
        w.borrow().as_ref().and_then(|x| x.tabs.current().map(|t| t.path.clone()))
    }) else {
        return done(false);
    };
    // **The completion owns its own copy of the two identifiers**: the call
    // below borrows `token`/`key`, so moving either into the closure is
    // E0505 (the candidate build's exact reading). The clones are the same
    // values, not a second question.
    let key_done = key.clone();
    let token_done = token.clone();
    crate::preview_page::save_page(&token, &key, move |saved| {
        let same = crate::preview_page::showing(&key_done).as_deref() == Some(token_done.as_str())
            && WORKDIRS.with(|w| {
                w.borrow()
                    .as_ref()
                    .and_then(|x| x.tabs.current().map(|t| t.path.clone()))
                    .as_deref()
                    == Some(path.as_str())
            });
        if saved && same {
            WORKDIRS.with(|w| {
                if let Some(x) = w.borrow_mut().as_mut() {
                    x.tabs.set_dirty(&path, false);
                }
            });
        }
        done(saved && same);
    });
}

fn frame_of(hwnd: HWND) -> HWND {
    unsafe { GetAncestor(hwnd, GA_ROOT) }
}

/// Ask about `path`'s unsaved text, and act on the answer: **Discard is the
/// only one that lets it go now**. Save is the asynchronous contract
/// (`save_page`); `leave` runs on a successful save of the **same**
/// page/ticket, or once when the page itself reports there is no draft left
/// (contract §2.6). Cancel and failure leave `leave` uncalled.
fn workdirs_ask_draft(hwnd: HWND, path: &str, leave: impl FnOnce() + 'static) -> bool {
    // **Ask the slot before the tab** (task 3492): the page's answer lands
    // on the tab at the next paint, and a press in between must not find the
    // tab still clean and lose the draft.
    workdirs_sync_dirty(hwnd);
    let dirty = WORKDIRS.with(|w| w.borrow().as_ref().is_some_and(|x| x.tabs.unsaved(path)));
    if !dirty {
        leave();
        return true;
    }
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    // **Through the catalogue, not the crate's plain constants** (task
    // 3492): the workdirs page's own words are deliberately not in `po/`,
    // and these four are the host's prompt. A literal is what `xgettext`
    // extracts (`--keyword=tr`); a constant would not be.
    let buttons = vec![tr("Save"), tr("Discard Changes"), tr("Cancel")];
    // The last button is the one that does nothing and the one Return
    // presses; in the message-box fallback OK is the first (Save), which
    // keeps the text too.
    let answer = crate::projects_ui::ask_with_default(
        frame,
        "[workdirs]",
        &tr("This file has unsaved changes."),
        &tr("If you close it or switch away, the changes will be lost."),
        &buttons,
        2,
        true,
    );
    match answer {
        Some(1) => {
            WORKDIRS.with(|w| {
                if let Some(x) = w.borrow_mut().as_mut() {
                    x.tabs.answered(path, workdirs::Draft::Discard);
                }
            });
            leave();
            true
        }
        Some(0) => {
            // **The save answers later.** The leave runs only from the
            // completion, and the flag below makes a duplicated completion
            // unable to run it twice. The page may report "no draft" before
            // resolving false; that is the one case where a false answer
            // retries the leave, once (contract §2.6).
            let path = path.to_string();
            let leave = std::cell::RefCell::new(Some(leave));
            workdirs_save_current(hwnd, move |saved| {
                let mut slot = leave.borrow_mut();
                let Some(leave) = slot.take() else { return };
                if saved {
                    leave();
                    return;
                }
                wlogf!(frame_of(hwnd), "[workdirs] save did not happen; the page is kept");
                let clean = WORKDIRS.with(|w| {
                    w.borrow().as_ref().is_some_and(|x| !x.tabs.unsaved(&path))
                });
                if clean {
                    leave();
                }
            });
            false
        }
        _ => false,
    }
}

/// Close one tab -- its ×, or the menu's first row. **An unsaved tab is
/// asked about first**; the model refuses it otherwise.
fn workdirs_close_tab(hwnd: HWND, path: &str) {
    let path = path.to_string();
    let before = WORKDIRS.with(|w| w.borrow().as_ref().and_then(|x| x.tabs.selected().map(str::to_string)));
    // The ask borrows `path`; the leave closure gets its own copy (E0505).
    let path_leave = path.clone();
    workdirs_ask_draft(hwnd, &path, move || {
        let force = WORKDIRS.with(|w| w.borrow().as_ref().is_some_and(|x| !x.tabs.unsaved(&path_leave)));
        let closed = WORKDIRS.with(|w| w.borrow_mut().as_mut().is_some_and(|x| x.tabs.close(&path_leave, force)));
        if closed {
            workdirs_after_bulk(hwnd, before);
        }
    });
}

/// Close Others / Close to the Right / Close All. **The model keeps every
/// unsaved tab and every pinned tab the row's rule protects**, so none of
/// these can discard text silently.
fn workdirs_close_others(hwnd: HWND, path: &str) {
    let before = WORKDIRS.with(|w| w.borrow().as_ref().and_then(|x| x.tabs.selected().map(str::to_string)));
    WORKDIRS.with(|w| {
        if let Some(x) = w.borrow_mut().as_mut() {
            x.tabs.close_others(path, false);
        }
    });
    workdirs_after_bulk(hwnd, before);
}

fn workdirs_close_right(hwnd: HWND, path: &str) {
    let before = WORKDIRS.with(|w| w.borrow().as_ref().and_then(|x| x.tabs.selected().map(str::to_string)));
    WORKDIRS.with(|w| {
        if let Some(x) = w.borrow_mut().as_mut() {
            x.tabs.close_to_right(path, false);
        }
    });
    workdirs_after_bulk(hwnd, before);
}

fn workdirs_close_all(hwnd: HWND) {
    let before = WORKDIRS.with(|w| w.borrow().as_ref().and_then(|x| x.tabs.selected().map(str::to_string)));
    WORKDIRS.with(|w| {
        if let Some(x) = w.borrow_mut().as_mut() {
            x.tabs.close_all(false);
        }
    });
    workdirs_after_bulk(hwnd, before);
}

/// A bulk close moved the selection (or did not): if the tab the page
/// belonged to is gone, close the slot and open what is in front now.
fn workdirs_after_bulk(hwnd: HWND, before: Option<String>) {
    let changed = WORKDIRS.with(|w| {
        w.borrow()
            .as_ref()
            .is_some_and(|x| x.tabs.selected().map(str::to_string) != before)
    });
    if changed {
        crate::preview_page::close(&crate::preview_page::SlotKey::workdir(hwnd));
        let tab = WORKDIRS.with(|w| {
            let mut w = w.borrow_mut();
            let x = w.as_mut()?;
            x.open = None;
            x.open_said = None;
            x.tabs.current().cloned()
        });
        if let Some(tab) = tab {
            workdirs_show_tab(hwnd, tab);
        }
    }
    workdirs_follow(hwnd);
    let _ = unsafe { InvalidateRect(Some(hwnd), None, false) };
}

fn workdirs_toggle_pin(hwnd: HWND, path: &str) {
    WORKDIRS.with(|w| {
        if let Some(x) = w.borrow_mut().as_mut() {
            let pinned = x.tabs.tab(path).is_some_and(|t| t.pinned);
            x.tabs.set_pinned(path, !pinned);
        }
    });
    workdirs_follow(hwnd);
    let _ = unsafe { InvalidateRect(Some(hwnd), None, false) };
}

/// Move the strip's window so the selected tab is in it, on the last paint's
/// geometry (the only place the capacity is known).
fn workdirs_follow(hwnd: HWND) {
    WORKDIRS.with(|w| {
        let mut w = w.borrow_mut();
        let Some(x) = w.as_mut() else { return };
        let index = x.tabs.files().iter().position(|t| x.tabs.is_selected(&t.path));
        let count = x.tabs.files().len();
        let capacity = x.drawn.as_ref().map(|(_, lay)| lay.tab_capacity).unwrap_or(0);
        if let Some(i) = index {
            x.tab_start = workdirs_scene::follow_tab_index(i, x.tab_start, count, capacity);
        }
    });
}

fn workdirs_copy_path(hwnd: HWND, path: &str) {
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    match crate::tabs::copy_to_clipboard(path) {
        Ok(()) => wlogf!(frame, "[control-room] workdirs: copied the path {}", path),
        Err(why) => wlogf!(frame, "[control-room] workdirs: the path was not copied: {}", why),
    }
}

fn workdirs_reveal(hwnd: HWND, path: &str) {
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    let started = crate::shellopen::detached_program(
        Some(frame),
        "[workdirs]",
        "explorer.exe".to_string(),
        format!("/select,\"{path}\""),
    );
    if !started {
        wlogf!(frame, "[control-room] workdirs: Explorer could not be started for {}", path);
    }
}

/// The menu on a workbench tab, at a client point: whether the point was one
/// (and so whether the list's menu should be shown instead).
///
/// **The rows are the macOS tab's** (task 3492): Close, Close Others, Close
/// to the Right, Close All, Pin/Unpin, Copy Path, Show in Explorer. What a
/// row may do is the model's answer (`Tabs`): pinned tabs survive the two
/// bulk closes, unsaved ones survive all of them.
fn workdirs_tab_menu(hwnd: HWND, x: i32, y: i32) -> bool {
    let found = WORKDIRS.with(|w| {
        let w = w.borrow();
        let st = w.as_ref()?;
        let (at_page, lay) = st.drawn.as_ref()?;
        if !at_page.holds(lay, x, y) {
            return None;
        }
        let (px, py) = at_page.local(x, y);
        let (tab, _) = lay.tab_at(px, py)?;
        let index = st.tabs.files().iter().position(|t| t.path == tab.key)?;
        Some((tab.key.clone(), tab.pinned, index, st.tabs.files().len()))
    });
    let Some((path, pinned, index, count)) = found else { return false };
    unsafe {
        let Ok(menu) = CreatePopupMenu() else { return false };
        let item = |id: usize, label: &str, enabled: bool| {
            let flags = if enabled { MF_STRING } else { MF_STRING | MF_GRAYED };
            let _ = AppendMenuW(menu, flags, id, PCWSTR(wide(label).as_ptr()));
        };
        // **Literal msgids at the point of use** (task 3492): `xgettext`
        // runs with `--keyword=tr`, so `tr("Close Tab")` reaches the
        // catalogue and `tr(SOME_CONST)` does not. These are the mac tab
        // menu's own words, so one translation serves both hosts.
        item(1, &tr("Close Tab"), true);
        item(2, &tr("Close Others"), count > 1);
        item(3, &tr("Close to the Right"), index + 1 < count);
        item(4, &tr("Close All"), true);
        let _ = AppendMenuW(menu, MF_SEPARATOR, 0, PCWSTR::null());
        let pin = if pinned { tr("Unpin") } else { tr("Pin") };
        item(5, &pin, true);
        let _ = AppendMenuW(menu, MF_SEPARATOR, 0, PCWSTR::null());
        item(6, &tr("Copy Path"), true);
        item(7, &tr("Show in Explorer"), true);
        let mut at = POINT { x, y };
        let _ = ClientToScreen(hwnd, &mut at);
        let picked = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON, at.x, at.y, None, hwnd, None);
        let _ = DestroyMenu(menu);
        match picked.0 as usize {
            1 => workdirs_close_tab(hwnd, &path),
            2 => workdirs_close_others(hwnd, &path),
            3 => workdirs_close_right(hwnd, &path),
            4 => workdirs_close_all(hwnd),
            5 => workdirs_toggle_pin(hwnd, &path),
            6 => workdirs_copy_path(hwnd, &path),
            7 => workdirs_reveal(hwnd, &path),
            _ => {}
        }
    }
    true
}

/// What a left press on the page found.
enum WorkdirsPress {
    /// A workbench tab: select it or close it (`true`).
    Tab(String, bool),
    /// A tree row.
    Row(String, RowWhat),
}

/// A press on the page: on a workbench tab, on the tree, or anywhere else on
/// the page (which is what gives it the keys). Whether it was on the page.
fn workdirs_press(hwnd: HWND, x: i32, y: i32) -> bool {
    let acted = WORKDIRS.with(|w| {
        let mut w = w.borrow_mut();
        let Some(st) = w.as_mut() else { return None };
        let Some((at_page, lay)) = st.drawn.as_ref() else {
            st.keys = false;
            return None;
        };
        // **The page takes the keys only where it is drawn.** A press
        // anywhere else on the panel is the list's, and used to leave this
        // page holding them (task 3158) because the box it checked was the
        // right side's, not the page's.
        if !at_page.holds(lay, x, y) {
            st.keys = false;
            return None;
        }
        st.keys = true;
        let (px, py) = at_page.local(x, y);
        // **The strip first**: a tab is not a row, and its × is its own
        // box (task 3492).
        if let Some((tab, what)) = lay.tab_at(px, py) {
            return Some(WorkdirsPress::Tab(tab.key.clone(), what == workdirs_scene::TabWhat::Close));
        }
        let row = lay.row_at(px, py)?;
        let (key, what) = (row.key.clone(), row.what);
        st.page.tree.select(Some(&key));
        Some(WorkdirsPress::Row(key, what))
    });
    let Some(acted) = acted else { return false };
    match acted {
        WorkdirsPress::Tab(path, close) => {
            if close {
                workdirs_close_tab(hwnd, &path);
            } else {
                workdirs_select_tab(hwnd, &path);
            }
            true
        }
        WorkdirsPress::Row(key, what) => {
            workdirs_act(hwnd, &key, what);
            true
        }
    }
}

/// ↑↓ move among the rows the page draws, keeping the next row in sight;
/// Enter opens or shuts the selected directory, or opens the selected file.
/// Only once the page has the keys. Whether it took the key.
fn workdirs_key(hwnd: HWND, key: u16) -> bool {
    let (keys, drawn, selected) = WORKDIRS.with(|w| {
        let w = w.borrow();
        match w.as_ref() {
            Some(x) => (x.keys, x.drawn.clone(), x.page.tree.selected().map(str::to_string)),
            None => (false, None, None),
        }
    });
    if !keys {
        return false;
    }
    let Some((_, lay)) = drawn else { return false };
    if key == VK_UP.0 || key == VK_DOWN.0 {
        let rows: Vec<&workdirs_scene::RowAt> = lay.rows.iter().filter(|r| r.what != RowWhat::Note).collect();
        if rows.is_empty() {
            return true;
        }
        let at = selected.as_deref().and_then(|k| rows.iter().position(|r| r.key == k));
        let next = match (at, key == VK_DOWN.0) {
            (Some(i), true) => (i + 1).min(rows.len() - 1),
            (Some(i), false) => i.saturating_sub(1),
            (None, true) => 0,
            (None, false) => rows.len() - 1,
        };
        let key = rows[next].key.clone();
        WORKDIRS.with(|w| {
            if let Some(x) = w.borrow_mut().as_mut() {
                x.page.tree.select(Some(&key));
                x.scroll = lay.follow(&key, x.scroll);
            }
        });
        let _ = unsafe { InvalidateRect(Some(hwnd), None, false) };
        return true;
    }
    if key == VK_RETURN.0 {
        let Some(selected) = selected else { return true };
        if let Some(row) = lay.row(&selected) {
            let (k, what) = (row.key.clone(), row.what);
            workdirs_act(hwnd, &k, what);
        }
        return true;
    }
    false
}

/// The pointer, at (x, y) in the panel's pixels or gone: which row it is on,
/// drawn again when that changed.
fn workdirs_hover(hwnd: HWND, at: Option<(i32, i32)>) {
    let changed = WORKDIRS.with(|w| {
        let mut w = w.borrow_mut();
        let Some(x) = w.as_mut() else { return false };
        let now = match (at, x.drawn.as_ref()) {
            // The same value the paint stored and the press asks: a hovered
            // row and a pressed row are found the same way (task 3158).
            (Some((px, py)), Some((at_page, lay))) => at_page.hit(lay, px, py).map(|r| r.key.clone()),
            _ => None,
        };
        let changed = now != x.hover;
        x.hover = now;
        changed
    });
    if changed {
        let _ = unsafe { InvalidateRect(Some(hwnd), None, false) };
    }
}

fn workdirs_wheel(hwnd: HWND, x: i32, y: i32, delta: i32) -> bool {
    let moved = WORKDIRS.with(|w| {
        let mut w = w.borrow_mut();
        let Some(st) = w.as_mut() else { return None };
        let (at_page, lay) = st.drawn.as_ref()?;
        // **The page takes the wheel wherever it is in front** -- over the
        // tree it scrolls it, over the other two columns it does nothing --
        // so a notch over the workbench does not scroll the list on the
        // left (the wheel's fall-through is the list's). The page's own
        // points are `At`'s, the same ones the paint drew with.
        if !at_page.holds(lay, x, y) {
            return None;
        }
        let (px, py) = at_page.local(x, y);
        let inside_tree = px >= lay.viewport.x
            && px < lay.viewport.x + lay.viewport.w
            && py >= lay.viewport.y
            && py < lay.viewport.y + lay.viewport.h;
        if inside_tree {
            let by = polter_control_room::panestack::scroll(0, delta, WHEEL_ROWS * workdirs_scene::tile::TREE_ROW);
            let to = (st.scroll + by).clamp(0.0, lay.max_scroll());
            let moved = to != st.scroll;
            st.scroll = to;
            return Some(moved);
        }
        // Over the tab strip it moves the window of tabs, one tab a notch
        // (task 3492): the strip has no scrollbar and a fixed tab width, so
        // this is the only way to the fourth tab.
        let inside_strip = px >= lay.strip.x
            && px < lay.strip.x + lay.strip.w
            && py >= lay.strip.y
            && py < lay.strip.y + lay.strip.h;
        if inside_strip {
            let by: isize = if delta > 0 { -1 } else { 1 };
            let max = lay.tab_max_start() as isize;
            let to = (st.tab_start as isize + by).clamp(0, max) as usize;
            let moved = to != st.tab_start;
            st.tab_start = to;
            return Some(moved);
        }
        Some(false)
    });
    if moved == Some(true) {
        let _ = unsafe { InvalidateRect(Some(hwnd), None, false) };
    }
    moved.is_some()
}

/// A refusal in a person's words: the core's own sentence where it wrote
/// one, and this host's where it did not.
fn workdirs_failure_words(f: &workdirs::Failure) -> String {
    match f.why() {
        Some(said) => said.to_string(),
        None => crate::i18n::tr(workdirs_scene::msg::NOT_READ),
    }
}

fn show_error_words(e: crate::preview_page::ShowError) -> String {
    match e {
        crate::preview_page::ShowError::Budget => crate::i18n::tr("No room for another preview."),
        crate::preview_page::ShowError::AlreadyOwned => crate::i18n::tr("That preview is open in another slot."),
        crate::preview_page::ShowError::Unsupported => crate::i18n::tr("No plugin can show this file."),
    }
}

/// Put the file in the preview slot, at the workbench's box -- or say why it
/// could not be. The same box at the next paint asks nothing; a resize asks
/// again (the slot takes the new bounds).
fn workdirs_show(hwnd: HWND, at: &Px, layout: &workdirs_scene::Layout) {
    let Some((token, plugin, was)) = WORKDIRS.with(|w| {
        let w = w.borrow();
        let o = w.as_ref()?.open.as_ref()?;
        Some((o.token.clone(), o.plugin.clone(), o.rect))
    }) else {
        return;
    };
    let target = at.rect(layout.body);
    if target.right <= target.left || target.bottom <= target.top {
        return;
    }
    let px = (target.left, target.top, target.right, target.bottom);
    if was == Some(px) {
        return;
    }
    match crate::preview_page::show(crate::preview_page::SlotKey::workdir(hwnd), target, &token, plugin.as_ref()) {
        Ok(()) => WORKDIRS.with(|w| {
            if let Some(x) = w.borrow_mut().as_mut() {
                if let Some(o) = x.open.as_mut() {
                    o.rect = Some(px);
                }
            }
        }),
        Err(e) => {
            // **A ticket `show` refused is the caller's to close**, and it
            // must not be left live: nothing else holds it.
            crate::preview_page::close_unowned(&token);
            WORKDIRS.with(|w| {
                if let Some(x) = w.borrow_mut().as_mut() {
                    x.open = None;
                    x.open_said = Some(show_error_words(e));
                }
            });
            let _ = unsafe { InvalidateRect(Some(hwnd), None, false) };
        }
    }
}

/// The page, inside `page` of the right side `at`, when it is the page in
/// front and there is an answer to draw.
unsafe fn paint_workdirs(hwnd: HWND, dc: HDC, at: Px, page: Rect, theme: &Theme) {
    if selection().map(|g| page_of(&g)) != Some(Page::Workdirs) {
        WORKDIRS.with(|w| {
            if let Some(x) = w.borrow_mut().as_mut() {
                x.drawn = None;
            }
        });
        return;
    }
    let scale = at.scale;
    workdirs_sync_dirty(hwnd);
    let built = WORKDIRS.with(|w| {
        let w = w.borrow();
        let x = w.as_ref()?;
        let view = workdirs_scene::View {
            page: &x.page,
            hover: x.hover.as_deref(),
            scroll: x.scroll,
            tabs: &x.tabs,
            tab_start: x.tab_start,
            open_said: x.open_said.as_deref(),
            said: x.said.as_deref(),
        };
        Some(workdirs_scene::build(&view, theme, page.w, page.h, &|s| tr(s)))
    });
    let Some((items, layout)) = built else { return };
    // **One origin, and everything starts from it** (tasks 3158 and 3164):
    // where the page is in the panel -- the right side's origin **plus the
    // page's place in that side** (`scene::terminal_rect`, one bar height
    // down). The paint used to draw from the side's origin and hit-test
    // from the page's, so every row was drawn ~32 points above where it
    // was hit; a click on a row's centre opened the row above it.
    let at_page = workdirs_scene::At::drawn(at.ox, at.oy, scale, page);
    let (ox, oy) = at_page.origin();
    let page_at = Px { scale, ox, oy };
    let mut fonts = Fonts { dpi: (scale * 96.0).round() as i32, made: Vec::new() };
    unsafe { paint_items(dc, page_at, &items, &mut fonts, source::clock()) };
    drop(fonts);
    WORKDIRS.with(|w| {
        if let Some(x) = w.borrow_mut().as_mut() {
            x.drawn = Some((at_page, layout.clone()));
        }
    });
    // The preview box is the page's own: the same origin, or the file is
    // drawn a bar height off too.
    workdirs_show(hwnd, &page_at, &layout);
    // **A list that grew shorter keeps the tree no further up than it can
    // be**: a directory folded, or a level that came back with fewer rows.
    let over = WORKDIRS.with(|w| {
        let mut w = w.borrow_mut();
        let Some(x) = w.as_mut() else { return false };
        let max = layout.max_scroll();
        if x.scroll > max {
            x.scroll = max;
            true
        } else {
            false
        }
    });
    if over {
        let _ = unsafe { InvalidateRect(Some(hwnd), None, false) };
    }
}

fn chat_sync(hwnd: HWND) {
    let want = chat_group();
    if !crate::chat_native::settled(&want) {
        crate::tabs::layout(unsafe { GetAncestor(hwnd, GA_ROOT) });
    }
}

/// The page whose tab is at (x, y) in the panel's pixels, when there is a
/// strip of tabs there.
fn tab_at(hwnd: HWND, x: i32, y: i32) -> Option<Page> {
    let g = geometry(hwnd);
    let (px, py) = (x as f64 / g.scale - g.room.right.x, y as f64 / g.scale - g.room.right.y);
    let detail = detail();
    let selected = selection()?;
    let theme = look::theme(dark(hwnd));
    source::with(|data| {
        let Data::Ready(r) = data else { return None };
        let row = r.list.row(&selected)?;
        right_paged(hwnd, &g, &detail, Some(row), &r.snapshot, theme, false, &|s| tr(s), None).strip?.hit(px, py)
    })
}

/// Bring `page` to the front for the selected group. Leaving the
/// supervisor's page hides its terminal (`tabs::layout` asks
/// `shows_terminal`) and takes the keyboard out of it first: the terminal
/// stays lent, and typing would otherwise go on into a window nobody can
/// see (`tabs::typing_pane` reads only the loan's keyboard flag).
fn show_page(hwnd: HWND, page: Page) {
    let Some(group) = selection() else { return };
    if page_of(&group) == page {
        return;
    }
    // **Leaving the working-directories page destroys its one live page**,
    // so a draft is asked about first (task 3492). The state exists only
    // while that page is in front; a Save runs this closure after a
    // successful, same-page save.
    if page_of(&group) == Page::Workdirs {
        workdirs_leave_current(hwnd, move || show_page_now(hwnd, group, page));
        return;
    }
    show_page_now(hwnd, group, page);
}

fn show_page_now(hwnd: HWND, group: String, page: Page) {
    PAGES.with(|p| p.borrow_mut().insert(group.clone(), page));
    // The panel has the keyboard from the press on the tab; the task page
    // has the keys once it is in front (task 2142).
    if page.takes_the_keys() {
        TASKS_KEYS_COMING.with(|c| c.set(true));
        WORKDIRS_KEYS_COMING.with(|c| c.set(page == Page::Workdirs));
    }
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    if !page.shows_terminal() && crate::tabs::keyboard_in_lent(frame) {
        crate::tabs::keyboard_on_the_list(frame);
        unsafe {
            let _ = SetFocus(Some(hwnd));
        }
    }
    wlogf!(frame, "[control-room] {:?}: page {:?} in front", group, page);
    crate::tabs::layout(frame);
    // As on every press (`WM_LBUTTONDOWN`): with the panel holding the
    // keyboard, the input method's document has none.
    if unsafe { GetFocus() } == hwnd {
        crate::ime_focus(false);
    }
    let _ = unsafe { InvalidateRect(Some(hwnd), None, false) };
}

/// Scroll the rows to `to` points, kept to what they can be. A chip on its
/// way moves with the rows, so that it goes on from where it is seen.
/// Whether anything moved.
fn set_scroll(hwnd: HWND, at: &ListLayout, to: f64) -> bool {
    let to = layout::scroll::kept(to, at.content_height, at.viewport);
    let by = to - at.scrolled;
    if by == 0.0 {
        return false;
    }
    SCROLLED.with(|s| s.set(to));
    // A name being typed moves with its row -- later, outside the caller's
    // look at the source (`place_rename` takes its own).
    if rename_handles().is_some() {
        let _ = unsafe { PostMessageW(Some(hwnd), WM_ROOM_RENAME, WPARAM(3), LPARAM(0)) };
    }
    STATE.with(|s| {
        if let Some(sl) = s.borrow_mut().as_mut().and_then(|st| st.slide.as_mut()) {
            sl.from.y -= by;
        }
    });
    let _ = unsafe { InvalidateRect(Some(hwnd), None, false) };
    true
}

/// Bring row `id` wholly into sight by the least scroll, as `at` is
/// scrolled now, and remember that it was (`REVEALED`).
fn reveal(hwnd: HWND, at: &ListLayout, id: Option<&str>) {
    if let Some(to) = at.reveal(id) {
        set_scroll(hwnd, at, to);
    }
    // Where it lies now that it has been scrolled to (`ListLayout::sight_key`):
    // the layout is the one it was scrolled in, before the scroll, and
    // where a row was laid out does not move when the rows scroll.
    REVEALED.with(|r| *r.borrow_mut() = at.sight_key(id));
}

fn selection() -> Option<String> {
    STATE.with(|s| s.borrow().as_ref().and_then(|st| st.selection.current().map(str::to_string)))
}

fn panel() -> Option<HWND> {
    STATE.with(|s| s.borrow().as_ref().map(|st| HWND(st.hwnd as *mut c_void)))
}

/// The top-level window the panel is in, when there is a panel. The UI
/// thread's answer: anywhere else there is none (`STATE` is per thread).
/// For a control room alert that has to flash a taskbar button and names
/// no window of its own (task 1575).
pub fn frame_of_panel() -> Option<HWND> {
    let root = unsafe { GetAncestor(panel()?, GA_ROOT) };
    (!root.0.is_null()).then_some(root)
}

// ------------------------------------------------------------------ lifetime

/// Make the panel as a child of `frame`, hidden, at `bounds`. `tabs::layout`
/// shows it.
pub fn create(frame: HWND, hinst: HINSTANCE, bounds: TreeRect) -> Option<HWND> {
    if let Some(existing) = panel() {
        // The tab model is what says there is one; a panel with no tab is
        // this file's own leak, and making a second would hide it.
        wlogf!(frame, "[control-room] BUG: a panel already exists ({:?}); not making another", existing.0);
        return None;
    }
    unsafe {
        let wc = WNDCLASSEXW {
            cbSize: std::mem::size_of::<WNDCLASSEXW>() as u32,
            lpfnWndProc: Some(wndproc),
            hInstance: hinst,
            hCursor: LoadCursorW(None, IDC_ARROW).unwrap_or_default(),
            lpszClassName: CLASS,
            ..Default::default()
        };
        // Registering twice fails with "class already exists", which is the
        // second opening of the control room and not an error.
        let _ = RegisterClassExW(&wc);
        let made = CreateWindowExW(
            WINDOW_EX_STYLE(0),
            CLASS,
            PCWSTR::null(),
            // Its children are clipped out of its own painting: the field a
            // new group is named in is one, and a paint is one blit of the
            // whole panel.
            WS_CHILD | WS_CLIPSIBLINGS | WS_CLIPCHILDREN,
            bounds.x as i32,
            bounds.y as i32,
            (bounds.w as i32).max(1),
            (bounds.h as i32).max(1),
            Some(frame),
            None,
            Some(hinst),
            None,
        );
        let hwnd = match made {
            Ok(h) => h,
            Err(e) => {
                wlogf!(frame, "[control-room] CreateWindowExW failed: {e:?}");
                return None;
            }
        };
        // **No input method on the panel itself** (group seq 243, 245, 246):
        // it takes no text, but it had the thread's default input context,
        // so a letter pressed on it started a composition -- through IMM,
        // which the TSF document handed away in `WM_SETFOCUS` never sees --
        // and the arrow keys after it went to the candidate window, not the
        // list. 9b5794ea5 did the same. The fields made on it are windows of
        // their own and keep their contexts; the overlay of `shot.rs` does
        // the same for the same reason.
        let _ = windows::Win32::UI::Input::Ime::ImmAssociateContext(hwnd, windows::Win32::UI::Input::Ime::HIMC::default());
        wlogf!(frame, "[control-room] its panel {:?} has no input context", hwnd.0);
        PANEL.store(hwnd.0 as isize, Ordering::Release);
        PAINTED.store(false, Ordering::Release);
        let kept = KEPT.with(|k| k.borrow().clone());
        STATE.with(|s| {
            *s.borrow_mut() = Some(State {
                hwnd: hwnd.0 as isize,
                slide: None,
                seen: SeenMarker::default(),
                dwell: None,
                selection: Selection::opened(kept),
                swallow_syschar: false,
                lending: Lending::default(),
            })
        });
        // The snapshot there already is, if there is one, is this control
        // room's first: a group that went away while it was closed is
        // dropped, and with nothing selected it starts where the core says.
        take_snapshot();
        arm_seen(hwnd);
        Some(hwnd)
    }
}

/// Destroy the panel. Its state goes in `WM_DESTROY`, so that a panel
/// destroyed with its parent frame is forgotten the same way.
pub fn destroy(hwnd: HWND) {
    unsafe {
        let _ = DestroyWindow(hwnd);
    }
}

/// A new snapshot is in `control_room_source`.
pub fn snapshot_changed() {
    let Some(hwnd) = panel() else { return };
    take_snapshot();
    // A row that stops while the person is on it is seen like any other:
    // the wait starts when the core first says "not looked at", and a row
    // that was already unseen is left alone, or every list would start the
    // wait over (`SeenMarker::list_changed`; a wait already running is
    // never cut short by this).
    list_changed(hwnd);
    // A group the person just made is selected as soon as it is listed.
    select_made(hwnd);
    // An ask being tried again may have gone in, or been given up on.
    follow_asks(hwnd);
    // The supervisor the core names may have changed, or gone.
    sync_loan(hwnd);
    // A task may have moved: the task page asks again (API.md §2.2).
    tasks_fetch(hwnd);
    // A group's working directories may have moved: its page asks again.
    workdirs_fetch(hwnd);
    // A chat whose group is gone -- deleted, renamed, archived -- goes too.
    crate::chat_native::prune(|g| {
        source::with(|data| match data {
            Data::Ready(r) => r.list.row(g).is_some(),
            // Nothing known is not the same as gone: kept.
            Data::NotYet | Data::Unreadable(_) => true,
        })
    });
    unsafe {
        let _ = InvalidateRect(Some(hwnd), None, false);
    }
}

/// The control room's panel, when it is open: what a refusal about a
/// group's project is said under (task 1714).
pub(crate) fn panel_hwnd() -> Option<HWND> {
    panel()
}

/// The animation clock ticked (`control_room_source`).
pub fn tick() {
    let Some(hwnd) = panel() else { return };
    unsafe {
        if IsWindowVisible(hwnd).as_bool() {
            let _ = InvalidateRect(Some(hwnd), None, false);
        }
    }
}

/// Tell the selection about the snapshot there is now. With none that can
/// be read there is nothing to check it against, and it stands.
fn take_snapshot() {
    source::with(|data| match data {
        Data::Ready(r) => STATE.with(|s| {
            if let Some(st) = s.borrow_mut().as_mut() {
                st.selection.snapshot(&r.list, r.snapshot.open_on.as_deref());
            }
        }),
        Data::NotYet => {}
        Data::Unreadable(_) => {}
    });
}

// ------------------------------------------------------------------ geometry

struct Geometry {
    scale: f64,
    room: Room,
}

fn geometry(hwnd: HWND) -> Geometry {
    let scale = unsafe { GetDpiForWindow(hwnd) }.max(96) as f64 / 96.0;
    let mut rc = RECT::default();
    unsafe {
        let _ = GetClientRect(hwnd, &mut rc);
    }
    Geometry { scale, room: Room::new(rc.right as f64 / scale, rc.bottom as f64 / scale).with_note(note_open()) }
}

/// Light or dark for the control room in `hwnd`'s window: **its terminal's
/// background**, as the strip and the frame round it (`termcolor::chrome`,
/// the macOS rule, task 1550). It used to be the system's setting, which put
/// a light control room inside a dark strip on a light system.
fn dark(hwnd: HWND) -> bool {
    crate::termcolor::chrome(unsafe { GetAncestor(hwnd, GA_ROOT) }).dark
}

/// Whether the control room is what the person is looking at: its panel is
/// showing, and its window is the one in front.
fn in_front(hwnd: HWND) -> bool {
    unsafe { IsWindowVisible(hwnd).as_bool() && GetForegroundWindow() == GetAncestor(hwnd, GA_ROOT) }
}

// ----------------------------------------------------------------- selecting

/// Where the chip is right now, in the panel's points; how far it is
/// lifted; and whether it is on its way. Where it is on the way is
/// `slide::Run`'s to say; this only tells it the time.
fn chip_now(at: &ListLayout, selected: Option<&str>) -> (Option<Rect>, f64, bool) {
    let Some(rest) = at.chip(selected) else { return (None, 0.0, false) };
    STATE.with(|s| {
        let st = s.borrow();
        match st.as_ref().and_then(|st| st.slide.as_ref()) {
            Some(sl) => {
                let run = slide::Run { from: sl.from, to: rest, lift_scale: selection::LIFT_SCALE_ROW };
                let frame = run.frame(sl.started.elapsed().as_secs_f64());
                (Some(frame.chip), frame.lift, !frame.last)
            }
            None => (Some(rest), 0.0, false),
        }
    })
}

fn select(hwnd: HWND, id: Option<String>) {
    if id == selection() {
        // The same row again changes nothing on the left. The right side is
        // still asked: with nothing to do it does nothing, and a row that
        // was lit with the right side behind it (task 1441) could not be
        // brought up to date by clicking it, which is the first thing a
        // person tries.
        sync_loan(hwnd);
        return;
    }
    // **A change of group destroys the working-directories page's one live
    // page**; a draft is asked about first (task 3492), and a Save runs the
    // selection after a successful, same-page save. The state exists only
    // while that page is in front of this group.
    let on_workdirs = WORKDIRS.with(|w| w.borrow().is_some());
    if on_workdirs {
        workdirs_leave_current(hwnd, move || select_now(hwnd, id));
        return;
    }
    select_now(hwnd, id);
}

fn select_now(hwnd: HWND, id: Option<String>) {
    let g = geometry(hwnd);
    // The row brought into sight first, so that both ends of the slide are
    // where they are seen after it (task 1657).
    source::with(|data| {
        if let Data::Ready(r) = data {
            reveal(hwnd, &list_layout(hwnd, &r.list, g.room.panel.h), id.as_deref());
        }
    });
    // Both ends of the slide, from the one layout the list has now.
    let ends = source::with(|data| match data {
        Data::Ready(r) => {
            let at = list_layout(hwnd, &r.list, g.room.panel.h);
            let from = chip_now(&at, selection().as_deref()).0;
            Some((from, at.chip(id.as_deref())))
        }
        Data::NotYet => None,
        Data::Unreadable(_) => None,
    });
    // The person's own choice, and what a reopened control room starts on.
    KEPT.with(|k| *k.borrow_mut() = id.clone());
    STATE.with(|s| {
        if let Some(st) = s.borrow_mut().as_mut() {
            st.selection.choose(id.clone());
        }
    });
    // Whether it slides at all is the rule's: not with the system's
    // animations off, not from nowhere, not to where it already is.
    let slides = match ends {
        Some((from, Some(to))) => match slide::plan(from, to, source::animations_on()) {
            slide::Plan::Slide { .. } => from.map(|from| Slide { from, started: std::time::Instant::now(), ticks: 0 }),
            slide::Plan::Jump => None,
        },
        _ => None,
    };
    let sliding = slides.is_some();
    STATE.with(|s| {
        if let Some(st) = s.borrow_mut().as_mut() {
            st.slide = slides;
        }
    });
    unsafe {
        if sliding {
            SetTimer(Some(hwnd), TIMER_SLIDE, 16, None);
        } else {
            let _ = KillTimer(Some(hwnd), TIMER_SLIDE);
        }
        let _ = InvalidateRect(Some(hwnd), None, false);
    }
    wlogf!(unsafe { GetAncestor(hwnd, GA_ROOT) }, "[control-room] selected {:?}", id);
    arm_seen(hwnd);
    // Another group's supervisor on the right; the keyboard stays here.
    sync_loan(hwnd);
}

/// Tell the marker what is selected now, and start its wait if it asks for
/// one.
fn arm_seen(hwnd: HWND) {
    // A group the core selected for the person is on screen and is not a
    // look: the marker is told nothing is selected until they choose it.
    let selected = STATE
        .with(|s| s.borrow().as_ref().and_then(|st| st.selection.is_a_look().then(|| st.selection.current().map(str::to_string))))
        .flatten();
    let dwell = source::with(|data| {
        let row = match data {
            Data::Ready(r) => selected.as_deref().and_then(|id| r.list.row(id)),
            Data::NotYet => None,
            Data::Unreadable(_) => None,
        };
        STATE.with(|s| s.borrow_mut().as_mut().and_then(|st| st.seen.selection_changed(row)))
    });
    let waits = dwell.is_some();
    STATE.with(|s| {
        if let Some(st) = s.borrow_mut().as_mut() {
            st.dwell = dwell;
        }
    });
    unsafe {
        if waits {
            SetTimer(Some(hwnd), TIMER_SEEN, (selection::SEEN_AFTER * 1000.0) as u32, None);
        } else {
            let _ = KillTimer(Some(hwnd), TIMER_SEEN);
        }
    }
}

/// A new list has arrived: tell the marker the selected row as it is now,
/// and start a wait if that is news.
fn list_changed(hwnd: HWND) {
    // A refused "Fix" is said while there is a button to press again.
    let stands = FIX_REFUSAL.with(|f| f.borrow().as_ref().map(|(row, _)| row.clone())).map(|row| {
        source::with(|data| match data {
            Data::Ready(r) => act::fix_refusal_stands(&row, r.list.rows()),
            Data::NotYet => false,
            Data::Unreadable(_) => false,
        })
    });
    if stands == Some(false) {
        FIX_REFUSAL.with(|f| *f.borrow_mut() = None);
    }
    let selected = STATE
        .with(|s| s.borrow().as_ref().and_then(|st| st.selection.is_a_look().then(|| st.selection.current().map(str::to_string))))
        .flatten();
    let dwell = source::with(|data| {
        let row = match data {
            Data::Ready(r) => selected.as_deref().and_then(|id| r.list.row(id)),
            Data::NotYet => None,
            Data::Unreadable(_) => None,
        };
        STATE.with(|s| s.borrow_mut().as_mut().and_then(|st| st.seen.list_changed(row)))
    });
    // None is "nothing new": whatever wait is running goes on.
    let Some(dwell) = dwell else { return };
    STATE.with(|s| {
        if let Some(st) = s.borrow_mut().as_mut() {
            st.dwell = Some(dwell);
        }
    });
    unsafe {
        SetTimer(Some(hwnd), TIMER_SEEN, (selection::SEEN_AFTER * 1000.0) as u32, None);
    }
}

/// The wait is over: send `seen` if the marker still says so.
fn seen_due(hwnd: HWND) {
    unsafe {
        let _ = KillTimer(Some(hwnd), TIMER_SEEN);
    }
    let front = in_front(hwnd);
    let request = STATE.with(|s| {
        let mut st = s.borrow_mut();
        let st = st.as_mut()?;
        let dwell = st.dwell.take()?;
        let request = st.seen.due(&dwell, front).and_then(|a| act::encode(&a));
        request.map(|r| (r, dwell.row))
    });
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    match request {
        Some((request, group)) => match source::act(&request) {
            Ok(()) => wlogf!(frame, "[control-room] seen sent for {:?}", group),
            Err(name) => {
                let refusal = act::Refusal::parse(&name);
                wlogf!(frame, "[control-room] seen for {:?} refused: {} ({:?})", group, name, refusal);
                if refusal.means_look_again() {
                    source::look_again();
                }
            }
        },
        // not-gated: the condition is the event -- the selection moved on,
        // or the control room was not in front when the wait ended.
        None => wlogf!(frame, "[control-room] seen not sent: selection moved, or not in front (in_front={})", front),
    }
}

/// The person took the supervisor back to its own tab and now asks for it
/// here again, by pressing the right-hand side (task 1758, macOS's
/// "Click to switch here").
fn ask_here(hwnd: HWND) {
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    wlogf!(frame, "[control-room] asked for the supervisor here again");
    lend(hwnd, Event::AskedFor);
}

/// "Go to its tab" for the selected group.
fn go_to_supervisor(hwnd: HWND) {
    let selected = selection();
    let steward = source::with(|data| match data {
        Data::Ready(r) => selected.as_deref().and_then(|id| r.list.row(id)).and_then(|row| row.steward.clone()),
        Data::NotYet => None,
        Data::Unreadable(_) => None,
    });
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    match steward {
        Some(key) => {
            let went = crate::tabs::go_to_terminal(&key);
            wlogf!(frame, "[control-room] go to supervisor {} of {:?} -> {}", key, selected, went);
        }
        None => wlogf!(frame, "[control-room] go to supervisor: {:?} has none, or nothing is selected", selected),
    }
}

// --------------------------------------- a new group, and a supervisor for one
//
// The two things the person does about a group rather than to a terminal
// (`control-room.md`, 6.4). What they say, where they are and when they are
// offered is `polter_control_room` -- `scene::name_field`, `build_start`,
// `rules::made_group_to_select`, `act::Refusal` -- and is tested there. Here
// is the part that needs a window: a field to type a name in, a menu of
// roles, the system's folder picker.

/// The field a new group's name is typed in: the system's own edit control,
/// so that an input method composes in it as it does anywhere else.
struct NameField {
    edit: isize,
    font: isize,
    brush: isize,
    old_proc: isize,
    /// Why the name as typed made no group.
    refusal: Option<String>,
}

/// What the person picked for the supervisor about to be started, for one
/// group, and what the last press came to.
#[derive(Default, Clone)]
struct StartPicks {
    group: Option<String>,
    role: Option<String>,
    cwd: Option<String>,
    /// Which session, when the two are offered; none until one is pressed.
    session: Option<act::Session>,
    /// Which agent CLI, when there is a choice (#1678); none until one is
    /// pressed.
    cli: Option<String>,
    refusal: Option<String>,
}

thread_local! {
    static NAMING: RefCell<Option<NameField>> = const { RefCell::new(None) };
    /// A group the person has just made, until the core lists it.
    static AWAITED: RefCell<Option<String>> = const { RefCell::new(None) };
    static PICKS: RefCell<StartPicks> = RefCell::new(StartPicks::default());
    /// Why the last "Fix" was refused (task 1560), and on which row: said
    /// beside its button until it is pressed again or the card stops
    /// offering it (`act::fix_refusal_stands`).
    static FIX_REFUSAL: RefCell<Option<(String, String)>> = const { RefCell::new(None) };
}

/// The field's window, when a group is being named. **A copy, taken with the
/// borrow already over**: what is done with it next -- giving it the
/// keyboard, reading it, destroying it -- sends messages back into this
/// thread, and `name_proc` reads `NAMING` on every one of them.
fn name_edit() -> Option<isize> {
    NAMING.with(|n| n.borrow().as_ref().map(|f| f.edit))
}

/// Stop naming: what the field held, for the caller to let go of, with
/// `NAMING` already empty and not borrowed.
fn take_name_field() -> Option<NameField> {
    NAMING.with(|n| n.borrow_mut().take())
}

/// The field said Return (1) or Escape / lost the keyboard (0). Posted, so
/// that the field is not destroyed inside its own procedure.
const WM_ROOM_NAME: u32 = WM_APP + 64;

/// `EM_SETLIMITTEXT`, which the `windows` crate keeps with the common
/// controls rather than with the messages.
const EM_SETLIMITTEXT: u32 = 0x00C5;

/// What to tell the person for the core's name of why something was not
/// done.
fn refusal_words(name: &str) -> String {
    list::fill(&tr(act::Refusal::parse(name).message()), name)
}

fn panel_origin(g: &Geometry) -> Px {
    Px { scale: g.scale, ox: (g.room.panel.x * g.scale).round() as i32, oy: (g.room.panel.y * g.scale).round() as i32 }
}

/// "New group" was pressed: put the field where the header was and give it
/// the keyboard.
fn begin_naming(hwnd: HWND) {
    if let Some(edit) = name_edit() {
        unsafe {
            let _ = SetFocus(Some(HWND(edit as *mut c_void)));
        }
        return;
    }
    let g = geometry(hwnd);
    // With no list there is no header to put it in.
    let header = source::with(|data| match data {
        Data::Ready(r) => Some(list_layout(hwnd, &r.list, g.room.panel.h).header),
        Data::NotYet => None,
        Data::Unreadable(_) => None,
    });
    let Some(header) = header else { return };
    let at = panel_origin(&g).rect(scene::name_field(header).1);
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    unsafe {
        let hinst: HINSTANCE = windows::Win32::System::LibraryLoader::GetModuleHandleW(None).map(Into::into).unwrap_or_default();
        let made = CreateWindowExW(
            WINDOW_EX_STYLE(0),
            w!("EDIT"),
            PCWSTR::null(),
            WS_CHILD | WS_VISIBLE | WINDOW_STYLE(ES_AUTOHSCROLL as u32),
            at.left,
            at.top,
            (at.right - at.left).max(1),
            (at.bottom - at.top).max(1),
            Some(hwnd),
            None,
            Some(hinst),
            None,
        );
        let edit = match made {
            Ok(h) => h,
            Err(e) => {
                wlogf!(frame, "[control-room] new group: the name field could not be made: {e:?}");
                return;
            }
        };
        let dpi = (g.scale * 96.0).round() as i32;
        let font = crate::uifont::make(dpi, look::font::BODY.round() as i32, look::font::WEIGHT_BODY.round() as i32, crate::uifont::mono_face());
        SendMessageW(edit, WM_SETFONT, Some(WPARAM(font.0 as usize)), Some(LPARAM(1)));
        // A group's name is 48 at most; a little more can be typed, so that
        // the core is the one to say it is too long.
        SendMessageW(edit, EM_SETLIMITTEXT, Some(WPARAM(64)), Some(LPARAM(0)));
        let brush = CreateSolidBrush(rgb(scene::panel_color(look::theme(dark(hwnd)))));
        // The control's own procedure is on record before ours is put in
        // front of it: ours passes on to it from its first message.
        let old_proc = GetWindowLongPtrW(edit, GWLP_WNDPROC);
        NAMING.with(|n| {
            *n.borrow_mut() = Some(NameField { edit: edit.0 as isize, font: font.0 as isize, brush: brush.0 as isize, old_proc, refusal: None })
        });
        let proc_: unsafe extern "system" fn(HWND, u32, WPARAM, LPARAM) -> LRESULT = name_proc;
        SetWindowLongPtrW(edit, GWLP_WNDPROC, proc_ as usize as isize);
        let _ = SetFocus(Some(edit));
        let _ = InvalidateRect(Some(hwnd), None, false);
    }
    wlogf!(frame, "[control-room] new group: naming");
}

/// Take the field away. `focus` hands the keyboard back to the panel.
fn end_naming(hwnd: HWND, focus: bool) {
    let Some(field) = take_name_field() else { return };
    unsafe {
        if focus {
            let _ = SetFocus(Some(hwnd));
        }
        let _ = DestroyWindow(HWND(field.edit as *mut c_void));
        let _ = DeleteObject(HFONT(field.font as *mut c_void).into());
        let _ = DeleteObject(HBRUSH(field.brush as *mut c_void).into());
        let _ = InvalidateRect(Some(hwnd), None, false);
    }
}

/// Return in the field: make the group. A name the core refuses is said
/// under the field, which stays.
fn submit_name(hwnd: HWND) {
    // Copied out in a statement of its own: nothing of `NAMING` is held
    // past this line, and what follows sends messages.
    let edit = name_edit();
    let Some(edit) = edit else { return };
    let mut buf = [0u16; 128];
    let n = unsafe { GetWindowTextW(HWND(edit as *mut c_void), &mut buf) }.max(0) as usize;
    let name = String::from_utf16_lossy(&buf[..n.min(buf.len())]);
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    let Some(request) = act::encode(&act::Act::NewGroup { name: &name }) else { return };
    match source::act(&request) {
        Ok(()) => {
            let made = rules::made_group_name(&name).to_string();
            AWAITED.with(|a| *a.borrow_mut() = Some(made.clone()));
            wlogf!(frame, "[control-room] new group {:?} made; selected when the core lists it", made);
            end_naming(hwnd, true);
            select_made(hwnd);
        }
        Err(why) => {
            wlogf!(frame, "[control-room] new group {:?} refused: {}", name, why);
            NAMING.with(|n| {
                if let Some(f) = n.borrow_mut().as_mut() {
                    f.refusal = Some(refusal_words(&why));
                }
            });
            unsafe {
                let _ = InvalidateRect(Some(hwnd), None, false);
            }
        }
    }
}

/// Select the group the person just made, once the core lists it.
fn select_made(hwnd: HWND) {
    let awaited = AWAITED.with(|a| a.borrow().clone());
    let listed = source::with(|data| match data {
        Data::Ready(r) => rules::made_group_to_select(awaited.as_deref(), &r.list).map(str::to_string),
        Data::NotYet => None,
        Data::Unreadable(_) => None,
    });
    if let Some(group) = listed {
        AWAITED.with(|a| *a.borrow_mut() = None);
        select(hwnd, Some(group));
    }
}

unsafe extern "system" fn name_proc(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    let old = NAMING.with(|n| n.borrow().as_ref().map(|f| f.old_proc));
    let parent = unsafe { GetParent(hwnd) }.unwrap_or_default();
    unsafe {
        match msg {
            WM_KEYDOWN if wp.0 as u16 == VK_RETURN.0 => {
                let _ = PostMessageW(Some(parent), WM_ROOM_NAME, WPARAM(1), LPARAM(0));
                return LRESULT(0);
            }
            WM_KEYDOWN if wp.0 as u16 == VK_ESCAPE.0 => {
                let _ = PostMessageW(Some(parent), WM_ROOM_NAME, WPARAM(0), LPARAM(0));
                return LRESULT(0);
            }
            // Otherwise the edit control beeps on Return and Escape.
            WM_CHAR if wp.0 == 0x0D || wp.0 == 0x1B => return LRESULT(0),
            // Clicking anywhere else, or the tab going behind, gives up.
            WM_KILLFOCUS => {
                let _ = PostMessageW(Some(parent), WM_ROOM_NAME, WPARAM(0), LPARAM(1));
            }
            _ => {}
        }
        let r = match old {
            Some(old) => CallWindowProcW(std::mem::transmute::<isize, WNDPROC>(old), hwnd, msg, wp, lp),
            None => DefWindowProcW(hwnd, msg, wp, lp),
        };
        // The empty field says what goes in it, as macOS's does (task 1758):
        // painted over the control's own drawing, not `EM_SETCUEBANNER`,
        // which did not show on the test machine's English session (#896).
        if msg == WM_PAINT && GetWindowTextLengthW(hwnd) == 0 {
            paint_name_placeholder(hwnd, parent);
        }
        // Crossing between empty and not: the whole field again, so the
        // placeholder is not left under the first character.
        if (msg == WM_CHAR || msg == WM_PASTE || msg == WM_KEYDOWN) && GetWindowTextLengthW(hwnd) <= 1 {
            let _ = InvalidateRect(Some(hwnd), None, true);
        }
        r
    }
}

/// «Group name», in the panel's secondary text, where typing begins.
fn paint_name_placeholder(edit: HWND, panel: HWND) {
    let font = NAMING.with(|n| n.borrow().as_ref().map(|f| f.font));
    let Some(font) = font else { return };
    unsafe {
        let mut rc = RECT::default();
        SendMessageW(edit, windows::Win32::UI::Controls::EM_GETRECT, None, Some(LPARAM(&mut rc as *mut RECT as isize)));
        let dc = GetDC(Some(edit));
        if dc.is_invalid() {
            return;
        }
        SetBkMode(dc, TRANSPARENT);
        let colour = look::theme(dark(panel)).text_secondary;
        draw_text(dc, HFONT(font as *mut c_void), colour, &tr(scene::msg::GROUP_NAME), rc, DT_LEFT | DT_SINGLELINE | DT_NOPREFIX);
        ReleaseDC(Some(edit), dc);
    }
}

/// What the person picked for `group`; nothing when their picks are about
/// another group.
fn picks_for(group: Option<&str>) -> StartPicks {
    PICKS.with(|p| {
        let p = p.borrow();
        if group.is_some() && p.group.as_deref() == group {
            p.clone()
        } else {
            StartPicks::default()
        }
    })
}

fn pick(group: &str, change: impl FnOnce(&mut StartPicks)) {
    PICKS.with(|p| {
        let mut p = p.borrow_mut();
        if p.group.as_deref() != Some(group) {
            *p = StartPicks { group: Some(group.to_string()), ..Default::default() };
        }
        change(&mut p);
    });
}

/// What starting a supervisor offers for the selected group just now.
fn start_scene(g: &Geometry, theme: &Theme) -> scene::Start {
    let detail = detail();
    let selected = selection();
    let picks = picks_for(selected.as_deref());
    let home = std::env::var("USERPROFILE").unwrap_or_default();
    source::with(|data| {
        let ready = match data {
            Data::Ready(r) => r,
            Data::NotYet => return scene::Start::default(),
            Data::Unreadable(_) => return scene::Start::default(),
        };
        let row = selected.as_deref().and_then(|id| ready.list.row(id));
        let view = scene::StartView {
            roles: &ready.list.supervisor_roles,
            choose_role: ready.list.choose_supervisor_role,
            role: picks.role.as_deref(),
            cwd: picks.cwd.as_deref(),
            session: picks.session,
            cli: picks.cli.as_deref(),
            refusal: picks.refusal.as_deref(),
            home: &home,
        };
        // As wide as the terminal would be when the side has pages and no
        // supervisor is shown here (`rightpage::start_width`).
        let start = scene::build_start(&detail, row, rightpage::start_width(g.room.right.w, &detail, row), theme, &view, &|s| tr(s));
        // Under the strip of pages with the sentence over it, and gone on
        // another page (task 2015, Q6): what is pressed moves with it.
        let page = row.map_or(Page::Supervisor, |r| page_of(&r.id));
        rightpage::place_start(start, &detail, row, page)
    })
}

/// The role's line was pressed: a menu of the roles the core lists.
fn choose_role(hwnd: HWND, group: &str) {
    let roles: Vec<(String, String)> = source::with(|data| match data {
        Data::Ready(r) => r.list.supervisor_roles.iter().map(|role| (role.key.clone(), scene::role_name(role, &|s| tr(s)))).collect(),
        Data::NotYet => Vec::new(),
        Data::Unreadable(_) => Vec::new(),
    });
    if roles.is_empty() {
        return;
    }
    let chosen = unsafe {
        let Ok(menu) = CreatePopupMenu() else { return };
        for (i, (_, name)) in roles.iter().enumerate() {
            let wide: Vec<u16> = name.encode_utf16().chain(std::iter::once(0)).collect();
            let _ = AppendMenuW(menu, MF_STRING, i + 1, PCWSTR(wide.as_ptr()));
        }
        let mut at = POINT::default();
        let _ = GetCursorPos(&mut at);
        let picked = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON, at.x, at.y, None, hwnd, None);
        let _ = DestroyMenu(menu);
        picked.0 as usize
    };
    if let Some((key, _)) = chosen.checked_sub(1).and_then(|i| roles.get(i)) {
        pick(group, |p| p.role = Some(key.clone()));
        unsafe {
            let _ = InvalidateRect(Some(hwnd), None, false);
        }
    }
}

/// The directory's line was pressed: the system's folder picker, opened
/// where the supervisor would start now.
fn choose_directory(hwnd: HWND, group: &str) {
    let from = picks_for(Some(group)).cwd.or_else(|| {
        source::with(|data| match data {
            Data::Ready(r) => r.list.row(group).and_then(|row| row.start.as_ref()).map(|s| s.cwd.clone()),
            Data::NotYet => None,
            Data::Unreadable(_) => None,
        })
    });
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    if let Some(dir) = crate::general_ui::pick_folder(frame, from.as_deref().unwrap_or("")) {
        pick(group, |p| p.cwd = Some(dir));
        unsafe {
            let _ = InvalidateRect(Some(hwnd), None, false);
        }
    }
}

/// "Start Supervisor" was pressed. What becomes of it arrives in the next
/// snapshot; a refusal is kept to be said under the button.
fn start_supervisor(hwnd: HWND, group: &str) {
    let picks = picks_for(Some(group));
    // Which CLI is the one on screen; which session is said only while
    // "Go on" can be picked (`scene::session_for`) -- both from the same
    // reading the right side was drawn from (#1678).
    let choice = source::with(|data| match data {
        Data::Ready(r) => r
            .list
            .row(group)
            .and_then(|row| row.start.as_ref())
            .map(|s| scene::cli_choice(s, &r.list.supervisor_roles, picks.role.as_deref(), picks.cli.as_deref())),
        Data::NotYet => None,
        Data::Unreadable(_) => None,
    });
    let Some(choice) = choice else { return start_supervisor_as(hwnd, group, None, None) };
    start_supervisor_as(hwnd, group, choice.picked.as_deref(), scene::session_for(&choice, picks.session));
}

/// Start the group's supervisor on `session`, in the role and directory
/// picked for it (or the core's): the start button's, and the row menu's
/// two starts, which say the session themselves (task 1661).
fn start_supervisor_as(hwnd: HWND, group: &str, cli: Option<&str>, session: Option<act::Session>) {
    let picks = picks_for(Some(group));
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    let Some(request) = act::encode(&act::Act::StartSupervisor { group, role: picks.role.as_deref(), cwd: picks.cwd.as_deref(), cli, session }) else { return };
    match source::act(&request) {
        Ok(()) => {
            wlogf!(frame, "[control-room] start supervisor for {:?} (role {:?}, cli {:?}, in {:?}, session {:?}) taken", group, picks.role, cli, picks.cwd, session.map(|s| s.name()));
            pick(group, |p| p.refusal = None);
        }
        Err(why) => {
            wlogf!(frame, "[control-room] start supervisor for {:?} refused: {}", group, why);
            let words = refusal_words(&why);
            pick(group, |p| p.refusal = Some(words));
        }
    }
    unsafe {
        let _ = InvalidateRect(Some(hwnd), None, false);
    }
}

// ------------------------------------------------------- the menu on a row
//
// What it holds is `rowmenu` (the same rule as the macOS host's, compared by
// `tools/control-room-hosts-agree.py`); here is the system's menu, and what
// each item does. **Not all of it can be done yet**: pinning, muting,
// archiving, deleting, renaming, the group's note, the project, and the two
// sentences to the supervisor are the later parts of task 1661 (each needs
// a dialog, a field or a panel); until each is there it is in the menu
// greyed, in its place.

/// The items this host can do today.
fn row_item_works(id: &str) -> bool {
    matches!(
        id,
        "jump_to_supervisor"
            | "close_supervisor"
            | "take_over"
            | "start_resume"
            | "start_new"
            | "start"
            | "reveal"
            | "copy_supervisor_id"
            | "pin"
            | "unpin"
            | "mute_hour"
            | "mute_tomorrow"
            | "mute_forever"
            | "unmute"
            | "archive"
            | "delete"
            | "edit_note"
            | "report_progress"
            | "close_idle_workers"
            | "tidy_workers"
            | "rename"
    )
}

/// The menu on the row under client point `x, y`, if there is one: at the
/// pointer, for that row -- whichever is selected.
fn row_menu(hwnd: HWND, x: i32, y: i32) {
    let g = geometry(hwnd);
    let (px, py) = (x as f64 / g.scale - g.room.panel.x, y as f64 / g.scale - g.room.panel.y);
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    // An archived group's row: its own three items (task 1661).
    let put_away = source::with(|data| match data {
        Data::Ready(r) => list_layout(hwnd, &r.list, g.room.panel.h).archived_at(px, py).and_then(|n| r.list.archived.iter().find(|a| a.name == n).cloned()),
        Data::NotYet => None,
        Data::Unreadable(_) => None,
    });
    if let Some(a) = put_away {
        archived_menu(hwnd, x, y, &a);
        return;
    }
    // The row, and the state its menu is made from.
    let found = source::with(|data| match data {
        Data::Ready(r) => {
            let id = list_layout(hwnd, &r.list, g.room.panel.h).row_at(px, py)?.to_string();
            let row = r.list.row(&id)?;
            if row.alone.is_some() {
                // A terminal in no group: there is no group to act on.
                return Some((id, None));
            }
            // The CLIs a new session can be started in (#1678): the core's
            // role's, whose plugins are on; and the one the last
            // supervisor used, which "going on" uses and the submenu marks.
            let start = row.start.as_ref();
            let role = start.and_then(|s| s.role.as_deref()).and_then(|k| r.list.supervisor_roles.iter().find(|x| x.key == k));
            let clis: Vec<(String, String)> = role
                .map(|x| x.clis.iter().map(|c| (c.key.clone(), scene::cli_name(Some(&c.key), c.label.as_deref()).unwrap_or_default())).collect())
                .unwrap_or_default();
            let last = start.and_then(|s| s.last.as_ref());
            let last_cli = last.and_then(|l| l.last_cli.clone());
            let last_label = last.and_then(|l| scene::cli_name(l.last_cli.as_deref(), l.last_cli_label.as_deref()));
            let state = polter_control_room::rowmenu::State {
                // An archived group has no row here; its menu is the
                // archived section's.
                archived: false,
                pinned: row.pinned,
                muted: row.muted.is_some(),
                sup: polter_control_room::rowmenu::sup_of(row),
                resumable: scene::offers_session(start),
                clis: if clis.len() > 1 { 2 } else { 1 },
            };
            Some((id, Some((state, row.muted, clis, last_cli, last_label, row.clone()))))
        }
        Data::NotYet => None,
        Data::Unreadable(_) => None,
    });
    let Some((group, state)) = found else { return };
    let Some((state, muted, clis, last_cli, last_label, row)) = state else {
        wlogf!(frame, "[control-room] row menu: {:?} is a terminal in no group; no menu", group);
        return;
    };
    let entries = polter_control_room::rowmenu::entries(state);
    // "Project ›" is the group's tie's to say (task 1714): its lines are
    // `project_link_ui`'s, built from `project_link::menu`.
    let project_lines = crate::project_link_ui::submenu(&row);
    // The right-hand column: when a mute would end, and when the one in
    // force does, by this machine's clock.
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64);
    let offset = crate::projects_ui::local_offset() * 1000;
    let when = |id: &str| -> Option<String> {
        let until = match id {
            "unmute" => muted.and_then(|m| m.until_ms)?,
            "mute_hour" | "mute_tomorrow" => act::mute_until(id, now, offset)??,
            _ => return None,
        };
        let (words, at) = polter_control_room::rowmenu::when(until, now, offset);
        Some(list::fill(&tr(words), &at))
    };
    // What each id the menu hands back means: an index into this, plus one.
    let mut ids: Vec<String> = Vec::new();
    let cli_keys: Vec<String> = clis.iter().map(|(k, _)| k.clone()).collect();
    let chosen = unsafe {
        let Ok(menu) = CreatePopupMenu() else { return };
        let label = |id: &str| -> Vec<u16> {
            // An item of the submenu of CLIs is the CLI's name.
            let cli = polter_control_room::rowmenu::cli_of(id).and_then(|c| clis.iter().find(|(k, _)| k == c));
            let mut words = match cli {
                Some((_, name)) => name.clone(),
                None => polter_control_room::rowmenu::label(id).map(tr).unwrap_or_else(|| id.to_string()),
            };
            // The right-hand column: "going on" says which CLI it goes on
            // in, and asks nothing (02A).
            let right = match id {
                "start_resume" => last_label.clone(),
                _ => when(id),
            };
            if let Some(at) = right {
                words = format!("{words}\t{at}");
            }
            words.encode_utf16().chain(std::iter::once(0)).collect()
        };
        for entry in &entries {
            match *entry {
                polter_control_room::rowmenu::Entry::Separator => {
                    let _ = AppendMenuW(menu, MF_SEPARATOR, 0, PCWSTR::null());
                }
                polter_control_room::rowmenu::Entry::Item { id: "start_new", submenu: true } => {
                    let Ok(sub) = CreatePopupMenu() else { continue };
                    for (child, last) in polter_control_room::rowmenu::cli_submenu(&cli_keys, last_cli.as_deref()) {
                        let mut words: Vec<u16> = label(&child);
                        if last {
                            words.pop();
                            words.extend(format!("\t{}", tr(polter_control_room::rowmenu::label("last_used").unwrap_or_default())).encode_utf16());
                            words.push(0);
                        }
                        ids.push(child);
                        let _ = AppendMenuW(sub, MF_STRING, ids.len(), PCWSTR(words.as_ptr()));
                    }
                    let _ = AppendMenuW(menu, MF_POPUP | MF_STRING, sub.0 as usize, PCWSTR(label("start_new").as_ptr()));
                }
                polter_control_room::rowmenu::Entry::Item { id: "project", submenu: true } => {
                    let Ok(sub) = CreatePopupMenu() else { continue };
                    let wide = |s: &str| -> Vec<u16> { s.encode_utf16().chain(std::iter::once(0)).collect() };
                    for line in &project_lines {
                        if line.sub.is_empty() {
                            ids.push(line.id.clone());
                            // A line that says why is there to be read, not
                            // pressed: greyed and disabled.
                            let flags = if line.enabled { MF_STRING } else { MF_STRING | MF_GRAYED | MF_DISABLED };
                            let _ = AppendMenuW(sub, flags, ids.len(), PCWSTR(wide(&line.label).as_ptr()));
                            continue;
                        }
                        let Ok(inner) = CreatePopupMenu() else { continue };
                        for choice in &line.sub {
                            ids.push(choice.id.clone());
                            let flags = if choice.enabled { MF_STRING } else { MF_STRING | MF_GRAYED };
                            let _ = AppendMenuW(inner, flags, ids.len(), PCWSTR(wide(&choice.label).as_ptr()));
                        }
                        let _ = AppendMenuW(sub, MF_POPUP | MF_STRING, inner.0 as usize, PCWSTR(wide(&line.label).as_ptr()));
                    }
                    let _ = AppendMenuW(menu, MF_POPUP | MF_STRING, sub.0 as usize, PCWSTR(label("project").as_ptr()));
                }
                polter_control_room::rowmenu::Entry::Item { id, submenu: true } => {
                    let Ok(sub) = CreatePopupMenu() else { continue };
                    for &child in polter_control_room::rowmenu::submenu(id) {
                        ids.push(child.to_string());
                        let flags = if row_item_works(child) { MF_STRING } else { MF_STRING | MF_GRAYED };
                        let _ = AppendMenuW(sub, flags, ids.len(), PCWSTR(label(child).as_ptr()));
                    }
                    let flags = if polter_control_room::rowmenu::submenu(id).iter().any(|c| row_item_works(c)) {
                        MF_POPUP | MF_STRING
                    } else {
                        MF_POPUP | MF_STRING | MF_GRAYED
                    };
                    let _ = AppendMenuW(menu, flags, sub.0 as usize, PCWSTR(label(id).as_ptr()));
                }
                polter_control_room::rowmenu::Entry::Item { id, submenu: false } => {
                    ids.push(id.to_string());
                    let flags = if row_item_works(id) { MF_STRING } else { MF_STRING | MF_GRAYED };
                    let _ = AppendMenuW(menu, flags, ids.len(), PCWSTR(label(id).as_ptr()));
                }
            }
        }
        let mut at = POINT { x, y };
        let _ = ClientToScreen(hwnd, &mut at);
        let picked = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON, at.x, at.y, None, hwnd, None);
        // Destroys the submenus with it.
        let _ = DestroyMenu(menu);
        picked.0 as usize
    };
    let Some(id) = chosen.checked_sub(1).and_then(|i| ids.get(i)) else {
        wlogf!(frame, "[control-room] row menu on {:?}: dismissed", group);
        return;
    };
    wlogf!(frame, "[control-room] row menu on {:?}: {}", group, id);
    if crate::project_link_ui::owns(id) {
        crate::project_link_ui::pick(hwnd, &row, id);
        return;
    }
    // The supervisor's id as the menu caught it (task 2889), rather than
    // looked up again here: that is what is held to what the core says now.
    if id == "close_supervisor" {
        close_supervisor(hwnd, &group, row.steward.as_deref());
        return;
    }
    row_item(hwnd, &group, id);
}

/// What a row menu's item does, for group `group`.
fn row_item(hwnd: HWND, group: &str, id: &str) {
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    let row = source::with(|data| match data {
        Data::Ready(r) => r.list.row(group).cloned(),
        Data::NotYet => None,
        Data::Unreadable(_) => None,
    });
    let Some(row) = row else {
        wlogf!(frame, "[control-room] row menu: {:?} is no longer listed; {} not done", group, id);
        return;
    };
    match id {
        "jump_to_supervisor" => match row.steward.as_deref() {
            Some(key) => {
                let went = crate::tabs::go_to_terminal(key);
                wlogf!(frame, "[control-room] go to supervisor {} of {:?} -> {}", key, group, went);
            }
            None => wlogf!(frame, "[control-room] go to supervisor: {:?} has none", group),
        },
        // The same question and the same act as the button on the frame's
        // title (task 1635).
        "take_over" => match row.title.as_ref().and_then(|t| t.take_over.as_ref()).and_then(|t| t.confirm.as_ref()) {
            Some(confirm) => {
                let question = polter_control_room::snapshot::fill(&tr(&confirm.template), &confirm.args);
                take_over(hwnd, group, &question);
            }
            None => wlogf!(frame, "[control-room] take-over: {:?} no longer offers one", group),
        },
        // "Going on" and a lone "new session" leave the CLI to the core
        // (`supervisor.cli`, the last supervisor's where it can be); an
        // item of the submenu of CLIs names its own (#1678).
        "start_resume" => start_supervisor_as(hwnd, group, None, Some(act::Session::Last)),
        "start_new" => start_supervisor_as(hwnd, group, None, Some(act::Session::New)),
        "start" => start_supervisor_as(hwnd, group, None, None),
        _ if polter_control_room::rowmenu::cli_of(id).is_some() => {
            start_supervisor_as(hwnd, group, polter_control_room::rowmenu::cli_of(id), Some(act::Session::New))
        }
        // The group's record, where the core keeps it (task 1659's
        // `record_dir`).
        "reveal" => match row.record_dir.clone().filter(|d| !d.is_empty()) {
            Some(dir) => {
                if !crate::shellopen::detached(Some(frame), "[control-room] show group folder", dir) {
                    wlogf!(frame, "[control-room] show in Explorer for {:?}: Explorer could not be started", group);
                }
            }
            None => wlogf!(frame, "[control-room] show in Explorer: the core names no directory for {:?}", group),
        },
        "copy_supervisor_id" => match row.steward.as_deref() {
            Some(key) => {
                let copied = crate::tabs::copy_to_clipboard(key);
                wlogf!(frame, "[control-room] copy supervisor id of {:?}: {:?}", group, copied);
            }
            None => wlogf!(frame, "[control-room] copy supervisor id: {:?} has none", group),
        },
        "pin" => row_act(hwnd, group, &act::Act::Pin { group }),
        "unpin" => row_act(hwnd, group, &act::Act::Unpin { group }),
        "unmute" => row_act(hwnd, group, &act::Act::Unmute { group }),
        "mute_hour" | "mute_tomorrow" | "mute_forever" => {
            let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64);
            if let Some(until_ms) = act::mute_until(id, now, crate::projects_ui::local_offset() * 1000) {
                row_act(hwnd, group, &act::Act::Mute { group, until_ms });
            }
        }
        // Asked first, in the one question box this host has
        // (`projects_ui::ask_with_default`): archiving says yes on Return,
        // deleting says no (`confirm`).
        "archive" => {
            let q = polter_control_room::confirm::archive(&row, &|s| tr(s));
            if ask(frame, &q) {
                row_act(hwnd, group, &act::Act::Archive { group });
            }
        }
        "delete" => delete_group(hwnd, group, row.delete_cost, row.project_name.as_deref()),
        "edit_note" => open_note(hwnd, group, &row.brief),
        "report_progress" => ask_supervisor(hwnd, group, act::Ask::Report),
        "close_idle_workers" => ask_supervisor(hwnd, group, act::Ask::CloseIdle),
        "tidy_workers" => ask_supervisor(hwnd, group, act::Ask::TidyWorkers),
        "rename" => begin_rename(hwnd, group),
        _ => wlogf!(frame, "[control-room] row menu: {} is not done on this host yet (task 1661)", id),
    }
}

/// Ask `q`; whether its first button was pressed.
fn ask(frame: HWND, q: &polter_control_room::confirm::Question) -> bool {
    crate::projects_ui::ask_with_default(frame, "[control-room]", &q.main, &q.body, &q.buttons, q.default, q.warning) == Some(0)
}

/// "Close Supervisor…" (task 2889): the terminal the group's supervisor is
/// in, and the panes it opened and still answers for (task 3491) -- not the
/// tab around them, not a terminal somebody else opened, and not the
/// control room's own tab when the supervisor is shown there.
///
/// `target` is the id the menu caught. The group and that id are asked of
/// the core again before the question and again after it, so a supervisor
/// that ended or was replaced while the box was up is not closed in a later
/// one's place. The panes are read before the question is asked, and the
/// question names how many there are, so a worker opened while the box is
/// up is not closed without having been named in it. Nothing goes through
/// `tabs::close_pane_asking`: its loan rule would close the control room's
/// tab instead of the pane.
fn close_supervisor(hwnd: HWND, group: &str, target: Option<&str>) {
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    let Some(target) = target else {
        wlogf!(frame, "[control-room] close supervisor: {:?} has none", group);
        return;
    };
    let steward = |group: &str| {
        source::with(|data| match data {
            Data::Ready(r) => r.list.row(group).and_then(|row| row.steward.clone()),
            Data::NotYet => None,
            Data::Unreadable(_) => None,
        })
    };
    if steward(group).as_deref() != Some(target) {
        wlogf!(frame, "[control-room] close supervisor of {:?}: it is not {} any more; nothing closed", group, target);
        return;
    }
    // What the core says closes with it, as the row the menu caught says
    // it. One that is somehow the supervisor itself is not listed twice.
    let also_closes: Vec<String> = match source::with(|data| match data {
        Data::Ready(r) => r.list.row(group).map(|row| row.also_closes.clone()),
        Data::NotYet | Data::Unreadable(_) => None,
    }) {
        Some(ids) => ids.into_iter().filter(|id| id != target).collect(),
        None => Vec::new(),
    };
    let q = polter_control_room::confirm::close_supervisor(group, also_closes.len(), &|s| tr(s));
    if !ask(frame, &q) {
        wlogf!(frame, "[control-room] close supervisor of {:?}: not confirmed", group);
        return;
    }
    if steward(group).as_deref() != Some(target) {
        wlogf!(frame, "[control-room] close supervisor of {:?}: changed while asked; nothing closed", group);
        return;
    }
    match crate::tabs::place_of_terminal(target) {
        Some((home, pane)) => {
            crate::tabs::post_op(home, crate::tabs::Op::ClosePane(pane), "close supervisor");
            wlogf!(frame, "[control-room] close supervisor of {:?}: closing {} (pane {})", group, target, pane);
        }
        None => {
            wlogf!(frame, "[control-room] close supervisor of {:?}: {} is in no window here; nothing closed", group, target);
            return;
        }
    }
    // **Asked again before closing any of them** (task 3491): what the
    // question named is intersected with the core's fresh list, so a pane
    // handed over, held, shielded or gone while the box was up is left
    // where it is. A pane that went is nothing to do.
    let current: Vec<String> = match source::with(|data| match data {
        Data::Ready(r) => r.list.row(group).map(|row| row.also_closes.clone()),
        Data::NotYet | Data::Unreadable(_) => None,
    }) {
        Some(ids) => ids,
        None => Vec::new(),
    };
    let still = polter_control_room::list::still_closing(&also_closes, &current);
    for id in &still {
        match crate::tabs::place_of_terminal(id) {
            Some((home, pane)) => {
                crate::tabs::post_op(home, crate::tabs::Op::ClosePane(pane), "close supervisor: a pane it opened");
                wlogf!(frame, "[control-room] close supervisor of {:?}: closing its pane {} (pane {})", group, id, pane);
            }
            None => wlogf!(frame, "[control-room] close supervisor of {:?}: its pane {} is gone; nothing to close", group, id),
        }
    }
}

/// "Delete Group…": asked with what the core says it would take, and sent
/// with those numbers. If they are not what it would take by then (`Stale`:
/// somebody joined, a task was opened), nothing was deleted, and the
/// person is asked again with the numbers as they are now -- once.
fn delete_group(hwnd: HWND, group: &str, cost: Option<polter_control_room::snapshot::DeleteCost>, project: Option<&str>) {
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    let mut cost = cost.unwrap_or(polter_control_room::snapshot::DeleteCost { members: 0, open_tasks: 0 });
    for _ in 0..2 {
        let q = polter_control_room::confirm::delete(group, cost, project, &|s| tr(s));
        if !ask(frame, &q) {
            wlogf!(frame, "[control-room] delete {:?}: not confirmed", group);
            return;
        }
        let what = act::Act::DeleteGroup { group, members: cost.members, open_tasks: cost.open_tasks };
        let Some(request) = act::encode(&what) else { return };
        match source::act(&request) {
            Ok(()) => {
                wlogf!(frame, "[control-room] {} taken", request);
                let _ = unsafe { InvalidateRect(Some(hwnd), None, false) };
                return;
            }
            Err(why) if act::Refusal::parse(&why) == act::Refusal::Stale => {
                wlogf!(frame, "[control-room] {} refused: Stale; asking again", request);
                let now = source::with(|data| match data {
                    Data::Ready(r) => r.list.row(group).map(|row| row.delete_cost),
                    Data::NotYet => None,
                    Data::Unreadable(_) => None,
                });
                match now {
                    Some(c) => cost = c.unwrap_or(cost),
                    None => return,
                }
            }
            Err(why) => {
                wlogf!(frame, "[control-room] {} refused: {}", request, why);
                // Off the list but not all of it off the disk: said, since
                // the dialog said it would all go (task 1659's DeleteFailed).
                if act::Refusal::parse(&why) == act::Refusal::DeleteFailed {
                    let _ = crate::projects_ui::ask_with_default(frame, "[control-room]", &refusal_words(&why), "", &[tr("OK")], 0, true);
                }
                return;
            }
        }
    }
}

// ------------------------------------------------- the group's brief, at the right
//
// "Edit Group Note…" on a row's menu (task 1661, design v21 `04-B`): a panel
// at the right of the room, the supervisor's side narrower for it
// (`Room::with_note`, which `tabs::layout` asks too, so that the terminal
// shown there moves out of its way). What it says and where its box is is
// `scene::build_note`; the box and the two buttons are the system's, the
// buttons drawn as the settings window's (`project_picker::draw_button`).
// One brief at a time. "Save" sends it; the other button -- "Close" while
// nothing is changed, "Discard Changes" once something is -- and Escape in
// the box close it without.

const ID_NOTE_FIELD: u16 = 0x7101;
const ID_NOTE_SAVE: u16 = 0x7102;
const ID_NOTE_DISCARD: u16 = 0x7103;
/// Escape in the brief's box.
const WM_ROOM_NOTE: u32 = WM_APP + 67;

struct NoteEdit {
    group: String,
    /// The brief as the core had it when the panel opened.
    original: String,
    field: isize,
    save: isize,
    discard: isize,
    font: isize,
    brush: isize,
    old_proc: isize,
}

thread_local! {
    static NOTE: RefCell<Option<NoteEdit>> = const { RefCell::new(None) };
}
/// Whether a brief is open, for `tabs::layout` -- which asks from inside
/// its own lock, where `NOTE` is not to be borrowed. One control room per
/// process, so one bit.
static NOTE_OPEN: AtomicBool = AtomicBool::new(false);

/// Whether the brief's panel is open in the control room.
pub fn note_open() -> bool {
    NOTE_OPEN.load(Ordering::Acquire)
}

/// The open brief's group, its brief as it was, and its three controls --
/// copied out, so that nothing that talks to the controls does so with
/// `NOTE` borrowed (`note_proc` borrows it).
#[derive(Clone)]
struct NoteHandles {
    group: String,
    original: String,
    field: isize,
    save: isize,
    discard: isize,
    font: isize,
}

fn note_handles() -> Option<NoteHandles> {
    NOTE.with(|n| {
        n.borrow().as_ref().map(|f| NoteHandles {
            group: f.group.clone(),
            original: f.original.clone(),
            field: f.field,
            save: f.save,
            discard: f.discard,
            font: f.font,
        })
    })
}

fn note_text(field: isize) -> String {
    let h = HWND(field as *mut c_void);
    let n = unsafe { GetWindowTextLengthW(h) }.max(0) as usize;
    let mut buf = vec![0u16; n + 1];
    let got = unsafe { GetWindowTextW(h, &mut buf) }.max(0) as usize;
    // The box's lines end in CR LF; the brief's in LF.
    String::from_utf16_lossy(&buf[..got]).replace("\r\n", "\n")
}

/// What the panel draws now, and where its controls go; none when no
/// brief is open.
fn note_scene(hwnd: HWND, g: &Geometry, theme: &Theme) -> Option<scene::Note> {
    let r = g.room.note?;
    let h = note_handles()?;
    let text = note_text(h.field);
    let band = (polter_settings_shell::grid::BOTTOM as f64).min(r.h);
    let _ = hwnd;
    Some(scene::build_note(&h.group, layout::Rect { x: 0.0, y: 0.0, w: r.w, h: r.h }, theme, g.scale, text.chars().count(), text != h.original, band, &|s| tr(s)))
}

/// Put the box and the buttons where the scene says, in this window's
/// pixels; and the left button's words, which say whether anything would
/// be thrown away.
fn place_note(hwnd: HWND) {
    let g = geometry(hwnd);
    let theme = look::theme(dark(hwnd));
    let (Some(r), Some(note)) = (g.room.note, note_scene(hwnd, &g, theme)) else { return };
    let Some(NoteHandles { field, save, discard, original, .. }) = note_handles() else { return };
    let dirty = note_text(field) != original;
    let px = |v: f64| (v * g.scale).round() as i32;
    let (ox, oy) = (px(r.x), px(r.y));
    let inset = scene::NOTE_FIELD_INSET;
    let f = note.field;
    let grid = polter_settings_shell::grid::CONTROL_H as f64;
    let wide = polter_settings_shell::grid::ACTION_W[2] as f64;
    let gap = polter_settings_shell::grid::BUTTONS_GAP as f64;
    let b = note.buttons;
    let top = b.y + (b.h - grid) / 2.0;
    unsafe {
        let _ = MoveWindow(HWND(field as *mut c_void), ox + px(f.x + inset), oy + px(f.y + inset), px((f.w - 2.0 * inset).max(1.0)), px((f.h - 2.0 * inset).max(1.0)), true);
        let _ = MoveWindow(HWND(save as *mut c_void), ox + px(b.x + b.w - wide), oy + px(top), px(wide), px(grid), true);
        let _ = MoveWindow(HWND(discard as *mut c_void), ox + px(b.x + b.w - 2.0 * wide - gap), oy + px(top), px(wide), px(grid), true);
        let words: Vec<u16> = tr(if dirty { "Discard Changes" } else { "Close" }).encode_utf16().chain(std::iter::once(0)).collect();
        let _ = SetWindowTextW(HWND(discard as *mut c_void), PCWSTR(words.as_ptr()));
    }
}

fn open_note(hwnd: HWND, group: &str, brief: &str) {
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    if let Some(NoteHandles { group: was, field, original, .. }) = note_handles() {
        let dirty = note_text(field) != original;
        if was == group || dirty {
            // Its own again, or another's with changes not saved: the one
            // open stays, with the keyboard.
            wlogf!(frame, "[control-room] brief: {:?} stays open (asked for {:?}, changed={})", was, group, dirty);
            let _ = unsafe { SetFocus(Some(HWND(field as *mut c_void))) };
            return;
        }
        close_note(hwnd);
    }
    let g = geometry(hwnd);
    let dpi = (g.scale * 96.0).round() as i32;
    unsafe {
        let hinst: HINSTANCE = windows::Win32::System::LibraryLoader::GetModuleHandleW(None).map(Into::into).unwrap_or_default();
        let make = |class: PCWSTR, style: WINDOW_STYLE, id: u16| {
            CreateWindowExW(WINDOW_EX_STYLE(0), class, PCWSTR::null(), WS_CHILD | WS_VISIBLE | WS_TABSTOP | style, 0, 0, 1, 1, Some(hwnd), Some(HMENU(id as usize as *mut c_void)), Some(hinst), None)
        };
        let field = make(w!("EDIT"), WS_VSCROLL | WINDOW_STYLE((ES_MULTILINE | ES_AUTOVSCROLL | ES_WANTRETURN) as u32), ID_NOTE_FIELD);
        let save = make(w!("BUTTON"), WINDOW_STYLE(BS_DEFPUSHBUTTON as u32), ID_NOTE_SAVE);
        let discard = make(w!("BUTTON"), WINDOW_STYLE(BS_PUSHBUTTON as u32), ID_NOTE_DISCARD);
        let (Ok(field), Ok(save), Ok(discard)) = (field, save, discard) else {
            wlogf!(frame, "[control-room] brief: its box or buttons could not be made");
            return;
        };
        let font = crate::uifont::make(dpi, look::font::BODY.round() as i32, look::font::WEIGHT_BODY.round() as i32, crate::uifont::ui_face());
        for h in [field, save, discard] {
            SendMessageW(h, WM_SETFONT, Some(WPARAM(font.0 as usize)), Some(LPARAM(1)));
        }
        crate::theme::for_frame(frame).dress_scrollbars(field);
        let text: Vec<u16> = brief.replace('\n', "\r\n").encode_utf16().chain(std::iter::once(0)).collect();
        let _ = SetWindowTextW(field, PCWSTR(text.as_ptr()));
        let saving: Vec<u16> = tr("Save").encode_utf16().chain(std::iter::once(0)).collect();
        let _ = SetWindowTextW(save, PCWSTR(saving.as_ptr()));
        let brush = CreateSolidBrush(rgb(look::theme(dark(hwnd)).window_base));
        let old_proc = GetWindowLongPtrW(field, GWLP_WNDPROC);
        NOTE.with(|n| {
            *n.borrow_mut() = Some(NoteEdit {
                group: group.to_string(),
                original: brief.to_string(),
                field: field.0 as isize,
                save: save.0 as isize,
                discard: discard.0 as isize,
                font: font.0 as isize,
                brush: brush.0 as isize,
                old_proc,
            })
        });
        let proc_: unsafe extern "system" fn(HWND, u32, WPARAM, LPARAM) -> LRESULT = note_proc;
        SetWindowLongPtrW(field, GWLP_WNDPROC, proc_ as usize as isize);
        NOTE_OPEN.store(true, Ordering::Release);
        place_note(hwnd);
        // The terminal on the right moves out of the panel's way.
        crate::tabs::layout(frame);
        let _ = SetFocus(Some(field));
        let _ = InvalidateRect(Some(hwnd), None, false);
    }
    wlogf!(frame, "[control-room] brief of {:?}: open ({} characters)", group, brief.chars().count());
}

/// Close the brief's panel, keeping nothing that was not saved.
fn close_note(hwnd: HWND) {
    let Some(f) = NOTE.with(|n| n.borrow_mut().take()) else { return };
    NOTE_OPEN.store(false, Ordering::Release);
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    unsafe {
        let _ = SetFocus(Some(hwnd));
        for h in [f.field, f.save, f.discard] {
            let _ = DestroyWindow(HWND(h as *mut c_void));
        }
        let _ = DeleteObject(HFONT(f.font as *mut c_void).into());
        let _ = DeleteObject(HBRUSH(f.brush as *mut c_void).into());
        crate::tabs::layout(frame);
        let _ = InvalidateRect(Some(hwnd), None, false);
    }
    wlogf!(frame, "[control-room] brief of {:?}: closed", f.group);
}

/// "Save": the core keeps it, and the panel closes. Refused, it stays open
/// with what was typed, and says so in the log.
fn save_note(hwnd: HWND) {
    let Some(NoteHandles { group, field, .. }) = note_handles() else { return };
    let text = note_text(field);
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    let Some(request) = act::encode(&act::Act::SetBrief { group: &group, brief: &text }) else { return };
    match source::act(&request) {
        Ok(()) => {
            wlogf!(frame, "[control-room] brief of {:?}: saved ({} characters)", group, text.chars().count());
            close_note(hwnd);
        }
        Err(why) => wlogf!(frame, "[control-room] brief of {:?}: saving refused: {}", group, why),
    }
}

unsafe extern "system" fn note_proc(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    let old = NOTE.with(|n| n.borrow().as_ref().map(|f| f.old_proc));
    let parent = unsafe { GetParent(hwnd) }.unwrap_or_default();
    unsafe {
        match msg {
            // Escape is the left button's: close, keeping nothing unsaved.
            WM_KEYDOWN if wp.0 as u16 == VK_ESCAPE.0 => {
                let _ = PostMessageW(Some(parent), WM_ROOM_NOTE, WPARAM(0), LPARAM(0));
                return LRESULT(0);
            }
            WM_CHAR if wp.0 == 0x1B => return LRESULT(0),
            _ => {}
        }
        match old {
            Some(old) => CallWindowProcW(std::mem::transmute::<isize, WNDPROC>(old), hwnd, msg, wp, lp),
            None => DefWindowProcW(hwnd, msg, wp, lp),
        }
    }
}

// ------------------------------------------------- the line under a row
//
// Why a new name was refused, or that the supervisor was asked something
// (task 1661, design v21 `03` and `07`): one line under the row, which the
// layout makes room for (`layout::Extras::lines_under`). "Asked" folds
// away after `group_note::FEEDBACK_SECONDS`; a failure stays until the
// next ask, and a refusal until the name is put right or given up.

thread_local! {
    static UNDER: RefCell<Vec<(String, scene::UnderLine, Option<std::time::Instant>)>> = const { RefCell::new(Vec::new()) };
    /// The archived section is open. Folded each time the control room is
    /// made: the design has it "收起" by default.
    static ARCHIVED_OPEN: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

/// Put `line` under row `group`, in place of any it had; `fold` after so
/// long, or never.
fn say_under(hwnd: HWND, group: &str, line: Option<scene::UnderLine>, fold: Option<std::time::Duration>) {
    let until = fold.map(|d| std::time::Instant::now() + d);
    UNDER.with(|u| {
        let mut u = u.borrow_mut();
        u.retain(|(id, _, _)| id != group);
        if let Some(line) = line {
            u.push((group.to_string(), line, until));
        }
    });
    if until.is_some() {
        unsafe {
            SetTimer(Some(hwnd), TIMER_UNDER, 1000, None);
        }
    }
    let _ = unsafe { InvalidateRect(Some(hwnd), None, false) };
}

/// Fold away what is due; whether anything is still waiting to.
fn prune_under() -> bool {
    let now = std::time::Instant::now();
    UNDER.with(|u| {
        let mut u = u.borrow_mut();
        u.retain(|(_, _, until)| until.is_none_or(|t| t > now));
        u.iter().any(|(_, _, until)| until.is_some())
    })
}

/// "Ask the Supervisor for a Progress Report" / "… to Close Idle Workers":
/// the core types its sentence into the supervisor. Said under the row as
/// asked, never as done.
fn ask_supervisor(hwnd: HWND, group: &str, ask: act::Ask) {
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    let Some(request) = act::encode(&act::Act::AskSupervisor { group, ask }) else { return };
    match source::act(&request) {
        Ok(()) => {
            wlogf!(frame, "[control-room] {} taken", request);
            say_under(hwnd, group, Some(scene::UnderLine::Asked(ask)), Some(std::time::Duration::from_secs_f64(look::group_note::FEEDBACK_SECONDS)));
        }
        Err(why) => {
            wlogf!(frame, "[control-room] {} refused: {}", request, why);
            let (words, retried) = act::not_delivered(&why);
            say_under(hwnd, group, Some(scene::UnderLine::NotDelivered { why: tr(words), retried, ask, on: None }), None);
        }
    }
}

/// A new snapshot may say how an ask that is being tried again ended (task
/// 1671): the line under its row says it went in, and folds away, or says
/// why it was given up on. The ask's own reply could only say it would be
/// tried again.
fn follow_asks(hwnd: HWND) {
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    let waiting: Vec<(String, act::Ask, Option<u64>)> = UNDER.with(|u| {
        u.borrow()
            .iter()
            .filter_map(|(id, line, _)| match line {
                scene::UnderLine::NotDelivered { retried: true, ask, on, .. } => Some((id.clone(), *ask, *on)),
                _ => None,
            })
            .collect()
    });
    for (group, ask, on) in waiting {
        let said = source::with(|data| match data {
            Data::Ready(r) => r.list.rows().find(|row| row.id == group && row.alone.is_none()).and_then(|row| row.ask.clone()),
            Data::NotYet => None,
            Data::Unreadable(_) => None,
        });
        match act::follow_ask(on, said.as_ref()) {
            act::AskNow::Keep => {}
            act::AskNow::Wait(seq) => UNDER.with(|u| {
                for (id, line, _) in u.borrow_mut().iter_mut() {
                    if *id == group {
                        if let scene::UnderLine::NotDelivered { on, .. } = line {
                            *on = Some(seq);
                        }
                    }
                }
            }),
            act::AskNow::Delivered => {
                wlogf!(frame, "[control-room] ask in {:?} went in on a retry", group);
                say_under(hwnd, &group, Some(scene::UnderLine::Asked(ask)), Some(std::time::Duration::from_secs_f64(look::group_note::FEEDBACK_SECONDS)));
            }
            act::AskNow::GaveUp(code) => {
                wlogf!(frame, "[control-room] ask in {:?} given up on: {}", group, code);
                let (words, _) = act::not_delivered(&code);
                say_under(hwnd, &group, Some(scene::UnderLine::NotDelivered { why: tr(words), retried: false, ask, on }), None);
            }
        }
    }
}

/// The menu on an archived group's row: show its record, take it out of
/// the archive, or delete it.
fn archived_menu(hwnd: HWND, x: i32, y: i32, a: &polter_control_room::snapshot::Archived) {
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    let state = polter_control_room::rowmenu::State { archived: true, sup: polter_control_room::rowmenu::Sup::None, resumable: false, pinned: false, muted: false, clis: 1 };
    let mut ids: Vec<&'static str> = Vec::new();
    let chosen = unsafe {
        let Ok(menu) = CreatePopupMenu() else { return };
        for entry in polter_control_room::rowmenu::entries(state) {
            match entry {
                polter_control_room::rowmenu::Entry::Separator => {
                    let _ = AppendMenuW(menu, MF_SEPARATOR, 0, PCWSTR::null());
                }
                polter_control_room::rowmenu::Entry::Item { id, .. } => {
                    ids.push(id);
                    let words: Vec<u16> = polter_control_room::rowmenu::label(id).map(tr).unwrap_or_else(|| id.to_string()).encode_utf16().chain(std::iter::once(0)).collect();
                    let _ = AppendMenuW(menu, MF_STRING, ids.len(), PCWSTR(words.as_ptr()));
                }
            }
        }
        let mut at = POINT { x, y };
        let _ = ClientToScreen(hwnd, &mut at);
        let picked = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON, at.x, at.y, None, hwnd, None);
        let _ = DestroyMenu(menu);
        picked.0 as usize
    };
    let Some(&id) = chosen.checked_sub(1).and_then(|i| ids.get(i)) else { return };
    wlogf!(frame, "[control-room] archived {:?}: {}", a.name, id);
    match id {
        "reveal" => match a.record_dir.clone().filter(|d| !d.is_empty()) {
            Some(dir) => {
                if !crate::shellopen::detached(Some(frame), "[control-room] show group folder", dir) {
                    wlogf!(frame, "[control-room] show in Explorer for {:?}: Explorer could not be started", a.name);
                }
            }
            None => wlogf!(frame, "[control-room] show in Explorer: the core names no directory for {:?}", a.name),
        },
        "unarchive" => row_act(hwnd, &a.name, &act::Act::Unarchive { group: &a.name }),
        "delete" => delete_group(hwnd, &a.name, a.delete_cost, None),
        _ => {}
    }
}

// ------------------------------------------------------- renaming a row
//
// "Rename Group…" (task 1661, design v21 `03`): the name becomes a field
// where it is, all of it selected. Return renames; Escape gives up;
// clicking elsewhere renames too (as Finder does). A name the core refuses
// is said under the row in red, the field underlined in red, and stays to
// be put right.

struct RenameField {
    group: String,
    edit: isize,
    font: isize,
    brush: isize,
    old_proc: isize,
}

thread_local! {
    static RENAME: RefCell<Option<RenameField>> = const { RefCell::new(None) };
}
/// Return (1), Escape (0) or the field losing the keyboard (2).
const WM_ROOM_RENAME: u32 = WM_APP + 68;

fn rename_handles() -> Option<(String, isize)> {
    RENAME.with(|r| r.borrow().as_ref().map(|f| (f.group.clone(), f.edit)))
}

/// Where the name being changed is, in this window's pixels: on the row's
/// first line, from the text column to the row's end.
fn rename_rect(hwnd: HWND, group: &str) -> Option<RECT> {
    let g = geometry(hwnd);
    let line = source::with(|data| match data {
        Data::Ready(r) => {
            let lay = list_layout(hwnd, &r.list, g.room.panel.h);
            scene::rename_field(&r.list, &lay, group)
        }
        Data::NotYet => None,
        Data::Unreadable(_) => None,
    })?;
    Some(panel_origin(&g).rect(line))
}

fn begin_rename(hwnd: HWND, group: &str) {
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    if let Some((was, edit)) = rename_handles() {
        if was == group {
            let _ = unsafe { SetFocus(Some(HWND(edit as *mut c_void))) };
            return;
        }
        end_rename(hwnd);
    }
    let Some(at) = rename_rect(hwnd, group) else { return };
    let g = geometry(hwnd);
    let waiting = source::with(|data| match data {
        Data::Ready(r) => r.list.waiting.iter().any(|w| w.id == group),
        Data::NotYet => false,
        Data::Unreadable(_) => false,
    });
    unsafe {
        let hinst: HINSTANCE = windows::Win32::System::LibraryLoader::GetModuleHandleW(None).map(Into::into).unwrap_or_default();
        let made = CreateWindowExW(
            WINDOW_EX_STYLE(0),
            w!("EDIT"),
            PCWSTR::null(),
            WS_CHILD | WS_VISIBLE | WINDOW_STYLE(ES_AUTOHSCROLL as u32),
            at.left,
            at.top,
            (at.right - at.left).max(1),
            (at.bottom - at.top).max(1),
            Some(hwnd),
            None,
            Some(hinst),
            None,
        );
        let Ok(edit) = made else {
            wlogf!(frame, "[control-room] rename {:?}: the field could not be made", group);
            return;
        };
        let dpi = (g.scale * 96.0).round() as i32;
        // The name's own face and size: the field is the name, editable.
        let size = if waiting { look::font::GROUP_NAME } else { look::font::BODY };
        let font = crate::uifont::make(dpi, size.round() as i32, look::font::WEIGHT_BODY.round() as i32, crate::uifont::mono_face());
        SendMessageW(edit, WM_SETFONT, Some(WPARAM(font.0 as usize)), Some(LPARAM(1)));
        SendMessageW(edit, EM_SETLIMITTEXT, Some(WPARAM(64)), Some(LPARAM(0)));
        let text: Vec<u16> = group.encode_utf16().chain(std::iter::once(0)).collect();
        let _ = SetWindowTextW(edit, PCWSTR(text.as_ptr()));
        SendMessageW(edit, windows::Win32::UI::Controls::EM_SETSEL, Some(WPARAM(0)), Some(LPARAM(-1)));
        let brush = CreateSolidBrush(rgb(scene::panel_color(look::theme(dark(hwnd)))));
        let old_proc = GetWindowLongPtrW(edit, GWLP_WNDPROC);
        RENAME.with(|r| *r.borrow_mut() = Some(RenameField { group: group.to_string(), edit: edit.0 as isize, font: font.0 as isize, brush: brush.0 as isize, old_proc }));
        let proc_: unsafe extern "system" fn(HWND, u32, WPARAM, LPARAM) -> LRESULT = rename_proc;
        SetWindowLongPtrW(edit, GWLP_WNDPROC, proc_ as usize as isize);
        let _ = SetFocus(Some(edit));
        let _ = InvalidateRect(Some(hwnd), None, false);
    }
    wlogf!(frame, "[control-room] rename {:?}: typing", group);
}

/// Take the field away, and with it any refusal said under the row.
fn end_rename(hwnd: HWND) {
    let Some(f) = RENAME.with(|r| r.borrow_mut().take()) else { return };
    say_under(hwnd, &f.group, None, None);
    unsafe {
        let _ = DestroyWindow(HWND(f.edit as *mut c_void));
        let _ = DeleteObject(HFONT(f.font as *mut c_void).into());
        let _ = DeleteObject(HBRUSH(f.brush as *mut c_void).into());
        let _ = InvalidateRect(Some(hwnd), None, false);
    }
}

/// The field said Return, or lost the keyboard: rename to what it says. The
/// same name is giving up. Refused, the reason goes under the row and the
/// field stays (with the keyboard, after Return).
fn commit_rename(hwnd: HWND, keep_focus: bool) {
    let Some((group, edit)) = rename_handles() else { return };
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    let to = {
        let h = HWND(edit as *mut c_void);
        let n = unsafe { GetWindowTextLengthW(h) }.max(0) as usize;
        let mut buf = vec![0u16; n + 1];
        let got = unsafe { GetWindowTextW(h, &mut buf) }.max(0) as usize;
        String::from_utf16_lossy(&buf[..got])
    };
    if to == group {
        end_rename(hwnd);
        return;
    }
    let Some(request) = act::encode(&act::Act::RenameGroup { from: &group, to: &to }) else { return };
    match source::act(&request) {
        Ok(()) => {
            wlogf!(frame, "[control-room] {} taken", request);
            end_rename(hwnd);
            // The selection follows the group to its new name.
            if selection().as_deref() == Some(group.as_str()) {
                select(hwnd, Some(to));
            }
        }
        Err(why) => {
            wlogf!(frame, "[control-room] {} refused: {}", request, why);
            let words = refusal_words(&why);
            say_under(hwnd, &group, Some(scene::UnderLine::Refused(words)), None);
            // The row grew a line: the field goes where its name now is.
            place_rename(hwnd);
            if keep_focus {
                let _ = unsafe { SetFocus(Some(HWND(edit as *mut c_void))) };
            }
        }
    }
}

/// Keep the field on the name: after a scroll, a resize, a line under it.
fn place_rename(hwnd: HWND) {
    let Some((group, edit)) = rename_handles() else { return };
    let Some(at) = rename_rect(hwnd, &group) else {
        // Its row is gone: renamed elsewhere, deleted, archived.
        end_rename(hwnd);
        return;
    };
    unsafe {
        let _ = MoveWindow(HWND(edit as *mut c_void), at.left, at.top, (at.right - at.left).max(1), (at.bottom - at.top).max(1), true);
    }
}

unsafe extern "system" fn rename_proc(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    let old = RENAME.with(|r| r.borrow().as_ref().map(|f| f.old_proc));
    let parent = unsafe { GetParent(hwnd) }.unwrap_or_default();
    unsafe {
        match msg {
            WM_KEYDOWN if wp.0 as u16 == VK_RETURN.0 => {
                let _ = PostMessageW(Some(parent), WM_ROOM_RENAME, WPARAM(1), LPARAM(0));
                return LRESULT(0);
            }
            WM_KEYDOWN if wp.0 as u16 == VK_ESCAPE.0 => {
                let _ = PostMessageW(Some(parent), WM_ROOM_RENAME, WPARAM(0), LPARAM(0));
                return LRESULT(0);
            }
            WM_CHAR if wp.0 == 0x0D || wp.0 == 0x1B => return LRESULT(0),
            WM_KILLFOCUS => {
                let _ = PostMessageW(Some(parent), WM_ROOM_RENAME, WPARAM(2), LPARAM(0));
            }
            _ => {}
        }
        match old {
            Some(old) => CallWindowProcW(std::mem::transmute::<isize, WNDPROC>(old), hwnd, msg, wp, lp),
            None => DefWindowProcW(hwnd, msg, wp, lp),
        }
    }
}

/// Send one of the row menu's acts. What it changes arrives in the next
/// snapshot; a refusal is logged (the only one these have is the group
/// being gone, which the next list shows).
fn row_act(hwnd: HWND, group: &str, what: &act::Act) {
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    let Some(request) = act::encode(what) else { return };
    match source::act(&request) {
        Ok(()) => wlogf!(frame, "[control-room] {} for {:?} taken", request, group),
        Err(why) => wlogf!(frame, "[control-room] {} for {:?} refused: {}", request, group, why),
    }
    let _ = unsafe { InvalidateRect(Some(hwnd), None, false) };
}

/// A refusal of something done to `group`'s project (task 1714), under its
/// row in red: the core's name for it said in the person's words, or a
/// sentence of the host's own as it came.
pub(crate) fn say_refused(hwnd: HWND, group: &str, why: &str) {
    if hwnd.0.is_null() {
        crate::plogf!("[project-link] {:?}: refused ({}); the control room is not open to say so", group, why);
        return;
    }
    let words = if why.chars().all(|c| c.is_ascii_alphanumeric()) { refusal_words(why) } else { why.to_string() };
    say_under(hwnd, group, Some(scene::UnderLine::Refused(words)), Some(std::time::Duration::from_secs_f64(look::group_note::FEEDBACK_SECONDS)));
    let _ = unsafe { InvalidateRect(Some(hwnd), None, false) };
}

/// "Fix" on a card that reads "Failed" (task 1560): the core tells the
/// card's supervisor, and the next list greys the button. A refusal is
/// kept beside it, and the button stays to be pressed again.
fn fix(hwnd: HWND, row: &str, request: &str) {
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    match source::act(request) {
        Ok(()) => {
            wlogf!(frame, "[control-room] fix on {:?} taken", row);
            FIX_REFUSAL.with(|f| *f.borrow_mut() = None);
        }
        Err(why) => {
            wlogf!(frame, "[control-room] fix on {:?} refused: {}", row, why);
            let words = refusal_words(&why);
            FIX_REFUSAL.with(|f| *f.borrow_mut() = Some((row.to_string(), words)));
        }
    }
    unsafe {
        let _ = InvalidateRect(Some(hwnd), None, false);
    }
}

fn inside(r: Rect, x: f64, y: f64) -> bool {
    x >= r.x && x < r.x + r.w && y >= r.y && y < r.y + r.h
}

// -------------------------------------------------------------------- wndproc

fn point(lp: LPARAM) -> (i32, i32) {
    ((lp.0 & 0xffff) as i16 as i32, ((lp.0 >> 16) & 0xffff) as i16 as i32)
}

unsafe extern "system" fn wndproc(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    match msg {
        WM_ERASEBKGND => LRESULT(1),
        // The panel draws its rows itself and has no child windows, so the
        // default provider has nothing to list: a client would find the
        // window and no rows in it.
        WM_GETOBJECT => match crate::uia::on_get_object_control_room(hwnd, wp, lp) {
            Some(r) => r,
            None => unsafe { DefWindowProcW(hwnd, msg, wp, lp) },
        },
        WM_ROOM_SELECT => {
            let wanted = UIA_SELECT.lock().ok().and_then(|mut p| p.take());
            // Only a group that is listed now: the client's list may be a
            // snapshot old.
            let listed = wanted.filter(|g| {
                source::with(|data| match data {
                    Data::Ready(r) => r.list.row(g).is_some(),
                    Data::NotYet => false,
                    Data::Unreadable(_) => false,
                })
            });
            match listed {
                Some(group) => select(hwnd, Some(group)),
                None => wlogf!(unsafe { GetAncestor(hwnd, GA_ROOT) }, "[control-room] a UI Automation client asked for a group that is not listed; nothing selected"),
            }
            LRESULT(0)
        }
        // Shown or hidden: its tab came to the front or left it. Posted,
        // because this arrives from inside `tabs::layout`.
        WM_SHOWWINDOW => {
            request_sync();
            unsafe { DefWindowProcW(hwnd, msg, wp, lp) }
        }
        // **And the way it is actually shown.** `tabs::layout` hides the
        // panel with `ShowWindow`, which sends the message above, and shows
        // it with `SetWindowPos(.., SWP_SHOWWINDOW)`, which does not: the
        // panel heard that it had gone and never that it was back (task
        // 1441: back from another tab, and on first opening, the right side
        // said "select a group" beside a lit row). This message comes for
        // both, and says which in its flags.
        WM_WINDOWPOSCHANGED => {
            let pos = lp.0 as *const WINDOWPOS;
            if !pos.is_null() {
                let flags = unsafe { (*pos).flags };
                if flags.contains(SWP_SHOWWINDOW) || flags.contains(SWP_HIDEWINDOW) {
                    request_sync();
                }
            }
            // `DefWindowProcW` is what turns this into `WM_SIZE`.
            unsafe { DefWindowProcW(hwnd, msg, wp, lp) }
        }
        WM_ROOM_SYNC => {
            sync_loan(hwnd);
            report_presence(hwnd);
            LRESULT(0)
        }
        WM_ROOM_RECLAIM => {
            let terminal = RECLAIMED.lock().ok().and_then(|mut r| r.take());
            if let Some(terminal) = terminal {
                // Brought up to date first: the tab change that hid the
                // panel posted its own sync, and if this message overtook
                // it the loan would still be here -- taken back by macOS's
                // rule, and then forgotten again by the `OutOfSight` behind
                // it. After a sync it is always the out-of-sight case.
                sync_loan(hwnd);
                lend(hwnd, Event::Reclaimed { terminal });
            }
            LRESULT(0)
        }
        WM_ROOM_PRESENCE => {
            report_presence(hwnd);
            LRESULT(0)
        }
        // The task page's filter box said Escape, Return, ↑ or ↓ (#2083).
        WM_ROOM_FILTER => {
            match wp.0 {
                0 => end_filter(hwnd),
                1 => tasks_return(hwnd),
                n => tasks_step(hwnd, n == 3),
            }
            LRESULT(0)
        }
        // The name field said Return (1), or Escape / lost the keyboard (0).
        WM_ROOM_NAME => {
            if wp.0 == 1 {
                submit_name(hwnd);
            } else {
                // Having lost the keyboard, it does not take it back.
                end_naming(hwnd, lp.0 == 0);
            }
            LRESULT(0)
        }
        // The brief's two buttons, and what is typed in its box.
        WM_COMMAND => {
            let (id, code) = ((wp.0 & 0xFFFF) as u16, ((wp.0 >> 16) & 0xFFFF) as u32);
            match (id, code) {
                (ID_WEB_DEBUGGER, BN_CLICKED) => {
                    let button = HWND(lp.0 as *mut c_void);
                    if web_debugger_button() == Some(button) && unsafe { IsWindowVisible(button) }.as_bool() {
                        web_debugger_activate(hwnd, button);
                    }
                }
                (ID_NOTE_SAVE, BN_CLICKED) => save_note(hwnd),
                (ID_NOTE_DISCARD, BN_CLICKED) => close_note(hwnd),
                (ID_FILTER_FIELD, EN_CHANGE) => filter_changed(hwnd),
                (ID_NOTE_FIELD, EN_CHANGE) => {
                    // The count and whether it is saved, and the left
                    // button's words.
                    place_note(hwnd);
                    let _ = unsafe { InvalidateRect(Some(hwnd), None, false) };
                }
                _ => return unsafe { DefWindowProcW(hwnd, msg, wp, lp) },
            }
            LRESULT(0)
        }
        WM_ROOM_NOTE => {
            close_note(hwnd);
            LRESULT(0)
        }
        WM_ROOM_RENAME => {
            match wp.0 {
                0 => end_rename(hwnd),
                1 => commit_rename(hwnd, true),
                3 => place_rename(hwnd),
                // Clicking elsewhere renames, as Finder does; refused, the
                // field stays where it is without the keyboard.
                _ => commit_rename(hwnd, false),
            }
            LRESULT(0)
        }
        // The brief's buttons, drawn as the settings window's are.
        WM_NOTIFY => {
            let cd = unsafe { &*(lp.0 as *const windows::Win32::UI::Controls::NMCUSTOMDRAW) };
            let ours = note_handles().map(|f| (f.font, [f.save, f.discard]));
            if let Some((font, buttons)) = ours {
                if cd.hdr.code == windows::Win32::UI::Controls::NM_CUSTOMDRAW
                    && crate::theme::custom_drawing()
                    && buttons.contains(&(cd.hdr.hwndFrom.0 as isize))
                    && cd.dwDrawStage == windows::Win32::UI::Controls::CDDS_PREPAINT
                {
                    crate::project_picker::draw_button(cd, HFONT(font as *mut c_void));
                    return LRESULT(windows::Win32::UI::Controls::CDRF_SKIPDEFAULT as isize);
                }
            }
            unsafe { DefWindowProcW(hwnd, msg, wp, lp) }
        }
        // The field is drawn on the panel's own colour, in its ink.
        WM_CTLCOLOREDIT if NOTE.with(|n| n.borrow().as_ref().is_some_and(|f| f.field == lp.0)) => {
            let theme = look::theme(dark(hwnd));
            let brush = NOTE.with(|n| n.borrow().as_ref().map(|f| f.brush)).unwrap_or(0);
            let dc = HDC(wp.0 as *mut c_void);
            unsafe {
                SetTextColor(dc, rgb(theme.text));
                SetBkColor(dc, rgb(theme.window_base));
            }
            LRESULT(brush)
        }
        // The filter box on the page's own ground, in its ink.
        WM_CTLCOLOREDIT if filter_edit() == Some(lp.0) => {
            let theme = look::theme(dark(hwnd));
            let brush = FILTER_FIELD.with(|f| f.borrow().as_ref().map(|x| x.brush)).unwrap_or(0);
            let dc = HDC(wp.0 as *mut c_void);
            unsafe {
                SetTextColor(dc, rgb(theme.text));
                SetBkColor(dc, rgb(theme.terminal_background));
            }
            LRESULT(brush)
        }
        WM_CTLCOLOREDIT if RENAME.with(|r| r.borrow().as_ref().is_some_and(|f| f.edit == lp.0)) => {
            let theme = look::theme(dark(hwnd));
            let brush = RENAME.with(|r| r.borrow().as_ref().map(|f| f.brush)).unwrap_or(0);
            let dc = HDC(wp.0 as *mut c_void);
            unsafe {
                SetTextColor(dc, rgb(theme.text));
                SetBkColor(dc, rgb(scene::panel_color(theme)));
            }
            LRESULT(brush)
        }
        WM_CTLCOLOREDIT => {
            let brush = NAMING.with(|n| n.borrow().as_ref().map(|f| f.brush));
            match brush {
                Some(brush) => {
                    let theme = look::theme(dark(hwnd));
                    let dc = HDC(wp.0 as *mut c_void);
                    unsafe {
                        SetTextColor(dc, rgb(theme.text));
                        SetBkColor(dc, rgb(scene::panel_color(theme)));
                    }
                    LRESULT(brush)
                }
                None => unsafe { DefWindowProcW(hwnd, msg, wp, lp) },
            }
        }
        WM_PAINT => {
            paint(hwnd);
            LRESULT(0)
        }
        WM_SIZE => {
            place_note(hwnd);
            place_rename(hwnd);
            let _ = unsafe { InvalidateRect(Some(hwnd), None, false) };
            LRESULT(0)
        }
        // Over what a press goes somewhere from, the pointer is the hand.
        // Everywhere else it is the class's arrow, which is what not
        // answering this gets.
        WM_SETCURSOR if (lp.0 & 0xffff) as u32 == HTCLIENT => {
            let mut at = POINT::default();
            let over = unsafe { GetCursorPos(&mut at).is_ok() && ScreenToClient(hwnd, &mut at).as_bool() };
            if over && press_at(hwnd, at.x, at.y).is_some() {
                unsafe {
                    let _ = SetCursor(LoadCursorW(None, IDC_HAND).ok());
                }
                return LRESULT(1);
            }
            unsafe { DefWindowProcW(hwnd, msg, wp, lp) }
        }
        // The wheel scrolls the rows (task 1657), three quiet rows a notch;
        // a list that fits has nothing to scroll and leaves it be.
        WM_MOUSEWHEEL => {
            let delta = ((wp.0 >> 16) & 0xFFFF) as i16 as i32;
            // Over the performance page, the wheel scrolls it (task 2015).
            let mut at = POINT { x: (lp.0 & 0xFFFF) as i16 as i32, y: ((lp.0 >> 16) & 0xFFFF) as i16 as i32 };
            let _ = unsafe { ScreenToClient(hwnd, &mut at) };
            if perf_wheel(hwnd, at.x, at.y, delta) || tasks_wheel(hwnd, at.x, at.y, delta) || workdirs_wheel(hwnd, at.x, at.y, delta) {
                return LRESULT(0);
            }
            let g = geometry(hwnd);
            // The paint it asks for tells the core which cards are in sight.
            source::with(|data| {
                if let Data::Ready(r) = data {
                    let at = list_layout(hwnd, &r.list, g.room.panel.h);
                    let by = polter_control_room::panestack::scroll(0, delta, WHEEL_ROWS * side::QUIET_ROW_HEIGHT);
                    set_scroll(hwnd, &at, at.scrolled + by);
                }
            });
            LRESULT(0)
        }
        // The menu on a group's row (task 1661). On the up, as the tab
        // strip's: pressing and sliding off is a way out.
        WM_RBUTTONUP => {
            let (x, y) = point(lp);
            // **A workbench tab has its own menu** (task 3492); anywhere
            // else on the page, the group row's.
            if !workdirs_tab_menu(hwnd, x, y) {
                row_menu(hwnd, x, y);
            }
            LRESULT(0)
        }
        WM_LBUTTONDOWN => {
            unsafe {
                let _ = SetFocus(Some(hwnd));
            }
            let (x, y) = point(lp);
            click(hwnd, x, y);
            // **The panel takes no text, so while it has the keyboard the
            // input method's document has none** -- said on every press, not
            // only when the keyboard arrives (`WM_SETFOCUS`). With the panel
            // already holding the keyboard a press sends no `WM_SETFOCUS`,
            // and 0x4881 found (group seq 224, 230) that after the task page
            // was shown and a task pressed, every key was taken by the input
            // method's pump and none reached the panel -- the task page's
            // keys and the list's alike -- with no focus line in the log.
            if unsafe { GetFocus() } == hwnd {
                crate::ime_focus(false);
            }
            LRESULT(0)
        }
        // Where the keyboard went when the panel lost it, and what it is:
        // the line the reading above did not have.
        WM_KILLFOCUS => {
            let to = HWND(wp.0 as *mut c_void);
            let what = if to.0.is_null() {
                "nothing"
            } else if crate::chat_native::owns(to) {
                "a chat"
            } else if !crate::tabs::surface_of(to).is_null() {
                "a terminal"
            } else if to == unsafe { GetAncestor(hwnd, GA_ROOT) } {
                "the window itself"
            } else {
                "another window"
            };
            wlogf!(unsafe { GetAncestor(hwnd, GA_ROOT) }, "[focus] the control room's panel lost the keyboard to {:?} ({})", to.0, what);
            LRESULT(0)
        }
        // Which cell of the performance page's grid the pointer is on, for
        // what the core says of it (task 2015); off the panel, none.
        WM_MOUSEMOVE => {
            let (x, y) = point(lp);
            perf_hover(hwnd, Some((x, y)));
            tasks_hover(hwnd, Some((x, y)));
            workdirs_hover(hwnd, Some((x, y)));
            LRESULT(0)
        }
        windows::Win32::UI::Controls::WM_MOUSELEAVE => {
            perf_hover(hwnd, None);
            tasks_hover(hwnd, None);
            workdirs_hover(hwnd, None);
            LRESULT(0)
        }
        WM_KEYDOWN => {
            let key = wp.0 as u16;
            if key == VK_TAB.0 && tasks_group(hwnd).is_some() && web_debugger_focus() {
                return LRESULT(0);
            }
            // The task page's own keys, once the person has pressed on it.
            if tasks_key(hwnd, key) {
                return LRESULT(0);
            }
            // The working-directories page's own keys, once it has them.
            if workdirs_key(hwnd, key) {
                return LRESULT(0);
            }
            let step = if key == VK_UP.0 {
                Some(-1)
            } else if key == VK_DOWN.0 {
                Some(1)
            } else {
                None
            };
            if let Some(step) = step {
                let current = selection();
                let next = source::with(|data| match data {
                    Data::Ready(r) => list::move_selection(&r.list, current.as_deref(), step).map(str::to_string),
                    Data::NotYet => None,
                    Data::Unreadable(_) => None,
                });
                if next.is_some() {
                    select(hwnd, next);
                }
                return LRESULT(0);
            }
            if key == VK_RETURN.0 {
                go_to_supervisor(hwnd);
                return LRESULT(0);
            }
            // Not the list's: a binding, perhaps (`control_room_keys.rs`).
            if crate::control_room_keys::handle(hwnd, wp, lp) {
                return LRESULT(0);
            }
            unsafe { DefWindowProcW(hwnd, msg, wp, lp) }
        }
        // A key with Alt held arrives as this, and the default bindings for
        // "go to tab N" are Alt chords. **One not performed goes on to
        // `DefWindowProcW`**: Alt+F4 and the window menu live there.
        WM_SYSKEYDOWN => {
            if crate::control_room_keys::handle(hwnd, wp, lp) {
                STATE.with(|s| {
                    if let Some(st) = s.borrow_mut().as_mut() {
                        st.swallow_syschar = true;
                    }
                });
                return LRESULT(0);
            }
            unsafe { DefWindowProcW(hwnd, msg, wp, lp) }
        }
        // The character half of an Alt chord this window just performed.
        // Left to `DefWindowProcW` it is an unknown menu mnemonic, and that
        // is a beep.
        WM_SYSCHAR => {
            let swallow = STATE.with(|s| s.borrow_mut().as_mut().is_some_and(|st| std::mem::take(&mut st.swallow_syschar)));
            if swallow {
                return LRESULT(0);
            }
            unsafe { DefWindowProcW(hwnd, msg, wp, lp) }
        }
        WM_SETFOCUS => {
            wlogf!(unsafe { GetAncestor(hwnd, GA_ROOT) }, "[focus] the control room's panel took the keyboard from {:?}", wp.0 as *mut c_void);
            // The keyboard is on the list now -- out of a chat, when it came
            // from one (task 2015).
            crate::chat_native::focus_went_to(hwnd, HWND(wp.0 as *mut c_void));
            // The one TSF document manager of this thread belongs to the
            // terminals; hand it back while a window that takes no text has
            // the keyboard (`palette.rs` has the contract). A pane's own
            // `WM_SETFOCUS` takes it again.
            crate::ime_focus(false);
            // The keyboard is on the list now, not in the terminal shown
            // beside it; the frame round that terminal says so.
            crate::tabs::keyboard_on_the_list(unsafe { GetAncestor(hwnd, GA_ROOT) });
            let _ = unsafe { InvalidateRect(Some(hwnd), None, false) };
            // Coming to the front with a row already selected is a look.
            let waiting = STATE.with(|s| s.borrow().as_ref().is_some_and(|st| st.dwell.is_some()));
            if !waiting {
                arm_seen(hwnd);
            }
            LRESULT(0)
        }
        WM_TIMER => {
            match wp.0 {
                TIMER_SLIDE => {
                    // Decided here and not in the paint: a panel that is
                    // not being painted -- hidden, minimised -- still gets
                    // its timer stopped.
                    let ended = STATE.with(|s| {
                        let mut st = s.borrow_mut();
                        let Some(st) = st.as_mut() else { return Some((0, 0.0)) };
                        let Some(sl) = st.slide.as_mut() else { return Some((0, 0.0)) };
                        sl.ticks += 1;
                        let t = sl.started.elapsed().as_secs_f64();
                        if !slide::over(t) {
                            return None;
                        }
                        let said = (sl.ticks, t);
                        st.slide = None;
                        Some(said)
                    });
                    unsafe {
                        if let Some((ticks, t)) = ended {
                            let _ = KillTimer(Some(hwnd), TIMER_SLIDE);
                            // absence: means it has not stopped -- after a
                            // `selected` line that slid, no line of this kind
                            // is a slide timer still running.
                            wlogf!(
                                GetAncestor(hwnd, GA_ROOT),
                                "[control-room] slide over after {} tick(s), {:.0} ms; its timer is stopped",
                                ticks,
                                t * 1000.0
                            );
                        }
                        // The frame that says it is over is drawn too: that
                        // is the one with the chip exactly on its row.
                        let _ = InvalidateRect(Some(hwnd), None, false);
                    }
                }
                TIMER_SEEN => seen_due(hwnd),
                TIMER_PERF => perf_fetch(hwnd),
                TIMER_WEB_DEBUGGER => web_debugger_sync(hwnd, tasks_group(hwnd).is_some()),
                TIMER_UNDER => {
                    if !prune_under() {
                        let _ = unsafe { KillTimer(Some(hwnd), TIMER_UNDER) };
                    }
                    let _ = unsafe { InvalidateRect(Some(hwnd), None, false) };
                }
                _ => {}
            }
            LRESULT(0)
        }
        WM_DESTROY => {
            unsafe {
                let _ = KillTimer(Some(hwnd), TIMER_SLIDE);
                let _ = KillTimer(Some(hwnd), TIMER_SEEN);
                let _ = KillTimer(Some(hwnd), TIMER_PERF);
            }
            let _ = unsafe { KillTimer(Some(hwnd), TIMER_WEB_DEBUGGER) };
            WEB_DEBUGGER_TIMER.with(|running| running.set(false));
            WEB_DEBUGGER_ACTION.with(|action| *action.borrow_mut() = None);
            PERF.with(|p| *p.borrow_mut() = None);
            // The working-directories page's own state and its preview go
            // with the panel; the preview slot closes its ticket.
            WORKDIRS.with(|w| *w.borrow_mut() = None);
            crate::preview_page::close_all_for_parent(hwnd);
            // The chats are the control room's: they go with its panel.
            crate::chat_native::close_all();
            // Closed is not in front: nothing on it is in sight any more.
            say_presence(polter_control_room::alert::Presence::default());
            STATE.with(|s| {
                let mut st = s.borrow_mut();
                if st.as_ref().is_some_and(|st| st.hwnd == hwnd.0 as isize) {
                    *st = None;
                }
            });
            // The name field goes with the panel (the system destroys the
            // child); what it held is let go of here.
            if let Some(field) = take_name_field() {
                unsafe {
                    let _ = DeleteObject(HFONT(field.font as *mut c_void).into());
                    let _ = DeleteObject(HBRUSH(field.brush as *mut c_void).into());
                }
            }
            // Whatever was shown on the right is no longer shown: it never
            // left its own tab, so that is all "giving it back" is.
            crate::tabs::set_lent(unsafe { GetAncestor(hwnd, GA_ROOT) }, None);
            // A client holding a row of a panel that is gone is told it is
            // gone, not handed the last list.
            let _ = PANEL.compare_exchange(hwnd.0 as isize, 0, Ordering::AcqRel, Ordering::Acquire);
            if let Ok(mut rows) = UIA_ROWS.lock() {
                rows.clear();
            }
            // process-wide: the panel is one per process
            plogf!("[control-room] panel destroyed");
            // A control room opened again starts at the top, and brings
            // its selection into sight from there.
            SCROLLED.with(|s| s.set(0.0));
            REVEALED.with(|r| *r.borrow_mut() = None);
            LRESULT(0)
        }
        _ => unsafe { DefWindowProcW(hwnd, msg, wp, lp) },
    }
}

/// How many quiet rows one notch of the wheel scrolls the list.
const WHEEL_ROWS: f64 = 3.0;

/// "Let the control room take over?" on the supervisor's frame, when the
/// press at (x, y) is on it: the group, and the core's question in the
/// person's language (task 1635). The button is the bar's last part, so it
/// is the press from the bar's right end back as far as its words reach.
fn take_over_at(hwnd: HWND, x: i32, y: i32) -> Option<(String, String)> {
    let g = geometry(hwnd);
    let (px, py) = (x as f64 / g.scale, y as f64 / g.scale);
    let detail = detail();
    let selected = selection()?;
    let theme = look::theme(dark(hwnd));
    source::with(|data| {
        let Data::Ready(r) = data else { return None };
        let row = r.list.row(&selected)?;
        let right = right_paged(hwnd, &g, &detail, Some(row), &r.snapshot, theme, false, &|s| tr(s), None).right;
        let bar = right.take_over?;
        let (rx, ry) = (px - g.room.right.x, py - g.room.right.y);
        if !inside(bar, rx, ry) {
            return None;
        }
        let label = tr(scene::msg::TAKE_OVER);
        let width = unsafe {
            let dc = GetDC(Some(hwnd));
            let w = measure_words(dc, g.scale, &[(label.as_str(), scene::take_over_style(theme))]);
            ReleaseDC(Some(hwnd), dc);
            w.first().copied().unwrap_or(0.0)
        };
        if rx < bar.x + bar.w - width {
            return None;
        }
        let confirm = row.title.as_ref()?.take_over.as_ref()?.confirm.as_ref()?;
        Some((selected.clone(), polter_control_room::snapshot::fill(&tr(&confirm.template), &confirm.args)))
    })
}

/// `s` with a terminating NUL, for a Win32 call.
fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

/// Ask the core's question; on yes, ask the core to take over. What becomes
/// of it arrives in the next snapshot; a refusal is said at once.
fn take_over(hwnd: HWND, group: &str, question: &str) {
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    let title = wide(&tr(scene::msg::TAKE_OVER));
    // Take Over and Cancel, as macOS asks it (task 1757).
    if !ask(frame, &polter_control_room::confirm::take_over(question, &|s| tr(s))) {
        wlogf!(frame, "[control-room] take-over of {:?}'s supervisor: not confirmed", group);
        return;
    }
    let Some(request) = act::encode(&act::Act::TakeOver { group }) else { return };
    match source::act(&request) {
        Ok(()) => wlogf!(frame, "[control-room] take-over of {:?}'s supervisor taken", group),
        Err(why) => {
            wlogf!(frame, "[control-room] take-over of {:?}'s supervisor refused: {}", group, why);
            let said = wide(&refusal_words(&why));
            unsafe {
                MessageBoxW(Some(frame), PCWSTR(said.as_ptr()), PCWSTR(title.as_ptr()), MB_OK | MB_ICONINFORMATION);
            }
        }
    }
    unsafe {
        let _ = InvalidateRect(Some(hwnd), None, false);
    }
}

// ------------------------------------------- what is said about a project

/// What the supervisor's frame says about the selected group's project,
/// between its title bar and its terminal, laid out at the right side's
/// width (task 1714): the line saying a project was made, or the banner
/// that asks. None for a group with nothing to say, and off the
/// supervisor's frame.
fn notice_band(hwnd: HWND, width: f64, scale: f64, theme: &look::Theme) -> Option<polter_control_room::project_notice::Band> {
    use polter_control_room::{project_link, project_notice, project_words};
    if !matches!(detail(), Detail::Terminal(_)) {
        return None;
    }
    // Only on the supervisor's page (`rightpage::build` draws it nowhere
    // else): so it neither moves a hidden terminal nor takes a press.
    if !shows_terminal() {
        return None;
    }
    let selected = selection()?;
    let row = source::with(|d| match d {
        Data::Ready(r) => r.list.row(&selected).cloned(),
        _ => None,
    })?;
    let group = row.name().to_string();
    let (_, _, w) = scene::notice_origin(width);
    let dc = unsafe { GetDC(Some(hwnd)) };
    let style = scene::body_style(theme.text);
    let measure = |text: &str| unsafe { measure_words(dc, scale, &[(text, style)]) }.first().copied().unwrap_or(0.0);
    let t = |s: &str| tr(s);
    let band = if let Some(hint) = crate::project_link_ui::hint_of(&group) {
        let text = crate::project_link_ui::hint_words(&hint, false);
        let undo = (!hint.undone).then(|| tr(project_words::msg::UNDO));
        Some(project_notice::band(project_notice::Notice::Hint { text: &text, undo: undo.as_deref() }, w, theme, &measure))
    } else {
        row.project.as_ref().and_then(|p| {
            let note = project_link::note(&p.tie, &p.why, row.project_name.as_deref());
            let known = crate::project_session::known();
            let blocker = known.iter().find(|k| k.name == group).map(|k| project_words::Blocker {
                name: k.name.clone(),
                saved: polter_settings_shell::projects::format_time(k.saved_at, crate::projects_ui::local_offset()),
                pages: k.pages,
            });
            let candidates: Vec<String> = known.iter().filter(|k| k.group.as_deref() == Some(group.as_str())).map(|k| k.name.clone()).collect();
            let unreadable = crate::project_session::unreadable();
            let banner = project_words::banner(&note, &p.why, blocker.as_ref(), &candidates, &unreadable, &t)?;
            Some(project_notice::band(project_notice::Notice::Banner(&banner), w, theme, &measure))
        })
    };
    unsafe { ReleaseDC(Some(hwnd), dc) };
    band
}

/// How tall the band about the selected group's project is, in points, at
/// the right side's width as the panel is laid out: where the lent
/// terminal's window goes (`tabs::layout`, which asks before it takes its
/// lock), the same number the frame is drawn with.
pub(crate) fn notice_height() -> f64 {
    let Some(hwnd) = panel() else { return 0.0 };
    let g = geometry(hwnd);
    notice_band(hwnd, g.room.right.w, g.scale, look::theme(dark(hwnd))).map_or(0.0, |b| b.h)
}

/// The groups whose line saying a project was made is on the supervisor's
/// frame now: what its clock counts as seen while the control room is in
/// front.
pub(crate) fn hint_showing() -> Vec<String> {
    if panel().is_none() || !matches!(detail(), Detail::Terminal(_)) {
        return Vec::new();
    }
    selection().filter(|g| crate::project_link_ui::hint_of(g).is_some()).into_iter().collect()
}

/// A line came, went or changed: the frame is drawn again, and the lent
/// terminal moved to make room for it, or to take the room back.
pub(crate) fn hint_changed() {
    let Some(hwnd) = panel() else { return };
    let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
    crate::tabs::layout(frame);
    let _ = unsafe { InvalidateRect(Some(hwnd), None, false) };
}

/// A press on the band, at (x, y) in the panel's pixels: what it does is
/// done. Whether it was on it.
fn notice_press(hwnd: HWND, x: i32, y: i32) -> bool {
    use polter_control_room::project_notice::Press;
    let g = geometry(hwnd);
    let Some(band) = notice_band(hwnd, g.room.right.w, g.scale, look::theme(dark(hwnd))) else { return false };
    let (ox, oy, _) = scene::notice_origin(g.room.right.w);
    let at = (x as f64 / g.scale - g.room.right.x - ox, y as f64 / g.scale - g.room.right.y - oy);
    if at.0 < 0.0 || at.1 < 0.0 || at.1 >= band.h {
        return false;
    }
    let Some(group) = selection() else { return true };
    let row = source::with(|d| match d {
        Data::Ready(r) => r.list.row(&group).cloned(),
        _ => None,
    });
    let Some(row) = row else { return true };
    match band.press_at(at).cloned() {
        Some(Press::Undo) => crate::project_link_ui::undo(row.name()),
        Some(Press::Close) => crate::project_link_ui::close(row.name()),
        Some(Press::Button(item)) => crate::project_link_ui::banner_button(hwnd, &row, &item),
        Some(Press::Use(name)) => crate::project_link_ui::pick(hwnd, &row, &format!("{}{name}", crate::project_link_ui::USE)),
        None => {}
    }
    true
}

fn click(hwnd: HWND, x: i32, y: i32) {
    if let Some((group, question)) = take_over_at(hwnd, x, y) {
        take_over(hwnd, &group, &question);
        return;
    }
    if let Some(page) = tab_at(hwnd, x, y) {
        show_page(hwnd, page);
        return;
    }
    if perf_press(hwnd, x, y) {
        return;
    }
    if tasks_press(hwnd, x, y) {
        return;
    }
    if workdirs_press(hwnd, x, y) {
        return;
    }
    if notice_press(hwnd, x, y) {
        return;
    }
    let g = geometry(hwnd);
    let (px, py) = (x as f64 / g.scale, y as f64 / g.scale);
    // The archived section's header opens and closes it; its rows are not
    // selected -- their menu is what there is to do with them (task 1661).
    let archived = source::with(|data| match data {
        Data::Ready(r) => {
            let lay = list_layout(hwnd, &r.list, g.room.panel.h);
            let (ax, ay) = (px - g.room.panel.x, py - g.room.panel.y);
            Some(lay.on_archived_header(ax, ay) as u8 * 2 + lay.archived_at(ax, ay).is_some() as u8)
        }
        Data::NotYet => None,
        Data::Unreadable(_) => None,
    });
    match archived {
        Some(2) => {
            let open = !ARCHIVED_OPEN.with(|o| o.get());
            ARCHIVED_OPEN.with(|o| o.set(open));
            wlogf!(unsafe { GetAncestor(hwnd, GA_ROOT) }, "[control-room] archived section {}", if open { "opened" } else { "closed" });
            let _ = unsafe { InvalidateRect(Some(hwnd), None, false) };
            return;
        }
        Some(1) => return,
        _ => {}
    }
    // A row of the list.
    let row = source::with(|data| match data {
        Data::Ready(r) => list_layout(hwnd, &r.list, g.room.panel.h)
            .row_at(px - g.room.panel.x, py - g.room.panel.y)
            .map(str::to_string),
        Data::NotYet => None,
        Data::Unreadable(_) => None,
    });
    // "New group", at the right end of the list's header. Before the rows:
    // while a name is being put right, what says why lies over the first.
    let pressed_new = source::with(|data| match data {
        Data::Ready(r) => inside(scene::new_group_hit(list_layout(hwnd, &r.list, g.room.panel.h).header), px - g.room.panel.x, py - g.room.panel.y),
        Data::NotYet => false,
        Data::Unreadable(_) => false,
    });
    if pressed_new {
        begin_naming(hwnd);
        return;
    }
    // The OK of the notice that the first sweep of old records waits for
    // the person (task 1511): in the room the layout left under the header.
    let pressed_ok = source::with(|data| match data {
        Data::Ready(r) => list_layout(hwnd, &r.list, g.room.panel.h)
            .notice
            .is_some_and(|n| inside(scene::retention_ok_hit(n), px - g.room.panel.x, py - g.room.panel.y)),
        Data::NotYet => false,
        Data::Unreadable(_) => false,
    });
    if pressed_ok {
        let frame = unsafe { GetAncestor(hwnd, GA_ROOT) };
        if let Some(request) = act::encode(&act::Act::RetentionAgree) {
            match source::act(&request) {
                Ok(()) => wlogf!(frame, "[control-room] first sweep agreed to"),
                Err(why) => wlogf!(frame, "[control-room] agreeing to the first sweep refused: {}", why),
            }
        }
        return;
    }
    // "Fix" on a failed card (task 1560): a press on the button is the
    // button's, not the row's. A greyed one takes the press as the row.
    let pressed_fix = source::with(|data| match data {
        Data::Ready(r) => {
            let lay = list_layout(hwnd, &r.list, g.room.panel.h);
            // Not a button scrolled out from under the pointer.
            let y = py - g.room.panel.y;
            if y < lay.viewport.y || y >= lay.viewport.y + lay.viewport.h {
                return None;
            }
            r.list.waiting.iter().find_map(|w| {
                let rect = lay.chip(Some(&w.id))?;
                if !inside(scene::fix_hit(rect), px - g.room.panel.x, py - g.room.panel.y) {
                    return None;
                }
                Some((w.id.clone(), act::fix_act(w).and_then(|a| act::encode(&a))?))
            })
        }
        Data::NotYet => None,
        Data::Unreadable(_) => None,
    });
    if let Some((id, request)) = pressed_fix {
        fix(hwnd, &id, &request);
        return;
    }
    if row.is_some() {
        select(hwnd, row);
        return;
    }
    let selected = selection();
    let theme = look::theme(dark(hwnd));
    // What starting a supervisor offers, when the core says one can be.
    let offered = start_scene(&g, theme);
    let (rx, ry) = (px - g.room.right.x, py - g.room.right.y);
    if let Some((terminal, _)) = offered.go_to_tab.as_ref().filter(|(_, r)| inside(*r, rx, ry)) {
        let went = crate::tabs::go_to_terminal(terminal);
        wlogf!(unsafe { GetAncestor(hwnd, GA_ROOT) }, "[control-room] go to the tab of the supervisor being started {} -> {}", terminal, went);
        return;
    }
    if let Some(group) = selected.clone() {
        if offered.start.is_some_and(|r| inside(r, rx, ry)) {
            start_supervisor(hwnd, &group);
            return;
        }
        if offered.role.is_some_and(|r| inside(r, rx, ry)) {
            choose_role(hwnd, &group);
            return;
        }
        if offered.directory.is_some_and(|r| inside(r, rx, ry)) {
            choose_directory(hwnd, &group);
            return;
        }
        if let Some((cli, _)) = offered.clis.iter().find(|(_, r)| inside(*r, rx, ry)) {
            let cli = cli.clone();
            pick(&group, |p| p.cli = Some(cli));
            unsafe {
                let _ = InvalidateRect(Some(hwnd), None, false);
            }
            return;
        }
        if let Some((session, _)) = offered.sessions.iter().find(|(_, r)| inside(*r, rx, ry)) {
            let session = *session;
            pick(&group, |p| p.session = Some(session));
            unsafe {
                let _ = InvalidateRect(Some(hwnd), None, false);
            }
            return;
        }
    }
    match press_at(hwnd, x, y) {
        Some(scene::Press::GoThere) => go_to_supervisor(hwnd),
        Some(scene::Press::SwitchHere) => ask_here(hwnd),
        None => {}
    }
}

/// What a press at this point of the panel does, if anything: go to the
/// supervisor in another window, or bring it here from its own tab -- when
/// the point is on the right-hand side (`scene::Right::press`). What a click
/// asks, and what the pointer's shape says before one.
fn press_at(hwnd: HWND, x: i32, y: i32) -> Option<scene::Press> {
    let g = geometry(hwnd);
    let (px, py) = (x as f64 / g.scale, y as f64 / g.scale);
    let detail = detail();
    let selected = selection();
    let theme = look::theme(dark(hwnd));
    let go = source::with(|data| match data {
        Data::Ready(r) => {
            let row = selected.as_deref().and_then(|id| r.list.row(id));
            right_paged(hwnd, &g, &detail, row, &r.snapshot, theme, false, &|s| tr(s), None).right.press
        }
        Data::NotYet | Data::Unreadable(_) => scene::build_right(&detail, None, g.room.right.w, g.room.right.h, theme, g.scale, false, &|s| tr(s)).press,
    });
    go.filter(|(r, _)| inside(*r, px - g.room.right.x, py - g.room.right.y)).map(|(_, p)| p)
}

// --------------------------------------------------------------------- paint

/// The box the side's two lines of words take, in device pixels, as
/// `(centre x, centre y, width, height)`: the last two texts on the side --
/// the sentence and what a press does -- each as wide as its words
/// measure, for the shade behind them (`elsewhere_frame::paint`).
fn words_box(dc: HDC, at: Px, items: &[Item]) -> (f64, f64, f64, f64) {
    let texts: Vec<(&Rect, &str, &Style)> = items
        .iter()
        .filter_map(|i| match i {
            Item::Text { rect, text, style, .. } => Some((rect, text.as_str(), style)),
            _ => None,
        })
        .collect();
    let lines = &texts[texts.len().saturating_sub(2)..];
    if lines.is_empty() {
        return (0.0, 0.0, 0.0, 0.0);
    }
    let measured = unsafe { measure_words(dc, at.scale, &lines.iter().map(|(_, t, s)| (*t, **s)).collect::<Vec<_>>()) };
    // Centred in their boxes (`scene::centred_lines`): the middle of the
    // words is the middle of the box, however wide they measure.
    let left = lines.iter().map(|(r, _, _)| r.x).fold(f64::MAX, f64::min);
    let right = lines.iter().map(|(r, _, _)| r.x + r.w).fold(f64::MIN, f64::max);
    let top = lines.iter().map(|(r, _, _)| r.y).fold(f64::MAX, f64::min);
    let bottom = lines.iter().map(|(r, _, _)| r.y + r.h).fold(f64::MIN, f64::max);
    let width = measured.iter().copied().fold(0.0, f64::max);
    let s = at.scale;
    let (cx, cy) = (at.ox as f64 + (left + right) / 2.0 * s, at.oy as f64 + (top + bottom) / 2.0 * s);
    (cx, cy, width * s, (bottom - top) * s)
}

pub(crate) fn rgb(c: Rgba) -> COLORREF {
    COLORREF((c.r as u32) | ((c.g as u32) << 8) | ((c.b as u32) << 16))
}

/// Fill `rect` with `colour`, **compositing it over the ground when it is
/// translucent**.
///
/// `rgb` drops alpha, and a solid brush made from a translucent colour paints
/// its RGB as though it were opaque: a located message row would come out
/// solid blue and a found word solid yellow (task 2978 M1). `AlphaBlend` is
/// source-over, so whatever is already drawn underneath survives. A colour
/// with no alpha takes the ordinary path and costs nothing.
pub(crate) unsafe fn fill_rgba(dc: HDC, rect: &RECT, colour: Rgba) {
    let w = (rect.right - rect.left).max(0);
    let h = (rect.bottom - rect.top).max(0);
    if w == 0 || h == 0 {
        return;
    }
    if colour.a >= 1.0 {
        let brush = CreateSolidBrush(rgb(colour));
        let _ = FillRect(dc, rect, brush);
        let _ = DeleteObject(brush.into());
        return;
    }
    unsafe {
        // One premultiplied pixel, stretched over the rectangle.
        let Some((bmp, bits)) = dib(1, 1) else { return };
        let a8 = (colour.a.clamp(0.0, 1.0) * 255.0).round() as u32;
        let pre = |c: u8| (c as u32 * a8 + 127) / 255;
        std::slice::from_raw_parts_mut(bits, 1)[0] =
            (a8 << 24) | (pre(colour.r) << 16) | (pre(colour.g) << 8) | pre(colour.b);
        // **The pixel was written through the DIB's bits, not through GDI**:
        // flush before the blend reads it (the same step `blend` takes).
        let _ = GdiFlush();
        let src = CreateCompatibleDC(Some(dc));
        let old = SelectObject(src, bmp.into());
        let how = BLENDFUNCTION {
            BlendOp: AC_SRC_OVER as u8,
            BlendFlags: 0,
            SourceConstantAlpha: 255,
            AlphaFormat: AC_SRC_ALPHA as u8,
        };
        let drawn = AlphaBlend(dc, rect.left, rect.top, w, h, src, 0, 0, 1, 1, how);
        if !drawn.as_bool() {
            // **A highlight that silently vanished is a defect nobody can
            // report**: say it once, with the colour and the rectangle
            // (task 2978).
            use std::sync::atomic::{AtomicBool, Ordering};
            static SAID: AtomicBool = AtomicBool::new(false);
            if !SAID.swap(true, Ordering::Relaxed) {
                // absence: depends -- said once per process: after the first
                // refusal its silence means the person was already told, not
                // that the highlight was drawn again.
                // process-wide: fill_rgba is handed a device context and one
                // rectangle, not a window; the rectangle is in the line, and
                // the caller's frame never reaches this helper.
                plogf!(
                    "[paint] fill_rgba: AlphaBlend refused rgba({},{},{},{}) at ({},{}-{},{}) -- the highlight is not drawn (said once)",
                    colour.r,
                    colour.g,
                    colour.b,
                    colour.a,
                    rect.left,
                    rect.top,
                    rect.right,
                    rect.bottom
                );
            }
        }
        SelectObject(src, old);
        let _ = DeleteDC(src);
        let _ = DeleteObject(bmp.into());
    }
}

/// Points to device pixels, from an origin in pixels.
#[derive(Clone, Copy)]
struct Px {
    scale: f64,
    ox: i32,
    oy: i32,
}

impl Px {
    fn len(&self, v: f64) -> i32 {
        (v * self.scale).round() as i32
    }
    fn rect(&self, r: Rect) -> RECT {
        let left = self.ox + self.len(r.x);
        let top = self.oy + self.len(r.y);
        RECT { left, top, right: self.ox + self.len(r.x + r.w), bottom: self.oy + self.len(r.y + r.h) }
    }
}

/// The fonts one paint uses, made as they are asked for and deleted when it
/// ends.
struct Fonts {
    dpi: i32,
    made: Vec<((i32, i32, bool), HFONT)>,
}

impl Fonts {
    fn get(&mut self, style: &Style) -> HFONT {
        let mono = match style.face {
            Face::Ui => false,
            Face::Mono => true,
        };
        let key = (style.size.round() as i32, style.weight.round() as i32, mono);
        if let Some((_, f)) = self.made.iter().find(|(k, _)| *k == key) {
            return *f;
        }
        // `uifont::make` never goes below the system's menu font at this
        // DPI, whatever size is asked for.
        let face = if mono { crate::uifont::mono_face() } else { crate::uifont::ui_face() };
        let f = crate::uifont::make(self.dpi, key.0, key.1, face);
        self.made.push((key, f));
        f
    }
}

impl Drop for Fonts {
    fn drop(&mut self) {
        for (_, f) in self.made.drain(..) {
            unsafe {
                let _ = DeleteObject(f.into());
            }
        }
    }
}

fn paint(hwnd: HWND) {
    // Before the paint begins: the performance page's timer started or
    // stopped for what is in front now, and its first answer asked for.
    perf_sync(hwnd);
    tasks_sync(hwnd);
    workdirs_sync(hwnd);
    chat_sync(hwnd);
    let mut ps = PAINTSTRUCT::default();
    let hdc = unsafe { BeginPaint(hwnd, &mut ps) };
    let mut rc = RECT::default();
    unsafe {
        let _ = GetClientRect(hwnd, &mut rc);
    }
    if rc.right <= 0 || rc.bottom <= 0 {
        let _ = unsafe { EndPaint(hwnd, &ps) };
        return;
    }
    // A brief whose group is gone -- renamed, deleted, archived -- closes.
    let gone = NOTE.with(|n| n.borrow().as_ref().map(|f| f.group.clone())).filter(|group| {
        source::with(|data| match data {
            Data::Ready(r) => r.list.row(group).is_none(),
            Data::NotYet => false,
            Data::Unreadable(_) => false,
        })
    });
    if gone.is_some() {
        close_note(hwnd);
    }
    let g = geometry(hwnd);
    let theme = look::theme(dark(hwnd));
    let selected = selection();
    // A selection not made by `select` -- the core's, a screen reader's --
    // is brought into sight here; and a list grown shorter keeps the rows
    // scrolled no further than they can be.
    source::with(|data| {
        if let Data::Ready(r) = data {
            let at = list_layout(hwnd, &r.list, g.room.panel.h);
            SCROLLED.with(|s| s.set(at.scrolled));
            // Again when the selection has moved in the list without being
            // changed (task 1664: a group made above it pushed it down).
            let now = at.sight_key(selected.as_deref());
            if REVEALED.with(|r| *r.borrow() != now) {
                reveal(hwnd, &at, selected.as_deref());
            }
        }
    });
    let t = source::clock();
    let translate = |s: &str| tr(s);
    let detail = detail();
    let in_terminal = crate::tabs::keyboard_in_lent(unsafe { GetAncestor(hwnd, GA_ROOT) });
    // Whether a new group is being named, and why the name made none.
    let naming: Option<Option<String>> = NAMING.with(|n| n.borrow().as_ref().map(|f| f.refusal.clone()));
    let fix_refusal: Option<(String, String)> = FIX_REFUSAL.with(|f| f.borrow().clone());
    let fix_refusal = fix_refusal.as_ref().map(|(row, why)| (row.as_str(), why.as_str()));
    let offered = start_scene(&g, theme);

    // Everything is drawn once, into memory, and blitted: the chip's slide
    // repaints sixty times a second.
    unsafe {
        let mem = CreateCompatibleDC(Some(hdc));
        let bmp = CreateCompatibleBitmap(hdc, rc.right, rc.bottom);
        let old = SelectObject(mem, bmp.into());
        SetBkMode(mem, TRANSPARENT);
        fill_rect(mem, &rc, theme.window_base);
        let mut fonts = Fonts { dpi: (g.scale * 96.0).round() as i32, made: Vec::new() };

        // The list panel.
        let at = Px { scale: g.scale, ox: (g.room.panel.x * g.scale).round() as i32, oy: (g.room.panel.y * g.scale).round() as i32 };
        // With no list to draw there are no rows to tell a client about.
        let readable = source::with(|data| match data {
            Data::Ready(_) => true,
            Data::NotYet => false,
            Data::Unreadable(_) => false,
        });
        if !readable {
            if let Ok(mut rows) = UIA_ROWS.lock() {
                rows.clear();
            }
        }
        // What shows through the chip while it slides, and the chip's box.
        let mut under_chip: Option<(RECT, Vec<Item>)> = None;
        let (items, right, page_rect) = source::with(|data| match data {
            Data::Ready(r) => {
                let list: &List = &r.list;
                let lay = list_layout(hwnd, list, g.room.panel.h);
                // Which cards are wholly on screen, for where the person is
                // (task 1505). Told to the core after the paint.
                if let Ok(mut cards) = CARDS.lock() {
                    *cards = polter_control_room::alert::in_sight(&lay);
                }
                let (chip, lift, sliding) = chip_now(&lay, selected.as_deref());
                let window = crate::tabs::window(GetAncestor(hwnd, GA_ROOT)).map(|w| polter_control_room::rules::key(w.id));
                // By the row's identity: a group's name, or the row of a
                // terminal that is in no group.
                let pulsing = pulse::pulsing_row_id(&r.snapshot.pulses, window.as_deref(), None);
                let pulsing = pulsing.as_deref();
                // Whether a group is being named is the same in both passes:
                // the field's outline and what says why a name made no
                // group do not change while the chip is on its way.
                let naming_view = naming.as_ref().map(|refusal| scene::Naming { refusal: refusal.as_deref() });
                // On its way the chip is on no row: outside it nothing reads
                // as selected, and what does is drawn through its outline
                // below.
                let lit = if sliding { Lit::Nobody } else { Lit::Selection };
                let view = View { theme, scale: g.scale, selection: selected.as_deref(), lit, chip, lift, pulsing, naming: naming_view, fix_refusal };
                if sliding {
                    if let Some(chip) = chip {
                        let inside =
                            View { theme, scale: g.scale, selection: selected.as_deref(), lit: Lit::Every, chip: Some(chip), lift, pulsing, naming: naming_view, fix_refusal };
                        under_chip = Some((at.rect(chip), scene::build(list, &lay, &inside, &translate)));
                    }
                }
                let row = selected.as_deref().and_then(|id| list.row(id));
                // What a UI Automation client is told, from the same list and
                // the same layout this paint draws.
                let spoken: Vec<UiaRow> = list
                    .rows()
                    .filter_map(|r| {
                        let row = lay.chip(Some(&r.id))?;
                        // Only the part in the list's room.
                        let (top, bottom) = (row.y.max(lay.viewport.y), (row.y + row.h).min(lay.viewport.y + lay.viewport.h));
                        let rc = at.rect(Rect { y: top, h: (bottom - top).max(0.0), ..row });
                        Some(UiaRow {
                            group: r.id.clone(),
                            name: scene::spoken(r, &translate),
                            selected: selected.as_deref() == Some(r.id.as_str()),
                            rect: (rc.left, rc.top, rc.right, rc.bottom),
                            offscreen: bottom <= top,
                        })
                    })
                    .collect();
                if let Ok(mut rows) = UIA_ROWS.lock() {
                    *rows = spoken;
                }
                let mut items = scene::build(list, &lay, &view, &translate);
                // What the list draws besides its rows (task 1661).
                let under: Vec<(String, scene::UnderLine)> = UNDER.with(|u| u.borrow().iter().map(|(id, line, _)| (id.clone(), line.clone())).collect());
                let open = ARCHIVED_OPEN.with(|o| o.get());
                items.extend(scene::build_extras(list, &lay, &view, &under, open, crate::projects_ui::local_offset() * 1000, &translate));
                // The allowance block at the panel's bottom (task 1755).
                items.extend(scene::build_quota(list, &lay, &view, crate::projects_ui::local_offset() * 1000, &translate));
                let band = notice_band(hwnd, g.room.right.w, g.scale, theme);
                let paged = right_paged(hwnd, &g, &detail, row, &r.snapshot, theme, in_terminal, &translate, band.as_ref());
                (items, paged.right, paged.page)
            }
            Data::NotYet => (
                scene::build_message(side::WIDTH, g.room.panel.h, theme, g.scale, tr(scene::msg::NOT_YET)),
                scene::build_right(&detail, None, g.room.right.w, g.room.right.h, theme, g.scale, in_terminal, &translate),
                None,
            ),
            Data::Unreadable(why) => (
                scene::build_message(
                    side::WIDTH,
                    g.room.panel.h,
                    theme,
                    g.scale,
                    list::fill(&tr(scene::msg::UNREADABLE), why),
                ),
                scene::build_right(&detail, None, g.room.right.w, g.room.right.h, theme, g.scale, in_terminal, &translate),
                None,
            ),
        });
        paint_items(mem, at, &items, &mut fonts, t);
        if let Some((box_, inside)) = &under_chip {
            // The same panel with every row written as selected, drawn only
            // where the chip is: the chip's edge is the line between the
            // two ways of writing a row.
            let r = at.len(look::radius::ROW) * 2;
            let outline = CreateRoundRectRgn(box_.left, box_.top, box_.right + 1, box_.bottom + 1, r, r);
            if !outline.is_invalid() {
                let saved = SaveDC(mem);
                SelectClipRgn(mem, Some(outline));
                paint_items(mem, at, inside, &mut fonts, t);
                let _ = RestoreDC(mem, saved);
                let _ = DeleteObject(outline.into());
            }
        }
        if scene::moves(&items) {
            source::wants_ticks();
        }

        // The group's brief, at the right, when it is being edited.
        if let (Some(r), Some(note)) = (g.room.note, note_scene(hwnd, &g, theme)) {
            let at = Px { scale: g.scale, ox: (r.x * g.scale).round() as i32, oy: (r.y * g.scale).round() as i32 };
            paint_items(mem, at, &note.items, &mut fonts, t);
        }
        // The right side.
        if g.room.right.w <= 0.0 || page_rect.is_none() {
            web_debugger_place(hwnd, None);
        }
        if g.room.right.w > 0.0 {
            let at = Px { scale: g.scale, ox: (g.room.right.x * g.scale).round() as i32, oy: (g.room.right.y * g.scale).round() as i32 };
            // Somewhere else, and its last frame here was kept: the side's
            // own frame, then the frosted picture inside it, then the words
            // over that (task 1758). Otherwise the side as it always was.
            let frosted = match (right.press, right.items.first()) {
                (Some((place, _)), Some(first @ Item::Round { radius, .. })) => {
                    paint_items(mem, at, std::slice::from_ref(first), &mut fonts, t);
                    let px = at.rect(place);
                    let r = at.len(*radius) * 2;
                    let clip = CreateRoundRectRgn(px.left, px.top, px.right + 1, px.bottom + 1, r, r);
                    let drawn = crate::elsewhere_frame::paint(mem, px, clip, &detail, theme.terminal_background, words_box(mem, at, &right.items));
                    if !clip.is_invalid() {
                        let _ = DeleteObject(clip.into());
                    }
                    drawn
                }
                _ => false,
            };
            if frosted {
                paint_items(mem, at, &right.items[1..], &mut fonts, t);
            } else {
                paint_items(mem, at, &right.items, &mut fonts, t);
            }
            // The cross on the line saying a project was made, drawn as
            // every cross this host has (task 1714).
            if let Some(band) = notice_band(hwnd, g.room.right.w, g.scale, theme) {
                let (ox, oy, _) = scene::notice_origin(g.room.right.w);
                if let Some((c, _)) = band.presses.iter().find(|(_, p)| *p == polter_control_room::project_notice::Press::Close) {
                    let r = at.rect(polter_control_room::layout::Rect { x: c.x + ox, y: c.y + oy, ..*c });
                    crate::strip::draw_cross(mem, r, rgb(theme.text_secondary), g.scale);
                }
            }
            // Under the sentence of a group with no supervisor: what
            // starting one offers.
            paint_items(mem, at, &offered.items, &mut fonts, t);
            // The page in front, when it is one the panel draws (task 2015).
            if let Some(page) = page_rect {
                paint_perf(mem, at, page, theme);
                paint_tasks(hwnd, mem, at, page, theme);
                paint_workdirs(hwnd, mem, at, page, theme);
            }
            // While the last session is looked for, its spinner turns
            // (task 1741).
            if scene::moves(&offered.items) {
                source::wants_ticks();
            }
            // Why it was not found, on hover (task 1741); none, and the
            // tooltip that was there goes.
            let tips: Vec<(RECT, String)> = offered.tip.iter().filter(|(_, text)| scene::draws(text)).map(|(r, text)| (at.rect(*r), text.clone())).collect();
            crate::strip::set_tips(hwnd, crate::strip::Tips::ControlRoom, tips);
        }

        drop(fonts);
        // Once a panel: the last thing a paint does before it is on screen.
        // A panel that opened and never says this died drawing (task 1439
        // had nothing after `opened as`, and four runs to learn that much).
        // absence: depends -- after an `opened as` with no line of this
        // kind, the panel never finished a paint; on any later paint of the
        // same panel the silence is only "not the first".
        if !PAINTED.swap(true, Ordering::AcqRel) {
            wlogf!(
                GetAncestor(hwnd, GA_ROOT),
                "[control-room] first paint drawn: {} item(s) in the list, {} on the right, {}x{}",
                items.len(),
                right.items.len(),
                rc.right,
                rc.bottom
            );
        }
        let _ = BitBlt(hdc, 0, 0, rc.right, rc.bottom, Some(mem), 0, 0, SRCCOPY);
        SelectObject(mem, old);
        let _ = DeleteObject(bmp.into());
        let _ = DeleteDC(mem);
        let _ = EndPaint(hwnd, &ps);
    }
    report_presence(hwnd);
}

// ------------------------------------------------------- where the person is

/// The cards wholly on screen at the last paint (`alert::in_sight`).
static CARDS: Mutex<Vec<String>> = Mutex::new(Vec::new());
/// What the core was last told, so the same is not said twice.
static PRESENCE: Mutex<Option<polter_control_room::alert::Reporter>> = Mutex::new(None);

/// A window came to the front or left it: the control room may have come
/// into the person's sight or gone out of it. Posted; safe from anywhere on
/// the window thread, and nothing when there is no panel.
pub fn presence_may_have_changed() {
    // The question about a group's project waits for the person to be in
    // front of it (task 1714).
    crate::project_link_ui::soon();
    let panel = PANEL.load(Ordering::Acquire);
    if panel != 0 {
        let _ = unsafe { PostMessageW(Some(HWND(panel as *mut c_void)), WM_ROOM_PRESENCE, WPARAM(0), LPARAM(0)) };
    }
}

/// Tell the core whether the control room is in front and which cards are
/// on screen in it, when that changed (`ghostty_app_control_presence`): its
/// notifications are not sent about a card the person can see. "In front"
/// is this panel's window being the foreground one -- per window, not per
/// application.
fn report_presence(hwnd: HWND) {
    let front = in_front(hwnd);
    let cards = if front { CARDS.lock().map(|c| c.clone()).unwrap_or_default() } else { Vec::new() };
    say_presence(polter_control_room::alert::Presence { in_front: front, cards });
}

fn say_presence(now: polter_control_room::alert::Presence) {
    let json = match PRESENCE.lock() {
        Ok(mut p) => p.get_or_insert_with(Default::default).report(now),
        Err(_) => return,
    };
    let Some(json) = json else { return };
    // Only when it changed (`alert::Reporter`). The line a notification
    // decision can be checked against: on the Mac this was never true and
    // nothing said so (task 1531).
    // process-wide: the control room is one per process
    crate::plogf!("[control-room] presence {json}");
    let Some(api) = crate::api_opt() else { return };
    let app = crate::app_opt();
    if app.is_null() {
        return;
    }
    let mut err = [0u8; 64];
    let ok = unsafe { (api.app_control_presence)(app, json.as_ptr(), json.len(), err.as_mut_ptr(), err.len()) };
    if !ok {
        let end = err.iter().position(|&b| b == 0).unwrap_or(err.len());
        // process-wide: the control room is one per process
        crate::plogf!("[control-room] presence refused: {}", String::from_utf8_lossy(&err[..end]));
    }
}

/// Paint a scene that is not the control room's own: the frames round the
/// panes of a split tab (`pane_frames.rs`), into `dc`, with the scene's
/// origin at `ox, oy` in its pixels. Here because this file is the one
/// place words are handed to the system (`draw_text`).
///
/// # Safety
/// `dc` must be a live device context.
pub(crate) unsafe fn paint_scene(dc: HDC, scale: f64, ox: i32, oy: i32, items: &[Item]) {
    let mut fonts = Fonts { dpi: (scale * 96.0).round() as i32, made: Vec::new() };
    unsafe {
        SetBkMode(dc, TRANSPARENT);
        paint_items(dc, Px { scale, ox, oy }, items, &mut fonts, source::clock());
    }
}

unsafe fn fill_rect(dc: HDC, r: &RECT, color: Rgba) {
    unsafe {
        let brush = CreateSolidBrush(rgb(color));
        FillRect(dc, r, brush);
        let _ = DeleteObject(brush.into());
    }
}

unsafe fn paint_items(dc: HDC, at: Px, items: &[Item], fonts: &mut Fonts, t: f64) {
    for item in items {
        match item {
            Item::Fill { rect, color } => {
                let mut r = at.rect(*rect);
                // A line thinner than a pixel is still a pixel.
                r.bottom = r.bottom.max(r.top + 1);
                unsafe { fill_rect(dc, &r, *color) };
            }
            Item::Round { rect, radius, color, edge } => unsafe {
                round(dc, at.rect(*rect), at.len(*radius), *color, *edge)
            },
            Item::Text { rect, text, style, align } => unsafe {
                let r = at.rect(*rect);
                let how = match align {
                    Align::Left => DT_LEFT,
                    Align::Right => DT_RIGHT,
                    Align::Centre => DT_CENTER,
                };
                draw_text(dc, fonts.get(style), style.color, text, r, how | DT_SINGLELINE | DT_VCENTER | DT_END_ELLIPSIS | DT_NOPREFIX);
            },
            Item::Line { rect, parts } => unsafe { paint_line(dc, at, at.rect(*rect), parts, fonts, t) },
            // In pairs: a rect saves the clip there is and narrows it, none
            // puts the saved one back -- so a clip a caller set round all of
            // this (the chip's outline) stays.
            Item::Clip { rect: Some(rect) } => unsafe {
                let r = at.rect(*rect);
                SaveDC(dc);
                IntersectClipRect(dc, r.left, r.top, r.right, r.bottom);
            },
            Item::Clip { rect: None } => unsafe {
                let _ = RestoreDC(dc, -1);
            },
            // Running text, a line at a time: GDI's own wrapping sets lines
            // at the font's height, and the row was laid out at the
            // design's (`ASK_LINE_HEIGHT`). Where the lines break is
            // `layout::block_lines`, with this font's own measurement --
            // the same one the row's height came from (`list_layout`).
            Item::Block { rect, text, style, lines } => unsafe {
                let r = at.rect(*rect);
                let font = fonts.get(style);
                let width = r.right - r.left;
                let shown = layout::block_lines(text, *lines, &|s| fit_chars(dc, font, s, width));
                let each = (r.bottom - r.top) / (*lines).max(1) as i32;
                for (i, line) in shown.iter().enumerate() {
                    let top = r.top + i as i32 * each;
                    let box_ = RECT { left: r.left, top, right: r.right, bottom: top + each };
                    // Only the last can be longer than the box: it carries
                    // everything that did not fit, and is cut at its end.
                    draw_text(dc, font, style.color, line, box_, DT_LEFT | DT_SINGLELINE | DT_VCENTER | DT_END_ELLIPSIS | DT_NOPREFIX);
                }
            },
        }
    }
}

/// The one place this file hands words to the system to be drawn.
///
/// **Words that are not there are not handed over** -- `scene::draws`. The
/// call takes a counted slice, an empty string is a count of 0 and a pointer
/// to nothing, and `USER32` on Windows 11 build 26200 reads through that
/// pointer: an access violation inside `USER32.dll`, in the middle of
/// `WM_PAINT`, with nothing in the log after the line that opened the panel.
/// That is how the control room died on its first real machine (task 1439,
/// four openings out of four), as soon as a row had a status the core gives
/// no word for, or a wait it gives no reason for. The screenshot overlay
/// died of the same thing before it (task 1199, `shot.rs`).
///
/// `windows/tools/control-room-hands-user32-no-empty-text.py` holds this
/// file to it: `DrawTextW` and `GetTextExtentPoint32W` appear here and in
/// `text_width`, behind the question, and nowhere else.
unsafe fn draw_text(dc: HDC, font: HFONT, color: Rgba, text: &str, mut r: RECT, how: DRAW_TEXT_FORMAT) {
    if !scene::draws(text) {
        return;
    }
    unsafe {
        let old = SelectObject(dc, font.into());
        SetTextColor(dc, rgb(color));
        let mut wide: Vec<u16> = text.encode_utf16().collect();
        crate::gdi_text::draw_text_w(dc, &mut wide, &mut r, how);
        SelectObject(dc, old);
    }
}

/// How many characters from the start of `text` fit in `width` pixels of
/// `font`. Nothing is asked about nothing (`draw_text`).
unsafe fn fit_chars(dc: HDC, font: HFONT, text: &str, width: i32) -> usize {
    if !scene::draws(text) {
        return 0;
    }
    unsafe {
        let old = SelectObject(dc, font.into());
        let wide: Vec<u16> = text.encode_utf16().collect();
        let mut fit = 0i32;
        let mut size = SIZE::default();
        // A pointer and a count, as everywhere here: `text` is not empty
        // (asked above), so the pointer is to something.
        let _ = crate::gdi_text::get_text_extent_ex_point_w(dc, &wide, width.max(0), Some(&mut fit), None, &mut size);
        SelectObject(dc, old);
        // The answer is in UTF-16 units; the question was in characters.
        let mut units = 0usize;
        let mut chars = 0usize;
        for c in text.chars() {
            units += c.len_utf16();
            if units > fit.max(0) as usize {
                break;
            }
            chars += 1;
        }
        chars
    }
}

/// The list's layout, with what each waiting row waits on measured in the
/// fonts it will be drawn in, at this window's scale: how many lines a step
/// takes is how many `layout::wrap` makes of it with `fit_chars`. **Every
/// place that needs the layout asks here** -- the paint, the slide's two
/// ends, the click, the rows a screen reader is told -- so that they agree
/// about how high a row is.
fn list_layout(hwnd: HWND, list: &List, height: f64) -> ListLayout {
    let scale = unsafe { GetDpiForWindow(hwnd) }.max(96) as f64 / 96.0;
    let width = (layout::ask_width() * scale).round() as i32;
    let mut fonts = Fonts { dpi: (scale * 96.0).round() as i32, made: Vec::new() };
    let face = |code: bool| Style {
        size: look::font::BODY,
        weight: look::font::WEIGHT_BODY,
        face: if code { Face::Mono } else { Face::Ui },
        color: Rgba { r: 0, g: 0, b: 0, a: 1.0 },
    };
    let (ui, mono) = (fonts.get(&face(false)), fonts.get(&face(true)));
    unsafe {
        let dc = GetDC(Some(hwnd));
        let extras = layout::Extras {
            lines_under: UNDER.with(|u| u.borrow().iter().map(|(id, _, _)| id.clone()).collect()),
            archived: list.archived.iter().map(|a| a.name.clone()).collect(),
            archived_open: ARCHIVED_OPEN.with(|o| o.get()),
        };
        let lay = ListLayout::measured_with(
            list,
            height,
            &|text, code| {
                let font = if code { mono } else { ui };
                layout::wrap(text, &|s| fit_chars(dc, font, s, width)).len()
            },
            &extras,
        );
        ReleaseDC(Some(hwnd), dc);
        lay.scrolled_to(SCROLLED.with(|s| s.get()))
    }
}

/// How wide `text` is in `font`. Nothing is as wide as nothing, and is not
/// asked about (`draw_text`).
pub(crate) unsafe fn text_width(dc: HDC, font: HFONT, text: &str) -> i32 {
    if !scene::draws(text) {
        return 0;
    }
    unsafe {
        let old = SelectObject(dc, font.into());
        let wide: Vec<u16> = text.encode_utf16().collect();
        let mut size = SIZE::default();
        let _ = crate::gdi_text::get_text_extent_point32_w(dc, &wide, &mut size);
        SelectObject(dc, old);
        size.cx
    }
}

/// How wide each of `words` is in points, in the font its style names at
/// `scale`: what a stack's strip measures its tabs by (task 1583,
/// `pane_frames`), with the fonts the scene painter draws them in.
pub(crate) unsafe fn measure_words(dc: HDC, scale: f64, words: &[(&str, Style)]) -> Vec<f64> {
    let mut fonts = Fonts { dpi: (scale * 96.0).round() as i32, made: Vec::new() };
    words
        .iter()
        .map(|(text, style)| unsafe { text_width(dc, fonts.get(style), text) } as f64 / scale.max(0.1))
        .collect()
}

unsafe fn part_width(dc: HDC, at: Px, part: &Part, fonts: &mut Fonts) -> i32 {
    match &part.piece {
        Piece::Words { text, style } => unsafe { text_width(dc, fonts.get(style), text) },
        Piece::Glyph { size, .. } => at.len(*size),
        Piece::Held { size, .. } | Piece::Mark { size, .. } => at.len(*size),
        Piece::Bar { width, .. } => at.len(*width),
        Piece::Badge { text, style, .. } => badge_widths(at, if text.is_empty() { None } else { Some(unsafe { text_width(dc, fonts.get(style), text) }) }).0,
    }
}

/// How wide a badge is with its word and with its mark alone
/// (`Piece::Badge`), when the word measures `word` pixels. A badge with no
/// word -- an ordinary terminal's dot (task 1700) -- is its mark alone both
/// ways.
fn badge_widths(at: Px, word: Option<i32>) -> (i32, i32) {
    use polter_control_room::look::supervisor_badge as b;
    let lead = at.len(b::PADDING_LEADING);
    let mark = at.len(side::GLYPH);
    let alone = 2 * lead + mark;
    match word {
        Some(word) => (lead + mark + at.len(b::MARK_WORD_GAP) + word + at.len(b::PADDING_TRAILING), alone),
        None => (alone, alone),
    }
}

unsafe fn paint_piece(dc: HDC, at: Px, piece: &Piece, r: RECT, fonts: &mut Fonts, t: f64, ellipsis: bool) {
    match piece {
        Piece::Words { text, style } => unsafe {
            let cut = if ellipsis { DT_END_ELLIPSIS } else { DT_NOCLIP };
            draw_text(dc, fonts.get(style), style.color, text, r, DT_LEFT | DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX | cut);
        },
        Piece::Glyph { shown, color, size, pulses } => {
            let side = at.len(*size);
            let top = r.top + (r.bottom - r.top - side) / 2;
            let opacity = if *pulses && source::animations_on() { pulse::opacity(t) } else { 1.0 };
            unsafe { draw_glyph(dc, r.left, top, side, *shown, *color, opacity) };
        }
        // A terminal the person is holding: two bars, in the box a status
        // glyph has. It does not move.
        Piece::Held { color, size } => {
            let side = at.len(*size);
            let top = r.top + (r.bottom - r.top - side) / 2;
            unsafe { draw_shapes(dc, r.left, top, side, &glyph::held(), *color, 1.0) };
        }
        Piece::Mark { mark, color, size } => {
            let side = at.len(*size);
            let top = r.top + (r.bottom - r.top - side) / 2;
            unsafe { draw_shapes(dc, r.left, top, side, &glyph::mark(*mark), *color, 1.0) };
        }
        // A name not read yet (task 1741): a bar where it will be.
        Piece::Bar { color, width, height } => {
            let (w, h) = (at.len(*width), at.len(*height));
            let top = r.top + (r.bottom - r.top - h) / 2;
            let bar = RECT { left: r.left, top, right: r.left + w.min(r.right - r.left), bottom: top + h };
            unsafe { round(dc, bar, h / 2, *color, None) };
        }
        // A badge (tasks 1692, 1700): the supervisor's flag or a coloured
        // pane's dot, and the word, on the colour's ground, round at both
        // ends. Given less than all of it -- `place_line` cuts a leading part
        // only past the end of the line -- the mark alone, and nothing when
        // that does not fit either.
        Piece::Badge { mark: shape, text, style, ground } => {
            use polter_control_room::look::supervisor_badge as b;
            let font = fonts.get(style);
            let (whole, flag) = badge_widths(at, if text.is_empty() { None } else { Some(unsafe { text_width(dc, font, text) }) });
            let room = r.right - r.left;
            let (w, word) = if room >= whole {
                (whole, !text.is_empty())
            } else if room >= flag {
                (flag, false)
            } else {
                return;
            };
            let h = at.len(b::HEIGHT);
            let top = r.top + (r.bottom - r.top - h) / 2;
            let lead = at.len(b::PADDING_LEADING);
            let mark = at.len(side::GLYPH);
            unsafe {
                round(dc, RECT { left: r.left, top, right: r.left + w, bottom: top + h }, h / 2, *ground, None);
                draw_shapes(dc, r.left + lead, top + (h - mark) / 2, mark, &glyph::mark(*shape), style.color, 1.0);
                if word {
                    let from = r.left + lead + mark + at.len(b::MARK_WORD_GAP);
                    let to = RECT { left: from, top, right: r.left + w, bottom: top + h };
                    draw_text(dc, font, style.color, text, to, DT_LEFT | DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX | DT_NOCLIP);
                }
            }
        }
    }
}

/// One line of parts. Where each goes, and which of them gives way when
/// they do not all fit, is `scene::place_line`, which is tested; this
/// measures the words and paints.
unsafe fn paint_line(dc: HDC, at: Px, r: RECT, parts: &[Part], fonts: &mut Fonts, t: f64) {
    let measured: Vec<(Side, i32, i32)> = parts.iter().map(|p| (p.side, at.len(p.gap), unsafe { part_width(dc, at, p, fonts) })).collect();
    for (part, placed) in parts.iter().zip(scene::place_line(r.left, r.right, &measured)) {
        let Some(placed) = placed else { continue };
        let box_ = RECT { left: placed.left, top: r.top, right: placed.right, bottom: r.bottom };
        unsafe { paint_piece(dc, at, &part.piece, box_, fonts, t, placed.cut) };
    }
}

/// A rounded rectangle. A small one is drawn with soft corners; a large one
/// (the panel itself) with GDI's own, because a mask that size is tens of
/// megabytes a paint and its corners sit on a ground nearly its own colour.
pub(crate) unsafe fn round(dc: HDC, r: RECT, radius: i32, color: Rgba, edge: Option<Rgba>) {
    let (w, h) = (r.right - r.left, r.bottom - r.top);
    if w <= 0 || h <= 0 {
        return;
    }
    const SOFT_LIMIT: i64 = 400_000;
    if (w as i64) * (h as i64) > SOFT_LIMIT {
        unsafe {
            let pen = CreatePen(PS_SOLID, 1, rgb(edge.unwrap_or(color)));
            let brush = CreateSolidBrush(rgb(color));
            let old_pen = SelectObject(dc, pen.into());
            let old_brush = SelectObject(dc, brush.into());
            let _ = RoundRect(dc, r.left, r.top, r.right, r.bottom, radius * 2, radius * 2);
            SelectObject(dc, old_pen);
            SelectObject(dc, old_brush);
            let _ = DeleteObject(pen.into());
            let _ = DeleteObject(brush.into());
        }
        return;
    }
    let d = radius * 2 * SS;
    unsafe {
        if let Some(edge) = edge {
            // The fill, one device pixel in; the edge, a ring around it.
            // **Not the edge as the whole shape with the fill over it**: a
            // fill that is not opaque -- an old number's allowance bar is
            // `line`, white at 15% -- let the edge through, and the outline
            // came out a solid grey bar (0x1b95 on 59dcb1462, #1755).
            let inner = ((radius - 1).max(0)) * 2 * SS;
            blend(dc, r.left, r.top, w, h, color, 1.0, &|m| {
                let _ = RoundRect(m, SS, SS, (w - 1) * SS + 1, (h - 1) * SS + 1, inner, inner);
            });
            blend(dc, r.left, r.top, w, h, edge, 1.0, &|m| {
                let _ = RoundRect(m, 0, 0, w * SS + 1, h * SS + 1, d, d);
                let old = SelectObject(m, GetStockObject(BLACK_BRUSH));
                let _ = RoundRect(m, SS, SS, (w - 1) * SS + 1, (h - 1) * SS + 1, inner, inner);
                SelectObject(m, old);
            });
        } else {
            blend(dc, r.left, r.top, w, h, color, 1.0, &|m| {
                let _ = RoundRect(m, 0, 0, w * SS + 1, h * SS + 1, d, d);
            });
        }
    }
}

/// One status glyph, in a square `side` pixels across with its top left at
/// `x, y`. Also what a window tab draws (`strip.rs`).
///
/// # Safety
/// `dc` must be a live device context.
pub unsafe fn draw_glyph(dc: HDC, x: i32, y: i32, side: i32, shown: Shown, color: Rgba, opacity: f64) {
    let spin = if source::animations_on() { pulse::spin_step(source::clock()) } else { 0 };
    unsafe { draw_shapes(dc, x, y, side, &glyph::shapes(shown, spin), color, opacity) };
}

/// Shapes on the status glyphs' artboard, in a square `side` pixels across
/// with its top left at `x, y`.
pub(crate) unsafe fn draw_shapes(dc: HDC, x: i32, y: i32, side: i32, shapes: &[glyph::Shape], color: Rgba, opacity: f64) {
    if shapes.is_empty() || side <= 0 {
        return;
    }
    let unit = (side * SS) as f64 / status::ARTBOARD;
    let u = |v: f64| (v * unit).round() as i32;
    unsafe {
        blend(dc, x, y, side, side, color, opacity, &|m| {
            for shape in shapes {
                let level = (shape.level.clamp(0.0, 1.0) * 255.0).round() as u32;
                let brush = CreateSolidBrush(COLORREF(level | (level << 8) | (level << 16)));
                let old = SelectObject(m, brush.into());
                match &shape.outline {
                    Outline::Polygon(points) => {
                        let pts: Vec<POINT> = points.iter().map(|(px, py)| POINT { x: u(*px), y: u(*py) }).collect();
                        let _ = Polygon(m, &pts);
                    }
                    Outline::RoundRect(rx, ry, rw, rh, rr) => {
                        let _ = RoundRect(m, u(*rx), u(*ry), u(rx + rw) + 1, u(ry + rh) + 1, u(*rr * 2.0), u(*rr * 2.0));
                    }
                    Outline::Ellipse(ex, ey, ew, eh) => {
                        let _ = Ellipse(m, u(*ex), u(*ey), u(ex + ew) + 1, u(ey + eh) + 1);
                    }
                }
                SelectObject(m, old);
                let _ = DeleteObject(brush.into());
            }
        });
    }
}

unsafe fn dib(w: i32, h: i32) -> Option<(HBITMAP, *mut u32)> {
    let info = BITMAPINFO {
        bmiHeader: BITMAPINFOHEADER {
            biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
            biWidth: w,
            // Top down, so row 0 is the top row.
            biHeight: -h,
            biPlanes: 1,
            biBitCount: 32,
            biCompression: BI_RGB.0,
            ..Default::default()
        },
        ..Default::default()
    };
    let mut bits: *mut c_void = std::ptr::null_mut();
    let bmp = unsafe { CreateDIBSection(None, &info, DIB_RGB_COLORS, &mut bits, None, 0) }.ok()?;
    if bits.is_null() {
        unsafe {
            let _ = DeleteObject(bmp.into());
        }
        return None;
    }
    Some((bmp, bits as *mut u32))
}

/// Lay `glow` on `dst` in `color` with screen (task 1796,
/// `polter_control_room::project_mark`), its top left at `(x, y)`: what is
/// there is read back, lit pixel by pixel and written again. **Not
/// `AlphaBlend`**: that is source-over, which darkens a light ground, and
/// the grey ring round v5's glow was a straight-alpha colour blended so.
/// Only what the clip lets through is written, so a glow drawn through the
/// chip's outline stays inside it.
pub(crate) unsafe fn screen_glow(dst: HDC, x: i32, y: i32, glow: &polter_control_room::project_mark::Glow, color: Rgba) {
    let n = glow.side as i32;
    if n <= 0 {
        return;
    }
    unsafe {
        let Some((bmp, bits)) = dib(n, n) else { return };
        let mdc = CreateCompatibleDC(None);
        let old = SelectObject(mdc, bmp.into());
        let _ = BitBlt(mdc, 0, 0, n, n, Some(dst), x, y, SRCCOPY);
        let _ = GdiFlush();
        let px = std::slice::from_raw_parts_mut(bits, (n * n) as usize);
        for py in 0..n as usize {
            for pxi in 0..n as usize {
                let a = glow.at(pxi, py);
                if a <= 0.0 {
                    continue;
                }
                let v = &mut px[py * n as usize + pxi];
                let bg = (((*v >> 16) & 0xff) as u8, ((*v >> 8) & 0xff) as u8, (*v & 0xff) as u8);
                let (r, g, b) = polter_control_room::project_mark::screen(bg, color, a);
                *v = ((r as u32) << 16) | ((g as u32) << 8) | b as u32;
            }
        }
        let _ = BitBlt(dst, x, y, n, n, Some(mdc), 0, 0, SRCCOPY);
        SelectObject(mdc, old);
        let _ = DeleteDC(mdc);
        let _ = DeleteObject(bmp.into());
    }
}

/// Lay a shape over `dst` in one colour, with soft edges.
///
/// `draw` paints the shape into a mask `SS` times larger each way, in
/// greys: white is all of the colour, black none. The mask is averaged down
/// to coverage and blended. The brush is whatever `draw` selects; the pen is
/// none, and the default brush is white.
unsafe fn blend(dst: HDC, x: i32, y: i32, w: i32, h: i32, color: Rgba, opacity: f64, draw: &dyn Fn(HDC)) {
    if w <= 0 || h <= 0 {
        return;
    }
    unsafe {
        let (mw, mh) = (w * SS, h * SS);
        let Some((mask, mask_bits)) = dib(mw, mh) else { return };
        let Some((out, out_bits)) = dib(w, h) else {
            let _ = DeleteObject(mask.into());
            return;
        };
        let mdc = CreateCompatibleDC(None);
        let old_mask = SelectObject(mdc, mask.into());
        let old_pen = SelectObject(mdc, GetStockObject(NULL_PEN));
        let old_brush = SelectObject(mdc, GetStockObject(WHITE_BRUSH));
        draw(mdc);
        let _ = GdiFlush();
        SelectObject(mdc, old_brush);
        SelectObject(mdc, old_pen);

        let m = std::slice::from_raw_parts(mask_bits as *const u32, (mw * mh) as usize);
        let o = std::slice::from_raw_parts_mut(out_bits, (w * h) as usize);
        let full = (SS * SS * 255) as f64;
        let amount = opacity.clamp(0.0, 1.0) * color.a.clamp(0.0, 1.0);
        for py in 0..h {
            for px in 0..w {
                let mut sum = 0u32;
                for sy in 0..SS {
                    let row = ((py * SS + sy) * mw + px * SS) as usize;
                    for sx in 0..SS as usize {
                        sum += m[row + sx] & 0xff;
                    }
                }
                let a = sum as f64 / full * amount;
                // Premultiplied, as `AlphaBlend` wants it.
                let ch = |c: u8| (c as f64 * a).round() as u32;
                o[(py * w + px) as usize] =
                    (((a * 255.0).round() as u32) << 24) | (ch(color.r) << 16) | (ch(color.g) << 8) | ch(color.b);
            }
        }

        let odc = CreateCompatibleDC(None);
        let old_out = SelectObject(odc, out.into());
        let how = BLENDFUNCTION { BlendOp: AC_SRC_OVER as u8, BlendFlags: 0, SourceConstantAlpha: 255, AlphaFormat: AC_SRC_ALPHA as u8 };
        let _ = AlphaBlend(dst, x, y, w, h, odc, 0, 0, w, h, how);
        SelectObject(odc, old_out);
        SelectObject(mdc, old_mask);
        let _ = DeleteDC(odc);
        let _ = DeleteDC(mdc);
        let _ = DeleteObject(out.into());
        let _ = DeleteObject(mask.into());
    }
}

/// The theme a window tab's glyph is drawn in. The strip is the same dark
/// colour whatever the system's setting, so it is the dark table's.
fn strip_theme() -> &'static Theme {
    look::theme(true)
}

/// Draw the status glyph of one window tab, ending at `right` in a strip
/// `sh` pixels high, and say where the tab's title must now end.
///
/// **What it draws is asked for, not worked out**: `tab_glyph` hands back
/// what `pulse::tab_status` and `pulse::draws_on_window_tab` said for this
/// tab of this window. A tab the snapshot does not list -- the control
/// room's own, or a terminal the core has not placed -- carries nothing,
/// and `right` comes back unchanged.
///
/// # Safety
/// `dc` must be a live device context.
pub unsafe fn draw_tab_glyph(dc: HDC, frame: HWND, tab: u64, showing: Option<u64>, right: i32, sh: i32, scale: f64) -> i32 {
    let Some(window) = crate::tabs::window(frame).map(|w| w.id) else {
        return right;
    };
    let Some((shown, pulses)) = source::tab_glyph(window, tab, showing) else {
        return right;
    };
    let side = (look::window_tab::GLYPH * scale).round() as i32;
    let left = right - side;
    let theme = strip_theme();
    let opacity = if pulses && source::animations_on() { pulse::opacity(source::clock()) } else { 1.0 };
    unsafe { draw_glyph(dc, left, (sh - side) / 2, side, shown, scene::glyph_color(theme, shown), opacity) };
    if scene::glyph_moves(shown, pulses) {
        source::wants_ticks();
    }
    left - (look::window_tab::COLUMN_GAP * scale).round() as i32
}

#[cfg(test)]
mod tests {
    use super::*;

    /// What `round` leaves on a ground of `ground`, read back pixel by
    /// pixel: the host's own drawing, through GDI, not the scene's items.
    fn painted(w: i32, h: i32, radius: i32, ground: (u8, u8, u8), color: Rgba, edge: Option<Rgba>) -> Vec<(u8, u8, u8)> {
        unsafe {
            let (bmp, bits) = dib(w, h).expect("a DIB");
            let px = std::slice::from_raw_parts_mut(bits, (w * h) as usize);
            px.fill(0xff00_0000 | (ground.0 as u32) << 16 | (ground.1 as u32) << 8 | ground.2 as u32);
            let dc = CreateCompatibleDC(None);
            let old = SelectObject(dc, bmp.into());
            round(dc, RECT { left: 0, top: 0, right: w, bottom: h }, radius, color, edge);
            let _ = GdiFlush();
            let out = px.iter().map(|p| ((p >> 16) as u8, (p >> 8) as u8, *p as u8)).collect();
            SelectObject(dc, old);
            let _ = DeleteDC(dc);
            let _ = DeleteObject(bmp.into());
            out
        }
    }

    fn near(a: (u8, u8, u8), b: (u8, u8, u8)) -> bool {
        [(a.0, b.0), (a.1, b.1), (a.2, b.2)].iter().all(|&(x, y)| (x as i32 - y as i32).abs() <= 3)
    }

    /// An old number's allowance bar (#1755): the dark theme's track
    /// (`404244`), a fill of white at 15% and a `95999C` edge. Inside the
    /// edge the track shows through the fill; it is not the edge's grey.
    /// 0x1b95 read `A5A8AB` across the middle rows on 59dcb1462 -- the fill
    /// laid over the edge.
    #[test]
    fn an_outline_with_a_clear_fill_shows_the_ground_inside_its_edge() {
        let (w, h) = (60, 6);
        let ground = (0x40, 0x42, 0x44);
        let edge = Rgba { r: 0x95, g: 0x99, b: 0x9c, a: 1.0 };
        let fill = Rgba { r: 255, g: 255, b: 255, a: 0.15 };
        let px = painted(w, h, 3, ground, fill, Some(edge));
        let at = |x: i32, y: i32| px[(y * w + x) as usize];
        let mix = |g: u8| (g as f64 * 0.85 + 255.0 * 0.15).round() as u8;
        let inside = (mix(ground.0), mix(ground.1), mix(ground.2));
        for y in 1..h - 1 {
            assert!(near(at(w / 2, y), inside), "row {y}: {:02X?}, want {:02X?} (the fill over the ground)", at(w / 2, y), inside);
        }
        // The edge, top and bottom.
        assert!(near(at(w / 2, 0), (0x95, 0x99, 0x9c)), "top {:02X?}", at(w / 2, 0));
        assert!(near(at(w / 2, h - 1), (0x95, 0x99, 0x9c)), "bottom {:02X?}", at(w / 2, h - 1));
    }
}
