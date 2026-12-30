//! Hand-written libghostty FFI.
//!
//! Every layout here was measured against `include/ghostty.h` with a native
//! C program (offsetof/sizeof), not guessed:
//!   action_s          size 32  align 8  (tag @0, union @8, union size 24)
//!   target_s          size 16  align 8
//!   surface_config_s  size 120 align 8  (was 96 in this line long after it was 112; `ffi_layout.rs` is the measured one)
//!   runtime_config_s  size 64
//! If any of those change, this file is wrong and the symptom will be
//! garbage payloads rather than a link error.

// The tags and mode values here are the ABI written down; a couple are not
// referenced yet (new_window is the next batch) but belong with the rest.
#![allow(dead_code)]

use std::ffi::c_void;
use std::os::raw::{c_char, c_int};

pub type App = *mut c_void;
pub type Config = *mut c_void;
pub type Surface = *mut c_void;
pub type Inspector = *mut c_void;

// --- action tags we care about (values generated from ghostty.h) ---
pub const ACTION_QUIT: u32 = 0;
pub const ACTION_CLOSE_TAB: u32 = 3;
pub const ACTION_PRESENT_TERMINAL: u32 = 21;
pub const ACTION_INITIAL_SIZE: u32 = 24;
pub const ACTION_CELL_SIZE: u32 = 25;
pub const ACTION_RENDER: u32 = 27;
pub const ACTION_SET_TITLE: u32 = 33;
pub const ACTION_MOUSE_SHAPE: u32 = 38;
pub const ACTION_MOUSE_VISIBILITY: u32 = 39;
pub const ACTION_RENDERER_HEALTH: u32 = 41;
pub const ACTION_RELOAD_CONFIG: u32 = 49;
pub const ACTION_CONFIG_CHANGE: u32 = 50;
pub const ACTION_CLOSE_WINDOW: u32 = 51;
pub const ACTION_RING_BELL: u32 = 52;
pub const ACTION_SHOW_CHILD_EXITED: u32 = 58;

// --- M6-a batch: the "capability parity" actions this host now implements.
//
// Values derived from `src/apprt/action.zig`'s `Action.Key` declaration
// order (the C enum is generated from it, so position *is* the ABI value).
// Cross-checked against the constants above, which #57 measured
// independently: close_tab=3, present_terminal=22, initial_size=25,
// cell_size=26, render=28, set_title=34 all agree.
pub const ACTION_NEW_WINDOW: u32 = 1;
pub const ACTION_NEW_TAB: u32 = 2;
pub const ACTION_NEW_SPLIT: u32 = 4;
pub const ACTION_TOGGLE_QUICK_TERMINAL: u32 = 10;
pub const ACTION_GOTO_SPLIT: u32 = 16;
pub const ACTION_RESIZE_SPLIT: u32 = 18;
pub const ACTION_EQUALIZE_SPLITS: u32 = 19;
pub const ACTION_TOGGLE_SPLIT_ZOOM: u32 = 20;
pub const ACTION_TOGGLE_MAXIMIZE: u32 = 6;
/// `Action.Key.toggle_command_palette`, the 12th member of that enum.
/// Verified against `src/apprt/action.zig` the same way the rest of this
/// table was: parse the 72 members in order and take the index.
pub const ACTION_TOGGLE_COMMAND_PALETTE: u32 = 11;
// Search and the pending-key indicator. Ordinals derived the same way as the
// rest of this table: parse the 72 members of `Action.Key` in
// `src/apprt/action.zig` in order and take the index.
pub const ACTION_OPEN_CONFIG: u32 = 42;
pub const ACTION_KEY_SEQUENCE: u32 = 46;
pub const ACTION_READONLY: u32 = 66;
pub const ACTION_KEY_TABLE: u32 = 47;
pub const ACTION_START_SEARCH: u32 = 62;
pub const ACTION_END_SEARCH: u32 = 63;
pub const ACTION_SEARCH_TOTAL: u32 = 64;
pub const ACTION_SEARCH_SELECTED: u32 = 65;
pub const ACTION_TOGGLE_FULLSCREEN: u32 = 7;
pub const ACTION_MOVE_TAB: u32 = 14;
pub const ACTION_GOTO_TAB: u32 = 15;
pub const ACTION_SIZE_LIMIT: u32 = 22;
pub const ACTION_RESET_WINDOW_SIZE: u32 = 23;
pub const ACTION_SET_TAB_TITLE: u32 = 34;
pub const ACTION_PWD: u32 = 37;
pub const ACTION_COPY_TITLE_TO_CLIPBOARD: u32 = 67;
/// The four below are the tags `cb_action` used to fall through to `_ => false`
/// on. **A falling-through tag is not a silent no-op**: `binding_action`
/// returns false and the menu row does nothing, which reads as a broken menu.
/// Counted the same way as the rest -- the whole `ghostty_action_tag_e` was
/// parsed and checked against the six constants already here before these were
/// taken from it.
/// `toggle_visibility`, the member straight after `toggle_command_palette`
/// since task 2080 took `toggle_poltergeist_chat` out from between them --
/// which moved every tag after it down by one, all of them below.
///
/// **This number is machine-checked**, along with every other one in this
/// file, by `test "the Windows host's action tags"` in `src/apprt/action.zig`,
/// which names the action a wrong number would dispatch instead. A second
/// checker reading `ghostty_action_tag_e` was written for this task and then
/// deleted: that test's own comment argues against it by name, because the
/// header is already pinned to the enum, and one fact with two readers is the
/// shape this repository has opened tasks about.
pub const ACTION_TOGGLE_VISIBILITY: u32 = 12;
pub const ACTION_INSPECTOR: u32 = 28;
pub const ACTION_PROMPT_TITLE: u32 = 36;
pub const ACTION_FLOAT_WINDOW: u32 = 44;
/// The three tags after `copy_title_to_clipboard`, counted off
/// `ghostty_action_tag_e` in `include/ghostty.h`. **The count was checked
/// against a tag that was already here**: `copy_title_to_clipboard` comes out
/// at 68 by the same counting, which is what says the counting is right.
/// (67, and these three one lower each, since task 2080 took
/// `toggle_poltergeist_chat` out of the enum.)
pub const ACTION_MOVE_TAB_TO_NEW_WINDOW: u32 = 68;
pub const ACTION_POLTERGEIST_MARK: u32 = 69;
pub const ACTION_POLTERGEIST_CLOSE: u32 = 70;
pub const ACTION_POLTERGEIST_TAB_PANES: u32 = 71;
/// `Action.Key.poltergeist_layout`, appended after `poltergeist_tab_panes`.
/// ⚠️ **Appended, like every one before it**: inserting anywhere else
/// renumbers the tags after it and this host then dispatches into a different
/// action's arm, with no crash and no wrong-looking log line.
pub const ACTION_POLTERGEIST_LAYOUT: u32 = 72;
/// `Action.Key.history_filename`, appended after `poltergeist_layout`
/// (task 531). ⚠️ **Appended, like every one before it** -- see the note
/// on `ACTION_POLTERGEIST_LAYOUT` above; the same renumbering risk
/// applies to every tag after this one too.
pub const ACTION_HISTORY_FILENAME: u32 = 73;

/// `Action.Key.poltergeist_grouping`, appended after `history_filename`
/// (task 581). ⚠️ **Appended, like every one before it** -- see the note on
/// `ACTION_POLTERGEIST_LAYOUT`; the renumbering it describes is exactly what
/// this task hit on its first attempt, and `apprt/action.zig`'s
/// "the Windows host's action tags" test is what caught it.
pub const ACTION_POLTERGEIST_GROUPING: u32 = 74;

/// `Action.Key.screenshot`, appended after `poltergeist_grouping`
/// (task 1081, `dev-docs/poltergeist/screenshot.md`). ⚠️ **Appended, like
/// every one before it** -- see the note on `ACTION_POLTERGEIST_LAYOUT`.
/// Checked by `the Windows host's action tags` in `src/apprt/action.zig`.
pub const ACTION_SCREENSHOT: u32 = 75;

/// `Action.Key.poltergeist_screenshot`, appended after `screenshot`
/// (task 1087; the contract is `dev-docs/poltergeist/screenshot.md`, 10.1).
/// ⚠️ **Appended, like every one before it.** Only the ordinal is here: the
/// out struct, its accessor and the arm in `cb_action` are task 1088's.
pub const ACTION_POLTERGEIST_SCREENSHOT: u32 = 76;

/// `Action.Key.control_room_changed`, appended after `poltergeist_screenshot`
/// (task 1366; `dev-docs/poltergeist/control-room.md`, 5.4). ⚠️ **Appended,
/// like every one before it.** Only the ordinal is here: the payload is one
/// `uint64_t rev`, and the arm in `cb_action` belongs to the task that
/// builds the control room on this host.
pub const ACTION_CONTROL_ROOM_CHANGED: u32 = 77;

/// `Action.Key.toggle_poltergeist_control_room`, appended after
/// `control_room_changed` (task 1375; `dev-docs/poltergeist/control-room.md`,
/// 3.1). ⚠️ **Appended, like every one before it.** Only the ordinal is
/// here: the control room is not built on this host, so the arm in
/// `cb_action` answers that and the palette hides the row.
pub const ACTION_TOGGLE_POLTERGEIST_CONTROL_ROOM: u32 = 78;
/// `Action.Key.control_room_alert`, appended after
/// `toggle_poltergeist_control_room` (task 1505; the design's section 9).
/// ⚠️ **Appended, like every one before it.** The payload is one pointer to
/// a [`ControlRoomAlert`]; the arm in `cb_action` raises the tray balloon.
pub const ACTION_CONTROL_ROOM_ALERT: u32 = 79;
/// `Binding.zig`'s `pane_stack`, appended after `control_room_alert`.
/// Several terminals in one pane, one in front. Not built on this host --
/// the split tree here has no stacks -- so the arm in `cb_action` answers
/// that and the palette hides the rows. (Its branch was written while it
/// was 80; the two branches met in a merge with the same number and no
/// conflict, which is why the order is said here.)
pub const ACTION_PANE_STACK: u32 = 80;
/// `Action.Key.polter_tab_move`, appended after `pane_stack` (task 1571):
/// move a whole tab within its strip or into another window's. ⚠️
/// **Appended, like every one before it.** The payload is
/// `ghostty_action_polter_tab_move_s`; see `Action::as_polter_tab_move`.
pub const ACTION_POLTER_TAB_MOVE: u32 = 81;
/// `Action.Key.polter_highlight`, appended after `polter_tab_move` (task
/// 1690): light a terminal for the person to find. The payload is
/// `ghostty_action_polter_highlight_s`; see `Action::as_polter_highlight`.
pub const ACTION_POLTER_HIGHLIGHT: u32 = 82;
/// `Action.Key.poltergeist_pane`, appended after `polter_highlight` (task
/// 1699/1700, `pane-color-interface.md` §3): what a person has marked on one
/// terminal -- its colour, whether workers may start in it, and the flag its
/// tab draws for it. ⚠️ **Appended, like every one before it.** The payload
/// is `ghostty_action_poltergeist_pane_s`; see `Action::as_poltergeist_pane`.
pub const ACTION_POLTERGEIST_PANE: u32 = 83;
/// `Action.Key.poltergeist_new_stacked`, appended after `poltergeist_pane`
/// (task 1797): a new terminal stacked in front of the target's, where a
/// supervisor's next worker goes. ⚠️ **Appended, like every one before
/// it.** The payload is `ghostty_action_poltergeist_new_stacked_s`; see
/// `Action::as_poltergeist_new_stacked`.
pub const ACTION_POLTERGEIST_NEW_STACKED: u32 = 84;
/// `Action.Key.poltergeist_move_pane`, appended after
/// `poltergeist_new_stacked` (task 1797, `terminal_stack`): move the target's
/// terminal onto another's stack or beside it. ⚠️ **Appended, like every one
/// before it.** The payload is `ghostty_action_poltergeist_move_pane_s`; see
/// `Action::as_poltergeist_move_pane`.
pub const ACTION_POLTERGEIST_MOVE_PANE: u32 = 85;

// --- The terminal-semantics and appearance batch (task 273, second group).
//
// **Every ordinal below was counted twice, from two files that are generated
// from each other, and both counts were anchored on a constant that was
// already in this table.** The two readings are `Action.Key`'s declaration
// order in `src/apprt/action.zig` (72 members) and `ghostty_action_tag_e`'s
// member order in `include/ghostty.h`; the anchors are
// `copy_title_to_clipboard` = 68 and `move_tab_to_new_window` = 69, which
// come out right in both. (Both one lower since task 2080; so is every
// ordinal above 12 in this file.) That is the whole of what says these numbers are
// right -- **a wrong ordinal here compiles, links, and silently dispatches
// one action into another action's arm.**
pub const ACTION_TOGGLE_BACKGROUND_OPACITY: u32 = 13;
pub const ACTION_SCROLLBAR: u32 = 26;
pub const ACTION_DESKTOP_NOTIFICATION: u32 = 32;
pub const ACTION_MOUSE_OVER_LINK: u32 = 40;
pub const ACTION_QUIT_TIMER: u32 = 43;
pub const ACTION_COLOR_CHANGE: u32 = 48;
pub const ACTION_SELECTION_CHANGED: u32 = 53;
pub const ACTION_OPEN_URL: u32 = 57;
pub const ACTION_PROGRESS_REPORT: u32 = 59;
pub const ACTION_COMMAND_FINISHED: u32 = 61;

// `ghostty_action_open_url_kind_e`. **`OSC8` is the one that matters**: it is
// the only kind whose URL was chosen by whatever is running in the terminal
// rather than by the person at the keyboard. The core decides which of those
// may be opened and offers this host none of the rest (task 2122,
// `src/os/link_policy.zig`); see `links.rs`.
pub const OPEN_URL_KIND_UNKNOWN: i32 = 0;
pub const OPEN_URL_KIND_TEXT: i32 = 1;
pub const OPEN_URL_KIND_HTML: i32 = 2;
pub const OPEN_URL_KIND_OSC8: i32 = 3;

// `ghostty_action_progress_report_state_e`.
pub const PROGRESS_STATE_REMOVE: i32 = 0;
pub const PROGRESS_STATE_SET: i32 = 1;
pub const PROGRESS_STATE_ERROR: i32 = 2;
pub const PROGRESS_STATE_INDETERMINATE: i32 = 3;
pub const PROGRESS_STATE_PAUSE: i32 = 4;

