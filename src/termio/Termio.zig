//! Primary terminal IO ("termio") state. This maintains the terminal state,
//! pty, subprocess, etc. This is flexible enough to be used in environments
//! that don't have a pty and simply provides the input/output using raw
//! bytes.
pub const Termio = @This();

const std = @import("std");
const assert = @import("../quirks.zig").inlineAssert;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const EnvMap = std.process.Environ.Map;
const posix = std.posix;
const termio = @import("../termio.zig");
const StreamHandler = @import("stream_handler.zig").StreamHandler;
const terminalpkg = @import("../terminal/main.zig");
const global = @import("../global.zig");
const xev = global.xev;
const renderer = @import("../renderer.zig");
const apprt = @import("../apprt.zig");
const internal_os = @import("../os/main.zig");
const windows = internal_os.windows;
const configpkg = @import("../config.zig");
const ProcessInfo = @import("../pty.zig").ProcessInfo;
const compat_file = @import("../lib/compat/file.zig");
const poltergeist = @import("../poltergeist/main.zig");
const scrollback = @import("scrollback.zig");
const journalpkg = @import("scrollback_journal.zig");

const log = std.log.scoped(.io_exec);

/// Mutex state argument for queueMessage.
pub const MutexState = enum { locked, unlocked };

/// Allocator
alloc: Allocator,

/// This is the implementation responsible for io.
backend: termio.Backend,

/// The derived configuration for this termio implementation.
config: DerivedConfig,

/// The terminal emulator internal state. This is the abstract "terminal"
/// that manages input, grid updating, etc. and is renderer-agnostic. It
/// just stores internal state about a grid.
terminal: terminalpkg.Terminal,

/// The shared render state
renderer_state: *renderer.State,

/// pty bytes seen since Poltergeist last sampled. Written by the reader
/// thread, drained by the sampler on the writer thread.
poltergeist_bytes: std.atomic.Value(u64) = .init(0),

/// What this terminal has printed, kept on disk. See `poltergeist-terminal-log`.
///
/// Owned here rather than by the app, and touched only from the IO thread,
/// because that is the thread the lines are produced on: a transcript shared
/// across terminals would need a lock on the one path that must not acquire
/// one. Null when the option is off, or when there is no state directory to
/// write into.
poltergeist_transcript: ?poltergeist.Transcript = null,

/// The file this terminal's scrollback is journaled to, if its pane belongs
/// to a project (`setScrollbackJournal`). Owned by the IO thread.
scrollback_journal: ?ScrollbackJournal = null,

/// Set when anything the journal records may have changed: pty output (on
/// the reader thread, hence atomic) and resizes. Cleared by a successful
/// write. A pane with nothing new writes nothing.
scrollback_dirty: std.atomic.Value(bool) = .init(false),

/// A handle to wake up the renderer. This hints to the renderer that
/// a repaint should happen.
/// Handle used to wake the renderer thread when there is output to show.
///
/// ⚠️ **This is a pointer because `xev.Async` cannot be copied on every
/// backend.** Where it is built on an eventfd the struct holds only that
/// descriptor, so a copy still refers to the same kernel object and copying
/// is harmless. The IOCP implementation keeps its entire state -- including
/// the `waiter` that `wait()` fills in with the loop and completion to post
/// to -- in the struct itself. A copy taken before `wait()` runs therefore
/// has no waiter for ever, and `notify()` on it takes the other branch:
/// it sets a flag on the copy, **returns success, and wakes nobody**.
///
/// That is how it hid. The renderer thread was woken by keyboard and mouse
/// events, which use the original handle, so a terminal being typed into
/// looked healthy; only a pane whose program writes on its own while nobody
/// touches it stopped repainting, and it caught up the instant the window
/// was touched again.
renderer_wakeup: *xev.Async,

/// The mailbox for notifying the renderer of things.
renderer_mailbox: *renderer.Thread.Mailbox,

/// How many messages we failed to hand the renderer because its mailbox was
/// full. **A full renderer mailbox is the visible half of a renderer thread
/// that has stopped draining**, and the non-blocking sends below fail
/// silently by design, so without this counter the condition leaves no trace
/// anywhere: the log looks exactly like a quiet, healthy terminal.
renderer_mailbox_drops: u64 = 0,

/// The mailbox for communicating with the surface.
surface_mailbox: apprt.surface.Mailbox,

/// The cached size info
size: renderer.Size,

/// The mailbox implementation to use.
mailbox: termio.Mailbox,

/// The stream parser. This parses the stream of escape codes and so on
/// from the child process and calls callbacks in the stream handler.
terminal_stream: StreamHandler.Stream,

/// Last time the cursor was reset. This is used to prevent message
/// flooding with cursor resets.
last_cursor_reset: ?std.Io.Timestamp = null,

/// State we have for thread enter. This may be null if we don't need
/// to keep track of any state or if its already been freed.
thread_enter_state: ?*ThreadEnterState = null,

/// Set when a scrollback snapshot was restored, cleared by the first pty
/// byte, which is when it is reported: how many times the primary screen was
/// resized in between (issue #35). A restored screen should reach the shell
/// at the size it was restored at; every resize in between is a reflow of
/// the restored content before anything was written to it, and one of them
/// is what erased the restored prompt in #826. Only the reader thread
/// touches it after `init`.
restored: ?Restored = null,

/// The restored session's end, put back in view after each resize until
/// the person moves the viewport (`scrollback.RestoredTail`, task 1979).
/// Touched under the renderer lock, as the terminal is.
restored_tail: ?scrollback.RestoredTail = null,

pub const Restored = struct {
    /// `PageList.resize_count` of the primary screen just after the restore.
    resize_count: u64,
    cols: terminalpkg.size.CellCountInt,
    rows: terminalpkg.size.CellCountInt,
};

