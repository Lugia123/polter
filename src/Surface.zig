//! Surface represents a single terminal "surface". A terminal surface is
//! a minimal "widget" where the terminal is drawn and responds to events
//! such as keyboard and mouse. Each surface also creates and owns its pty
//! session.
//!
//! The word "surface" is used because it is left to the higher level
//! application runtime to determine if the surface is a window, a tab,
//! a split, a preview pane in a larger window, etc. This struct doesn't care:
//! it just draws and responds to events. The events come from the application
//! runtime so the runtime can determine when and how those are delivered
//! (i.e. with focus, without focus, and so on).
const Surface = @This();

const apprt = @import("apprt.zig");
pub const Mailbox = apprt.surface.Mailbox;
pub const Message = apprt.surface.Message;

const std = @import("std");
const builtin = @import("builtin");
const assert = @import("quirks.zig").inlineAssert;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const global = @import("global.zig");
const oni = @import("oniguruma");
const simd = @import("simd/main.zig");
const crash = @import("crash/main.zig");
const unicode = @import("unicode/main.zig");
const rendererpkg = @import("renderer.zig");
const termio = @import("termio.zig");
const poltergeistpkg = @import("poltergeist/main.zig");
const CommandHistory = @import("CommandHistory.zig");
const font = @import("font/main.zig");
const Command = @import("Command.zig");
const terminal = @import("terminal/main.zig");
const configpkg = @import("config.zig");
const Duration = configpkg.Config.Duration;
const input = @import("input.zig");
const App = @import("App.zig");
const internal_os = @import("os/main.zig");
const inspectorpkg = @import("inspector/main.zig");
const SurfaceMouse = @import("surface_mouse.zig");
const ProcessInfo = @import("pty.zig").ProcessInfo;

const log = std.log.scoped(.surface);

// The renderer implementation to use.
const Renderer = rendererpkg.Renderer;

/// Minimum window size in cells. This is used to prevent the window from
/// being resized to a size that is too small to be useful. These defaults
/// are chosen to match the default size of Mac's Terminal.app, but is
/// otherwise somewhat arbitrary.
pub const min_window_width_cells: u32 = 10;
pub const min_window_height_cells: u32 = 4;

/// The maximum number of key tables that can be active at any
/// given time. `activate_key_table` calls after this are ignored.
const max_active_key_tables = 8;

/// Unique ID used to identify this surface for IPC purposes. It is
/// exposed to the commands running in surfaces as the environment variable
/// GHOSTTY_SURFACE_ID. It must not be zero as zero is used to incicate a null
/// value when communicating an ID over DBus as DBus does not allow null/maybe
/// values.
id: u64,

/// Allocator
alloc: Allocator,

/// The app that this surface is attached to.
app: *App,

/// The windowing system surface and app.
rt_app: *apprt.runtime.App,
rt_surface: *apprt.runtime.Surface,

/// The font structures
font_grid_key: font.SharedGridSet.Key,
font_size: font.face.DesiredSize,
font_metrics: font.Metrics,

/// This keeps track of if the font size was ever modified. If it wasn't,
/// then config reloading will change the font. If it was manually adjusted,
/// we don't change it on config reload since we assume the user wants
/// a specific size.
font_size_adjusted: bool,

/// The renderer for this surface.
renderer: Renderer,

/// The render state
renderer_state: rendererpkg.State,

/// The renderer thread manager
renderer_thread: rendererpkg.Thread,

/// The actual thread
renderer_thr: std.Thread,
renderer_start: std.Io.Event = .unset,
renderer_start_aborted: bool = false,

/// Mouse state.
mouse: Mouse,

/// Keyboard input state.
keyboard: Keyboard,

/// A currently pressed key. This is used so that we can send a keyboard
/// release event when the surface is unfocused. Note that when the surface
/// is refocused, a key press event may not be sent again -- this depends
/// on the apprt (UI framework) in use, but we want to consistently send
/// a release.
///
/// This is only sent when a keypress event results in a key event being
/// sent to the pty. If it is consumed by a keybinding or other action,
/// this is not set.
///
/// Also note the utf8 value is not valid for this event so some unfocused
/// release events may not send exactly the right data within Kitty keyboard
/// events. This seems unspecified in the spec so for now I'm okay with
/// this. Plus, its only for release events where the key text is far
/// less important.
pressed_key: ?input.KeyEvent = null,

/// The hash value of the last keybinding trigger that we performed. This
/// is only set if the last key input matched a keybinding, consumed it,
/// and performed it. This is used to prevent sending release/repeat events
/// for handled bindings.
last_binding_trigger: u64 = 0,

/// The terminal IO handler.
io: termio.Termio,
io_thread: termio.Thread,
io_thr: std.Thread,

/// Terminal inspector
inspector: ?*inspectorpkg.Inspector = null,

/// All our sizing information.
size: rendererpkg.Size,

/// The configuration derived from the main config. We "derive" it so that
/// we don't have a shared pointer hanging around that we need to worry about
/// the lifetime of. This makes updating config at runtime easier.
config: DerivedConfig,

/// The conditional state of the configuration. This can affect
/// how certain configurations take effect such as light/dark mode.
/// This is managed completely by Ghostty core but an apprt action
/// is sent whenever this changes.
config_conditional_state: configpkg.ConditionalState,

/// This is set to true if our IO thread notifies us our child exited.
/// This is used to determine if we need to confirm, hold open, etc.
child_exited: bool = false,
managed_cli_key: ?poltergeistpkg.WebDebuggerLaunch.Key = null,
managed_tab_rollback: App.ManagedCliTab.Rollback = .{},
managed_search_updates: @import("renderer/message.zig").SearchUpdates = .{},
// Written on main after joining search, read by the search producer.
managed_search_generation: u64 = 1,
managed_search_stop: std.atomic.Value(bool) = .init(false),
managed_search_ended: std.atomic.Value(u64) = .init(0),

/// We maintain our focus state and assume we're focused by default.
/// If we're not initially focused then apprts can call focusCallback
/// to let us know.
focused: bool = true,

/// Whether this surface may be visible. Unknown visibility is considered
/// visible so reporting remains conservative.
visible: bool = true,

/// Used to determine whether to continuously scroll.
selection_scroll_active: bool = false,

/// True if the surface is in read-only mode. When read-only, no input
/// is sent to the PTY but terminal-level operations like selections,
/// (native) scrolling, and copy keybinds still work. Warn before quit is
/// always enabled in this state.
readonly: bool = false,

/// Used to send notifications that long running commands have finished.
/// Requires that shell integration be active. Should represent a nanosecond
/// precision timestamp. It does not necessarily need to correspond to the
/// actual time, but we must be able to compare two subsequent timestamps to get
/// the wall clock time that has elapsed between timestamps.
command_timer: ?std.Io.Timestamp = null,

/// Search state
search: ?Search = null,

/// Used to rate limit BEL handling.
last_bell_time: ?std.Io.Timestamp = null,

/// What Poltergeist last put on this tab, so an unchanged state does not
/// rewrite the title on every event.
poltergeist_tab_mark: poltergeistpkg.Bus.TabMark = .none,

/// Whether the mark this surface last wrote carried the shield.
///
/// Kept beside the mark rather than inside it: the shield is composed with
/// a `TabMark`, not one of its values, so the pair is what has to be
/// compared to know the tab is already saying the right thing.
poltergeist_tab_shielded: bool = false,
poltergeist_tab_role: poltergeistpkg.Bus.Role = .none,
poltergeist_tab_held: bool = false,
poltergeist_tab_may_authorise: bool = false,
poltergeist_tab_worker_mentions: bool = false,

/// The pane half of what the apprt was last told (task 1699): the colour,
/// whether workers are kept out, and the flag. Null until the first one is
/// sent, so the first `updatePoltergeistTabMark` always sends it -- a host
/// that is never told the defaults cannot tell "told none" from "not told".
poltergeist_pane: ?apprt.action.PoltergeistPane = null,

/// The persona half of this tab's mark, kept here because the action hands
/// the apprt a pointer to it and that pointer has to outlive the call.
///
/// Baseline state: no persona chosen, nobody connected, host not
/// identified. Every one of those is a thing the interface must be able to
/// draw anyway -- the window while an agent is still shaking hands answers
/// `agentPresent` false, and a host whose `clientInfo.name` we have never
/// measured is `unknown` forever -- so this is the honest empty answer, not
/// a placeholder.
poltergeist_persona: apprt.action.PoltergeistMark.Persona = .none,

/// When a real key event last arrived from the user.
///
/// Poltergeist uses this to keep out of the way: it will not type a notice
/// into a terminal somebody is currently using. Injected keys deliberately
/// do not update it, or a notice would keep pushing its own deadline back.
last_key_time: ?std.Io.Timestamp = null,

/// The pane terminal's device as `e_tdev` reads it, once `resourcePane`
/// has read it (task 1993): it does not change while the child runs, and
/// it was a `fstatat` per pane every two seconds on the app thread. Null
/// is not read yet -- a failed read is tried again, not remembered.
resource_tty: ?u32 = null,

/// When an input method last changed what it is composing here, while a
/// composition is open; null when none is (task 1578).
///
/// **The keys of a composition never reach `keyCallback`** on Windows --
/// they stop in the candidate box -- so a person typing pinyin was, to the
/// clock above, not there, and a supervisor's layout moved the pane out from
/// under them (#1577). Every update also moves `last_key_time`; this field is
/// for the case the clock cannot hold: a composition left open while the
/// person thinks, for longer than the clock's ten seconds. See `presence`.
composition_updated: ?std.Io.Timestamp = null,

/// Whether this terminal's input line is holding something unsubmitted.
///
/// **The other half of the guard above, and it is a different question.**
/// `last_key_time` asks whether a person is *here*; this asks what is in
/// front of them. They come apart in the case the user reported and meets
/// daily: half a sentence typed, eleven seconds of thinking, and the clock
/// has forgotten while the half-sentence is still on the screen.
///
/// **Unlike the clock, Poltergeist's own keys do count here**, and the
/// asymmetry is the point rather than an oversight. A key Poltergeist sends
/// is not evidence that somebody is at the keyboard, so it must not move
/// the clock -- but text Poltergeist typed and did not submit is
/// unsubmitted text like any other, and a second notice landing in it would
/// corrupt and submit it exactly the same way. The clock is about a person;
/// this is about the line.
///
/// See `poltergeist/draft.zig` for what it can and cannot see.
poltergeist_draft: poltergeistpkg.draft.Draft = .{},

/// A notice typed into this terminal was refused -- somebody at the
/// keyboard, or a draft in the line -- and has not been typed since.
/// What says a key that empties the line has something to bring back.
poltergeist_notice_refused: bool = false,

/// How many key presses this surface has encoded and handed to the pty.
///
/// **Only `sendPoltergeistKey` reads it, and it reads a difference rather
/// than a value**, so it may wrap and it may be racy against anything else;
/// neither matters for the one question it answers, which is whether the
/// call it just made produced bytes for the program in this terminal.
///
/// ⚠️ **It exists because predicting that question got it wrong.** The
/// first version of `sendPoltergeistKey` asked `keyEventIsBinding` before
/// pressing the key and reported `.binding` when the answer was yes. That
/// is not the same question: a *performable* binding that turns out not to
/// be performable is treated by `keyCallback` as though it were not there,
/// and the key is encoded and sent after all. Measured against a raw-mode
/// probe: `escape` was reported as taken by Ghostty while the program in
/// the terminal received `\x1b[27u` -- the instrument was telling a caller
/// to go to the machine in person for a key that had landed, which is worse
/// than the bare `ok` it replaced. So the fate is counted where it happens
/// instead of guessed at beforehand.
poltergeist_keys_written: u64 = 0,

/// The row the last `scroll_to_row` action actually put the viewport on.
///
/// **One request is not enough to read the next one** (task 2233). A host
/// translates a scroll position into a row number, and the number can grow
/// past the end of the list while output grows the list beneath it, so the
/// action handler needs where the previous one landed to tell a drifting
/// position from a request that went back. It records the row that was in
/// effect, not the row that was asked for: a request that was pinned past
/// the end landed one row above the live area. See `scrollRowFromHost`.
scroll_to_row_last: ?usize = null,

/// Whether Poltergeist is putting characters into this terminal right now,
/// rather than the person at its keyboard.
///
/// **The distinction `last_key_time` already draws, kept for a second
/// reader.** `typePoltergeistTextAs` and `sendPoltergeistKey` are Polter
/// typing here; a key the person pressed is not. That difference already
/// decides the keyboard clock -- Poltergeist must not read its own typing
/// as somebody being here -- and this field is where the rest of it is
/// kept, rather than spread across the callers.
///
/// ⚠️ **The viewport is the second reader (task 2233).** `scroll-to-bottom
/// = keystroke` is documented as scrolling when *the user* presses a key
/// that results in data being sent to the PTY, and an injected key is not
/// the user pressing one. A notice, a supervisor's instruction, a mention
/// or a role's launch line arriving at a terminal whose owner had scrolled
/// up to read was dragging the viewport back to the bottom, once per line
/// -- and the terminals that happens in are exactly the ones this feature
/// is for, since every notice Poltergeist types comes through here.
///
/// **Both doors, not just the key.** An injected line is a paste and its
/// submit is a key; both used to move the viewport, so this is held across
/// the whole of `typePoltergeistTextAs` and around the one `keyCallback` in
/// `sendPoltergeistKey`, and restored immediately after each.
poltergeist_typing: bool = false,

/// This terminal's own quiescence threshold, when it has been given one
/// (`setPoltergeistThreshold`); null while it uses the configured one.
poltergeist_threshold_ms: ?u64 = null,
/// Housing changes invalidate samples already in the IO-to-app mailbox.
/// The IO sampler reads this atomically at the start of a sample.
poltergeist_monitor_epoch: std.atomic.Value(u64) = .init(0),

/// The per-session token given to this surface's child process at spawn
/// (`GHOSTTY_HISTORY_TOKEN`), so shell integration can prove OSC 60
/// (command capture, see `termio/stream_handler.zig`) came from code that
/// can read its own environment, not from output the terminal is merely
/// displaying. Empty when command-history capture is off (see
/// `Config.ShellIntegrationFeatures.history`, off by default). Owned;
/// freed in `deinit`.
history_token: []const u8 = "",

/// Where verified captures for this surface are appended
/// (`CommandHistory.zig`), and the filename within it. Both owned; freed
/// in `deinit`. Empty together with `history_token` when capture is off.
history_dir: []const u8 = "",
history_filename: []const u8 = "",

/// The effect of an input event. This can be used by callers to take
/// the appropriate action after an input event. For example, key
/// input can be forwarded to the OS for further processing if it
/// wasn't handled in any way by Ghostty.
pub const InputEffect = enum {
    /// The input was not handled in any way by Ghostty and should be
    /// forwarded to other subsystems (i.e. the OS) for further
    /// processing.
    ignored,

    /// The input was handled and consumed by Ghostty.
    consumed,

    /// The input resulted in a close event for this surface so
    /// the surface, runtime surface, etc. pointers may all be
    /// unsafe to use so exit immediately.
    closed,
};

/// The search state for the surface.
const Search = struct {
    state: terminal.search.Thread,
    thread: std.Thread,

    pub fn deinit(self: *Search) void {
        // Notify the thread to stop
        self.state.stop.notify() catch |err| log.err(
            "error notifying search thread to stop, may stall err={}",
            .{err},
        );

        // Wait for the OS thread to quit
        self.thread.join();

        // Now it is safe to deinit the state
        self.state.deinit();
    }
};

/// Mouse state for the surface.
const Mouse = struct {
    /// The last tracked mouse button state by button.
    click_state: [input.MouseButton.max]input.MouseButtonState = @splat(.release),

    /// The last mods state when the last mouse button (whatever it was) was
    /// pressed or release.
    mods: input.Mods = .{},

    /// Gesture state for text selection.
    selection_gesture: terminal.SelectionGesture = .init,

    /// The last x/y sent for mouse reports.
    event_point: ?terminal.point.Coordinate = null,

    /// The pressure stage for the mouse. This should always be none if
    /// the mouse is not pressed.
    pressure_stage: input.MousePressureStage = .none,

    /// Pending scroll amounts for high-precision scrolls
    pending_scroll_x: f64 = 0,
    pending_scroll_y: f64 = 0,

    /// True if the mouse is hidden
    hidden: bool = false,

    /// True if the mouse position is currently over a link.
    over_link: bool = false,

    /// The last x/y in the cursor position for links. We use this to
    /// only process link hover events when the mouse actually moves cells.
    link_point: ?terminal.point.Coordinate = null,

    /// Return the left-click pin only if it still belongs to the active screen.
    fn activeLeftClickPin(self: *const Mouse, screens: *const terminal.ScreenSet) ?*terminal.Pin {
        return self.selection_gesture.validatedLeftClickPin(screens);
    }
};

/// Keyboard state for the surface.
pub const Keyboard = struct {
    /// The currently active key sequence for the surface. If this is null
    /// then we're not currently in a key sequence.
    sequence_set: ?*const input.Binding.Set = null,

    /// The queued keys when we're in the middle of a sequenced binding.
    /// These are flushed when the sequence is completed and unconsumed or
    /// invalid.
    ///
    /// This is naturally bounded due to the configuration maximum
    /// length of a sequence.
    sequence_queued: std.ArrayListUnmanaged(termio.Message.WriteReq) = .empty,

    /// The stack of tables that is currently active. The first value
    /// in this is the first activated table (NOT the default keybinding set).
    ///
    /// This is bounded by `max_active_key_tables`.
    table_stack: std.ArrayListUnmanaged(struct {
        set: *const input.Binding.Set,
        once: bool,
    }) = .empty,

    /// The last handled binding. This is used to prevent encoding release
    /// events for handled bindings. We only need to keep track of one because
    /// at least at the time of writing this, its impossible for two keys of
    /// a combination to be handled by different bindings before the release
    /// of the prior (namely since you can't bind modifier-only).
    last_trigger: ?u64 = null,
};

/// The configuration that a surface has, this is copied from the main
/// Config struct usually to prevent sharing a single value.
const DerivedConfig = struct {
    arena: ArenaAllocator,

    /// For docs for these, see the associated config they are derived from.
    original_font_size: f32,
    keybind: configpkg.Keybinds,
    abnormal_command_exit_runtime_ms: u32,
    clipboard_read: configpkg.ClipboardAccess,
    clipboard_write: configpkg.ClipboardAccess,
    clipboard_trim_trailing_spaces: bool,
    clipboard_paste_protection: bool,
    clipboard_paste_bracketed_safe: bool,
    clipboard_codepoint_map: configpkg.Config.RepeatableClipboardCodepointMap,
    copy_on_select: configpkg.CopyOnSelect,
    right_click_action: configpkg.RightClickAction,
    middle_click_action: configpkg.MiddleClickAction,
    confirm_close_surface: configpkg.ConfirmCloseSurface,
    cursor_click_to_move: bool,
    desktop_notifications: bool,
    font: font.SharedGridSet.DerivedConfig,
    mouse_interval: u64,
    mouse_hide_while_typing: bool,
    mouse_reporting: bool,
    mouse_scroll_multiplier: configpkg.MouseScrollMultiplier,
    mouse_shift_capture: configpkg.MouseShiftCapture,
    fullscreen: configpkg.Fullscreen,
    macos_non_native_fullscreen: configpkg.NonNativeFullscreen,
    macos_option_as_alt: ?input.OptionAsAlt,
    selection_clear_on_copy: bool,
    selection_clear_on_typing: bool,
    selection_word_chars: []const u21,
    vt_kam_allowed: bool,
    wait_after_command: bool,
    window_padding_top: u32,
    window_padding_bottom: u32,
    window_padding_left: u32,
    window_padding_right: u32,
    window_padding_balance: configpkg.Config.WindowPaddingBalance,
    window_height: u32,
    window_width: u32,
    title: ?[:0]const u8,
    title_report: bool,
    links: []DerivedConfig.Link,
    link_osc8: bool,
    link_previews: configpkg.LinkPreviews,
    scroll_to_bottom: configpkg.Config.ScrollToBottom,
    notify_on_command_finish: configpkg.Config.NotifyOnCommandFinish,
    notify_on_command_finish_action: configpkg.Config.NotifyOnCommandFinishAction,
    notify_on_command_finish_after: Duration,
    key_remaps: input.KeyRemapSet,

    const Link = struct {
        regex: oni.Regex,
        action: input.Link.Action,
        highlight: input.Link.Highlight,
    };

    pub fn init(alloc_gpa: Allocator, config: *const configpkg.Config) !DerivedConfig {
        var arena = ArenaAllocator.init(alloc_gpa);
        errdefer arena.deinit();
        const alloc = arena.allocator();

        // Build all of our links
        const links = links: {
            var links: std.ArrayList(DerivedConfig.Link) = .empty;
            defer links.deinit(alloc);
            for (config.link.links.items) |link| {
                var regex = try link.oniRegex();
                errdefer regex.deinit();
                try links.append(alloc, .{
                    .regex = regex,
                    .action = link.action,
                    .highlight = link.highlight,
                });
            }

            break :links try links.toOwnedSlice(alloc);
        };
        errdefer {
            for (links) |*link| link.regex.deinit();
            alloc.free(links);
        }

        return .{
            .original_font_size = config.@"font-size",
            .keybind = try config.keybind.clone(alloc),
            .abnormal_command_exit_runtime_ms = config.@"abnormal-command-exit-runtime",
            .clipboard_read = config.@"clipboard-read",
            .clipboard_write = config.@"clipboard-write",
            .clipboard_trim_trailing_spaces = config.@"clipboard-trim-trailing-spaces",
            .clipboard_paste_protection = config.@"clipboard-paste-protection",
            .clipboard_paste_bracketed_safe = config.@"clipboard-paste-bracketed-safe",
            .clipboard_codepoint_map = try config.@"clipboard-codepoint-map".clone(alloc),
            .copy_on_select = config.@"copy-on-select",
            .right_click_action = config.@"right-click-action",
            .middle_click_action = config.@"middle-click-action",
            .confirm_close_surface = config.@"confirm-close-surface",
            .cursor_click_to_move = config.@"cursor-click-to-move",
            .desktop_notifications = config.@"desktop-notifications",
            .font = try font.SharedGridSet.DerivedConfig.init(alloc, config),
            .mouse_interval = config.@"click-repeat-interval" * 1_000_000, // 500ms
            .mouse_hide_while_typing = config.@"mouse-hide-while-typing",
            .mouse_reporting = config.@"mouse-reporting",
            .mouse_scroll_multiplier = config.@"mouse-scroll-multiplier",
            .mouse_shift_capture = config.@"mouse-shift-capture",
            .fullscreen = config.fullscreen,
            .macos_non_native_fullscreen = config.@"macos-non-native-fullscreen",
            .macos_option_as_alt = config.@"macos-option-as-alt",
            .selection_clear_on_copy = config.@"selection-clear-on-copy",
            .selection_clear_on_typing = config.@"selection-clear-on-typing",
            .selection_word_chars = try alloc.dupe(u21, config.@"selection-word-chars".codepoints),
            .vt_kam_allowed = config.@"vt-kam-allowed",
            .wait_after_command = config.@"wait-after-command",
            .window_padding_top = config.@"window-padding-y".top_left,
            .window_padding_bottom = config.@"window-padding-y".bottom_right,
            .window_padding_left = config.@"window-padding-x".top_left,
            .window_padding_right = config.@"window-padding-x".bottom_right,
            .window_padding_balance = config.@"window-padding-balance",
            .window_height = config.@"window-height",
            .window_width = config.@"window-width",
            .title = config.title,
            .title_report = config.@"title-report",
            .links = links,
            .link_osc8 = config.@"link-osc8",
            .link_previews = config.@"link-previews",
            .scroll_to_bottom = config.@"scroll-to-bottom",
            .notify_on_command_finish = config.@"notify-on-command-finish",
            .notify_on_command_finish_action = config.@"notify-on-command-finish-action",
            .notify_on_command_finish_after = config.@"notify-on-command-finish-after",
            .key_remaps = try config.@"key-remap".clone(alloc),

            // Assignments happen sequentially so we have to do this last
            // so that the memory is captured from allocs above.
            .arena = arena,
        };
    }

    pub fn deinit(self: *DerivedConfig) void {
        for (self.links) |*link| link.regex.deinit();
        self.arena.deinit();
    }

    fn scaledPadding(self: *const DerivedConfig, x_dpi: f32, y_dpi: f32) rendererpkg.Padding {
        const padding_top: u32 = padding_top: {
            const padding_top: f32 = @floatFromInt(self.window_padding_top);
            break :padding_top @intFromFloat(@floor(padding_top * y_dpi / 72));
        };
        const padding_bottom: u32 = padding_bottom: {
            const padding_bottom: f32 = @floatFromInt(self.window_padding_bottom);
            break :padding_bottom @intFromFloat(@floor(padding_bottom * y_dpi / 72));
        };
        const padding_left: u32 = padding_left: {
            const padding_left: f32 = @floatFromInt(self.window_padding_left);
            break :padding_left @intFromFloat(@floor(padding_left * x_dpi / 72));
        };
        const padding_right: u32 = padding_right: {
            const padding_right: f32 = @floatFromInt(self.window_padding_right);
            break :padding_right @intFromFloat(@floor(padding_right * x_dpi / 72));
        };

        return .{
            .top = padding_top,
            .bottom = padding_bottom,
            .left = padding_left,
            .right = padding_right,
        };
    }
};

/// Create a new surface. This must be called from the main thread. The
/// pointer to the memory for the surface must be provided and must be
/// stable due to interfacing with various callbacks.
pub fn init(
    self: *Surface,
    alloc: Allocator,
    config_original: *const configpkg.Config,
    app: *App,
    rt_app: *apprt.runtime.App,
    rt_surface: *apprt.runtime.Surface,
) !void {
    return self.initWithManagedCli(alloc, config_original, app, rt_app, rt_surface, null);
}

/// Internal entry for a native launcher with the finalized argv of an
/// explicitly managed CLI. Do not pass a shell line or user-config command.
/// This reserves a process anchor only; the spawned image/session still
/// needs independent verification before Web Debugger can authorize it.
pub fn initManagedCli(
    self: *Surface,
    alloc: Allocator,
    config_original: *const configpkg.Config,
    app: *App,
    rt_app: *apprt.runtime.App,
    rt_surface: *apprt.runtime.Surface,
    argv: []const [:0]const u8,
) !void {
    try termio.Exec.validateManagedDirect(argv);
    return self.initWithManagedCli(alloc, config_original, app, rt_app, rt_surface, argv);
}

fn initWithManagedCli(
    self: *Surface,
    alloc: Allocator,
    config_original: *const configpkg.Config,
    app: *App,
    rt_app: *apprt.runtime.App,
    rt_surface: *apprt.runtime.Surface,
    managed_argv: ?[]const [:0]const u8,
) !void {
    // Apply our conditional state. If we fail to apply the conditional state
    // then we log and attempt to move forward with the old config.
    var config_: ?configpkg.Config = config_original.changeConditionalState(
        app.config_conditional_state,
    ) catch |err| err: {
        log.warn("failed to apply conditional state to config err={}", .{err});
        break :err null;
    };
    defer if (config_) |*c| c.deinit();
    if (managed_argv != null and config_ == null) config_ = try config_original.clone(alloc);

    // We want a config pointer for everything so we get that either
    // based on our conditional state or the original config.
    const config: *const configpkg.Config = if (config_) |*c| config: {
        // We want to preserve our original working directory. We
        // don't need to dupe memory here because termio will derive
        // it. We preserve this so directory inheritance works.
        c.@"working-directory" = config_original.@"working-directory";
        if (managed_argv != null) {
            c.input.list.clearRetainingCapacity();
            c._history_restore = null;
            c._scrollback_restore = null;
            c.@"wait-after-command" = false;
        }
        break :config c;
    } else config_original;

    const size, const font_grid = prepared: {
        // Get our configuration
        var derived_config = try DerivedConfig.init(alloc, config);
        errdefer derived_config.deinit();

        // Determine our DPI configurations so we can properly configure
        // font points to pixels and handle other high-DPI scaling factors.
        const content_scale = try rt_surface.getContentScale();
        const x_dpi = content_scale.x * font.face.default_dpi;
        const y_dpi = content_scale.y * font.face.default_dpi;
        log.debug("xscale={} yscale={} xdpi={} ydpi={}", .{
            content_scale.x,
            content_scale.y,
            x_dpi,
            y_dpi,
        });

        // The font size we desire along with the DPI determined for the surface
        const font_size: font.face.DesiredSize = .{
            .points = config.@"font-size",
            .xdpi = @intFromFloat(x_dpi),
            .ydpi = @intFromFloat(y_dpi),
        };

        // Setup our font group. This will reuse an existing font group if
        // it was already loaded.
        const font_grid_key, const font_grid = try app.font_grid_set.ref(
            &derived_config.font,
            font_size,
        );

        errdefer app.font_grid_set.deref(font_grid_key);

        // Build our size struct which has all the sizes we need.
        const size: rendererpkg.Size = size: {
            var size: rendererpkg.Size = .{
                .screen = screen: {
                    const surface_size = try rt_surface.getSize();
                    break :screen .{
                        .width = surface_size.width,
                        .height = surface_size.height,
                    };
                },

                .cell = font_grid.cellSize(),
                .padding = .{},
            };

            const explicit: rendererpkg.Padding = derived_config.scaledPadding(
                x_dpi,
                y_dpi,
            );
            if (derived_config.window_padding_balance != .false) {
                size.balancePadding(explicit, derived_config.window_padding_balance);
            } else {
                size.padding = explicit;
            }

            break :size size;
        };

        self.* = .{
            .id = id: {
                while (true) {
                    const candidate = candidate: {
                        const rng_impl: std.Random.IoSource = .{ .io = global.io() };
                        const rng = rng_impl.interface();
                        break :candidate rng.int(u64);
                    };
                    // Zero is DBus's null. The other one is the id Poltergeist
                    // uses for "not a terminal at all", which a plugin is; a
                    // surface that minted it would be reachable as a caller
                    // that is meant to name nobody. Both are one draw in 2^64,
                    // and both cost one comparison to make impossible rather
                    // than merely unlikely.
                    if (candidate == 0) continue;
                    if (candidate == poltergeistpkg.Bus.not_a_terminal) continue;
                    break :id candidate;
                }
            },
            .alloc = alloc,
            .app = app,
            .rt_app = rt_app,
            .rt_surface = rt_surface,
            .font_grid_key = font_grid_key,
            .font_size = font_size,
            .font_size_adjusted = false,
            .font_metrics = font_grid.metrics,
            .renderer = undefined,
            .renderer_thread = undefined,
            .renderer_state = .{
                .mutex = undefined,
                .terminal = &self.io.terminal,
            },
            .renderer_thr = undefined,
            .mouse = .{},
            .keyboard = .{},
            .io = undefined,
            .io_thread = undefined,
            .io_thr = undefined,
            .size = size,
            .config = derived_config,

            // Our conditional state is initialized to the app state. This
            // lets us get the most likely correct color theme and so on.
            .config_conditional_state = app.config_conditional_state,
        };
        break :prepared .{ size, font_grid };
    };
    errdefer self.config.deinit();
    errdefer app.font_grid_set.deref(self.font_grid_key);

    const app_mailbox: App.Mailbox = .{ .rt_app = rt_app, .mailbox = &app.mailbox };
    self.renderer = renderer: {
        var renderer_config: Renderer.DerivedConfig = try .init(alloc, config);
        errdefer renderer_config.deinit();
        break :renderer try Renderer.init(alloc, .{
            .config = renderer_config,
            .font_grid = font_grid,
            .size = size,
            .surface_mailbox = .{ .surface = self, .app = app_mailbox },
            .rt_surface = rt_surface,
            .thread = &self.renderer_thread,
        });
    };
    errdefer self.renderer.deinit();

    const mutex = try alloc.create(std.Io.Mutex);
    mutex.* = .init;
    self.renderer_state.mutex = mutex;
    errdefer alloc.destroy(mutex);

    self.renderer_thread = try rendererpkg.Thread.init(
        alloc,
        config,
        rt_surface,
        &self.renderer,
        &self.renderer_state,
    );
    errdefer self.renderer_thread.deinit();

    self.io_thread = try termio.Thread.init(alloc);
    errdefer self.io_thread.deinit();

    errdefer if (app.poltergeist_server) |*srv| srv.revokeTokens(self.id);
    errdefer if (self.managed_cli_key) |key| app.retireManagedCli(key);
    errdefer {
        alloc.free(self.history_token);
        alloc.free(self.history_dir);
        alloc.free(self.history_filename);
    }

    // The command we're going to execute
    const command: ?configpkg.Command = if (managed_argv) |argv| .{ .direct = argv } else command: {
        if (app.first) {
            if (config.@"initial-command") |command| {
                break :command command;
            }
        }
        break :command config.command;
    };

    // Start our IO implementation
    // This separate block ({}) is important because our errdefers must
    // be scoped here to be valid.
    {
        var env = rt_surface.defaultTermioEnv() catch |err| env: {
            // If an error occurs, we don't want to block surface startup.
            log.warn("error getting env map for surface err={}", .{err});
            break :env global.environMap() catch std.process.Environ.Map.init(alloc);
        };
        var env_transferred = false;
        errdefer if (!env_transferred) env.deinit();

        const managed_seat = if (managed_argv != null) app.managed_seat_opening else null;
        if (managed_seat) |request| {
            const home = env.get("HOME") orelse return error.ManagedCliEnvironmentUnavailable;
            const path = env.get("PATH") orelse return error.ManagedCliEnvironmentUnavailable;
            if (!std.mem.eql(u8, home, request.scope.home) or
                !std.mem.eql(u8, path, request.scope.search_path)) return error.ManagedCliEnvironmentUnavailable;
            var overrides = config.env.iterator();
            if (overrides.next() != null) return error.ManagedCliEnvironmentOverrideUnsupported;
            var entries = env.iterator();
            while (entries.next()) |entry| {
                if (std.mem.startsWith(u8, entry.key_ptr.*, "DYLD_")) return error.ManagedCliEnvironmentOverrideUnsupported;
            }
        }

        // don't leak GHOSTTY_LOG to any subprocesses
        _ = env.orderedRemove("GHOSTTY_LOG");

        var buf: [18]u8 = undefined;
        try env.put(
            "GHOSTTY_SURFACE_ID",
            std.fmt.bufPrint(&buf, "0x{x:0>16}", .{self.id}) catch unreachable,
        );

        // Tell agents in this terminal how to reach Poltergeist, and give
        // them a token that says which terminal they are in. The token is
        // this terminal's alone -- holding it is the only way to act as
        // this terminal, and there is no way to ask to be another.
        //
        // Absent unless `poltergeist-mcp` is on, in which case the sidecar
        // says so plainly rather than misbehaving.
        // The socket is opened here rather than only at config reload:
        // neither apprt calls `updateConfig` at launch.
        app.ensurePoltergeistServer(
            rt_app,
            config.@"poltergeist-mcp",
            config.@"poltergeist-max-agents",
        );

        // Reaching Polter and knowing the tools exist are two different
        // things: the socket is in this terminal's environment either way,
        // but an MCP client only loads servers it was configured with.
        app.ensureMcpRegistered(
            config.@"poltergeist-mcp" and config.@"poltergeist-register-mcp",
        );
        app.ensureChatLog(config.@"poltergeist-chat-log");
        app.ensureSweeper();

        // What the bus does by default -- whether a supervisor may answer a
        // prompt here, above all -- from the configuration this terminal
        // starts under. For the same reason as everything round it:
        // `updateConfig` runs only on a reload.
        app.applyPoltergeistSettings(config);

        // Same reason as the socket and the log: `updateConfig` runs only
        // on a reload, which neither apprt does at launch.
        app.poltergeist_notify_window = poltergeistpkg.notify.Window.parse(
            config.@"poltergeist-notify-window",
        );
        app.ensurePlugins();

        // The sixth thing on that list, and the one that was missing: an
        // agent asking `config_get` before any reload was told the
        // configuration had not been read.
        app.ensurePoltergeistConfigText(config);

        // The worktree Polter made that this terminal starts in (task
        // 1702), so what runs here can keep its build in its own tree.
        // By directory, not by who opened it: a tab the person opens in the
        // tree gets it too.
        if (config.@"working-directory") |wd| if (wd.value()) |dir| if (app.worktreePathAt(dir)) |tree| {
            try env.put("POLTER_WORKTREE", tree);
        };

        if (app.poltergeist_server) |*srv| {
            if (srv.issueToken(self.id)) |token| {
                try env.put("GHOSTTY_POLTER_SOCKET", srv.path);
                try env.put("GHOSTTY_POLTER_TOKEN", token);
            } else |err| {
                if (managed_seat != null) return err;
                log.warn("poltergeist: could not issue a token err={}", .{err});
            }
        } else if (managed_seat != null) return error.ManagedCliListenerUnavailable;

        // Same shape as the Poltergeist token above, for the same reason:
        // command-history capture (OSC 60) needs a value the shell can
        // echo back that content the terminal is merely displaying cannot
        // read. Minted once here, handed to the child's own environment,
        // kept on `self` so `history_token` (see its doc comment) can
        // compare against it later. On by default -- see
        // `Config.ShellIntegrationFeatures.history` for why, and for the
        // fact that unlike the rest of shell integration this writes what
        // the user types to disk.
        // Restoring a saved pane forces capture on for it even when the
        // `history` feature has been turned off: the user asked to load a
        // project, which is asking for its history to keep working, and
        // a pane that stops accumulating history the moment it's
        // restored would be a silent regression from what was saved.
        const history_restore: ?[]const u8 = config._history_restore;
        if (config.@"shell-integration-features".history or history_restore != null) history: {
            var raw: [termio.StreamHandler.history_token_len / 2]u8 = undefined;
            global.io().randomSecure(&raw) catch |err| {
                log.warn("history: no fresh entropy for a token, falling back err={}", .{err});
                global.io().random(&raw);
            };

            const token = try alloc.alloc(u8, termio.StreamHandler.history_token_len);
            errdefer alloc.free(token);
            _ = std.fmt.bufPrint(token, "{x}", .{&raw}) catch unreachable;

            var environ_map = global.environMap() catch |err| {
                log.warn("history: could not read environment, command capture disabled err={}", .{err});
                alloc.free(token);
                break :history;
            };
            defer environ_map.deinit();

            const state_dir = internal_os.xdg.state(
                global.io(),
                alloc,
                &environ_map,
                .{ .subdir = "polter" },
            ) catch |err| {
                log.warn("history: no state directory, command capture disabled err={}", .{err});
                alloc.free(token);
                break :history;
            };
            defer alloc.free(state_dir);

            const history_dir = try CommandHistory.defaultDir(alloc, state_dir);
            errdefer alloc.free(history_dir);

            // A restored pane keeps writing to the exact file it was
            // restored from -- so its history stays one continuous
            // record across reopens instead of fragmenting into a new
            // file every time -- rather than starting a fresh random one.
            const history_filename = if (history_restore) |r|
                try alloc.dupe(u8, r)
            else
                try CommandHistory.newFilename(alloc, global.io());
            errdefer alloc.free(history_filename);

            try env.put("GHOSTTY_HISTORY_TOKEN", token);

            // This proves the token reached the child's own environment,
            // not merely that the config option reads as on -- those are
            // a real failure mode apart (`env.put` above succeeding is
            // what makes this line true, so it has to come after it, not
            // next to the config check above). It does not prove core
            // ever received a captured command; see the reply on task
            // 546 for why nothing can prove that by its absence.
            log.info(
                "history: token placed in child environment, capture dir={s} file={s}",
                .{ history_dir, history_filename },
            );

            // Told once, synchronously, because this value never changes
            // for the life of the surface -- not through the termio
            // mailbox `pwd` uses, which exists for values that do. The
            // apprt stores this against the pane so a later "save as
            // project" can fill in `Project.Leaf.history` without a
            // round-trip back into core.
            const history_filename_z = try alloc.dupeZ(u8, history_filename);
            defer alloc.free(history_filename_z);
            _ = try rt_app.performAction(
                .{ .surface = self },
                .history_filename,
                .{ .filename = history_filename_z },
            );

            self.history_token = token;
            self.history_dir = history_dir;
            self.history_filename = history_filename;
        }

        if (managed_argv != null) self.managed_cli_key = try app.beginManagedCli(self.id);

        // Exec.init now owns the map even when initialization fails.
        env_transferred = true;
        var io_exec = try termio.Exec.init(alloc, .{
            .command = command,
            .managed_cli_key = self.managed_cli_key,
            .env = env,
            .env_override = config.env,
            .shell_integration = config.@"shell-integration",
            .shell_integration_features = config.@"shell-integration-features",
            .console_utf8 = config.@"windows-console-utf8",
            .cursor_blink = config.@"cursor-style-blink",
            .working_directory = if (config.@"working-directory") |wd| wd.value() else null,
            .resources_dir = global.resourcesDir().host(),
            .term = config.term,
            .history_restore = history_restore,
            .history_dir = if (self.history_dir.len > 0) self.history_dir else null,
            .rt_pre_exec_info = .init(config),
            .rt_post_fork_info = .init(config),
        });
        errdefer io_exec.deinit();

        // Initialize our IO mailbox
        var io_mailbox = try termio.Mailbox.initSPSC(alloc);
        errdefer io_mailbox.deinit(alloc);
        if (managed_argv != null) io_mailbox.spsc.managed = &self.managed_tab_rollback;

        var io_config = try termio.Termio.DerivedConfig.init(alloc, config);
        errdefer io_config.deinit();
        try termio.Termio.init(&self.io, alloc, .{
            .size = size,
            .full_config = config,
            .config = io_config,
            .backend = .{ .exec = io_exec },
            .mailbox = io_mailbox,
            .renderer_state = &self.renderer_state,
            // The handle itself, not a copy of it: on Windows a copied
            // `xev.Async` has no waiter and its `notify` silently wakes
            // nobody. `self.renderer_thread` is already assigned above, and
            // is the same field the renderer was handed a pointer to.
            .renderer_wakeup = &self.renderer_thread.wakeup,
            .renderer_mailbox = self.renderer_thread.mailbox,
            .surface_mailbox = .{ .surface = self, .app = app_mailbox },
            .history_token = self.history_token,
            .history_dir = self.history_dir,
            .history_filename = self.history_filename,
        });
    }
    // Outside the block, IO has now taken ownership of our temporary state
    // so we can just defer this and not the subcomponents.
    errdefer self.io.deinit();

    // Report initial cell size on surface creation
    _ = try rt_app.performAction(
        .{ .surface = self },
        .cell_size,
        .{ .width = size.cell.width, .height = size.cell.height },
    );

    _ = try rt_app.performAction(
        .{ .surface = self },
        .size_limit,
        .{
            .min_width = size.cell.width * min_window_width_cells,
            .min_height = size.cell.height * min_window_height_cells,
            // No max:
            .max_width = 0,
            .max_height = 0,
        },
    );

    // Call our size callback which handles all our retina setup
    // Note: this shouldn't be necessary and when we clean up the surface
    // init stuff we should get rid of this. But this is required because
    // sizeCallback does retina-aware stuff we don't do here and don't want
    // to duplicate.
    try self.resize(self.size.screen);

    // Start our renderer thread
    self.renderer_thr = try std.Thread.spawn(
        .{},
        rendererThreadMain,
        .{self},
    );
    self.renderer_thr.setName(global.io(), "renderer") catch {};

    // Start our IO thread
    self.io_thr = std.Thread.spawn(
        .{},
        ioThreadMain,
        .{self},
    ) catch |err| {
        // The renderer has not entered its loop, so it cannot be waiting
        // on a mailbox, the UI thread, or a graphics API during rollback.
        self.renderer_start_aborted = true;
        self.renderer_start.set(global.io());
        self.renderer_thr.join();
        return err;
    };
    self.renderer_start.set(global.io());
    self.io_thr.setName(global.io(), "io") catch {};

    // Both workers can now send to the UI mailbox. Treat subsequent UI
    // actions as best-effort so the UI never has to join them from init.
    // Determine our initial window size if configured. We need to do this
    // quite late in the process because our height/width are in grid dimensions,
    // so we need to know our cell sizes first.
    //
    // Note: it is important to do this after the renderer is setup above.
    // This allows the apprt to fully initialize the surface before we
    // start messing with the window.
    self.recomputeInitialSize() catch |err| {
        // We don't treat this as a fatal error because not setting
        // an initial size shouldn't stop our terminal from working.
        log.warn("unable to set initial window size: {}", .{err});
    };

    if (config.title) |title| {
        self.setInitialTitle(title);
    } else if ((comptime builtin.os.tag == .linux) and
        config.@"_xdg-terminal-exec")
    xdg: {
        // For xdg-terminal-exec execution we special-case and set the window
        // title to the command being executed. This allows window managers
        // to set custom styling based on the command being executed.
        const v = command orelse break :xdg;
        const title = v.string(alloc) catch |err| {
            log.warn(
                "error copying command for title, title will not be set err={}",
                .{err},
            );
            break :xdg;
        };
        defer alloc.free(title);
        self.setInitialTitle(title);
    } else if (command) |cmd| switch (cmd) {
        // If a user specifies a command it is appropriate to set the title as argv[0]
        // we know in the case of a direct command it has been supplied by the user
        .direct => |cmd_str| if (cmd_str.len != 0) {
            self.setInitialTitle(cmd_str[0]);
        },

        // We won't set the title in the case the shell expands the command
        // as that should typically be used to launch a shell which should
        // set its own titles
        .shell => {},
    };

    // Anything startup provisioning failed at has been waiting for a
    // terminal to say it in -- it runs above, before this surface exists,
    // and what it reports is that the agent about to start here has no
    // tools. Last in `init`, because there is nothing to print into until
    // the terminal is sized and its IO is running.
    app.flushPoltergeistAlerts(self);

    // A role launched into a tab that the runtime made asynchronously has
    // been waiting for this terminal; it is typed in now, for the same
    // reason as the line above.
    if (managed_argv == null) app.claimPendingLaunch(self);

    // A terminal the tool surface asked for, made after the request
    // returned: an agent opened it (#989).
    app.claimAgentOpened(self);

    // **Say where this terminal stands before anything has happened to it.**
    // The apprt draws its menu from the last mark it was sent, and one was
    // only sent when something changed -- so a terminal nothing had happened
    // to yet showed "let a supervisor answer prompts here" unticked while
    // the core had it on, which is the default (the Windows machine,
    // 2026-10-13: unticked until that terminal's first tool call). The
    // comparison starts from "everything off", so this sends exactly when
    // the terminal starts out as anything else.
    self.updatePoltergeistTabMark();

    // We are no longer the first surface
    app.first = false;
}

fn setInitialTitle(self: *Surface, title: [:0]const u8) void {
    _ = self.rt_app.performAction(.{ .surface = self }, .set_title, .{ .title = title }) catch |err| {
        log.warn("unable to set initial title: {}", .{err});
        return;
    };
}

fn ioThreadMain(self: *Surface) void {
    defer if (self.managed_cli_key != null) self.managed_tab_rollback.io_done.store(true, .release);
    if (self.managed_cli_key != null and !self.managed_tab_rollback.waitForCommit(global.io())) return;
    termio.Thread.threadMain(&self.io_thread, &self.io);
}

fn rendererThreadMain(self: *Surface) void {
    defer if (self.managed_cli_key != null) self.managed_tab_rollback.renderer_done.store(true, .release);
    self.renderer_start.waitUncancelable(global.io());
    if (self.renderer_start_aborted) return;
    if (self.managed_cli_key != null and !self.managed_tab_rollback.waitForCommit(global.io())) return;
    rendererpkg.Thread.threadMain(&self.renderer_thread);
}

pub fn commitManagedTab(self: *Surface) void {
    self.managed_tab_rollback.commit(global.io());
}

fn stopIo(self: *Surface) void {
    self.io_thread.stop.notify() catch |err|
        log.err("error notifying io thread to stop, may stall err={}", .{err});
}

fn stopRenderer(self: *Surface) void {
    self.renderer_thread.stop.notify() catch |err|
        log.err("error notifying renderer thread to stop, may stall err={}", .{err});
}

pub fn deinit(self: *Surface) void {
    if (self.managed_cli_key) |key| {
        self.managed_tab_rollback.close();
        self.app.retireManagedCli(key);
        // NULL return and reentrant native destruction also release the
        // parked workers. They never enter xev on the cancelled branch.
        if (!self.managed_tab_rollback.committed.load(.acquire)) self.managed_tab_rollback.cancel(global.io());
    }
    // Forget this terminal in the Poltergeist bus. Done here rather than in
    // `App.deleteSurface` because both apprts reach that through an
    // `errdefer` that can fire before the core surface exists, where there
    // is no id to read. Here `self` is the core surface by definition.
    self.app.poltergeist.unregister(self.id);
    self.app.poltergeistTerminalGone(self.id);
    self.app.chat.forget(self.id);

    // The tasks stay, without an owner. What a terminal was working on is
    // exactly what the morning wants to see, and a task whose owner has
    // gone is one that needs somebody -- which is only visible if it is
    // still on the panel.
    self.app.taskTerminalGone(self.id);
    self.app.removeChatSurface(self.id);
    if (self.app.poltergeist_server) |*srv| srv.revokeTokens(self.id);
    if (self.history_token.len > 0) self.alloc.free(self.history_token);
    if (self.history_dir.len > 0) self.alloc.free(self.history_dir);
    if (self.history_filename.len > 0) self.alloc.free(self.history_filename);

    // Stop search thread
    if (self.search) |*s| {
        self.managed_search_stop.store(true, .release);
        s.deinit();
    }

    if (self.managed_cli_key != null) {
        // Stop the producers before the renderer consumer. On rollback
        // neither worker entered its loop, so no async wake is necessary.
        if (self.managed_tab_rollback.committed.load(.acquire)) self.stopIo();
        self.io_thr.join();
        self.managed_tab_rollback.renderer_stop.store(true, .release);
        if (self.managed_tab_rollback.committed.load(.acquire)) self.stopRenderer();
        self.renderer_thr.join();
        var pending_search = self.managed_search_updates.take(global.io());
        pending_search.deinit();
        // Producers and consumer are all gone. A provisional renderer
        // never consumed its queue, so release messages it owns here.
        while (self.renderer_thread.mailbox.pop(global.io())) |msg| switch (msg) {
            .font_grid => |grid| grid.set.deref(grid.old_key),
            .search_viewport_matches => |matches| {
                var arena = matches.arena;
                arena.deinit();
            },
            .search_selected_match => |match| if (match) |m| {
                var arena = m.arena;
                arena.deinit();
            },
            else => msg.deinit(),
        };
    } else {
        self.stopRenderer();
        self.renderer_thr.join();
        self.stopIo();
        self.io_thr.join();
    }

    // We need to deinit AFTER everything is stopped, since there are
    // shared values between the two threads.
    //
    // Close the macOS display link while the renderer thread's
    // `draw_now` handle is still valid.
    self.renderer.closeDisplayLink();
    self.renderer_thread.deinit();
    self.renderer.deinit();
    self.io_thread.deinit();
    self.mouse.selection_gesture.deinit(&self.io.terminal);
    self.io.deinit();

    if (self.inspector) |v| {
        v.deinit(self.alloc);
        self.alloc.destroy(v);
    }

    // Clean up our keyboard state
    for (self.keyboard.sequence_queued.items) |req| req.deinit();
    self.keyboard.sequence_queued.deinit(self.alloc);
    self.keyboard.table_stack.deinit(self.alloc);

    // Clean up our font grid
    self.app.font_grid_set.deref(self.font_grid_key);

    // Clean up our render state
    if (self.renderer_state.preedit) |p| self.alloc.free(p.codepoints);
    self.alloc.destroy(self.renderer_state.mutex);
    self.config.deinit();

    log.info("surface closed id={x}", .{self.id});
}

/// Close this surface. This will trigger the runtime to start the
/// close process, which should ultimately deinitialize this surface.
///
/// This is the person-at-the-keyboard path -- a menu item, a keybinding,
/// the tab's close button -- and it is unchanged: `confirmsClose(.user)` is
/// `true` for every terminal there is, so the `and` below is the identity
/// and `needsConfirmQuit` still decides on its own. It is written out
/// anyway so that the two answers to "does this close ask first" live in
/// one switch instead of one switch and one silence. See
/// `poltergeist.actions.confirmsClose`.
pub fn close(self: *Surface) void {
    self.rt_surface.close(
        poltergeistpkg.actions.confirmsClose(.user) and self.needsConfirmQuit(),
    );
}

/// Close this surface on behalf of Poltergeist's tool surface, and say
/// whether that put a confirmation in front of the user instead of closing
/// it.
///
/// Separate from `close` rather than a parameter on it, because every one
/// of `close`'s callers is the user and none of them has an answer to give.
///
/// **The return value is the second half of the bug.** `rt_surface.close`
/// does not wait: it hands the runtime a request and comes straight back,
/// so a close that raised a dialog and a close that actually closed are
/// indistinguishable to the caller. That is how `terminal_action` came to
/// answer `{"ok":true}` for a terminal still sitting there behind a box the
/// agent cannot see. Whether the dialog went up is known right here and
/// nowhere later, so it is returned right here.
///
/// `confirm` is `poltergeist.actions.confirmsClose` already answered, by
/// the tool surface, which is the side that knows the target's mark. A
/// surface reaching into the bus to ask about itself would put the rule in
/// a second place, and the mark is not a surface's business anyway.
///
/// ⚠️ **It never asks** (#989). A close that needs the user's consent is
/// refused here, before anything reaches the runtime, and the caller is told
/// which refusal; one that does not is closed outright -- `rt_surface.close`
/// is handed `false`. The dialog this used to raise sat on the user's screen
/// for a close an agent had asked for, and the user said it must not.
pub fn closeFromTool(self: *Surface, confirm: bool) poltergeistpkg.actions.ToolClose {
    const verdict = self.toolCloseVerdict(confirm);
    if (verdict == .close) self.rt_surface.close(false);
    return verdict;
}

/// Whether a tool close carrying `confirm` puts the dialog up for this
/// surface.
///
/// Split out of `closeFromTool` for one reason and it is not tidiness: this
/// is the whole decision and it touches no runtime, so it can be asked of a
/// surface in a test, while `closeFromTool` cannot -- `rt_surface.close`
/// needs a live apprt. The rule and the wiring that carries `readonly` into
/// it are checked at the bottom of this file because of this split. Inline
/// it back and the readonly exception becomes a thing only a human reading
/// the diff can confirm.
///
/// **`self.readonly` is read here because here is the first place that has
/// it.** The mark half of the answer was decided on the tool surface, which
/// knows the bus and not this terminal; the lock half is this terminal's own
/// state and is nowhere else. `actions.confirmsCloseProtected` is the rule
/// the two go through, and it says why the join is `or` and why it is not a
/// field on `CloseAsker`.
///
/// `needsConfirmQuit` is still what says whether there is anything to lose:
/// nothing running closes, whatever the rest says. A readonly surface makes
/// it true on its own first line, so a locked terminal is never "nothing
/// running". The rule is `actions.toolClose`.
fn toolCloseVerdict(self: *Surface, confirm: bool) poltergeistpkg.actions.ToolClose {
    return poltergeistpkg.actions.toolClose(confirm, self.readonly, self.needsConfirmQuit());
}

/// Returns a mailbox that can be used to send messages to this surface.
inline fn surfaceMailbox(self: *Surface) Mailbox {
    return .{
        .surface = self,
        .app = .{ .rt_app = self.rt_app, .mailbox = &self.app.mailbox },
    };
}

/// Ask the IO thread to save this terminal's scrollback to `path`, for a
/// project being saved. Returns as soon as the request is queued; the file
/// appears later (see `termio.Termio.captureScrollback`), and before this
/// surface's `deinit` returns if it has not appeared by then (see
/// `termio.Thread.finishCaptures`).
pub fn captureScrollback(self: *Surface, path: []const u8) Allocator.Error!void {
    const owned = try self.alloc.dupe(u8, path);
    self.queueIo(.{ .capture_scrollback = .{
        .alloc = self.alloc,
        .path = owned,
    } }, .unlocked);
}

/// The application is quitting (task 2086): have the IO thread write down
/// this terminal's last screenful and scrollback, and count one on `done`
/// when it has (`termio.Termio.writeDownBeforeQuit`).
pub fn writeDownBeforeQuit(self: *Surface, done: *std.atomic.Value(u32)) void {
    self.queueIo(.{ .quitting = done }, .unlocked);
}

/// Queue a message for the IO thread, taking ownership of `msg`.
///
/// We centralize all our logic into this spot so we can intercept
/// messages for example in readonly mode.
/// Keep this terminal's scrollback journaled at `path`, or stop (null). Only
/// queues the request; the IO thread logs "scrollback journal active" when the
/// journal is first really written (see `termio.Termio.setScrollbackJournal`).
pub fn setScrollbackJournal(self: *Surface, path: ?[]const u8) Allocator.Error!void {
    const owned: ?[]const u8 = if (path) |p| try self.alloc.dupe(u8, p) else null;
    self.queueIo(.{ .scrollback_journal = .{
        .alloc = self.alloc,
        .path = owned,
    } }, .unlocked);
}

fn queueIo(
    self: *Surface,
    msg: termio.Message,
    mutex: termio.Termio.MutexState,
) void {
    // In readonly mode, we don't allow any writes through to the pty.
    if (self.readonly) {
        switch (msg) {
            .write_small,
            .write_stable,
            .write_alloc,
            => {
                msg.deinit();
                return;
            },

            else => {},
        }
    }

    self.io.queueMessage(msg, mutex);
}

fn sendRenderer(self: *Surface, msg: rendererpkg.Message) bool {
    const thread = &self.renderer_thread;
    if (self.managed_cli_key != null and !self.managed_tab_rollback.committed.load(.acquire)) {
        // The renderer is parked while the host publishes the view.
        const result = thread.mailbox.pushCoalescing(global.io(), msg, &.{ .resize, .change_config });
        if (result.displaced) |old| old.deinit();
        return result.accepted;
    }
    return rendererpkg.Thread.send(thread.mailbox, rendererpkg.Thread.wakerFor(&thread.wakeup), msg);
}

/// Forces the surface to render. This is useful for when the surface
/// is in the middle of animation (such as a resize, etc.) or when
/// the render timer is managed manually by the apprt.
pub fn draw(self: *Surface) !void {
    // Renderers are required to support `drawFrame` being called from
    // the main thread, so that they can update contents during resize.
    try self.renderer.drawFrame(true);
}

/// Activate the inspector. This will begin collecting inspection data.
/// This will not affect the GUI. The GUI must use performAction to
/// show/hide the inspector UI.
pub fn activateInspector(self: *Surface) !void {
    if (self.inspector != null) return;

    // Setup the inspector
    const ptr = try self.alloc.create(inspectorpkg.Inspector);
    errdefer self.alloc.destroy(ptr);
    ptr.* = try inspectorpkg.Inspector.init(self.alloc);
    errdefer ptr.deinit(self.alloc);
    self.inspector = ptr;
    errdefer self.inspector = null;

    // Put the inspector onto the render state
    {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());
        assert(self.renderer_state.inspector == null);
        self.renderer_state.inspector = self.inspector;
    }

    // Notify our components we have an inspector active
    _ = self.sendRenderer(.{ .inspector = true });
    self.queueIo(.{ .inspector = true }, .unlocked);
}

/// Deactivate the inspector and stop collecting any information.
pub fn deactivateInspector(self: *Surface) void {
    const insp = self.inspector orelse return;

    // Remove the inspector from the render state
    {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());
        assert(self.renderer_state.inspector != null);
        self.renderer_state.inspector = null;
    }

    // Notify our components we have deactivated inspector
    _ = self.sendRenderer(.{ .inspector = false });
    self.queueIo(.{ .inspector = false }, .unlocked);

    // Deinit the inspector
    insp.deinit(self.alloc);
    self.alloc.destroy(insp);
    self.inspector = null;
}

/// Whether this terminal is sitting at its shell's prompt with nothing
/// running -- shell integration's answer, the one closing a tab asks.
/// False when the shell has no integration, which is the careful direction:
/// the caller then does not type into it.
pub fn isAtShellPrompt(self: *Surface) bool {
    if (self.child_exited) return false;
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    return self.io.terminal.cursorIsAtPrompt();
}

/// Whether the shell in this terminal is back at its prompt with nothing
/// running in it -- the program it ran has ended (task 1635). The answer
/// closing a tab asks for (`needsConfirmQuit`), without the setting that
/// decides whether closing asks at all: shell integration's prompt mark,
/// and on Windows, where PowerShell marks no prompt, whether the shell has
/// a child process (`termio.shell_busy`).
pub fn shellIdle(self: *Surface) bool {
    if (self.child_exited) return false;
    const busy = self.io.shellBusy();
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    return !termio.shell_busy.confirms(self.io.terminal.cursorIsAtPrompt(), busy);
}

/// The active area as text, top to bottom, in `alloc` (task 1635: what a
/// take-over reads before it types). Read under the renderer lock and
/// nothing else done under it.
pub fn activeText(self: *Surface, alloc: Allocator) ![]const u8 {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    return self.io.terminal.screens.active.dumpStringAlloc(alloc, .{ .active = .{} });
}

/// Whether `who` is to treat this terminal's input line as holding a draft.
///
/// An agent is told what the key events say (`poltergeist_draft`), which
/// errs towards "yes" on purpose. A person's own click is told what is on
/// the screen: the flag can stay set after a line is emptied -- cleared
/// with ctrl+w, or backspaced empty after a key `Draft` cannot count past
/// -- and a person who sees an empty prompt and picks a
/// role must get the role there, not a new tab (#1202). The flag is the
/// gate: no draft recorded, nothing to look at.
pub fn draftFor(self: *Surface, who: Typist) bool {
    if (!self.poltergeist_draft.outstanding) return false;
    return switch (who) {
        // The person asking from elsewhere cannot see this line: the flag,
        // which errs towards "yes", as for an agent (task 1738).
        .agent, .person_elsewhere => true,
        .person => self.inputLineHoldsText(),
    };
}

/// Whether the text before the cursor, in the shell's input cells, is more
/// than blanks (`Screen.inputBeforeCursorIsBlank`).
///
/// **The renderer lock is held for the read and for nothing else**: it reads
/// cell memory, allocates nothing, and calls nothing that reaches the
/// window system, the main thread or the mailbox. `isAtShellPrompt` above
/// takes the same lock the same way. Anything that can call back into the
/// UI must stay outside it.
pub fn inputLineHoldsText(self: *Surface) bool {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    return !self.io.terminal.screens.active.inputBeforeCursorIsBlank();
}

/// True if the surface requires confirmation to quit. This should be called
/// by apprt to determine if the surface should confirm before quitting.
pub fn needsConfirmQuit(self: *Surface) bool {
    // If the surface is in read-only mode, always require confirmation
    if (self.readonly) return true;

    // If the child has exited, then our process is certainly not alive.
    // We check this first to avoid the locking overhead below.
    if (self.child_exited) return false;

    // Check the configuration for confirming close behavior.
    return switch (self.config.confirm_close_surface) {
        .always => true,
        .false => false,
        .true => true: {
            // Asked before the lock: it reads the process table, not the
            // terminal. Null except for the Windows shells that cannot mark
            // their prompt, where an idle prompt otherwise always counted
            // as "running" (#991, `termio.shell_busy`).
            const busy = self.io.shellBusy();
            self.renderer_state.mutex.lockUncancelable(global.io());
            defer self.renderer_state.mutex.unlock(global.io());
            break :true termio.shell_busy.confirms(self.io.terminal.cursorIsAtPrompt(), busy);
        },
    };
}

fn titleMonitoringCurrent(current: u64, observed: u64) bool {
    // A title from the closed generation can update historical state
    // while still closed; after undo, that queued observation is stale.
    return current == observed;
}

/// Called from the app thread to handle mailbox messages to our specific
/// surface.
pub fn handleMessage(self: *Surface, msg: Message) !void {
    switch (msg) {
        .change_config => |config| try self.updateConfig(config),

        .set_title => |*v| {
            // We ignore the message in case the title was set via config.
            if (self.config.title != null) {
                log.debug("ignoring title change request since static title is set via config", .{});
                return;
            }

            // The ptrCast just gets sliceTo to return the proper type.
            // We know that our title should end in 0.
            const slice = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&v.text)), 0);
            log.debug("changing title \"{s}\"", .{slice});

            // What the program says about itself there (task 1656): a CLI
            // with no hooks may say it is waiting on an approval.
            // The display follows terminal title delivery as before.
            // Only a title observed in the current housing generation
            // may renew Polter's prompt identity/notice.
            if (titleMonitoringCurrent(self.poltergeist_monitor_epoch.load(.acquire), v.monitor_epoch))
                self.app.poltergeistTitle(self.id, slice);
            _ = try self.rt_app.performAction(
                .{ .surface = self },
                .set_title,
                .{ .title = slice },
            );
        },

        .report_title => |style| report_title: {
            if (!self.config.title_report) {
                log.info("report_title requested, but disabled via config", .{});
                break :report_title;
            }

            const title: ?[:0]const u8 = self.rt_surface.getTitle();
            const data = switch (style) {
                .csi_21_t => try std.fmt.allocPrint(
                    self.alloc,
                    "\x1b]l{s}\x1b\\",
                    .{title orelse ""},
                ),
            };

            // We always use an allocating message because we don't know
            // the length of the title and this isn't a performance critical
            // path.
            self.queueIo(.{
                .write_alloc = .{
                    .alloc = self.alloc,
                    .data = data,
                },
            }, .unlocked);
        },

        .color_change => |change| color_change: {
            // Notify our apprt, but don't send a mode 2031 DSR report
            // because VT sequences were used to change the color.
            _ = try self.rt_app.performAction(
                .{ .surface = self },
                .color_change,
                .{
                    .kind = switch (change.target) {
                        .palette => |v| @enumFromInt(v),
                        .dynamic => |dyn| switch (dyn) {
                            .foreground => .foreground,
                            .background => .background,
                            .cursor => .cursor,
                            // Unsupported dynamic color change notification type
                            else => break :color_change,
                        },
                        // Special colors aren't supported for change notification
                        .special => break :color_change,
                    },
                    .r = change.color.r,
                    .g = change.color.g,
                    .b = change.color.b,
                },
            );
        },

        .set_mouse_shape => |shape| {
            log.debug("changing mouse shape: {}", .{shape});
            _ = try self.rt_app.performAction(
                .{ .surface = self },
                .mouse_shape,
                shape,
            );
        },

        .clipboard_read => |clipboard| {
            if (self.config.clipboard_read == .deny) {
                log.info("application attempted to read clipboard, but 'clipboard-read' is set to deny", .{});
                return;
            }

            _ = try self.startClipboardRequest(.standard, .{ .osc_52_read = clipboard });
        },

        .kitty_clipboard_read => |req| try self.kittyClipboardRead(req),

        .kitty_clipboard_write => |req| try self.kittyClipboardWrite(req),

        .clipboard_write => |w| switch (w.req) {
            .small => |v| try self.clipboardWrite(v.data[0..v.len], w.clipboard_type),
            .stable => |v| try self.clipboardWrite(v, w.clipboard_type),
            .alloc => |v| {
                defer v.alloc.free(v.data);
                try self.clipboardWrite(v.data, w.clipboard_type);
            },
        },

        .pwd_change => |w| {
            defer w.deinit();

            var stack = std.heap.stackFallback(256, self.alloc);
            const alloc = stack.get();
            const str = try alloc.dupeZ(u8, w.slice());
            defer alloc.free(str);

            _ = try self.rt_app.performAction(
                .{ .surface = self },
                .pwd,
                .{ .pwd = str },
            );
        },

        .close => self.close(),

        .child_exited => |v| if (!self.managed_tab_rollback.requested.load(.acquire)) self.childExited(v),

        .desktop_notification => |notification| {
            if (!self.config.desktop_notifications) {
                log.info("application attempted to display a desktop notification, but 'desktop-notifications' is disabled", .{});
                return;
            }

            const title = std.mem.sliceTo(&notification.title, 0);
            const body = std.mem.sliceTo(&notification.body, 0);
            try self.showDesktopNotification(title, body);
        },

        .poltergeist_notice => |*notice| _ = try self.typePoltergeistNotice(
            std.mem.sliceTo(notice, 0),
        ),

        // **Arrived when it was submitted** (task 1503): what this line
        // carried is not typed again a minute later with a fresh figure.
        // Refused, it stays in the box, as before.
        .poltergeist_handover => |*line| if (try self.typePoltergeistNoticeMode(std.mem.sliceTo(line, 0), .handover)) {
            self.app.poltergeist.delivered(self.id, self.app.chat.peers());
        },

        .poltergeist_alert => |*alert| try self.showPoltergeistAlert(
            std.mem.sliceTo(alert, 0),
        ),

        .redraw => self.redraw(),

        .renderer_health => |health| self.updateRendererHealth(health),

        .scrollbar => |scrollbar| self.updateScrollbar(scrollbar),

        .present_surface => try self.presentSurface(),

        .password_input => |v| try self.passwordInput(v),

        .ring_bell => bell: {
            const now: std.Io.Timestamp = .now(global.io(), .awake);
            if (self.last_bell_time) |last| {
                if (last.durationTo(now).toMilliseconds() < 100) break :bell;
            }
            self.last_bell_time = now;
            _ = self.rt_app.performAction(
                .{ .surface = self },
                .ring_bell,
                {},
            ) catch |err| {
                log.warn("apprt failed to ring bell={}", .{err});
            };
        },

        .progress_report => |v| {
            _ = self.rt_app.performAction(
                .{ .surface = self },
                .progress_report,
                v,
            ) catch |err| {
                log.warn("apprt failed to report progress err={}", .{err});
            };
        },

        .selection_scroll_tick => |active| {
            self.selection_scroll_active = active;
            try self.selectionScrollTick();
        },

        .start_command => {
            self.command_timer = .now(global.io(), .awake);
        },

        .stop_command => |v| timer: {
            const end: std.Io.Timestamp = .now(global.io(), .awake);
            const start = self.command_timer orelse break :timer;
            self.command_timer = null;
            const duration_raw = start.durationTo(end).nanoseconds;
            assert(duration_raw >= 0 and duration_raw <= std.math.maxInt(u64));

            const duration: Duration = .{
                .duration = @as(
                    u64,
                    @intCast(std.math.clamp(start.durationTo(end).nanoseconds, 0, std.math.maxInt(u64))),
                ),
            };
            log.debug("command took {f}", .{duration});

            _ = self.rt_app.performAction(
                .{ .surface = self },
                .command_finished,
                .{
                    .exit_code = v,
                    .duration = duration,
                },
            ) catch |err| {
                log.warn("apprt failed to notify command finish={}", .{err});
            };
        },

        .managed_search_result => |result| {
            if (!self.acceptManagedSearchResult(result.generation)) return;
            switch (result.value) {
                .total => |total| try self.showSearchTotal(total),
                .selected => |selected| try self.showSearchSelected(selected),
            }
        },

        .search_total => |v| try self.showSearchTotal(v),
        .search_selected => |v| try self.showSearchSelected(v),
    }
}

fn showSearchTotal(self: *Surface, total: ?usize) !void {
    _ = try self.rt_app.performAction(.{ .surface = self }, .search_total, .{ .total = total });
}

fn showSearchSelected(self: *Surface, selected: ?usize) !void {
    _ = try self.rt_app.performAction(.{ .surface = self }, .search_selected, .{ .selected = selected });
}

fn selectionScrollTick(self: *Surface) !void {
    // If we're no longer active then we don't do anything.
    if (!self.selection_scroll_active) return;

    // If our gesture doesn't want autoscrolling then disable it.
    const was_autoscrolling = self.mouse.selection_gesture.left_drag_autoscroll != .none;
    if (!was_autoscrolling) {
        self.queueIo(
            .{ .selection_scroll = false },
            .unlocked,
        );
        return;
    }

    const pos = try self.rt_surface.getCursorPos();
    const pos_vp = self.posToViewport(pos.x, pos.y);

    // We need our locked state for the remainder
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    const t: *terminal.Terminal = self.renderer_state.terminal;

    const selection = self.mouse.selection_gesture.autoscrollTick(t, .{
        .viewport = pos_vp,
        .xpos = pos.x,
        .ypos = pos.y,
        .rectangle = SurfaceMouse.isRectangleSelectState(self.mouse.mods),
        .word_boundary_codepoints = self.config.selection_word_chars,
        .geometry = .{
            .columns = @intCast(self.size.grid().columns),
            .cell_width = self.size.cell.width,
            .padding_left = self.size.padding.left,
            .screen_height = self.size.screen.height,
        },
    });

    // If we're no longer autoscrolling for whatever reason, disable it.
    if (self.mouse.selection_gesture.left_drag_autoscroll == .none) {
        self.queueIo(
            .{ .selection_scroll = false },
            .locked,
        );
    }

    // If our left click was invalidated, ignore the result. This isn't
    // strictly necessary but its a nice to have.
    if (self.mouse.selection_gesture.left_click_count == 0) return;

    // We modified our viewport and selection so we need to queue
    // a render.
    try self.setSelection(selection);
    try self.queueRender();
}

fn childExited(self: *Surface, info: apprt.surface.Message.ChildExited) void {
    // Mark our flag that we exited immediately
    self.child_exited = true;

    // If our runtime was below some threshold then we assume that this
    // was an abnormal exit and we show an error message.
    if (info.runtime_ms <= self.config.abnormal_command_exit_runtime_ms) runtime: {
        // On macOS, our exit code detection doesn't work, possibly
        // because of our `login` wrapper. More investigation required.
        if (comptime !builtin.target.os.tag.isDarwin()) {
            // If the exit code is 0 then it was a good exit.
            if (info.exit_code == 0) break :runtime;
        }

        // Which terminal: several end in one test, and a line that does not
        // say has been read as being about the wrong one.
        log.warn("abnormal process exit detected, showing error message terminal=0x{x:0>16}", .{self.id});

        // The one way a terminal's process ending is known to be a failure
        // rather than the person closing it; the control room reads it.
        self.app.poltergeist.noteLeft(self.id, .failed, self.app.poltergeistElapsedMs());

        // Try and show a GUI message. If it returns true, don't do anything else.
        if (self.rt_app.performAction(
            .{ .surface = self },
            .show_child_exited,
            info,
        ) catch |err| gui: {
            log.err("error trying to show native child exited GUI err={}", .{err});
            break :gui false;
        }) return;

        // If a native GUI notification was not shown, update our terminal to
        // note the abnormal exit.
        self.childExitedAbnormally(info) catch |err| {
            log.err("error handling abnormal child exit err={}", .{err});
            return;
        };

        return;
    }

    // We output a message so that the user knows what's going on and
    // doesn't think their terminal just froze. We show this unconditionally
    // on close even if `wait_after_command` is false and the surface closes
    // immediately because if a user does an `undo` to restore a closed
    // surface then they will see this message and know the process has
    // completed.
    terminal: {
        // First try and show a native GUI message.
        if (self.rt_app.performAction(
            .{ .surface = self },
            .show_child_exited,
            info,
        ) catch |err| gui: {
            log.err("error trying to show native child exited GUI err={}", .{err});
            break :gui false;
        }) break :terminal;

        // If the native GUI can't be shown, display a text message in the
        // terminal.
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());
        const t: *terminal.Terminal = self.renderer_state.terminal;
        t.carriageReturn();
        t.linefeed() catch break :terminal;
        t.printString("Process exited. Press any key to close the terminal.") catch
            break :terminal;
        t.modes.set(.cursor_visible, false);

        // We also want to ensure that normal keyboard encoding is on
        // so that we can close the terminal. We close the terminal on
        // any key press that encodes a character.
        t.modes.set(.disable_keyboard, false);
        t.screens.active.kitty_keyboard.set(.set, .disabled);
    }

    // Waiting after command we stop here. The terminal is updated, our
    // state is updated, and now its up to the user to decide what to do.
    if (self.config.wait_after_command) return;

    // If we aren't waiting after the command, then we exit immediately
    // with no confirmation.
    self.close();
}

/// Called when the child process exited abnormally.
fn childExitedAbnormally(
    self: *Surface,
    info: apprt.surface.Message.ChildExited,
) !void {
    var arena = ArenaAllocator.init(self.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Build up our command for the error message
    const command = try std.mem.join(alloc, " ", switch (self.io.backend) {
        .exec => |*exec| exec.subprocess.args,
    });
    const runtime_str = try std.fmt.allocPrint(alloc, "{d} ms", .{info.runtime_ms});

    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    const t: *terminal.Terminal = self.renderer_state.terminal;

    // No matter what move the cursor back to the column 0.
    t.carriageReturn();

    // Reset styles
    try t.setAttribute(.{ .unset = {} });

    // If there is data in the viewport, we want to scroll down
    // a little bit and write a horizontal rule before writing
    // our message. This lets the use see the error message the
    // command may have output.
    const viewport_str = try t.plainString(alloc);
    if (viewport_str.len > 0) {
        try t.linefeed();
        for (0..t.cols) |_| try t.print(0x2501);
        t.carriageReturn();
        try t.linefeed();
        try t.linefeed();
    }

    // Output our error message
    try t.setAttribute(.{ .@"8_fg" = .bright_red });
    try t.setAttribute(.{ .bold = {} });
    try t.printString("Ghostty failed to launch the requested command:");
    try t.setAttribute(.{ .unset = {} });

    t.carriageReturn();
    try t.linefeed();
    try t.linefeed();
    try t.printString(command);
    try t.setAttribute(.{ .unset = {} });

    t.carriageReturn();
    try t.linefeed();
    try t.linefeed();
    try t.printString("Runtime: ");
    try t.setAttribute(.{ .@"8_fg" = .red });
    try t.printString(runtime_str);
    try t.setAttribute(.{ .unset = {} });

    // We don't print this on macOS because the exit code is always 0
    // due to the way we launch the process.
    if (comptime !builtin.target.os.tag.isDarwin()) {
        const exit_code_str = try std.fmt.allocPrint(alloc, "{d}", .{info.exit_code});
        t.carriageReturn();
        try t.linefeed();
        try t.printString("Exit Code: ");
        try t.setAttribute(.{ .@"8_fg" = .red });
        try t.printString(exit_code_str);
        try t.setAttribute(.{ .unset = {} });
    }

    t.carriageReturn();
    try t.linefeed();
    try t.linefeed();
    try t.printString("Press any key to close the window.");

    // Hide the cursor
    t.modes.set(.cursor_visible, false);
}

/// Called when the terminal detects there is a password input prompt.
fn passwordInput(self: *Surface, v: bool) !void {
    {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());

        // If our password input state is unchanged then we don't
        // waste time doing anything more.
        const old = self.io.terminal.flags.password_input;
        if (old == v) return;

        self.io.terminal.flags.password_input = v;
    }

    // Notify our apprt so it can do whatever it wants.
    _ = self.rt_app.performAction(
        .{ .surface = self },
        .secure_input,
        if (v) .on else .off,
    ) catch |err| {
        // We ignore this error because we don't want to fail this
        // entire operation just because the apprt failed to set
        // the secure input state.
        log.warn("apprt failed to set secure input state err={}", .{err});
    };

    try self.queueRender();
}

fn searchCallback(event: terminal.search.Thread.Event, ud: ?*anyopaque) void {
    // IMPORTANT: This function is run on the SEARCH THREAD! It is NOT SAFE
    // to access anything other than values that never change on the surface.
    // The surface is guaranteed to be valid for the lifetime of the search
    // thread.
    const self: *Surface = @ptrCast(@alignCast(ud.?));
    self.searchCallback_(event) catch |err| {
        log.warn("error in search callback err={}", .{err});
    };
}

fn searchCallback_(
    self: *Surface,
    event: terminal.search.Thread.Event,
) !void {
    // NOTE: This runs on the search thread.
    if (self.managed_cli_key != null and self.managed_search_stop.load(.acquire)) return;

    switch (event) {
        .viewport_matches => |matches_unowned| {
            const matches = try self.copySearchViewport(matches_unowned);
            if (!self.sendSearchRenderer(.{ .search_viewport_matches = matches })) {
                var arena = matches.arena;
                arena.deinit();
            }

            try self.renderer_thread.wakeup.notify();
        },

        .selected_match => |selected_| {
            if (selected_) |sel| {
                // Copy the flattened match.
                var arena: ArenaAllocator = .init(self.alloc);
                errdefer arena.deinit();
                const alloc = arena.allocator();
                const match = try sel.highlight.clone(alloc);

                // Owns an arena, same as above.
                const sel_msg: rendererpkg.Message = .{ .search_selected_match = .{
                    .arena = arena,
                    .match = match,
                } };
                if (!self.sendSearchRenderer(sel_msg)) {
                    if (sel_msg.search_selected_match) |m| {
                        var undelivered = m;
                        undelivered.arena.deinit();
                    }
                }

                // Send the selected index to the surface mailbox
                self.sendSearchResult(.{ .search_selected = sel.idx });
            } else {
                // Reset our selected match
                _ = self.sendSearchRenderer(.{ .search_selected_match = null });

                // Reset the selected index
                self.sendSearchResult(.{ .search_selected = null });
            }

            try self.renderer_thread.wakeup.notify();
        },

        .total_matches => |total| {
            self.sendSearchResult(.{ .search_total = total });
        },

        // When we quit, tell our renderer to reset any search state.
        .quit => {
            // The main thread clears a managed search after join. This
            // worker must not publish a lossy reset or race a new search.
            if (self.managed_cli_key != null) return;
            _ = self.sendSearchRenderer(.{ .search_selected_match = null });
            // Owns an arena, same as above.
            const clear_msg: rendererpkg.Message = .{ .search_viewport_matches = .{
                .arena = .init(self.alloc),
                .matches = &.{},
            } };
            if (!self.sendSearchRenderer(clear_msg)) {
                var undelivered = clear_msg.search_viewport_matches;
                undelivered.arena.deinit();
            }
            try self.renderer_thread.wakeup.notify();

            // Reset search totals in the surface
            self.sendSearchResult(.{ .search_total = null });
            self.sendSearchResult(.{ .search_selected = null });
        },

        // Unhandled, so far.
        .complete => {},
    }
}

fn copySearchViewport(self: *Surface, unowned: []const terminal.highlight.Flattened) !rendererpkg.Message.SearchMatches {
    var arena: ArenaAllocator = .init(self.alloc);
    errdefer arena.deinit();
    const alloc = arena.allocator();
    const matches = try alloc.dupe(terminal.highlight.Flattened, unowned);
    for (matches) |*match| match.* = try match.clone(alloc);
    return .{ .arena = arena, .matches = matches };
}

fn sendSearchRenderer(self: *Surface, message: rendererpkg.Message) bool {
    if (self.managed_cli_key == null) return self.sendRenderer(message);
    if (self.managed_tab_rollback.closing.load(.acquire)) return false;
    self.managed_search_updates.publish(global.io(), switch (message) {
        .search_viewport_matches => |matches| .{ .viewport = .{ .set = matches } },
        .search_selected_match => |selected| .{ .selected = .{ .set = selected } },
        else => unreachable,
    });
    return true;
}

fn sendSearchResult(self: *Surface, message: Message) void {
    if (self.managed_cli_key == null) {
        publishSearchResult(self.surfaceMailbox(), message, null);
        return;
    }
    publishSearchResult(self.surfaceMailbox(), .{ .managed_search_result = .{
        .generation = self.managed_search_generation,
        .value = switch (message) {
            .search_total => |total| .{ .total = total },
            .search_selected => |selected| .{ .selected = selected },
            else => unreachable,
        },
    } }, &self.managed_search_stop);
}

fn endSearch(self: *Surface, search: *Search) void {
    if (self.managed_cli_key != null) self.managed_search_stop.store(true, .release);
    search.deinit();
    self.search = null;
    if (self.managed_cli_key == null) return;
    self.managed_search_generation += 1;
    self.managed_search_ended.store(0, .release);
    self.managed_search_updates.clear(global.io());
    self.renderer_thread.wakeup.notify() catch {};
    const app = self.app;
    const id = self.id;
    const generation = self.managed_search_generation;
    self.showSearchTotal(null) catch |err|
        log.warn("failed to clear managed search total err={}", .{err});
    // A native action can synchronously close the Surface or start a
    // replacement search. Never send the old reset into that instance.
    const current = app.findSurfaceByID(id) orelse return;
    if (current != self or current.search != null or current.managed_search_generation != generation) return;
    current.showSearchSelected(null) catch |err|
        log.warn("failed to clear managed search selection err={}", .{err});
}

fn managedSearchExit(userdata: *anyopaque, generation: u64) void {
    const self: *Surface = @ptrCast(@alignCast(userdata));
    self.managed_search_ended.store(generation, .release);
    self.app.managed_search_end_due.store(true, .release);
    self.rt_app.wakeup();
}

pub fn managedSearchEnded(self: *const Surface) bool {
    return self.managed_cli_key != null and self.search != null and
        self.managed_search_ended.load(.acquire) == self.managed_search_generation;
}

pub fn finishEndedManagedSearch(self: *Surface) void {
    if (!self.managedSearchEnded()) return;
    if (self.search) |*search| self.endSearch(search);
}

fn acceptManagedSearchResult(self: *const Surface, generation: u64) bool {
    return self.managed_cli_key != null and self.search != null and
        generation == self.managed_search_generation and !self.managedSearchEnded();
}

fn sendSearchRequest(self: *Surface, search: *Search, request: terminal.search.Thread.Message) bool {
    if (self.managedSearchEnded()) {
        request.deinit();
        return false;
    }
    if (search.state.mailbox.push(global.io(), request, if (self.managed_cli_key != null) .instant else .forever) == 0) {
        request.deinit();
        return false;
    }
    search.state.wakeup.notify() catch {};
    return true;
}

fn publishSearchResult(mailbox: anytype, message: Message, closing: ?*const std.atomic.Value(bool)) void {
    if (closing) |cancelled| {
        if (cancelled.load(.acquire)) return;
        // The main thread can join search on both Surface close and
        // explicit end-search. Neither may depend on it draining this
        // mailbox, even if only the search itself is stopping.
        _ = mailbox.push(message, .{ .ns = 10 * std.time.ns_per_ms });
    } else _ = mailbox.push(message, .forever);
}

/// Call this when modifiers change. This is safe to call even if modifiers
/// match the previous state.
///
/// This is not publicly exported because modifier changes happen implicitly
/// on mouse callbacks, key callbacks, etc.
///
/// The renderer state mutex MUST NOT be held.
fn modsChanged(self: *Surface, mods: input.Mods) void {
    // The only place we keep track of mods currently is on the mouse.
    if (!self.mouse.mods.equal(mods)) {
        // The mouse mods only contain binding modifiers since we don't
        // want caps/num lock or sided modifiers to affect the mouse.
        self.mouse.mods = mods.binding();

        // We also need to update the renderer so it knows if it should
        // highlight links. Additionally, mark the screen as dirty so
        // that the highlight state of all links is properly updated.
        {
            self.renderer_state.mutex.lockUncancelable(global.io());
            defer self.renderer_state.mutex.unlock(global.io());
            self.renderer_state.mouse.mods = self.mouseModsWithCapture(self.mouse.mods);

            // We use the clear screen dirty flag to force a rebuild of all
            // rows because changing mouse mods can affect the highlight state
            // of a link. If there is no link this seems very wasteful but
            // its really only one frame so it's not so bad.
            self.renderer_state.terminal.flags.dirty.clear = true;
        }

        self.queueRender() catch |err| {
            // Not a big deal if this fails.
            log.warn("failed to notify renderer of mods change err={}", .{err});
        };
    }
}

/// Call this whenever the mouse moves or mods changed. The time
/// at which this is called may matter for the correctness of other
/// mouse events (see cursorPosCallback) but this is shared logic
/// for multiple events.
fn mouseRefreshLinks(
    self: *Surface,
    pos: apprt.CursorPos,
    pos_vp: terminal.point.Coordinate,
    over_link: bool,
) !void {
    // If the position is outside our viewport, do nothing
    if (pos.x < 0 or pos.y < 0) return;

    // Update the last point that we checked for links so we don't
    // recheck if the mouse moves some pixels to the same point.
    self.mouse.link_point = pos_vp;

    // We use an arena for everything below to make things easy to clean up.
    // In the case we don't do any allocs this is very cheap to setup
    // (effectively just struct init).
    var arena = ArenaAllocator.init(self.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Get our link at the current position. This returns null if there
    // isn't a link OR if we shouldn't be showing links for some reason
    // (see further comments for cases).
    const link_: ?apprt.action.MouseOverLink, const preview: bool = link: {
        // If we clicked and our mouse moved cells then we never
        // highlight links until the mouse is unclicked. This follows
        // standard macOS and Linux behavior where a click and drag cancels
        // mouse actions.
        const left_idx = @intFromEnum(input.MouseButton.left);
        if (self.mouse.click_state[left_idx] == .press) click: {
            const pin = self.mouse.activeLeftClickPin(&self.io.terminal.screens) orelse break :click;
            const click_pt = self.io.terminal.screens.active.pages.pointFromPin(
                .viewport,
                pin.*,
            ) orelse break :click;

            if (!click_pt.coord().eql(pos_vp)) {
                log.debug("mouse moved while left click held, ignoring link hover", .{});
                break :link .{ null, false };
            }
        }

        const link = (try self.linkAtPos(pos)) orelse break :link .{ null, false };
        switch (link.action) {
            .open => {
                const str = try self.io.terminal.screens.active.selectionString(alloc, .{
                    .sel = link.selection,
                    .trim = false,
                });
                break :link .{
                    .{ .url = str },
                    self.config.link_previews == .true,
                };
            },

            ._open_osc8 => {
                // Show the URL in the status bar
                const pin = link.selection.start();
                const uri = self.osc8URI(pin) orelse {
                    log.warn("failed to get URI for OSC8 hyperlink", .{});
                    break :link .{ null, false };
                };
                break :link .{
                    .{ .url = try alloc.dupeZ(u8, uri) },
                    self.config.link_previews != .false,
                };
            },
        }
    };

    // If we found a link, setup our internal state and notify the
    // apprt so it can highlight it.
    if (link_) |link| {
        self.renderer_state.mouse.point = pos_vp;
        self.mouse.over_link = true;
        self.renderer_state.terminal.screens.active.dirty.hyperlink_hover = true;
        _ = try self.rt_app.performAction(
            .{ .surface = self },
            .mouse_shape,
            .pointer,
        );

        if (preview) {
            _ = try self.rt_app.performAction(
                .{ .surface = self },
                .mouse_over_link,
                link,
            );
        }

        try self.queueRender();
        return;
    }

    // No link, if we're previously over a link then we need to clear
    // the over-link apprt state.
    if (over_link) {
        _ = try self.rt_app.performAction(
            .{ .surface = self },
            .mouse_shape,
            self.io.terminal.mouse_shape,
        );
        _ = try self.rt_app.performAction(
            .{ .surface = self },
            .mouse_over_link,
            .{ .url = "" },
        );
        try self.queueRender();
        return;
    }
}

/// Called when our renderer health state changes.
fn updateRendererHealth(self: *Surface, health: rendererpkg.Health) void {
    log.warn("renderer health status change status={}", .{health});
    _ = self.rt_app.performAction(
        .{ .surface = self },
        .renderer_health,
        health,
    ) catch |err| {
        log.warn("failed to notify app of renderer health change err={}", .{err});
    };
}

/// Called when the scrollbar state changes.
fn updateScrollbar(self: *Surface, scrollbar: terminal.Scrollbar) void {
    _ = self.rt_app.performAction(
        .{ .surface = self },
        .scrollbar,
        scrollbar,
    ) catch |err| {
        log.warn("failed to notify app of scrollbar change err={}", .{err});
    };
}

/// Called when the render thread has pushed a new frame.
/// Notifies the apprt to redraw this surface.
fn redraw(self: *Surface) void {
    _ = self.rt_app.performAction(
        .{ .surface = self },
        .render,
        {},
    ) catch |err| {
        log.warn("failed to notify app of frame present err={}", .{err});
    };
}

/// This should be called anytime `config_conditional_state` changes
/// so that the apprt can reload the configuration.
fn notifyConfigConditionalState(self: *Surface) void {
    _ = self.rt_app.performAction(
        .{ .surface = self },
        .reload_config,
        .{ .soft = true },
    ) catch |err| {
        log.warn("failed to notify app of config state change err={}", .{err});
    };
}

/// Update our configuration at runtime. This can be called by the apprt
/// to set a surface-specific configuration that differs from the app
/// or other surfaces.
pub fn updateConfig(
    self: *Surface,
    original: *const configpkg.Config,
) !void {
    // Apply our conditional state. If we fail to apply the conditional state
    // then we log and attempt to move forward with the old config.
    var config_: ?configpkg.Config = original.changeConditionalState(
        self.config_conditional_state,
    ) catch |err| err: {
        log.warn("failed to apply conditional state to config err={}", .{err});
        break :err null;
    };
    defer if (config_) |*c| c.deinit();

    // We want a config pointer for everything so we get that either
    // based on our conditional state or the original config.
    const config: *const configpkg.Config = if (config_) |*c| c else original;

    // Update our new derived config immediately
    const derived = DerivedConfig.init(self.alloc, config) catch |err| {
        // If the derivation fails then we just log and return. We don't
        // hard fail in this case because we don't want to error the surface
        // when config fails we just want to keep using the old config.
        log.err("error updating configuration err={}", .{err});
        return;
    };
    self.config.deinit();
    self.config = derived;

    // If our mouse is hidden but we disabled mouse hiding, then show it again.
    if (!self.config.mouse_hide_while_typing and self.mouse.hidden) {
        self.showMouse();
    }

    // If we are in the middle of a key sequence, clear it.
    self.endKeySequence(.drop, .free);

    // Deactivate all key tables since they may have changed. Importantly,
    // we store pointers into the config as part of our table stack so
    // we can't keep them active across config changes. But this behavior
    // also matches key sequences.
    _ = self.deactivateAllKeyTables() catch |err| {
        log.warn("failed to deactivate key tables err={}", .{err});
    };

    // Before sending any other config changes, we give the renderer a new font
    // grid. We could check to see if there was an actual change to the font,
    // but this is easier and pretty rare so it's not a performance concern.
    //
    // (Calling setFontSize builds and sends a new font grid to the renderer.)
    try self.setFontSize(font_size: {
        // If we have manually adjusted the font size, keep it that way.
        if (self.font_size_adjusted) {
            log.info("font size manually adjusted, preserving previous size on config reload", .{});
            break :font_size self.font_size;
        }

        // If we haven't, then we update to the configured font size.
        // This allows config changes to update the font size. We used to
        // never do this but it was a common source of confusion and people
        // assumed that Ghostty was broken! This logic makes more sense.
        var size = self.font_size;
        size.points = std.math.clamp(config.@"font-size", 1.0, 255.0);
        break :font_size size;
    });

    // We need to store our configs in a heap-allocated pointer so that
    // our messages aren't huge.
    var renderer_message = try rendererpkg.Message.initChangeConfig(self.alloc, config);
    errdefer renderer_message.deinit();
    var termio_config_ptr = try self.alloc.create(termio.Termio.DerivedConfig);
    errdefer self.alloc.destroy(termio_config_ptr);
    termio_config_ptr.* = try termio.Termio.DerivedConfig.init(self.alloc, config);
    errdefer termio_config_ptr.deinit();

    if (!self.sendRenderer(renderer_message) and self.managed_cli_key != null) renderer_message.deinit();
    self.queueIo(.{
        .change_config = .{
            .alloc = self.alloc,
            .ptr = termio_config_ptr,
        },
    }, .unlocked);

    // With mailbox messages sent, we have to wake them up so they process it.
    self.queueRender() catch |err| {
        log.warn("failed to notify renderer of config change err={}", .{err});
    };

    // If we have a title set then we update our window to have the
    // newly configured title.
    if (config.title) |title| _ = try self.rt_app.performAction(
        .{ .surface = self },
        .set_title,
        .{ .title = title },
    );

    // Notify the window
    _ = try self.rt_app.performAction(
        .{ .surface = self },
        .config_change,
        .{ .config = config },
    );
}

const InitialSizeError = error{
    ContentScaleUnavailable,
    AppActionFailed,
};

/// Recalculate the initial size of the window based on the
/// configuration and invoke the apprt `initial_size` action if
/// necessary.
fn recomputeInitialSize(
    self: *Surface,
) InitialSizeError!void {
    // Both width and height must be set for this to work, as
    // documented on the config options.
    if (self.config.window_height <= 0 or
        self.config.window_width <= 0) return;

    const scale = self.rt_surface.getContentScale() catch
        return error.ContentScaleUnavailable;
    const height = @max(
        self.config.window_height,
        min_window_height_cells,
    ) * self.size.cell.height;
    const width = @max(
        self.config.window_width,
        min_window_width_cells,
    ) * self.size.cell.width;
    const width_f32: f32 = @floatFromInt(width);
    const height_f32: f32 = @floatFromInt(height);

    // The final values are affected by content scale and we need to
    // account for the padding so we get the exact correct grid size.
    const final_width: u32 =
        @as(u32, @intFromFloat(@ceil(width_f32 / scale.x))) +
        self.size.padding.left +
        self.size.padding.right;
    const final_height: u32 =
        @as(u32, @intFromFloat(@ceil(height_f32 / scale.y))) +
        self.size.padding.top +
        self.size.padding.bottom;

    _ = self.rt_app.performAction(
        .{ .surface = self },
        .initial_size,
        .{ .width = final_width, .height = final_height },
    ) catch return error.AppActionFailed;
}

/// Represents text read from the terminal and some metadata about it
/// that is often useful to apprts.
pub const Text = struct {
    /// The text that was read from the terminal.
    text: [:0]const u8,

    /// The viewport information about this text, if it is visible in
    /// the viewport.
    viewport: ?Viewport = null,

    pub const Viewport = struct {
        /// The top-left corner of the selection in pixels within the viewport.
        tl_px_x: f64,
        tl_px_y: f64,

        /// The linear offset of the start of the selection and the length.
        /// This is "linear" in the sense that it is the offset in the
        /// flattened viewport as a single array of text.
        ///
        /// Note: these values are currently wrong if there is a partially
        /// visible selection in the viewport (i.e. the top-left or
        /// bottom-right of the selection is outside the viewport). But the
        /// apprt usecase we have right now doesn't require these to be
        /// correct so... let's fix this later. The wrong values will always
        /// be within the text bounds so we aren't risking an overflow.
        offset_start: u32,
        offset_len: u32,
    };

    pub fn deinit(self: *Text, alloc: Allocator) void {
        alloc.free(self.text);
    }
};

/// Grab the value of text at the given selection point. Note that the
/// selection structure is used as a way to determine the area of the
/// screen to read from, it doesn't have to match the user's current
/// selection state.
///
/// The returned value contains allocated data and must be deinitialized.
pub fn dumpText(
    self: *Surface,
    alloc: Allocator,
    sel: terminal.Selection,
) !Text {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    return try self.dumpTextLocked(alloc, sel);
}

/// Same as `dumpText` but assumes the renderer state mutex is already
/// held.
pub fn dumpTextLocked(
    self: *Surface,
    alloc: Allocator,
    sel: terminal.Selection,
) !Text {
    // Read out the text
    const text = try self.io.terminal.screens.active.selectionString(alloc, .{
        .sel = sel,
        .trim = false,
    });
    errdefer alloc.free(text);

    // Calculate our viewport info if we can.
    const vp: ?Text.Viewport = viewport: {
        // If our bottom right pin is before the viewport, then we can't
        // possibly have this text be within the viewport.
        const vp_tl_pin = self.io.terminal.screens.active.pages.getTopLeft(.viewport);
        const br_pin = sel.bottomRight(self.io.terminal.screens.active);
        if (br_pin.before(vp_tl_pin)) break :viewport null;

        // If our top-left pin is after the viewport, then we can't possibly
        // have this text be within the viewport.
        const vp_br_pin = self.io.terminal.screens.active.pages.getBottomRight(.viewport) orelse {
            // I don't think this is possible but I don't want to crash on
            // that assertion so let's just break out...
            log.warn("viewport bottom-right pin not found, bug?", .{});
            break :viewport null;
        };
        const tl_pin = sel.topLeft(self.io.terminal.screens.active);
        if (vp_br_pin.before(tl_pin)) break :viewport null;

        // We established that our top-left somewhere before the viewport
        // bottom-right and that our bottom-right is somewhere after
        // the top-left. This means that at least some portion of our
        // selection is within the viewport.

        // Our top-left point. If it doesn't exist in the viewport it must
        // be before and we can return (0,0).
        const tl_pt: terminal.Point = self.io.terminal.screens.active.pages.pointFromPin(
            .viewport,
            tl_pin,
        ) orelse tl: {
            if (comptime std.debug.runtime_safety) {
                assert(tl_pin.before(vp_tl_pin));
            }

            break :tl .{ .viewport = .{} };
        };

        // Our bottom-right point. If it doesn't exist in the viewport
        // it must be the bottom-right of the viewport.
        const br_pt = self.io.terminal.screens.active.pages.pointFromPin(
            .viewport,
            br_pin,
        ) orelse br: {
            if (comptime std.debug.runtime_safety) {
                assert(vp_br_pin.before(br_pin));
            }

            break :br self.io.terminal.screens.active.pages.pointFromPin(
                .viewport,
                vp_br_pin,
            ).?;
        };

        const tl_coord = tl_pt.coord();
        const br_coord = br_pt.coord();

        // Our sizes are all scaled so we need to send the unscaled values back.
        const content_scale = self.rt_surface.getContentScale() catch .{ .x = 1, .y = 1 };
        const x: f64 = x: {
            // Simple x * cell width gives the left
            var x: f64 = @floatFromInt(tl_coord.x * self.size.cell.width);

            // Add padding
            x += @floatFromInt(self.size.padding.left);

            // Scale
            x /= content_scale.x;

            break :x x;
        };
        const y: f64 = y: {
            // Simple y * cell height gives the top
            var y: f64 = @floatFromInt(tl_coord.y * self.size.cell.height);

            // We want the text baseline
            y += @floatFromInt(self.size.cell.height);
            y -= @floatFromInt(self.font_metrics.cell_baseline);

            // Add padding
            y += @floatFromInt(self.size.padding.top);

            // Scale
            y /= content_scale.y;

            break :y y;
        };

        // Utilize viewport sizing to convert to offsets
        const start = tl_coord.y * self.io.terminal.screens.active.pages.cols + tl_coord.x;
        const end = br_coord.y * self.io.terminal.screens.active.pages.cols + br_coord.x;

        break :viewport .{
            .tl_px_x = x,
            .tl_px_y = y,
            .offset_start = start,
            .offset_len = end - start,
        };
    };

    return .{
        .text = text,
        .viewport = vp,
    };
}

/// Returns true if the terminal has a selection.
pub fn hasSelection(self: *const Surface) bool {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    return self.io.terminal.screens.active.selection != null;
}

/// Returns the selected text. This is allocated.
pub fn selectionString(self: *Surface, alloc: Allocator) !?[:0]const u8 {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    const sel = self.io.terminal.screens.active.selection orelse return null;
    return try self.io.terminal.screens.active.selectionString(alloc, .{
        .sel = sel,
        .trim = false,
    });
}

/// Returns the pwd of the terminal, if any. This is always copied because
/// the pwd can change at any point from termio. If we are calling from the IO
/// thread you should just check the terminal directly.
pub fn pwd(
    self: *const Surface,
    alloc: Allocator,
) Allocator.Error!?[]const u8 {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    const terminal_pwd = self.io.terminal.getPwd() orelse return null;
    return try alloc.dupe(u8, terminal_pwd);
}

/// Resolves a relative file path to an absolute path using the terminal's pwd.
fn resolvePathForOpening(
    self: *Surface,
    path: []const u8,
) Allocator.Error!?[]const u8 {
    if (!std.fs.path.isAbsolute(path)) {
        const terminal_pwd = self.io.terminal.getPwd() orelse {
            return null;
        };

        const resolved = try std.fs.path.resolve(self.alloc, &.{ terminal_pwd, path });

        std.Io.Dir.accessAbsolute(global.io(), resolved, .{}) catch {
            self.alloc.free(resolved);
            return null;
        };

        return resolved;
    }

    return null;
}

/// Returns the x/y coordinate of where the IME (Input Method Editor)
/// keyboard should be rendered.
pub fn imePoint(self: *const Surface) apprt.IMEPos {
    self.renderer_state.mutex.lockUncancelable(global.io());
    const cursor = self.renderer_state.terminal.screens.active.cursor;
    const preedit_width: usize = if (self.renderer_state.preedit) |preedit| preedit.width() else 0;
    self.renderer_state.mutex.unlock(global.io());

    // TODO: need to handle when scrolling and the cursor is not
    // in the visible portion of the screen.

    // Our sizes are all scaled so we need to send the unscaled values back.
    const content_scale = self.rt_surface.getContentScale() catch .{ .x = 1, .y = 1 };

    const x: f64 = x: {
        // Simple x * cell width gives the top-left corner, then add padding offset
        var x: f64 = @floatFromInt(cursor.x * self.size.cell.width + self.size.padding.left);

        // We want the midpoint
        x += @as(f64, @floatFromInt(self.size.cell.width)) / 2;

        // And scale it
        x /= content_scale.x;

        break :x x;
    };

    const y: f64 = y: {
        // Simple y * cell height gives the top-left corner, then add padding offset
        var y: f64 = @floatFromInt(cursor.y * self.size.cell.height + self.size.padding.top);

        // We want the bottom
        y += @floatFromInt(self.size.cell.height);

        // And scale it
        y /= content_scale.y;

        break :y y;
    };

    // Our height for now is always just the cell height because our preedit
    // rendering only renders in a single line.
    const height: f64 = height: {
        var height: f64 = @floatFromInt(self.size.cell.height);
        height /= content_scale.y;
        break :height height;
    };
    const width: f64 = width: {
        var width: f64 = @floatFromInt(preedit_width * self.size.cell.width);

        // Our max width is the remaining screen width after the cursor.
        // We don't have to deal with wrapping because the preedit doesn't
        // wrap right now.
        const screen_width: f64 = @floatFromInt(self.size.terminal().width);
        const x_offset: f64 = @floatFromInt((cursor.x + 1) * self.size.cell.width);
        const max = screen_width - x_offset;
        width = @min(width, max);

        // Note: we don't apply content scale here because it looks like
        // for some reason in macOS its already scaled. I'm not sure why
        // that is so I'm going to just leave this comment here so its known
        // that I left this out on purpose pending more investigation.

        break :width width;
    };

    return .{
        .x = x,
        .y = y,
        .width = width,
        .height = height,
    };
}

fn clipboardWrite(self: *const Surface, data: []const u8, loc: apprt.Clipboard) !void {
    if (self.config.clipboard_write == .deny) {
        log.info("application attempted to write clipboard, but 'clipboard-write' is set to deny", .{});
        return;
    }

    // Decode with the SIMD decoder, strict per the Kitty clipboard
    // spec that also governs OSC 52 base64 handling: a request with
    // characters outside the base64 alphabet is discarded entirely
    // (never partially decoded), while a missing-padding tail is
    // tolerated since OSC 52 has no way to report errors.
    var buf = try self.alloc.allocSentinel(u8, simd.base64.maxLen(data), 0);
    defer self.alloc.free(buf);
    const decoded = simd.base64.decodeStrict(data, buf, .optional) catch {
        log.info("application sent invalid base64 data for OSC 52", .{});
        return;
    };
    buf[decoded.len] = 0;

    // When clipboard-write is "ask" a prompt is displayed to the user asking
    // them to confirm the clipboard access. Each app runtime handles this
    // differently.
    const confirm = self.config.clipboard_write == .ask;
    self.rt_surface.setClipboard(loc, &.{.{
        .mime = "text/plain",
        .data = buf[0..decoded.len :0],
    }}, confirm) catch |err| {
        log.err("error setting clipboard string err={}", .{err});
        return;
    };
}

fn copySelectionToClipboards(
    self: *Surface,
    sel: terminal.Selection,
    clipboards: []const apprt.Clipboard,
    format: input.Binding.Action.CopyToClipboard,
) !void {
    // Create an arena to simplify memory management here.
    var arena = ArenaAllocator.init(self.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    // The options we'll use for all formatting. We'll just override the
    // emit format.
    const opts: terminal.formatter.Options = .{
        .emit = .plain, // We'll override this below
        .unwrap = true,
        .trim = self.config.clipboard_trim_trailing_spaces,
        .codepoint_map = self.config.clipboard_codepoint_map.map.list,
        .background = self.io.terminal.colors.background.get(),
        .foreground = self.io.terminal.colors.foreground.get(),
        .palette = &self.io.terminal.colors.palette.current,
    };

    const ScreenFormatter = terminal.formatter.ScreenFormatter;
    var aw: std.Io.Writer.Allocating = .init(alloc);
    var contents_buf: [2]apprt.ClipboardContent = undefined;
    var contents: std.ArrayList(apprt.ClipboardContent) = .initBuffer(&contents_buf);
    switch (format) {
        .plain => {
            var formatter: ScreenFormatter = .init(self.io.terminal.screens.active, opts);
            formatter.content = .{ .selection = sel };
            try formatter.format(&aw.writer);
            contents.appendAssumeCapacity(.{
                .mime = "text/plain",
                .data = try aw.toOwnedSliceSentinel(0),
            });
        },

        .vt => {
            var formatter: ScreenFormatter = .init(self.io.terminal.screens.active, opts: {
                var copy = opts;
                copy.emit = .vt;
                break :opts copy;
            });
            formatter.content = .{ .selection = sel };
            try formatter.format(&aw.writer);

            // Note: We don't apply codepoint mappings to VT format since it contains
            // escape sequences that should be preserved as-is
            contents.appendAssumeCapacity(.{
                .mime = "text/plain",
                .data = try aw.toOwnedSliceSentinel(0),
            });
        },

        .html => {
            var formatter: ScreenFormatter = .init(self.io.terminal.screens.active, opts: {
                var copy = opts;
                copy.emit = .html;
                break :opts copy;
            });
            formatter.content = .{ .selection = sel };
            try formatter.format(&aw.writer);

            // Note: We don't apply codepoint mappings to HTML format since HTML
            // has its own character encoding and entity system
            contents.appendAssumeCapacity(.{
                .mime = "text/html",
                .data = try aw.toOwnedSliceSentinel(0),
            });
        },

        .mixed => {
            // First, generate plain text with codepoint mappings applied
            var formatter: ScreenFormatter = .init(self.io.terminal.screens.active, opts);
            formatter.content = .{ .selection = sel };
            try formatter.format(&aw.writer);
            contents.appendAssumeCapacity(.{
                .mime = "text/plain",
                .data = try aw.toOwnedSliceSentinel(0),
            });

            assert(aw.written().len == 0);
            // Second, generate HTML without codepoint mappings
            formatter = .init(self.io.terminal.screens.active, opts: {
                var copy = opts;
                copy.emit = .html;

                // We purposely don't emit background/foreground for mixed
                // mode because the HTML contents is often used for rich text
                // input and with trimmed spaces it looks pretty bad.
                copy.background = null;
                copy.foreground = null;

                break :opts copy;
            });
            formatter.content = .{ .selection = sel };
            try formatter.format(&aw.writer);

            // Note: We don't apply codepoint mappings to HTML format
            contents.appendAssumeCapacity(.{
                .mime = "text/html",
                .data = try aw.toOwnedSliceSentinel(0),
            });
        },
    }

    assert(contents.items.len > 0);
    for (clipboards) |clipboard| self.rt_surface.setClipboard(
        clipboard,
        contents.items,
        false,
    ) catch |err| {
        log.err(
            "error setting clipboard string clipboard={} err={}",
            .{ clipboard, err },
        );
    };
}

/// Set the active selection and notify the apprt on a genuine state
/// transition. All selection mutations route through here rather than
/// `screen.select` directly so the notification fires consistently. To
/// also copy per `copy_on_select`, use `setSelectionAndCopy`.
///
/// This must be called with the renderer mutex held.
fn setSelection(self: *Surface, sel_: ?terminal.Selection) !void {
    // Compute the transition before `select` below, which untracks (frees)
    // the previous selection's tracked pins; reading them after would be a
    // use-after-free.
    const prev_ = self.io.terminal.screens.active.selection;
    const changed = changed: {
        const prev = prev_ orelse break :changed sel_ != null;
        const sel = sel_ orelse break :changed true;
        break :changed !sel.eql(prev);
    };

    try self.io.terminal.screens.active.select(sel_);

    if (changed) {
        _ = self.rt_app.performAction(
            .{ .surface = self },
            .selection_changed,
            {},
        ) catch |err| {
            log.warn("apprt failed selection_changed notification err={}", .{err});
        };
    }
}

/// Set a selection and, per `copy_on_select`, copy it to the clipboard.
/// For committing selection gestures (mouse release, select-all binding).
///
/// This must be called with the renderer mutex held.
fn setSelectionAndCopy(self: *Surface, sel: terminal.Selection) !void {
    try self.setSelection(sel);

    const targets = copyOnSelectTargets(self.config.copy_on_select);
    if (targets.len == 0) return;
    try self.copySelectionToClipboards(sel, targets, .mixed);
}

/// Which clipboards `copy-on-select` writes. Nothing here checks whether
/// the host has a selection clipboard: `.selection` is handed to the apprt's
/// `setClipboard` regardless, and a host without one (Windows) refuses it
/// there, so `.primary` copies nothing on such a host.
///
/// ⚠️ **`.clipboard` kept its name across 1.4 and changed its meaning**: it
/// used to write both clipboards (that is `.both` now) and it now writes the
/// standard one only. A rename is caught by the compiler; this is not, which
/// is why it is a function with a test rather than an inline switch.
fn copyOnSelectTargets(mode: configpkg.CopyOnSelect) []const apprt.Clipboard {
    return switch (mode) {
        .none => &.{},
        .primary => &.{.selection},
        .clipboard => &.{.standard},
        .both => &.{ .standard, .selection },
    };
}

test "copy-on-select clipboard writes the standard clipboard and not the selection" {
    const testing = std.testing;
    const got = copyOnSelectTargets(.clipboard);
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqual(apprt.Clipboard.standard, got[0]);
    for (got) |c| try testing.expect(c != .selection);

    // The neighbours, so a swap between arms is caught too.
    try testing.expectEqual(@as(usize, 0), copyOnSelectTargets(.none).len);
    try testing.expectEqualSlices(apprt.Clipboard, &.{.selection}, copyOnSelectTargets(.primary));
    try testing.expectEqualSlices(apprt.Clipboard, &.{ .standard, .selection }, copyOnSelectTargets(.both));
}

/// The clipboard a middle click pastes from, or null for "do nothing".
/// `primary-paste` does nothing without a selection clipboard: upstream
/// dropped the old fallback to the standard clipboard, which is why the
/// Windows default is `clipboard-paste` (see `middle-click-action`).
fn middleClickSource(
    action: configpkg.MiddleClickAction,
    supports_selection: bool,
) ?apprt.Clipboard {
    return switch (action) {
        .ignore => null,
        .@"clipboard-paste" => .standard,
        .@"primary-paste" => if (supports_selection) .selection else null,
    };
}

test "a middle click on Windows pastes something by default" {
    // The Windows host declares `supports_selection_clipboard: false`
    // (windows/host/src/main.rs). With upstream's default this is null: a
    // middle click that does nothing, which no other test would notice.
    const got = middleClickSource(configpkg.Config.middleClickActionDefault(.windows), false);
    try std.testing.expectEqual(@as(?apprt.Clipboard, .standard), got);
}

test "middle-click primary-paste still reads the selection where there is one" {
    const testing = std.testing;
    try testing.expectEqual(
        @as(?apprt.Clipboard, .selection),
        middleClickSource(configpkg.Config.middleClickActionDefault(.linux), true),
    );
    try testing.expectEqual(@as(?apprt.Clipboard, .selection), middleClickSource(.@"primary-paste", true));
    try testing.expectEqual(@as(?apprt.Clipboard, null), middleClickSource(.@"primary-paste", false));
    try testing.expectEqual(@as(?apprt.Clipboard, null), middleClickSource(.ignore, true));
}

/// Change the cell size for the terminal grid. This can happen as
/// a result of changing the font size at runtime.
fn setCellSize(self: *Surface, size: rendererpkg.CellSize) !void {
    // Update our cell size within our size struct
    self.size.cell = size;
    self.balancePaddingIfNeeded();

    // Notify the terminal
    self.queueIo(.{ .resize = self.size }, .unlocked);

    // Update our terminal default size if necessary.
    self.recomputeInitialSize() catch |err| {
        // We don't treat this as a fatal error because not setting
        // an initial size shouldn't stop our terminal from working.
        log.warn("unable to recompute initial window size: {}", .{err});
    };

    // Notify the window
    _ = try self.rt_app.performAction(
        .{ .surface = self },
        .cell_size,
        .{ .width = size.width, .height = size.height },
    );
}

/// Change the font size.
///
/// This can only be called from the main thread.
pub fn setFontSize(self: *Surface, size: font.face.DesiredSize) !void {
    log.debug("set font size size={}", .{size.points});

    // Update our font size so future changes work
    self.font_size = size;

    // We need to build up a new font stack for this font size.
    const font_grid_key, const font_grid = try self.app.font_grid_set.ref(
        &self.config.font,
        self.font_size,
    );
    errdefer self.app.font_grid_set.deref(font_grid_key);

    // Set our cell size
    try self.setCellSize(.{
        .width = font_grid.metrics.cell_width,
        .height = font_grid.metrics.cell_height,
    });

    // Notify our render thread of the new font stack. The renderer
    // MUST accept the new font grid and deref the old.
    const sent = self.sendRenderer(.{
        .font_grid = .{
            .grid = font_grid,
            .set = &self.app.font_grid_set,
            .old_key = self.font_grid_key,
            .new_key = font_grid_key,
        },
    });

    if (!sent and self.managed_cli_key != null) return error.ManagedRendererMailboxFull;
    // Once we've sent the key we can replace our key
    self.font_grid_key = font_grid_key;
    self.font_metrics = font_grid.metrics;

    // Schedule render which also drains our mailbox
    self.queueRender() catch unreachable;
}

/// This queues a render operation with the renderer thread. The render
/// isn't guaranteed to happen immediately but it will happen as soon as
/// practical.
fn queueRender(self: *Surface) !void {
    try self.renderer_thread.wakeup.notify();
}

/// Called by the apprt when the surface's display is realized.
/// Notifies the renderer so it can begin rendering.
/// Safe to call from the main thread.
pub fn displayRealized(self: *Surface) !void {
    try self.renderer.displayRealized();
}

/// Called by the apprt when the surface's display is unrealized (the surface
/// is being destroyed or reparented). Safe to call from the main thread.
pub fn displayUnrealized(self: *Surface) void {
    self.renderer.displayUnrealized();

    // Wake the render thread so it notices `display_realized` is now false
    // and releases GPU resources (swap chain and shaders).
    self.renderer_thread.wakeup.notify() catch |err| {
        log.warn("failed to notify renderer thread of unrealize err={}", .{err});
    };
}

pub fn sizeCallback(self: *Surface, size: apprt.SurfaceSize) !void {
    // Crash metadata in case we crash in here
    crash.sentry.thread_state = self.crashThreadState();
    defer crash.sentry.thread_state = null;

    const new_screen_size: rendererpkg.ScreenSize = .{
        .width = size.width,
        .height = size.height,
    };

    // Update our screen size, but only if it actually changed. And if
    // the screen size didn't change, then our grid size could not have
    // changed, so we just return.
    if (self.size.screen.equals(new_screen_size)) return;

    try self.resize(new_screen_size);
}

fn resize(self: *Surface, size: rendererpkg.ScreenSize) !void {
    // Save our screen size
    self.size.screen = size;
    self.balancePaddingIfNeeded();

    // Recalculate our grid size. Because Ghostty supports fluid resizing,
    // its possible the grid doesn't change at all even if the screen size changes.
    // We have to update the IO thread no matter what because we send
    // pixel-level sizing to the subprocess.
    const grid_size = self.size.grid();
    if (grid_size.columns < 5 and (self.size.padding.left > 0 or self.size.padding.right > 0)) {
        log.warn("WARNING: very small terminal grid detected with padding " ++
            "set. Is your padding reasonable?", .{});
    }
    if (grid_size.rows < 2 and (self.size.padding.top > 0 or self.size.padding.bottom > 0)) {
        log.warn("WARNING: very small terminal grid detected with padding " ++
            "set. Is your padding reasonable?", .{});
    }

    // Mail the IO thread
    self.queueIo(.{ .resize = self.size }, .unlocked);

    // Mail the render thread so it updates its padding and screen size.
    //
    // ⚠️ Not upstream's bare `mailbox.push(..., .forever)`: every renderer
    // post in this file goes through `Thread.send` with `wakerFor`, because
    // on Windows a by-value copy of the `xev.Async` has no waiter and a
    // blocking push on a full mailbox never gets its consumer woken.
    _ = self.sendRenderer(.{ .resize = self.size });
    self.queueRender() catch |err| {
        log.warn("failed to notify renderer of resize err={}", .{err});
    };
}

/// Recalculate the balanced padding if needed.
fn balancePaddingIfNeeded(self: *Surface) void {
    if (self.config.window_padding_balance == .false) return;
    const content_scale = try self.rt_surface.getContentScale();
    const x_dpi = content_scale.x * font.face.default_dpi;
    const y_dpi = content_scale.y * font.face.default_dpi;
    self.size.balancePadding(self.config.scaledPadding(x_dpi, y_dpi), self.config.window_padding_balance);
}

/// Called to set the preedit state for character input. Preedit is used
/// with dead key states, for example, when typing an accent character.
/// This should be called with null to reset the preedit state.
///
/// The core surface will NOT reset the preedit state on charCallback or
/// keyCallback and we rely completely on the apprt implementation to track
/// the preedit state correctly.
///
/// The preedit input must be UTF-8 encoded.
pub fn preeditCallback(self: *Surface, preedit_: ?[]const u8) !void {
    // log.debug("text preeditCallback value={any}", .{preedit_});

    // Somebody is composing here (task 1578). Starting or changing a
    // composition is a person at this terminal as surely as a key is; ending
    // one is not stamped -- hosts clear a preedit on their own (a focus
    // change, a pane closing), and the text a composition commits arrives
    // through `textFromPerson`, which stamps the clock itself.
    notePreedit(&self.last_key_time, &self.composition_updated, preedit_, .now(global.io(), .boot));

    // Crash metadata in case we crash in here
    crash.sentry.thread_state = self.crashThreadState();
    defer crash.sentry.thread_state = null;

    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    // We clear our selection when ANY OF:
    // 1. We have an existing preedit
    // 2. We have preedit text
    if (self.renderer_state.preedit != null or
        preedit_ != null)
    {
        if (self.config.selection_clear_on_typing) {
            self.setSelection(null) catch {};
        }
    }

    // We always clear our prior preedit
    if (self.renderer_state.preedit) |p| {
        self.alloc.free(p.codepoints);
        self.renderer_state.preedit = null;
    }

    // Mark preedit dirty flag
    self.io.terminal.flags.dirty.preedit = true;

    // If we have no text, we're done. We queue a render in case we cleared
    // a prior preedit (likely).
    const text = preedit_ orelse {
        try self.queueRender();
        return;
    };

    // We convert the UTF-8 text to codepoints.
    const view = try std.unicode.Utf8View.init(text);
    var it = view.iterator();

    // Allocate the codepoints slice
    const Codepoint = rendererpkg.State.Preedit.Codepoint;
    var codepoints: std.ArrayList(Codepoint) = .empty;
    defer codepoints.deinit(self.alloc);
    while (it.nextCodepoint()) |cp| {
        const width: usize = @intCast(unicode.table.get(cp).width);

        // I've never seen a preedit text with a zero-width character. In
        // theory its possible but we can't really handle it right now.
        // Let's just ignore it.
        if (width <= 0) continue;

        try codepoints.append(
            self.alloc,
            .{ .codepoint = cp, .wide = width >= 2 },
        );
    }

    // If we have no codepoints, then we're done.
    if (codepoints.items.len == 0) {
        try self.queueRender();
        return;
    }

    self.renderer_state.preedit = .{
        .codepoints = try codepoints.toOwnedSlice(self.alloc),
    };
    try self.queueRender();
}

/// Returns true if the given key event would trigger a keybinding
/// if it were to be processed. This is useful for determining if
/// a key event should be sent to the terminal or not.
///
/// Note that this function does not check if the binding itself
/// is performable, only if the key event would trigger a binding.
/// If a performable binding is found and the event is not performable,
/// then Ghosty will act as though the binding does not exist.
pub fn keyEventIsBinding(
    self: *Surface,
    event_orig: input.KeyEvent,
) ?input.Binding.Flags {
    // Apply key remappings for consistency with keyCallback
    var event = event_orig;
    if (self.config.key_remaps.isRemapped(event_orig.mods)) {
        event.mods = self.config.key_remaps.apply(event_orig.mods);
    }

    switch (event.action) {
        .release => return null,
        .press, .repeat => {},
    }

    // Look up our entry
    const entry: input.Binding.Set.Entry = entry: {
        // If we're in a sequence, check the sequence set
        if (self.keyboard.sequence_set) |set| {
            break :entry set.getEvent(event) orelse return null;
        }

        // Check active key tables (inner-most to outer-most)
        const table_items = self.keyboard.table_stack.items;
        for (0..table_items.len) |i| {
            const rev_i: usize = table_items.len - 1 - i;
            if (table_items[rev_i].set.getEvent(event)) |entry| {
                break :entry entry;
            }
        }

        // Check the root set
        break :entry self.config.keybind.set.getEvent(event) orelse return null;
    };

    // Return flags based on the
    return switch (entry.value_ptr.*) {
        .leader => .{},
        inline .leaf, .leaf_chained => |v| v.flags,
    };
}

/// Called for any key events. This handles keybindings, encoding and
/// sending to the terminal, etc.
pub fn keyCallback(
    self: *Surface,
    event_orig: input.KeyEvent,
) !InputEffect {
    // log.warn("text keyCallback event={}", .{event_orig});

    // Apply key remappings to transform modifiers before any processing.
    // This allows users to remap modifier keys at the app level.
    var event = event_orig;
    if (self.config.key_remaps.isRemapped(event_orig.mods)) {
        event.mods = self.config.key_remaps.apply(event_orig.mods);
    }

    // Crash metadata in case we crash in here
    crash.sentry.thread_state = self.crashThreadState();
    defer crash.sentry.thread_state = null;

    // Note that somebody is at this terminal, so Poltergeist keeps out of
    // the way. **Presses only** -- see `keyIsPresence`, which is where the
    // argument is, and which is a pure function so that it can be
    // constructed in a test.
    //
    // `.boot` rather than `.awake`, and it has to match the clock the
    // comparison below uses. `.awake` is `CLOCK_UPTIME_RAW` on macOS and
    // does not count the time the machine is asleep, so the last keystroke
    // of the night and the first delivery of the morning were a few
    // *awake* seconds apart across a closed lid -- and every notice in the
    // ten seconds after the lid opened was held back on account of
    // somebody who had gone to bed.
    if (keyIsPresence(event)) self.last_key_time = .now(global.io(), .boot);

    // The same event, answering the other question. Deliberately *not*
    // restored by the injected-key paths below, for the reason on the field
    // itself: they are not evidence of a person, and they are text in the
    // line.
    const draft_was = self.poltergeist_draft.outstanding;
    self.poltergeist_draft.note(event);

    // And a third: a line was handed to whatever runs here. Whoever typed
    // it -- a person, `terminal_send`, a notice -- it is what starts a turn,
    // and so what starts the wait for a CLI that says nothing before its
    // first one (task 1668, `Bus.noteLineSubmitted`).
    // Not a command to the CLI itself (`/exit`), which starts no turn; the
    // row is read only for a terminal whose wait this would start.
    if (submitsLine(event) and self.app.poltergeist.waitsForFirstLine(self.id)) {
        const command = if (self.cursorRowText(self.alloc)) |row| command: {
            defer self.alloc.free(row);
            break :command poltergeistpkg.Bus.slashCommandLine(row);
        } else false;
        if (!command) self.app.poltergeist.noteLineSubmitted(
            self.id,
            self.app.poltergeistElapsedMs(),
        );
    }

    // A notice that was refused because of that draft comes back once the
    // keyboard has been quiet after this key.
    if (draftJustCleared(self.poltergeist_notice_refused, draft_was, self.poltergeist_draft.outstanding)) {
        self.app.noticeRetryIn(notice_quiet_keyboard_ms + notice_retry_margin_ms);
    }

    // Setup our inspector event if we have an inspector.
    var insp_ev: ?inspectorpkg.KeyEvent = if (self.inspector != null) ev: {
        var copy = event;
        copy.utf8 = "";
        if (event.utf8.len > 0) copy.utf8 = try self.alloc.dupe(u8, event.utf8);
        break :ev .{ .event = copy };
    } else null;

    // When we're done processing, we always want to add the event to
    // the inspector.
    defer if (insp_ev) |ev| ev: {
        // We have to check for the inspector again because our keybinding
        // might close it.
        const insp = self.inspector orelse {
            ev.deinit(self.alloc);
            break :ev;
        };

        if (insp.recordKeyEvent(self.alloc, ev)) {
            self.queueRender() catch {};
        } else |err| {
            log.warn("error adding key event to inspector err={}", .{err});
        }
    };

    // Handle keybindings first. We need to handle this on all events
    // (press, repeat, release) because a press may perform a binding but
    // a release should not encode if we consumed the press.
    if (try self.maybeHandleBinding(
        event,
        if (insp_ev) |*ev| ev else null,
    )) |v| return v;
    // If we allow KAM and KAM is enabled then we do nothing.
    if (self.config.vt_kam_allowed) {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());
        if (self.io.terminal.modes.get(.disable_keyboard)) return .consumed;
    }

    // If this input event has text, then we hide the mouse if configured.
    // We only do this on pressed events to avoid hiding the mouse when we
    // change focus due to a keybinding (i.e. switching tabs).
    if (self.config.mouse_hide_while_typing and
        event.action == .press and
        !self.mouse.hidden and
        event.utf8.len > 0)
    {
        self.hideMouse();
    }

    // If our mouse modifiers change we may need to change our
    // link highlight state.
    if (!self.mouse.mods.equal(event.mods)) mouse_mods: {
        // Update our modifiers, this will update mouse mods too
        self.modsChanged(event.mods);

        // We only refresh links if
        // 1. mouse reporting is off
        // OR
        // 2. mouse reporting is on and we are not reporting shift to the terminal
        if (self.io.terminal.flags.mouse_event == .none or
            (self.mouse.mods.shift and !self.mouseShiftCapture(false)))
        {
            // Refresh our link state
            const pos = self.rt_surface.getCursorPos() catch break :mouse_mods;
            self.renderer_state.mutex.lockUncancelable(global.io());
            defer self.renderer_state.mutex.unlock(global.io());
            self.mouseRefreshLinks(
                pos,
                self.posToViewport(pos.x, pos.y),
                self.mouse.over_link,
            ) catch |err| {
                log.warn("failed to refresh links err={}", .{err});
                break :mouse_mods;
            };
        } else if (self.io.terminal.flags.mouse_event != .none and !self.mouse.mods.shift) {
            // If we have mouse reports on and we don't have shift pressed, we reset state
            _ = try self.rt_app.performAction(
                .{ .surface = self },
                .mouse_shape,
                self.io.terminal.mouse_shape,
            );
            _ = try self.rt_app.performAction(
                .{ .surface = self },
                .mouse_over_link,
                .{ .url = "" },
            );
            try self.queueRender();
        }
    }

    // Process the cursor state logic. This will update the cursor shape if
    // needed, depending on the key state.
    if ((SurfaceMouse{
        .physical_key = event.key,
        .mouse_event = self.io.terminal.flags.mouse_event,
        .mouse_shape = self.io.terminal.mouse_shape,
        .mods = self.mouse.mods,
        .over_link = self.mouse.over_link,
        .hidden = self.mouse.hidden,
    }).keyToMouseShape()) |shape| _ = try self.rt_app.performAction(
        .{ .surface = self },
        .mouse_shape,
        shape,
    );

    // We've processed a key event that produced some data so we want to
    // track the last pressed key.
    self.pressed_key = event: {
        // We need to unset the allocated fields that will become invalid
        var copy = event;
        copy.utf8 = "";

        // If we have a previous pressed key and we're releasing it
        // then we set it to invalid to prevent repeating the release event.
        if (event.action == .release) {
            // if we didn't have a previous event and this is a release
            // event then we just want to set it to null.
            const prev = self.pressed_key orelse break :event null;
            if (prev.key == copy.key) copy.key = .unidentified;
        }

        // If our key is invalid and we have no mods, then we're done!
        // This helps catch the state that we naturally released all keys.
        if (copy.key == .unidentified and copy.mods.empty()) break :event null;

        break :event copy;
    };

    // Encode and send our key. If we didn't encode anything, then we
    // return the effect as ignored.
    if (try self.encodeKey(
        event,
        if (insp_ev) |*ev| ev else null,
    )) |write_req| {
        // If our process is exited and we press a key that results in
        // an encoded value, we close the surface. We want to eventually
        // move this behavior to the apprt probably.
        if (self.child_exited) {
            write_req.deinit();
            self.close();
            return .closed;
        }

        self.queueIo(switch (write_req) {
            .small => |v| .{ .write_small = v },
            .stable => |v| .{ .write_stable = v },
            .alloc => |v| .{ .write_alloc = v },
        }, .unlocked);

        // **The one place in this function where a key becomes bytes for
        // the program.** Counted here rather than inferred anywhere else;
        // see the field.
        self.poltergeist_keys_written +%= 1;
    } else {
        // No valid request means that we didn't encode anything.
        return .ignored;
    }

    // If our event is any keypress that isn't a modifier and we generated
    // some data to send to the pty, then we move the viewport down to the
    // bottom. We also clear the selection for any key other then modifiers.
    if (!event.key.modifier()) {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());

        if (self.config.selection_clear_on_typing or
            event.key == .escape)
        {
            try self.setSelection(null);
        }

        if (viewportFollowsInput(self.config.scroll_to_bottom.keystroke, self.poltergeist_typing)) {
            self.io.terminal.scrollViewport(.bottom);
        }

        try self.queueRender();
    }

    return .consumed;
}

/// Maybe handles a binding for a given event and if so returns the effect.
/// Returns null if the event is not handled in any way and processing should
/// continue.
fn maybeHandleBinding(
    self: *Surface,
    event: input.KeyEvent,
    insp_ev: ?*inspectorpkg.KeyEvent,
) !?InputEffect {
    switch (event.action) {
        // Release events never trigger a binding but we need to check if
        // we consumed the press event so we don't encode the release.
        .release => {
            if (self.keyboard.last_trigger) |last| {
                if (last == event.bindingHash()) {
                    // We don't reset the last trigger on release because
                    // an apprt may send multiple release events for a single
                    // press event.
                    return .consumed;
                }
            }

            return null;
        },

        // Carry on processing.
        .press, .repeat => {},
    }

    // Find an entry in the keybind set that matches our event.
    const entry: input.Binding.Set.Entry = entry: {
        // Handle key sequences first.
        if (self.keyboard.sequence_set) |set| {
            // Get our entry from the set for the given event.
            if (set.getEvent(event)) |v| break :entry v;

            // No entry found. We need to encode everything up to this
            // point and send to the pty since we're in a sequence.

            // We ignore modifiers so that nested sequences such as
            // ctrl+a>ctrl+b>c work.
            if (event.key.modifier()) return null;

            // If we have a catch-all of ignore, then we special case our
            // invalid sequence handling to ignore it.
            if (self.catchAllIsIgnore()) {
                self.endKeySequence(.drop, .retain);
                return .ignored;
            }

            // Encode everything up to this point
            self.endKeySequence(.flush, .retain);

            return null;
        }

        // No currently active sequence, move on to tables. For tables,
        // we search inner-most table to outer-most. The table stack does
        // NOT include the root set.
        const table_items = self.keyboard.table_stack.items;
        if (table_items.len > 0) {
            for (0..table_items.len) |i| {
                const rev_i: usize = table_items.len - 1 - i;
                const table = table_items[rev_i];
                if (table.set.getEvent(event)) |v| {
                    // If this is a one-shot activation AND its the currently
                    // active table, then we deactivate it after this.
                    // Note: we may want to change the semantics here to
                    // remove this table no matter where it is in the stack,
                    // maybe.
                    if (table.once and i == 0) _ = try self.performBindingAction(
                        .deactivate_key_table,
                    );

                    break :entry v;
                }
            }
        }

        // No table, use our default set
        break :entry self.config.keybind.set.getEvent(event) orelse
            return null;
    };

    // Determine if this entry has an action or if its a leader key.
    const leaf: input.Binding.Set.GenericLeaf = switch (entry.value_ptr.*) {
        .leader => |set| {
            // Store this event so that we can drain and encode on invalid.
            // We don't need to cap this because it is naturally capped by
            // the config validation.
            if (try self.encodeKey(event, insp_ev)) |req| {
                self.keyboard.sequence_queued.append(self.alloc, req) catch |err| {
                    req.deinit();
                    return err;
                };
            }

            // Setup the next set we'll look at only after all fallible work.
            self.keyboard.sequence_set = set;

            // Start or continue our key sequence
            _ = self.rt_app.performAction(
                .{ .surface = self },
                .key_sequence,
                .{ .trigger = entry.key_ptr.* },
            ) catch |err| {
                log.warn(
                    "failed to notify app of key sequence err={}",
                    .{err},
                );
            };

            return .consumed;
        },

        inline .leaf, .leaf_chained => |leaf| leaf.generic(),
    };

    // consumed determines if the input is consumed or if we continue
    // encoding the key (if we have a key to encode).
    const consumed = consumed: {
        // If the consumed flag is explicitly set, then we are consumed.
        if (leaf.flags.consumed) break :consumed true;

        // If the global or all flag is set, we always consume.
        if (leaf.flags.global or leaf.flags.all) break :consumed true;

        break :consumed false;
    };

    // We have an action, so at this point we're handling SOMETHING so
    // we reset the last trigger to null. We only set this if we actually
    // perform an action (below)
    self.keyboard.last_trigger = null;

    // An action also always resets the sequence set.
    self.keyboard.sequence_set = null;

    // Setup our actions
    const actions = leaf.actionsSlice();

    // Attempt to perform the action
    log.debug("key event binding flags={} action={any}", .{
        leaf.flags,
        actions,
    });
    const performed = performed: {
        // If this is a global or all action, then we perform it on
        // the app and it applies to every surface.
        if (leaf.flags.global or leaf.flags.all) {
            self.app.performAllChainedAction(
                self.rt_app,
                actions,
            );

            // "All" actions are always performed since they are global.
            break :performed true;
        }

        // Perform each action. We are performed if ANY of the chained
        // actions perform.
        var performed: bool = false;
        for (actions) |action| {
            if (self.performBindingAction(action)) |v| {
                performed = performed or v;
            } else |err| {
                log.info(
                    "key binding action failed action={t} err={}",
                    .{ action, err },
                );
            }
        }

        break :performed performed;
    };

    if (performed) {
        // If we performed an action and it was a closing action,
        // our "self" pointer is not safe to use anymore so we need to
        // just exit immediately.
        for (actions) |action| if (closingAction(action)) {
            log.debug("key binding is a closing binding, halting key event processing", .{});
            return .closed;
        };

        // If our action was "ignore" then we return the special input
        // effect of "ignored".
        for (actions) |action| if (action == .ignore) {
            // If we're in a sequence, clear it.
            self.endKeySequence(.drop, .retain);

            return .ignored;
        };
    }

    // If we have the performable flag and the action was not performed,
    // then we act as though a binding didn't exist.
    if (leaf.flags.performable and !performed) {
        // If we're in a sequence, we treat this as if we pressed a key
        // that doesn't exist in the sequence. Reset our sequence and flush
        // any queued events.
        self.endKeySequence(.flush, .retain);

        return null;
    }

    // If we consume this event, then we are done. If we don't consume
    // it, we processed the action but we still want to process our
    // encodings, too.
    if (consumed) {
        // If we had queued events, we deinit them since we consumed
        self.endKeySequence(.drop, .retain);

        // Store our last trigger so we don't encode the release event
        self.keyboard.last_trigger = event.bindingHash();

        if (insp_ev) |ev| {
            ev.binding = self.alloc.dupe(
                input.Binding.Action,
                actions,
            ) catch |err| binding: {
                log.warn(
                    "error allocating binding action for inspector err={}",
                    .{err},
                );
                break :binding &.{};
            };
        }
        return .consumed;
    }

    // If we didn't perform OR we didn't consume, then we want to
    // encode any queued events for a sequence.
    self.endKeySequence(.flush, .retain);

    return null;
}

fn deactivateAllKeyTables(self: *Surface) !bool {
    switch (self.keyboard.table_stack.items.len) {
        // No key table active. This does nothing.
        0 => return false,

        // Clear the entire table stack.
        else => self.keyboard.table_stack.clearAndFree(self.alloc),
    }

    // Notify the UI.
    _ = self.rt_app.performAction(
        .{ .surface = self },
        .key_table,
        .deactivate_all,
    ) catch |err| {
        log.warn(
            "failed to notify app of key table err={}",
            .{err},
        );
    };

    return true;
}

/// This checks if the current keybinding sets have a catch_all binding
/// with `ignore`. This is used to determine some special input cases.
fn catchAllIsIgnore(self: *Surface) bool {
    // Get our catch all
    const entry: input.Binding.Set.Entry = entry: {
        const trigger: input.Binding.Trigger = .{ .key = .catch_all };

        const table_items = self.keyboard.table_stack.items;
        for (0..table_items.len) |i| {
            const rev_i: usize = table_items.len - 1 - i;
            const entry = table_items[rev_i].set.get(trigger) orelse continue;
            break :entry entry;
        }

        break :entry self.config.keybind.set.get(trigger) orelse
            return false;
    };

    // We have a catch-all entry, see if its an ignore
    return switch (entry.value_ptr.*) {
        .leader => false,
        .leaf => |leaf| leaf.action == .ignore,
        .leaf_chained => |leaf| chained: for (leaf.actions.items) |action| {
            if (action == .ignore) break :chained true;
        } else false,
    };
}

const KeySequenceQueued = enum { flush, drop };
const KeySequenceMemory = enum { retain, free };

/// End a key sequence. Safe to call if no key sequence is active.
///
/// Action and mem determine the behavior of the queued inputs up to this
/// point.
fn endKeySequence(
    self: *Surface,
    action: KeySequenceQueued,
    mem: KeySequenceMemory,
) void {
    // Notify apprt key sequence ended
    _ = self.rt_app.performAction(
        .{ .surface = self },
        .key_sequence,
        .end,
    ) catch |err| {
        log.warn(
            "failed to notify app of key sequence end err={}",
            .{err},
        );
    };

    // No matter what we clear our current sequence set. This restores
    // the set we look at to the root set.
    self.keyboard.sequence_set = null;

    // If we have no queued data, there is nothing else to do.
    if (self.keyboard.sequence_queued.items.len == 0) return;

    // Run the proper action first
    switch (action) {
        .flush => for (self.keyboard.sequence_queued.items) |write_req| {
            self.queueIo(switch (write_req) {
                .small => |v| .{ .write_small = v },
                .stable => |v| .{ .write_stable = v },
                .alloc => |v| .{ .write_alloc = v },
            }, .unlocked);
        },

        .drop => for (self.keyboard.sequence_queued.items) |req| req.deinit(),
    }

    // Memory handling of the sequence after the action
    switch (mem) {
        .free => self.keyboard.sequence_queued.clearAndFree(self.alloc),
        .retain => self.keyboard.sequence_queued.clearRetainingCapacity(),
    }
}

/// Encodes the key event into a write request. The write request will
/// always copy or allocate so the caller can safely free the event.
fn encodeKey(
    self: *Surface,
    event: input.KeyEvent,
    insp_ev: ?*inspectorpkg.KeyEvent,
) !?termio.Message.WriteReq {
    const write_req: termio.Message.WriteReq = req: {
        // Build our encoding options, which requires the lock.
        const encoding_opts = self.encodeKeyOpts();

        // Try to write the input into a small array. This fits almost
        // every scenario. Larger situations can happen due to long
        // pre-edits.
        var data: termio.Message.WriteReq.Small.Array = undefined;
        var writer: std.Io.Writer = .fixed(&data);
        if (input.key_encode.encode(
            &writer,
            event,
            encoding_opts,
        )) {
            const written = writer.buffered();

            // Special-case: we did nothing.
            if (written.len == 0) return null;

            break :req .{ .small = .{
                .data = data,
                .len = @intCast(written.len),
            } };
        } else |err| switch (err) {
            // Means we need to allocate
            error.WriteFailed => {},
        }

        // We need to allocate. We allocate double the UTF-8 length
        // or double the small array size, whichever is larger. That's
        // a heuristic that should work. The only scenario I know while
        // typing this where we don't have enough space is a long preedit,
        // and in that case the size we need is exactly the UTF-8 length,
        // so the double is being safe.
        var alloc_writer: std.Io.Writer.Allocating = try .initCapacity(
            self.alloc,
            @max(event.utf8.len * 2, data.len * 2),
        );
        defer alloc_writer.deinit();

        try input.key_encode.encode(
            &alloc_writer.writer,
            event,
            encoding_opts,
        );
        break :req .{ .alloc = .{
            .alloc = self.alloc,
            .data = try alloc_writer.toOwnedSlice(),
        } };
    };

    // Copy the encoded data into the inspector event if we have one.
    // We do this before the mailbox because the IO thread could
    // release the memory before we get a chance to copy it.
    if (insp_ev) |ev| pty: {
        const slice = write_req.slice();
        const copy = self.alloc.alloc(u8, slice.len) catch |err| {
            log.warn("error allocating pty data for inspector err={}", .{err});
            break :pty;
        };
        errdefer self.alloc.free(copy);
        @memcpy(copy, slice);
        ev.pty = copy;
    }

    return write_req;
}

fn encodeKeyOpts(self: *const Surface) input.key_encode.Options {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    const t = &self.io.terminal;

    var opts: input.key_encode.Options = .fromTerminal(t);
    if (comptime builtin.os.tag != .macos) return opts;

    opts.macos_option_as_alt = self.config.macos_option_as_alt orelse detect: {
        // If we don't have alt pressed, it doesn't matter what this
        // config is so we can just say "false" and break out and avoid
        // more expensive checks below.
        if (!self.mouse.mods.alt) break :detect .false;

        // Alt is pressed, we're on macOS. We break some encapsulation
        // here and assume libghostty for ease...
        break :detect self.rt_app.keyboardLayout().detectOptionAsAlt();
    };

    return opts;
}

/// Sends text as-is to the terminal without triggering any keyboard
/// protocol. This will treat the input text as if it was pasted
/// from the clipboard so the same logic will be applied. Namely,
/// if bracketed mode is on this will do a bracketed paste. Otherwise,
/// this will filter newlines to '\r'.
/// How long the keyboard must have been idle before Poltergeist will type
/// into a terminal. Long enough to cover a pause mid-sentence, short enough
/// that a supervisor is not left waiting on a terminal nobody is at.
const notice_quiet_keyboard_ms = 10 * std.time.ms_per_s;

/// Put Poltergeist's mark on this terminal's tab, in front of whatever the
/// program running here called itself.
///
/// **The mark travels in its own action and lives in its own field.** It
/// used to be spliced into the tab title override and sent as
/// `.set_tab_title`, which put it in a field that already had a writer:
/// the program in the terminal, setting its title through OSC 0/2. Two
/// writers, one field, last write wins -- so a program that renamed itself
/// wiped the mark off its own tab, and the mark, being a snapshot of the
/// title taken when the state last changed, could also pin a stale name.
/// No amount of retrying fixes that; the field had two owners. Now the
/// apprt keeps the mark per surface and composes it in front of the title
/// each time the title is rendered, the way the bell prefix already works,
/// so a rename recomposes rather than overwrites.
///
/// Two marks are composed here, not one. The shield is not a `TabMark`
/// value -- it is orthogonal to every one of them, the unmarked case
/// included -- so it is written as its own prefix in front. See
/// `Bus.shield_prefix` for why that beats doubling the enum. The
/// composition is done here rather than in each apprt so the glyphs and
/// the leading-shield rule have one home; see `apprt.action.PoltergeistMark`.
///
/// **Splits: one tab, one title, but no longer a race.** Four splits share
/// a tab, and each has its own mark. Nothing is overwritten now -- each
/// surface holds its own -- and the tab shows the focused split's mark,
/// which is a rule rather than whichever surface happened to update last.
/// The shield was never the thing at risk: `Bus.isShielded` is asked per
/// surface and the tool surface is refused per surface, so what a split
/// could lose was the confirmation, and `terminal_list` still answers per
/// surface.
pub fn updatePoltergeistTabMark(self: *Surface) void {
    // **With the wait fact** (task 2858), so a supervisor that is waiting on
    // its own alarm is not drawn as one that has gone silent. The fact is
    // the same one the snapshot and the reminder use; this call site is the
    // production one, and it must not be left on the old `tabMark`.
    const mark = self.app.poltergeist.tabMarkWithWait(
        self.id,
        self.app.poltergeistElapsedMs(),
        self.io.config.poltergeist_quiescence_ms,
        self.app.alarmWaitOf(self.id),
    );
    const shielded = self.app.poltergeist.isShielded(self.id);
    const role = self.app.poltergeist.roleOf(self.id);
    const held = if (self.app.poltergeist.get(self.id)) |e| e.held else false;
    const may_authorise = self.app.poltergeist.mayAuthorise(self.id);
    const worker_mentions = self.app.poltergeist.workerMentions(self.id);

    // A persona is the user's intent for the terminal, not a measurement of
    // what is running in it -- so it is kept whether or not an agent is
    // there, and this bit is what lets the apprt show "nothing is wearing
    // it yet" rather than "you never chose one". Those two are different
    // sentences to the user: the first fixes itself, the second sends them
    // to choose again.
    const persona: apprt.action.PoltergeistMark.Persona = persona: {
        const present = if (self.app.poltergeist_server) |*srv|
            srv.agentPresent(self.id)
        else
            false;

        // ⚠️ **Asked of the store, not left to a default.** This used to
        // fill in `present` and stop, so every terminal reported "no
        // persona" however many it had been given -- the tools really
        // changed and both platforms went on ticking "No Role". The fields
        // have no defaults now, so this cannot be half-written again.
        self.app.ensurePersonas();
        const state = self.app.personas.stateOf(self.id);

        const key = state.key orelse break :persona .{
            .key = null,
            .name = null,
            .deviated = false,
            .agent_present = present,
            .host_class = .unknown,
        };

        const pair = self.app.personas.cName(key);
        break :persona .{
            .key = if (pair) |p| p.key.ptr else null,
            .name = if (pair) |p| p.name.ptr else null,
            .deviated = state.deviated(self.app.personas.set),
            .agent_present = present,
            // Until `clientInfo.name` is read off the agent's `initialize`
            // and mapped, this is the honest answer. Reporting anything
            // else would be an inference dressed as a reading, and the one
            // it would be mistaken for -- `hot` -- is the one that makes
            // "not in effect yet" look like "already in effect".
            .host_class = .unknown,
        };
    };

    // Nothing has changed for this tab: leave it alone rather than
    // resending the same mark every time anything happens.
    //
    // ⚠️ **Compared as a whole rather than field by field, and that is the
    // fix as much as `held` itself is.** This was three `and`ed comparisons
    // and `held` was not one of them, so holding a terminal that nobody
    // watches changed nothing here and the action was never sent: the hold
    // was toggled, the log said so, and no apprt was ever told. A field added
    // to `PoltergeistTabState` from now on is compared because it is there,
    // which is the only version of this that cannot be forgotten again.
    const now: PoltergeistTabState = .{
        .mark = mark,
        .shielded = shielded,
        .role = role,
        .held = held,
        .may_authorise = may_authorise,
        .worker_mentions = worker_mentions,
        .persona = persona,
    };
    const was: PoltergeistTabState = .{
        .mark = self.poltergeist_tab_mark,
        .shielded = self.poltergeist_tab_shielded,
        .role = self.poltergeist_tab_role,
        .held = self.poltergeist_tab_held,
        .may_authorise = self.poltergeist_tab_may_authorise,
        .worker_mentions = self.poltergeist_tab_worker_mentions,
        .persona = self.poltergeist_persona,
    };

    // The pane half goes on its own action, and is compared on its own:
    // either half can change without the other.
    const pane: apprt.action.PoltergeistPane = .{
        .color = @enumFromInt(@intFromEnum(self.app.poltergeist.paneColor(self.id))),
        .workers = @enumFromInt(@intFromEnum(self.app.poltergeist.workersOf(self.id))),
        .flag = @enumFromInt(@intFromEnum(mark.flag())),
    };
    if (poltergeistPaneChanged(self.poltergeist_pane, pane)) {
        self.poltergeist_pane = pane;
        _ = self.rt_app.performAction(
            .{ .surface = self },
            .poltergeist_pane,
            pane,
        ) catch |err| {
            log.warn("poltergeist: could not mark the pane err={}", .{err});
        };
    }

    if (!poltergeistTabMarkChanged(was, now)) return;
    self.poltergeist_tab_mark = mark;
    self.poltergeist_tab_shielded = shielded;
    self.poltergeist_tab_role = role;
    self.poltergeist_tab_held = held;
    self.poltergeist_tab_may_authorise = may_authorise;
    self.poltergeist_tab_worker_mentions = worker_mentions;
    self.poltergeist_persona = persona;

    // Unmarked is an empty prefix, not an empty title. This no longer
    // touches the title at all, so a tab the user renamed keeps its name
    // whether Poltergeist has anything to say about it or not.
    var buf: [poltergeist_mark_prefix_max]u8 = undefined;
    const prefix = poltergeistMarkPrefix(&buf, shielded);

    _ = self.rt_app.performAction(
        .{ .surface = self },
        .poltergeist_mark,
        .{
            .prefix = prefix,
            .role = switch (role) {
                .none => .none,
                .supervisor => .supervisor,
                .watched => .watched,
            },
            .shielded = shielded,
            .held = held,
            .may_authorise = may_authorise,
            .worker_mentions = worker_mentions,
            // The field, not the local: the apprt is handed a pointer, and
            // a pointer to a local would dangle the moment this returns.
            .persona = &self.poltergeist_persona,
        },
    ) catch |err| {
        log.warn("poltergeist: could not mark the tab err={}", .{err});
    };
}

/// Everything an apprt is told about a tab's mark, as one value.
///
/// It exists so the "has anything changed" question is asked of the whole of
/// it rather than of a list somebody has to remember to extend.
const PoltergeistTabState = struct {
    mark: poltergeistpkg.Bus.TabMark,
    shielded: bool,
    role: poltergeistpkg.Bus.Role,
    held: bool,
    may_authorise: bool,
    worker_mentions: bool,

    /// ⚠️ **Compared by value, and the two string fields are pointers.**
    /// `std.meta.eql` on a slice or a many-pointer compares the address, so
    /// once these carry a key and a name, reloading `personas.json` will
    /// move them and this will read as a change even though the text is the
    /// same. That direction is harmless -- one redundant mark -- and the
    /// other direction cannot happen, because two personas never share a
    /// buffer. When the key starts being filled in, copying it into a fixed
    /// array here is the version with nothing to remember.
    persona: apprt.action.PoltergeistMark.Persona,
};

/// Is the new state different from the last one the apprt was sent?
///
/// **`std.meta.eql`, not a hand-written comparison**, and the difference is
/// the whole reason this is a named function with a test under it. The
/// hand-written version compared three of the four fields; the fourth was
/// `held`, and the symptom was that the hold row in every apprt's menu could
/// never tick, because the action carrying the answer was never sent at all.
fn poltergeistTabMarkChanged(was: PoltergeistTabState, now: PoltergeistTabState) bool {
    return !std.meta.eql(was, now);
}

test "a hold is a change even when nothing else moved" {
    const testing = std.testing;
    const base: PoltergeistTabState = .{
        .mark = .none,
        .shielded = false,
        .role = .none,
        .held = false,
        .may_authorise = false,
        .worker_mentions = false,
        .persona = .none,
    };

    // **The defect, as one assertion.** A terminal nobody watches has no mark
    // whether it is held or not -- `Bus.tabMark` returns `.none` for
    // `role == .none` -- so this is the whole of what tells the apprt the
    // hold happened. Before this was a struct comparison the answer was
    // `false`, `updatePoltergeistTabMark` returned early, and no
    // `poltergeist_mark` action was ever performed.
    var held = base;
    held.held = true;
    try testing.expect(poltergeistTabMarkChanged(base, held));
    try testing.expect(poltergeistTabMarkChanged(held, base));

    // The three that always worked, so a fix here cannot quietly cost one.
    var m = base;
    m.mark = .on_duty;
    try testing.expect(poltergeistTabMarkChanged(base, m));
    var sh = base;
    sh.shielded = true;
    try testing.expect(poltergeistTabMarkChanged(base, sh));
    var r = base;
    r.role = .watched;
    try testing.expect(poltergeistTabMarkChanged(base, r));

    // And the reason the guard exists at all: identical state is not a
    // change, or every sampler tick would resend the same mark.
    try testing.expect(!poltergeistTabMarkChanged(base, base));
    try testing.expect(!poltergeistTabMarkChanged(held, held));
}

/// Is the pane half of the mark different from what the apprt was last
/// sent? Never sent is always a change: a host told nothing could not tell
/// "none" from "not said" (task 1699).
fn poltergeistPaneChanged(was: ?apprt.action.PoltergeistPane, now: apprt.action.PoltergeistPane) bool {
    const last = was orelse return true;
    return !std.meta.eql(last, now);
}

test "the pane half of the mark is sent first, and again only on a change (#1699)" {
    const testing = std.testing;
    const base: apprt.action.PoltergeistPane = .{ .color = .none, .workers = .allowed, .flag = .none };
    try testing.expect(poltergeistPaneChanged(null, base));
    try testing.expect(!poltergeistPaneChanged(base, base));
    var c = base;
    c.color = .orange;
    try testing.expect(poltergeistPaneChanged(base, c));
    var w = base;
    w.workers = .refused;
    try testing.expect(poltergeistPaneChanged(base, w));
    var f = base;
    f.flag = .lowered;
    try testing.expect(poltergeistPaneChanged(base, f));
}

/// Enough room for the widest prefix, plus the sentinel. Checked by a test
/// rather than guessed, so a new glyph that does not fit fails there
/// instead of truncating a tab.
const poltergeist_mark_prefix_max = 32;

/// What the tab shows in front of the title: the shield, or nothing.
///
/// **Only the shield, since task 1699.** The marks of `Bus.TabMark` (● ○
/// 💤 ◉ ◎ ⚑ ⚐) used to follow it. A tab now carries a dot for every pane
/// given a colour, and a black or white disc beside a row of coloured ones
/// reads as one more of them; and the supervisor's flag was there twice,
/// once in front of the title and once among the dots. The flag goes to
/// the host on `poltergeist_pane` and is drawn among the dots, once; what
/// a watched terminal is doing is the status glyph at the tab's right end
/// and the glyph in its pane's title, as it already was.
fn poltergeistMarkPrefix(
    buf: *[poltergeist_mark_prefix_max]u8,
    shielded: bool,
) [:0]const u8 {
    return std.fmt.bufPrintZ(buf, "{s}", .{
        if (shielded) poltergeistpkg.Bus.shield_prefix else "",
    }) catch unreachable;
}

test "poltergeist mark prefix is the shield and nothing else" {
    const testing = std.testing;
    var buf: [poltergeist_mark_prefix_max]u8 = undefined;

    // Nothing to say is an empty prefix, not a space.
    try testing.expectEqualStrings("", poltergeistMarkPrefix(&buf, false));
    try testing.expectEqualStrings(
        poltergeistpkg.Bus.shield_prefix,
        poltergeistMarkPrefix(&buf, true),
    );
}

/// The marks only the user puts on a terminal from a binding (task 1699).
const PoltergeistUserMark = enum { shielded, color, workers };

/// Put one of the user's marks on this terminal, registering it first if
/// the bus has never heard of it -- the terminal these are most often put
/// on is one nobody watches, which has no entry, for the reason written on
/// `poltergeist_toggle_shielded`.
fn poltergeistUserMark(
    self: *Surface,
    comptime which: PoltergeistUserMark,
    value: switch (which) {
        .shielded => bool,
        .color => poltergeistpkg.Bus.PaneColor,
        .workers => poltergeistpkg.Bus.Workers,
    },
) !void {
    const bus = &self.app.poltergeist;
    const set = struct {
        fn set(b: *poltergeistpkg.Bus, id: poltergeistpkg.Bus.Id, v: @TypeOf(value)) poltergeistpkg.Bus.SetHeldError!void {
            // `.user`: this is a binding, and the bus refuses these from
            // anybody else.
            return switch (which) {
                .shielded => b.setShielded(id, v, .user),
                .color => b.setPaneColor(id, v, .user),
                .workers => b.setWorkers(id, v, .user),
            };
        }
    }.set;
    set(bus, self.id, value) catch |err| switch (err) {
        error.UnknownTerminal => {
            try bus.register(self.id);
            try set(bus, self.id, value);
        },
        error.NotPermitted => unreachable,
    };
}

test "the binding's pane colours are the bus's, name for name" {
    // The handler converts by name; a colour missing on either side would
    // be `null` there and crash, so the two lists are held equal here.
    const B = input.Binding.Action.PaneColor;
    const P = poltergeistpkg.Bus.PaneColor;
    try std.testing.expectEqual(std.enums.values(B).len, std.enums.values(P).len);
    inline for (comptime std.enums.values(B)) |c| {
        try std.testing.expect(P.parse(@tagName(c)) != null);
    }
}

/// Type a Poltergeist notice into this terminal as if the user had typed it.
///
/// Two steps, and they have to be two: the text goes through the same paste
/// path as user input, but under bracketed paste a newline inside pasted
/// text does not submit -- that is exactly why an agent CLI can accept
/// multi-line pastes. So the newline is sent afterwards as its own key
/// event, which is what a real return keypress looks like.
/// True when the line was typed and its return reached the program.
pub fn typePoltergeistNotice(self: *Surface, text: []const u8) !bool {
    return self.typePoltergeistNoticeMode(text, .ordinary);
}

/// A resource-stop completion is tied to its source worker's lifetime.
/// It is attempted once, never placed in owed_tells or retried later.
pub fn typePoltergeistNoticeOnce(self: *Surface, text: []const u8) !bool {
    return self.typePoltergeistNoticeMode(text, .once);
}

const NoticeDelivery = enum { ordinary, handover, once };

fn typePoltergeistNoticeMode(self: *Surface, text: []const u8, mode: NoticeDelivery) !bool {
    // Whatever becomes of this one, it is no longer the refusal that was
    // waiting; a new refusal below says so again.
    if (mode != .once) self.poltergeist_notice_refused = false;

    // **Asked again at the moment of typing** (#1533). Whoever queued this
    // chose to type it because an agent was connected then (`noticeFor`,
    // `deliverPoltergeistNotices`), and the mailbox is a hop later: an agent that
    // exited in between leaves a bare shell, which would run the line. So
    // the same question, here, and the same safe answer -- printed for the
    // person. `Server.agentPresent` takes its own lock, so asking from the
    // app thread is what the queuing side already does. Not counted as
    // delivered, the same as a notice that was printed from the start.
    //
    // Logged either way (#1534): which answer this got, at which moment, is
    // the one thing a notice landing in a shell cannot be read back from.
    const agent_here = self.app.agentPresent(self.id);
    log.info("poltergeist: notice at typing id={x} agent_present={} -> {s} text=\"{s}\"", .{
        self.id,
        agent_here,
        if (agent_here) "typing" else "printed instead",
        text[0..@min(text.len, 60)],
    });
    if (!agent_here) {
        try self.showPoltergeistAlert(text);
        return false;
    }

    // A refused notice is not an error worth propagating: the sampler will
    // say the same thing again on its repeat interval.
    self.typePoltergeistText(text, true) catch |err| switch (err) {
        // The person is at this terminal. What was in the notice about a
        // worker stopped on a question is offered again as soon as
        // anything drives a delivery, rather than an interval later
        // (`Bus.deliveryRefused`); the rest comes round as it always has.
        error.UserPresent,
        error.Composing,
        error.DraftInLine,
        error.ApprovalOnScreen,
        => {
            // A one-shot stop notice has no retry state at all. And only
            // the actual box hand-over can refuse its link receipt, not a
            // separately typed standing line or chat notification.
            if (mode == .once) return false;
            if (mode == .handover) self.app.poltergeist.deliveryRefused(self.id, self.app.chat.peers());
            // The same for a group's "N new messages": not typed, so not told.
            self.app.chat.noticeRefused(self.id);

            // **And something has to come back for it.** "Offered again as
            // soon as anything drives a delivery" was true and not enough:
            // deliveries are driven by reports from watched terminals, and
            // with the worker sitting on its prompt the next one is its
            // quiet report a minute on. Measured on the Windows machine
            // (2026-10-13): a key in the supervisor's terminal two seconds
            // after the worker asked, and the notice arrived seventy
            // seconds late. So the refusal sets its own wake -- for when
            // the keyboard has been quiet long enough, or, with a draft in
            // the line, for after the key that clears it (`keyCallback`).
            self.poltergeist_notice_refused = true;
            const since_key_ms: ?i64 = if (self.last_key_time) |last|
                last.durationTo(.now(global.io(), .boot)).toMilliseconds()
            else
                null;
            if (noticeRetryDelayMs(err, since_key_ms)) |ms| self.app.noticeRetryIn(ms);
            return false;
        },
        error.ChildExited,
        error.UnsafeText,
        // Said in the log where it happened; the line is marked as a draft,
        // so nothing more is typed onto it.
        error.NotSubmitted,
        => {
            log.info("poltergeist: notice id={x} not typed err={t}", .{ self.id, err });
            return false;
        },
        else => return err,
    };
    log.info("poltergeist: notice id={x} typed and submitted", .{self.id});
    // Something reached this terminal: a supervisor's quiet starts again
    // (task 2148, `App.considerSupervisorClocks`).
    self.app.noteHeard(self.id);
    return true;
}

/// A printed line starts at the left edge; with the cursor anywhere else it
/// is given a line break first.
fn alertNeedsOwnLine(cursor_x: usize) bool {
    return cursor_x != 0;
}

test "notice delivery: a printed alert starts on a line of its own" {
    const testing = std.testing;
    try testing.expect(!alertNeedsOwnLine(0));
    // After a prompt, or after what the person has typed at one.
    try testing.expect(alertNeedsOwnLine(2));
    try testing.expect(alertNeedsOwnLine(119));
}

/// A little past the moment the guard would let a notice through, so the
/// retry does not arrive a millisecond early and get refused again.
const notice_retry_margin_ms = 250;

/// When to try a refused notice again, in milliseconds from now; null when
/// no amount of waiting helps.
///
/// `UserPresent` clears by itself: `notice_quiet_keyboard_ms` after the last
/// key. `DraftInLine` does not -- it clears when a return, or one of the
/// chords that abandon a line, reaches the terminal -- so there is nothing
/// to set a clock for; `draftJustCleared` is what brings that one back.
fn noticeRetryDelayMs(err: anyerror, since_key_ms: ?i64) ?u64 {
    return switch (err) {
        error.UserPresent => {
            const since: u64 = if (since_key_ms) |ms| @intCast(@max(0, ms)) else 0;
            return (notice_quiet_keyboard_ms -| since) + notice_retry_margin_ms;
        },
        // A composition has no moment it is known to end by (task 1590):
        // asked again a quiet window on, and again after that, until it is
        // committed or cancelled or the five-minute guard lets it go.
        error.Composing => notice_quiet_keyboard_ms + notice_retry_margin_ms,
        // A permission box goes when somebody answers it, at no moment known
        // in advance (task 1682): asked again a quiet window on, like a
        // composition, until it has.
        error.ApprovalOnScreen => notice_quiet_keyboard_ms + notice_retry_margin_ms,
        else => null,
    };
}

/// Whether a key has just emptied a line that a refused notice was waiting
/// on. The key itself counts as somebody at the keyboard, so the notice
/// still waits out the quiet time after it.
fn draftJustCleared(notice_refused: bool, was_outstanding: bool, is_outstanding: bool) bool {
    return notice_refused and was_outstanding and !is_outstanding;
}

test "notice delivery: a refused notice sets its own time to come back, and a draft waits for the key that clears it" {
    const testing = std.testing;
    // A key two seconds ago: eight more, and a little.
    try testing.expectEqual(@as(?u64, 8_000 + notice_retry_margin_ms), noticeRetryDelayMs(error.UserPresent, 2_000));
    // Never a negative wait, and never one that has already passed.
    try testing.expectEqual(@as(?u64, notice_retry_margin_ms), noticeRetryDelayMs(error.UserPresent, 60_000));
    try testing.expectEqual(@as(?u64, notice_quiet_keyboard_ms + notice_retry_margin_ms), noticeRetryDelayMs(error.UserPresent, null));
    try testing.expectEqual(@as(?u64, notice_quiet_keyboard_ms + notice_retry_margin_ms), noticeRetryDelayMs(error.Composing, 60_000));
    // A draft does not clear by waiting.
    try testing.expectEqual(@as(?u64, null), noticeRetryDelayMs(error.DraftInLine, 2_000));
    try testing.expectEqual(@as(?u64, null), noticeRetryDelayMs(error.ChildExited, 2_000));

    // The return that submits the line is what brings it back...
    try testing.expect(draftJustCleared(true, true, false));
    // ...not a key typed into the draft, not a key at an empty line, and
    // not when no notice was waiting.
    try testing.expect(!draftJustCleared(true, true, true));
    try testing.expect(!draftJustCleared(true, false, false));
    try testing.expect(!draftJustCleared(false, true, false));
}

/// Put a line on the screen for the person to read.
///
/// **Printed, not typed.** `typePoltergeistNotice` sends text down the pty
/// as if the user had typed it, which addresses whatever is running in the
/// terminal; this writes into the screen, so it is the person who sees it
/// and nothing is handed to the agent as input. The one thing this carries
/// is that Polter could not give the agent its tools, and an agent with no
/// tools is the wrong party to tell.
///
/// Written under the renderer lock, on the app thread, the same as every
/// other message that touches terminal state from here.
fn showPoltergeistAlert(self: *Surface, text: []const u8) !void {
    if (text.len == 0) return;

    // `printString` decodes UTF-8 and errors on anything else. The text is
    // ours and is ASCII, but it is not worth taking down a terminal over
    // being wrong about that one day.
    if (!std.unicode.utf8ValidateSlice(text)) {
        log.warn("poltergeist: refusing to print an alert that is not UTF-8", .{});
        return;
    }

    {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());

        // **On a line of its own.** It used to start wherever the cursor
        // was, which at a prompt is after whatever the person has typed:
        // `echo half-a-line[polter] 0x… awaiting approval …`, read on
        // the Windows machine (2026-10-13) as a notice typed into a draft.
        // It was not typed -- nothing here reaches the program's input --
        // but glued to the line it could not be told apart from text that
        // was.
        if (alertNeedsOwnLine(self.io.terminal.screens.active.cursor.x)) {
            try self.io.terminal.printString("\n");
        }

        // The trailing newline is a carriage return too, so whatever the
        // shell prints next starts at column zero rather than after this.
        try self.io.terminal.printString(text);
        try self.io.terminal.printString("\n");
    }

    try self.queueRender();
}

/// Change how long this terminal must be still before it is reported.
/// Start or stop sampling this terminal's screen.
///
/// The bus entry and the sampler are two separate facts, and both have to
/// be set: a terminal marked watched that nothing samples reports nothing
/// and looks broken rather than unwatched.
pub fn setPoltergeistWatching(self: *Surface, watching: bool) void {
    // `.unlocked`: this runs on the app thread from an agent request, which
    // holds no terminal lock.
    self.queueIo(.{ .poltergeist_watch = .{ .want = watching, .monitor_epoch = self.poltergeist_monitor_epoch.load(.acquire) } }, .unlocked);
}

pub fn resetPoltergeistMonitoring(self: *Surface, epoch: u64) void {
    self.poltergeist_monitor_epoch.store(epoch, .release);
}

pub fn setPoltergeistThreshold(self: *Surface, ms: u64) void {
    // Kept here as well as sent to the IO thread, because the control room
    // judges "still" on the app thread and has to use the same figure.
    self.poltergeist_threshold_ms = ms;
    // `.unlocked`: this runs on the app thread from an agent request, which
    // holds no terminal lock. Claiming otherwise would have queueIo skip
    // taking it.
    self.queueIo(.{ .poltergeist_threshold = ms }, .unlocked);
}

/// Type text into this terminal as if the user had, optionally pressing
/// return afterwards.
pub const TypeError = error{
    /// The terminal's child process has exited.
    ChildExited,

    /// A key reached this terminal within the last ten seconds.
    ///
    /// **Says a key arrived and nothing more** -- not who sent it, not that
    /// anybody is there. It clears on its own.
    UserPresent,

    /// Characters have been typed here that were neither submitted nor
    /// abandoned, however long ago.
    ///
    /// ⚠️ **Kept separate from `UserPresent` on purpose.** The two used to
    /// be one error, and the caller's next move is not the same: that one
    /// clears itself within ten seconds, and this one clears only when a
    /// return or a ctrl+u reaches that terminal. Told only "somebody is
    /// there", a supervisor waits for a thing that will not happen.
    DraftInLine,

    /// The text held something that would run on arrival whatever the
    /// target is doing -- an end-of-paste sequence, which is how a paste
    /// is escaped from.
    UnsafeText,

    /// The text has line breaks in it and this terminal has not asked for
    /// bracketed paste, so there is no way to hand it over as text rather
    /// than as commands.
    UnbracketedMultiline,

    /// The text was typed and the return that submits it did not become
    /// bytes for the program. The line is left marked as a draft.
    NotSubmitted,
};

/// Whether a key event is evidence that a person is at this terminal.
///
/// **A press is. A release is not**, and that is the whole of task 573.
///
/// The rule used to be "any key event at all, releases included", on the
/// argument that a key held down during a pause in typing still means
/// somebody is here. That argument is sound and it is also redundant: the
/// press that began the hold stamped the same clock, and the window is ten
/// seconds, so a release can only ever re-stamp what a press already did --
/// **except in the one case where no press was ever seen.**
///
/// That case is the defect. `focusCallback` manufactures a release for the
/// held key and for every held modifier the moment a window loses focus, so
/// *switching away from a terminal marked it occupied for the next ten
/// seconds* -- the terminal the person had just left, and the one
/// Poltergeist most wants to deliver into. A user holding cmd to change
/// windows silenced every terminal they touched on the way past. "Somebody
/// is watching this terminal" had quietly become "this terminal had focus a
/// moment ago", which is close to the opposite.
///
/// **A modifier on its own is not either**, and that is the other half.
/// `cmd+tab` presses cmd *at the terminal being left*, so switching away
/// from a terminal marked it occupied for ten seconds -- and pressing cmd to
/// switch away is the clearest evidence available that the person is
/// **going**. Shift, ctrl and alt on their own are the same shape: a
/// modifier alone puts nothing into the line, which is what "someone is
/// typing here" is supposed to mean.
///
/// The modifier set is `input.Key.modifier()`, computed off the key enum
/// rather than listed here. A second list would be a second thing to keep
/// in step, and the day it drifts nothing says so.
/// ⚠️ **`caps_lock` is not in that set** (upstream's definition), so caps
/// lock on its own still counts as somebody typing. Narrow and known,
/// rather than a second list invented here to fix it.
///
/// ⚠️ **This does not make the name true.** A key press is still not a
/// person: it says a key arrived at this surface, nothing about who sent it
/// or whether they are still there. `poltergeistMayType` and the wording in
/// `rpc.zig` both say so, and they have to keep saying so.
/// The text of the row the cursor is on, or null when it cannot be read.
/// Takes the renderer lock, so never from under it.
fn cursorRowText(self: *Surface, alloc: Allocator) ?[:0]const u8 {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    const screen = self.io.terminal.screens.active;
    const y = screen.cursor.y;
    const tl = screen.pages.pin(.{ .active = .{ .x = 0, .y = y } }) orelse return null;
    const br = screen.pages.pin(.{ .active = .{ .x = screen.pages.cols - 1, .y = y } }) orelse return null;
    return screen.selectionString(alloc, .{ .sel = .init(tl, br, false), .trim = true }) catch null;
}

/// Whether a key hands a line to the program: a return, pressed, with no
/// modifier that would make it a binding instead (⌘↩ is full screen).
/// Shift is let through -- it is still a return to the line.
pub fn submitsLine(event: input.KeyEvent) bool {
    if (event.action != .press or event.key != .enter) return false;
    return !(event.mods.ctrl or event.mods.alt or event.mods.super);
}

test "1668: a return submits a line; a release or a bound return does not" {
    const testing = std.testing;
    try testing.expect(submitsLine(.{ .key = .enter }));
    try testing.expect(submitsLine(.{ .key = .enter, .mods = .{ .shift = true } }));
    try testing.expect(!submitsLine(.{ .key = .enter, .action = .release }));
    try testing.expect(!submitsLine(.{ .key = .enter, .mods = .{ .super = true } }));
    try testing.expect(!submitsLine(.{ .key = .key_a }));
}

pub fn keyIsPresence(event: input.KeyEvent) bool {
    // A release carries no evidence a press did not already carry -- except
    // the manufactured ones, which are the defect above.
    if (event.action == .release) return false;

    // Nothing was put into the line, so nobody is typing here.
    if (event.key.modifier()) return false;

    return true;
}

test "a terminal that only lost focus has nobody typing in it" {
    const testing = std.testing;

    // **Constructed, not measured**: a `Surface` cannot be built in a test,
    // so what is built here is the exact shape `focusCallback` hands to
    // `keyCallback` when a window loses focus while a key is down -- the
    // held key released, then both sides of every held modifier, named the
    // way that code names them (`keyname ++ "_" ++ side`, with `super`
    // spelled `meta` and `ctrl` spelled `control`).
    const on_focus_loss = [_]input.KeyEvent{
        .{ .action = .release, .key = .key_a, .mods = .{ .super = true } },
        .{ .action = .release, .key = .meta_left },
        .{ .action = .release, .key = .meta_right },
        .{ .action = .release, .key = .shift_left },
        .{ .action = .release, .key = .control_left },
    };
    for (on_focus_loss) |ev| {
        try testing.expect(!keyIsPresence(ev));
    }

    // The positive control, without which the assertions above would hold
    // for a predicate that simply always said no -- which is the other way
    // to break this: a terminal nobody is ever judged to be at is one
    // Poltergeist will type into while somebody is mid-sentence.
    try testing.expect(keyIsPresence(.{ .action = .press, .key = .key_a, .utf8 = "a" }));
    try testing.expect(keyIsPresence(.{ .action = .repeat, .key = .key_a, .utf8 = "a" }));

    // A key that puts no text in the line is still input: it sends bytes to
    // the program, and somebody pressed it.
    try testing.expect(keyIsPresence(.{ .action = .press, .key = .arrow_up }));
}

test "holding cmd to switch away is not somebody typing here" {
    const testing = std.testing;

    // `cmd+tab` presses cmd **at the terminal being left**. Every modifier
    // on its own, both sides, both directions -- the press is what the old
    // rule counted and it is the one that matters, because the release is
    // already excluded by the test above.
    const leaving = [_]input.Key{
        .meta_left,    .meta_right,
        .shift_left,   .shift_right,
        .control_left, .control_right,
        .alt_left,     .alt_right,
    };
    for (leaving) |key| {
        try testing.expect(!keyIsPresence(.{ .action = .press, .key = key }));
        try testing.expect(!keyIsPresence(.{ .action = .release, .key = key }));
    }

    // The positive control: the same chord's *other* key is typing. Without
    // this, a predicate that refused everything would pass the loop above,
    // and Poltergeist would type into a terminal somebody is mid-sentence
    // in.
    try testing.expect(keyIsPresence(.{
        .action = .press,
        .key = .tab,
        .mods = .{ .super = true },
    }));
}

/// This terminal's tab was closed and the terminal kept (the host can
/// still undo the close). Two things are said, and they are different
/// sentences about the same moment (task 2682):
///
///   * a supervisor the control room was **starting** here is not going
///     to be one, said now rather than when the terminal is finally
///     destroyed (`Chat.startTerminalClosed`);
///   * this terminal is **in no window or tab** from now on, so a
///     supervisor already established here stops being the group's.
///
/// The second is `poltergeistHoused`'s sentence with its answer given, and
/// the host says it here because closing a tab is one of the events that
/// answer changes on. The two others are a pane closing inside a tab and a
/// closed tab coming back, which the same host reports through the same
/// door (`BaseTerminalController.surfaceTreeDidChange`).
pub fn poltergeistTabClosed(self: *Surface) void {
    self.poltergeistHoused(false);
    _ = self.app.chat.startTerminalClosed(self.id);
}

/// Tell the core whether this terminal is in a window or tab that can show
/// it (task 2682). The host is the only side that can see a window, so the
/// question is its to answer and this is the answer.
///
/// **The events that change it are three, and the host names them one at a
/// time**: a tab closed (kept for the undo), a pane closed inside a tab
/// (same), and either of those undone. Listing them here is on purpose --
/// an answer that is only ever set, never cleared, would leave a restored
/// terminal out of its own group for good.
pub fn poltergeistHoused(self: *Surface, housed: bool) void {
    self.app.poltergeistHoused(self.id, housed);
}

/// Whether Poltergeist may put characters into this terminal's input line
/// right now, as the one answer both callers get.
///
/// **Extracted so that the two doors cannot drift.** `typePoltergeistText`
/// asks it about text; `App.poltergeistPerformAction` asks it about a paste,
/// which is the same act arriving under a different verb. Two copies of this
/// question would be two answers to it, and the second one would be the one
/// nobody remembered to update.
///
/// The refusals are `error.UserPresent` in both cases, and what that
/// actually measured is spelled out at `key_arrived` in `rpc.zig` -- the
/// message is a fact about a surface, not a claim about a person.
pub fn poltergeistMayType(self: *Surface) !void {
    return self.mayTypeAs(.agent);
}

/// Who is asking to put characters into the line (`rpc.Typist`, where the
/// three are argued).
pub const Typist = poltergeistpkg.rpc.Typist;

/// The judgement, without a `Surface` (one cannot be built in a test).
/// A person is refused only for what is really in the way: the child gone,
/// or half a line in front of them that the text would be typed into the
/// middle of. The keyboard clock is for agents.
fn mayType(who: Typist, child_exited: bool, since_key_ms: ?i64, composing: bool, draft_outstanding: bool, approval_box: bool) !void {
    // Why each refusal exists (moved here from the one function that used
    // to hold them all):
    // Never interrupt someone who is currently using this terminal. A
    // notice landing mid-sentence would both corrupt what they were writing
    // and submit it. Skipping costs nothing: the sampler says the same
    // thing again on its repeat interval.
    //
    // This asks "has the user touched the keyboard recently", not "is the
    // input line empty". An agent CLI draws its own prompt, so the cursor
    // sits past column zero even when nothing has been typed -- testing the
    // cursor would mean never delivering anything. It also avoids reading
    // terminal state from this thread without the renderer lock.
    //
    // **What it measures is narrower than what it is named after**, and
    // the gap has been read the wrong way round: a key event reached this
    // surface recently, which is not the same as a person sitting at it.
    // Modifiers on their own count, so do releases, and so does the burst
    // of synthetic releases `focusCallback` sends when a window loses
    // focus -- so a user holding cmd to switch away marks the terminal
    // they just left. Nothing here knows who, and nothing here reads the
    // input line. Whoever acts on the refusal has to be told the
    // measurement, not a conclusion about a person; see the wording in
    // `rpc.zig`.
    //
    // The clock must be the one `keyCallback` stamps with.
    // **And the half the clock above cannot see**, which is the half the
    // user reported: text typed and not yet submitted, however long ago.
    // Eleven seconds of thinking mid-sentence is enough to get past the
    // clock, and the sentence is still there.
    //
    // Refused with the same error on purpose. It is the same fact from the
    // caller's side -- nothing was typed, nothing was said, try again -- and
    // two errors for one outcome would have the two senders written twice.
    // What it measured is spelled out where the message is, in `rpc.zig`.
    // ⚠️ **A different error from the one above, and that is the point.**
    // They were one error for as long as they have both existed, on the
    // argument that the caller's next move is the same either way -- try
    // again. It is not. The clock above clears on its own within ten
    // seconds; this one clears when somebody presses return or ctrl+u at
    // that terminal, and **the terminal cannot press it for itself**. A
    // supervisor told only "UserPresent" waits for a thing that is not
    // going to happen, which is the state task 572 was filed about: the
    // sentence said "try again shortly" and no amount of shortly helped.
    if (child_exited) return error.ChildExited;
    if (who != .person) {
        // A permission box its CLI's hooks do not report, on the screen
        // (task 1682, `App.approvalOnScreen`): a return typed now answers
        // it with whatever option is highlighted -- measured, a set_watch
        // notice approved a shell command in Antigravity that way. Nothing
        // is typed while it is up; it clears when somebody answers it.
        // The person asking from elsewhere is held to it too: they cannot
        // see that box from where they clicked (task 1738).
        if (approval_box) return error.ApprovalOnScreen;
        // An input method composing here (task 1590): the half-made word is
        // in the candidate box, not the line, so neither the clock (it can
        // be long past) nor the draft (nothing has reached the line) sees
        // it -- and text typed now lands in the middle of it. The same
        // judgement a move is refused by (`presenceForMove`), five-minute
        // guard included, so the two cannot disagree about who is here.
        if (composing) return error.Composing;
    }
    // The keyboard clock is for agents alone. The person asking from the
    // control room is not held back by keys that are, most likely, their
    // own (task 1738: "close idle workers" refused as `UserPresent`).
    if (who == .agent) {
        if (since_key_ms) |ms| if (ms < notice_quiet_keyboard_ms) return error.UserPresent;
    }
    if (draft_outstanding) return error.DraftInLine;
}

test "1738: the person asking from elsewhere is not held back by the keyboard clock, and is by everything else" {
    const testing = std.testing;
    // A key a moment ago: an agent waits, the person asking does not.
    try testing.expectError(error.UserPresent, mayType(.agent, false, 2000, false, false, false));
    try mayType(.person_elsewhere, false, 2000, false, false, false);
    // Half a line in front of the supervisor: nothing is typed into it.
    try testing.expectError(error.DraftInLine, mayType(.person_elsewhere, false, 2000, false, true, false));
    // A permission box the return would answer, a word being composed, a
    // child gone: refused as an agent is.
    try testing.expectError(error.ApprovalOnScreen, mayType(.person_elsewhere, false, null, false, false, true));
    try testing.expectError(error.Composing, mayType(.person_elsewhere, false, null, true, false, false));
    try testing.expectError(error.ChildExited, mayType(.person_elsewhere, true, null, false, false, false));
}

test "1682: an agent's text is refused while a permission box it would answer is on the screen" {
    const testing = std.testing;
    // Long past the key clock, nothing in the line: the box is what stops it.
    try testing.expectError(error.ApprovalOnScreen, mayType(.agent, false, 60_000, false, false, true));
    try testing.expectError(error.ApprovalOnScreen, mayType(.agent, false, null, false, false, true));
    // A person's own launch is theirs to type.
    try mayType(.person, false, null, false, false, true);
    // A child that has gone is still said first.
    try testing.expectError(error.ChildExited, mayType(.agent, true, null, false, false, true));
    try testing.expectEqual(@as(?u64, notice_quiet_keyboard_ms + notice_retry_margin_ms), noticeRetryDelayMs(error.ApprovalOnScreen, 60_000));
}

test "a role picked from the menu is not refused for the keys that opened the tab (#1202)" {
    const testing = std.testing;
    try testing.expectError(error.UserPresent, mayType(.agent, false, 2000, false, false, false));
    try mayType(.person, false, 2000, false, false, false);
    try mayType(.person, false, null, false, false, false);
    try testing.expectError(error.DraftInLine, mayType(.person, false, null, false, true, false));
    try testing.expectError(error.DraftInLine, mayType(.agent, false, null, false, true, false));
    try testing.expectError(error.ChildExited, mayType(.person, true, null, false, false, false));
    try mayType(.agent, false, notice_quiet_keyboard_ms, false, false, false);
    try mayType(.agent, false, null, false, false, false);
}

test "presence: an agent's text is refused while an input method is composing, however long ago the last key (task 1590)" {
    const testing = std.testing;
    // Long past the key clock, nothing in the line: composing is what stops it.
    try testing.expectError(error.Composing, mayType(.agent, false, 42_000, true, false, false));
    try testing.expectError(error.Composing, mayType(.agent, false, null, true, false, false));
    // A person's own text is theirs to type into their own composition.
    try mayType(.person, false, null, true, false, false);
    // The same judgement a move uses, five-minute guard and all: a
    // composition open that long with no change no longer counts.
    try testing.expect(composingNow(composition_stale_ms - 1));
    try testing.expect(!composingNow(composition_stale_ms));
    try testing.expect(!composingNow(null));
}

/// Whether a key reached this surface within the quiet window -- the
/// `UserPresent` clock alone, without the draft and the child, for a call
/// that moves or resizes a terminal rather than typing into it (task 1571).
/// Whether somebody is at this terminal, for a call that moves or resizes
/// it rather than typing into it (task 1571, 1578): a key within the quiet
/// window, or an input method composing here. See `presence`.
pub fn presenceForMove(self: *const Surface) Presence {
    const now: std.Io.Timestamp = .now(global.io(), .boot);
    const since_key: ?i64 = if (self.last_key_time) |t| t.durationTo(now).toMilliseconds() else null;
    const since_composition: ?i64 = if (self.composition_updated) |t| t.durationTo(now).toMilliseconds() else null;
    const answer = presence(since_key, since_composition);
    if (answer.stale_composition) log.info(
        "polter: a composition has been open in this terminal for over {d}s with no update; " ++
            "it is no longer counted as somebody being here (the input method's host may not " ++
            "have cleared it) -- only the key clock is",
        .{composition_stale_ms / std.time.ms_per_s},
    );
    return answer.present;
}

/// What a preedit update says about who is here, written into the two
/// clocks (task 1578). A function of its own so a test can hold it: a
/// `Surface` cannot be built in one, and the stamping is the half of 1578
/// the host never sees.
fn notePreedit(
    last_key: *?std.Io.Timestamp,
    composition: *?std.Io.Timestamp,
    preedit: ?[]const u8,
    now: std.Io.Timestamp,
) void {
    const composing = if (preedit) |t| t.len > 0 else false;
    if (composing) {
        last_key.* = now;
        composition.* = now;
    } else {
        composition.* = null;
    }
}

test "presence: a composition starting or changing stamps the clock, and ending it closes it" {
    const testing = std.testing;
    var last_key: ?std.Io.Timestamp = null;
    var composition: ?std.Io.Timestamp = null;
    const t1: std.Io.Timestamp = .{ .nanoseconds = 1_000 };
    const t2: std.Io.Timestamp = .{ .nanoseconds = 2_000 };

    notePreedit(&last_key, &composition, "ni", t1);
    try testing.expectEqual(t1, last_key.?);
    try testing.expectEqual(t1, composition.?);

    notePreedit(&last_key, &composition, "nih", t2);
    try testing.expectEqual(t2, last_key.?);
    try testing.expectEqual(t2, composition.?);

    // Ended: the composition is closed and the clock is left where the last
    // update put it -- a host clearing a preedit is not a person.
    notePreedit(&last_key, &composition, null, .{ .nanoseconds = 9_000 });
    try testing.expectEqual(t2, last_key.?);
    try testing.expect(composition == null);
    notePreedit(&last_key, &composition, "", .{ .nanoseconds = 9_000 });
    try testing.expectEqual(t2, last_key.?);
}

/// Whether an input method is composing here now, by the judgement a move
/// uses (`presence`): an open composition, until the five-minute guard. For
/// text and keys an agent sends (task 1590).
pub fn polterComposing(self: *const Surface) bool {
    const now: std.Io.Timestamp = .now(global.io(), .boot);
    const since_composition: ?i64 = if (self.composition_updated) |t| t.durationTo(now).toMilliseconds() else null;
    if (presence(null, since_composition).stale_composition) log.info(
        "polter: a composition has been open in this terminal for over {d}s with no update; " ++
            "it is no longer counted as somebody being here",
        .{composition_stale_ms / std.time.ms_per_s},
    );
    return composingNow(since_composition);
}

/// `polterComposing`, without a `Surface`. The key clock does not enter into it:
/// it is the composition alone, by `presence`'s rule and guard.
fn composingNow(since_composition_ms: ?i64) bool {
    return presence(null, since_composition_ms).present == .composing;
}

/// Who is at a terminal, as a move sees it.
pub const Presence = enum {
    absent,
    /// A key reached it within `notice_quiet_keyboard_ms`.
    keyed,
    /// An input method is composing there.
    composing,
};

/// How long an open composition with no update still counts as somebody
/// being here (task 1578). **A guard, not a model of thinking time**: a host
/// that never clears a preedit would otherwise make its pane immovable for
/// good, and past this the key clock alone decides.
pub const composition_stale_ms = 5 * std.time.ms_per_min;

/// The judgement, without a `Surface`. `since_key_ms` is how long ago a key
/// (or a composition update) reached the terminal; `since_composition_ms`
/// how long ago the open composition last changed, null when none is open.
fn presence(since_key_ms: ?i64, since_composition_ms: ?i64) struct { present: Presence, stale_composition: bool } {
    var stale = false;
    if (since_composition_ms) |c| {
        if (c < composition_stale_ms) return .{ .present = .composing, .stale_composition = false };
        stale = true;
    }
    if (since_key_ms) |k| if (k < notice_quiet_keyboard_ms) return .{ .present = .keyed, .stale_composition = stale };
    return .{ .present = .absent, .stale_composition = stale };
}

test "presence: an open composition is somebody here, for five minutes and no longer" {
    const testing = std.testing;
    // Composing, long past the key clock: still here.
    try testing.expectEqual(Presence.composing, presence(60_000, 60_000).present);
    // Just under the guard.
    try testing.expectEqual(Presence.composing, presence(null, composition_stale_ms - 1).present);
    // Past the guard: the key clock alone, and the guard says it fired.
    const stale = presence(60_000, composition_stale_ms);
    try testing.expectEqual(Presence.absent, stale.present);
    try testing.expect(stale.stale_composition);
    // A recent key still counts when the composition has gone stale.
    try testing.expectEqual(Presence.keyed, presence(2_000, composition_stale_ms + 1).present);
    // No composition: the key clock, as before.
    try testing.expectEqual(Presence.keyed, presence(2_000, null).present);
    try testing.expectEqual(Presence.absent, presence(notice_quiet_keyboard_ms, null).present);
    try testing.expectEqual(Presence.absent, presence(null, null).present);
}

pub fn mayTypeAs(self: *Surface, who: Typist) !void {
    // The judgement is `mayType`'s, so that what the test pins is what runs;
    // this only measures the clock and says why in the log. The three
    // refusals below are the reasons it can give, and the comments are
    // where each is argued.
    const since_key_ms: ?i64 = if (self.last_key_time) |last|
        last.durationTo(.now(global.io(), .boot)).toMilliseconds()
    else
        null;
    // A question the CLI asks before it starts, on the screen (task 1746):
    // whatever the agent there says, nothing an agent asked for goes in --
    // a return would answer it, and that answer is the person's.
    if (who != .person and self.app.startupQuestionUp(self.id)) {
        log.info("poltergeist: text refused, a question the CLI asks before it starts is on this terminal's screen", .{});
        return error.StartupQuestionOnScreen;
    }
    const approval_box = who != .person and self.app.approvalOnScreen(self.id);
    mayType(who, self.child_exited, since_key_ms, self.polterComposing(), self.draftFor(who), approval_box) catch |err| {
        switch (err) {
            error.ApprovalOnScreen => log.info("poltergeist: text deferred, a permission box is on this terminal's screen", .{}),
            error.ChildExited => log.info("poltergeist: text dropped, the child process has exited", .{}),
            error.Composing => log.info("polter: text deferred, an input method is composing in this terminal", .{}),
            error.UserPresent => log.info(
                "poltergeist: notice deferred, a key reached this surface in the last {d}ms",
                .{notice_quiet_keyboard_ms},
            ),
            error.DraftInLine => log.warn(
                "poltergeist: text deferred, this terminal has unsubmitted text in its input line (asked by {s})",
                .{@tagName(who)},
            ),
        }
        return err;
    };
}

/// How long to wait between the text of a `terminal_send` and the return
/// that submits it, in milliseconds.
///
/// **A range, drawn fresh each time, not a constant.** The number is not
/// tuned to any threshold we measured -- we never measured one, and the one
/// that matters lives in somebody else's program and moves between versions.
/// It is here to type at a human pace rather than a machine's, and a spread
/// is part of that.
///
/// Windows starts higher because the receiving program's own guard is
/// explicitly platform-gated: the CLI this was measured on set
/// `pasteWorkaround` on `win32` and then refused to submit for 500ms after a
/// paste (that plugin is gone, task 2207; the measurement and the window it
/// describes are not). The floor sits above that window on purpose.
pub const submit_delay_ms: struct { min: u64, max: u64 } = if (builtin.os.tag == .windows)
    .{ .min = 600, .max = 1000 }
else
    .{ .min = 200, .max = 1000 };

fn submitDelayMs() u64 {
    // Same source the surface id is drawn from, a few hundred lines up.
    const rng_impl: std.Random.IoSource = .{ .io = global.io() };
    const rng = rng_impl.interface();
    return rng.intRangeAtMost(
        u64,
        submit_delay_ms.min,
        submit_delay_ms.max,
    );
}

pub fn typePoltergeistText(self: *Surface, text: []const u8, submit: bool) !void {
    return self.typePoltergeistTextAs(text, submit, .agent);
}

pub fn typePoltergeistTextAs(self: *Surface, text: []const u8, submit: bool, who: Typist) !void {
    const plan = sendPlan(text, submit);
    if (!plan.type_text and !plan.press_return) return;

    // **The end of a bracketed paste, refused whatever the target is
    // doing.** It is how a paste is escaped from: the receiving program
    // sees the frame close and reads everything after it as typing. Ghostty
    // treats it as unsafe even when bracketed paste is off, for the reason
    // `input.paste.isSafe` gives -- text carrying one at all says something
    // odd about whoever produced it.
    if (std.mem.indexOf(u8, text, "\x1b[201~") != null) {
        log.warn("poltergeist: refusing text carrying an end-of-paste sequence", .{});
        return error.UnsafeText;
    }

    // **Line breaks used to be refused outright, and that was too much.**
    //
    // The reason given was sound as far as it went: a target with bracketed
    // paste off runs every line on arrival, and `submit = false` promised
    // it would not. What it never did was ask whether this target has
    // bracketed paste off. Ghostty is that terminal's emulator, so it is
    // not a guess -- the child writes `CSI ? 2004 h` and
    // `StreamHandler.setMode` records it.
    //
    // The cost of not asking was not a stiff tool, it was a broken design.
    // `supervising.md` tells a supervisor to `terminal_send` each worker
    // its own instruction "with the acceptance test in it", and no
    // acceptance test fits on one line. So every supervisor that tried hit
    // a refusal it could not read -- see the error mapping in `rpc.zig`,
    // which used to collapse three causes into one sentence -- and one of
    // them concluded that long messages were rejected and went back to
    // posting orders in the group for everybody to read. The guard cost
    // every worker its context.
    //
    // Bracketed paste is exactly the mechanism that makes this safe, and
    // Ghostty already says so in `completeClipboardPaste`: bracketed pastes
    // "are by definition safe since they're framed". An agent CLI turns it
    // on, because framing is how it takes multi-line input at all; a bare
    // shell may not, and there the refusal stands.
    const multiline = std.mem.indexOfAny(u8, text, "\r\n") != null;

    const encode_opts: input.paste.Options = opts: {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());
        break :opts .fromTerminal(&self.io.terminal);
    };

    if (multiline and !encode_opts.bracketed) {
        log.warn("poltergeist: refusing multi-line text, bracketed paste is off", .{});
        return error.UnbracketedMultiline;
    }

    // **One question, asked in one place.** The child having gone, somebody
    // being at the keyboard, and a half-written line in front of them are
    // three refusals with one meaning for the caller -- and `terminal_action`
    // has to give the same answer for a paste, which is the same act under
    // another verb. `poltergeistMayType` is where all of it is argued.
    //
    // Note where this sits: after the checks on the *text* above, which are
    // about what was asked for, and before any of it is sent.
    try self.mayTypeAs(who);

    // **From here to the end of this function, Poltergeist is the one
    // typing** (task 2233). The text is a paste and the return is a key,
    // and both of them used to move the viewport: see `poltergeist_typing`.
    // Restored on the way out so a later key -- the person's -- gets the
    // ordinary rule, and so an error return cannot leave it set.
    const typing = self.poltergeist_typing;
    defer self.poltergeist_typing = typing;
    self.poltergeist_typing = true;

    // **Both branches send the text framed when the target has bracketed
    // paste on -- the single-line one too.** `textCallback` is
    // `completeClipboardPaste`, which encodes with the terminal's own modes,
    // so a single line to a target with 2004 set arrives as
    // `ESC[200~ ... ESC[201~` like any paste. Measured 2026-09-27 (issue #11,
    // task 847) with a byte probe that sets 2004: three single-line sends all
    // arrived framed, and the return came in a read of its own 234-762ms
    // later. (This used to say only the multi-line case goes framed, which
    // read as "a single line is sent bare"; it is not, wherever 2004 is on.)
    //
    // What differs is the route: single-line text goes through
    // `textCallback` as it always has, and is sent bare where 2004 is off;
    // multi-line text is only ever sent with 2004 on (refused above
    // otherwise) and is encoded here directly. Reading the mode is not what
    // makes the multi-line case safe, sending the frame is.
    if (!plan.type_text) {
        // Only the return (task 2016): `text: ""` with `submit` presses it,
        // as the tool says submit does. It used to return at the top on an
        // empty text and press nothing, so the one way a supervisor could
        // read the description -- "press return afterwards" -- did nothing
        // and said it had.
    } else if (!multiline) {
        try self.textCallback(text);
    } else {
        var data_duped: ?[]u8 = null;
        const vecs = input.paste.encode(text, encode_opts) catch |err| switch (err) {
            error.MutableRequired => vecs: {
                const buf: []u8 = try self.alloc.dupe(u8, text);
                errdefer self.alloc.free(buf);
                data_duped = buf;
                break :vecs input.paste.encode(buf, encode_opts);
            },
        };
        defer if (data_duped) |v| self.alloc.free(v);

        for (vecs) |vec| if (vec.len > 0) {
            self.queueIo(try termio.Message.writeReq(self.alloc, vec), .unlocked);
        };
    }

    // **Text left in the line is unsubmitted text, whoever typed it.**
    // This path does not go through `keyCallback` -- it pastes -- so
    // nothing above has noticed. Without this, a `terminal_send` with
    // `submit = false` would leave a line sitting there and the next notice
    // would land inside it, which is the reported defect with Poltergeist
    // rather than the user holding the pen.
    if (!submit) {
        self.poltergeist_draft.left();
        return;
    }

    // **A gap between the text and the return that submits it.**
    //
    // The return has always been its own `keyCallback` (below), and its
    // bytes have always been their own write -- what was missing was the
    // pause between them. The receiving program decides whether a return
    // submits the line or belongs to a paste by **when** it arrived: the CLI
    // this was measured on refused to submit for 500ms after a paste, in as
    // many words, in its own `InputPrompt.tsx` (task 2207 removed that
    // plugin; what it taught about the gap between text and return stays). The whole argument, including the four root causes
    // this was mistaken for first, is in
    // `dev-docs/windows/terminal-send-not-submitted.md`.
    //
    // ⚠️ **It goes in the mailbox, not in a sleep here.** This runs on the
    // app thread; sleeping would freeze the window. The IO thread holds its
    // drain instead, so the gap costs this terminal's queued writes and
    // nothing else. See `write_delay` in `termio/message.zig`.
    //
    // ⚠️ **And it goes in before the `keyCallback` below, not after** -- the
    // return's write is queued by that call, so a delay queued afterwards
    // would land on the wrong side of it.
    if (plan.gap) self.queueIo(.{ .write_delay = submitDelayMs() }, .unlocked);

    // `keyCallback` stamps `last_key_time`, and this key is ours, not the
    // user's. Leaving the stamp would have Poltergeist mistake its own
    // typing for somebody being at the keyboard. **The draft is not
    // restored with it**: this return submits the line, so the line really
    // is empty afterwards -- see the field.
    //
    // ⚠️ **The gap above does not reach this.** `keyCallback` is still
    // called here, synchronously, and the stamp is restored when this
    // function returns -- only the *write* waits, out on the IO thread. Had
    // the return been moved into a callback instead, this `defer` would have
    // run long before it, and Poltergeist would have read its own typing as
    // a person at the keyboard and refused the next `terminal_send` with
    // `UserPresent`. That is the trap this shape avoids.

    const stamp = self.last_key_time;
    defer self.last_key_time = stamp;

    // **The text and its return are one thing to whoever asked, and only
    // the counter says whether the second half happened.** `keyCallback`
    // answers "consumed" for a return a keybinding took as readily as for
    // one that became bytes, and it clears the draft flag on the way past
    // either way -- so a return that never reached the program used to
    // leave a line of text sitting there, reported as sent, with the flag
    // saying the line was empty. The next notice was then typed onto the
    // end of it.
    const written_before = self.poltergeist_keys_written;
    const effect = try self.keyCallback(.{
        .action = .press,
        .key = .enter,
        .utf8 = "\r",
    });
    if (!returnWasWritten(effect, written_before, self.poltergeist_keys_written)) {
        if (effect != .closed) self.poltergeist_draft.left();
        log.warn(
            "poltergeist: text was typed but its return did not reach the program (effect={s}); " ++
                "the line is left as an unsubmitted draft",
            .{@tagName(effect)},
        );
        return error.NotSubmitted;
    }
}

/// What a `terminal_send` does with `text` and `submit` (task 2016): type
/// the text, press return after it, and wait between the two -- the gap is
/// for a paste the program has to finish reading, so with nothing pasted
/// there is none.
const SendPlan = struct { type_text: bool, press_return: bool, gap: bool };

fn sendPlan(text: []const u8, submit: bool) SendPlan {
    const typed = text.len > 0;
    return .{ .type_text = typed, .press_return = submit, .gap = typed and submit };
}

test "2016: an empty text with submit presses return alone; with neither, nothing" {
    const testing = std.testing;
    const only_return = sendPlan("", true);
    try testing.expect(!only_return.type_text);
    try testing.expect(only_return.press_return);
    try testing.expect(!only_return.gap);
    const nothing = sendPlan("", false);
    try testing.expect(!nothing.type_text and !nothing.press_return);
    const line = sendPlan("继续", true);
    try testing.expect(line.type_text and line.press_return and line.gap);
    const draft = sendPlan("继续", false);
    try testing.expect(draft.type_text and !draft.press_return and !draft.gap);
}

/// Whether the return after a typed line became bytes for the program:
/// `keyCallback` consumed it *and* the count of keys encoded moved. Consumed
/// with the count standing still is a keybinding having taken it.
fn returnWasWritten(effect: InputEffect, written_before: u64, written_after: u64) bool {
    return effect == .consumed and written_after != written_before;
}

/// Whether the viewport follows input into the program.
///
/// **Both arguments are needed and neither is enough.** Input made into this
/// terminal scrolls the viewport to the bottom -- `scroll-to-bottom =
/// keystroke` for a key, and unconditionally for a paste, because a paste
/// goes into the live line. `typing` is whether Poltergeist is the one
/// making it, and a key Poltergeist typed is not the user pressing one: the
/// config option says "when the user presses a key", and a notice arriving
/// at somebody reading history must not move them (task 2233).
///
/// Separated from the callers so that what the tests pin is what runs: a
/// `Surface` cannot be built in a test, so a rule left inline in
/// `keyCallback` would be a rule nothing could hold.
fn viewportFollowsInput(wants: bool, typing: bool) bool {
    return wants and !typing;
}

/// Whether an action an agent asked for with `terminal_action` is one where
/// What `poltergeist_typing` must be while an action an agent asked for with
/// `terminal_action` runs: the flag as it stood, or true if this action is
/// Poltergeist putting characters into the terminal.
///
/// **This is the whole of the third entry point, and it is here rather than
/// in `App` because a rule left in the tool handler would be one nothing
/// could hold** -- an `App` and a `Surface` cannot be built in a test. The
/// handler reads the flag, asks this, and writes the answer back, so what the
/// test pins and what runs are the same expression, and the one step it
/// cannot pin is the assignment itself.
///
/// `current` rather than a plain overwrite: a `terminal_action` that is not
/// typing must leave the flag as it found it, because a nested entry point
/// may have set it for a longer stretch. A person's own key never reaches
/// here at all -- that is the point of doing it in the tool handler -- so
/// their `text:` / `csi:` / `cursor_key` still scroll.
pub fn typingDuringAgentAction(current: bool, action: input.Binding.Action) bool {
    return current or agentActionTypesIntoTheLine(action);
}

/// Whether this action is one where somebody's characters go into a terminal,
/// and so where the viewport follows them to the bottom unless they are
/// Poltergeist's rather than a person's (task 2233).
///
/// **The actions that scroll, which is not the same list as the actions that
/// answer the typing guard.** `App.poltergeistPerformAction` lists the ones
/// that need `poltergeistMayType` and leaves `cursor_key` out of it, rightly:
/// a cursor key moves around inside the line rather than adding to it, so
/// there is nothing there for the guard to protect. Here it is in, because
/// the question is what the action *does* to the viewport, and a cursor key
/// scrolls for the same reason the rest of them do. The two lists are written
/// out separately rather than one derived from the other, so that the
/// difference between them stays visible; a rename or an addition lands in
/// whichever of them it belongs in, or in neither.
///
/// The four places in this file that scroll are `performBindingAction`'s
/// three (`csi`/`esc`, `text`, `cursor_key`) and the paste completion's one,
/// which is where `paste_from_*` and a `write_*_file` in its `paste` form
/// end up. Every prong below is one of those or a way into one of them;
/// nothing that scrolls is missing, and nothing here fails to.
fn agentActionTypesIntoTheLine(action: input.Binding.Action) bool {
    return switch (action) {
        // Characters into this terminal's input, written straight through.
        .text,
        .csi,
        .esc,
        => true,

        // **The entry the guard's list does not have.** A key that goes into
        // the line rather than beside it.
        .cursor_key => true,

        // Read from a clipboard first, and then the same as the three above:
        // `completeClipboardPaste` scrolls.
        .paste_from_clipboard,
        .paste_from_selection,
        => true,

        // Writing the screen out reaches the line only in its `paste` form,
        // which pastes the path in -- the same act as `text`, so it counts
        // for the same reason. The other two forms write a file and open one,
        // and `writeScreenFile` never touches the viewport.
        .write_screen_file, .write_scrollback_file, .write_selection_file => |v| v.action == .paste,

        // Everything else is a terminal doing something to itself or to the
        // window: a split, a tab, a zoom, a title. None of it is somebody
        // typing, and the two scroll actions are in there deliberately --
        // moving the viewport is what the terminal was asked to do, not
        // evidence that a person is at the keyboard.
        else => false,
    };
}

test "2233: an agent's action does not move the viewport, the person's key does" {
    const testing = std.testing;

    // **The whole chain an agent's `terminal_action text:` goes down, in the
    // same four steps the tool handler takes**: read the flag as it stands,
    // ask `typingDuringAgentAction` what this action makes it, write it back,
    // and let the scroll rule ask `viewportFollowsInput`. It ends on "the
    // viewport stays where it is". The one step this cannot hold is the write
    // itself -- that line is in `App`, and an `App` and a `Surface` cannot be
    // built in a test -- so what is pinned here is every part of the rule,
    // and the wiring of that one assignment is the part a real session has to
    // show.
    var flag = false;
    flag = typingDuringAgentAction(flag, .{ .text = "hello" });
    try testing.expect(flag);
    try testing.expect(!viewportFollowsInput(true, flag));

    // The same four steps for a key that is not typing, one line later: the
    // flag stays as it was, and the same scroll rule now scrolls -- which is
    // what the person's own key must keep doing.
    flag = false;
    flag = typingDuringAgentAction(flag, .new_tab);
    try testing.expect(!flag);
    try testing.expect(viewportFollowsInput(true, flag));

    // And a call nested inside a longer stretch of Poltergeist typing does
    // not clear it.
    try testing.expect(typingDuringAgentAction(true, .new_tab));

    // Each door on its own, so a prong that stops matching is named.
    try testing.expect(agentActionTypesIntoTheLine(.{ .text = "hello" }));

    // Every door an agent has into this terminal's input, one at a time.
    // `.cursor_key` is the one that is easy to leave out: it adds nothing to
    // the line, so it is the one entry the guard's list next door does not
    // have, and the only reason it is here is what it does to the viewport.
    try testing.expect(agentActionTypesIntoTheLine(.{ .csi = "0m" }));
    try testing.expect(agentActionTypesIntoTheLine(.{ .esc = "x" }));
    try testing.expect(agentActionTypesIntoTheLine(.{ .cursor_key = .{
        .normal = "\x1b[A",
        .application = "\x1bOA",
    } }));
    try testing.expect(agentActionTypesIntoTheLine(.paste_from_clipboard));
    try testing.expect(agentActionTypesIntoTheLine(.paste_from_selection));

    // Writing the screen out is in it only when it pastes the path in.
    try testing.expect(agentActionTypesIntoTheLine(.{ .write_screen_file = .{
        .action = .paste,
        .emit = .plain,
    } }));
    try testing.expect(!agentActionTypesIntoTheLine(.{ .write_screen_file = .{
        .action = .copy,
        .emit = .plain,
    } }));

    // Everything else an agent may ask for is not somebody typing, and is
    // where getting this list wrong would do harm rather than good: a split,
    // a tab, a zoom. The two scroll actions are in there deliberately --
    // moving the viewport is what the terminal was asked to do, not evidence
    // that a person is at the keyboard.
    try testing.expect(!agentActionTypesIntoTheLine(.{ .new_split = .right }));
    try testing.expect(!agentActionTypesIntoTheLine(.new_tab));
    try testing.expect(!agentActionTypesIntoTheLine(.toggle_split_zoom));
    try testing.expect(!agentActionTypesIntoTheLine(.scroll_to_bottom));
    try testing.expect(!agentActionTypesIntoTheLine(.{ .scroll_to_row = 42 }));
}

/// What row to hand to `PageList.scroll` for a row a host sent.
///
/// **Why this is not in PageList.** A row past the end of the list means the
/// bottom there, and that is upstream's rule for upstream's callers (the
/// libghostty-vt embedding API among them), so it is left alone. What is
/// Polter's own is the host path: a host computing a row from a scroll
/// position (`SurfaceScrollView.handleLiveScroll`, `vadjValueChanged`) can
/// compute one past the end while output grows the document under an
/// in-flight scroll, and answering that with the bottom yanks a reader who
/// was scrolling history to the far end of a list they did not ask about
/// (task 2233).
///
/// `requested > last` is what separates that drift from an explicit jump:
/// a drifting row grows, so the answer is the last row of history -- one
/// above the live area, the closest thing to what was asked for that exists.
/// A row that did not grow past the previous one is handed over unchanged and
/// gets PageList's own answer, which is also what happens when there is no
/// history to pin. Both the numbers and the previous request are needed:
/// the row alone cannot say which of the two happened.
///
/// `last` is where the previous request *landed*, not the number it asked
/// for, and that is what keeps an overshooting drag that is pulled back from
/// being answered with the bottom: asks 250 -> lands on 170, asks 220 -> the
/// row moved but is still past the end, and 170 again. Comparing against the
/// asked-for 250 instead would read the same request as going backwards, pass
/// it through, and drop the person who was dragging *away* from the bottom
/// onto it.
///
/// A free function because a `Surface` cannot be built in a test, so a rule
/// left inline in the action handler would be a rule nothing could hold.
fn scrollRowFromHost(requested: usize, last: ?usize, bar: terminal.Scrollbar) usize {
    // The scrollbar's own numbers, which are the row space the hosts read
    // and write, and the ones that special-case a terminal with no
    // scrollback (where `total == len` and there is nothing to pin).
    const active_top = bar.total -| bar.len;

    // Nothing above the live area: no history row exists to pin, so the
    // row goes over as it came and PageList answers the only thing there is.
    if (active_top == 0) return requested;

    // Inside the list, or exactly the live area's own first row: the row
    // means what it says, and PageList's answer is the right one either way.
    if (requested <= active_top) return requested;

    // Past the end. `last` is where the previous request actually landed, so
    // a stream that stays past the end -- each one a little further, as the
    // document grows -- keeps meeting this test, and a request that went
    // *backwards* while still past the end did not get there by drifting.
    // The first request of a stream has nothing to have moved past, and a
    // host only computes a row past the end while its document is growing,
    // so it is the drift as well.
    const moved_on = if (last) |l| requested > l else true;
    if (moved_on) return active_top - 1;

    return requested;
}

test "2233: a host row past the end of the list pins the last history row, not the bottom" {
    const testing = std.testing;

    // The 100x30 terminal with 171 history rows from task 2233's readings:
    // total 201, viewport 30, so the live area's first row is 171 and the
    // last row of history is 170.
    const bar: terminal.Scrollbar = .{ .total = 201, .offset = 111, .len = 30 };

    // A row inside history is handed over exactly as it came.
    try testing.expectEqual(@as(usize, 111), scrollRowFromHost(111, 90, bar));

    // The live area's own first row is the bottom, and stays the bottom.
    try testing.expectEqual(@as(usize, 171), scrollRowFromHost(171, 170, bar));

    // ⚠️ The cell that was wrong. Past the end: upstream drops the reader at
    // the bottom, and 170 is the last row of history instead.
    try testing.expectEqual(@as(usize, 170), scrollRowFromHost(172, 171, bar));

    // **The stream keeps the same answer.** The drift arrives as a run of
    // these, each computed against a document that grew again, and where the
    // previous one landed is `170` -- so every later one meets the same test
    // and lands in the same place. An answer that alternated would put the
    // viewport on the bottom every other event.
    try testing.expectEqual(@as(usize, 170), scrollRowFromHost(201, 170, bar));
    try testing.expectEqual(@as(usize, 170), scrollRowFromHost(5201, 170, bar));
    try testing.expectEqual(@as(usize, 170), scrollRowFromHost(5201, 170, bar));
    try testing.expectEqual(@as(usize, 170), scrollRowFromHost(5000, 170, bar));

    // The first request of a stream has no previous one, and a host only
    // computes a row past the end while its document is growing.
    try testing.expectEqual(@as(usize, 170), scrollRowFromHost(172, null, bar));

    // **Dragging back is still past the end, and still stays put.** An
    // overshooting drag pulled back a little asks for 220 after the previous
    // one landed on 170: the row moved, but not off the end, and handing 220
    // over would get the bottom -- which is what somebody dragging *away*
    // from the bottom must not be given.
    try testing.expectEqual(@as(usize, 170), scrollRowFromHost(220, 170, bar));

    // And back into the list is an ordinary request again, both because the
    // row means what it says and because the previous request is no longer
    // involved once the row is inside.
    try testing.expectEqual(@as(usize, 120), scrollRowFromHost(120, 170, bar));

    // Giving up the place at the bottom is how a person says they want the
    // bottom: a row at the live area's first row is handed over, and it goes
    // back to following the live area from there down.
    try testing.expectEqual(@as(usize, 171), scrollRowFromHost(171, 120, bar));

    // No scrollback at all: there is no history row to pin.
    const empty: terminal.Scrollbar = .{ .total = 30, .offset = 0, .len = 30 };
    try testing.expectEqual(@as(usize, 9999), scrollRowFromHost(9999, 1, empty));
}

test "2233: input Poltergeist types does not move the viewport, the person's does" {
    const testing = std.testing;

    // The person, with the option on: the viewport follows, as it always has.
    try testing.expect(viewportFollowsInput(true, false));

    // Poltergeist, with the option on: it does not. This is the whole of
    // task 2233's first half -- a notice, an instruction, a mention or a
    // launch line arriving at a terminal whose owner had scrolled up.
    try testing.expect(!viewportFollowsInput(true, true));

    // The person with the option off: nothing to say, and Poltergeist with
    // it off is the same answer by the same test.
    try testing.expect(!viewportFollowsInput(false, false));
    try testing.expect(!viewportFollowsInput(false, true));
}

test "notice delivery: a typed line counts as sent only when its return became bytes" {
    const testing = std.testing;
    try testing.expect(returnWasWritten(.consumed, 4, 5));
    // A keybinding took the return: consumed, and nothing was written.
    try testing.expect(!returnWasWritten(.consumed, 4, 4));
    try testing.expect(!returnWasWritten(.ignored, 4, 4));
    try testing.expect(!returnWasWritten(.closed, 4, 4));
}

/// Press a key in this terminal as if the user had.
///
/// `spec` is a keybinding trigger written the way the config file writes
/// one: `ctrl+c`, `escape`, `ctrl+shift+k`. It goes through `keyCallback`,
/// which is the door a real keyboard comes in by -- the same one
/// `typePoltergeistText` already uses for the return at the end of a
/// notice. No second implementation, so no drift.
///
/// **This is not `typePoltergeistText` with a different payload**, and the
/// three guards that function keeps do not all carry over. Each one, and
/// what happens to it:
///
///   * **Child exited: kept, and it matters more here.** A terminal whose
///     process has gone is showing the user why, and any key at all takes
///     that away down `keyCallback`'s "any key closes the window" path.
///     Pressing ctrl+c at it would close the window rather than interrupt
///     anything.
///
///   * **A line break in the text: does not apply.** There is no text.
///     That guard exists because a newline inside a paste submits a line
///     the caller never said to submit; a key press is one key, named
///     explicitly, and `enter` being nameable is the caller saying so.
///
///   * **The user has just touched the keyboard, and the input line has
///     something half-written in it: both deliberately dropped.**
///     This is the one worth arguing. A notice is unsolicited -- it
///     arrives on a timer and would land in the middle of somebody's
///     half-typed sentence and submit it, and skipping costs nothing
///     because the sampler will say the same thing again. A key press is
///     neither: an agent asked for this key, at this moment, and the whole
///     point of the case it was added for is that the user is sitting
///     there watching. "Stop the server and start it again so I can see
///     it" is a thing done in front of somebody, not behind them. Deferring
///     it would mean the tool silently does nothing exactly when it is
///     being used as intended.
///
///     ⚠️ **So this is the one door that will submit somebody's half-typed
///     line**, and it is worth saying in as many words rather than leaving
///     as a consequence to be worked out: `terminal_key(id, "enter")` at a
///     terminal whose input line holds a draft submits that draft. Every
///     other way in defers -- `typePoltergeistText` refuses with
///     `UserPresent`, and so does `terminal_action` for the actions that
///     write into a line. This one does not, because an agent naming a key
///     at a moment is the case it exists for.
///
///     ⚠️ **And it now reaches further than it did.** The five
///     `poltergeist_*` bindings were opened up to the keyboard, so a key
///     pressed through here can switch a terminal's own supervision marks
///     as well as talk to whatever is running in it. That widening was the
///     user's decision, made knowing it -- "let me use it a while and see
///     what the risks are" -- so it is not an oversight to be closed here.
///     It is written down because the two facts only add up when they are
///     read together, and they live in different files: **this door skips
///     the draft guard, and this door can now reach those actions.**
///     Whoever comes to weigh those risks should not have to notice that
///     for themselves.
pub fn sendPoltergeistKey(
    self: *Surface,
    spec: []const u8,
) !poltergeistpkg.keys.Outcome {
    const trigger = try poltergeistpkg.keys.parse(spec);

    if (self.child_exited) {
        log.info("poltergeist: key dropped, the child process has exited", .{});
        return error.ChildExited;
    }

    // Not into a composition (task 1590): the key would land in the middle
    // of a word the input method is still making. Only this -- not the key
    // clock -- because ctrl+c is how a stuck worker is rescued, and a key
    // the person pressed a moment ago is no reason to refuse it.
    if (self.polterComposing()) {
        log.info("polter: key deferred, an input method is composing in this terminal", .{});
        return error.Composing;
    }

    const event = poltergeistpkg.keys.event(trigger);

    // **What became of the key is counted, not predicted.** `keyCallback`
    // answers `.consumed` both for a key one of Ghostty's own keybindings
    // took and for a key it encoded and handed to the program, and those
    // are the two a caller most needs to tell apart: one means the program
    // got the interrupt, the other means Ghostty ate it. The difference in
    // this counter across the one call that can move it is that answer.
    // See the field for the measurement that killed the version which
    // asked `keyEventIsBinding` beforehand instead.
    const written_before = self.poltergeist_keys_written;

    // **Taken before the call, and put back below if the key turns out not
    // to have reached the program.** `keyCallback` folds every event into
    // `poltergeist_draft` on its way past, and it does so *before* anything
    // is encoded -- so a ctrl+u that encodes to no bytes at all still
    // clears the flag that says this terminal has a half-written line in
    // it. The flag then says "no draft" in exactly the case where nothing
    // was done about the draft, which is the wrong direction for a guard to
    // be wrong in: the next notice lands inside the line that is still
    // there.
    const draft = self.poltergeist_draft;

    // `keyCallback` stamps `last_key_time`, and this key is ours rather
    // than the user's. Leaving the stamp would have Poltergeist mistake
    // its own key press for somebody being at the keyboard -- and then
    // hold back the next notice on account of it.
    const stamp = self.last_key_time;
    defer self.last_key_time = stamp;

    // **A key Poltergeist presses is not the person pressing one** (task
    // 2233), said to `keyCallback` so its keystroke rule does not scroll a
    // viewport that is reading history to the bottom -- `ctrl+c` at a worker
    // whose owner had scrolled up was the same yank as a notice, through the
    // other door.
    const typing = self.poltergeist_typing;
    defer self.poltergeist_typing = typing;
    self.poltergeist_typing = true;

    const effect = try self.keyCallback(event);
    const wrote = self.poltergeist_keys_written != written_before;

    const outcome: poltergeistpkg.keys.Outcome = switch (effect) {
        // The surface is gone. Whatever was encoded went with it.
        .closed => .closed,

        // Nothing was encoded and nothing was consumed.
        .ignored => .ignored,

        // Consumed. Which of the two kinds of consumed it was is the
        // counter's answer: bytes went to the program, or a keybinding took
        // the key and nothing did.
        .consumed => if (wrote) .written else .binding,
    };

    // Only a key the program actually received may change what we believe
    // about that program's input line.
    if (outcome != .written) self.poltergeist_draft = draft;

    log.info(
        "poltergeist: key spec={s} outcome={s}",
        .{ spec, @tagName(outcome) },
    );

    return outcome;
}

pub fn textCallback(self: *Surface, text: []const u8) !void {
    // Crash metadata in case we crash in here
    crash.sentry.thread_state = self.crashThreadState();
    defer crash.sentry.thread_state = null;

    try self.completeClipboardPaste(text, true);
}

/// Text the person put in without a key event: an input method's committed
/// text, dictation, the emoji picker. What an apprt's text entry point
/// calls.
///
/// **It is the person at the keyboard, and `keyCallback` never saw it.** So
/// the two things that function notes for Poltergeist are noted here: that
/// somebody is at this terminal (the clock `mayType` reads), and -- in
/// `completeClipboardPaste`, where every text that is not a key goes
/// through -- that the line now holds something unsubmitted. Without the
/// first, a person composing a sentence through an input method was, as far
/// as a notice could tell, not there at all.
pub fn textFromPerson(self: *Surface, text: []const u8) !void {
    if (text.len > 0) self.last_key_time = .now(global.io(), .boot);
    try self.textCallback(text);
}

/// Callback for when the surface is fully visible or not, regardless
/// of focus state. This is used to pause rendering when the surface
/// is not visible, and also re-render when it becomes visible again.
pub fn occlusionCallback(self: *Surface, visible: bool) !void {
    // Crash metadata in case we crash in here
    crash.sentry.thread_state = self.crashThreadState();
    defer crash.sentry.thread_state = null;

    // Avoid duplicate renderer and visibility reports.
    if (self.visible == visible) return;
    self.visible = visible;

    // Update the terminal state for synchronous queries, then notify the IO
    // thread so it can emit a mode 2033 report when enabled.
    self.renderer_state.mutex.lockUncancelable(global.io());
    self.io.terminal.flags.visible = visible;
    const report_visibility = self.io.terminal.modes.get(.report_visibility);
    self.renderer_state.mutex.unlock(global.io());
    if (report_visibility) {
        self.queueIo(.{ .visibility_report = .{
            .visible = visible,
            .force = false,
        } }, .unlocked);
    }

    _ = self.sendRenderer(.{
        .visible = visible,
    });

    try self.queueRender();
}

pub fn focusCallback(self: *Surface, focused: bool) !void {
    // Crash metadata in case we crash in here
    crash.sentry.thread_state = self.crashThreadState();
    defer crash.sentry.thread_state = null;

    // Always update the app focused surface, otherwise we miss
    // the first surface created.
    if (focused) self.app.focusSurface(self);

    // If our focus state is unchanged we do nothing else.
    if (self.focused == focused) return;
    self.focused = focused;

    // Notify our render thread of the new state
    _ = self.sendRenderer(.{
        .focus = focused,
    });

    if (!focused) unfocused: {
        // If we lost focus and we have a keypress, then we want to send a key
        // release event for it. Depending on the apprt, this CAN result in
        // duplicate key release events, but that is better than not sending
        // a key release event at all.
        var pressed_key = self.pressed_key orelse break :unfocused;
        self.pressed_key = null;

        // All our actions will be releases
        pressed_key.action = .release;

        // Release the full key first
        if (pressed_key.key != .unidentified) {
            assert(self.keyCallback(pressed_key) catch |err| err: {
                log.warn("error releasing key on focus loss err={}", .{err});
                break :err .ignored;
            } != .closed);
        }

        // Release any modifiers if set
        if (pressed_key.mods.empty()) break :unfocused;

        // This is kind of nasty comptime meta programming but all we're doing
        // here is going through all the modifiers and if they're set, releasing
        // both the left and right sides of the modifier. This may not match
        // the exact input event but it ensures a full reset.
        const keys = &.{ "shift", "ctrl", "alt", "super" };
        const original_key = pressed_key.key;
        inline for (keys) |key| {
            if (@field(pressed_key.mods, key)) {
                @field(pressed_key.mods, key) = false;
                inline for (&.{ "right", "left" }) |side| {
                    const keyname = comptime keyname: {
                        break :keyname if (std.mem.eql(u8, key, "ctrl"))
                            "control"
                        else if (std.mem.eql(u8, key, "super"))
                            "meta"
                        else
                            key;
                    };
                    pressed_key.key = @field(input.Key, keyname ++ "_" ++ side);
                    if (pressed_key.key != original_key) {
                        assert(self.keyCallback(pressed_key) catch |err| err: {
                            log.warn("error releasing key on focus loss err={}", .{err});
                            break :err .ignored;
                        } != .closed);
                    }
                }
            }
        }
    }

    // Schedule render which also drains our mailbox
    try self.queueRender();

    // Whenever our focus changes we unhide the mouse. The mouse will be
    // hidden again if the user starts typing. This helps alleviate some
    // buggy behavior upstream in macOS with the mouse never becoming visible
    // again when tabbing between programs (see #2525).
    self.showMouse();

    // Update the focus state and notify the terminal
    {
        self.renderer_state.mutex.lockUncancelable(global.io());
        self.io.terminal.flags.focused = focused;
        self.renderer_state.mutex.unlock(global.io());
        self.queueIo(.{ .focused = focused }, .unlocked);
    }
}

pub fn refreshCallback(self: *Surface) !void {
    // Crash metadata in case we crash in here
    crash.sentry.thread_state = self.crashThreadState();
    defer crash.sentry.thread_state = null;

    // The point of this callback is to schedule a render, so do that.
    try self.queueRender();
}

// The amount to scroll. This structure is always normalized so that
// negative is down, left and positive is up, right. Note that INTERNALLY,
// vertical scroll on our terminal uses positive for down (right is not
// supported by our screen since scrollback is only vertical).
const ScrollAmount = struct {
    delta: isize = 0,

    pub fn direction(self: ScrollAmount) enum { down_left, up_right } {
        return if (self.delta < 0) .down_left else .up_right;
    }

    pub fn magnitude(self: ScrollAmount) usize {
        return @abs(self.delta);
    }
};

/// Mouse scroll event. Negative is down, left. Positive is up, right.
///
/// "Natural scrolling" is a macOS term for inverting the scroll direction.
/// This should be handled by the apprt implementation. At this layer,
/// negative is always down, left.
pub fn scrollCallback(
    self: *Surface,
    xoff: f64,
    yoff: f64,
    scroll_mods: input.ScrollMods,
) !void {
    // log.info("SCROLL: xoff={} yoff={} mods={}", .{ xoff, yoff, scroll_mods });

    // Crash metadata in case we crash in here
    crash.sentry.thread_state = self.crashThreadState();
    defer crash.sentry.thread_state = null;

    // Always show the mouse again if it is hidden
    if (self.mouse.hidden) self.showMouse();

    const y: ScrollAmount = if (yoff == 0) .{} else y: {
        // We use cell_size to determine if we have accumulated enough to trigger a scroll
        const cell_size: f64 = @floatFromInt(self.size.cell.height);

        // If we have precision scroll, yoff is the number of pixels to scroll. In non-precision
        // scroll, yoff is the number of wheel ticks. Some mice are capable of reporting fractional
        // wheel ticks, which don't necessarily get reported as precision scrolls. We normalize all
        // scroll events to pixels by multiplying the wheel tick value and the cell size. This means
        // that a wheel tick of 1 results in single scroll event.
        const yoff_adjusted: f64 = if (scroll_mods.precision)
            yoff * self.config.mouse_scroll_multiplier.precision
        else yoff_adjusted: {
            if (comptime builtin.target.os.tag.isDarwin()) {
                // Round out the yoff to an absolute minimum of 1. macos tries to
                // simulate precision scrolling with non precision events by
                // ramping up the magnitude of the offsets as it detects faster
                // scrolling. Single click (very slow) scrolls are reported with a
                // magnitude of 0.1 which would normally require a few clicks
                // before we register an actual scroll event (depending on cell
                // height and the mouse_scroll_multiplier setting).
                const yoff_max: f64 = if (yoff > 0)
                    @max(yoff, 1)
                else
                    @min(yoff, -1);

                break :yoff_adjusted yoff_max * cell_size * self.config.mouse_scroll_multiplier.discrete;
            } else {
                break :yoff_adjusted yoff * cell_size * self.config.mouse_scroll_multiplier.discrete;
            }
        };

        // Add our previously saved pending amount to the offset to get the
        // new offset value. The signs of the pending and yoff should match
        // so that we move further away from zero, but we don't assert
        // this because in theory a user could scroll in the opposite
        // direction and undo a pending scroll.
        const poff: f64 = self.mouse.pending_scroll_y + yoff_adjusted;

        // If the new offset is less than a single unit of scroll, we save
        // the new pending value and do not scroll yet.
        if (@abs(poff) < cell_size) {
            self.mouse.pending_scroll_y = poff;
            break :y .{};
        }

        // We scroll by the number of rows in the offset and save the remainder
        const amount = poff / cell_size;
        assert(@abs(amount) >= 1);
        self.mouse.pending_scroll_y = poff - (amount * cell_size);

        // Round towards zero.
        const delta: isize = @intFromFloat(@trunc(amount));
        assert(@abs(delta) >= 1);

        break :y .{ .delta = delta };
    };

    // For detailed comments see the y calculation above.
    const x: ScrollAmount = if (xoff == 0) .{} else x: {
        if (!scroll_mods.precision) {
            const x_delta_isize: isize = @intFromFloat(@round(xoff));
            break :x .{ .delta = x_delta_isize };
        }

        const poff: f64 = self.mouse.pending_scroll_x + xoff;
        const cell_size: f64 = @floatFromInt(self.size.cell.width);
        if (@abs(poff) < cell_size) {
            self.mouse.pending_scroll_x = poff;
            break :x .{};
        }

        const amount = poff / cell_size;
        assert(@abs(amount) >= 1);
        self.mouse.pending_scroll_x = poff - (amount * cell_size);
        const delta: isize = @intFromFloat(@trunc(amount));
        assert(@abs(delta) >= 1);
        break :x .{ .delta = delta };
    };

    // log.info("SCROLL: delta_y={} delta_x={}", .{ y.delta, x.delta });

    {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());

        // If we have an active mouse reporting mode, clear the selection.
        // The selection can occur if the user uses the shift mod key to
        // override mouse grabbing from the window.
        if (self.isMouseReporting()) {
            try self.setSelection(null);
        }

        // If we're in alternate screen with alternate scroll enabled, then
        // we convert to cursor keys. This only happens if we're:
        // (1) alt screen (2) no explicit mouse reporting and (3) alt
        // scroll mode enabled.
        if (self.io.terminal.screens.active_key == .alternate and
            self.io.terminal.flags.mouse_event == .none and
            self.io.terminal.modes.get(.mouse_alternate_scroll))
        {
            if (y.delta != 0) {
                // When we send mouse events as cursor keys we always
                // clear the selection.
                try self.setSelection(null);

                const seq = if (self.io.terminal.modes.get(.cursor_keys)) seq: {
                    // cursor key: application mode
                    break :seq switch (y.direction()) {
                        .up_right => "\x1bOA",
                        .down_left => "\x1bOB",
                    };
                } else seq: {
                    // cursor key: normal mode
                    break :seq switch (y.direction()) {
                        .up_right => "\x1b[A",
                        .down_left => "\x1b[B",
                    };
                };
                for (0..y.magnitude()) |_| {
                    self.queueIo(.{ .write_stable = seq }, .locked);
                }
            }

            return;
        }

        // We have mouse events, are not in an alternate scroll buffer,
        // or have alternate scroll disabled. In this case, we just run
        // the normal logic.

        // If we're scrolling up or down, then send a mouse event.
        if (self.isMouseReporting()) {
            for (0..@abs(y.delta)) |_| {
                const pos = try self.rt_surface.getCursorPos();
                self.mouseReport(switch (y.direction()) {
                    .up_right => .four,
                    .down_left => .five,
                }, .press, self.mouse.mods, pos);
            }

            for (0..@abs(x.delta)) |_| {
                const pos = try self.rt_surface.getCursorPos();
                self.mouseReport(switch (x.direction()) {
                    .up_right => .six,
                    .down_left => .seven,
                }, .press, self.mouse.mods, pos);
            }

            // If mouse reporting is on, we do not want to scroll the
            // viewport.
            return;
        }

        if (y.delta != 0) {
            // Modify our viewport, this requires a lock since it affects
            // rendering. We have to switch signs here because our delta
            // is negative down but our viewport is positive down.
            self.io.terminal.scrollViewport(.{ .delta = y.delta * -1 });
        }
    }

    try self.queueRender();
}

/// This is called when the content scale of the surface changes. The surface
/// can then update any DPI-sensitive state.
pub fn contentScaleCallback(self: *Surface, content_scale: apprt.ContentScale) !void {
    // Crash metadata in case we crash in here
    crash.sentry.thread_state = self.crashThreadState();
    defer crash.sentry.thread_state = null;

    // Calculate the new DPI
    const x_dpi = content_scale.x * font.face.default_dpi;
    const y_dpi = content_scale.y * font.face.default_dpi;

    // Update our font size which is dependent on the DPI
    const size = size: {
        var size = self.font_size;
        size.xdpi = @intFromFloat(x_dpi);
        size.ydpi = @intFromFloat(y_dpi);
        break :size size;
    };

    // If our DPI didn't actually change, save a lot of work by doing nothing.
    if (size.xdpi == self.font_size.xdpi and size.ydpi == self.font_size.ydpi) {
        return;
    }

    try self.setFontSize(size);

    // Update our padding which is dependent on DPI. We only do this for
    // unbalanced padding since balanced padding is not dependent on DPI.
    if (self.config.window_padding_balance == .false) {
        self.size.padding = self.config.scaledPadding(x_dpi, y_dpi);
    }

    // Force a resize event because the change in padding will affect
    // pixel-level changes to the renderer and viewport.
    try self.resize(self.size.screen);
}

/// Returns true if mouse reporting is enabled both in the config and
/// the terminal state.
fn isMouseReporting(self: *const Surface) bool {
    return self.config.mouse_reporting and
        self.io.terminal.flags.mouse_event != .none;
}

pub fn mouseReportingActive(self: *Surface) bool {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    return self.isMouseReporting();
}

fn mouseReport(
    self: *Surface,
    button: ?input.MouseButton,
    action: input.MouseAction,
    mods: input.Mods,
    pos: apprt.CursorPos,
) void {
    // Mouse reporting must be enabled by both config and terminal state
    assert(self.config.mouse_reporting);
    assert(self.io.terminal.flags.mouse_event != .none);

    // Build our encoding options.
    const encoding_opts: input.mouse_encode.Options = opts: {
        // Terminal and size state.
        var opts: input.mouse_encode.Options = .fromTerminal(
            &self.io.terminal,
            self.size,
        );

        // Whether any button is pressed at all.
        opts.any_button_pressed = pressed: {
            for (self.mouse.click_state) |state| {
                if (state != .release) break :pressed true;
            }

            break :pressed false;
        };

        // Keep track of our last reported viewport cell for event
        // deduplication.
        opts.last_cell = &self.mouse.event_point;

        break :opts opts;
    };

    var data: termio.Message.WriteReq.Small.Array = undefined;
    var writer: std.Io.Writer = .fixed(&data);
    input.mouse_encode.encode(&writer, .{
        .button = button,
        .action = action,
        .mods = mods,
        .pos = .{
            .x = pos.x,
            .y = pos.y,
        },
    }, encoding_opts) catch |err| switch (err) {
        error.WriteFailed => {
            // This should never happen since mouse events should never
            // be able to overflow the size of our small array. But if it
            // does, let's log it and return. No need to crash upstreams.
            // In the future we may want to fall back to allocation.
            log.warn("failed to encode mouse event err={}", .{err});
            return;
        },
    };
    const written = writer.buffered();
    if (written.len == 0) return;

    self.queueIo(.{ .write_small = .{
        .data = data,
        .len = @intCast(written.len),
    } }, .locked);
}

/// Returns true if the shift modifier is allowed to be captured by modifier
/// events. It is up to the caller to still verify it is a situation in which
/// shift capture makes sense (i.e. left button, mouse click, etc.)
fn mouseShiftCapture(self: *const Surface, lock: bool) bool {
    // Handle our never/always case where we don't need a lock.
    switch (self.config.mouse_shift_capture) {
        .never => return false,
        .always => return true,
        .false, .true => {},
    }

    if (lock) self.renderer_state.mutex.lockUncancelable(global.io());
    defer if (lock) self.renderer_state.mutex.unlock(global.io());

    // If the terminal explicitly requests it then we always allow it
    // since we processed never/always at this point.
    switch (self.io.terminal.flags.mouse_shift_capture) {
        .false => return false,
        .true => return true,
        .null => {},
    }

    // Otherwise, go with the user's preference
    return switch (self.config.mouse_shift_capture) {
        .false => false,
        .true => true,
        .never, .always => unreachable, // handled earlier
    };
}

/// Returns true if the mouse is currently captured by the terminal
/// (i.e. reporting events).
pub fn mouseCaptured(self: *Surface) bool {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    return self.io.terminal.flags.mouse_event != .none;
}

/// Called for mouse button press/release events. This will return true
/// if the mouse event was consumed in some way (i.e. the program is capturing
/// mouse events). If the event was not consumed, then false is returned.
pub fn mouseButtonCallback(
    self: *Surface,
    action: input.MouseButtonState,
    button: input.MouseButton,
    mods: input.Mods,
) !bool {
    // Crash metadata in case we crash in here
    crash.sentry.thread_state = self.crashThreadState();
    defer crash.sentry.thread_state = null;

    // log.debug("mouse action={} button={} mods={}", .{ action, button, mods });

    // If we have an inspector, we always queue a render
    if (self.inspector != null) {
        defer self.queueRender() catch {};
    }

    // Always record our latest mouse state
    self.mouse.click_state[@intCast(@intFromEnum(button))] = action;

    // Always show the mouse again if it is hidden
    if (self.mouse.hidden) self.showMouse();

    // Update our modifiers if they changed
    self.modsChanged(mods);

    // This is set to true if the terminal is allowed to capture the shift
    // modifier. Note we can do this more efficiently probably with less
    // locking/unlocking but clicking isn't that frequent enough to be a
    // bottleneck.
    const shift_capture = self.mouseShiftCapture(true);

    // Shift-click continues the previous mouse state if we have a selection.
    // cursorPosCallback will also do a mouse report so we don't need to do any
    // of the logic below.
    if (button == .left and action == .press) {
        // We could do all the conditionals in one but I find it more
        // readable as a human to break this one up.
        if (mods.shift and
            self.mouse.selection_gesture.left_click_count > 0 and
            !shift_capture)
        extend_selection: {
            // We split this conditional out on its own because this is the
            // only one that requires a renderer mutex grab which is VERY
            // expensive because it could block all our threads.
            if (!self.hasSelection()) break :extend_selection;

            // If we are within the interval that the click would register
            // an increment then we do not extend the selection.
            const click_time = self.mouse.selection_gesture.left_click_time orelse
                break :extend_selection;
            const since = click_time.untilNow(global.io(), .awake);
            if (since.toNanoseconds() <= self.config.mouse_interval) {
                // Click interval very short, we may be increasing
                // click counts so we don't extend the selection.
                break :extend_selection;
            }

            const pos = try self.rt_surface.getCursorPos();
            try self.cursorPosCallback(pos, null);
            return true;
        }
    }

    if (button == .left and action == .release) {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());

        // The selection gesture tracks whether a press became a drag by
        // comparing the release cell to the original press cell. Resolve the
        // release position and pin before notifying the gesture so later
        // release handling can query that state.
        const release_pos: ?apprt.CursorPos = self.rt_surface.getCursorPos() catch |err| pos: {
            log.warn("error reading cursor position for mouse release err={}", .{err});
            break :pos null;
        };

        // If we can't map the release position to a cell, pass null so the
        // gesture can conservatively treat the release as having moved away
        // from the pressed cell.
        const release_pin: ?terminal.Pin = if (release_pos) |pos| pin: {
            const release_vp = self.posToViewport(pos.x, pos.y);
            break :pin self.io.terminal.screens.active.pages.pin(.{ .viewport = .{
                .x = release_vp.x,
                .y = release_vp.y,
            } });
        } else null;
        self.mouse.selection_gesture.release(
            self.renderer_state.terminal,
            .{ .pin = release_pin },
        );

        // Stop selection scrolling when releasing the left mouse button
        // but only when selection scrolling is active.
        if (self.selection_scroll_active) {
            self.queueIo(
                .{ .selection_scroll = false },
                .locked,
            );
        }

        // The selection clipboard is only updated for left-click drag when
        // the left button is released. This is to avoid the clipboard
        // being updated on every mouse move which would be noisy.
        if (self.config.copy_on_select != .none) {
            const prev_ = self.io.terminal.screens.active.selection;
            if (prev_) |prev| {
                try self.setSelectionAndCopy(terminal.Selection.init(
                    prev.start(),
                    prev.end(),
                    prev.rectangle,
                ));
            }
        }

        // Handle link clicking. We want to do this before we do mouse
        // reporting or any other mouse handling because a successfully
        // clicked link will swallow the event.
        if (self.mouse.over_link and !self.mouse.selection_gesture.left_click_dragged) {
            // We are holding the renderer lock, but this should just be
            // a cached value.
            const pos = release_pos orelse try self.rt_surface.getCursorPos();
            if (self.processLinks(pos)) |processed| {
                if (processed) return true;
            } else |err| {
                log.warn("error processing links err={}", .{err});
            }
        }

        // Handle prompt clicking. If we released our mouse on a prompt
        // and we support some kind of click events, then we need to
        // move to it.
        if (self.maybePromptClick()) |handled| {
            if (handled) return true;
        } else |err| {
            log.warn("error processing prompt click err={}", .{err});
        }
    }

    // Report mouse events if enabled
    {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());
        if (self.isMouseReporting()) report: {
            // If we have shift-pressed and we aren't allowed to capture it,
            // then we do not do a mouse report.
            if (mods.shift and !shift_capture) break :report;

            // In any other mouse button scenario without shift pressed we
            // clear the selection since the underlying application can handle
            // that in any way (i.e. "scrolling").
            try self.setSelection(null);

            // We also set the left click count to 0 so that if mouse reporting
            // is disabled in the middle of press (before release) we don't
            // suddenly start selecting text.
            self.mouse.selection_gesture.reset(self.renderer_state.terminal);

            const pos = try self.rt_surface.getCursorPos();

            const report_action: input.MouseAction = switch (action) {
                .press => .press,
                .release => .release,
            };

            self.mouseReport(
                button,
                report_action,
                self.mouse.mods,
                pos,
            );

            // If we're doing mouse reporting, we do not support any other
            // selection or highlighting.
            return true;
        }
    }

    // For left button clicks we always record some information for
    // selection/highlighting purposes.
    if (button == .left and action == .press) click: {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());
        const t: *terminal.Terminal = self.renderer_state.terminal;
        const screen: *terminal.Screen = self.renderer_state.terminal.screens.active;

        const pos = try self.rt_surface.getCursorPos();
        const pin = pin: {
            const pt_viewport = self.posToViewport(pos.x, pos.y);
            const pin = screen.pages.pin(.{
                .viewport = .{
                    .x = pt_viewport.x,
                    .y = pt_viewport.y,
                },
            }) orelse {
                // Weird... our viewport x/y that we just converted isn't
                // found in our pages. This is probably a bug but we don't
                // want to crash in releases because its harmless. So, we
                // only assert in debug mode.
                if (comptime std.debug.runtime_safety) unreachable;
                break :click;
            };

            break :pin pin;
        };

        var press_selection = try self.mouse.selection_gesture.press(t, .{
            .time = std.Io.Timestamp.now(global.io(), .awake),
            .pin = pin,
            .xpos = pos.x,
            .ypos = pos.y,
            .max_distance = @floatFromInt(self.size.cell.width),
            .repeat_interval = self.config.mouse_interval,
            .word_boundary_codepoints = self.config.selection_word_chars,
            .behaviors = &.{
                .cell,
                .word,
                if (mods.ctrlOrSuper()) .output else .line,
            },
        });

        // The gesture owns the standard single/double/triple-click selection
        // behavior. Surface keeps terminal-surface-specific overrides here.
        switch (self.mouse.selection_gesture.left_click_count) {
            1 => {},

            // Double click on a URL selects the entire URL instead of the
            // standard word selection returned by the gesture.
            2 => {
                // Try link detection without requiring modifier keys.
                if (self.linkAtPin(
                    pin,
                    null,
                )) |result_| {
                    if (result_) |result| {
                        press_selection = result.selection;
                    }
                } else |_| {
                    // Ignore any errors, likely regex errors.
                }
            },

            3 => {},

            // We should be bounded by 1 to 3
            else => unreachable,
        }

        // Use `setSelection` (not `setSelectionAndCopy`) here to avoid
        // touching the selection clipboard: for left mouse clicks we only
        // copy on release.
        if (press_selection) |selection| {
            try self.setSelection(selection);
            try self.queueRender();
        } else if (self.mouse.selection_gesture.left_click_count == 1 and
            self.io.terminal.screens.active.selection != null)
        {
            try self.setSelection(null);
            try self.queueRender();
        }
    }

    // Middle-click action, either ignore, or paste from clipboard or paste from the selection clipboard if supported.
    if (button == .middle and action == .press) {
        if (middleClickSource(
            self.config.middle_click_action,
            self.rt_surface.supportsClipboard(.selection),
        )) |clipboard| {
            _ = try self.startClipboardRequest(clipboard, .{ .paste = clipboard });
        }
    }

    // Right-click down selects word for context menus. If the apprt
    // doesn't implement context menus this can be a bit weird but they
    // are supported by our two main apprts so we always do this. If we
    // want to be careful in the future we can add a function to apprts
    // that let's us know.
    if (button == .right and action == .press) sel: {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());

        // Get our viewport pin
        const screen: *terminal.Screen = self.renderer_state.terminal.screens.active;
        const pos = try self.rt_surface.getCursorPos();
        const pin = pin: {
            const pt_viewport = self.posToViewport(pos.x, pos.y);
            const pin = screen.pages.pin(.{
                .viewport = .{
                    .x = pt_viewport.x,
                    .y = pt_viewport.y,
                },
            }) orelse {
                if (comptime std.debug.runtime_safety) unreachable;
                break :sel;
            };

            break :pin pin;
        };

        switch (self.config.right_click_action) {
            .ignore => {},
            .@"context-menu" => {
                // If we already have a selection and the selection contains
                // where we clicked then we don't want to modify the selection.
                if (self.io.terminal.screens.active.selection) |prev_sel| {
                    if (prev_sel.contains(screen, pin)) break :sel;

                    // The selection doesn't contain our pin, so we create a new
                    // word selection where we clicked.
                }

                // If there is a link at this position, we want to
                // select the link. Otherwise, select the word.
                if (try self.linkAtPos(pos)) |link| {
                    try self.setSelectionAndCopy(link.selection);
                } else {
                    const sel = screen.selectWord(
                        pin,
                        self.config.selection_word_chars,
                    ) orelse break :sel;
                    try self.setSelectionAndCopy(sel);
                }
                try self.queueRender();

                // Don't consume so that we show the context menu in apprt.
                return false;
            },
            .copy => {
                if (self.io.terminal.screens.active.selection) |sel| {
                    try self.copySelectionToClipboards(
                        sel,
                        &.{.standard},
                        .mixed,
                    );
                }

                try self.setSelection(null);
                try self.queueRender();
            },
            .@"copy-or-paste" => if (self.io.terminal.screens.active.selection) |sel| {
                try self.copySelectionToClipboards(
                    sel,
                    &.{.standard},
                    .mixed,
                );
                try self.setSelection(null);
                try self.queueRender();
            } else {
                // Pasting can trigger a lock grab in complete clipboard
                // request so we need to unlock.
                self.renderer_state.mutex.unlock(global.io());
                defer self.renderer_state.mutex.lockUncancelable(global.io());
                _ = try self.startClipboardRequest(.standard, .{ .paste = .standard });

                // We don't need to clear selection because we didn't have
                // one to begin with.
            },
            .paste => {
                // Before we yield the lock, clear our selection if we have
                // one.
                try self.setSelection(null);
                try self.queueRender();

                // Pasting can trigger a lock grab in complete clipboard
                // request so we need to unlock.
                self.renderer_state.mutex.unlock(global.io());
                defer self.renderer_state.mutex.lockUncancelable(global.io());
                _ = try self.startClipboardRequest(.standard, .{ .paste = .standard });
            },
        }

        // Consume the event such that the context menu is not displayed.
        return true;
    }

    return false;
}

/// Requires the renderer state mutex is held.
fn maybePromptClick(self: *Surface) !bool {
    const t: *terminal.Terminal = self.renderer_state.terminal;
    const screen: *terminal.Screen = t.screens.active;

    // If our screen doesn't handle any prompt clicks, then we never
    // do anything.
    if (screen.semantic_prompt.click == .none) return false;

    // If cursor-click-to-move is disabled, we don't do any prompt clicking.
    if (!self.config.cursor_click_to_move) return false;

    // If our cursor isn't currently at a prompt then we don't handle
    // prompt clicks because we can't move if we're not in a prompt!
    if (!t.cursorIsAtPrompt()) return false;

    // If the left click moved away from its pressed cell then releasing the
    // mouse completes the drag gesture and we don't do prompt moving.
    if (self.mouse.selection_gesture.left_click_dragged) return false;

    // If we have a selection currently, then releasing the mouse completes
    // the selection and we don't do prompt moving.
    if (screen.selection != null) return false;

    // Get the pin for our mouse click.
    const pos = try self.rt_surface.getCursorPos();
    const pos_vp = self.posToViewport(pos.x, pos.y);
    const click_pin: terminal.Pin = pin: {
        const pin = screen.pages.pin(.{
            .viewport = .{
                .x = pos_vp.x,
                .y = pos_vp.y,
            },
        }) orelse {
            // See mouseButtonCallback for explanation
            if (comptime std.debug.runtime_safety) unreachable;
            return false;
        };

        break :pin pin;
    };

    // Get our cursor's most current prompt.
    const prompt_pin: terminal.Pin = prompt_pin: {
        var it = screen.cursor.page_pin.promptIterator(
            .left_up,
            null,
        );
        break :prompt_pin it.next() orelse {
            // This shouldn't be possible because we asserted we're at
            // a prompt above, so we MUST find some prompt in a left_up search.
            log.warn("cursor is at prompt but no prompt found", .{});
            if (comptime std.debug.runtime_safety) unreachable;
            return false;
        };
    };

    // If our mouse click is before the prompt, we don't move.
    // We DO ALLOW clicks AFTER the prompt, specifically with Kitty's
    // click_events=1 since we rely on the shell to validate out of
    // bounds clicks. This matches Kitty's logic as best I can tell.
    if (click_pin.before(prompt_pin)) return false;

    // At this point we've established:
    // - Screen supports prompt clicks
    // - Cursor is at a prompt
    // - Click is at or below our prompt
    switch (screen.semantic_prompt.click) {
        // Guarded at the start of this function
        .none => unreachable,

        .click_events => |v| {
            // For the event, we always send a left-click press event.
            // This matches what Kitty sends.
            const key: u8, const y: u32 = switch (v) {
                .absolute => .{ 1, pos_vp.y +| 1 },
                .relative => .{ 2, pos_vp.y -| prompt_pin.y +| 1 },
            };
            var data: termio.Message.WriteReq.Small.Array = undefined;
            const resp = try std.fmt.bufPrint(
                &data,
                "\x1B[<0;{d};{d}M",
                .{ pos_vp.x + 1, y },
            );

            // Not that noisy since this only happens on prompt clicks.
            log.debug(
                "sending click_events={} event=ESC{s}",
                .{ key, resp[1..] },
            );

            // Ask our IO thread to write the data
            self.queueIo(.{ .write_small = .{
                .data = data,
                .len = @intCast(resp.len),
            } }, .locked);
        },

        .cl => {
            const left_arrow = if (t.modes.get(.cursor_keys)) "\x1bOD" else "\x1b[D";
            const right_arrow = if (t.modes.get(.cursor_keys)) "\x1bOC" else "\x1b[C";

            const move = screen.promptClickMove(click_pin);
            for (0..move.left) |_| {
                self.queueIo(
                    .{ .write_stable = left_arrow },
                    .locked,
                );
            }
            for (0..move.right) |_| {
                self.queueIo(
                    .{ .write_stable = right_arrow },
                    .locked,
                );
            }
        },
    }

    return true;
}

const Link = struct {
    action: input.Link.Action,
    selection: terminal.Selection,
};

/// Returns the link at the given cursor position, if any.
///
/// Requires the renderer mutex is held.
fn linkAtPos(
    self: *Surface,
    pos: apprt.CursorPos,
) !?Link {
    // Convert our cursor position to a screen point.
    const screen: *terminal.Screen = self.renderer_state.terminal.screens.active;
    const mouse_pin: terminal.Pin = mouse_pin: {
        const point = self.posToViewport(pos.x, pos.y);
        const pin = screen.pages.pin(.{ .viewport = point }) orelse {
            log.warn("failed to get pin for clicked point", .{});
            return null;
        };
        break :mouse_pin pin;
    };

    // Get our comparison mods
    const mouse_mods = self.mouseModsWithCapture(self.mouse.mods);

    // If we have the proper modifiers set then we can check for OSC8 links.
    if (self.config.link_osc8 and
        mouse_mods.equal(input.ctrlOrSuper(.{})))
    hyperlink: {
        const rac = mouse_pin.rowAndCell();
        const cell = rac.cell;
        if (!cell.hyperlink) break :hyperlink;
        const sel = terminal.Selection.init(mouse_pin, mouse_pin, false);
        return .{ .action = ._open_osc8, .selection = sel };
    }

    // Fall back to configured links
    return try self.linkAtPin(mouse_pin, mouse_mods);
}

/// Detects if a link is present at the given pin.
///
/// If mouse mods is null then mouse mod requirements are ignored (all
/// configured links are checked).
///
/// Requires the renderer state mutex is held.
fn linkAtPin(
    self: *Surface,
    mouse_pin: terminal.Pin,
    mouse_mods: ?input.Mods,
) !?Link {
    if (self.config.links.len == 0) return null;

    const screen: *terminal.Screen = self.renderer_state.terminal.screens.active;
    const line = screen.selectLine(.{
        .pin = mouse_pin,
        .whitespace = null,
        // Respect semantic prompt boundaries so link/path matching doesn't
        // merge shell prompt content with the text beside it.
        .semantic_prompt_boundary = true,
    }) orelse return null;

    const strmap = try screen.selectionStringMap(self.alloc, .{
        .sel = line,
        .trim = false,
    });
    defer strmap.deinit(self.alloc);

    for (self.config.links) |link| {
        // Skip highlight/mods check when mouse_mods is null (double-click mode)
        if (mouse_mods) |mods| switch (link.highlight) {
            .always, .hover => {},
            .always_mods, .hover_mods => |v| if (!v.equal(mods)) continue,
        };

        var it = strmap.searchIterator(link.regex);
        while (true) {
            var match = (try it.next()) orelse break;
            defer match.deinit();
            const sel = match.selection();
            if (!sel.contains(screen, mouse_pin)) continue;
            return .{
                .action = link.action,
                .selection = sel,
            };
        }
    }

    return null;
}

/// This returns the mouse mods to consider for link highlighting or
/// other purposes taking into account when shift is pressed for releasing
/// the mouse from capture.
///
/// The renderer state mutex must be held.
fn mouseModsWithCapture(self: *Surface, mods: input.Mods) input.Mods {
    // In any of these scenarios, whatever mods are set (even shift)
    // are preserved.
    if (self.io.terminal.flags.mouse_event == .none) return mods;
    if (!mods.shift) return mods;
    if (self.mouseShiftCapture(false)) return mods;

    // We have mouse capture, shift set, and we're not allowed to capture
    // shift, so we can clear shift.
    var final = mods;
    final.shift = false;
    return final;
}

/// Attempt to invoke the action of any link that is under the
/// given position.
///
/// Requires the renderer state mutex is held.
fn processLinks(self: *Surface, pos: apprt.CursorPos) !bool {
    const link = try self.linkAtPos(pos) orelse return false;
    switch (link.action) {
        .open => {
            const str = try self.io.terminal.screens.active.selectionString(self.alloc, .{
                .sel = link.selection,
                .trim = false,
            });
            defer self.alloc.free(str);

            const resolved_path = try self.resolvePathForOpening(str);
            defer if (resolved_path) |p| self.alloc.free(p);

            const url_to_open = resolved_path orelse str;
            try self.openUrl(.{ .kind = .unknown, .url = url_to_open });
        },

        ._open_osc8 => {
            const uri = self.osc8URI(link.selection.start()) orelse {
                log.warn("failed to get URI for OSC8 hyperlink", .{});
                return false;
            };
            try self.openUrl(.{ .kind = .osc8, .url = uri });
        },
    }

    return true;
}

fn openUrl(
    self: *Surface,
    action: apprt.action.OpenUrl,
) !void {
    // **Refused here, before any host hears of it** (task 2122,
    // `internal_os.link_policy`): an OSC 8 link the terminal chose may only
    // be http, https or mailto, on every host. A refusal is not "not
    // handled" -- it is never offered and never opened.
    switch (internal_os.link_policy.verdict(action.kind == .osc8, action.url)) {
        .open => {},
        .refuse => |why| {
            log.warn("refused to open url={s} kind={t}: {s}", .{ action.url, action.kind, why });
            return;
        },
    }

    const handled = try self.rt_app.performAction(
        .{ .surface = self },
        .open_url,
        action,
    );
    switch (afterHost(handled, action.kind)) {
        .done => {},
        .not_opened => log.warn("the host did not open an OSC 8 link, and it is not opened another way url={s}", .{action.url}),
        .fall_back => {
            // apprt didn't handle it, fallback to our simple cross-platform
            // URL opener. We log a warning because we want well-behaved
            // apprts to handle this themselves.
            log.warn("apprt did not handle open URL action, falling back to default opener", .{});
            try internal_os.open(
                action.kind,
                action.url,
            );
        },
    }
}

/// What follows the host's answer to an `open_url` (task 2122). **A link
/// the terminal chose is never opened by the core**: the host saying no is
/// the host's decision, and the fallback opener is the unrestricted one --
/// on Windows, `rundll32 url.dll,FileProtocolHandler`, which opened a
/// `file:` link 73 ms after the host refused it. Only what the person
/// chose falls back, as it always did.
fn afterHost(handled: bool, kind: apprt.action.OpenUrl.Kind) enum { done, not_opened, fall_back } {
    if (handled) return .done;
    return if (kind == .osc8) .not_opened else .fall_back;
}

test "2122: an OSC 8 link the host did not open is not opened by the core; what the person chose still falls back" {
    try std.testing.expectEqual(.done, afterHost(true, .osc8));
    try std.testing.expectEqual(.not_opened, afterHost(false, .osc8));
    try std.testing.expectEqual(.fall_back, afterHost(false, .unknown));
    try std.testing.expectEqual(.fall_back, afterHost(false, .text));
    try std.testing.expectEqual(.done, afterHost(true, .unknown));
}

/// Return the URI for an OSC8 hyperlink at the given position or null
/// if there is no hyperlink.
fn osc8URI(self: *Surface, pin: terminal.Pin) ?[]const u8 {
    _ = self;
    const page = pin.node.page();
    const cell = pin.rowAndCell().cell;
    const link_id = page.lookupHyperlink(cell) orelse return null;
    const entry = page.hyperlink_set.get(page.memory, link_id);
    return entry.uri.slice(page.memory);
}

pub fn mousePressureCallback(
    self: *Surface,
    stage: input.MousePressureStage,
    pressure: f64,
) !void {
    // Crash metadata in case we crash in here
    crash.sentry.thread_state = self.crashThreadState();
    defer crash.sentry.thread_state = null;

    // We don't currently use the pressure value for anything. In the
    // future, we could report this to applications using new mouse
    // events or utilize it for some custom UI.
    _ = pressure;

    // If the pressure stage is the same as what we already have do nothing
    if (self.mouse.pressure_stage == stage) return;

    // Update our pressure stage.
    self.mouse.pressure_stage = stage;

    // A deep press is pressure-sensitive pointer input, such as macOS force
    // click / deep click on a trackpad, that occurs while the left mouse
    // button is already down. Treat it as the platform text-selection
    // affordance: select the pressed word, then consume the active gesture so
    // further cursor motion doesn't drag the selection.
    const left_idx = @intFromEnum(input.MouseButton.left);
    if (self.mouse.click_state[left_idx] == .press and
        stage == .deep)
    select: {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());

        const sel = self.mouse.selection_gesture.deepPress(
            self.renderer_state.terminal,
            .{ .word_boundary_codepoints = self.config.selection_word_chars },
        );

        // Deep press consumes the active drag gesture, so stop any pending
        // selection autoscroll timer that may have been started by the drag.
        if (self.selection_scroll_active) {
            self.queueIo(
                .{ .selection_scroll = false },
                .locked,
            );
        }

        try self.setSelection(sel orelse break :select);
        try self.queueRender();
    }
}

/// Cursor position callback.
///
/// Send negative x or y values to indicate the cursor is outside the
/// viewport. The magnitude of the negative values are meaningless;
/// they are only used to indicate the cursor is outside the viewport.
/// It's important to do this to ensure hover states are cleared.
///
/// The mods parameter is optional because some apprts do not provide
/// modifier information on cursor position events. If mods is null then
/// we'll use the last known mods. This is usually accurate since mod events
/// will trigger key press events but on some platforms we don't get them.
/// For example, on macOS, unfocused surfaces don't receive key events but
/// do receive mouse events so we have to rely on updated mods.
pub fn cursorPosCallback(
    self: *Surface,
    pos: apprt.CursorPos,
    mods: ?input.Mods,
) !void {
    // Crash metadata in case we crash in here
    crash.sentry.thread_state = self.crashThreadState();
    defer crash.sentry.thread_state = null;

    // log.debug("cursor pos x={} y={} mods={?}", .{ pos.x, pos.y, mods });

    // If the position is negative, it is outside our viewport and
    // we need to clear any hover states.
    if (pos.x < 0 or pos.y < 0) {
        // Reset our hyperlink state
        self.mouse.link_point = null;
        if (self.mouse.over_link) {
            self.mouse.over_link = false;
            _ = try self.rt_app.performAction(
                .{ .surface = self },
                .mouse_shape,
                self.io.terminal.mouse_shape,
            );
            _ = try self.rt_app.performAction(
                .{ .surface = self },
                .mouse_over_link,
                .{ .url = "" },
            );
            try self.queueRender();
        }

        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());

        // No mouse point so we don't highlight links
        self.renderer_state.mouse.point = null;

        // Mark the link's row as dirty, but continue with updating the
        // mouse state below so we can scroll when our position is negative.
        self.renderer_state.terminal.screens.active.dirty.hyperlink_hover = true;
    }

    // Always show the mouse again if it is hidden
    if (self.mouse.hidden) self.showMouse();

    // Update our modifiers if they changed
    if (mods) |v| self.modsChanged(v);

    // The mouse position in the viewport
    const pos_vp = self.posToViewport(pos.x, pos.y);

    // We always reset the over link status because it will be reprocessed
    // below. But we need the old value to know if we need to undo mouse
    // shape changes.
    const over_link = self.mouse.over_link;
    self.mouse.over_link = false;

    // We are reading/writing state for the remainder
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    // Update our mouse state. We set this to null initially because we only
    // want to set it when we're not selecting or doing any other mouse
    // event.
    self.renderer_state.mouse.point = null;

    // If we have an inspector, we need to always record position information
    if (self.inspector) |insp| {
        insp.mouse.last_xpos = pos.x;
        insp.mouse.last_ypos = pos.y;

        const screen: *terminal.Screen = self.renderer_state.terminal.screens.active;
        insp.mouse.last_point = screen.pages.pin(.{ .viewport = .{
            .x = pos_vp.x,
            .y = pos_vp.y,
        } });
        try self.queueRender();
    }

    // Handle link hovering
    // We refresh links when
    // 1. we were previously over a link
    // OR
    // 2. the cursor position has changed (either we have no previous state, or the state has
    //    changed)
    // AND
    // 1. mouse reporting is off
    // OR
    // 2. mouse reporting is on and we are not reporting shift to the terminal
    if ((over_link or
        self.mouse.link_point == null or
        (self.mouse.link_point != null and !self.mouse.link_point.?.eql(pos_vp))) and
        (self.io.terminal.flags.mouse_event == .none or
            (self.mouse.mods.shift and !self.mouseShiftCapture(false))))
    {
        // If we were previously over a link, we always update. We do this so that if the text
        // changed underneath us, even if the mouse didn't move, we update the URL hints and state
        try self.mouseRefreshLinks(pos, pos_vp, over_link);
    }

    // Do a mouse report
    if (self.isMouseReporting()) report: {
        // Shift overrides mouse "grabbing" in the window, taken from Kitty.
        // This only applies if there is a mouse button pressed so that
        // movement reports are not affected.
        if (self.mouse.mods.shift and !self.mouseShiftCapture(false)) {
            for (self.mouse.click_state) |state| {
                if (state != .release) break :report;
            }
        }

        // We use the first mouse button we find pressed in order to report
        // since the spec (afaict) does not say...
        const button: ?input.MouseButton = button: for (self.mouse.click_state, 0..) |state, i| {
            if (state == .press)
                break :button @enumFromInt(i);
        } else null;

        self.mouseReport(button, .motion, self.mouse.mods, pos);

        // If we're doing mouse motion tracking, we do not support text
        // selection.
        return;
    }

    // Handle cursor position for text selection
    if (self.mouse.click_state[@intFromEnum(input.MouseButton.left)] == .press) select: {
        // Left click pressed but count zero can happen if mouse reporting is on.
        // In this scenario, we mark the click state because we need that to
        // properly make some mouse reports, but we don't keep track of the
        // count because we don't want to handle selection.
        if (self.mouse.selection_gesture.left_click_count == 0) break :select;

        // If our left-click pin no longer belongs to the active screen then we
        // don't process this. We don't invalidate our pin or mouse state
        // because if the same screen switches back then we can continue our
        // selection.
        const t: *terminal.Terminal = self.renderer_state.terminal;
        if (self.mouse.activeLeftClickPin(&t.screens) == null) break :select;

        // All roads lead to requiring a re-render at this point.
        try self.queueRender();

        // Convert to points
        const screen: *terminal.Screen = t.screens.active;
        const pin = screen.pages.pin(.{
            .viewport = .{
                .x = pos_vp.x,
                .y = pos_vp.y,
            },
        }) orelse {
            if (comptime std.debug.runtime_safety) unreachable;
            return;
        };

        // Perform our drag behavior in our gesture handler.
        const drag_selection = self.mouse.selection_gesture.drag(t, .{
            .pin = pin,
            .xpos = pos.x,
            .ypos = pos.y,
            .rectangle = SurfaceMouse.isRectangleSelectState(self.mouse.mods),
            .word_boundary_codepoints = self.config.selection_word_chars,
            .geometry = .{
                .columns = @intCast(self.size.grid().columns),
                .cell_width = self.size.cell.width,
                .padding_left = self.size.padding.left,
                .screen_height = self.size.screen.height,
            },
        });

        // Update our autoscroll timer based on the gesture state
        switch (self.mouse.selection_gesture.left_drag_autoscroll) {
            .none => if (self.selection_scroll_active) {
                self.queueIo(
                    .{ .selection_scroll = false },
                    .locked,
                );
            },
            .up, .down => if (!self.selection_scroll_active) {
                self.queueIo(
                    .{ .selection_scroll = true },
                    .locked,
                );
            },
        }

        // Update our selection based on the gesture state
        try self.setSelection(drag_selection);
    }
}

/// Call to notify Ghostty that the color scheme for the terminal has
/// changed.
pub fn colorSchemeCallback(self: *Surface, scheme: apprt.ColorScheme) !void {
    // Crash metadata in case we crash in here
    crash.sentry.thread_state = self.crashThreadState();
    defer crash.sentry.thread_state = null;

    const new_scheme: configpkg.ConditionalState.Theme = switch (scheme) {
        .light => .light,
        .dark => .dark,
    };

    // If our scheme didn't change, then we don't do anything.
    if (self.config_conditional_state.theme == new_scheme) return;

    // Setup our conditional state which has the current color theme.
    self.config_conditional_state.theme = new_scheme;
    self.notifyConfigConditionalState();

    // If mode 2031 is on, then we report the change live.
    self.queueIo(.{ .color_scheme_report = .{ .force = false } }, .unlocked);
}

pub fn posToViewport(self: Surface, xpos: f64, ypos: f64) terminal.point.Coordinate {
    // Get our grid cell
    const coord: rendererpkg.Coordinate = .{ .surface = .{ .x = xpos, .y = ypos } };
    const grid = coord.convert(.grid, self.size).grid;
    return .{ .x = grid.x, .y = grid.y };
}

/// Scroll to the bottom of the viewport.
///
/// Precondition: the render_state mutex must be held.
fn scrollToBottom(self: *Surface) !void {
    self.io.terminal.scrollViewport(.{ .bottom = {} });
    try self.queueRender();
}

fn hideMouse(self: *Surface) void {
    if (self.mouse.hidden) return;
    self.mouse.hidden = true;
    _ = self.rt_app.performAction(
        .{ .surface = self },
        .mouse_visibility,
        .hidden,
    ) catch |err| {
        log.warn("apprt failed to set mouse visibility err={}", .{err});
    };
}

fn showMouse(self: *Surface) void {
    if (!self.mouse.hidden) return;
    self.mouse.hidden = false;
    _ = self.rt_app.performAction(
        .{ .surface = self },
        .mouse_visibility,
        .visible,
    ) catch |err| {
        log.warn("apprt failed to set mouse visibility err={}", .{err});
    };
}

/// Perform a binding action. A binding is a keybinding. This function
/// must be called from the GUI thread.
///
/// This function returns true if the binding action was performed. This
/// may return false if the binding action is not supported or if the
/// binding action would do nothing (i.e. previous tab with no tabs).
///
/// NOTE: At the time of writing this comment, only previous/next tab
/// will ever return false. We can expand this in the future if it becomes
/// useful. We did previous/next tab so we could implement #498.
pub fn performBindingAction(self: *Surface, action: input.Binding.Action) !bool {
    // Forward app-scoped actions to the app. Some app-scoped actions are
    // special-cased here because they do some special things when performed
    // from the surface.
    if (action.scoped(.app)) |app_action| {
        switch (app_action) {
            .new_window => try self.app.newWindow(
                self.rt_app,
                .{ .parent = self },
            ),

            // Undo and redo both support both surface and app targeting.
            // If we are triggering on a surface then we perform the
            // action with the surface target.
            .undo => return try self.rt_app.performAction(
                .{ .surface = self },
                .undo,
                {},
            ),

            .redo => return try self.rt_app.performAction(
                .{ .surface = self },
                .redo,
                {},
            ),

            else => try self.app.performAction(
                self.rt_app,
                action.scoped(.app).?,
            ),
        }
        return true;
    }

    switch (action.scoped(.surface).?) {
        .csi, .esc => |data| {
            // We need to send the CSI/ESC sequence as a single write request.
            // If you split it across two then the shell can interpret it
            // as two literals.
            var buf: [128]u8 = undefined;
            const full_data = switch (action) {
                .csi => try std.fmt.bufPrint(&buf, "\x1b[{s}", .{data}),
                .esc => try std.fmt.bufPrint(&buf, "\x1b{s}", .{data}),
                else => unreachable,
            };
            self.queueIo(try termio.Message.writeReq(
                self.alloc,
                full_data,
            ), .unlocked);

            // CSI/ESC triggers a scroll -- for a key the person pressed.
            // An agent's `terminal_action csi:` is Poltergeist typing here
            // and does not move somebody who is reading history (task 2233);
            // that flag is the one place the two are told apart.
            if (viewportFollowsInput(true, self.poltergeist_typing)) {
                self.renderer_state.mutex.lockUncancelable(global.io());
                defer self.renderer_state.mutex.unlock(global.io());
                self.scrollToBottom() catch |err| {
                    log.warn("error scrolling to bottom err={}", .{err});
                };
            }
        },

        .text => |data| {
            var stack = std.heap.stackFallback(256, self.alloc);
            const alloc = stack.get();
            const buf = try alloc.alloc(u8, data.len);
            defer alloc.free(buf);
            const text = configpkg.string.parse(buf, data) catch |err| {
                log.warn(
                    "error parsing text binding text={s} err={}",
                    .{ data, err },
                );
                return true;
            };
            self.queueIo(try termio.Message.writeReq(
                self.alloc,
                text,
            ), .unlocked);

            // Text triggers a scroll, the same two halves as CSI above: the
            // person's own `text:` key scrolls, an agent's `terminal_action
            // text:` is Poltergeist typing and does not (task 2233).
            if (viewportFollowsInput(true, self.poltergeist_typing)) {
                self.renderer_state.mutex.lockUncancelable(global.io());
                defer self.renderer_state.mutex.unlock(global.io());
                self.scrollToBottom() catch |err| {
                    log.warn("error scrolling to bottom err={}", .{err});
                };
            }
        },

        .cursor_key => |ck| {
            // We send a different sequence depending on if we're
            // in cursor keys mode. We're in "normal" mode if cursor
            // keys mode is NOT set.
            const normal = normal: {
                self.renderer_state.mutex.lockUncancelable(global.io());
                defer self.renderer_state.mutex.unlock(global.io());

                // With the lock held, these inputs scroll to the bottom --
                // for a key the person pressed. An agent's `terminal_action
                // cursor_key:` is Poltergeist typing and does not move a
                // reader who is in the history (task 2233). It is in this
                // family and not in the one that has to pass the typing
                // guard: a cursor key moves around inside the line rather
                // than adding to it.
                if (viewportFollowsInput(true, self.poltergeist_typing)) {
                    self.scrollToBottom() catch |err| {
                        log.warn("error scrolling to bottom err={}", .{err});
                    };
                }

                break :normal !self.io.terminal.modes.get(.cursor_keys);
            };

            if (normal) {
                self.queueIo(.{ .write_stable = ck.normal }, .unlocked);
            } else {
                self.queueIo(.{ .write_stable = ck.application }, .unlocked);
            }
        },

        .reset => {
            self.renderer_state.mutex.lockUncancelable(global.io());
            defer self.renderer_state.mutex.unlock(global.io());
            self.renderer_state.terminal.fullReset();
        },

        .start_search => {
            // To save resources, we don't actually start a search here,
            // we just notify the apprt. The real thread will start when
            // the first needles are set.
            return try self.rt_app.performAction(
                .{ .surface = self },
                .start_search,
                .{ .needle = "" },
            );
        },

        .search_selection => {
            const selection = try self.selectionString(self.alloc) orelse return false;
            defer self.alloc.free(selection);
            return try self.rt_app.performAction(
                .{ .surface = self },
                .start_search,
                .{ .needle = selection },
            );
        },

        .end_search => {
            // We only return that this was performed if we actually
            // stopped a search, but we also send the apprt end_search so
            // that GUIs can clean up stale stuff.
            const performed = self.search != null;
            const managed = self.managed_cli_key != null;
            const app = self.app;
            const id = self.id;

            if (self.search) |*s| self.endSearch(s);
            if (managed) {
                const current = app.findSurfaceByID(id) orelse return performed;
                if (current != self or current.search != null) return performed;
            }

            _ = try self.rt_app.performAction(
                .{ .surface = self },
                .end_search,
                {},
            );

            return performed;
        },

        .search => |text| search: {
            const s: *Search = if (self.search) |*s| s else init: {
                // If we're stopping the search and we had no prior search,
                // then there is nothing to do.
                if (text.len == 0) return false;

                // We need to assign directly to self.search because we need
                // a stable pointer back to the thread state.
                self.managed_search_stop.store(false, .release);
                self.search = .{
                    .state = try .init(self.alloc, .{
                        .managed_stop = if (self.managed_cli_key != null) &self.managed_search_stop else null,
                        .managed_exit = if (self.managed_cli_key != null) .{
                            .generation = self.managed_search_generation,
                            .userdata = self,
                            .notify = &managedSearchExit,
                        } else null,
                        .mutex = self.renderer_state.mutex,
                        .terminal = self.renderer_state.terminal,
                        .event_cb = &searchCallback,
                        .event_userdata = self,
                    }),
                    .thread = undefined,
                };
                const s: *Search = &self.search.?;
                errdefer {
                    s.state.deinit();
                    self.search = null;
                }

                s.thread = try .spawn(
                    .{},
                    terminal.search.Thread.threadMain,
                    .{&s.state},
                );
                s.thread.setName(global.io(), "search") catch {};

                break :init s;
            };

            // Zero-length text means stop searching.
            if (text.len == 0) {
                self.endSearch(s);
                break :search;
            }

            if (!self.sendSearchRequest(s, .{ .change_needle = try .init(self.alloc, text) })) return false;
        },

        .navigate_search => |nav| {
            const s: *Search = if (self.search) |*s| s else return false;
            if (!self.sendSearchRequest(s, .{ .select = switch (nav) {
                .next => .next,
                .previous => .prev,
            } })) return false;
        },

        .copy_to_clipboard => |format| {
            self.renderer_state.mutex.lockUncancelable(global.io());
            defer self.renderer_state.mutex.unlock(global.io());

            if (self.io.terminal.screens.active.selection) |sel| {
                try self.copySelectionToClipboards(
                    sel,
                    &.{.standard},
                    format,
                );

                // Clear the selection if configured to do so.
                if (self.config.selection_clear_on_copy) {
                    if (self.setSelection(null)) {
                        self.queueRender() catch |err| {
                            log.warn("failed to queue render after clear selection err={}", .{err});
                        };
                    } else |err| {
                        log.warn("failed to clear selection after copy err={}", .{err});
                    }
                }

                return true;
            }

            return false;
        },

        .copy_url_to_clipboard => {
            // If the mouse isn't over a link, nothing we can do.
            if (!self.mouse.over_link) return false;
            const pos = try self.rt_surface.getCursorPos();

            self.renderer_state.mutex.lockUncancelable(global.io());
            defer self.renderer_state.mutex.unlock(global.io());
            if (try self.linkAtPos(pos)) |link_info| {
                const url_text = switch (link_info.action) {
                    .open => url_text: {
                        // For regex links, get the text from selection
                        break :url_text (self.io.terminal.screens.active.selectionString(self.alloc, .{
                            .sel = link_info.selection,
                            .trim = self.config.clipboard_trim_trailing_spaces,
                        })) catch |err| {
                            log.err("error reading url string err={}", .{err});
                            return false;
                        };
                    },

                    ._open_osc8 => url_text: {
                        // For OSC8 links, get the URI directly from hyperlink data
                        const uri = self.osc8URI(link_info.selection.start()) orelse {
                            log.warn("failed to get URI for OSC8 hyperlink", .{});
                            return false;
                        };
                        break :url_text try self.alloc.dupeZ(u8, uri);
                    },
                };
                defer self.alloc.free(url_text);

                self.rt_surface.setClipboard(.standard, &.{.{
                    .mime = "text/plain",
                    .data = url_text,
                }}, false) catch |err| {
                    log.err("error copying url to clipboard err={}", .{err});
                    return false;
                };

                return true;
            }

            return false;
        },

        .copy_title_to_clipboard => return try self.rt_app.performAction(
            .{ .surface = self },
            .copy_title_to_clipboard,
            {},
        ),

        .paste_from_clipboard => return (try self.startClipboardRequest(
            .standard,
            .{ .paste = .standard },
        )) == .started,

        .paste_from_selection => return (try self.startClipboardRequest(
            .selection,
            .{ .paste = .selection },
        )) == .started,

        .increase_font_size => |delta| {
            // Max delta is somewhat arbitrary.
            const clamped_delta = @max(0, @min(255, delta));

            log.debug("increase font size={}", .{clamped_delta});

            // Max point size is somewhat arbitrary.
            var size = self.font_size;
            size.points = @min(size.points + clamped_delta, 255);
            try self.setFontSize(size);

            // Mark that we manually adjusted the font size
            self.font_size_adjusted = true;
        },

        .decrease_font_size => |delta| {
            // Max delta is somewhat arbitrary.
            const clamped_delta = @max(0, @min(255, delta));

            log.debug("decrease font size={}", .{clamped_delta});

            var size = self.font_size;
            size.points = @max(1, size.points - clamped_delta);
            try self.setFontSize(size);

            // Mark that we manually adjusted the font size
            self.font_size_adjusted = true;
        },

        .reset_font_size => {
            log.debug("reset font size", .{});

            var size = self.font_size;
            size.points = self.config.original_font_size;
            try self.setFontSize(size);

            // Reset font size also resets the manual adjustment state
            self.font_size_adjusted = false;
        },

        .set_font_size => |points| {
            log.debug("set font size={d}", .{points});

            var size = self.font_size;
            size.points = std.math.clamp(points, 1.0, 255.0);
            try self.setFontSize(size);

            // Mark that we manually adjusted the font size
            self.font_size_adjusted = true;
        },

        .prompt_surface_title => return try self.rt_app.performAction(
            .{ .surface = self },
            .prompt_title,
            .surface,
        ),

        .prompt_tab_title => return try self.rt_app.performAction(
            .{ .surface = self },
            .prompt_title,
            .tab,
        ),

        .prompt_window_title => return try self.rt_app.performAction(
            .{ .surface = self },
            .prompt_title,
            .window,
        ),

        .set_surface_title => |v| {
            const title = try self.alloc.dupeZ(u8, v);
            defer self.alloc.free(title);
            // Explicit: this is a caller choosing a name, not the program
            // reporting one, and an apprt is expected to protect it the
            // same way it protects a person's own rename. Both hosts' rename
            // boxes come through here too (task 1735), so the title the
            // core keeps -- what `terminal_list` reads -- is the one shown.
            return try self.rt_app.performAction(
                .{ .surface = self },
                .set_title,
                apprt.action.SetTitle.chosen(title),
            );
        },

        .set_tab_title => |v| {
            const title = try self.alloc.dupeZ(u8, v);
            defer self.alloc.free(title);
            return try self.rt_app.performAction(
                .{ .surface = self },
                .set_tab_title,
                .{ .title = title },
            );
        },

        .set_window_title => |v| {
            const title = try self.alloc.dupeZ(u8, v);
            defer self.alloc.free(title);
            return try self.rt_app.performAction(
                .{ .surface = self },
                .set_window_title,
                .{ .title = title },
            );
        },

        .clear_screen => {
            // This is a duplicate of some of the logic in termio.clearScreen
            // but we need to do this here so we can know the answer before
            // we send the message. If the currently active screen is on the
            // alternate screen then clear screen does nothing so we want to
            // return false so the keybind can be unconsumed.
            {
                self.renderer_state.mutex.lockUncancelable(global.io());
                defer self.renderer_state.mutex.unlock(global.io());
                if (self.io.terminal.screens.active_key == .alternate) return false;
            }

            self.queueIo(.{
                .clear_screen = .{ .history = true },
            }, .unlocked);
        },

        .scroll_to_top => {
            self.queueIo(.{
                .scroll_viewport = .{ .top = {} },
            }, .unlocked);
        },

        .scroll_to_bottom => {
            self.queueIo(.{
                .scroll_viewport = .{ .bottom = {} },
            }, .unlocked);
        },

        .scroll_to_row => |n| {
            {
                self.renderer_state.mutex.lockUncancelable(global.io());
                defer self.renderer_state.mutex.unlock(global.io());
                const t: *terminal.Terminal = self.renderer_state.terminal;

                // **The row a host computes from a scroll position is not
                // always a row that exists** (task 2233). macOS
                // (`SurfaceScrollView.handleLiveScroll`) and GTK
                // (`vadjValueChanged`) both translate a pixel position into a
                // row number and send it here, and macOS measures that
                // position against the document height *as it is now* -- so
                // while the program prints, the number keeps growing past the
                // position the reader is actually looking at.
                //
                // PageList answers a row past the end of the list with the
                // active area, which is the bottom: upstream's rule, and the
                // right one for its own callers. Here, in Polter, a request
                // that moved forward past the end is a drifting position
                // rather than somebody asking for the bottom, and the bottom
                // is the one answer that loses a reader their place. So the
                // last history row is pinned instead, and the drift stays
                // where the reader put it. `scrollRowFromHost` is the rule;
                // it takes the previous request because that is what
                // separates drift from an explicit jump.
                const row = scrollRowFromHost(
                    n,
                    self.scroll_to_row_last,
                    t.screens.active.pages.scrollbar(),
                );
                self.scroll_to_row_last = row;
                t.screens.active.scroll(.{ .row = row });
            }

            try self.queueRender();
        },

        .scroll_to_selection => {
            {
                self.renderer_state.mutex.lockUncancelable(global.io());
                defer self.renderer_state.mutex.unlock(global.io());
                const sel = self.io.terminal.screens.active.selection orelse return false;
                const tl = sel.topLeft(self.io.terminal.screens.active);
                self.io.terminal.screens.active.scroll(.{ .pin = tl });
            }

            try self.queueRender();
        },

        .scroll_page_up => {
            const rows: isize = @intCast(self.size.grid().rows);
            self.queueIo(.{
                .scroll_viewport = .{ .delta = -1 * rows },
            }, .unlocked);
        },

        .scroll_page_down => {
            const rows: isize = @intCast(self.size.grid().rows);
            self.queueIo(.{
                .scroll_viewport = .{ .delta = rows },
            }, .unlocked);
        },

        .scroll_page_fractional => |fraction| {
            const rows: f32 = @floatFromInt(self.size.grid().rows);
            const delta: isize = @intFromFloat(@trunc(fraction * rows));
            self.queueIo(.{
                .scroll_viewport = .{ .delta = delta },
            }, .unlocked);
        },

        .scroll_page_lines => |lines| {
            self.queueIo(.{
                .scroll_viewport = .{ .delta = lines },
            }, .unlocked);
        },

        .jump_to_prompt => |delta| {
            self.queueIo(.{
                .jump_to_prompt = @intCast(delta),
            }, .unlocked);
        },

        .write_screen_file => |v| try self.writeScreenFile(
            .screen,
            v,
        ),

        .write_scrollback_file => |v| try self.writeScreenFile(
            .history,
            v,
        ),

        .write_selection_file => |v| try self.writeScreenFile(
            .selection,
            v,
        ),

        // Nothing for the directory: a tab opened from a keybinding or the
        // menu inherits this terminal's, which is what somebody pressing the
        // key expects. Only Poltergeist names one.
        .new_tab => return try self.rt_app.performAction(
            .{ .surface = self },
            .new_tab,
            .{},
        ),

        .close_tab => |v| return try self.rt_app.performAction(
            .{ .surface = self },
            .close_tab,
            switch (v) {
                .this => .this,
                .other => .other,
                .right => .right,
            },
        ),

        inline .previous_tab,
        .next_tab,
        .last_tab,
        .goto_tab,
        => |v, tag| return try self.rt_app.performAction(
            .{ .surface = self },
            .goto_tab,
            switch (tag) {
                .previous_tab => .previous,
                .next_tab => .next,
                .last_tab => .last,
                .goto_tab => @enumFromInt(v),
                else => comptime unreachable,
            },
        ),

        .move_tab => |position| return try self.rt_app.performAction(
            .{ .surface = self },
            .move_tab,
            .{ .amount = position },
        ),

        .move_tab_to_new_window => return try self.rt_app.performAction(
            .{ .surface = self },
            .move_tab_to_new_window,
            {},
        ),

        .new_split => |direction| return try self.rt_app.performAction(
            .{ .surface = self },
            .new_split,
            // A keybinding names no directory and wants no answer: the split
            // starts where this surface is standing, which is what it has
            // always done.
            .{ .direction = switch (direction) {
                .right => .right,
                .left => .left,
                .down => .down,
                .up => .up,
                .auto => if (self.size.screen.width > self.size.screen.height)
                    .right
                else
                    .down,
            } },
        ),

        .goto_split => |direction| return try self.rt_app.performAction(
            .{ .surface = self },
            .goto_split,
            switch (direction) {
                inline else => |tag| @field(
                    apprt.action.GotoSplit,
                    @tagName(tag),
                ),
            },
        ),

        .pane_stack => |verb| return try self.rt_app.performAction(
            .{ .surface = self },
            .pane_stack,
            switch (verb) {
                inline else => |tag| @field(
                    apprt.action.PaneStack,
                    @tagName(tag),
                ),
            },
        ),

        .goto_window => |direction| return try self.rt_app.performAction(
            .{ .surface = self },
            .goto_window,
            switch (direction) {
                .previous => .previous,
                .next => .next,
            },
        ),

        .resize_split => |value| return try self.rt_app.performAction(
            .{ .surface = self },
            .resize_split,
            .{
                .amount = value[1],
                .direction = switch (value[0]) {
                    inline else => |tag| @field(
                        apprt.action.ResizeSplit.Direction,
                        @tagName(tag),
                    ),
                },
            },
        ),

        .equalize_splits => return try self.rt_app.performAction(
            .{ .surface = self },
            .equalize_splits,
            {},
        ),

        .toggle_split_zoom => return try self.rt_app.performAction(
            .{ .surface = self },
            .toggle_split_zoom,
            {},
        ),

        .toggle_readonly => {
            self.readonly = !self.readonly;
            _ = try self.rt_app.performAction(
                .{ .surface = self },
                .readonly,
                if (self.readonly) .on else .off,
            );
            return true;
        },

        .poltergeist_supervisor => {
            // Marks are refreshed here rather than only after a stillness
            // report, because the report is what happens next at the
            // earliest -- and with nothing watched yet, possibly never. A
            // keypress that changes a tab's standing should show on the tab
            // at once.
            defer self.app.refreshPoltergeistTabs();

            // Naming a supervisor is part of the arrangement tomorrow will
            // want to know about.
            defer self.app.saveSession();

            // A toggle now, because there can be several. Naming one used
            // to stand the previous one down, which made a window hold one
            // piece of work: a single supervisor minding two unrelated
            // jobs has to keep both in its head, and the notices from both
            // arrive interleaved in one box.
            const bus = &self.app.poltergeist;
            if (bus.isSupervisor(self.id)) {
                bus.removeSupervisor(self.id);
                log.info("poltergeist: this terminal is no longer a supervisor", .{});
                return true;
            }

            try bus.addSupervisor(self.id);
            log.info("poltergeist: this terminal is now a supervisor", .{});

            // Told, not merely recorded. Without this the agent has no way
            // to know its standing changed, and reaches for whatever
            // messaging its own runtime advertises -- leaving nothing in a
            // group and nothing to recall tomorrow.
            self.app.tellSurface(self.id, "[Polter] You are now the supervisor " ++
                "of this window's terminals. Read the `supervising` skill with " ++
                "the polter MCP tool skill_read before doing anything else, and " ++
                "follow it -- including making a group for the work and keeping " ++
                "its brief current. Talk to the terminals you supervise through " ++
                "the group tools, not through any other channel: only what goes " ++
                "through them is written down and survives a restart.");

            return true;
        },

        .poltergeist_toggle_watch => {
            defer self.app.refreshPoltergeistTabs();
            defer self.app.saveSession();

            const bus = &self.app.poltergeist;

            // The supervisor is not one of the terminals it watches. Say so
            // rather than silently doing nothing, or the keybind looks
            // broken.
            if (bus.isSupervisor(self.id)) {
                log.info("poltergeist: this terminal is the supervisor, so it is not watched", .{});
                return true;
            }

            const watched = if (bus.get(self.id)) |e| e.role == .watched else false;
            if (watched) {
                bus.unwatch(self.id);
                log.info("poltergeist: no longer watching this terminal", .{});
            } else {
                // Null owner: the user did this from the keyboard, and
                // which supervisor should mind it is not theirs to say
                // from a keybind. A supervisor claims it with `set_watch`;
                // until one does, the reports have nowhere to go.
                try bus.watch(self.id, null);
                log.info("poltergeist: now watching this terminal", .{});

                self.app.tellSurface(self.id, "[Polter] A supervisor is now " ++
                    "watching this terminal and will be told when your screen " ++
                    "has been still for a while. It may read your screen and " ++
                    "write to you. Nothing is watching what you type.");
            }

            // Marking a terminal watched has to actually start the sampler.
            // Otherwise this only records an intention: `poltergeist-watch`
            // defaults to off, so with a default config nothing would ever
            // look at the terminal and no notice could ever arrive.
            // `.unlocked`: a keybind action holds no terminal lock.
            self.setPoltergeistWatching(!watched);
            return true;
        },

        .poltergeist_toggle_held => {
            const bus = &self.app.poltergeist;
            const next = if (bus.get(self.id)) |e| !e.held else true;

            // `.user`: this is a keypress. The bus refuses this from
            // anywhere else, which is the whole point -- a supervisor able
            // to lift the hold could clock the terminal off a moment
            // later.
            bus.setHeld(self.id, next, .user) catch |err| switch (err) {
                error.UnknownTerminal => {
                    try bus.register(self.id);
                    try bus.setHeld(self.id, next, .user);
                },
                error.NotPermitted => unreachable,
            };

            log.info("poltergeist: hold is now {}", .{next});

            // Nothing is said to the terminal, on purpose. The work modes
            // this replaced announced themselves once and were then pushed
            // out of the session's context, which made a standing
            // guarantee feel exactly like no guarantee at all. The tab
            // mark is the announcement now, and it does not scroll away.
            // Refreshed here rather than left to the next sampler tick,
            // because a terminal nobody is sampling would never get one.
            self.updatePoltergeistTabMark();

            return true;
        },

        .poltergeist_toggle_shielded => {
            const bus = &self.app.poltergeist;
            const next = !bus.isShielded(self.id);

            // `.user`: this is a keypress. The bus refuses it from anywhere
            // else, and that refusal is the feature -- reach is decided by
            // what the target is marked as, so a party that could clear the
            // mark would be deciding its own reach.
            bus.setShielded(self.id, next, .user) catch |err| switch (err) {
                // Registering first is not a detail. The terminal this is
                // most often used on is one nobody ever watched, so it has
                // no entry at all, and without this the escape hatch would
                // fail precisely in the case it exists for.
                error.UnknownTerminal => {
                    try bus.register(self.id);
                    try bus.setShielded(self.id, next, .user);
                },
                error.NotPermitted => unreachable,
            };

            log.info("poltergeist: shield is now {}", .{next});

            // Nothing is typed into the terminal, for the reason written
            // on the hold: a guarantee announced once scrolls away, and a
            // state that exists only at the moment it was set is no state
            // at all. The lock on the tab is the announcement, and it does
            // not scroll. Refreshed here rather than waiting for a sampler
            // tick, because a terminal nobody samples never gets one.
            self.updatePoltergeistTabMark();

            return true;
        },

        .poltergeist_set_shielded => |v| {
            const next = v == .on;
            try self.poltergeistUserMark(.shielded, next);
            log.info("poltergeist: shield is now {}", .{next});
            self.updatePoltergeistTabMark();
            return true;
        },

        .poltergeist_set_pane_color => |v| {
            const color = poltergeistpkg.Bus.PaneColor.parse(@tagName(v)).?;
            try self.poltergeistUserMark(.color, color);
            log.info("poltergeist: pane color is now {t}", .{color});
            self.updatePoltergeistTabMark();
            return true;
        },

        .poltergeist_set_workers => |v| {
            const workers: poltergeistpkg.Bus.Workers = switch (v) {
                .allowed => .allowed,
                .refused => .refused,
            };
            try self.poltergeistUserMark(.workers, workers);
            log.info("poltergeist: workers are now {t}", .{workers});
            self.updatePoltergeistTabMark();
            return true;
        },

        .poltergeist_toggle_workers_refused => {
            const workers: poltergeistpkg.Bus.Workers = switch (self.app.poltergeist.workersOf(self.id)) {
                .allowed => .refused,
                .refused => .allowed,
            };
            try self.poltergeistUserMark(.workers, workers);
            log.info("poltergeist: workers are now {t}", .{workers});
            self.updatePoltergeistTabMark();
            return true;
        },

        .poltergeist_toggle_authorise => {
            const bus = &self.app.poltergeist;
            const next = !bus.mayAuthorise(self.id);

            // `.user`: this is a keypress or a menu click. The bus refuses
            // it from anywhere else, and that refusal is the whole of the
            // protection -- a supervisor that could turn this on would turn
            // it on and then use it.
            bus.setMayAuthorise(self.id, next, .user) catch |err| switch (err) {
                // The terminal this is most often used on is a worker
                // nobody ever watched, which has no entry at all. Without
                // this, the switch would fail exactly where it is wanted.
                error.UnknownTerminal => {
                    try bus.register(self.id);
                    try bus.setMayAuthorise(self.id, next, .user);
                },
                error.NotPermitted => unreachable,
            };

            log.info("poltergeist: supervisor may answer prompts here: {}", .{next});

            // **No tab mark, unlike the hold and the shield**, and the
            // difference is worth stating. Those two are promises made to
            // the person at the terminal -- "you will not be clocked off",
            // "nobody may touch you" -- so they are worn where the promise
            // can be seen. This one is a permission the user granted to a
            // supervisor, and the place it has to be visible is the menu
            // the user granted it from, which shows its own state.
            //
            // **It shows it off the mark, though**, so the mark is sent:
            // the action carries the switch beside the prefix, and a host
            // that was not told draws the tick as it was until this
            // terminal next happens to send one (the Windows machine,
            // 2026-10-13: clicked, and nothing until its next tool call).
            // The control room reads it too -- whose a worker's prompt is
            // in its first minute.
            self.updatePoltergeistTabMark();
            self.app.controlRoomTouch();
            return true;
        },

        .poltergeist_toggle_worker_mentions => {
            const bus = &self.app.poltergeist;
            const next = !bus.workerMentions(self.id);

            // `.user` for the reason `poltergeist_toggle_authorise` gives: it
            // widens what one agent may do to another, so only a keypress or
            // a menu click may set it.
            bus.setWorkerMentions(self.id, next, .user) catch |err| switch (err) {
                // Only a supervisor carries it. The menus offer it only
                // there; a binding pressed anywhere else does nothing, and
                // says so rather than pretending.
                error.UnknownTerminal, error.NotASupervisor => {
                    log.info("poltergeist: worker mentions: this terminal is not a supervisor", .{});
                    return false;
                },
                error.NotPermitted => unreachable,
            };

            log.info("poltergeist: workers under this supervisor may name each other: {}", .{next});

            // The menu that set it shows its own state, which it reads off
            // the mark.
            self.updatePoltergeistTabMark();
            return true;
        },

        .poltergeist_persona_set => |key| {
            // `key` or `key,cli`. What it does -- wear the role, start the
            // CLI here, or start it in a new tab -- is decided by the app
            // from what is in this terminal; see `App.choosePersona`.
            _ = self.app.choosePersona(self.id, key) catch |err| {
                // **A key that is not in the file is the ordinary case**,
                // not a broken one: a menu built a moment ago names a
                // persona the user has since renamed or deleted. `false`
                // says the binding did nothing, which is true.
                log.warn(
                    "poltergeist: could not set persona {s} err={}",
                    .{ key, err },
                );
                return false;
            };
            return true;
        },

        .poltergeist_persona_clear => {
            self.app.clearSurfacePersona(self.id) catch |err| {
                log.warn("poltergeist: could not clear the persona err={}", .{err});
                return false;
            };
            return true;
        },

        // ⚠️ **Not wired up, and they say so by doing nothing.** These are
        // the two that produce "archer (modified)", and they need the id to
        // be resolved against the face the menu was built from -- including
        // the refusal that has to be *visible* when that id is stale, which
        // is written down in the contract and is not built. Half of it
        // would be worse than none: a switch that silently applies to the
        // wrong row is exactly what the minted id exists to prevent.
        .poltergeist_persona_skill,
        .poltergeist_persona_mcp,
        => return false,

        .reset_window_size => return try self.rt_app.performAction(
            .{ .surface = self },
            .reset_window_size,
            {},
        ),

        .toggle_maximize => return try self.rt_app.performAction(
            .{ .surface = self },
            .toggle_maximize,
            {},
        ),

        .toggle_fullscreen => return try self.rt_app.performAction(
            .{ .surface = self },
            .toggle_fullscreen,
            switch (self.config.macos_non_native_fullscreen) {
                .false => .native,
                .true => .macos_non_native,
                .@"visible-menu" => .macos_non_native_visible_menu,
                .@"padded-notch" => .macos_non_native_padded_notch,
            },
        ),

        .toggle_window_decorations => return try self.rt_app.performAction(
            .{ .surface = self },
            .toggle_window_decorations,
            {},
        ),

        .toggle_tab_overview => return try self.rt_app.performAction(
            .{ .surface = self },
            .toggle_tab_overview,
            {},
        ),

        .toggle_window_float_on_top => return try self.rt_app.performAction(
            .{ .surface = self },
            .float_window,
            .toggle,
        ),

        .toggle_secure_input => return try self.rt_app.performAction(
            .{ .surface = self },
            .secure_input,
            .toggle,
        ),

        .toggle_mouse_reporting => {
            self.config.mouse_reporting = !self.config.mouse_reporting;
            log.debug("mouse reporting toggled: {}", .{self.config.mouse_reporting});
        },

        .toggle_command_palette => return try self.rt_app.performAction(
            .{ .surface = self },
            .toggle_command_palette,
            {},
        ),

        .toggle_background_opacity => return try self.rt_app.performAction(
            .{ .surface = self },
            .toggle_background_opacity,
            {},
        ),

        .show_on_screen_keyboard => return try self.rt_app.performAction(
            .{ .surface = self },
            .show_on_screen_keyboard,
            {},
        ),

        .select_all => {
            self.renderer_state.mutex.lockUncancelable(global.io());
            defer self.renderer_state.mutex.unlock(global.io());

            const sel = self.io.terminal.screens.active.selectAll();
            if (sel) |s| {
                try self.setSelectionAndCopy(s);
                try self.queueRender();
            }
        },

        .inspector => |mode| return try self.rt_app.performAction(
            .{ .surface = self },
            .inspector,
            switch (mode) {
                inline else => |tag| @field(
                    apprt.action.Inspector,
                    @tagName(tag),
                ),
            },
        ),

        .close_surface => self.close(),

        .close_window => return try self.rt_app.performAction(
            .{ .surface = self },
            .close_window,
            {},
        ),

        inline .activate_key_table,
        .activate_key_table_once,
        => |name, tag| {
            // Look up the table in our config
            const set = self.config.keybind.tables.getPtr(name) orelse {
                log.debug("key table not found: {s}", .{name});
                return false;
            };

            // If this is the same table as is currently active, then
            // do nothing.
            if (self.keyboard.table_stack.items.len > 0) {
                const items = self.keyboard.table_stack.items;
                const active = items[items.len - 1].set;
                if (active == set) {
                    log.debug("ignoring duplicate activate table: {s}", .{name});
                    return false;
                }
            }

            // If we're already at the max, ignore it.
            if (self.keyboard.table_stack.items.len >= max_active_key_tables) {
                log.info(
                    "ignoring activate table, max depth reached: {s}",
                    .{name},
                );
                return false;
            }

            // Add the table to the stack.
            try self.keyboard.table_stack.append(self.alloc, .{
                .set = set,
                .once = tag == .activate_key_table_once,
            });

            // Notify the UI.
            _ = self.rt_app.performAction(
                .{ .surface = self },
                .key_table,
                .{ .activate = name },
            ) catch |err| {
                log.warn(
                    "failed to notify app of key table err={}",
                    .{err},
                );
            };

            log.debug("key table activated: {s}", .{name});
        },

        .deactivate_key_table => {
            switch (self.keyboard.table_stack.items.len) {
                // No key table active. This does nothing.
                0 => return false,

                // Final key table active, clear our state.
                1 => self.keyboard.table_stack.clearAndFree(self.alloc),

                // Restore the prior key table. We don't free any memory in
                // this case because we assume it will be freed later when
                // we finish our key table.
                else => _ = self.keyboard.table_stack.pop(),
            }

            // Notify the UI.
            _ = self.rt_app.performAction(
                .{ .surface = self },
                .key_table,
                .deactivate,
            ) catch |err| {
                log.warn(
                    "failed to notify app of key table err={}",
                    .{err},
                );
            };
        },

        .deactivate_all_key_tables => {
            return try self.deactivateAllKeyTables();
        },

        .end_key_sequence => {
            // End the key sequence and flush queued keys to the terminal,
            // but don't encode the key that triggered this action. This
            // will do that because leaf keys (keys with bindings) aren't
            // in the queued encoding list.
            self.endKeySequence(.flush, .retain);
        },

        .crash => |location| switch (location) {
            .main => @panic("crash binding action, crashing intentionally"),

            .render => {
                _ = self.sendRenderer(.{ .crash = {} });
                self.queueRender() catch |err| {
                    // Not a big deal if this fails.
                    log.warn("failed to notify renderer of crash message err={}", .{err});
                };
            },

            .io => self.queueIo(.{ .crash = {} }, .unlocked),
        },

        .adjust_selection => |direction| {
            self.renderer_state.mutex.lockUncancelable(global.io());
            defer self.renderer_state.mutex.unlock(global.io());

            const screen: *terminal.Screen = self.io.terminal.screens.active;
            const sel = if (screen.selection) |*sel| sel else {
                // If we don't have a selection we do not perform this
                // action, allowing the keybind to fall through to the
                // terminal.
                return false;
            };
            sel.adjust(screen, switch (direction) {
                .left => .left,
                .right => .right,
                .up => .up,
                .down => .down,
                .page_up => .page_up,
                .page_down => .page_down,
                .home => .home,
                .end => .end,
                .beginning_of_line => .beginning_of_line,
                .end_of_line => .end_of_line,
            });

            // If the selection endpoint is outside of the current viewpoint,
            // scroll it in to view. Note we always specifically use sel.end
            // because that is what adjust modifies.
            scroll: {
                const viewport_tl = screen.pages.getTopLeft(.viewport);
                const viewport_br = screen.pages.getBottomRight(.viewport).?;
                if (sel.end().isBetween(viewport_tl, viewport_br))
                    break :scroll;

                // Our end point is not within the viewport. If the end
                // point is after the br then we need to adjust the end so
                // that it is at the bottom right of the viewport.
                const target = if (sel.end().before(viewport_tl))
                    sel.end()
                else
                    sel.end().up(screen.pages.rows - 1) orelse sel.end();

                screen.scroll(.{ .pin = target });
            }

            // Queue a render so its shown
            screen.dirty.selection = true;
            try self.queueRender();
        },
    }

    return true;
}

/// Returns true if performing the given action result in closing
/// the surface. This is used to determine if our self pointer is
/// still valid after performing some binding action.
fn closingAction(action: input.Binding.Action) bool {
    return switch (action) {
        .close_surface,
        .close_window,
        .close_tab,
        => true,

        else => false,
    };
}

/// The portion of the screen to write for writeScreenFile.
const WriteScreenLoc = enum {
    screen, // Full screen
    history, // History (scrollback)
    selection, // Selected text
};

fn writeScreenFile(
    self: *Surface,
    loc: WriteScreenLoc,
    write_screen: input.Binding.Action.WriteScreen,
) !void {
    // Create a temporary directory to store our scrollback.
    var tmp_dir = try internal_os.TempDir.init();
    var retain_tmp_dir = false;
    defer if (retain_tmp_dir) tmp_dir.close(.retain) else tmp_dir.deinit();

    var filename_buf: [std.fs.max_path_bytes]u8 = undefined;
    const filename = try std.fmt.bufPrint(
        &filename_buf,
        "{s}.{s}",
        .{
            @tagName(loc),
            switch (write_screen.emit) {
                .plain, .vt => "txt",
                .html => "html",
            },
        },
    );

    // Open our scrollback file
    var file = try tmp_dir.dir.createFile(
        global.io(),
        filename,
        switch (builtin.os.tag) {
            .windows => .{},
            else => .{ .permissions = .fromMode(0o600) },
        },
    );
    defer file.close(global.io());

    // Screen.dumpString writes byte-by-byte, so buffer it
    var buf: [4096]u8 = undefined;
    var file_writer = file.writer(global.io(), &buf);
    var buf_writer = &file_writer.interface;

    // Write the scrollback contents. This requires a lock.
    {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());

        // We only dump history if we have history. We still keep
        // the file and write the empty file to the pty so that this
        // command always works on the primary screen.
        const pages = &self.io.terminal.screens.active.pages;
        const sel_: ?terminal.Selection = switch (loc) {
            .history => history: {
                // We do not support this for alternate screens
                // because they don't have scrollback anyways.
                if (self.io.terminal.screens.active_key == .alternate) {
                    break :history null;
                }

                break :history terminal.Selection.init(
                    pages.getTopLeft(.history),
                    pages.getBottomRight(.history) orelse
                        break :history null,
                    false,
                );
            },

            .screen => screen: {
                break :screen terminal.Selection.init(
                    pages.getTopLeft(.screen),
                    pages.getBottomRight(.screen) orelse
                        break :screen null,
                    false,
                );
            },

            .selection => self.io.terminal.screens.active.selection,
        };

        const sel = sel_ orelse {
            // If we have no selection we have no data so we do nothing.
            return;
        };

        const ScreenFormatter = terminal.formatter.ScreenFormatter;
        var formatter: ScreenFormatter = .init(self.io.terminal.screens.active, .{
            .emit = switch (write_screen.emit) {
                .plain => .plain,
                .vt => .vt,
                .html => .html,
            },
            .unwrap = true,
            .trim = false,
            .background = self.io.terminal.colors.background.get(),
            .foreground = self.io.terminal.colors.foreground.get(),
            .palette = &self.io.terminal.colors.palette.current,
        });
        formatter.content = .{ .selection = sel.ordered(
            self.io.terminal.screens.active,
            .forward,
        ) };
        try formatter.format(buf_writer);
    }
    try buf_writer.flush();

    // Get the final path
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try tmp_dir.dir.realPathFile(
        global.io(),
        filename,
        &path_buf,
    )];

    switch (write_screen.action) {
        .copy => {
            const pathZ = try self.alloc.dupeZ(u8, path);
            defer self.alloc.free(pathZ);
            try self.rt_surface.setClipboard(.standard, &.{.{
                .mime = "text/plain",
                .data = pathZ,
            }}, false);
        },
        .open => try self.openUrl(.{
            .kind = switch (write_screen.emit) {
                .plain, .vt => .text,
                .html => .html,
            },
            .url = path,
        }),
        .paste => self.queueIo(try termio.Message.writeReq(
            self.alloc,
            path,
        ), .unlocked),
    }

    // The action accepted the path, so retain the file for its consumer.
    retain_tmp_dir = true;
}

/// The payload for completing a clipboard request with
/// completeClipboardRequest.
pub const CompleteClipboard = struct {
    /// The representations the apprt could serve for the request's MIME
    /// types. These are immediately copied as needed so they only need
    /// to live for the duration of the completion call. Requesters that
    /// only carry text (paste, OSC 52) use the first text-like
    /// representation.
    contents: []const terminal.clipboard.Content = &.{},

    /// The listing of MIME types available on the clipboard, only
    /// gathered when the request asked for it.
    available: []const []const u8 = &.{},

    /// True if any clipboard confirmation prompt was already answered
    /// by the user, skipping further prompts:
    ///
    ///   - For "regular" pasting this means that unsafe pastes are
    ///     allowed. Unsafe data is defined as data that contains
    ///     newlines, though this definition may change later to detect
    ///     other scenarios.
    ///
    ///   - For OSC 52 and Kitty clipboard protocol reads and writes no
    ///     prompt is shown to the user when this is true.
    confirmed: bool = false,

    /// True if the user asked to remember their decision. This is only
    /// honored by request types that support session grants (Kitty
    /// clipboard protocol requests carrying a password).
    remember: bool = false,
};

/// Call this to complete a clipboard request sent to apprt. This should
/// only be called once for each request.
///
/// If `complete.confirmed` is false then this may return either an
/// UnsafePaste or UnauthorizedPaste error, depending on the type of
/// clipboard request. The request state remains alive in that case so
/// the apprt can run its confirmation flow.
pub fn completeClipboardRequest(
    self: *Surface,
    req: apprt.ClipboardRequest,
    complete: CompleteClipboard,
) !void {
    switch (req) {
        .paste => try self.completeClipboardPaste(
            clipboardTextContent(complete.contents) orelse "",
            complete.confirmed,
        ),

        .list => |clipboard| if (!try self.completeClipboardPasteEvent(
            clipboard,
            complete.available,
        )) {
            log.debug("mode 5522 paste event was not written", .{});
        },

        .osc_52_read => |clipboard| try self.completeClipboardReadOSC52(
            clipboardTextContent(complete.contents) orelse "",
            clipboard,
            complete.confirmed,
        ),

        .osc_52_write => |clipboard| {
            // The write API wants sentinel-terminated data; the write
            // text round-tripped through the apprt confirmation flow as
            // a plain representation.
            const data = try self.alloc.dupeZ(
                u8,
                clipboardTextContent(complete.contents) orelse "",
            );
            defer self.alloc.free(data);
            try self.rt_surface.setClipboard(clipboard, &.{.{
                .mime = "text/plain",
                .data = data,
            }}, !complete.confirmed);
        },

        .kitty_read => |kitty| {
            // If we need confirmation we return an error without
            // consuming the request state; the apprt keeps it alive
            // for the confirmation flow. A session grant carried by
            // the request skips the prompt, and a request with no
            // data types is exempt from prompting entirely; see
            // readPromptExempt.
            if (self.config.clipboard_read == .ask and
                !complete.confirmed and
                !kitty.granted and
                !terminal.kitty.clipboard.readPromptExempt(kitty.mimes.len))
            {
                return error.UnauthorizedPaste;
            }

            // Past the confirmation check the request is consumed:
            // every path from here, including errors, must destroy it.
            defer kitty.destroy();

            // Record a session grant when the user asked to remember
            // their decision and the request carried a usable
            // password. The grants live with the terminal state on
            // the IO thread.
            if (complete.remember and kitty.pw.len > 0) {
                const pw = try self.alloc.dupe(u8, kitty.pw);
                self.queueIo(.{ .kitty_clipboard_grant_read = .{
                    .alloc = self.alloc,
                    .pw = pw,
                } }, .unlocked);
            }

            try self.completeKittyClipboardRead(
                kitty,
                complete.contents,
                complete.available,
            );
        },

        .kitty_write => |kitty| {
            // If we need confirmation we return an error without
            // consuming the request state; the apprt keeps it alive
            // for the confirmation flow. A session grant carried by
            // the request skips the prompt.
            if (self.config.clipboard_write == .ask and
                !complete.confirmed and
                !kitty.granted)
            {
                return error.UnauthorizedPaste;
            }

            // Past the confirmation check the request is consumed:
            // every path from here, including errors, must destroy it.
            defer kitty.destroy();

            // Record a session grant when the user asked to remember
            // their decision and the request carried a usable
            // password. The grants live with the terminal state on
            // the IO thread.
            if (complete.remember and kitty.pw.len > 0) {
                const pw = try self.alloc.dupe(u8, kitty.pw);
                self.queueIo(.{ .kitty_clipboard_grant_write = .{
                    .alloc = self.alloc,
                    .pw = pw,
                } }, .unlocked);
            }

            // Apply the committed representations carried by the
            // request itself; any contents echoed back by the apprt
            // are only what its confirmation prompt displayed. An
            // empty commit clears the clipboard, which the apprt
            // write API expresses as a single empty text entry.
            self.rt_surface.setClipboard(
                kitty.location,
                if (kitty.contents.len > 0) kitty.contents else &.{.{
                    .mime = "text/plain",
                    .data = "",
                }},
                false,
            ) catch |err| {
                log.err("error setting clipboard err={}", .{err});
                try self.kittyClipboardStatus(
                    .write,
                    kitty.id,
                    kitty.terminator,
                    .EIO,
                );
                return;
            };

            try self.kittyClipboardStatus(
                .write,
                kitty.id,
                kitty.terminator,
                .DONE,
            );
        },
    }
}

/// The first text-like representation of the contents, if any.
fn clipboardTextContent(contents: []const terminal.clipboard.Content) ?[]const u8 {
    for (contents) |content| {
        if (terminal.clipboard.isTextMime(content.mime)) return content.data;
    }
    return null;
}

/// Deny an in-flight clipboard request. This consumes the request: for
/// request types whose protocol expects an answer, the denial reply is
/// written to the pty.
pub fn denyClipboardRequest(self: *Surface, req: apprt.ClipboardRequest) void {
    switch (req) {
        // A denied paste simply doesn't happen.
        .paste, .list => {},

        // OSC 52 has no error responses, but the client is waiting on
        // a reply, so a denied read is answered with empty contents.
        .osc_52_read => |clipboard| self.completeClipboardReadOSC52(
            "",
            clipboard,
            true,
        ) catch |err| {
            log.warn("error replying to OSC 52 clipboard read err={}", .{err});
        },

        // A denied write simply doesn't happen.
        .osc_52_write => {},

        // The Kitty clipboard protocol reports denial explicitly.
        .kitty_read => |kitty| {
            defer kitty.destroy();
            self.kittyClipboardStatus(
                .read,
                kitty.id,
                kitty.terminator,
                .EPERM,
            ) catch |err| {
                log.warn("error replying to kitty clipboard read err={}", .{err});
            };
        },

        .kitty_write => |kitty| {
            defer kitty.destroy();
            self.kittyClipboardStatus(
                .write,
                kitty.id,
                kitty.terminator,
                .EPERM,
            ) catch |err| {
                log.warn("error replying to kitty clipboard write err={}", .{err});
            };
        },
    }
}

/// This starts a clipboard request, with some basic validation. For example,
/// an OSC 52 request is not actually requested if OSC 52 is disabled.
///
/// The result reports whether the request was started; requests that
/// weren't started never complete. Callers own reacting to that, e.g.
/// performable paste keybinds pass through and Kitty clipboard reads
/// answer the program.
fn startClipboardRequest(
    self: *Surface,
    loc: apprt.Clipboard,
    req: apprt.ClipboardRequest,
) !apprt.ClipboardReadResult {
    const effective_req: apprt.ClipboardRequest = switch (req) {
        .paste => |clipboard| effective: {
            // Snapshot the mode before asking the apprt for clipboard data.
            // Event pastes request only a MIME listing, while ordinary
            // pastes request the text representation as before.
            self.renderer_state.mutex.lockUncancelable(global.io());
            const event = self.io.terminal.modes.get(.kitty_paste_events);
            self.renderer_state.mutex.unlock(global.io());

            break :effective if (event)
                .{ .list = clipboard }
            else
                req;
        },
        else => req,
    };

    switch (effective_req) {
        .paste, .list => {}, // always allowed
        .osc_52_read => if (self.config.clipboard_read == .deny) {
            log.info(
                "application attempted to read clipboard, but 'clipboard-read' is set to deny",
                .{},
            );
            return .unsupported;
        },

        // The clipboard access policies were already applied by
        // kittyClipboardRead and kittyClipboardWrite, which own
        // replying on denial.
        .kitty_read, .kitty_write => {},

        // OSC 52 writes don't travel through this function; they go
        // straight to the apprt setClipboard API.
        .osc_52_write => unreachable,
    }

    return try self.rt_surface.clipboardRequest(loc, effective_req);
}

fn completeClipboardPaste(
    self: *Surface,
    data: []const u8,
    allow_unsafe: bool,
) !void {
    if (data.len == 0) return;

    const encode_opts: input.paste.Options = encode_opts: {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());
        const opts: input.paste.Options = .fromTerminal(&self.io.terminal);

        // If we have paste protection enabled, we detect unsafe pastes and return
        // an error. The error approach allows apprt to attempt to complete the paste
        // before falling back to requesting confirmation.
        //
        // We do not do this for bracketed pastes because bracketed pastes are
        // by definition safe since they're framed.
        const unsafe = unsafe: {
            // If we've disabled paste protection then we always allow the paste.
            if (!self.config.clipboard_paste_protection) break :unsafe false;

            // If we're allowed to paste unsafe data then we always allow the paste.
            // This is set during confirmation usually.
            if (allow_unsafe) break :unsafe false;

            if (opts.bracketed) {
                // If we're bracketed and the paste contains and ending
                // bracket then something naughty might be going on and we
                // never trust it.
                if (std.mem.indexOf(u8, data, "\x1B[201~") != null) break :unsafe true;

                // If we are bracketed and configured to trust that then the
                // paste is not unsafe.
                if (self.config.clipboard_paste_bracketed_safe) break :unsafe false;
            }

            break :unsafe !input.paste.isSafe(data);
        };

        if (unsafe) {
            log.info("potentially unsafe paste detected, rejecting until confirmation", .{});
            return error.UnsafePaste;
        }

        // A paste scrolls to the bottom -- the viewport follows input on its
        // way into the program, and a paste goes into the live line. **Not
        // when Poltergeist is the one pasting** (task 2233): a notice is
        // typed into a terminal whose owner may be reading history, and it
        // has no business moving it. See `poltergeist_typing`.
        if (viewportFollowsInput(true, self.poltergeist_typing)) {
            self.scrollToBottom() catch |err| {
                log.warn("error scrolling to bottom err={}", .{err});
            };
        }

        break :encode_opts opts;
    };

    // Encode the data. In most cases this doesn't require any
    // copies, so we optimize for that case.
    var data_duped: ?[]u8 = null;
    const vecs = input.paste.encode(data, encode_opts) catch |err| switch (err) {
        error.MutableRequired => vecs: {
            const buf: []u8 = try self.alloc.dupe(u8, data);
            errdefer self.alloc.free(buf);
            data_duped = buf;
            break :vecs input.paste.encode(buf, encode_opts);
        },
    };
    defer if (data_duped) |v| {
        // This code path means the data did require a copy and mutation.
        // We must free it.
        self.alloc.free(v);
    };

    for (vecs) |vec| if (vec.len > 0) {
        self.queueIo(try termio.Message.writeReq(
            self.alloc,
            vec,
        ), .unlocked);
    };

    // What was just written sits in the line until a return says otherwise
    // -- whoever pasted it, and however it got here (`Draft.noteText`).
    // Poltergeist's own text comes through here too: when it submits, its
    // return is a key and clears this again.
    self.poltergeist_draft.noteText(data);
}

/// Send a Kitty clipboard-protocol paste event when mode 5522 is enabled.
/// The event only lists the available MIME types; it does not read any of
/// their data. The shared terminal paste implementation generates and records
/// the one-time password used by the program's follow-up OSC 5522 read.
fn completeClipboardPasteEvent(
    self: *Surface,
    clipboard: apprt.Clipboard,
    available: []const []const u8,
) !bool {
    if (self.readonly) return false;

    const kitty_clipboard = terminal.kitty.clipboard;
    const location: terminal.clipboard.Location = switch (clipboard) {
        .standard => .standard,
        .selection => .selection,
        .primary => .primary,
    };

    // The protocol implementation caps listings at this size too. Cap here
    // so the temporary Content array stays on the stack.
    var contents_buf: [kitty_clipboard.max_listing_mimes]terminal.clipboard.Content = undefined;
    const contents_len = @min(available.len, contents_buf.len);
    for (available[0..contents_len], contents_buf[0..contents_len]) |mime, *content| {
        content.* = .{ .mime = mime, .data = "" };
    }

    var aw: std.Io.Writer.Allocating = .init(self.alloc);
    defer aw.deinit();

    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    const pasted = try terminal.paste.paste(.{
        .terminal = &self.io.terminal,
        .alloc = self.alloc,
        .writer = &aw.writer,
        .kitty_clipboard = .{
            .grants = &self.io.terminal_stream.handler.kitty_clipboard_grants,
            .io = global.io(),
        },
    }, .{
        .source = .{ .clipboard = location },
        .contents = .{ .memory = contents_buf[0..contents_len] },
        // A paste event discloses no clipboard data, so unsafe-text
        // confirmation does not apply. If mode 5522 is reset, the empty
        // stand-in representations cause the shared helper to write nothing.
        .allow_unsafe = true,
    });
    if (!pasted) return false;

    self.queueIo(.{ .write_alloc = .{
        .alloc = self.alloc,
        .data = try aw.toOwnedSlice(),
    } }, .locked);
    return true;
}

fn completeClipboardReadOSC52(
    self: *Surface,
    data: []const u8,
    clipboard_type: apprt.Clipboard,
    confirmed: bool,
) !void {
    // We should never get here if clipboard-read is set to deny
    assert(self.config.clipboard_read != .deny);

    // If clipboard-read is set to ask and we haven't confirmed with the user,
    // do that now
    if (self.config.clipboard_read == .ask and !confirmed) {
        return error.UnauthorizedPaste;
    }

    // Even if the clipboard data is empty we reply, since presumably
    // the client app is expecting a reply. We first allocate our buffer.
    // This must hold the base64 encoded data PLUS the OSC code surrounding it.
    const enc = std.base64.standard.Encoder;
    const size = enc.calcSize(data.len);
    const buf = try self.alloc.alloc(u8, size + 9); // const for OSC
    errdefer self.alloc.free(buf);

    const kind: u8 = switch (clipboard_type) {
        .standard => 'c',
        .selection => 's',
        .primary => 'p',
    };

    // Wrap our data with the OSC code
    const prefix = try std.fmt.bufPrint(buf, "\x1b]52;{c};", .{kind});
    assert(prefix.len == 7);
    buf[buf.len - 2] = '\x1b';
    buf[buf.len - 1] = '\\';

    // Do the base64 encoding
    const encoded = enc.encode(buf[prefix.len..], data);
    assert(encoded.len == size);

    self.queueIo(.{ .write_alloc = .{
        .alloc = self.alloc,
        .data = buf,
    } }, .unlocked);
}

/// Handle a Kitty clipboard protocol (OSC 5522) read request forwarded
/// by the IO thread. This takes ownership of the request state.
fn kittyClipboardRead(
    self: *Surface,
    req: *apprt.ClipboardRequest.KittyRead,
) !void {
    // A read denied by policy answers EPERM so clients degrade
    // gracefully instead of waiting on a response that never comes.
    if (self.config.clipboard_read == .deny) {
        defer req.destroy();
        log.info("application attempted to read clipboard, but 'clipboard-read' is set to deny", .{});
        try self.kittyClipboardStatus(.read, req.id, req.terminator, .EPERM);
        return;
    }

    const result = self.startClipboardRequest(
        req.location,
        .{ .kitty_read = req },
    ) catch |err| {
        defer req.destroy();
        self.kittyClipboardStatus(.read, req.id, req.terminator, .EIO) catch {};
        return err;
    };

    switch (result) {
        // The request completes asynchronously.
        .started => {},

        // The clipboard has nothing we can serve, which is a
        // successful read that serves no representations. This never
        // prompts even under an ask policy since there are no contents
        // to disclose.
        .unavailable => {
            defer req.destroy();
            try self.completeKittyClipboardRead(req, &.{}, &.{});
        },

        // The apprt can't serve this clipboard at all, e.g. an
        // unsupported primary selection.
        .unsupported => {
            defer req.destroy();
            try self.kittyClipboardStatus(.read, req.id, req.terminator, .ENOSYS);
        },
    }
}

/// Handle a committed Kitty clipboard protocol (OSC 5522) write
/// transaction forwarded by the IO thread. This takes ownership of the
/// request state.
fn kittyClipboardWrite(
    self: *Surface,
    req: *apprt.ClipboardRequest.KittyWrite,
) !void {
    // A write denied by policy answers EPERM so clients degrade
    // gracefully instead of waiting on a response that never comes.
    // The IO thread already fails transactions that begin under a
    // deny policy, but the policy may have changed mid-transaction.
    if (self.config.clipboard_write == .deny) {
        defer req.destroy();
        log.info("application attempted to write clipboard, but 'clipboard-write' is set to deny", .{});
        try self.kittyClipboardStatus(.write, req.id, req.terminator, .EPERM);
        return;
    }

    const result = self.startClipboardRequest(
        req.location,
        .{ .kitty_write = req },
    ) catch |err| {
        defer req.destroy();
        self.kittyClipboardStatus(.write, req.id, req.terminator, .EIO) catch {};
        return err;
    };

    switch (result) {
        // The request completes asynchronously.
        .started => {},

        // The apprt can't write this clipboard at all, e.g. an
        // unsupported primary selection. Writes carry their own
        // contents so there is no meaningful unavailable state; treat
        // it the same.
        .unavailable, .unsupported => {
            defer req.destroy();
            try self.kittyClipboardStatus(.write, req.id, req.terminator, .ENOSYS);
        },
    }
}

/// Reply to a Kitty clipboard request with a single status packet.
fn kittyClipboardStatus(
    self: *Surface,
    op: terminal.kitty.clipboard.Operation,
    id: []const u8,
    terminator: terminal.osc.Terminator,
    status: terminal.kitty.clipboard.Status,
) error{ OutOfMemory, WriteFailed }!void {
    var aw: std.Io.Writer.Allocating = .init(self.alloc);
    defer aw.deinit();
    try (terminal.kitty.clipboard.Response{
        .op = op,
        .status = status,
        .id = id,
        .terminator = terminator,
    }).encode(&aw.writer);

    self.queueIo(.{ .write_alloc = .{
        .alloc = self.alloc,
        .data = try aw.toOwnedSlice(),
    } }, .unlocked);
}

/// Complete a Kitty clipboard protocol read with the clipboard
/// contents.
fn completeKittyClipboardRead(
    self: *Surface,
    req: *const apprt.ClipboardRequest.KittyRead,
    contents: []const terminal.clipboard.Content,
    available: []const []const u8,
) !void {
    const kitty_clipboard = terminal.kitty.clipboard;

    // Serve the requested representations in request order under their
    // requested names. Text-like MIME aliases all match the canonical
    // text representation, since that is the only name the apprt
    // serves text under. Requested types without a representation are
    // simply never served, which is how the protocol communicates an
    // unavailable representation.
    var contents_buf: [kitty_clipboard.max_read_mimes]terminal.clipboard.Content = undefined;
    var contents_len: usize = 0;
    for (req.mimes) |mime| {
        const data: []const u8 = data: {
            for (contents) |content| {
                if (std.mem.eql(u8, content.mime, mime)) break :data content.data;
                if (terminal.clipboard.isTextMime(mime) and
                    terminal.clipboard.isTextMime(content.mime))
                {
                    break :data content.data;
                }
            }

            continue;
        };

        contents_buf[contents_len] = .{ .mime = mime, .data = data };
        contents_len += 1;
    }

    // Encode the full success sequence: the OK packet, the targets
    // listing if it was requested, DATA chunks for each served
    // representation, and the final DONE packet.
    var aw: std.Io.Writer.Allocating = .init(self.alloc);
    defer aw.deinit();
    try (kitty_clipboard.ReadSuccess{
        .primary = req.location == .primary,
        .id = req.id,
        .list = req.list,
        .available = available,
        .contents = contents_buf[0..contents_len],
        .terminator = req.terminator,
    }).encode(&aw.writer);

    self.queueIo(.{ .write_alloc = .{
        .alloc = self.alloc,
        .data = try aw.toOwnedSlice(),
    } }, .unlocked);
}

fn showDesktopNotification(self: *Surface, title: [:0]const u8, body: [:0]const u8) !void {
    _ = try self.raiseDesktopNotification(title, body);
}

/// What became of a desktop notification raised from this terminal's
/// window.
pub const Raised = enum { handed, not_taken, rate_limited };

/// Raise a desktop notification from this terminal's window, under the two
/// limits below, and say what became of it. `showDesktopNotification` is
/// this for a program in the terminal, which has nobody to tell; Polter's
/// own "the supervisor needs you" (`App.notifyUser`) reads the answer.
pub fn raiseDesktopNotification(self: *Surface, title: [:0]const u8, body: [:0]const u8) !Raised {
    // Wyhash is used to hash the contents of the desktop notification to limit
    // how fast identical notifications can be sent sequentially.
    const hash_algorithm = std.hash.Wyhash;

    const now: std.Io.Timestamp = .now(global.io(), .awake);

    // Set a limit of one desktop notification per second so that the OS
    // doesn't kill us when we run out of resources.
    if (self.app.last_notification_time) |last| {
        if (last.durationTo(now).toSeconds() < 1) {
            log.warn("rate limiting desktop notifications", .{});
            return .rate_limited;
        }
    }

    const new_digest = d: {
        var hash = hash_algorithm.init(0);
        hash.update(title);
        hash.update(body);
        break :d hash.final();
    };

    // Set a limit of one notification per five seconds for desktop
    // notifications with identical content.
    if (self.app.last_notification_time) |last| {
        if (self.app.last_notification_digest == new_digest) {
            if (last.durationTo(now).toSeconds() < 5) {
                log.warn("suppressing identical desktop notification", .{});
                return .rate_limited;
            }
        }
    }

    self.app.last_notification_time = now;
    self.app.last_notification_digest = new_digest;
    const taken = try self.rt_app.performAction(
        .{ .surface = self },
        .desktop_notification,
        .{
            .title = title,
            .body = body,
        },
    );
    return if (taken) .handed else .not_taken;
}

fn crashThreadState(self: *Surface) crash.sentry.ThreadState {
    return .{
        .type = .main,
        .surface = self,
    };
}

/// Tell the surface to present itself to the user. This may involve raising the
/// window and switching tabs.
fn presentSurface(self: *Surface) !void {
    _ = try self.rt_app.performAction(
        .{ .surface = self },
        .present_terminal,
        {},
    );
}

/// Get information about the process(es) running within the surface. Returns
/// `null` if there was an error getting the information or the information is
/// not available on a particular platform.
pub fn getProcessInfo(self: *Surface, comptime info: ProcessInfo) ?ProcessInfo.Type(info) {
    return self.io.getProcessInfo(info);
}

/// What the resource sampler splits the machine by for this pane (task
/// 1993): the process the terminal started, and its terminal's device as
/// a process's `e_tdev` reads it. Null when the child is not started or
/// this platform does not account by pid (Windows: by Job Object).
///
/// Read on the app thread while the IO thread owns the subprocess, as
/// `getProcessInfo` already is: both are set once when the child starts.
pub fn resourcePane(self: *Surface) ?poltergeistpkg.ledger.Pane {
    const root = self.io.childPid() orelse return null;
    const tty: ?u32 = self.resource_tty orelse tty: {
        if (comptime builtin.os.tag != .macos) break :tty null;
        const name = self.getProcessInfo(.tty_name) orelse break :tty null;
        var st: std.c.Stat = undefined;
        // `std.c.stat` has no macOS arm64 binding in this Zig; `fstatat` does.
        if (std.c.fstatat(std.c.AT.FDCWD, name.ptr, &st, 0) != 0) break :tty null;
        const dev: u32 = @bitCast(st.rdev);
        self.resource_tty = dev;
        break :tty dev;
    };
    return .{ .id = self.id, .root = std.math.cast(u32, root) orelse return null, .tty = tty };
}

/// Polter stopped this pane's agent at its kill line (task 1993): put the
/// modes it may have left on back to a shell's, and write `text` above the
/// prompt the shell may already have drawn (`termio.killnote`). Under the
/// terminal's lock, from the app thread, as `passwordInput` touches the
/// terminal.
pub fn noteKilled(self: *Surface, text: []const u8) void {
    {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());
        termio.killnote.put(&self.io.terminal, text);
    }
    self.queueRender() catch {};
}

/// Whether the person is at this pane's keyboard now, as a kill waits for
/// (task 1993, `judge.Guard.typing`): a real key in the last
/// `notice_quiet_keyboard_ms`, or an input method composing. Injected keys
/// never count -- they put `last_key_time` back (`typePoltergeistTextAs`,
/// `sendPoltergeistKey`).
pub fn personTyping(self: *const Surface) bool {
    return self.presenceForMove() != .absent;
}

test "1993: a kill waits for a real key in the last ten seconds, or a composition" {
    const testing = std.testing;
    // `personTyping` is `presenceForMove` != absent, which is this.
    try testing.expectEqual(Presence.keyed, presence(notice_quiet_keyboard_ms - 1, null).present);
    try testing.expectEqual(Presence.absent, presence(notice_quiet_keyboard_ms, null).present);
    try testing.expectEqual(Presence.absent, presence(null, null).present);
    try testing.expectEqual(Presence.composing, presence(null, 0).present);
    // Injected keys do not count because `typePoltergeistTextAs` and
    // `sendPoltergeistKey` put `last_key_time` back around the key they
    // press. That is not held here: a `Surface` cannot be built in a test.
}

test "a tool close never closes a readonly terminal, and never asks" {
    const testing = std.testing;

    // Same shape as the readonly test below: a `Surface` is far too big to
    // stand up here, so only the fields the decision reads are set. That is
    // safe precisely because `toolCloseVerdict` was split out to touch nothing
    // else -- if somebody gives it a third input this test crashes rather
    // than passing, which is the right way round.
    const surface = try testing.allocator.create(Surface);
    defer testing.allocator.destroy(surface);

    // Locked by the user. `confirm = false` is the tool surface saying "this
    // one is marked, or an agent opened it" -- and it is overruled: the
    // close is refused (#989: refused, not asked). Before the readonly rule,
    // a watched *and* readonly terminal went away in silence.
    surface.readonly = true;
    try testing.expectEqual(.refuse_locked, surface.toolCloseVerdict(false));
    try testing.expectEqual(.refuse_locked, surface.toolCloseVerdict(true));

    // Not locked, and nothing running: it closes either way. The floor, so
    // that the refusals above are not just "this function refuses".
    surface.readonly = false;
    surface.child_exited = true;
    try testing.expectEqual(.close, surface.toolCloseVerdict(false));
    try testing.expectEqual(.close, surface.toolCloseVerdict(true));

    // Not locked, something running: the target's mark and provenance
    // decide. Marked or agent-opened closes; the user's own is refused --
    // never a dialog (#989).
    surface.child_exited = false;
    surface.config.confirm_close_surface = .always;
    try testing.expectEqual(.close, surface.toolCloseVerdict(false));
    try testing.expectEqual(.refuse_users_terminal, surface.toolCloseVerdict(true));
}

test "queueIo frees allocated writes in readonly mode" {
    const testing = std.testing;

    const surface = try testing.allocator.create(Surface);
    defer testing.allocator.destroy(surface);
    surface.readonly = true;

    // queueIo must free allocated writes in read-only mode.
    const data = try testing.allocator.dupe(u8, "\x1b]lGhostty\x1b\\");
    surface.queueIo(.{ .write_alloc = .{
        .alloc = testing.allocator,
        .data = data,
    } }, .unlocked);
}

test "the submit gap is a range, and Windows starts above the guard it has to clear" {
    const testing = std.testing;

    // A point value would be a number tuned to a threshold nobody measured.
    // The spread is the feature; a range that collapsed would be a typo
    // nothing else would catch.
    try testing.expect(submit_delay_ms.min < submit_delay_ms.max);

    // The receiving program's own guard is 500ms and is gated on Windows.
    // The floor there has to sit above it, and this is the only place that
    // says so in a way that survives somebody "tidying" the constants.
    if (comptime builtin.os.tag == .windows) {
        try testing.expect(submit_delay_ms.min > 500);
    }

    // Drawn from the range, every time, inclusive at both ends.
    for (0..64) |_| {
        const ms = submitDelayMs();
        try testing.expect(ms >= submit_delay_ms.min);
        try testing.expect(ms <= submit_delay_ms.max);
    }
}

test "3572: queued OSC title cannot revalidate a prompt in another housing generation" {
    const testing = std.testing;
    try testing.expect(titleMonitoringCurrent(0, 0));
    try testing.expect(titleMonitoringCurrent(1, 1));
    try testing.expect(!titleMonitoringCurrent(1, 0));
    try testing.expect(!titleMonitoringCurrent(2, 0));
    try testing.expect(!titleMonitoringCurrent(2, 1));
    try testing.expect(titleMonitoringCurrent(2, 2));
    const src = @embedFile("Surface.zig");
    const start = std.mem.indexOf(u8, src, ".set_title => |*v| {") orelse return error.NoProducer;
    const end = std.mem.indexOf(u8, src[start..], ".report_title =>") orelse return error.NoEnd;
    const code = src[start..][0..end];
    const guard = std.mem.indexOf(u8, code, "if (titleMonitoringCurrent(self.poltergeist_monitor_epoch.load(.acquire), v.monitor_epoch))") orelse return error.MissingTitleGate;
    const observe = std.mem.indexOf(u8, code, "self.app.poltergeistTitle(self.id, slice)") orelse return error.MissingTitleObservation;
    try testing.expect(guard < observe);
}

test "3572: only actual handover refusal changes the box and one-shot stop does not schedule retry" {
    const testing = std.testing;
    const src = @embedFile("Surface.zig");
    const start = std.mem.indexOf(u8, src, "\nfn typePoltergeistNoticeMode(") orelse return error.NoDelivery;
    const end = std.mem.indexOf(u8, src[start..], "\nfn alertNeedsOwnLine(") orelse return error.NoEnd;
    const code = src[start..][0..end];
    const once = std.mem.indexOf(u8, code, "if (mode == .once) return false;") orelse return error.NoOnceGuard;
    const handover = std.mem.indexOf(u8, code, "if (mode == .handover) self.app.poltergeist.deliveryRefused") orelse return error.NoHandoverGuard;
    const retry = std.mem.indexOf(u8, code, "self.app.noticeRetryIn(ms)") orelse return error.NoRetry;
    try testing.expect(once < handover and handover < retry);
    try testing.expect(std.mem.indexOf(u8, src, ".poltergeist_handover => |*line| if (try self.typePoltergeistNoticeMode(std.mem.sliceTo(line, 0), .handover))") != null);
    try testing.expect(std.mem.indexOf(u8, src, "return self.typePoltergeistNoticeMode(text, .ordinary);") != null);
    try testing.expect(std.mem.indexOf(u8, src, "return self.typePoltergeistNoticeMode(text, .once);") != null);
}

test "3928: managed search publication is sealed or bounded for results and quit" {
    const Timeout = App.Mailbox.Queue.Timeout;
    const Fake = struct {
        calls: usize = 0,
        last: ?Timeout = null,

        fn push(self: *@This(), _: Message, timeout: Timeout) usize {
            self.calls += 1;
            self.last = timeout;
            return 0;
        }
    };
    var mailbox: Fake = .{};
    var closing: std.atomic.Value(bool) = .init(false);
    publishSearchResult(&mailbox, .{ .search_selected = 1 }, &closing);
    try std.testing.expectEqual(@as(usize, 1), mailbox.calls);
    try std.testing.expectEqual(@as(u64, 10 * std.time.ns_per_ms), mailbox.last.?.ns);
    closing.store(true, .release);
    publishSearchResult(&mailbox, .{ .search_selected = null }, &closing);
    publishSearchResult(&mailbox, .{ .search_total = null }, &closing);
    try std.testing.expectEqual(@as(usize, 1), mailbox.calls);
}