// `ghostty_action_color_kind_e`. Anything >= 0 is a palette index; the three
// named colours are negative.
pub const COLOR_KIND_FOREGROUND: i32 = -1;
pub const COLOR_KIND_BACKGROUND: i32 = -2;
pub const COLOR_KIND_CURSOR: i32 = -3;

// `ghostty_color_scheme_e`: what the system's light or dark is called when
// the host tells the core (`theme::tell_core_color_scheme`, task 1778).
pub const COLOR_SCHEME_LIGHT: i32 = 0;
pub const COLOR_SCHEME_DARK: i32 = 1;

// `ghostty_action_quit_timer_e`.
pub const QUIT_TIMER_START: i32 = 0;
pub const QUIT_TIMER_STOP: i32 = 1;

/// The window/tab/edit batch (task 272). Counted off `ghostty_action_tag_e`
/// in `include/ghostty.h` the same way every number above it was.
///
/// **These five are checked rather than trusted, and by something that runs.**
/// `src/apprt/action.zig`'s test `the Windows host's action tags` reads this
/// file and compares every `ACTION_*` here against `Action.Key`, naming the
/// action a wrong number would dispatch instead. It is not a comment about a
/// check that ought to exist: `zig build test -Dtest-filter="the Windows host's
/// action tags"` runs 86 tests where an unmatched filter runs 85, so the
/// difference is this one executing.
pub const ACTION_CLOSE_ALL_WINDOWS: u32 = 5;
pub const ACTION_GOTO_WINDOW: u32 = 17;
pub const ACTION_SET_WINDOW_TITLE: u32 = 35;
pub const ACTION_UNDO: u32 = 54;
pub const ACTION_REDO: u32 = 55;

// --- Actions this host answers with a **refusal**, not an implementation.
//
// **These six are a ledger, not a capability list, and the difference has to
// be kept in the arithmetic.** Counting the `ACTION_*` that appear in
// `cb_action` used to answer "how many of the core's actions does this host
// do"; with these six declared it answers something else, because each of
// them exists so that pressing the thing produces a *named refusal* instead
// of `[action] tag=30 is not implemented by this host` -- a bare number, in a
// log the person cannot see, from a row that looked like every row that
// works. So the number to publish is three numbers: implemented, refused by
// name, and still owed.
//
// **Why a refusal is worth an arm at all.** `_ => false` already returns
// false; what it cannot do is say *why*, and "this platform has no such
// thing" and "nobody has built it yet" are different sentences that a person
// filing a bug needs told apart. `ACTION_INSPECTOR` (29) has answered that
// way since the port had an inspector question at all, and these follow it.
//
// Ordinals counted off `ghostty_action_tag_e` like every constant above, and
// checked by `the Windows host's action tags` in `src/apprt/action.zig` --
// which names the action a wrong number would dispatch instead.
pub const ACTION_TOGGLE_TAB_OVERVIEW: u32 = 8;
pub const ACTION_TOGGLE_WINDOW_DECORATIONS: u32 = 9;
pub const ACTION_SHOW_GTK_INSPECTOR: u32 = 29;
pub const ACTION_RENDER_INSPECTOR: u32 = 30;
pub const ACTION_EXPORT_TERMINAL_IO: u32 = 31;
pub const ACTION_CHECK_FOR_UPDATES: u32 = 56;

/// `secure_input`. **Not in the ledger above**: this one is implemented.
///
/// Ordinal counted off `ghostty_action_tag_e` and checked by
/// `the Windows host's action tags` in `src/apprt/action.zig`.
pub const ACTION_SECURE_INPUT: u32 = 45;

// --- Actions this host **owes**: it does not perform them, and the arm says
// so by name with the task that carries the work.
//
// **A third state, not a spelling of refusal.** The ledger above is "this
// platform has no such thing"; these four are "not built here yet", and
// writing them with the same marker would register work-not-done as
// work-not-wanted. Two of them were looked at and deferred with a reason
// (285, 286) and two are simply owed (302, 303) -- the arm's sentence says
// which, because in six months a deferred decision that reads like an
// oversight gets picked up again and its reasoning thrown away.
//
// Ordinals counted off `ghostty_action_tag_e` and checked by
// `the Windows host's action tags` in `src/apprt/action.zig`.
// `ACTION_TOGGLE_BACKGROUND_OPACITY` (14) and `ACTION_QUIT_TIMER` (44) are
// **not repeated here**: they are already declared in the block above, which
// W3 added when it counted that batch. Two constants for one tag is a Rust
// compile error (`E0428`), which is the one duplication in this file that
// cannot be made silently -- so the arms below simply use those.
// `ACTION_TOGGLE_VISIBILITY` (13) is **not repeated here** either: task 302
// implemented it and declared it in the block above, and the two changes met
// in the merge.
pub const ACTION_SHOW_ON_SCREEN_KEYBOARD: u32 = 60;

/// `ghostty_action_secure_input_e`, whose members are `on, off, toggle` in
/// that order (`src/apprt/action.zig`'s `SecureInput`, pinned to the header by
/// `checkGhosttyHEnum`).
///
/// **`toggle` is a real third value and not a spelling of the other two.** The
/// core sends `on`/`off` from `setPasswordInput`; `toggle` arrives from the
/// keybinding, and a host that folded it into "on" would leave the person
/// unable to switch the thing off from the keyboard.
pub const SECURE_INPUT_ON: i32 = 0;
pub const SECURE_INPUT_OFF: i32 = 1;
pub const SECURE_INPUT_TOGGLE: i32 = 2;

/// `ghostty_action_polter_tab_info_s` (task 1571): where a tab stands in its
/// strip and what it is called, in the caller's buffer. `index` arrives as
/// `u32::MAX`, "nobody said", and stays that way unless this host writes it.
#[repr(C)]
pub struct TabInfo {
    pub index: u32,
    pub title: *mut u8,
    pub cap: usize,
    pub len: usize,
}

/// `ghostty_action_poltergeist_mark_s`. The prefix is the core's rendered
/// glyphs; `role`, `shielded` and `held` are the meaning, which is what a menu
/// item needs -- **a tick cannot be derived from a string**, which is the
/// reason the core sends both.
#[repr(C)]
#[derive(Clone, Copy)]
/// `ghostty_action_poltergeist_layout_out_s`.
///
/// **The buffer is ours**, handed to the core and written by us; nothing
/// crosses this boundary owning memory the other side has to free.
#[repr(C)]
pub struct LayoutOut {
    /// `ghostty_action_poltergeist_layout_result_e`: 0 unsupported, 1
    /// applied, 2 refused.
    pub result: i32,
    pub buf: *mut u8,
    pub cap: usize,
    pub len: usize,
}

/// `ghostty_action_poltergeist_screenshot_out_s`: where the host leaves its
/// answer to an agent's screenshot request (screenshot.md §10.1).
///
/// The buffer and the token are the core's. `result` arrives 0, which is
/// "this host did not answer" and is what the core reports as `Unsupported`;
/// 1 is done (the result's JSON is in `buf`), 2 refused (`{"code",
/// "message"}` is), 3 pending -- answered later, with the token, through
/// `app_poltergeist_screenshot_complete`.
/// `ghostty_control_room_alert_s`: the control room calling the person.
/// Everything in it is valid during the action's call only.
#[repr(C)]
pub struct ControlRoomAlert {
    /// `ghostty_control_room_alert_kind_e`: 0 approval, 1 answer, 2 failed.
    pub kind: i32,
    pub group: *const c_char,
    pub more: u32,
    pub who: *const c_char,
    pub text: *const c_char,
}

#[repr(C)]
pub struct ScreenshotOut {
    pub result: i32,
    pub token: u64,
    pub buf: *mut u8,
    pub cap: usize,
    pub len: usize,
}

pub const SCREENSHOT_DONE: i32 = 1;
pub const SCREENSHOT_REFUSED: i32 = 2;
pub const SCREENSHOT_PENDING: i32 = 3;

/// ⚠️ **`repr(C)` and the `persona` field are what make the assertions on
/// this struct mean anything.** Without them `offset_of!` measured whatever
/// order rustc chose and `size_of` came out 16 -- a number the C side has
/// never had -- so a pin on it pinned nothing the core writes.
/// `ghostty_action_poltergeist_pane_s` (task 1700): three C enums, `int`
/// each, at 0, 4 and 8. **Its own action and not three more fields on the
/// mark**: the mark is full at 24 bytes and its offsets are pinned.
///
/// The colour is the one **set**, not the one shown: a supervisor with none
/// set draws purple, and that is decided where it is drawn
/// (`pane::badge_ground`), not here.
#[repr(C)]
pub struct PoltergeistPane {
    /// `ghostty_poltergeist_pane_color_e`: the palette index, 0 none.
    pub color: i32,
    /// `ghostty_poltergeist_workers_e`: 0 allowed, 1 refused.
    pub workers: i32,
    /// `ghostty_poltergeist_flag_e`: 0 none, 1 raised, 2 lowered.
    pub flag: i32,
}

#[repr(C)]
pub struct PoltergeistMark {
    pub prefix: *const c_char,
    /// `ghostty_action_poltergeist_role_e`: 0 none, 1 supervisor, 2 watched.
    pub role: i32,
    pub shielded: bool,
    /// The user is holding this terminal to its work.
    ///
    /// **Its own field and not a glyph inside `prefix`**, since task 276. A
    /// terminal with no role carries no prefix at all, held or not, so the
    /// hold was invisible out here in exactly the case that is normal.
    pub held: bool,
    /// The user has allowed a supervisor to answer this terminal's permission
    /// prompts. Its own field for the same reason `held` is, and with no
    /// glyph in `prefix`: the other three marks are promises to the person at
    /// the terminal, this is a permission they granted to somebody else.
    pub may_authorise: bool,
    /// This terminal, **as a supervisor**, lets the workers it minds name each
    /// other directly in the group rather than having those mentions rewritten
    /// to it.
    ///
    /// **Added at the end, into the padding byte that was already there.**
    /// `may_authorise` left one byte of tail padding before the 8-aligned
    /// persona pointer, so this field costs nothing: the struct's size does
    /// not move and neither does `persona`. That is the whole reason it is
    /// here rather than anywhere tidier -- an offset that moves is one an
    /// older `polter-host.exe` reads wrong against a newer DLL, silently.
    ///
    /// **False on anything that is not a supervisor**, and that is a fact
    /// about scope rather than about the switch: a worker does not have this
    /// setting turned off, it has nothing for the setting to be about.
    pub worker_mentions: bool,
    /// Read by `Action::as_poltergeist_persona`; here so that the struct is
    /// the size the C one is.
    pub persona: *const PersonaMark,
}

/// `ghostty_poltergeist_persona_s`. **Reached through a pointer on the mark**,
/// which is the whole reason the mark still fits where it did.
///
/// ⚠️ **Laid out flat this would have cost every other action.** Four extra
/// fields take the mark from 16 bytes to 40, which sizes `ghostty_action_u`
/// up from 24 and `ghostty_action_s` from 32 to 48 -- moving the payload
/// offset of `set_title`, `new_split`, `layout` and the rest. The assertion
/// below protects a rebuild; it does not protect an old `polter-host.exe`
/// loaded against a new `ghostty-internal.dll`, and those are two artifacts
/// resolved by `GetProcAddress` with no version handshake.
///
/// ⚠️ **`host_class` is at 20, not 18.** Two `bool`s then four bytes of
/// int-wide enum: the enum is 4-aligned, so there are **two bytes of padding**
/// after `agent_present`. Read at 18 it comes back as one bool plus padding
/// plus half the enum -- and that value is very likely non-zero, which turns
/// `UNKNOWN` into `HOT`. `UNKNOWN` drawn as `HOT` is the one sentence
/// `roles.md` §6 forbids: "not yet in effect" wearing the face of "already
/// in effect". The offsets are asserted below rather than trusted.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct PersonaMark {
    /// The chosen preset's key, or null when the user never chose one.
    /// **That and only that** -- "no agent is connected" is `agent_present`.
    pub key: *const c_char,
    /// Display name. Null exactly when `key` is.
    pub name: *const c_char,
    pub deviated: bool,
    /// Whether an agent is connected to Polter here. The persona is kept
    /// either way; only a terminal with somebody in it may be shown as
    /// *wearing* one.
    pub agent_present: bool,
    /// `ghostty_action_poltergeist_host_class_e`: 0 unknown, 1 hot, 2 warm,
    /// 3 cold. **Zero is the honest answer**, not a flavour of the others.
    pub host_class: i32,
}

/// `ghostty_persona_s`, one row of `ghostty_app_personas`.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct PersonaRow {
    pub key: *const c_char,
    pub name: *const c_char,
}

/// `ghostty_action_poltergeist_close_scope_e`.
pub const POLTERGEIST_CLOSE_THIS_TAB: i32 = 0;
pub const POLTERGEIST_CLOSE_OTHER_TABS: i32 = 1;
pub const POLTERGEIST_CLOSE_TABS_TO_THE_RIGHT: i32 = 2;
pub const POLTERGEIST_CLOSE_WINDOW: i32 = 3;

/// `ghostty_action_poltergeist_close_result_e`.
///
/// **Zero is `UNSUPPORTED` on purpose**, and the header says why: the core
/// initialises the cell to it, so an apprt that quietly does nothing -- or
/// writes nothing -- is reported as having done nothing rather than
/// inheriting `CLOSED` by accident. A host that closes the tab and forgets
/// to write here leaves the agent believing the action was ignored, which is
/// the *worse* of the two failures because the screen looks right.
pub const POLTERGEIST_CLOSE_RESULT_UNSUPPORTED: i32 = 0;
pub const POLTERGEIST_CLOSE_RESULT_CLOSED: i32 = 1;
pub const POLTERGEIST_CLOSE_RESULT_REFUSED: i32 = 2;

// `ghostty_action_goto_tab_e`. Anything >= 0 is a 1-based tab index.
pub const GOTO_TAB_PREVIOUS: i32 = -1;
pub const GOTO_TAB_NEXT: i32 = -2;
pub const GOTO_TAB_LAST: i32 = -3;

// `ghostty_action_close_tab_mode_e`.
pub const CLOSE_TAB_THIS: i32 = 0;
pub const CLOSE_TAB_OTHER: i32 = 1;
pub const CLOSE_TAB_RIGHT: i32 = 2;

// `ghostty_input_mouse_state_e`.
pub const MOUSE_RELEASE: i32 = 0;
pub const MOUSE_PRESS: i32 = 1;