/// The state we need to keep around only until we enter the IO
/// thread. Then we can throw it all away.
const ThreadEnterState = struct {
    arena: ArenaAllocator,

    /// Initial input to send to the subprocess after starting. This
    /// memory is freed once the subprocess start is attempted, even
    /// if it fails, because Exec only starts once.
    input: configpkg.io.RepeatableReadableIO,

    pub fn create(
        alloc: Allocator,
        config: *const configpkg.Config,
    ) !?*ThreadEnterState {
        // If we have no input then we have no thread enter state
        if (config.input.list.items.len == 0) return null;

        // Create our arena allocator
        var arena = ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        const arena_alloc = arena.allocator();

        // Allocate our ThreadEnterState
        const ptr = try arena_alloc.create(ThreadEnterState);

        // Copy the input from the config
        const input = try config.input.cloneParsed(arena_alloc);

        // Return the initialized state
        ptr.* = .{
            .arena = arena,
            .input = input,
        };
        return ptr;
    }

    pub fn destroy(self: *ThreadEnterState) void {
        self.arena.deinit();
    }

    /// Prepare the inputs for use. Allocations happen on the arena.
    pub fn prepareInput(
        self: *ThreadEnterState,
    ) (Allocator.Error || error{InputNotFound})![]const Input {
        const alloc = self.arena.allocator();

        var inputs: std.ArrayList(Input) = try .initCapacity(
            alloc,
            self.input.list.items.len,
        );
        errdefer for (inputs.items) |item| item.deinit();

        for (self.input.list.items) |item| {
            inputs.appendAssumeCapacity(switch (item) {
                .raw => |v| .{ .string = v },
                .path => |path| file: {
                    const f = std.Io.Dir.cwd().openFile(
                        global.io(),
                        path,
                        .{},
                    ) catch |err| {
                        log.warn("failed to open input file={s} err={}", .{
                            path,
                            err,
                        });
                        return error.InputNotFound;
                    };

                    break :file .{ .file = f };
                },
            });
        }

        return inputs.items;
    }

    const Input = union(enum) {
        string: []const u8,
        file: std.Io.File,

        fn deinit(self: Input) void {
            switch (self) {
                .string => {},
                .file => |f| f.close(global.io()),
            }
        }
    };
};

/// The configuration for this IO that is derived from the main
/// configuration. This must be exported so that we don't need to
/// pass around Config pointers which makes memory management a pain.
pub const DerivedConfig = struct {
    arena: ArenaAllocator,

    palette: terminalpkg.color.Palette,
    image_storage_limit: usize,
    cursor_style: terminalpkg.CursorStyle,
    cursor_blink: ?bool,
    cursor_color: ?configpkg.Config.TerminalColor,
    foreground: configpkg.Config.Color,
    background: configpkg.Config.Color,
    osc_color_report_format: configpkg.Config.OSCColorReportFormat,
    clipboard_write: configpkg.ClipboardAccess,
    clipboard_write_limit: usize,
    enquiry_response: []const u8,
    conditional_state: configpkg.ConditionalState,

    /// Poltergeist quiescence sampling. See `poltergeist-watch`.
    poltergeist_watch: bool,
    poltergeist_quiescence_ms: u64,
    poltergeist_repeat_ms: u64,

    /// Whether to write down what this terminal prints. See
    /// `poltergeist-terminal-log`.
    poltergeist_terminal_log: bool,

    /// `project-scrollback-limit-bytes`: the history budget for a capture,
    /// and zero for "neither capture nor restore".
    project_scrollback_limit: u64,

    /// `project-scrollback-autosave-interval` in milliseconds; zero writes
    /// the journal only on close and on an explicit capture.
    project_scrollback_autosave_ms: u64,

    pub fn init(
        alloc_gpa: Allocator,
        config: *const configpkg.Config,
    ) !DerivedConfig {
        var arena = ArenaAllocator.init(alloc_gpa);
        errdefer arena.deinit();
        const alloc = arena.allocator();

        const palette: terminalpkg.color.Palette = palette: {
            if (config.@"palette-generate") generate: {
                if (config.palette.mask.findFirstSet() == null) {
                    // If the user didn't set any values manually, then
                    // we're using the default palette and we don't need
                    // to apply the generation code to it.
                    break :generate;
                }

                break :palette terminalpkg.color.generate256Color(config.palette.value, config.palette.mask, config.background.toTerminalRGB(), config.foreground.toTerminalRGB(), config.@"palette-harmonious");
            }

            break :palette config.palette.value;
        };

        return .{
            .palette = palette,
            .image_storage_limit = config.@"image-storage-limit",
            .cursor_style = config.@"cursor-style",
            .cursor_blink = config.@"cursor-style-blink",
            .cursor_color = config.@"cursor-color",
            .foreground = config.foreground,
            .background = config.background,
            .osc_color_report_format = config.@"osc-color-report-format",
            .clipboard_write = config.@"clipboard-write",
            .clipboard_write_limit = config.@"clipboard-write-limit-bytes".value,
            .enquiry_response = try alloc.dupe(u8, config.@"enquiry-response"),
            .conditional_state = config._conditional_state,

            .poltergeist_watch = config.@"poltergeist-watch",
            .poltergeist_quiescence_ms = config.@"poltergeist-quiescence-after".duration / std.time.ns_per_ms,
            .poltergeist_repeat_ms = config.@"poltergeist-quiescence-repeat".duration / std.time.ns_per_ms,
            .poltergeist_terminal_log = config.@"poltergeist-terminal-log",
            .project_scrollback_limit = config.@"project-scrollback-limit-bytes".value,
            .project_scrollback_autosave_ms = config.@"project-scrollback-autosave-interval".duration / std.time.ns_per_ms,

            // This has to be last so that we copy AFTER the arena allocations
            // above happen (Zig assigns in order).
            .arena = arena,
        };
    }

    pub fn deinit(self: *DerivedConfig) void {
        self.arena.deinit();
    }
};

/// Initialize the termio state.
///
/// This will also start the child process if the termio is configured
/// to run a child process.
pub fn init(self: *Termio, alloc: Allocator, opts: termio.Options) !void {
    // The default terminal modes based on our config.
    const default_modes: terminalpkg.ModePacked = modes: {
        var modes: terminalpkg.ModePacked = .{};

        // Setup our initial grapheme cluster support if enabled. We use a
        // switch to ensure we get a compiler error if more cases are added.
        switch (opts.full_config.@"grapheme-width-method") {
            .unicode => modes.grapheme_cluster = true,
            .legacy => {},
        }

        // Set default cursor blink settings
        modes.cursor_blinking = opts.config.cursor_blink orelse true;

        break :modes modes;
    };

    // Create our terminal
    var term = try terminalpkg.Terminal.init(global.io(), alloc, opts: {
        const grid_size = opts.size.grid();
        break :opts .{
            .cols = grid_size.columns,
            .rows = grid_size.rows,
            .max_scrollback_bytes = opts.full_config.@"scrollback-limit-bytes".optional(),
            .max_scrollback_lines = opts.full_config.@"scrollback-limit-lines".optional(),
            .default_modes = default_modes,
            .default_cursor_style = opts.config.cursor_style,
            .default_cursor_blink = opts.config.cursor_blink,
            .colors = .{
                .background = .init(opts.config.background.toTerminalRGB()),
                .foreground = .init(opts.config.foreground.toTerminalRGB()),
                .cursor = cursor: {
                    const color = opts.config.cursor_color orelse break :cursor .unset;
                    const rgb = color.toTerminalRGB() orelse break :cursor .unset;
                    break :cursor .init(rgb);
                },
                .palette = .default,
            },
            .kitty_image_storage_limit = opts.config.image_storage_limit,
            .kitty_image_loading_limits = .allWithTempDir(global.tmpDirPath()),
        };
    });
    errdefer term.deinit(alloc);

    // The default palette may be an allocator-owned copy, so it is set
    // once the terminal owns its memory and can release it on deinit.
    try term.colors.palette.changeDefault(alloc, opts.config.palette);

    // Setup our terminal size in pixels for certain requests.
    term.width_px = term.cols * opts.size.cell.width;
    term.height_px = term.rows * opts.size.cell.height;

    // Setup our backend.
    var backend = opts.backend;
    backend.initTerminal(&term);

    // Create our stream handler. This points to memory in self so it
    // isn't safe to use until self.* is set.
    const handler: StreamHandler = .{
        .alloc = alloc,
        .termio_mailbox = &self.mailbox,
        .surface_mailbox = opts.surface_mailbox,
        .renderer_state = opts.renderer_state,
        .renderer_wakeup = opts.renderer_wakeup,
        .renderer_mailbox = opts.renderer_mailbox,
        .size = &self.size,
        .terminal = &self.terminal,
        .osc_color_report_format = opts.config.osc_color_report_format,
        .clipboard_write = opts.config.clipboard_write,
        .clipboard_write_limit = opts.config.clipboard_write_limit,
        .enquiry_response = opts.config.enquiry_response,
        .history_token = opts.history_token,
        .history_dir = opts.history_dir,
        .history_filename = opts.history_filename,
    };

    const thread_enter_state = try ThreadEnterState.create(
        alloc,
        opts.full_config,
    );

    self.* = .{
        .alloc = alloc,
        .terminal = term,
        .config = opts.config,
        .renderer_state = opts.renderer_state,
        .renderer_wakeup = opts.renderer_wakeup,
        .renderer_mailbox = opts.renderer_mailbox,
        .surface_mailbox = opts.surface_mailbox,
        .size = opts.size,
        .backend = backend,
        .mailbox = opts.mailbox,
        .terminal_stream = .init(.{
            .allocator = alloc,
            .handler = handler,
        }),
        .thread_enter_state = thread_enter_state,
        .poltergeist_transcript = openTranscript(
            alloc,
            opts.config.poltergeist_terminal_log,
            opts.surface_mailbox.surface.id,
        ),
    };

    // A pane reopened from a project shows what it last showed. Here, before
    // the shell is spawned and before any other thread can see the terminal:
    // restoring is only correct into a terminal nothing has written to yet.
    if (opts.full_config._scrollback_restore) |path| restore: {
        // absence: means it was not reached -- either the pane was not
        // restored from a project, or the feature is on and one of the three
        // lines below says what happened instead.
        if (opts.config.project_scrollback_limit == 0) {
            log.info("scrollback restore skipped, project-scrollback-limit-bytes is 0", .{});
            break :restore;
        }
        switch (scrollback.restore(
            alloc,
            global.io(),
            path,
            &self.terminal,
            &self.terminal_stream,
        )) {
            .missing => log.info("no scrollback snapshot to restore path={s}", .{path}),
            .unreadable => {}, // `restore` has said why and removed the file.
            .restored => |r| {
                log.info(
                    "scrollback restored history_rows={} dropped_continuation={} path={s}",
                    .{ r.history_rows, r.dropped_continuation, path },
                );
                self.restored = .{
                    .resize_count = self.terminal.screens.get(.primary).?.pages.resize_count,
                    .cols = self.terminal.cols,
                    .rows = self.terminal.rows,
                };
                self.restored_tail = scrollback.RestoredTail.init(&self.terminal);
            },
        }
    }
}

/// A pane's journal: where it goes and what has been written there.
pub const ScrollbackJournal = struct {
    path: []u8,
    writer: journalpkg.Writer = .{},

    /// Whether the line saying the journal is really being written has been
    /// logged. A request being queued proves nothing; this line does.
    first_write_logged: bool = false,

    fn deinit(self: *ScrollbackJournal, alloc: Allocator) void {
        alloc.free(self.path);
        self.writer.deinit(alloc);
    }
};