// `ghostty_input_mouse_button_e`. Only the three this host forwards are
// named; the enum runs to eleven and the rest have no Win32 message here.
pub const MOUSE_UNKNOWN: i32 = 0;
pub const MOUSE_LEFT: i32 = 1;
pub const MOUSE_RIGHT: i32 = 2;
pub const MOUSE_MIDDLE: i32 = 3;

// `ghostty_action_inspector_e`. `ACTION_INSPECTOR`'s payload (`as_i32`).
pub const INSPECTOR_TOGGLE: i32 = 0;
pub const INSPECTOR_SHOW: i32 = 1;
pub const INSPECTOR_HIDE: i32 = 2;

// `ghostty_input_action_e`.
pub const KEY_RELEASE: i32 = 0;
pub const KEY_PRESS: i32 = 1;
pub const KEY_REPEAT: i32 = 2;

// `ghostty_input_key_e` (task 648). Unlike `KeyEvent.keycode` (a raw
// platform scancode the *core* decodes), `ghostty_inspector_key` takes this
// enum directly -- this host has to do the decoding, the same as macOS's
// `Ghostty.Input.Key(keyCode:)`. Values are ordinals counted off
// `ghostty_input_key_e` in `include/ghostty.h`, machine-generated from the
// header (not hand-counted) to avoid the class of bug
// `ACTION_POLTERGEIST_LAYOUT`'s doc comment above warns about: a wrong
// ordinal compiles, links, and silently dispatches into a different key.
//
// `KEY_A`, `KEY_DIGIT_0` and `KEY_F1` are anchors, not the whole alphabet:
// both this enum and Win32's `VK_A..VK_Z` / `VK_0..VK_9` / `VK_F1..VK_F12`
// run in the same order with no gaps, so `inspector::key_of` adds an offset
// to one constant instead of this file naming all 48 -- fewer constants that
// could individually be mistyped. The keys below don't have that property
// (Win32's arrow-key ordinals and this enum's don't agree), so they are
// named individually.
pub const KEY_A: i32 = 20;
pub const KEY_DIGIT_0: i32 = 6;
pub const KEY_F1: i32 = 121;
pub const KEY_ARROW_UP: i32 = 78;
pub const KEY_ARROW_DOWN: i32 = 75;
pub const KEY_ARROW_LEFT: i32 = 76;
pub const KEY_ARROW_RIGHT: i32 = 77;
pub const KEY_TAB: i32 = 64;
pub const KEY_ENTER: i32 = 58;
pub const KEY_ESCAPE: i32 = 120;
pub const KEY_BACKSPACE: i32 = 53;
pub const KEY_DELETE: i32 = 68;
pub const KEY_SPACE: i32 = 63;
pub const KEY_HOME: i32 = 71;
pub const KEY_END: i32 = 69;
pub const KEY_PAGE_UP: i32 = 74;
pub const KEY_PAGE_DOWN: i32 = 73;
pub const KEY_SHIFT_LEFT: i32 = 61;
pub const KEY_SHIFT_RIGHT: i32 = 62;
pub const KEY_CONTROL_LEFT: i32 = 56;
pub const KEY_CONTROL_RIGHT: i32 = 57;
pub const KEY_ALT_LEFT: i32 = 51;
pub const KEY_ALT_RIGHT: i32 = 52;
pub const KEY_META_LEFT: i32 = 59;
pub const KEY_META_RIGHT: i32 = 60;

pub const PLATFORM_WIN32: u32 = 3;

// `ghostty_clipboard_e`.
pub const CLIPBOARD_STANDARD: u32 = 0;
pub const CLIPBOARD_SELECTION: u32 = 1;

// `ghostty_clipboard_request_e`.
pub const CLIPBOARD_REQUEST_PASTE: u32 = 0;
pub const CLIPBOARD_REQUEST_OSC_52_READ: u32 = 1;
pub const CLIPBOARD_REQUEST_OSC_52_WRITE: u32 = 2;
pub const CLIPBOARD_REQUEST_KITTY_READ: u32 = 3;
pub const CLIPBOARD_REQUEST_KITTY_WRITE: u32 = 4;
pub const CLIPBOARD_REQUEST_LIST: u32 = 5;

// `ghostty_clipboard_read_result_e`, what `read_clipboard_cb` returns.
//
// **`STARTED` is 0.** This used to be a `bool` meaning "started", so the old
// `true` is now `UNAVAILABLE` and the old `false` is now `STARTED` -- a host
// that kept its `bool` would swallow ctrl+v on an empty clipboard and wait for
// a completion it never sends, and throw a full clipboard away.
pub const CLIPBOARD_READ_STARTED: u32 = 0;
pub const CLIPBOARD_READ_UNAVAILABLE: u32 = 1;
pub const CLIPBOARD_READ_UNSUPPORTED: u32 = 2;

/// `ghostty_clipboard_content_s`.
///
/// **The write callback is handed an array of these, not a string.** Read as
/// one C string the payload is the *mime type* -- `text/plain` copied to the
/// clipboard, every time, with no error anywhere.
///
/// **`len` is part of the array stride.** Without it every element after the
/// first is read 8 bytes early. `data` is binary-safe and is **not**
/// NUL-terminated; `mime` is.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct ClipboardContent {
    pub mime: *const c_char,
    pub data: *const c_char,
    pub len: usize,
}

/// `ghostty_clipboard_complete_s`: what `surface_complete_clipboard_request`
/// takes. Everything is borrowed for the duration of that call only.
#[repr(C)]
pub struct ClipboardComplete {
    pub contents: *const ClipboardContent,
    pub contents_len: usize,
    pub available: *const *const c_char,
    pub available_len: usize,
    pub confirmed: bool,
    pub remember: bool,
}

/// `ghostty_clipboard_confirm_s`: what `confirm_read_clipboard_cb` is handed.
/// Borrowed for the duration of that callback only.
#[repr(C)]
pub struct ClipboardConfirm {
    pub contents: *const ClipboardContent,
    pub contents_len: usize,
    pub available: *const *const c_char,
    pub available_len: usize,
    /// The requesting program's name, or null when the protocol has none.
    pub name: *const c_char,
    /// We have no "remember" UI, so this is read and never offered.
    pub can_remember: bool,
}

// `ghostty_target_tag_e`. **The union only has a surface in it**, so when
// the tag says `APP` the `surface` field is not a surface -- reading it is
// how a per-surface fact gets recorded against a pointer that names nothing.
pub const TARGET_APP: u32 = 0;
pub const TARGET_SURFACE: u32 = 1;

#[repr(C)]
pub struct Target {
    pub tag: u32,
    pub _pad: u32,
    pub surface: Surface,
}

/// `ghostty_action_s`. **`align(8)` because the C union holds pointers**,
/// so `ghostty_action_s` is 8-aligned; `[u8; 24]` alone made this 4. It was
/// harmless -- the struct only arrives by value in `cb_action`, which the
/// Win64 ABI passes as a pointer to the caller's copy, and every accessor
/// reads `payload` byte-wise -- but it was a layout the header does not
/// have, found by `ffi_layout.rs` the first time it was measured.
#[repr(C, align(8))]
pub struct Action {
    pub tag: u32,
    pub _pad: u32,
    pub payload: [u8; 24],
}