/// Start keeping this terminal's scrollback journaled at `path`, or stop
/// (null). See `scrollback_journal.zig`.
///
/// **While this terminal is already journaling to `path`, setting `path`
/// again changes nothing.** A pane that has just been restored has no
/// journal yet, so the host's call for it is not a repeat: it starts one, and
/// the first write rewrites the file from the restored state.
///
/// Setting another path stops the old journal and **leaves its file where
/// it is**. The host numbers the files -- one per pane for the pane's life --
/// so only the host knows whether the old one is still wanted; and every
/// place core deletes a file is a place that has to be kept to `.snap`
/// paths, so there is one fewer of them here.
pub fn setScrollbackJournal(self: *Termio, path: ?[]const u8) void {
    if (path) |p| if (self.scrollback_journal) |*j| {
        if (std.mem.eql(u8, j.path, p)) return;
    };
    if (self.scrollback_journal) |*j| {
        log.info("scrollback journal stopped path={s}", .{j.path});
        j.deinit(self.alloc);
        self.scrollback_journal = null;
    }
    const p = path orelse return;
    // absence: means it was not reached -- with the feature on, the line
    // below it ("scrollback journal requested") is logged instead.
    if (self.config.project_scrollback_limit == 0) {
        log.info("scrollback journal not started, project-scrollback-limit-bytes is 0 path={s}", .{p});
        return;
    }
    const owned = self.alloc.dupe(u8, p) catch {
        log.warn("scrollback journal not started, out of memory: this pane's scrollback is not being saved path={s}", .{p});
        return;
    };
    self.scrollback_journal = .{ .path = owned };
    self.scrollback_dirty.store(true, .monotonic);
    log.info("scrollback journal requested path={s}; it is being written once \"scrollback journal active\" follows", .{p});
}

/// Write the journal if anything changed since the last write. `final` also
/// flushes it to disk: closing and explicit saves pay for that. The timer
/// flushes only once appends have been off the disk for
/// `scrollback_journal.sync_after_ms` -- and then even with nothing new to
/// write, which is the case that otherwise never flushes (#51).
///
/// Prepared under the renderer lock, written after it is released.
pub fn journalScrollback(self: *Termio, final: bool) void {
    const j = if (self.scrollback_journal) |*p| p else return;
    const io = global.io();
    const now_ms = journalClockMs(io);
    const sync = final or journalpkg.syncDue(&j.writer, now_ms);
    if (!self.scrollback_dirty.swap(false, .acq_rel)) {
        if (!sync or j.writer.unsynced_since_ms == null) return;
        journalpkg.flush(io, &j.writer, j.path) catch |err| {
            log.warn("scrollback journal flush failed, the next write rewrites the file whole where={s} err={}", .{ journalpkg.shortPath(j.path), err });
            self.scrollback_dirty.store(true, .monotonic);
            return;
        };
        log.info("scrollback journal flushed path={s}", .{j.path});
        return;
    }

    var prepared = prepared: {
        self.renderer_state.mutex.lockUncancelable(io);
        defer self.renderer_state.mutex.unlock(io);
        break :prepared journalpkg.prepare(
            self.alloc,
            io,
            &j.writer,
            &self.terminal,
            self.config.project_scrollback_limit,
        ) catch |err| {
            self.scrollback_dirty.store(true, .monotonic);
            log.warn("scrollback journal not written, this pane's scrollback is not saved until the next try path={s} err={}", .{ j.path, err });
            return;
        };
    };
    defer prepared.deinit(self.alloc);
    const mode = @tagName(prepared.mode);
    const bytes = prepared.bytes.len;

    const synced = journalpkg.commit(self.alloc, io, &j.writer, j.path, &prepared, sync, now_ms) catch |err| {
        self.scrollback_dirty.store(true, .monotonic);
        log.warn("scrollback journal write failed, this pane's scrollback is not saved until the next write, which rewrites the file whole where={s} mode={s} final={} err={}", .{ journalpkg.shortPath(j.path), mode, final, err });
        return;
    };

    if (!j.first_write_logged) {
        j.first_write_logged = true;
        log.info("scrollback journal active path={s}", .{j.path});
    }
    // Every write says how much it cost, so the interval can be judged by
    // bytes rather than guessed.
    //
    // `synced` is what happened -- a rewrite is always flushed -- not what was
    // asked for: it once printed `final`, and `mode=restart synced=false`
    // was read as unflushed when it was on the disk (#51).
    log.info("scrollback journal wrote bytes={} mode={s} synced={} path={s}", .{ bytes, mode, synced, j.path });
}

/// The journal's flush clock, in milliseconds. `boot` rather than `awake`:
/// time asleep is time the appends were off the disk too.
fn journalClockMs(io: std.Io) u64 {
    const ms = std.Io.Timestamp.now(io, .boot).toMilliseconds();
    return @intCast(std.math.clamp(ms, 0, std.math.maxInt(i64)));
}

/// Save this terminal's scrollback to `path` for a project, now and flushed:
/// a compacted journal (`scrollback_journal.zig`), the same format the
/// autosave keeps up to date. If this terminal is already journaling to
/// `path`, that journal is rewritten in place.
///
/// With the feature switched off, an old snapshot at `path` is removed
/// instead, so it cannot be restored later as current.
pub fn captureScrollback(self: *Termio, path: []const u8) void {
    const io = global.io();
    const limit = self.config.project_scrollback_limit;
    if (limit == 0) {
        scrollback.deleteFile(io, path);
        return;
    }

    if (self.scrollback_journal) |*j| if (std.mem.eql(u8, j.path, path)) {
        j.writer.invalidate();
        self.scrollback_dirty.store(true, .monotonic);
        self.journalScrollback(true);
        return;
    };

    var writer: journalpkg.Writer = .{};
    defer writer.deinit(self.alloc);
    var prepared = prepared: {
        self.renderer_state.mutex.lockUncancelable(io);
        defer self.renderer_state.mutex.unlock(io);
        break :prepared journalpkg.prepare(self.alloc, io, &writer, &self.terminal, limit) catch |err| {
            log.warn("scrollback capture failed, nothing saved for this pane path={s} err={}", .{ path, err });
            return;
        };
    };
    defer prepared.deinit(self.alloc);
    const bytes = prepared.bytes.len;
    _ = journalpkg.commit(self.alloc, io, &writer, path, &prepared, true, journalClockMs(io)) catch |err| {
        log.warn("scrollback snapshot not written, nothing saved for this pane path={s} err={}", .{ path, err });
        return;
    };
    log.info("scrollback captured bytes={} path={s}", .{ bytes, path });
}

/// Open this terminal's transcript, or answer null and say why.
///
/// Never fatal: a terminal that cannot be written down is still a terminal.
fn openTranscript(
    alloc: Allocator,
    want: bool,
    id: u64,
) ?poltergeist.Transcript {
    if (!want) return null;

    const io = global.io();
    var environ_map = global.environMap() catch return null;
    defer environ_map.deinit();

    const state_dir = internal_os.xdg.state(
        io,
        alloc,
        &environ_map,
        .{ .subdir = "polter" },
    ) catch |err| {
        log.warn("poltergeist: no state directory for the transcript err={}", .{err});
        return null;
    };
    defer alloc.free(state_dir);

    // The title is empty this early -- the shell has not set one yet -- so
    // the readable half of the directory name is added at the first line
    // written. See `Transcript.rename`.
    return poltergeist.Transcript.open(alloc, io, state_dir, id, "") catch |err| {
        log.warn("poltergeist: could not open the transcript err={}", .{err});
        return null;
    };
}

pub fn deinit(self: *Termio) void {
    self.backend.deinit();
    if (self.scrollback_journal) |*j| j.deinit(self.alloc);

    // Before the terminal goes: this is the last chance to write down the
    // rows still on the active screen, and the pin has to be handed back to
    // a page list that still exists.
    if (self.poltergeist_transcript) |*t| {
        t.deinit(self.terminal.screens.get(.primary));
        self.poltergeist_transcript = null;
    }

    self.terminal.deinit(self.alloc);
    self.config.deinit();
    self.mailbox.deinit(self.alloc);

    // Clear any StreamHandler state
    self.terminal_stream.deinit();

    // Clear any initial state if we have it
    if (self.thread_enter_state) |v| v.destroy();
}

pub fn threadEnter(
    self: *Termio,
    thread: *termio.Thread,
    data: *ThreadData,
) !void {
    // Always free our thread enter state when we're done.
    defer if (self.thread_enter_state) |v| {
        v.destroy();
        self.thread_enter_state = null;
    };

    // If we have thread enter state then we're going to validate
    // and set that all up now so that we can error before we actually
    // start the command and pty.
    const inputs: ?[]const ThreadEnterState.Input = if (self.thread_enter_state) |v|
        try v.prepareInput()
    else
        null;
    defer if (inputs) |items| {
        for (items) |input| input.deinit();
    };

    data.* = .{
        .alloc = self.alloc,
        .loop = &thread.loop,
        .renderer_state = self.renderer_state,
        .surface_mailbox = self.surface_mailbox,
        .mailbox = &self.mailbox,
        .backend = undefined, // Backend must replace this on threadEnter
    };

    // Setup our backend
    try self.backend.threadEnter(self.alloc, self, data);
    errdefer {
        if (self.surface_mailbox.surface.managed_cli_key != null) data.loop.stop();
        self.backend.threadExit(data);
    }

    // If we have inputs, then queue them all up.
    for (inputs orelse &.{}) |input| switch (input) {
        .string => |v| self.queueWrite(data, v, false) catch |err| {
            log.warn("failed to queue input string err={}", .{err});
            return error.InputFailed;
        },
        .file => |f| {
            const contents = compat_file.readToEndAlloc(
                f,
                self.alloc,
                10 * 1024 * 1024, // 10 MiB max
            ) catch |err| {
                log.warn("failed to read input file err={}", .{err});
                return error.InputFailed;
            };
            defer self.alloc.free(contents);

            self.queueWrite(data, contents, false) catch |err| {
                log.warn("failed to queue input file err={}", .{err});
                return error.InputFailed;
            };
        },
    };
}

pub fn threadExit(self: *Termio, data: *ThreadData) void {
    self.backend.threadExit(data);
}

/// Send a message to the mailbox. Depending on the mailbox type in use
/// this may process now or it may just enqueue and process later.
///
/// This will also notify the mailbox thread to process the message. If
/// you're sending a lot of messages, it may be more efficient to use
/// the mailbox directly and then call notify separately.
pub fn queueMessage(
    self: *Termio,
    msg: termio.Message,
    mutex: MutexState,
) void {
    self.mailbox.send(msg, switch (mutex) {
        .locked => self.renderer_state.mutex,
        .unlocked => null,
    });
    self.mailbox.notify();
}

/// Queue a write directly to the pty.
///
/// If you're using termio.Thread, this must ONLY be called from the
/// mailbox thread. If you're not on the thread, use queueMessage with
/// mailbox messages instead.
///
/// If you're not using termio.Thread, this is not threadsafe.
pub inline fn queueWrite(
    self: *Termio,
    td: *ThreadData,
    data: []const u8,
    linefeed: bool,
) !void {
    try self.backend.queueWrite(self.alloc, td, data, linefeed);
}

/// Update the configuration.
pub fn changeConfig(self: *Termio, td: *ThreadData, config: *DerivedConfig) !void {
    // The remainder of this function is modifying terminal state or
    // the read thread data, all of which requires holding the renderer
    // state lock.
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    // Deinit our old config. We do this in the lock because the
    // stream handler may be referencing the old config (i.e. enquiry resp)
    self.config.deinit();
    self.config = config.*;

    // Update our stream handler. The stream handler uses the same
    // renderer mutex so this is safe to do despite being executed
    // from another thread.
    self.terminal_stream.handler.changeConfig(&self.config);
    td.backend.changeConfig(&self.config);

    // Update the configuration that we know about.
    //
    // Specific things we don't update:
    //   - command, working-directory: we never restart the underlying
    //   process so we don't care or need to know about these.

    // Update the default palette. A config change must not fail here, so
    // if we can't allocate the copy of the configured palette we fall back
    // to the built-in default, which never allocates.
    self.terminal.colors.palette.changeDefault(
        self.alloc,
        config.palette,
    ) catch |err| {
        log.warn("error changing default palette, using built-in default err={}", .{err});
        self.terminal.colors.palette.resetDefault(self.alloc);
    };
    self.terminal.flags.dirty.palette = true;

    // Update all our other colors
    self.terminal.colors.background.default = config.background.toTerminalRGB();
    self.terminal.colors.foreground.default = config.foreground.toTerminalRGB();
    self.terminal.colors.cursor.default = cursor: {
        const color = config.cursor_color orelse break :cursor null;
        break :cursor color.toTerminalRGB() orelse break :cursor null;
    };

    // Set the image limits
    self.terminal.setKittyGraphicsSizeLimit(self.alloc, config.image_storage_limit);
    self.terminal.setKittyGraphicsLoadingLimits(.allWithTempDir(global.tmpDirPath()));
}