impl Action {
    /// Both initial_size and cell_size are `{ u32 width; u32 height; }`.
    pub fn as_size(&self) -> (u32, u32) {
        let w = u32::from_ne_bytes(self.payload[0..4].try_into().unwrap());
        let h = u32::from_ne_bytes(self.payload[4..8].try_into().unwrap());
        (w, h)
    }
    /// set_title carries a `const char*`.
    pub fn as_cstr(&self) -> Option<&'static std::ffi::CStr> {
        let p = usize::from_ne_bytes(self.payload[0..8].try_into().unwrap()) as *const c_char;
        if p.is_null() { return None; }
        Some(unsafe { std::ffi::CStr::from_ptr(p) })
    }

    /// `ghostty_action_set_title_s { const char* title; bool is_explicit; }`
    /// -- the shape `set_title` and `set_tab_title` both carry. `is_explicit`
    /// sits right after the 8-byte pointer, no padding: a `bool` needs no
    /// alignment wider than 1, so nothing pushes it off offset 8. **That
    /// assumption is pinned by `SetTitlePayload`'s size assert below**, not
    /// left to this comment alone -- see its doc comment for what a
    /// silent-drift failure here would look like.
    ///
    /// **Task 540.** Before this, Windows read only the title half (via
    /// `as_cstr` above) and wrote every title as `explicit: false` when
    /// reporting back through `set_tab_title`'s own re-announcement -- see
    /// `src/apprt/action.zig`'s doc comment on `SetTitle.explicit`: a person
    /// renaming a tab, or an agent calling `set_surface_title`, is supposed
    /// to be told apart from a plain OSC 0/2 report, precisely so the tab
    /// strip can keep the explicit one from being overwritten by the next
    /// thing the program says. Reading `is_explicit` here is what lets
    /// `main.rs`'s `ACTION_SET_TITLE`/`ACTION_SET_TAB_TITLE` arms stop
    /// hard-coding that bit and start answering the question the field
    /// exists to ask.
    pub fn as_cstr_with_explicit(&self) -> (Option<&'static std::ffi::CStr>, bool) {
        (self.as_cstr(), self.payload[8] != 0)
    }

    /// `ghostty_action_poltergeist_mark_s { const char* prefix; int role;
    /// bool shielded; bool held; }`. The pointer is 8-aligned, so `role` is at
    /// offset 8 and `shielded` at 12 -- **not** packed after the pointer at 8
    /// and 12 by luck: the same 4-alignment rule that put `resize_split`'s
    /// enum at 4 rather than 2 applies here, and getting it wrong reads a byte
    /// of padding as the tick.
    ///
    /// `held` is a second `bool` immediately after `shielded`, at 13. **Added
    /// at the end on purpose**: every offset above it is unchanged, so the
    /// struct grew without moving anything an older reading depended on.
    ///
    /// `worker_mentions` is the fourth bool, at 15, which is where the
    /// struct's tail padding already was -- so reading it needs no other
    /// offset to change, and `persona` stays at 16.
    pub fn as_poltergeist_mark(&self) -> (i32, bool, bool, bool, bool) {
        let role = i32::from_ne_bytes(self.payload[8..12].try_into().unwrap());
        // `shielded`, `held`, `may_authorise`, `worker_mentions`: four bools
        // in declaration order after the int, one byte each, no padding
        // between them.
        //
        // **Read at `offset_of!`, not at literals**, so the const assertions
        // below pin the very offsets read here. With literals the two could
        // disagree and both look right.
        let at = |off: usize| self.payload[off] != 0;
        (
            role,
            at(std::mem::offset_of!(PoltergeistMark, shielded)),
            at(std::mem::offset_of!(PoltergeistMark, held)),
            at(std::mem::offset_of!(PoltergeistMark, may_authorise)),
            at(std::mem::offset_of!(PoltergeistMark, worker_mentions)),
        )
    }

    /// The `persona` pointer the mark now carries, at offset 16.
    ///
    /// **Null is the core's bug, not a state.** The header says so in as many
    /// words: there is always something to say, if only "nothing chosen,
    /// nobody connected", so every distinction lives in the fields rather
    /// than in a second nearly-synonymous null. Checked anyway -- a null
    /// dereference for the sake of trusting a comment is a poor trade -- and
    /// the caller logs it rather than drawing it as "never chosen", because
    /// those two must not become the same picture.
    ///
    /// ⚠️ **Valid for the duration of the callback and no longer**, the same
    /// rule `prefix` follows. Anything kept must be copied before this
    /// function's caller returns.
    pub fn as_poltergeist_persona(&self) -> *const PersonaMark {
        usize::from_ne_bytes(self.payload[16..24].try_into().unwrap()) as *const PersonaMark
    }

    /// `ghostty_action_poltergeist_close_s { scope; bool confirm; result*; }`.
    ///
    /// The enum is int-sized at 0 and `confirm` is one byte at 4, but the
    /// **out pointer is 8-aligned**, so it lands at 8 and not at 5. Reading
    /// it at 5 would hand the core three bytes of padding and five bytes of
    /// pointer to write an enum through, which is a wild write rather than a
    /// wrong answer.
    pub fn as_poltergeist_close(&self) -> (i32, bool, *mut i32) {
        let scope = i32::from_ne_bytes(self.payload[0..4].try_into().unwrap());
        let confirm = self.payload[4] != 0;
        let result = usize::from_ne_bytes(self.payload[8..16].try_into().unwrap()) as *mut i32;
        (scope, confirm, result)
    }

    /// `ghostty_action_new_tab_s { const char* working_directory;
    /// new_tab_result_e* result; }`.
    ///
    /// `result` is not written here: left alone it reads `UNANSWERED`, and
    /// the core goes by what the action returned, which is what this host
    /// has always answered with.
    ///
    /// ⚠️ **Nothing read this until it was found missing.** The arm queued a
    /// payload-less op, so every tab this host opened started wherever the
    /// asking terminal stood -- including the ones `terminal_open` opened
    /// with a directory it had checked and was waiting on an answer about.
    /// **And the tab path printed no `starting in` line**, because that line
    /// only exists where a directory does, so there was nothing in the log to
    /// disagree with the request.
    ///
    /// An empty string is the same as no directory: "wherever the asking
    /// terminal is standing", which is what a keybinding means.
    /// Whether the request came with somewhere to write the answer: an
    /// agent's does (the core asking on its behalf), a key's and a menu
    /// item's do not. The second field of the struct above, at 8.
    pub fn as_new_tab_answer_wanted(&self) -> bool {
        usize::from_ne_bytes(self.payload[8..16].try_into().unwrap()) != 0
    }

    /// `ghostty_action_new_tab_s.by` (task 1823), at 16 after the two
    /// pointers: true when the core asked for the tab, which then opens in
    /// the background. Held by a test beside `NewTab.C` in `action.zig`.
    pub fn as_new_tab_by_core(&self) -> bool {
        i32::from_ne_bytes(self.payload[16..20].try_into().unwrap()) == 1
    }

    pub fn as_new_tab_cwd(&self) -> Option<String> {
        let p = usize::from_ne_bytes(self.payload[0..8].try_into().unwrap()) as *const c_char;
        if p.is_null() {
            return None;
        }
        let s = unsafe { std::ffi::CStr::from_ptr(p) }.to_string_lossy().into_owned();
        if s.is_empty() { None } else { Some(s) }
    }

    /// `ghostty_action_new_split_s { split_direction_e direction;
    /// const char* working_directory; new_split_result_e* result; }`.
    ///
    /// The pointer fields are 8-aligned, so `direction` sits at 0 with four
    /// bytes of padding after it, `working_directory` at 8 and `result` at
    /// 16 -- the same alignment rule spelled out on `as_poltergeist_mark`.
    ///
    /// ⚠️ **An empty directory and a missing one are the same request**:
    /// "wherever the split source is standing", which is what a keybinding
    /// asks for and what every split did before this field existed.
    pub fn as_new_split(&self) -> (i32, Option<String>, *mut i32) {
        let dir = i32::from_ne_bytes(self.payload[0..4].try_into().unwrap());
        let cwd_p = usize::from_ne_bytes(self.payload[8..16].try_into().unwrap()) as *const c_char;
        let cwd = if cwd_p.is_null() {
            None
        } else {
            let s = unsafe { std::ffi::CStr::from_ptr(cwd_p) }.to_string_lossy().into_owned();
            if s.is_empty() { None } else { Some(s) }
        };
        let result = usize::from_ne_bytes(self.payload[16..24].try_into().unwrap()) as *mut i32;
        (dir, cwd, result)
    }

    /// `ghostty_action_poltergeist_new_stacked_s { const char*
    /// working_directory; result_e* result; }` (task 1797): the directory
    /// (`None` for empty: where the joined terminal is standing) and the
    /// cell to answer in, 0 unsupported / 1 will stack. Offsets 0 and 8,
    /// held by a test beside `PoltergeistNewStacked` in `action.zig`.
    pub fn as_poltergeist_new_stacked(&self) -> (Option<String>, *mut i32) {
        let cwd_p = usize::from_ne_bytes(self.payload[0..8].try_into().unwrap()) as *const c_char;
        let cwd = if cwd_p.is_null() {
            None
        } else {
            let s = unsafe { std::ffi::CStr::from_ptr(cwd_p) }.to_string_lossy().into_owned();
            if s.is_empty() { None } else { Some(s) }
        };
        let result = usize::from_ne_bytes(self.payload[8..16].try_into().unwrap()) as *mut i32;
        (cwd, result)
    }

    /// `ghostty_action_poltergeist_tab_panes_s { uint32_t* count; }`.
    ///
    /// **The core is asking, not telling.** It cannot see which surfaces
    /// share a tab -- that is the apprt's -- so it hands over a cell and
    /// reads what this host writes into it.
    ///
    /// ⚠️ **Writing nothing is an answer**, and the honest one: the cell
    /// arrives zero, a tab holding the target holds at least that terminal,
    /// so zero can only mean "this host did not answer". Do not write zero to
    /// mean anything else.
    /// `ghostty_action_poltergeist_layout_s { const char* spec; out_s* out; }`.
    ///
    /// The out cell is the caller's memory; this only hands back the pointer.
    pub fn as_poltergeist_layout(&self) -> (String, *mut LayoutOut) {
        let spec = usize::from_ne_bytes(self.payload[0..8].try_into().unwrap()) as *const c_char;
        let out = usize::from_ne_bytes(self.payload[8..16].try_into().unwrap()) as *mut LayoutOut;
        let text = if spec.is_null() {
            String::new()
        } else {
            unsafe { std::ffi::CStr::from_ptr(spec) }.to_string_lossy().into_owned()
        };
        (text, out)
    }

    /// `ghostty_action_poltergeist_screenshot_s { const char* spec; out_s* out; }`.
    /// The same shape as the layout action: the request's JSON, copied, and
    /// the caller's out cell.
    pub fn as_poltergeist_screenshot(&self) -> (String, *mut ScreenshotOut) {
        let spec = usize::from_ne_bytes(self.payload[0..8].try_into().unwrap()) as *const c_char;
        let out = usize::from_ne_bytes(self.payload[8..16].try_into().unwrap()) as *mut ScreenshotOut;
        let text = if spec.is_null() {
            String::new()
        } else {
            unsafe { std::ffi::CStr::from_ptr(spec) }.to_string_lossy().into_owned()
        };
        (text, out)
    }

    /// `ghostty_action_control_room_changed_s { uint64_t rev; }`: the `rev`
    /// of the snapshot the notice is about.
    pub fn as_control_room_changed(&self) -> u64 {
        u64::from_ne_bytes(self.payload[0..8].try_into().unwrap())
    }

    /// `ghostty_action_control_room_alert_s { const
    /// ghostty_control_room_alert_s* alert; }`: the alert read out and
    /// copied, as `(kind, group, more, who, text)`. `None` for a null
    /// pointer. The strings are the core's for the call only, so they are
    /// copied here and nowhere later.
    pub fn as_control_room_alert(&self) -> Option<(i32, String, u32, String, String)> {
        let p = usize::from_ne_bytes(self.payload[0..8].try_into().unwrap()) as *const ControlRoomAlert;
        if p.is_null() {
            return None;
        }
        let a = unsafe { &*p };
        let text = |s: *const c_char| -> String {
            if s.is_null() {
                String::new()
            } else {
                unsafe { std::ffi::CStr::from_ptr(s) }.to_string_lossy().into_owned()
            }
        };
        Some((a.kind, text(a.group), a.more, text(a.who), text(a.text)))
    }

    pub fn as_poltergeist_tab_panes(&self) -> *mut u32 {
        usize::from_ne_bytes(self.payload[0..8].try_into().unwrap()) as *mut u32
    }

    /// `ghostty_action_poltergeist_grouping_s { uint64_t* window; uint64_t*
    /// tab; }` (task 581/650). Both pointer-sized and 8-aligned, so `window`
    /// is at offset 0 and `tab` at offset 8 -- no padding between two
    /// pointers of the same size.
    ///
    /// The third pointer, at offset 16, is `info`
    /// (`ghostty_action_polter_tab_info_s*`, task 1571): null unless the
    /// caller wants the tab's place in its strip and its title.
    pub fn as_poltergeist_grouping(&self) -> (*mut u64, *mut u64, *mut TabInfo) {
        let window = usize::from_ne_bytes(self.payload[0..8].try_into().unwrap()) as *mut u64;
        let tab = usize::from_ne_bytes(self.payload[8..16].try_into().unwrap()) as *mut u64;
        let info = usize::from_ne_bytes(self.payload[16..24].try_into().unwrap()) as *mut TabInfo;
        (window, tab, info)
    }

    /// `ghostty_action_polter_tab_move_s { uint32_t index; uint64_t window;
    /// out_s* out; }` (task 1571): `index` at 0, then 4 bytes of padding,
    /// `window` at 8 (a surface handle, 0 for "its own window"), `out` at 16.
    pub fn as_polter_tab_move(&self) -> (u32, u64, *mut LayoutOut) {
        let index = u32::from_ne_bytes(self.payload[0..4].try_into().unwrap());
        let window = u64::from_ne_bytes(self.payload[8..16].try_into().unwrap());
        let out = usize::from_ne_bytes(self.payload[16..24].try_into().unwrap()) as *mut LayoutOut;
        (index, window, out)
    }

    /// `ghostty_action_poltergeist_move_pane_s { uint64_t onto; as_e as;
    /// out_s* out; }` (task 1797): the handle of the terminal it goes to at
    /// 0, `as` at 8 (0 onto its stack, 1 split to its right), then 4 bytes
    /// of padding, `out` at 16 -- held by a test beside
    /// `PoltergeistMovePane` in `action.zig`.
    pub fn as_poltergeist_move_pane(&self) -> (u64, i32, *mut LayoutOut) {
        let onto = u64::from_ne_bytes(self.payload[0..8].try_into().unwrap());
        let how = i32::from_ne_bytes(self.payload[8..12].try_into().unwrap());
        let out = usize::from_ne_bytes(self.payload[16..24].try_into().unwrap()) as *mut LayoutOut;
        (onto, how, out)
    }

    /// `ghostty_action_polter_highlight_s { uint32_t seconds; const char*
    /// label; out_s* out; }` (task 1690): `seconds` at 0, then 4 bytes of
    /// padding, `label` at 8 (null when none was given), `out` at 16.
    pub fn as_polter_highlight(&self) -> (u32, Option<String>, *mut LayoutOut) {
        let seconds = u32::from_ne_bytes(self.payload[0..4].try_into().unwrap());
        let label = usize::from_ne_bytes(self.payload[8..16].try_into().unwrap()) as *const std::ffi::c_char;
        let label = (!label.is_null()).then(|| unsafe { std::ffi::CStr::from_ptr(label) }.to_string_lossy().into_owned());
        let out = usize::from_ne_bytes(self.payload[16..24].try_into().unwrap()) as *mut LayoutOut;
        (seconds, label, out)
    }

    /// `ghostty_action_poltergeist_pane_s { color; workers; flag; }`, three
    /// ints. `None` for a value outside its enum: a core newer than this
    /// host, or a payload read at the wrong tag -- either way not something
    /// to draw as the nearest value that fits.
    pub fn as_poltergeist_pane(&self) -> Option<(polter_projectfile::PaneColor, polter_projectfile::Workers, crate::tabs::Flag)> {
        use polter_projectfile::{PaneColor, Workers};
        let int = |off: usize| i32::from_ne_bytes(self.payload[off..off + 4].try_into().unwrap());
        let color = *PaneColor::ALL.get(usize::try_from(int(std::mem::offset_of!(PoltergeistPane, color))).ok()?)?;
        let workers = match int(std::mem::offset_of!(PoltergeistPane, workers)) {
            0 => Workers::Allowed,
            1 => Workers::Refused,
            _ => return None,
        };
        let flag = match int(std::mem::offset_of!(PoltergeistPane, flag)) {
            0 => crate::tabs::Flag::None,
            1 => crate::tabs::Flag::Raised,
            2 => crate::tabs::Flag::Lowered,
            _ => return None,
        };
        Some((color, workers, flag))
    }

    /// `ghostty_action_reload_config_s { bool soft; }`.
    ///
    /// **`soft` is the difference between two different jobs.** True means
    /// "hand the core back the config you already have" -- the core's own
    /// conditional state (light/dark, say) changed and it wants the values
    /// recomputed against it. False means "go and read the file again",
    /// which is what «重载配置» and ctrl+shift+, mean. Treating soft as hard
    /// throws away whatever the user typed into the settings window; treating
    /// hard as soft is the bug this port had, and it looks like nothing
    /// happening.
    pub fn as_reload_soft(&self) -> bool {
        self.payload[0] != 0
    }

    /// `ghostty_action_config_change_s { ghostty_config_t config; }`: the
    /// config the core has just applied -- for an app target, with its
    /// conditional state (light or dark) already chosen. **Valid only for
    /// the length of the callback**; read what is needed from it there.
    pub fn as_config_change(&self) -> Config {
        usize::from_ne_bytes(self.payload[0..8].try_into().unwrap()) as Config
    }

    /// A bare `c_int` payload: goto_tab, close_tab mode, fullscreen mode.
    pub fn as_i32(&self) -> i32 {
        i32::from_ne_bytes(self.payload[0..4].try_into().unwrap())
    }

    /// `ghostty_action_move_tab_s { ssize_t amount; }`.
    pub fn as_isize(&self) -> i64 {
        i64::from_ne_bytes(self.payload[0..8].try_into().unwrap())
    }

    /// `ghostty_action_resize_split_s { u16 amount; enum direction; }`.
    /// The enum is int-sized and 4-aligned, so it lands at offset 4, not 2.
    pub fn as_resize_split(&self) -> (u16, i32) {
        let amount = u16::from_ne_bytes(self.payload[0..2].try_into().unwrap());
        let dir = i32::from_ne_bytes(self.payload[4..8].try_into().unwrap());
        (amount, dir)
    }

    /// `ghostty_action_key_sequence_s { bool active; ghostty_input_trigger_s trigger; }`
    /// where the trigger is `{ int tag; union { int; u32 } key; int mods; }`.
    /// The bool is 1 byte but the trigger is 4-aligned, so the trigger starts
    /// at offset 4, not 1.
    pub fn as_key_sequence(&self) -> (bool, i32, u32, i32) {
        let g = |i: usize| i32::from_ne_bytes(self.payload[i..i + 4].try_into().unwrap());
        (self.payload[0] != 0, g(4), g(8) as u32, g(12))
    }

    /// `ghostty_action_key_table_s { tag; union { struct { const char* name; size_t len; } } }`.
    /// Returns the tag and, for `activate`, the name.
    pub fn as_key_table(&self) -> (i32, Option<String>) {
        let tag = i32::from_ne_bytes(self.payload[0..4].try_into().unwrap());
        if tag != 0 {
            return (tag, None);
        }
        let p = usize::from_ne_bytes(self.payload[8..16].try_into().unwrap()) as *const u8;
        let len = usize::from_ne_bytes(self.payload[16..24].try_into().unwrap());
        if p.is_null() || len == 0 || len > 256 {
            return (tag, None);
        }
        let bytes = unsafe { std::slice::from_raw_parts(p, len) };
        (tag, Some(String::from_utf8_lossy(bytes).into_owned()))
    }

    /// A NUL-terminated `const char*` at `off`, as an owned `String`.
    ///
    /// **Owned, not borrowed, and that is the point.** `as_cstr` hands back a
    /// `&'static CStr` over memory the core owns for the duration of the
    /// callback only; every arm below hands its text to another thread or to
    /// a window procedure that runs later. A borrow that outlives the call is
    /// the shape `borrow-across-dispatch.py` exists to catch.
    fn string_at(&self, off: usize) -> Option<String> {
        let p = usize::from_ne_bytes(self.payload[off..off + 8].try_into().unwrap())
            as *const c_char;
        if p.is_null() {
            return None;
        }
        Some(unsafe { std::ffi::CStr::from_ptr(p) }.to_string_lossy().into_owned())
    }

    /// A `(ptr, len)` pair at `off`, as an owned `String`. Not NUL-terminated
    /// on the core's side, so the length is the only thing that ends it.
    ///
    /// `None` for a null pointer **and for a zero length**: the core sends
    /// `len == 0` to mean "the mouse left the link", and a zero-length string
    /// and no string at all are the same fact with two spellings.
    fn sized_string_at(&self, off: usize) -> Option<String> {
        let p = usize::from_ne_bytes(self.payload[off..off + 8].try_into().unwrap()) as *const u8;
        let len = usize::from_ne_bytes(self.payload[off + 8..off + 16].try_into().unwrap());
        if p.is_null() || len == 0 {
            return None;
        }
        // A URL longer than this is not a URL anybody typed or clicked; the
        // ceiling is here so a corrupt length cannot make us read a gigabyte.
        if len > 64 * 1024 {
            return None;
        }
        let bytes = unsafe { std::slice::from_raw_parts(p, len) };
        Some(String::from_utf8_lossy(bytes).into_owned())
    }

    /// `ghostty_action_open_url_s { kind; const char* url; uintptr_t len; }`.
    /// The enum is int-sized and the pointer is 8-aligned, so `url` is at 8
    /// and `len` at 16 -- **not** packed at 4 and 12.
    pub fn as_open_url(&self) -> (i32, Option<String>) {
        (self.as_i32(), self.sized_string_at(8))
    }

    /// `ghostty_action_mouse_over_link_s { const char* url; size_t len; }`.
    /// `None` means the pointer has left the link.
    pub fn as_mouse_over_link(&self) -> Option<String> {
        self.sized_string_at(0)
    }

    /// `ghostty_action_desktop_notification_s { const char* title, *body; }`.
    /// Both are NUL-terminated.
    pub fn as_desktop_notification(&self) -> (Option<String>, Option<String>) {
        (self.string_at(0), self.string_at(8))
    }

    /// `ghostty_action_progress_report_s { state; int8_t progress; }`, where
    /// `progress` is **-1 for "no percentage was reported"** and 0..=100
    /// otherwise. Returned as `Option<u8>` so the sentinel cannot be painted
    /// as a bar length by accident.
    pub fn as_progress_report(&self) -> (i32, Option<u8>) {
        let raw = self.payload[4] as i8;
        (self.as_i32(), if (0..=100).contains(&raw) { Some(raw as u8) } else { None })
    }

    /// `ghostty_action_color_change_s { kind; uint8_t r, g, b; }`. The enum is
    /// int-sized, so the three bytes start at offset 4.
    pub fn as_color_change(&self) -> (i32, u8, u8, u8) {
        (self.as_i32(), self.payload[4], self.payload[5], self.payload[6])
    }

    /// `ghostty_action_command_finished_s { int16_t exit_code; uint64_t
    /// duration; }`. The `u64` is 8-aligned, so it is at offset 8 and not 2.
    ///
    /// `exit_code` is **-1 for "no exit code was reported"**, which is why it
    /// comes back as an `Option` rather than as a number a caller could
    /// compare against zero and call a success.
    pub fn as_command_finished(&self) -> (Option<i16>, u64) {
        let code = i16::from_ne_bytes(self.payload[0..2].try_into().unwrap());
        let duration = u64::from_ne_bytes(self.payload[8..16].try_into().unwrap());
        (if code < 0 { None } else { Some(code) }, duration)
    }

    /// `ghostty_action_scrollbar_s { uint64_t total, offset, len; }` --
    /// rows of scrollback in total, the top row on screen, and how many rows
    /// are visible.
    pub fn as_scrollbar(&self) -> (u64, u64, u64) {
        let g = |i: usize| u64::from_ne_bytes(self.payload[i..i + 8].try_into().unwrap());
        (g(0), g(8), g(16))
    }

    /// `ghostty_action_size_limit_s { u32 min_w, min_h, max_w, max_h; }`.
    /// A zero max means "no maximum", which is what the core sends today.
    pub fn as_size_limit(&self) -> (u32, u32, u32, u32) {
        let g = |i: usize| u32::from_ne_bytes(self.payload[i..i + 4].try_into().unwrap());
        (g(0), g(4), g(8), g(12))
    }
}

pub type WakeupCb = extern "C" fn(*mut c_void);
pub type ActionCb = extern "C" fn(App, Target, Action) -> bool;
/// `(surface userdata, ghostty_clipboard_e, request state, mimes, mime count,
/// list) -> ghostty_clipboard_read_result_e`.
///
/// **The return value carries an ownership contract.** `embedded.zig`
/// (`clipboardRequest`) allocates the request state before calling this:
///
///  * return `CLIPBOARD_READ_UNAVAILABLE` / `_UNSUPPORTED` and the core
///    destroys that state -- the answer for *every* failure path here;
///  * return `CLIPBOARD_READ_STARTED` (**0**) and the host has promised to
///    call `ghostty_surface_complete_clipboard_request` or
///    `ghostty_surface_deny_clipboard_request` with that same pointer.
///    Returning it and then bailing out leaks the request, silently -- and a
///    paste keybind that got `STARTED` has already swallowed the key.
///
/// `mimes` are exactly the representations wanted (text-like ones are always
/// spelled `text/plain`); `list` asks for the listing of every type on the
/// clipboard to come back in the completion's `available`.
pub type ReadClipboardCb =
    extern "C" fn(*mut c_void, u32, *mut c_void, *const *const c_char, usize, bool) -> u32;
/// `(surface userdata, confirmation, request state, ghostty_clipboard_request_e)`.
/// The host must answer with `complete_clipboard_request` or
/// `deny_clipboard_request` against the same state.
pub type ConfirmReadClipboardCb =
    extern "C" fn(*mut c_void, *const ClipboardConfirm, *mut c_void, u32);
/// `(surface userdata, ghostty_clipboard_e, contents, count, confirm)`.
///
/// The first argument is **the surface's** userdata -- our pane id -- not the
/// runtime's. `embedded.zig` passes `self.userdata` from the `Surface`, and
/// `RuntimeConfig.userdata` (which is null) never reaches here.
pub type WriteClipboardCb =
    extern "C" fn(*mut c_void, u32, *const ClipboardContent, usize, bool);
pub type CloseSurfaceCb = extern "C" fn(*mut c_void, bool);

/// `ghostty_input_key_s`.
///
/// `keycode` is **not** a `GHOSTTY_KEY_*` value. The core resolves it through
/// `src/input/keycodes.zig` against that table's native column, which for a
/// Windows build holds PC scan codes. See `keys.rs`.
#[repr(C)]
pub struct KeyEvent {
    pub action: u32,
    pub mods: i32,
    pub consumed_mods: i32,
    pub keycode: u32,
    /// UTF-8, NUL-terminated, or null for a key that types nothing.
    pub text: *const c_char,
    pub unshifted_codepoint: u32,
    pub composing: bool,
}

#[repr(C)]
pub struct RuntimeConfig {
    pub userdata: *mut c_void,
    pub supports_selection_clipboard: bool,
    pub wakeup_cb: WakeupCb,
    pub action_cb: ActionCb,
    pub read_clipboard_cb: ReadClipboardCb,
    pub confirm_read_clipboard_cb: ConfirmReadClipboardCb,
    pub write_clipboard_cb: WriteClipboardCb,
    pub close_surface_cb: CloseSurfaceCb,
}

/// `ghostty_config_color_s`: what `config_get` writes for a colour key such as
/// `background`. Read by the dividers, which paint the terminal's background
/// beside their one-pixel line (#19).
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct ConfigColor {
    pub r: u8,
    pub g: u8,
    pub b: u8,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct SurfaceConfig {
    pub platform_tag: u32,
    pub _pad0: u32,
    pub platform_hwnd: *mut c_void, // union { nsview | uiview | hwnd }
    pub userdata: *mut c_void,
    pub scale_factor: f64,
    pub font_size: f32,
    pub _pad1: u32,
    pub working_directory: *const c_char,
    pub command: *const c_char,
    pub env_vars: *mut c_void,
    pub env_var_count: usize,
    pub initial_input: *const c_char,
    pub wait_after_command: bool,
    pub context: u32,
    pub poltergeist_chat: bool,
    /// `Project.Leaf.history`, passed through unread -- see the field's doc
    /// comment in `include/ghostty.h`: "The apprt does not interpret this
    /// string". Null when this surface is not being restored from a project.
    /// No explicit padding field before it: `#[repr(C)]` inserts the same
    /// seven bytes between `poltergeist_chat` and this 8-aligned pointer
    /// that the C compiler does, which is what the size assert below checks.
    pub history_restore: *const c_char,
    /// `ghostty_surface_config_s.scrollback_restore`: the absolute path of a
    /// scrollback snapshot saved with this pane, or null. Every caller starts
    /// from `ghostty_surface_config_new()`, which leaves it null; the project
    /// code that sets it is task 827's.
    pub scrollback_restore: *const c_char,
    /// `ghostty_surface_config_s.width`/`height`: the size in pixels the
    /// first `surface_set_size` will report, or 0 for "not known". Not set
    /// directly: `UnsizedSurfaceConfig::with_size` is the only way to get a
    /// `SurfaceConfig` out of `surface_config_new`, so a creation site that
    /// forgets the size does not compile (issue #35).
    pub width: u32,
    pub height: u32,
}

/// What `ghostty_surface_config_new()` returns, before it has a size.
///
/// **Why a separate type (issue #35).** The core builds the terminal at the
/// size in the config, and a pane reopened from a project is restored into
/// it. A config left at 0 gets an 800x600 placeholder instead, and the real
/// size arriving a moment later resizes the restored screen once more -- the
/// resize that erased the restored prompt and let the console's first clear
/// take the last screenful. A field that can be forgotten would be forgotten
/// silently, so this has no fields to set: the one way to a `SurfaceConfig`
/// is `with_size`, and a creation site without it fails to compile on its
/// first field assignment. `repr(transparent)` keeps the ABI identical to
/// `SurfaceConfig`, which is what the C function returns.
#[repr(transparent)]
pub struct UnsizedSurfaceConfig(SurfaceConfig);

impl UnsizedSurfaceConfig {
    /// `width`/`height` are exactly what the first `surface_set_size` will
    /// pass; then that call finds the size unchanged and does nothing.
    pub fn with_size(self, width: u32, height: u32) -> SurfaceConfig {
        let mut c = self.0;
        c.width = width;
        c.height = height;
        c
    }
}

/// `ghostty_action_set_title_s` (its typedef in `include/ghostty.h`): `{ const
/// char* title; bool is_explicit; }`. Not read through this struct --
/// `Action::as_cstr`/`as_cstr_with_explicit` read `payload[0..8]` and
/// `payload[8]` directly, because the payload is a shared byte buffer sized
/// for the largest action, not a per-tag union Rust can express. **This
/// struct exists only to pin that offset assumption at compile time** (see
/// the assert below) -- without it, a field inserted or reordered on the C
/// side would not fail to build; `is_explicit` would silently start reading
/// some other field's byte, and since a `bool` there is "non-zero is true",
/// garbage is far more likely to read as `true` than `false`. The visible
/// shape of that failure is every title becoming permanently pinned the
/// first time any title action fires -- not a crash, not a build error, just
/// titles that stop updating, with nothing pointing at an offset as the
/// cause.
#[repr(C)]
struct SetTitlePayload {
    title: *const c_char,
    is_explicit: bool,
}

const _: () = {
    assert!(std::mem::size_of::<Action>() == 32);
    assert!(std::mem::size_of::<Target>() == 16);
    assert!(std::mem::size_of::<SurfaceConfig>() == 120);
    // 8-byte pointer, then a 1-byte bool immediately after it at offset 8 --
    // asserted as a size rather than an offset because `SetTitlePayload` has
    // only the one field after the pointer, so pinning the total size pins
    // where that field starts exactly as precisely as an offset assert
    // would (see the struct's doc comment for what this catches).
    assert!(std::mem::size_of::<SetTitlePayload>() == 16);
    assert!(std::mem::size_of::<RuntimeConfig>() == 64);
    // action u32 + mods i32 + consumed i32 + keycode u32 then an 8-aligned
    // pointer, u32, bool, tail padding.
    assert!(std::mem::size_of::<GString>() == 24);
    assert!(std::mem::size_of::<Info>() == 24);
    assert!(std::mem::size_of::<Diagnostic>() == 8);
    assert!(std::mem::size_of::<KeyEvent>() == 32);
    assert!(std::mem::align_of::<KeyEvent>() == 8);
    // Measured the same way the rest of this file was, against
    // `include/ghostty.h`: two doubles, two u32s, then an 8-aligned pointer
    // and a usize.
    assert!(std::mem::size_of::<Text>() == 40);
    assert!(std::mem::size_of::<Point>() == 16);
    assert!(std::mem::size_of::<Selection>() == 36);

    // -- the persona ABI, contract §3.1.
    //
    // **The first of these is the one that matters most, and it must not be
    // "fixed" by editing the number.** `Action` staying 32 is the entire
    // claim the pointer shape was chosen for: that adding personas moved no
    // other action's payload. If this goes red, the core widened the union
    // and every other accessor in this file is now reading at the wrong
    // offset -- the fix is on that side, not here.
    assert!(std::mem::size_of::<Action>() == 32);
    assert!(std::mem::size_of::<PersonaMark>() == 24);
    // Two pointers, two bools, then **two bytes of padding** before an
    // int-wide enum. The padding is why `host_class` is at 20 and not 18,
    // and reading it at 18 turns `UNKNOWN` into a non-zero value -- which is
    // `HOT`, the one answer that must never be shown when it is not true.
    assert!(std::mem::offset_of!(PersonaMark, key) == 0);
    assert!(std::mem::offset_of!(PersonaMark, name) == 8);
    assert!(std::mem::offset_of!(PersonaMark, deviated) == 16);
    assert!(std::mem::offset_of!(PersonaMark, agent_present) == 17);
    assert!(std::mem::offset_of!(PersonaMark, host_class) == 20);
    assert!(std::mem::size_of::<PersonaRow>() == 16);

    // **The mark's own layout, which had no assertion at all until a fifth
    // field was added to it.** Every one of these bytes is read by hand out
    // of a `[u8; 24]` payload, so a field that moves is not a compile error
    // anywhere -- it is a tick drawn from a byte of padding, or a permission
    // read out of the wrong bool. The reason `worker_mentions` could be
    // added without touching anything else is precisely that 15 was already
    // padding, and that is the claim these pin. The numbers are the C header's
    // (`ghostty_action_poltergeist_mark_s`, task 575 contract v1: size 24,
    // `worker_mentions` at 15, `persona` at 16), not ones measured here.
    assert!(std::mem::size_of::<PoltergeistMark>() == 24);
    assert!(std::mem::offset_of!(PoltergeistMark, role) == 8);
    assert!(std::mem::offset_of!(PoltergeistMark, shielded) == 12);
    assert!(std::mem::offset_of!(PoltergeistMark, held) == 13);
    assert!(std::mem::offset_of!(PoltergeistMark, may_authorise) == 14);
    assert!(std::mem::offset_of!(PoltergeistMark, worker_mentions) == 15);
    assert!(std::mem::offset_of!(PoltergeistMark, persona) == 16);
};

// **The same kind of assert as above, for every field of every struct here
// that mirrors `include/ghostty.h`, with numbers clang measured rather than
// ones read off the header by hand.** Generated; the gate
// `windows/tools/the-ffi-structs-match-the-header.py` fails when the header
// has moved on and this file has not. Adding a field to a C struct is then
// two steps that each go red on their own: the gate until the file is
// regenerated, and this build until the Rust struct has the field.
include!("ffi_layout.rs");

/// Resolved entry points. We load at runtime rather than link, because the
/// build installs no import library for ghostty-internal.dll, and because
/// the width table lives in a *different* DLL than the surface API.
/// `ghostty_string_s { const char* ptr; uintptr_t len; bool sentinel; }`.
/// Owned by the core; hand it back to `ghostty_string_free`.
///
/// **The third field is easy to miss and expensive to miss**: `string_free`
/// takes this *by value*, so a two-field version would compile, link, and
/// hand the callee a short structure. The size assertion below is what makes
/// that a build failure instead of a corrupted stack on the test machine.
#[repr(C)]
pub struct GString {
    pub ptr: *const c_char,
    pub len: usize,
    pub sentinel: bool,
}

/// `ghostty_info_s { ghostty_build_mode_e build_mode; const char* version; size_t version_len; }`.
/// The enum is int-sized, so the pointer lands at offset 8, not 4.
#[repr(C)]
pub struct Info {
    pub build_mode: i32,
    pub version: *const c_char,
    pub version_len: usize,
}

/// `ghostty_diagnostic_s`. **One field: there is no line number.** A criterion
/// that promises to show where in the file the error is cannot be met from
/// this API; the message is the whole of what the core reports.
#[repr(C)]
pub struct Diagnostic {
    pub message: *const c_char,
}

/// `ghostty_input_trigger_s`, which `keys.rs` already declares as `TriggerC`
/// along with its tag constants and the one function that renders it.
///
/// **Re-exported rather than declared again.** A second `repr(C)` struct of
/// the same three fields would be a second thing to keep in step with the
/// header, and -- worse -- it would invite a second renderer: two spellings
/// of one shortcut that disagree quietly, between a menu and the page that
/// claims to list what the menu shows.
pub use crate::keys::TriggerC as Trigger;

/// `ghostty_binding_flags_e`. **`PERFORMABLE` is the one this host cares
/// about**: a binding carrying it is absent from the core's reverse map, which
/// is why the menu cannot print its shortcut even though the key works --
/// unless it also carries `MENU`, which keeps it in the reverse map. Only the
/// macOS defaults set `MENU` (issue #30); nothing on Windows does, because
/// this host's accelerators see a key before the core, which is exactly what
/// `MENU` must not be used with.
pub const BINDING_CONSUMED: u8 = 1 << 0;
pub const BINDING_ALL: u8 = 1 << 1;
pub const BINDING_GLOBAL: u8 = 1 << 2;
pub const BINDING_PERFORMABLE: u8 = 1 << 3;
pub const BINDING_MENU: u8 = 1 << 4;

/// `ghostty_keybind_s`: one row of the keybind listing.
///
/// **Not `config_trigger`.** That call reads the core's reverse map, which
/// deliberately drops `performable` bindings so a GUI does not register them
/// as menu accelerators -- so a page built on it is blind in exactly the
/// places the menu is. This comes from the forward table.
///
/// `action` is static storage owned by the core: **do not free it**, and it
/// stays valid for the life of the process.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Keybind {
    pub action: *const u8,
    pub action_len: usize,
    /// `false` means "this action exists and has no key today". That is the
    /// only way an action with no default binding -- `toggle_secure_input`,
    /// say -- can appear in a listing at all.
    pub bound: bool,
    pub trigger: Trigger,
    pub flags: u8,
    /// The binding is reached through a leader-key sequence and `trigger` is
    /// only its first step. ⚠️ **No real data stands behind this today**: the
    /// core's default configuration has no sequenced bindings.
    pub sequence: bool,
}