/// Resize the terminal.
pub fn resize(
    self: *Termio,
    td: *ThreadData,
    size: renderer.Size,
) !void {
    self.size = size;
    const grid_size = size.grid();

    // Update the size of our pty.
    try self.backend.resize(grid_size, size.terminal());

    // Enter the critical area that we want to keep small
    {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());

        // A resize can change history in place; the journal rewrites.
        self.scrollback_dirty.store(true, .monotonic);

        // Update the size of our terminal state
        const was_active = self.terminal.screens.get(.primary).?.pages.viewport == .active;
        defer if (self.restored_tail) |tail| if (!tail.resized(&self.terminal, was_active)) {
            tail.deinit(&self.terminal);
            self.restored_tail = null;
        };
        try self.terminal.resize(
            self.alloc,
            .{
                .cols = grid_size.columns,
                .rows = grid_size.rows,
                .cell_size_px = .{
                    .width = self.size.cell.width,
                    .height = self.size.cell.height,
                },
            },
        );

        // If we have size reporting enabled we need to send a report.
        if (self.terminal.modes.get(.in_band_size_reports)) {
            try self.sizeReportLocked(td, .mode_2048);
        }
    }

    // Mail the renderer so that it can update the GPU and re-render
    // **The thirteenth site, and the one that is not like the other twelve.**
    // This runs on the IO thread, not the UI thread, so blocking here does
    // not freeze the window -- it stops the pty being read, which looks like
    // a terminal that has gone quiet rather than one that has gone deaf.
    // Different symptom, same fault, and the note is here so the next reader
    // does not assume the two present alike.
    //
    // The message is a plain value and owns nothing, so a failed delivery
    // needs no release.
    _ = renderer.Thread.send(
        self.renderer_mailbox,
        renderer.Thread.wakerFor(self.renderer_wakeup),
        .{ .resize = size },
    );
    self.renderer_wakeup.notify() catch {};
}

/// Make a size report.
pub fn sizeReport(self: *Termio, td: *ThreadData, style: termio.Message.SizeReport) !void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    try self.sizeReportLocked(td, style);
}

fn sizeReportLocked(self: *Termio, td: *ThreadData, style: termio.Message.SizeReport) !void {
    const grid_size = self.size.grid();
    const report_size: terminalpkg.size_report.Size = .{
        .rows = grid_size.rows,
        .columns = grid_size.columns,
        .cell_width = self.size.cell.width,
        .cell_height = self.size.cell.height,
    };

    // 1024 bytes should be enough for size report since report
    // in columns and pixels.
    var buf: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try terminalpkg.size_report.encode(
        &writer,
        style,
        report_size,
    );

    try self.queueWrite(td, writer.buffered(), false);
}

/// Reset the synchronized output mode. This is usually called by timer
/// expiration from the termio thread.
pub fn resetSynchronizedOutput(self: *Termio) void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    self.terminal.modes.set(.synchronized_output, false);
    self.renderer_wakeup.notify() catch {};
}

/// Clear the screen.
pub fn clearScreen(self: *Termio, td: *ThreadData, history: bool) !void {
    {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());

        // If we're on the alternate screen, we do not clear. Since this is an
        // emulator-level screen clear, this messes up the running programs
        // knowledge of where the cursor is and causes rendering issues. So,
        // for alt screen, we do nothing.
        if (self.terminal.screens.active_key == .alternate) return;

        // Clear our selection
        self.terminal.screens.active.clearSelection();

        // Clear our scrollback
        if (history) self.terminal.eraseDisplay(.scrollback, false);

        // If we're not at a prompt, we just delete above the cursor.
        if (!self.terminal.cursorIsAtPrompt()) {
            if (self.terminal.screens.active.cursor.y > 0) {
                self.terminal.screens.active.eraseActive(
                    self.terminal.screens.active.cursor.y - 1,
                );
            }

            // Clear all Kitty graphics state for this screen. This copies
            // Kitty's behavior when Cmd+K deletes all Kitty graphics. I
            // didn't spend time researching whether it only deletes Kitty
            // graphics that are placed above the cursor or if it deletes
            // all of them. We delete all of them for now but if this behavior
            // isn't fully correct we should fix this later.
            self.terminal.screens.active.kitty_images.delete(
                self.terminal.io(),
                self.terminal.screens.active.alloc,
                &self.terminal,
                .{ .all = true },
            );

            return;
        }

        // At a prompt, we want to first fully clear the screen, and then after
        // send a FF (0x0C) to the shell so that it can repaint the screen.
        // Mark the current row as a not a prompt so we can properly
        // clear the full screen in the next eraseDisplay call.
        // TODO: fix this
        // self.terminal.markSemanticPrompt(.command);
        // assert(!self.terminal.cursorIsAtPrompt());
        self.terminal.eraseDisplay(.complete, false);
    }

    // If we reached here it means we're at a prompt, so we send a form-feed.
    try self.queueWrite(td, &[_]u8{0x0C}, false);
}

/// Scroll the viewport
pub fn scrollViewport(
    self: *Termio,
    scroll: terminalpkg.Terminal.ScrollViewport,
) void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    self.terminal.scrollViewport(scroll);
}