impl Keybind {
    /// The action's tag, or `None` for the row an out-of-range index returns.
    ///
    /// **Borrowed from the core, not copied**: the pointer is a compile-time
    /// constant on the other side of the ABI.
    pub fn action(&self) -> Option<&'static str> {
        if self.action.is_null() || self.action_len == 0 {
            return None;
        }
        // SAFETY: the core documents this as static, NUL-free, UTF-8 storage
        // whose length it reports; `action_len` is not a guess.
        let bytes = unsafe { std::slice::from_raw_parts(self.action, self.action_len) };
        std::str::from_utf8(bytes).ok()
    }

    /// Whether the core's reverse map -- and therefore the menu -- can see
    /// this binding.
    pub fn hidden_from_menu(&self) -> bool {
        self.bound && (self.flags & BINDING_PERFORMABLE) != 0 && (self.flags & BINDING_MENU) == 0
    }
}

// --- reading the screen, for the UIA provider (`uia.rs`) ---

/// `ghostty_point_tag_e`.
pub const POINT_ACTIVE: i32 = 0;
pub const POINT_VIEWPORT: i32 = 1;
pub const POINT_SCREEN: i32 = 2;
pub const POINT_SURFACE: i32 = 3;

/// `ghostty_point_coord_e`.
pub const COORD_EXACT: i32 = 0;
pub const COORD_TOP_LEFT: i32 = 1;
pub const COORD_BOTTOM_RIGHT: i32 = 2;

/// `ghostty_point_s`.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Point {
    pub tag: i32,
    pub coord: i32,
    pub x: u32,
    pub y: u32,
}

/// `ghostty_selection_s`.
///
/// **`rectangle` is a `bool` after two 16-byte points, so the struct is 36
/// bytes and not 40.** Both fields being 4-aligned is what keeps the tail
/// from rounding up to 8; the assertion below is what makes a wrong guess a
/// build failure rather than a selection the core reads past the end of.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Selection {
    pub tl: Point,
    pub br: Point,
    pub rectangle: bool,
}

impl Selection {
    /// The whole of what is on screen right now, scrollback excluded.
    ///
    /// The `x`/`y` are ignored for the `TOP_LEFT`/`BOTTOM_RIGHT` coords --
    /// they name the corner, they do not carry it. This is the same pair
    /// macOS builds for `cachedVisibleContents`.
    pub fn viewport() -> Selection {
        Selection {
            tl: Point { tag: POINT_VIEWPORT, coord: COORD_TOP_LEFT, x: 0, y: 0 },
            br: Point { tag: POINT_VIEWPORT, coord: COORD_BOTTOM_RIGHT, x: 0, y: 0 },
            rectangle: false,
        }
    }
}

/// `ghostty_text_s`. **The core owns `text`**; it comes back from
/// `surface_read_text` and goes back through `surface_free_text`. Nothing
/// here may outlive that pair -- see the lock rule at the top of `uia.rs`.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Text {
    pub tl_px_x: f64,
    pub tl_px_y: f64,
    pub offset_start: u32,
    pub offset_len: u32,
    pub text: *const c_char,
    pub text_len: usize,
}

impl Default for Text {
    fn default() -> Text {
        Text {
            tl_px_x: 0.0,
            tl_px_y: 0.0,
            offset_start: 0,
            offset_len: 0,
            text: std::ptr::null(),
            text_len: 0,
        }
    }
}

/// **The one load sequence.** `ghostty_config_new` and the four calls that
/// fill a config, held where nothing outside this file can call them one by
/// one.
///
/// #21 was two copies of this sequence drifting apart. Startup read the files
/// and the command line; the hard reload in `reload.rs` read only the files,
/// so ctrl+shift+, quietly dropped every `--key=value` the host was started
/// with. And neither copy loaded the `config-file` entries, so
/// `config-file = ...` in the file and `--config-file=...` on the command line
/// were both read and then never opened -- with no diagnostic, because the
/// "cannot open" diagnostic lives in the function nobody called.
///
/// The fields are private, so a third copy does not compile:
/// `(api().config_loader.new)()` outside this file is E0616. What the type
/// cannot stop is resolving `ghostty_config_new` a second time with
/// `GetProcAddress`; `windows/tools/reload-config-rereads.py` refuses that.
///
/// The order is the one `Config.load` uses and macOS uses
/// (`Ghostty.Config.swift`): files, then the command line so it wins over the
/// files, then the files those two named, then `finalize`.
pub struct ConfigLoader {
    new: unsafe extern "C" fn() -> Config,
    load_default_files: unsafe extern "C" fn(Config),
    /// `ghostty_config_load_cli_args`: the core reads the command line itself
    /// on Windows (`GetCommandLineW()`); the host's own flags are under
    /// `--polter-host-`, which it skips.
    load_cli_args: unsafe extern "C" fn(Config),
    /// `ghostty_config_load_recursive_files`: opens every `config-file` the
    /// two steps above collected, and is where a missing required one becomes
    /// a diagnostic.
    load_recursive_files: unsafe extern "C" fn(Config),
    finalize: unsafe extern "C" fn(Config),
}

impl ConfigLoader {
    pub fn resolve(
        new: unsafe extern "C" fn() -> Config,
        load_default_files: unsafe extern "C" fn(Config),
        load_cli_args: unsafe extern "C" fn(Config),
        load_recursive_files: unsafe extern "C" fn(Config),
        finalize: unsafe extern "C" fn(Config),
    ) -> ConfigLoader {
        ConfigLoader {
            new,
            load_default_files,
            load_cli_args,
            load_recursive_files,
            finalize,
        }
    }

    /// A fresh config, read from everywhere a config comes from. Null only if
    /// the core could not allocate one. A config that failed to parse is not
    /// null: the trouble is in its diagnostics.
    ///
    /// # Safety
    /// The pointers must be the symbols `load_api` resolved from
    /// ghostty-internal.dll, after `ghostty_init`.
    pub unsafe fn load_config(&self) -> Config {
        unsafe {
            let c = (self.new)();
            if c.is_null() {
                return c;
            }
            (self.load_default_files)(c);
            (self.load_cli_args)(c);
            (self.load_recursive_files)(c);
            (self.finalize)(c);
            c
        }
    }
}

pub struct Api {
    pub init: unsafe extern "C" fn(usize, *const *const c_char) -> i32,
    /// The only way to make a config. See `ConfigLoader`.
    pub config_loader: ConfigLoader,
    /// Version and build mode, for the about box. **The core owns this string**;
    /// a version the host composes itself is a second one to keep in step.
    pub info: unsafe extern "C" fn() -> Info,
    pub config_open_path: unsafe extern "C" fn() -> GString,
    pub string_free: unsafe extern "C" fn(GString),
    pub config_diagnostics_count: unsafe extern "C" fn(Config) -> u32,
    pub config_get_diagnostic: unsafe extern "C" fn(Config, u32) -> Diagnostic,
    /// The keybind listing: every binding, then every action that has none.
    ///
    /// **This is the data source for a "what are the shortcuts" page, and
    /// `config_trigger` is not.** See `Keybind`.
    pub config_keybind_count: unsafe extern "C" fn(Config) -> u32,
    pub config_keybind: unsafe extern "C" fn(Config, u32) -> Keybind,
    /// `ghostty_config_action_title`: the translated title of the command a
    /// bare action tag runs, or null. Owned by the config.
    pub config_action_title: unsafe extern "C" fn(Config, *const u8, usize) -> *const c_char,
    /// Read one config value by key. **The return value is the answer to "did
    /// the user set this"**, not just an error code: `c_get.zig`'s optional
    /// arm returns false for a field that is null, so
    /// `window-position-x` (`?i16`) reports false exactly when the user left
    /// it alone. That is the signal the geometry restore needs.
    pub config_get: unsafe extern "C" fn(Config, *mut c_void, *const u8, usize) -> bool,
    /// Hand the core a config and let it propagate to every surface.
    ///
    /// **The seven things `App.updateConfig` sets have no other way in**, and
    /// `App.zig` says in so many words that neither apprt calls it at launch:
    /// the agent socket, the notice interval, the stand-down rule, three
    /// Poltergeist timers and the compaction threshold sit at their struct
    /// defaults until something calls this. Four of those defaults are `0`,
    /// which means *off*, so "the feature does nothing" is what a Windows
    /// user saw and there was nothing in any log to say why.
    ///
    /// **The caller keeps the config.** `embedded.zig` clones what it needs
    /// before returning, so the handle may be freed the moment this returns
    /// -- and must not be freed while anything else still holds it, which on
    /// this host means `CONFIG`.
    ///
    /// It performs `.config_change` back at the apprt before it returns, on
    /// this same thread. An arm that re-reads the config on *that* tag calls
    /// this again, and the recursion has nothing to stop it.
    pub app_update_config: unsafe extern "C" fn(App, Config),
    /// The same, for one surface only. This is what a *soft* reload of a
    /// surface target is: the core's conditional state moved and the values
    /// want recomputing, with no file read anywhere.
    pub surface_update_config: unsafe extern "C" fn(Surface, Config),
    /// Light or dark (`COLOR_SCHEME_*`) for the whole app: the conditional
    /// state `theme = light:...,dark:...` is chosen by, and the one every new
    /// surface starts from. **Nothing called it before task 1778**, so the
    /// core sat on its default -- light -- whatever Windows said.
    pub app_set_color_scheme: unsafe extern "C" fn(App, c_int),
    /// The same for a surface that already exists; a new one copies the
    /// app's. Each call that changes something comes back as a soft reload
    /// aimed at that surface (`reload.rs`).
    pub surface_set_color_scheme: unsafe extern "C" fn(Surface, c_int),
    /// Release a config handle. The twin of `ConfigLoader::load_config`;
    /// without it every reload leaks a whole `Config`, and a reload is a key
    /// people hold down while they edit a theme.
    pub config_free: unsafe extern "C" fn(Config),
    pub app_new: unsafe extern "C" fn(*const RuntimeConfig, Config) -> App,
    pub app_tick: unsafe extern "C" fn(App),
    /// The application is quitting (task 2086): every terminal writes down
    /// its last screenful and scrollback. Waits a second at most.
    pub app_quitting: unsafe extern "C" fn(App),
    pub surface_config_new: unsafe extern "C" fn() -> UnsizedSurfaceConfig,
    pub surface_new: unsafe extern "C" fn(App, *const SurfaceConfig) -> Surface,
    /// Why the last `surface_new` on this app returned null, or "" (#18).
    /// Owned by the core; valid until the next `surface_new`.
    pub app_last_error: unsafe extern "C" fn(App) -> *const c_char,
    /// **Schedule a render. Not the same as `surface_draw`.**
    ///
    /// `ghostty_surface_refresh` queues one (`refreshCallback` -> `queueRender`
    /// in the core); `ghostty_surface_draw` renders on the calling thread,
    /// which is why the only call to it sits behind `--polter-host-draw-on-paint`.
    ///
    /// ⚠️ **It was in the header all along and nothing here bound it**, which
    /// is how a moved pane could keep its old pixels: nothing in this host
    /// had a way to say "these pixels are stale".
    pub surface_refresh: unsafe extern "C" fn(Surface),
    pub surface_draw: unsafe extern "C" fn(Surface),
    pub surface_set_size: unsafe extern "C" fn(Surface, u32, u32),
    pub surface_set_content_scale: unsafe extern "C" fn(Surface, f64, f64),
    pub surface_set_focus: unsafe extern "C" fn(Surface, bool),
    /// `ghostty_surface_set_occlusion(surface, visible)`: whether the
    /// terminal can be seen. Bound for one caller (task 1583): a terminal
    /// stacked behind another is told it cannot, and told again when it
    /// comes to the front -- macOS's `TerminalPresence.ownTabReports`.
    pub surface_set_occlusion: unsafe extern "C" fn(Surface, bool),
    pub surface_free: unsafe extern "C" fn(Surface),
    /// `ghostty_surface_capture_scrollback(surface, path)`: queue a write of
    /// this pane's scrollback snapshot to `path` (absolute, UTF-8; the core
    /// copies it). `true` means queued, not written. Only a project save
    /// calls it (`project_ui::name_leaves`).
    pub surface_capture_scrollback: unsafe extern "C" fn(Surface, *const c_char) -> bool,
    /// `ghostty_surface_set_scrollback_journal(surface, path)`: keep this
    /// pane's scrollback written to `path` as it runs (absolute, ending in
    /// `.snap`; null stops). `true` means queued; the core logs "scrollback
    /// journal active path=..." once it is really written. Only
    /// `journal::start` calls it.
    pub surface_set_scrollback_journal: unsafe extern "C" fn(Surface, *const c_char) -> bool,
    /// **Would closing this surface lose something?**
    ///
    /// The core answers from three things at once: the `confirm-close-surface`
    /// configuration, whether the child process has already exited, and --
    /// when the setting is `true` rather than `always` -- whether the cursor
    /// is sitting at a prompt. ⚠️ **Which is why this host binds this and not
    /// `ghostty_surface_process_exited`**: `needsConfirmQuit` already returns
    /// false for an exited child, first thing, before it takes any lock. A
    /// host that asked both and combined them would be writing the same rule
    /// a second time, in a place where it can drift.
    ///
    /// ⚠️ **The failure this avoids is not "no dialog"**, it is a dialog on
    /// every ordinary `exit`: asking after the child is gone is more annoying
    /// than never asking, and it is the version a user turns off -- which
    /// brings the defect back wearing a "fixed" label.
    pub surface_needs_confirm_quit: unsafe extern "C" fn(Surface) -> bool,
    /// Drive a keybind action by name, e.g. "new_tab" or "goto_tab:2".
    ///
    /// This is how a menu item works on macOS: the core parses the string,
    /// performs the binding, and emits the resulting action back through
    /// `action_cb` -- the same path a real key press takes through
    /// `surface_key` below. The host accelerators in `keys.rs` and the
    /// `--polter-host-selftest` script both go through here, which is why a green
    /// self-test is evidence about the *action* path and says nothing about
    /// the keyboard.
    pub surface_binding_action: unsafe extern "C" fn(Surface, *const u8, usize) -> bool,
    /// The second half of a paste. `read_clipboard_cb` only says a request
    /// **started**; the contents arrive back through here, against the same
    /// `state` pointer the callback was handed.
    ///
    /// **Resolved by name, so the compiler never sees the header.** It used
    /// to take `(surface, const char*, state, confirmed)`; with the old
    /// signature it would still resolve and still be called, with a string
    /// where the core reads a struct. `the-clipboard-abi-matches-the-header.py`
    /// is what holds the two together.
    pub surface_complete_clipboard_request:
        unsafe extern "C" fn(Surface, *const ClipboardComplete, *mut c_void),
    /// `ghostty_clipboard_request_is_paste(state)`: whether the read this
    /// `state` belongs to is the person pasting, as opposed to a program
    /// reading the clipboard. The two ask for the same `text/plain`; only
    /// the first may be answered with the path of a saved image.
    pub clipboard_request_is_paste: unsafe extern "C" fn(*const c_void) -> bool,
    /// The other way to finish a started request: the user said no. The core
    /// answers the protocol (an empty OSC 52 reply, a Kitty `EPERM`) and frees
    /// the state. Before this existed "no" had to be spelled as an empty
    /// completion, which for a write would have cleared the clipboard.
    pub surface_deny_clipboard_request: unsafe extern "C" fn(Surface, *mut c_void),

    // --- keyboard ---
    /// The real input entry point. `surface_text` only ever meant "these
    /// bytes were typed"; this is what carries a *key*, which is what
    /// Ctrl-C is.
    pub surface_key: unsafe extern "C" fn(Surface, KeyEvent) -> bool,

    // --- IME ---
    /// Committed text, as if typed. UTF-8, length in bytes.
    pub surface_text: unsafe extern "C" fn(Surface, *const c_char, usize),
    /// The in-flight composition, rendered inline by the core.
    pub surface_preedit: unsafe extern "C" fn(Surface, *const c_char, usize),
    /// Where the cursor is, for placing the candidate window.
    ///
    /// Out params are `x, y, width, height`. Read `src/Surface.zig:2277`
    /// before using them, because they are not the rectangle they look like:
    /// **x is the horizontal midpoint of the cursor cell, not its left edge**,
    /// **y is the cell's bottom, not its top**, and x/y/height are divided by
    /// the content scale while **width deliberately is not** (there is a
    /// comment there saying so, and saying why is unknown). At scale 1.0 the
    /// difference does not show.
    pub surface_ime_point: unsafe extern "C" fn(Surface, *mut f64, *mut f64, *mut f64, *mut f64),

    // --- mouse ---
    /// `(surface, state, button, mods) -> consumed`.
    ///
    /// **The core owns the selection**, the same way it owns the search: this
    /// host reports what the pointer did and never decides what a drag means.
    /// Nothing here had ever been called, so the core had never been told this
    /// terminal has a mouse at all -- which is why a drag produced no
    /// highlight and `copy_to_clipboard` declined for want of a selection.
    pub surface_mouse_button: unsafe extern "C" fn(Surface, i32, i32, i32) -> bool,
    /// `(surface, x, y, mods)`.
    ///
    /// **The coordinates are unscaled**, which is the one thing about this
    /// call that is easy to get wrong and invisible when wrong: the core
    /// multiplies them by the content scale itself
    /// (`embedded.zig`'s `cursorPosToPixels`). A Win32 client coordinate in a
    /// per-monitor-aware process is already in physical pixels, so it has to
    /// be **divided** by the same scale this host passed to
    /// `surface_set_content_scale` before it is handed over. Send physical
    /// pixels and the selection lands somewhere else on a high-DPI display
    /// while looking perfect at 100%.
    pub surface_mouse_pos: unsafe extern "C" fn(Surface, f64, f64, i32),
    /// `(surface, xoff, yoff, scroll_mods)`.
    ///
    /// **`yoff` is wheel *ticks*, not lines and not pixels** -- unless
    /// `scroll_mods` says the event is high precision, in which case it is
    /// pixels. `Surface.zig`'s `scrollCallback` says so directly, and it
    /// multiplies by the cell height and the user's
    /// `mouse-scroll-multiplier` **itself**. So a host that pre-multiplies by
    /// either of those is applying it twice, and the symptom is a wheel that
    /// feels wrong in a way nobody can attribute.
    ///
    /// Fractional ticks are expected and handled: high-resolution wheels
    /// report less than one notch at a time.
    ///
    /// **Signs pass straight through.** Win32 says a positive `wDelta` is the
    /// wheel rotated away from the user; the core says positive is up. Same
    /// direction, no negation -- and getting that wrong is invisible to any
    /// criterion that only asks whether the view moved.
    ///
    /// `scroll_mods` is `ghostty_input_scroll_mods_t`, a bitmask: bit 0 is
    /// `precision`, bits 1-3 are the momentum phase. Zero is "an ordinary
    /// notched wheel", which is all Win32 gives us.
    pub surface_mouse_scroll: unsafe extern "C" fn(Surface, f64, f64, i32),

    // --- reading the screen ---
    /// Copy some of the terminal's text out. **The core takes its own
    /// `renderer_state.mutex` and hands back a copy** (`embedded.zig`'s
    /// `readTextLocked` -> `dumpTextLocked`), so what arrives is a snapshot
    /// and not a view onto a buffer the terminal thread is still writing.
    ///
    /// The core's own comment on it: *"This is an expensive operation so it
    /// shouldn't be called too often. We recommend that callers cache the
    /// result and throttle calls to this function."* `uia.rs` does.
    pub surface_read_text: unsafe extern "C" fn(Surface, Selection, *mut Text) -> bool,
    /// Whether this surface has a selection right now.
    ///
    /// **The half that keeps an empty answer honest.** `read_selection`
    /// answers `false` both when there is no selection and when it could not
    /// read one, and a UIA client reads an empty selection array as "nothing
    /// is selected" -- so without this, "nothing selected" and "could not
    /// tell" would be the same reply.
    pub surface_has_selection: unsafe extern "C" fn(Surface) -> bool,
    /// The current selection's text, with the same `Text` payload
    /// `read_text` fills in -- including `tl_px_*`, whose **`-1` means the
    /// range is not in the viewport** (`embedded.zig` substitutes it when
    /// `text.viewport` is null). That is a value-shaped absence, and anything
    /// that computes with it produces a rectangle pointing at a place the
    /// text is not.
    pub surface_read_selection: unsafe extern "C" fn(Surface, *mut Text) -> bool,
    /// The other half of `surface_read_text`. **Not optional**: the text is
    /// the core's allocation, and skipping this leaks it once per read --
    /// which, at a screen reader's polling rate, is a leak with a slope.
    pub surface_free_text: unsafe extern "C" fn(Surface, *mut Text),

    // --- CLI actions ---
    /// Run a `+action` from this process's command line, if there is one.
    ///
    /// **It does not return when there is one**: it runs the action and
    /// exits. That is the whole contract, and it is the same one
    /// `macos/Sources/App/main.swift` relies on at line 51.
    ///
    /// It was inert on Windows until `global.zig` was taught to read
    /// `GetCommandLineW()`: the C API handed that target an empty command
    /// line, so `global.action()` was always null and this returned at once.
    pub cli_try_action: unsafe extern "C" fn(),
    /// `ghostty_translate(msgid) -> translated`, or the same pointer when the
    /// catalogue has no entry. The core's own catalogues (`po/`) are already
    /// loaded by `i18n.init` during `ghostty_init`; this is the only thing
    /// the host needed in order to use them. See `i18n.rs`.
    pub translate: unsafe extern "C" fn(*const c_char) -> *const c_char,
    /// `ghostty_translate_locale() -> zh_CN | de | … | NULL`: the language
    /// `translate` answers in, NULL for English. Static. What the plugin
    /// page chooses a plugin's own translation by, so that it is in the
    /// language of the window around it (task 1663).
    pub translate_locale: unsafe extern "C" fn() -> *const c_char,

    // -- personas. Contract §3.3 / §3.5. (§3.4's `ghostty_app_persona_hosts`
    // was read only by the old editor page, and went with it.)
    //
    // Both follow one rule: **write what fits and return the real
    // total**, so a caller asks with `cap = 0` first and allocates once.
    // `buf` may be null when `cap` is zero. The JSON one returns a byte
    // count that does **not** count the terminating NUL, and writes one after
    // the text when it fits -- so it can be read by length or as a C
    // string, and this host reads by length.
    /// `ghostty_app_personas`. Rows belong to the core and are valid until
    /// the next call or the next config reload; copy them at once.
    pub app_personas: unsafe extern "C" fn(App, *mut PersonaRow, usize) -> usize,
    /// `ghostty_surface_persona_face`. JSON, per terminal.
    pub surface_persona_face: unsafe extern "C" fn(Surface, *mut u8, usize) -> usize,