/// Jump the viewport to the prompt.
pub fn jumpToPrompt(self: *Termio, delta: isize) !void {
    {
        self.renderer_state.mutex.lockUncancelable(global.io());
        defer self.renderer_state.mutex.unlock(global.io());
        self.terminal.screens.active.scroll(.{ .delta_prompt = delta });
    }

    try self.renderer_wakeup.notify();
}

/// Called when focus is gained or lost (when focus events are enabled)
pub fn focusGained(self: *Termio, td: *ThreadData, focused: bool) !void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    const focus_event = self.renderer_state.terminal.modes.get(.focus_event);
    self.renderer_state.mutex.unlock(global.io());

    // If we have focus events enabled, we send the focus event.
    if (focus_event) {
        var buf: [terminalpkg.focus.max_encode_size]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        terminalpkg.focus.encode(&writer, if (focused) .gained else .lost) catch |err| {
            log.err("error encoding focus event err={}", .{err});
            return;
        };
        try self.queueWrite(td, writer.buffered(), false);
    }

    // We always notify our backend of focus changes.
    try self.backend.focusGained(td, focused);
}

/// Process output from the pty. This is the manual API that users can
/// call with pty data but it is also called by the read thread when using
/// an exec subprocess.
pub fn processOutput(self: *Termio, buf: []const u8) void {
    // We are modifying terminal state from here on out and we need
    // the lock to grab our read data.
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());
    self.processOutputLocked(buf);
}

/// Tell the transcript that the run of output is over.
///
/// Called by the reader stage when it has no batch left to parse, which is
/// the only signal anywhere that a burst has ended. Without it the tap in
/// `processOutputLocked` records nothing at all for the common shape of a
/// terminal's life -- print a screenful, then wait -- because its rate
/// limit is a leading edge and nothing but a pty read ever calls it. See
/// `Transcript.flush`.
///
/// Cheap when there is nothing to do: the lock is taken for as long as it
/// takes to find that the pin is still where the last flush left it.
pub fn flushTranscript(self: *Termio) void {
    if (self.poltergeist_transcript == null) return;

    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    // `|*t|` and not `orelse`: the flush mutates the transcript's pin and
    // its clock, so it has to reach the field itself rather than a copy of
    // it that is thrown away on the next line.
    if (self.poltergeist_transcript) |*t| {
        const primary = self.terminal.screens.get(.primary) orelse return;
        const now: std.Io.Timestamp = .now(global.io(), .awake);
        t.flush(
            primary,
            self.terminal.getTitle() orelse "",
            @intCast(@divFloor(now.nanoseconds, std.time.ns_per_ms)),
        );
    }
}

/// Tell the transcript that this terminal will never print again.
///
/// Called when the reader stage exits, which happens when the pty hangs
/// up. That is the last moment at which the rows still on the active
/// screen -- which have never scrolled out, and so have never been
/// recorded -- can be written down while anything is still alive to write
/// them. See `Transcript.finish` for why `deinit` was not that moment.
pub fn finishTranscript(self: *Termio) void {
    if (self.poltergeist_transcript == null) return;

    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    if (self.poltergeist_transcript) |*t| {
        const primary = self.terminal.screens.get(.primary) orelse return;
        t.finish(primary, self.terminal.getTitle() orelse "");
    }
}

/// The application is quitting and this terminal will not close (task
/// 2086): write down what closing would have -- the journal's last write,
/// flushed, as `Thread.finishCaptures` makes it, and the last screenful of
/// the transcript, as `finishTranscript` does when the shell ends. On the
/// IO thread, which owns the journal. The process goes on after this, so a
/// line the terminal prints in the moment left is a line the transcript,
/// now closed, does not get; it is the screenful that mattered.
pub fn writeDownBeforeQuit(self: *Termio) void {
    self.journalScrollback(true);
    self.finishTranscript();
}

/// Process output from readdata but the lock is already held.
fn processOutputLocked(self: *Termio, buf: []const u8) void {
    // Count pty output for Poltergeist. This runs on the reader thread while
    // the sampler runs on the writer thread, hence the atomic; it is a plain
    // add on the hot path and is not read unless sampling is on.
    //
    // This is reported to the supervisor alongside the quiescence duration,
    // never used to decide quiescence. A program can redraw itself forever
    // without changing anything on screen, and a screen can change with no
    // pty output at all (scrolling, selection, IME preedit), so neither
    // number substitutes for the other.
    _ = self.poltergeist_bytes.fetchAdd(buf.len, .monotonic);
    self.scrollback_dirty.store(true, .monotonic);

    // Once, at the first pty byte after a restore: the window between the
    // two is where #35's second resize happened, so this is the moment the
    // count has to be read. Zero is the only right answer.
    if (self.restored) |r| {
        self.restored = null;
        const now = self.terminal.screens.get(.primary).?.pages.resize_count;
        log.info("restore: {} resize(s) before the first pty byte, grid {}x{} -> {}x{}", .{
            now - r.resize_count,
            r.cols,
            r.rows,
            self.terminal.cols,
            self.terminal.rows,
        });
    }

    // Schedule a render. We can call this first because we have the lock.
    self.terminal_stream.handler.queueRender() catch unreachable;

    // Whenever a character is typed, we ensure the cursor is in the
    // non-blink state so it is rendered if visible. If we're under
    // HEAVY read load, we don't want to send a ton of these so we
    // use a timer under the covers
    const now = std.Io.Timestamp.now(global.io(), .awake);
    cursor_reset: {
        if (self.last_cursor_reset) |last| {
            if (last.durationTo(now).toMilliseconds() <= 500) {
                break :cursor_reset;
            }
        }

        self.last_cursor_reset = now;
        if (self.renderer_mailbox.push(global.io(), .{
            .reset_cursor_blink = {},
        }, .{ .instant = {} }) == 0) {
            self.renderer_mailbox_drops += 1;
            // absence: means it was not reached -- the first drop always
            // speaks, so no line means nothing was dropped. ⚠️ What that does
            // not cover: the push above only happens when the throttle a few
            // lines up lets it, so a quiet log says nothing about how often
            // the mailbox was full, only that no permitted push found it so.
            if (renderer.shouldReport(self.renderer_mailbox_drops, 64)) {
                log.warn(
                    "[mbox] renderer mailbox full, message dropped kind=reset_cursor_blink drops={d}",
                    .{self.renderer_mailbox_drops},
                );
            }
        }
    }

    // If we have an inspector, we enter SLOW MODE because we need to
    // process a byte at a time alternating between the inspector handler
    // and the termio handler. This is very slow compared to our optimizations
    // below but at least users only pay for it if they're using the inspector.
    if (self.renderer_state.inspector) |insp| {
        for (buf, 0..) |byte, i| {
            insp.recordPtyRead(
                self.alloc,
                &self.terminal,
                buf[i .. i + 1],
            ) catch |err| {
                log.err("error recording pty read in inspector err={}", .{err});
            };

            self.terminal_stream.next(byte);
        }
    } else {
        self.terminal_stream.nextSlice(buf);
    }

    // Put whatever has scrolled off the screen into this terminal's
    // transcript. See `poltergeist-terminal-log`.
    //
    // On the hot path deliberately, and cheap on it deliberately: an
    // ordinary read that is not yet due pays one subtract and one branch,
    // and `now` is the timestamp this function had already taken. What work
    // does happen is proportional to output that was actually committed, so
    // a program redrawing itself forever costs nothing here -- which is the
    // whole reason the committed lines are recorded rather than the bytes.
    if (self.poltergeist_transcript) |*t| transcript: {
        const primary = self.terminal.screens.get(.primary) orelse break :transcript;
        t.note(
            primary,
            self.terminal.getTitle() orelse "",
            @intCast(@divFloor(now.nanoseconds, std.time.ns_per_ms)),
        );
    }

    // If our stream handling caused messages to be sent to the mailbox
    // thread, then we need to wake it up so that it processes them.
    if (self.terminal_stream.handler.termio_messaged) {
        self.terminal_stream.handler.termio_messaged = false;
        self.mailbox.notify();
    }
}