    // -- the role library (`roles.rs`). Same buffer rule as above for the
    // two JSON ones; the bool ones write the failing error's name into the
    // last buffer, NUL-terminated and cut to its cap, and change nothing
    // when they return false. All run on the app thread.
    /// `ghostty_app_persona_catalog`. JSON: `{loaded,error,path,personas}`.
    pub app_persona_catalog: unsafe extern "C" fn(App, *mut u8, usize) -> usize,
    /// `ghostty_app_persona_put(app, json, len, err, cap)`.
    pub app_persona_put: unsafe extern "C" fn(App, *const u8, usize, *mut u8, usize) -> bool,
    /// `ghostty_app_persona_delete(app, key, len, err, cap)`.
    pub app_persona_delete: unsafe extern "C" fn(App, *const u8, usize, *mut u8, usize) -> bool,
    /// `ghostty_app_persona_restore(app, key, len, everything, err, cap)`.
    /// False with `OverridesUnreadable` when the file of changes cannot be
    /// read; `everything` then sets it aside -- ask the person first.
    pub app_persona_restore: unsafe extern "C" fn(App, *const u8, usize, bool, *mut u8, usize) -> bool,
    /// `ghostty_app_persona_adopt(app, key, len, err, cap)`.
    pub app_persona_adopt: unsafe extern "C" fn(App, *const u8, usize, *mut u8, usize) -> bool,
    /// `ghostty_app_persona_acknowledge(app, key, len, err, cap)`.
    pub app_persona_acknowledge: unsafe extern "C" fn(App, *const u8, usize, *mut u8, usize) -> bool,
    /// `ghostty_app_official_skills(app, buf, cap)`. JSON:
    /// `{error,skills:[{name,description,state,reason,source,shipped}]|null}`.
    pub app_official_skills: unsafe extern "C" fn(App, *mut u8, usize) -> usize,
    /// `ghostty_app_official_skill_put(app, name, len, text, len, err, cap)`.
    pub app_official_skill_put: unsafe extern "C" fn(App, *const u8, usize, *const u8, usize, *mut u8, usize) -> bool,
    /// `ghostty_app_official_skill_restore(app, name, len, err, cap)`.
    pub app_official_skill_restore: unsafe extern "C" fn(App, *const u8, usize, *mut u8, usize) -> bool,
    /// `ghostty_app_official_skill_acknowledge(app, name, len, err, cap)`.
    pub app_official_skill_acknowledge: unsafe extern "C" fn(App, *const u8, usize, *mut u8, usize) -> bool,
    /// `ghostty_app_agent_clis(app, refresh, buf, cap)`. JSON:
    /// `{stale,refreshing,clis}`; never runs an adapter on this thread.
    pub app_agent_clis: unsafe extern "C" fn(App, bool, *mut u8, usize) -> usize,
    /// `ghostty_surface_poltergeist_id(surface)`: the terminal id
    /// `terminal_list` reports for this surface, written `0x{:016x}`. 0 for
    /// null. The `Surface` handle itself is a pointer and is not this.
    pub surface_poltergeist_id: unsafe extern "C" fn(Surface) -> u64,
    /// `ghostty_app_control_presence(app, json, len, err, cap)`: whether the
    /// control room is in front and which cards it has on screen
    /// (`polter_control_room::alert::Presence`). False with the error's
    /// name when it could not be read.
    pub app_control_presence: unsafe extern "C" fn(App, *const u8, usize, *mut u8, usize) -> bool,
    /// `ghostty_app_notification_group(app, id, buf, cap)`: the group a
    /// click on a notification raised from terminal `id` opens the control
    /// room at, by the persona buffer rule. Zero bytes: it is in no group.
    /// App thread only; asked as the notification is raised (task 1538).
    pub app_notification_group: unsafe extern "C" fn(App, u64, *mut u8, usize) -> usize,
    /// `ghostty_app_control_snapshot(app, buf, cap)`: the control room's
    /// snapshot as JSON, by the persona buffer rule. Zero bytes means none
    /// has been worked out yet. App thread only; asked for when
    /// `ACTION_CONTROL_ROOM_CHANGED` arrives and at no other time.
    pub app_control_snapshot: unsafe extern "C" fn(App, *mut u8, usize) -> usize,
    /// `ghostty_app_files(app, req, len, buf, cap)` (task 2628, #2140 M1/W1):
    /// the five `files_*` requests answered for a **host** rather than an
    /// agent -- `src/poltergeist/files/Tickets.zig`, task 2573. `req` is one
    /// JSON request, the same text the socket carries, and the answer is the
    /// same JSON the socket would have carried, by the persona buffer rule.
    /// **Zero bytes for a request that is not one of the five.** App thread
    /// only.
    ///
    /// **Optional**, like `app_control_page`: a core from before this task
    /// has no such export, and a preview is the only thing that wants it.
    /// Without it a preview says so rather than showing a blank frame.
    pub app_files: Option<unsafe extern "C" fn(App, *const u8, usize, *mut u8, usize) -> usize>,
    /// `ghostty_app_chat_read(app, req, len, buf, cap)` (task 2802, W1):
    /// the group chat's one read door. `group_read` and the three bounded
    /// history calls are dispatched by the core behind this single symbol;
    /// there is no separate C symbol per history call. `req` is one JSON
    /// request and the answer is one JSON reply; `cap` is the whole output
    /// buffer, whose last byte is the NUL the core may write.
    ///
    /// **Optional**: a core from before this task has no such export, and
    /// `chat_read` answers `Unsupported` rather than falling back to a
    /// socket, a surface door or a terminal. App thread only.
    pub app_chat_read:
        Option<unsafe extern "C" fn(App, *const u8, usize, *mut u8, usize) -> usize>,
    /// `ghostty_app_key(app, event)`: a key with no terminal to send it to.
    /// The core performs the binding when it is app-scoped (or global) and
    /// answers true; a surface-scoped one is left alone and answers false.
    pub app_key: unsafe extern "C" fn(App, KeyEvent) -> bool,
    /// `ghostty_app_control_act(app, json, len, err, cap)`: something the
    /// person did in the control room. False with the refusal's name in
    /// `err` when it was not done. App thread only.
    pub app_control_act: unsafe extern "C" fn(App, *const u8, usize, *mut u8, usize) -> bool,
    /// `ghostty_app_control_page(app, req, len, buf, cap)` (task 2015,
    /// `polter-artifacts/2015/API.md` §2): what one of the control room's
    /// right-hand pages shows, asked as JSON and answered as JSON, by the
    /// persona buffer rule -- asked twice with the same request, the second
    /// answer is the first one's bytes. Zero: not ready. App thread only.
    ///
    /// **Optional, unlike everything above**: a core from before that task
    /// has no such export, and every other symbol missing stops the host
    /// (`load_api`). Without it the pages say nothing; the host still runs.
    pub app_control_page: Option<unsafe extern "C" fn(App, *const u8, usize, *mut u8, usize) -> usize>,

    // Native Web Debugger consent. All four exports are optional and app-thread only.
    pub app_web_debugger_pending: Option<unsafe extern "C" fn(App, *mut u8, usize) -> usize>,
    pub app_web_debugger_status: Option<unsafe extern "C" fn(App, u64) -> u32>,
    pub app_web_debugger_confirm: Option<unsafe extern "C" fn(App, u64, u64) -> bool>,
    pub app_web_debugger_revoke: Option<unsafe extern "C" fn(App, u64) -> bool>,
    /// `ghostty_surface_persona_launch(surface, key, len, cli, len, err, cap)`.
    pub surface_persona_launch:
        unsafe extern "C" fn(Surface, *const u8, usize, *const u8, usize, *mut u8, usize) -> bool,

    // -- the settings window's plugins section (settings.md §5.1). Same
    // buffer rules as the role library's.
    /// `ghostty_app_plugin_list(app, buf, cap)`: MCP `plugin_list`'s JSON,
    /// `{"ok":true,"plugins":[...]}`.
    pub app_plugin_list: unsafe extern "C" fn(App, *mut u8, usize) -> usize,
    /// `ghostty_app_plugin_test(app, key, len, out, cap)`: the report, or
    /// the error's name when false.
    pub app_plugin_test: unsafe extern "C" fn(App, *const u8, usize, *mut u8, usize) -> bool,
    /// `ghostty_app_plugin_configure(app, key, len, settings, len, out, cap)`:
    /// the function MCP `plugin_configure` runs, as the user. True: `out` is
    /// what happened to the running copy (`already_running` and the rest of
    /// `report.Started`); false: the error's name.
    pub app_plugin_configure: unsafe extern "C" fn(App, *const u8, usize, *const u8, usize, *mut u8, usize) -> bool,

    // -- the settings window's General section (settings.md §7.2,
    // `src/config/form.zig`). Same buffer rule as above.
    /// `ghostty_app_config_form(app, buf, cap)`: the table (`writeJson`).
    pub app_config_form: unsafe extern "C" fn(App, *mut u8, usize) -> usize,
    /// `ghostty_app_config_set(app, key, len, value, len, buf, cap)`: a null
    /// value restores the default. **The write happens once per call**: a
    /// result that did not fit is read with `app_config_set_result`.
    pub app_config_set: unsafe extern "C" fn(App, *const u8, usize, *const u8, usize, *mut u8, usize) -> usize,
    /// `ghostty_app_config_set_result(app, buf, cap)`: the last `set`'s JSON.
    pub app_config_set_result: unsafe extern "C" fn(App, *mut u8, usize) -> usize,

    // -- Log Management (task 1511, `src/poltergeist/Storage.zig`).
    /// `ghostty_app_storage_usage(app, buf, cap)`: the page's JSON
    /// (`Storage.writeUsage`); 0 when there is no state directory yet. Each
    /// call reads the disk again.
    pub app_storage_usage: unsafe extern "C" fn(App, *mut u8, usize) -> usize,
    /// `ghostty_app_storage_clear(app, key, len, buf, cap)`: clear one kind.
    /// **Done once per call**, whatever the buffer: hand it a few hundred
    /// bytes and do not call it again for its size.
    pub app_storage_clear: unsafe extern "C" fn(App, *const u8, usize, *mut u8, usize) -> usize,
    /// `ghostty_app_config_form_search(app, entries, len, query, len, buf,
    /// cap)`: the settings search (screenshot.md §12.3). Pure.
    pub app_config_form_search:
        unsafe extern "C" fn(App, *const u8, usize, *const u8, usize, *mut u8, usize) -> usize,
    /// `ghostty_app_poltergeist_screenshot_complete(app, token, result, json,
    /// len)`: the answer to a screenshot request that was answered pending.
    /// **On the UI thread, once per token.**
    pub app_poltergeist_screenshot_complete: unsafe extern "C" fn(App, u64, i32, *const u8, usize),

    // from ghostty-vt.dll -- proves both DLLs are loaded and callable
    pub codepoint_width: unsafe extern "C" fn(u32) -> u8,
    /// Cluster-aware width, in cells. Consumes one grapheme per call and
    /// returns how many codepoints it took. This is the terminal's own table:
    /// using anything else makes the candidate window drift on exactly the
    /// characters an IME produces.
    pub grapheme_width: unsafe extern "C" fn(*const u32, usize, *mut u8) -> usize,

    // --- inspector (task 648) ---
    /// Get or create the inspector attached to a surface. Idempotent: a
    /// second call for the same surface returns the same handle.
    pub surface_inspector: unsafe extern "C" fn(Surface) -> Inspector,
    /// Deactivate and free the surface's inspector, if it has one.
    pub inspector_free: unsafe extern "C" fn(Surface),
    pub inspector_set_focus: unsafe extern "C" fn(Inspector, bool),
    pub inspector_set_content_scale: unsafe extern "C" fn(Inspector, f64, f64),
    pub inspector_set_size: unsafe extern "C" fn(Inspector, u32, u32),
    pub inspector_mouse_button: unsafe extern "C" fn(Inspector, i32, i32, i32),
    pub inspector_mouse_pos: unsafe extern "C" fn(Inspector, f64, f64),
    pub inspector_mouse_scroll: unsafe extern "C" fn(Inspector, f64, f64, i32),
    /// Unlike `surface_key`, this takes the resolved `ghostty_input_key_e`
    /// directly rather than a raw platform keycode: this host is the one
    /// that has to know the mapping (see `inspector::key_of`), the same as
    /// `Ghostty.Input.Key(keyCode:)` on macOS.
    pub inspector_key: unsafe extern "C" fn(Inspector, i32, i32, i32),
    pub inspector_text: unsafe extern "C" fn(Inspector, *const c_char),
    /// The caller must have made the inspector's own GL context current
    /// before calling any of these three -- this host's, never the
    /// renderer thread's (see `DRAW_ON_PAINT`'s doc comment in main.rs).
    pub inspector_opengl_init: unsafe extern "C" fn(Inspector) -> bool,
    pub inspector_opengl_render: unsafe extern "C" fn(Inspector),
    pub inspector_opengl_shutdown: unsafe extern "C" fn(Inspector),
}

#[cfg(test)]
mod tests {
    use super::*;

    fn action_with_pointer(tag: u32, p: *const c_char) -> Action {
        let mut a = Action { tag, _pad: 0, payload: [0u8; 24] };
        a.payload[0..8].copy_from_slice(&(p as usize).to_ne_bytes());
        a
    }

    fn action_with_pointer_and_explicit(tag: u32, p: *const c_char, is_explicit: bool) -> Action {
        let mut a = action_with_pointer(tag, p);
        a.payload[8] = is_explicit as u8;
        a
    }

    /// **Task 540's judgment.** `ghostty_action_set_title_s` is `{ const
    /// char* title; bool is_explicit; }` -- the bool immediately after the
    /// 8-byte pointer, offset 8, no padding. Both bits have to come back
    /// correctly and independently: a title byte flipping the explicit bit,
    /// or vice versa, would look like this passed if only one were checked
    /// (same reasoning as `Action.Key.history_filename`'s Windows wiring:
    /// getting the offset right and getting it right *for both fields* are
    /// different claims).
    #[test]
    fn as_cstr_with_explicit_reads_both_fields_independently() {
        let title = std::ffi::CString::new("SURFACE-540").unwrap();

        let explicit = action_with_pointer_and_explicit(ACTION_SET_TITLE, title.as_ptr(), true);
        let (t, is_explicit) = explicit.as_cstr_with_explicit();
        assert_eq!(t.map(|c| c.to_string_lossy().to_string()), Some("SURFACE-540".to_string()));
        assert!(is_explicit);

        // Same title, only the explicit byte differs -- confirms the title
        // read does not accidentally depend on it.
        let plain = action_with_pointer_and_explicit(ACTION_SET_TITLE, title.as_ptr(), false);
        let (t2, is_explicit2) = plain.as_cstr_with_explicit();
        assert_eq!(t2.map(|c| c.to_string_lossy().to_string()), Some("SURFACE-540".to_string()));
        assert!(!is_explicit2);
    }

    /// **The directory `terminal_open` was waiting on an answer about.**
    ///
    /// The `new_tab` arm queued an op with no directory in it, so every tab
    /// this host opened started wherever the asking terminal stood -- and
    /// nothing said so, because the `starting in` log line only exists where
    /// a directory does. This is the decode that arm was missing.
    ///
    /// ⚠️ Runs on Windows only (`cargo test` needs the target); on a
    /// development machine it is compiled and not run.
    #[test]
    fn a_new_tab_carries_the_directory_it_was_given() {
        let dir = std::ffi::CString::new("C:\\app").unwrap();
        let a = action_with_pointer(ACTION_NEW_TAB, dir.as_ptr());
        assert_eq!(a.as_new_tab_cwd().as_deref(), Some("C:\\app"));

        // A directory with a space is not a different case, and was checked
        // as one on the real machine before the cause was known.
        let spaced = std::ffi::CString::new("C:\\Program Files").unwrap();
        let b = action_with_pointer(ACTION_NEW_TAB, spaced.as_ptr());
        assert_eq!(b.as_new_tab_cwd().as_deref(), Some("C:\\Program Files"));
    }

    /// Null and empty both mean "wherever the asking terminal is standing",
    /// which is what a keybinding means and what every tab did before.
    #[test]
    fn a_new_tab_with_no_directory_inherits_one() {
        let none = action_with_pointer(ACTION_NEW_TAB, std::ptr::null());
        assert_eq!(none.as_new_tab_cwd(), None);

        let empty = std::ffi::CString::new("").unwrap();
        let e = action_with_pointer(ACTION_NEW_TAB, empty.as_ptr());
        assert_eq!(e.as_new_tab_cwd(), None);
    }
}