/// Sends a DSR response for the current color scheme to the pty.
/// Record a Kitty clipboard protocol session grant so future requests
/// carrying the password skip the permission prompt.
pub fn kittyClipboardGrant(
    self: *Termio,
    pw: []const u8,
    dir: terminalpkg.kitty.clipboard.Grants.Direction,
) error{OutOfMemory}!void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    try self.terminal_stream.handler.kittyClipboardGrant(pw, dir);
}

pub fn colorSchemeReport(self: *Termio, td: *ThreadData, force: bool) !void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    try self.colorSchemeReportLocked(td, force);
}

pub fn colorSchemeReportLocked(self: *Termio, td: *ThreadData, force: bool) !void {
    if (!force and !self.renderer_state.terminal.modes.get(.report_color_scheme)) {
        return;
    }
    const scheme: terminalpkg.device_status.ColorScheme = switch (self.config.conditional_state.theme) {
        .light => .light,
        .dark => .dark,
    };

    var buf: [terminalpkg.device_status.max_color_scheme_report_encode_size]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try terminalpkg.device_status.encodeColorSchemeReport(&writer, scheme);
    try self.queueWrite(td, writer.buffered(), false);
}

/// Sends a visibility report to the pty. Unforced reports are only sent while
/// DEC mode 2033 is enabled.
pub fn visibilityReport(
    self: *Termio,
    td: *ThreadData,
    visible: bool,
    force: bool,
) !void {
    self.renderer_state.mutex.lockUncancelable(global.io());
    defer self.renderer_state.mutex.unlock(global.io());

    if (!force and !self.renderer_state.terminal.modes.get(.report_visibility)) {
        return;
    }

    var buf: [terminalpkg.device_status.max_visibility_report_encode_size]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try terminalpkg.device_status.encodeVisibilityReport(
        &writer,
        if (visible) .potentially_visible else .not_visible,
    );
    try self.queueWrite(td, writer.buffered(), false);
}

/// ThreadData is the data created and stored in the termio thread
/// when the thread is started and destroyed when the thread is
/// stopped.
///
/// All of the fields in this struct should only be read/written by
/// the termio thread. As such, a lock is not necessary.
pub const ThreadData = struct {
    /// Allocator used for the event data
    alloc: Allocator,

    /// The event loop associated with this thread. This is owned by
    /// the Thread but we have a pointer so we can queue new work to it.
    loop: *xev.Loop,

    /// The shared render state
    renderer_state: *renderer.State,

    /// Mailboxes for different threads
    surface_mailbox: apprt.surface.Mailbox,

    /// Data associated with the backend implementation (i.e. pty/exec state)
    backend: termio.backend.ThreadData,
    mailbox: *termio.Mailbox,

    pub fn deinit(self: *ThreadData) void {
        self.backend.deinit(self.alloc);
        self.* = undefined;
    }
};

/// Get information about the process(es) attached to the backend. Returns
/// `null` if there was an error getting the information or the information is
/// not available on a particular platform.
pub fn getProcessInfo(self: *Termio, comptime info: ProcessInfo) ?ProcessInfo.Type(info) {
    return self.backend.getProcessInfo(info);
}

/// The pid of the process this terminal started (task 1993).
pub fn childPid(self: *const Termio) ?u64 {
    return self.backend.childPid();
}

/// See `backend.Backend.resourceReading`.
pub fn resourceReading(self: *const Termio, alloc: std.mem.Allocator) ?@import("../os/main.zig").job.Reading {
    return self.backend.resourceReading(alloc);
}

/// See `backend.Backend.stopAgent`.
pub fn stopAgent(self: *const Termio, alloc: std.mem.Allocator) ?u32 {
    return self.backend.stopAgent(alloc);
}

/// See `backend.Backend.shellBusy`.
pub fn shellBusy(self: *Termio) ?bool {
    return self.backend.shellBusy();
}
