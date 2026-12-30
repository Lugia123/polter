//! Exec implements the logic for starting and stopping a subprocess with a
//! pty as well as spinning up the necessary read thread to read from the
//! pty and forward it to the Termio instance.
const Exec = @This();

const std = @import("std");
const builtin = @import("builtin");
const assert = @import("../quirks.zig").inlineAssert;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const posix = std.posix;
const global = @import("../global.zig");
const xev = global.xev;
const apprt = @import("../apprt.zig");
const build_config = @import("../build_config.zig");
const configpkg = @import("../config.zig");
const crash = @import("../crash/main.zig");
const fastmem = @import("../fastmem.zig");
const internal_os = @import("../os/main.zig");
const renderer = @import("../renderer.zig");
const shell_integration = @import("shell_integration.zig");
const console_utf8 = @import("console_utf8.zig");
const shell_busy = @import("shell_busy.zig");
const terminal = @import("../terminal/main.zig");
const termio = @import("../termio.zig");
const Command = @import("../Command.zig");
const ManagedLaunch = @import("../poltergeist/WebDebuggerLaunch.zig");
const ptypkg = @import("../pty.zig");
const Pty = ptypkg.Pty;
const EnvMap = std.process.Environ.Map;
const PasswdEntry = internal_os.passwd.Entry;
const windows = internal_os.windows;
const ProcessInfo = @import("../pty.zig").ProcessInfo;
const compat_fd = @import("../lib/compat/fd.zig");

const log = std.log.scoped(.io_exec);

/// The termios poll rate in milliseconds.
const TERMIOS_POLL_MS = 200;

/// If we build with flatpak support then we have to keep track of
/// a potential execution on the host.
const FlatpakHostCommand = if (!build_config.flatpak) struct {
    pub const Completion = struct {};
} else internal_os.FlatpakHostCommand;

/// The subprocess state for our exec backend.
subprocess: Subprocess,
managed_cli_key: ?ManagedLaunch.Key = null,

/// Initialize the exec state without starting the subprocess. Takes
/// ownership of cfg.env on entry, including on error.
pub fn init(
    alloc: Allocator,
    cfg: Config,
) !Exec {
    var subprocess = try Subprocess.init(alloc, cfg);
    errdefer subprocess.deinit();

    return .{ .subprocess = subprocess, .managed_cli_key = cfg.managed_cli_key };
}

pub fn deinit(self: *Exec) void {
    self.subprocess.deinit();
}

/// Call to initialize the terminal state as necessary for this backend.
/// This is called before any termio begins. This should not be called
/// after termio begins because it may put the internal terminal state
/// into a bad state.
pub fn initTerminal(self: *Exec, term: *terminal.Terminal) void {
    // If we have an initial pwd requested by the subprocess, then we
    // set that on the terminal now. This allows rapidly initializing
    // new surfaces to use the proper pwd.
    if (self.subprocess.cwd) |cwd| term.setPwd(cwd) catch |err| {
        log.warn("error setting initial pwd err={}", .{err});
    };

    // Setup our initial grid/screen size from the terminal. This
    // can't fail because the pty should not exist at this point.
    self.resize(.{
        .columns = term.cols,
        .rows = term.rows,
    }, .{
        .width = term.width_px,
        .height = term.height_px,
    }) catch unreachable;
}

pub fn threadEnter(
    self: *Exec,
    alloc: Allocator,
    io: *termio.Termio,
    td: *termio.Termio.ThreadData,
) !void {
    // Reserve a reaping owner before fork. A post-launch wait or kill
    // error must not require spawning a fresh worker during teardown.
    if (comptime builtin.os.tag.isDarwin()) {
        if (self.subprocess.managed_direct) self.subprocess.managed_reaper = try ManagedChildReaper.init();
    }
    errdefer self.subprocess.stop();

    // Start our subprocess
    const rollback = &td.surface_mailbox.surface.managed_tab_rollback;
    const boundary = if (comptime builtin.os.tag.isDarwin())
        if (self.managed_cli_key != null) &rollback.spawn_boundary else null
    else
        null;
    const pty_fds = self.subprocess.start(alloc, boundary) catch |err| {
        // If we specifically got this error then we are in the forked
        // process and our child failed to execute. If we DIDN'T
        // get this specific error then we're in the parent and
        // we need to bubble it up.
        if (err != error.ExecFailedInChild) return err;

        // We're in the child. Nothing more we can do but abnormal exit.
        // The Command will output some additional information.
        std.process.exit(1);
    };

    if (boundary != null and rollback.closing.load(.acquire)) return error.ManagedSpawnClosed;

    if (self.managed_cli_key) |key| {
        // The command still owns its child and no exit waiter is armed.
        // Never capture a PID supplied by the terminal or the sidecar.
        var child = self.subprocess.captureManagedChild();
        defer if (child) |*ref| ref.deinit();
        if (!td.surface_mailbox.surface.app.attachManagedCliProcess(key, &child))
            markManagedCliEnded(td.surface_mailbox, key);
    }

    // Watcher to detect subprocess exit
    var process: ?xev.Process = if (self.subprocess.process) |v| switch (v) {
        .fork_exec => |cmd| try xev.Process.init(
            cmd.pid orelse return error.ProcessNoPid,
        ),

        // If we're executing via Flatpak then we can't do
        // traditional process watching (its implemented
        // as a special case in os/flatpak.zig) since the
        // command is on the host.
        .flatpak => null,
    } else return error.ProcessNotStarted;
    errdefer if (process) |*p| p.deinit();

    // Track our process start time for abnormal exits
    const process_start: std.Io.Timestamp = .now(global.io(), .awake);

    // Create our pipe that we'll use to kill our read thread.
    // pipe[0] is the read end, pipe[1] is the write end.
    const pipe = try internal_os.pipe();
    errdefer closePipeEnd(pipe[0]);
    errdefer closePipeEnd(pipe[1]);

    // Setup our stream so that we can write.
    var stream = xev.Stream.initFd(pty_fds.write);
    errdefer stream.deinit();

    // Start our timer to read termios state changes. This is used
    // to detect things such as when password input is being done
    // so we can render the terminal in a different way.
    var termios_timer = try xev.Timer.init();
    errdefer termios_timer.deinit();

    // Start our read thread
    const read_thread = try std.Thread.spawn(
        .{},
        if (builtin.os.tag == .windows) ReadThread.threadMainWindows else ReadThread.threadMainPosix,
        .{ pty_fds.read, io, pipe[0] },
    );
    read_thread.setName(global.io(), "io-reader") catch {};

    // Setup our threadata backend state to be our own
    td.backend = .{ .exec = .{
        .start = process_start,
        .managed_cli_key = self.managed_cli_key,
        .write_stream = stream,
        .process = process,
        .read_thread = read_thread,
        .read_thread_pipe = pipe[1],
        .read_thread_fd = pty_fds.read,
        .termios_timer = termios_timer,
    } };

    // Start our process watcher. If we have an xev.Process use it.
    if (process) |*p| p.wait(
        td.loop,
        &td.backend.exec.process_wait_c,
        termio.Termio.ThreadData,
        td,
        processExit,
    ) else if (comptime build_config.flatpak) flatpak: {
        switch (self.subprocess.process orelse break :flatpak) {
            // If we're in flatpak and we have a flatpak command
            // then we can run the special flatpak logic for watching.
            .flatpak => |*c| c.waitXev(
                td.loop,
                &td.backend.exec.flatpak_wait_c,
                termio.Termio.ThreadData,
                td,
                flatpakExit,
            ),

            .fork_exec => {},
        }
    }

    // Start our termios timer. We don't support this on Windows.
    // Fundamentally, we could support this on Windows so we're just
    // waiting for someone to implement it.
    if (comptime builtin.os.tag != .windows) {
        termios_timer.run(
            td.loop,
            &td.backend.exec.termios_timer_c,
            TERMIOS_POLL_MS,
            termio.Termio.ThreadData,
            td,
            termiosTimer,
        );
    }
}

/// Close one end of a pipe created by `internal_os.pipe`.
///
/// **On Windows an `fd_t` is a `HANDLE`**, and the C `close`/`write` take a
/// CRT descriptor -- passing a handle to them compiles, returns success, and
/// does nothing to the pipe. That mismatch cost this port a hang (the quit
/// byte that was never delivered) and a handle leak per surface; every place
/// that closes one of these ends goes through here so it cannot cost a third.
fn closePipeEnd(fd: posix.fd_t) void {
    if (comptime builtin.os.tag == .windows) {
        _ = windows.exp.kernel32.CloseHandle(fd);
    } else {
        _ = posix.system.close(fd);
    }
}

pub fn threadExit(self: *Exec, td: *termio.Termio.ThreadData) void {
    assert(td.backend == .exec);
    const exec = &td.backend.exec;

    if (self.managed_cli_key != null) td.surface_mailbox.surface.managed_tab_rollback.closing.store(true, .release);
    if (exec.exited) self.subprocess.externalExit();
    self.subprocess.stop();

    // Quit our read thread after exiting the subprocess so that
    // we don't get stuck waiting for data to stop flowing if it is
    // a particularly noisy process.
    //
    // **POSIX only.** On Windows this wrote a `HANDLE` into a function whose
    // C symbol takes a CRT file descriptor. It returned success and the byte
    // never reached the pipe -- measured: the reader was interrupted, looked
    // at the quit pipe, found nothing, and went back to blocking. A quit
    // signal that reports success and delivers nothing is worse than no quit
    // signal, because the code downstream is written as if it worked.
    if (comptime builtin.os.tag != .windows) {
        if (builtin.os.tag.isDarwin() and self.managed_cli_key != null) {
            closePipeEnd(exec.read_thread_pipe.?);
            exec.read_thread_pipe = null;
        } else {
            switch (posix.errno(posix.system.write(exec.read_thread_pipe.?, "x", 1))) {
                .SUCCESS => {},

                // EPIPE means that our read thread is closed already, which is
                // completely fine since that is what we were trying to achieve.
                .PIPE => {},

                else => |e| log.warn(
                    "error writing to read thread quit pipe err=E{s}",
                    .{@tagName(e)},
                ),
            }
        }
    }

    if (comptime builtin.os.tag == .windows) {
        // **Close the console before joining the reader.**
        //
        // The reader is in a blocking `ReadFile` on the pty's output pipe.
        // That read ends when the pipe has no writers left, and there were
        // two: our own copy of the write end (now closed in `Pty.open`) and
        // the console host's, which lives until the console is closed. Doing
        // it after the join instead -- which is where `Pty.deinit` does it --
        // is a circular wait: the join waits for the read, the read waits for
        // the write end to close, and the close waits for the join.
        //
        // Killing the child is not enough and never was: the child is not the
        // writer, the console host is.
        if (self.subprocess.pty) |*pty| pty.closeConsole() else {
            log.warn("no pty to close; the read thread may not wake", .{});
        }

        // **And then do not wait for end-of-file on its own (#26).**
        stopReaderWindows(exec);
    }

    exec.read_thread.join();
}

/// Get the io-reader out of its blocking `ReadFile` on the pty's output
/// pipe, **whoever else still holds a write end of that pipe** (#26).
///
/// Closing the console is supposed to end the read: the read returns once
/// the pipe has no writers, and the console host was the last one. **That
/// assumption failed on the real machine.** With the host gone, a write end
/// was still alive and the join below hung the main thread for good. The
/// leading hypothesis (issue #26) is that `CreatePseudoConsole` makes an
/// inheritable copy of the write end in *this* process for the length of the
/// call, and any process spawned on another thread in that window -- a
/// plugin, another pane's shell, anything that inherits handles without a
/// `HANDLE_LIST` -- keeps one for as long as it lives. Which process it was
/// cannot be settled from here, and fixing it there would mean fixing every
/// spawn in the process, including ones in DLLs this code does not own. So
/// this side stops depending on it: the reader is woken on purpose.
///
/// `CancelIoEx` on the read handle, which this code once used and deleted:
/// measured on the real machine (38379d241), it returned SUCCESS with a read
/// pending and the read was interrupted. It was deleted because "closing the
/// console ends the read on its own" -- #26 is the case where it does not.
///
/// **The shape, and why each part is there:**
///  * **A short wait first, `step_ms` = 20**, so an ordinary close still
///    ends on end-of-file, with no cancel at all, and the last frame the
///    console writes is read rather than cut off. 20 was picked by hand, not
///    derived from a measurement. What supports it after the fact: three
///    ordinary closes on the Server 2022 test machine with this code, one of
///    them a `surface_free` of 84 ms, all read `0 cancel(s)` (#845). The
///    reader had already reached end-of-file when this wait began or within
///    its first 20 ms; the `surface_free` time is the whole free and is not
///    comparable with this wait.
///    The worry it leaves open: a reader that would reach end-of-file on its
///    own at, say, 30 ms is cancelled at 20 and logged as cancelled. None has
///    been seen. **An ordinary close that logs one or more cancels is that
///    case, and is the reading that should move this number**, to above the
///    time it logged.
///  * Then cancel and wait, **repeated**: a cancel only lands on a read that
///    is pending, and one that arrives while the reader is between reads is
///    lost -- the next `ReadFile` would block again. The reader leaves on
///    `OPERATION_ABORTED` without reading again (`threadMainWindows`).
///  * **Bounded.** Past `give_up_ms` this says so and joins anyway. The
///    point of the bound is that the log then carries a number instead of a
///    silence: `still blocked after N ms` is what a regression looks like.
///  * Every cancel's result is logged. Three earlier rounds in this
///    repository got `CancelIoEx` wrong, and a swallowed return value is how
///    "never woken" and "woken, did not leave" came to look the same.
///  * The final line carries the **measured** time from the start of the wait
///    to the reader's exit, not a count of waits (the first version logged
///    `0 ms` for anything that ended inside the first wait, which read as
///    "immediately" and meant "within 20 ms"). That number is also what shows
///    `step_ms` going stale: ⚠️ **if ordinary closes start to log times near
///    20 ms, or cancels, the machine got slower and the threshold needs
///    moving -- it is not evidence that #26 got more frequent.**
///
/// ⚠️ `CancelSynchronousIo` (by thread rather than by handle) may be the
/// better-documented fit for a synchronous read; it has **not** been
/// measured here, and `CancelIoEx` has.
fn stopReaderWindows(exec: *ThreadData) void {
    const kernel32 = windows.exp.kernel32;
    const WAIT_TIMEOUT: windows.DWORD = 0x102;
    const step_ms: windows.DWORD = 20;
    const give_up_ms: i64 = 2000;

    const reader = exec.read_thread.getHandle();
    const start: std.Io.Timestamp = .now(global.io(), .awake);
    var cancels: u32 = 0;
    while (true) {
        switch (kernel32.WaitForSingleObject(reader, step_ms)) {
            windows.WAIT_OBJECT_0 => break,
            WAIT_TIMEOUT => {},
            else => |r| {
                log.warn("io reader: WaitForSingleObject -> {} err={}; joining", .{ r, windows.GetLastError() });
                return;
            },
        }
        const waited_ms = start.untilNow(global.io(), .awake).toMilliseconds();
        if (waited_ms >= give_up_ms) {
            log.warn(
                "io reader still blocked after {} ms and {} cancel(s); joining anyway",
                .{ waited_ms, cancels },
            );
            return;
        }
        const ok = kernel32.CancelIoEx(exec.read_thread_fd, null);
        cancels += 1;
        // not-gated: at most give_up_ms / step_ms lines, and only on the path
        // that #26 is about -- an ordinary close leaves in the first wait.
        log.info("io reader: CancelIoEx #{} -> {} err={}", .{
            cancels,
            ok,
            if (ok == windows.FALSE) windows.GetLastError() else .SUCCESS,
        });
    }
    log.info("io reader stopped after {} ms, {} cancel(s)", .{
        start.untilNow(global.io(), .awake).toMilliseconds(),
        cancels,
    });
}

pub fn focusGained(
    self: *Exec,
    td: *termio.Termio.ThreadData,
    focused: bool,
) !void {
    _ = self;

    assert(td.backend == .exec);
    const execdata = &td.backend.exec;

    // Windows has no termios, so there is nothing to poll.
    if (comptime builtin.os.tag == .windows) return;

    if (!focused) {
        // Flag the timer to end on the next iteration. This is
        // a lot cheaper than doing full timer cancellation.
        execdata.termios_timer_running = false;
    } else {
        // Always set this to true. There is a race condition if we lose
        // focus and regain focus before the termios timer ticks where
        // if we don't set this unconditionally the timer will end on
        // the next iteration.
        execdata.termios_timer_running = true;

        // If we're focused, we want to start our termios timer. We
        // only do this if it isn't already running. We use the termios
        // callback because that'll trigger an immediate state check AND
        // start the timer.
        if (execdata.termios_timer_c.state() != .active) {
            _ = termiosTimer(td, undefined, undefined, {});
        }
    }
}

pub fn resize(
    self: *Exec,
    grid_size: renderer.GridSize,
    screen_size: renderer.ScreenSize,
) !void {
    return try self.subprocess.resize(grid_size, screen_size);
}

pub fn markManagedCliEnded(mailbox: apprt.surface.Mailbox, key: ManagedLaunch.Key) void {
    if (mailbox.surface.app.markManagedCliEnded(key)) mailbox.app.rt_app.wakeup();
}

fn processExitCommon(td: *termio.Termio.ThreadData, exit_code: u32) void {
    assert(td.backend == .exec);
    const execdata = &td.backend.exec;
    execdata.exited = true;
    if (execdata.managed_cli_key) |key| {
        markManagedCliEnded(td.surface_mailbox, key);
        if (td.surface_mailbox.surface.managed_tab_rollback.closing.load(.acquire)) return;
    }

    // Determine how long the process was running for.
    const runtime_ms: u64 = @max(
        0,
        execdata.start.untilNow(global.io(), .awake).toMilliseconds(),
    );
    log.debug("child process exited status={} runtime={}ms", .{ exit_code, runtime_ms });

    // We always notify the surface immediately that the child has
    // exited and some metadata about the exit.
    postProcessMessage(td, .{ .child_exited = .{
        .exit_code = exit_code,
        .runtime_ms = runtime_ms,
    } });
}

fn postProcessMessage(td: *termio.Termio.ThreadData, msg: apprt.surface.Message) void {
    if (td.backend.exec.managed_cli_key != null) {
        const closing = &td.surface_mailbox.surface.managed_tab_rollback.closing;
        while (!closing.load(.acquire)) {
            if (td.surface_mailbox.push(msg, .{ .ns = 10 * std.time.ns_per_ms }) != 0) return;
        }
    } else _ = td.surface_mailbox.push(msg, .{ .forever = {} });
}

fn processExit(
    td_: ?*termio.Termio.ThreadData,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Process.WaitError!u32,
) xev.CallbackAction {
    const td = td_.?;
    const exit_code = r catch |err| {
        if (td.backend.exec.managed_cli_key == null) unreachable;
        log.err("managed process watcher failed err={}", .{err});
        // Do not mark the child reaped on an error. The stopped loop's
        // teardown probes the original child before any signal or handoff.
        td.loop.stop();
        return .disarm;
    };
    processExitCommon(td, exit_code);
    return .disarm;
}

fn flatpakExit(
    td_: ?*termio.Termio.ThreadData,
    _: *xev.Loop,
    _: *FlatpakHostCommand.Completion,
    r: FlatpakHostCommand.WaitError!u8,
) void {
    const exit_code = r catch unreachable;
    processExitCommon(td_.?, exit_code);
}

fn termiosTimer(
    td_: ?*termio.Termio.ThreadData,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Timer.RunError!void,
) xev.CallbackAction {
    // log.debug("termios timer fired", .{});

    // This should never happen because we guard starting our
    // timer on windows but we want this assertion to fire if
    // we ever do start the timer on windows.
    // TODO: support on windows
    if (comptime builtin.os.tag == .windows) {
        @panic("termios timer not implemented on Windows");
    }

    _ = r catch |err| switch (err) {
        // This is sent when our timer is canceled. That's fine.
        error.Canceled => return .disarm,

        else => {
            log.warn("error in termios timer callback err={}", .{err});
            @panic("crash in termios timer callback");
        },
    };

    const td = td_.?;
    assert(td.backend == .exec);
    const exec = &td.backend.exec;

    // This is kind of hacky but we rebuild a Pty struct to get the
    // termios data.
    const mode: ptypkg.Mode = (Pty{
        .master = exec.read_thread_fd,
        .slave = undefined,
    }).getMode() catch |err| err: {
        log.warn("error getting termios mode err={}", .{err});

        // If we have an error we return the default mode values
        // which are the likely values.
        break :err .{};
    };

    // If the mode changed, then we process it.
    if (!std.meta.eql(mode, exec.termios_mode)) mode_change: {
        log.debug("termios change mode={}", .{mode});
        exec.termios_mode = mode;

        // We assume we're in some sort of password input if we're
        // in canonical mode and not echoing. This is a heuristic.
        const password_input = mode.canonical and !mode.echo;

        // If our password input state changed on the terminal then
        // we notify the surface.
        {
            td.renderer_state.mutex.lockUncancelable(global.io());
            defer td.renderer_state.mutex.unlock(global.io());
            const t = td.renderer_state.terminal;
            if (t.flags.password_input == password_input) {
                break :mode_change;
            }
        }

        // We have to notify the surface that we're in password input.
        // We must block on this because the balanced true/false state
        // of this is critical to apprt behavior.
        postProcessMessage(td, .{ .password_input = password_input });
    }

    // Repeat the timer
    if (exec.termios_timer_running) {
        exec.termios_timer.run(
            td.loop,
            &exec.termios_timer_c,
            TERMIOS_POLL_MS,
            termio.Termio.ThreadData,
            td,
            termiosTimer,
        );
    }

    return .disarm;
}

pub fn queueWrite(
    self: *Exec,
    alloc: Allocator,
    td: *termio.Termio.ThreadData,
    data: []const u8,
    linefeed: bool,
) !void {
    _ = self;
    const exec = &td.backend.exec;

    // If our process is exited then we don't send any more writes.
    if (exec.exited) return;

    // We go through and chunk the data if necessary to fit into
    // our cached buffers that we can queue to the stream.
    var i: usize = 0;
    while (i < data.len) {
        const w = try exec.write_pool.create(alloc);
        w.td = exec;
        const buf = &w.buf;
        const slice = slice: {
            // The maximum end index is either the end of our data or
            // the end of our buffer, whichever is smaller.
            const max = @min(data.len, i + buf.len);

            // Fast
            if (!linefeed) {
                fastmem.copy(u8, buf, data[i..max]);
                const len = max - i;
                i = max;
                break :slice buf[0..len];
            }

            // Slow, have to replace \r with \r\n
            var buf_i: usize = 0;
            while (i < data.len and buf_i < buf.len - 1) {
                const ch = data[i];
                i += 1;

                if (ch != '\r') {
                    buf[buf_i] = ch;
                    buf_i += 1;
                    continue;
                }

                // CRLF
                buf[buf_i] = '\r';
                buf[buf_i + 1] = '\n';
                buf_i += 2;
            }

            break :slice buf[0..buf_i];
        };

        //for (slice) |b| log.warn("write: {x}", .{b});

        exec.write_stream.queueWrite(
            td.loop,
            &exec.write_queue,
            &w.req,
            .{ .slice = slice },
            ThreadData.Write,
            w,
            ttyWrite,
        );
    }
}

fn ttyWrite(
    w_: ?*ThreadData.Write,
    _: *xev.Loop,
    _: *xev.Completion,
    _: xev.Stream,
    _: xev.WriteBuffer,
    r: xev.WriteError!usize,
) xev.CallbackAction {
    const w = w_.?;
    w.td.write_pool.destroy(w);

    const d = r catch |err| {
        log.err("write error: {}", .{err});
        return .disarm;
    };
    _ = d;
    //log.info("WROTE: {d}", .{d});

    return .disarm;
}

/// The thread local data for the exec implementation.
pub const ThreadData = struct {
    /// The state for a single queued pty write. The write request and
    /// the buffer it writes from must both remain pointer-stable until
    /// the write completes, so they're pooled together and checked out
    /// per write.
    pub const Write = struct {
        /// Backpointer to the thread data so the write completion
        /// callback can put this back into the pool.
        td: *ThreadData,

        /// The libxev write request.
        req: xev.WriteRequest,

        /// The buffer for the data being written.
        buf: [64]u8,
    };

    /// Process start time and boolean of whether its already exited.
    start: std.Io.Timestamp,
    exited: bool = false,
    managed_cli_key: ?ManagedLaunch.Key = null,

    /// The data stream is the main IO for the pty.
    write_stream: xev.Stream,

    /// The process watcher
    process: ?xev.Process,

    /// This is the pool of available (unused) write states. If you grab
    /// one from the pool, you must put it back when you're done!
    write_pool: std.heap.MemoryPool(Write) = .empty,

    /// The write queue for the data stream.
    write_queue: xev.WriteQueue = .{},

    /// This is used for both waiting for the process to exit and then
    /// subsequently to wait for the data_stream to close.
    process_wait_c: xev.Completion = .{},

    // The completion specific to Flatpak process waiting. If
    // we aren't compiling with Flatpak support this is zero-sized.
    flatpak_wait_c: FlatpakHostCommand.Completion = .{},

    /// Reader thread state
    read_thread: std.Thread,
    read_thread_pipe: ?posix.fd_t,
    read_thread_fd: posix.fd_t,

    /// The timer to detect termios state changes.
    termios_timer: xev.Timer,
    termios_timer_c: xev.Completion = .{},
    termios_timer_running: bool = true,

    /// The last known termios mode. Used for change detection
    /// to prevent unnecessary locking of expensive mutexes.
    termios_mode: ptypkg.Mode = .{},

    pub fn deinit(self: *ThreadData, alloc: Allocator) void {
        if (self.read_thread_pipe) |fd| closePipeEnd(fd);

        // Clear our write pool. We know we aren't ever going to do
        // any more IO since we stop our data stream below so we can just
        // drop this.
        self.write_pool.deinit(alloc);

        // Stop our process watcher
        if (self.process) |*p| p.deinit();

        // Stop our write stream
        self.write_stream.deinit();

        // Stop our termios timer
        self.termios_timer.deinit();
    }
};

pub const Config = struct {
    command: ?configpkg.Command = null,
    managed_cli_key: ?ManagedLaunch.Key = null,
    /// Consumed by init on success and failure.
    env: EnvMap,
    env_override: configpkg.RepeatableStringMap = .{},
    shell_integration: configpkg.Config.ShellIntegration = .detect,
    shell_integration_features: configpkg.Config.ShellIntegrationFeatures = .{},
    /// `windows-console-utf8`. **No default**, so a caller that forgets it
    /// does not compile, rather than quietly running every console in the
    /// legacy code page (AGENTS.md, item 6).
    console_utf8: bool,
    cursor_blink: ?bool = null,
    working_directory: ?[]const u8 = null,
    resources_dir: ?[]const u8,
    term: []const u8,

    /// The opaque per-pane history handle from a saved project
    /// (`configpkg.Config._history_restore`), or null for an ordinary
    /// pane. Expanded into a shell-specific env var in `Subprocess.init`,
    /// after shell detection, using `history_dir`.
    history_restore: ?[]const u8 = null,

    /// Where this surface's command-history capture file lives
    /// (`CommandHistory.defaultDir`'s return value), needed alongside
    /// `history_restore` to build the full path -- `history_restore` is
    /// just a filename (or, for fish, a session name that doubles as
    /// one), not a path.
    history_dir: ?[]const u8 = null,

    rt_pre_exec_info: Command.RtPreExecInfo,
    rt_post_fork_info: Command.RtPostForkInfo,
};

const ManagedChildStatus = enum { running, reaped, no_child, unknown };
const ManagedChildHandoff = enum { done, probe_before_signal, reap_only };

/// kqueue's process watcher reaps on the owning IO loop. After stopping
/// that loop, WNOHANG=0 pins the direct child PID until our own wait.
/// Unknown wait results never authorize a signal.
fn stopManagedDarwinChild(pid: c_int, sys: anytype) ManagedChildHandoff {
    if (pid <= 0) return .done;
    return switch (sys.probe(pid)) {
        .reaped, .no_child => .done,
        .unknown => .probe_before_signal,
        .running => blk: {
            sys.killChild(pid);
            break :blk switch (sys.probe(pid)) {
                .reaped, .no_child => .done,
                .running, .unknown => .reap_only,
            };
        },
    };
}

const ManagedChildSyscalls = struct {
    fn killChild(_: ManagedChildSyscalls, pid: c_int) void {
        switch (posix.errno(std.c.kill(pid, posix.SIG.KILL))) {
            .SUCCESS, .SRCH => {},
            else => |err| log.err("managed child SIGKILL failed err={}", .{err}),
        }
    }

    fn probe(_: ManagedChildSyscalls, pid: c_int) ManagedChildStatus {
        const rc = posix.system.waitpid(pid, null, std.c.W.NOHANG);
        return switch (posix.errno(rc)) {
            .SUCCESS => if (rc == 0) .running else .reaped,
            .CHILD => .no_child,
            .INTR => .unknown,
            else => |err| blk: {
                log.err("managed child waitpid failed err={}", .{err});
                break :blk .unknown;
            },
        };
    }
};

/// No Surface, App or runtime IO reference survives handoff. The detached
/// worker uses nonblocking waits. It only signals if the original
/// owner made no attempt and a new probe proves child ownership.
const ManagedChildReaper = struct {
    // -1 means the IO owner has not handed off yet. 0 means there is
    // nothing left to reap.
    pid: std.atomic.Value(c_int) = .init(-1),
    read_fd: posix.fd_t,
    write_fd: posix.fd_t,
    needs_signal: bool = false,

    fn init() !*ManagedChildReaper {
        const pipe = try internal_os.pipe();
        errdefer closePipeEnd(pipe[0]);
        errdefer closePipeEnd(pipe[1]);
        const self = try std.heap.page_allocator.create(ManagedChildReaper);
        errdefer std.heap.page_allocator.destroy(self);
        self.* = .{ .read_fd = pipe[0], .write_fd = pipe[1] };
        (try std.Thread.spawn(.{}, run, .{self})).detach();
        return self;
    }

    fn release(self: *ManagedChildReaper, pid: c_int, disposition: ManagedChildHandoff) void {
        const fd = self.write_fd;
        self.needs_signal = disposition == .probe_before_signal;
        self.pid.store(if (disposition == .done) 0 else pid, .release);
        closePipeEnd(fd);
    }

    fn run(self: *ManagedChildReaper) void {
        defer std.heap.page_allocator.destroy(self);
        var no_fds: [0]posix.pollfd = .{};
        var wake = [_]posix.pollfd{.{ .fd = self.read_fd, .events = posix.POLL.IN, .revents = 0 }};
        const pid = while (true) {
            const published = self.pid.load(.acquire);
            if (published >= 0) break published;
            _ = posix.poll(&wake, 100) catch {
                _ = posix.poll(&no_fds, 100) catch {};
            };
        };
        closePipeEnd(self.read_fd);
        if (pid == 0) return;
        const sys: ManagedChildSyscalls = .{};
        var needs_signal = self.needs_signal;
        while (true) {
            switch (sys.probe(pid)) {
                .reaped, .no_child => return,
                .unknown => {},
                .running => if (needs_signal) {
                    sys.killChild(pid);
                    needs_signal = false;
                },
            }
            _ = posix.poll(&no_fds, 100) catch {};
        }
    }
};

test "3928: managed child retains unknown or live wait results without signaling unknown ownership" {
    const Fake = struct {
        initial: ManagedChildStatus,
        final: ManagedChildStatus = .reaped,
        signals: usize = 0,

        fn probe(self: *@This(), _: c_int) ManagedChildStatus {
            return if (self.signals == 0) self.initial else self.final;
        }

        fn killChild(self: *@This(), pid: c_int) void {
            std.debug.assert(pid == 42);
            self.signals += 1;
        }
    };
    var sys: Fake = .{ .initial = .unknown };
    try std.testing.expectEqual(ManagedChildHandoff.probe_before_signal, stopManagedDarwinChild(42, &sys));
    try std.testing.expectEqual(@as(usize, 0), sys.signals);
    sys.initial = .no_child;
    try std.testing.expectEqual(ManagedChildHandoff.done, stopManagedDarwinChild(42, &sys));
    sys.initial = .reaped;
    try std.testing.expectEqual(ManagedChildHandoff.done, stopManagedDarwinChild(42, &sys));
    try std.testing.expectEqual(@as(usize, 0), sys.signals);
    sys.initial = .running;
    sys.final = .running;
    try std.testing.expectEqual(ManagedChildHandoff.done, stopManagedDarwinChild(-42, &sys));
    try std.testing.expectEqual(ManagedChildHandoff.reap_only, stopManagedDarwinChild(42, &sys));
    try std.testing.expectEqual(@as(usize, 1), sys.signals);
}

const Subprocess = struct {
    const c = @import("posix_c");

    arena: std.heap.ArenaAllocator,
    cwd: ?[:0]const u8,
    env: ?EnvMap,
    args: []const [:0]const u8,
    grid_size: renderer.GridSize,
    screen_size: renderer.ScreenSize,
    pty: ?Pty = null,
    process: ?Process = null,
    managed_direct: bool = false,
    managed_reaper: ?*ManagedChildReaper = null,

    rt_pre_exec_info: Command.RtPreExecInfo,
    rt_post_fork_info: Command.RtPostForkInfo,

    /// Union that represents the running process type.
    const Process = union(enum) {
        /// Standard POSIX fork/exec
        fork_exec: Command,

        /// Flatpak DBus command
        flatpak: FlatpakHostCommand,
    };

    const ArgsFormatter = struct {
        args: []const [:0]const u8,

        pub fn format(this: @This(), writer: *std.Io.Writer) std.Io.Writer.Error!void {
            for (this.args, 0..) |a, i| {
                if (i > 0) try writer.writeAll(", ");
                try writer.print("`{s}`", .{a});
            }
        }
    };

    /// Initialize the subprocess. This will NOT start it, this only sets
    /// up the internal state necessary to start it later.
    pub fn init(gpa: Allocator, cfg: Config) !Subprocess {
        // This function owns the map even if validation or argv copying
        // fails. The caller no longer frees its moved value.
        var env = cfg.env;
        errdefer env.deinit();

        // We have a lot of maybe-allocations that all share the same lifetime
        // so use an arena so we don't end up in an accounting nightmare.
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const alloc = arena.allocator();

        // Reject or copy the managed argv before modifying the environment.
        const managed_args = if (cfg.managed_cli_key != null) try managedDirectArgs(alloc, cfg.command) else null;

        // If we have a resources dir then set our env var.
        //
        // Named for us, not for Ghostty: a terminal opened here should tell
        // anything it launches where *Polter's* resources are. Sharing the
        // name meant a Polter launched from a Ghostty terminal -- or the
        // other way round -- silently read the other one's.
        if (cfg.resources_dir) |dir| {
            log.info("found Polter resources dir: {s}", .{dir});
            try env.put("POLTER_RESOURCES_DIR", dir);
        }

        // Set our TERM var. This is a bit complicated because we want to use
        // the ghostty TERM value but we want to only do that if we have
        // ghostty in the TERMINFO database.
        //
        // For now, we just look up a bundled dir but in the future we should
        // also load the terminfo database and look for it.
        if (cfg.resources_dir) |base| {
            try env.put("TERM", cfg.term);
            try env.put("COLORTERM", "truecolor");

            // Assume that the resources directory is adjacent to the terminfo
            // database
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const dir = try std.fmt.bufPrint(&buf, "{s}/terminfo", .{
                std.fs.path.dirname(base) orelse unreachable,
            });
            try env.put("TERMINFO", dir);
        } else {
            if (comptime builtin.target.os.tag.isDarwin()) {
                log.warn("ghostty terminfo not found, using xterm-256color", .{});
                log.warn("the terminfo SHOULD exist on macos, please ensure", .{});
                log.warn("you're using a valid app bundle.", .{});
            }

            try env.put("TERM", "xterm-256color");
            try env.put("COLORTERM", "truecolor");
        }

        // Add our binary to the path if we can find it.
        ghostty_path: {
            // Skip this for flatpak since host cannot reach them
            if ((comptime build_config.flatpak) and
                internal_os.isFlatpak())
            {
                break :ghostty_path;
            }

            var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
            const exe_bin_path = exe_buf[0 .. std.process.executablePath(
                global.io(),
                &exe_buf,
            ) catch |err| {
                log.warn("failed to get ghostty exe path err={}", .{err});
                break :ghostty_path;
            }];
            const exe_dir = std.fs.path.dirname(exe_bin_path) orelse break :ghostty_path;
            log.debug("appending ghostty bin to path dir={s}", .{exe_dir});

            // We always set this so that if the shell overwrites the path
            // scripts still have a way to find the Ghostty binary when
            // running in Ghostty.
            try env.put("GHOSTTY_BIN_DIR", exe_dir);

            // And the binary itself, because its name is not `ghostty`
            // (`src/build/exe_name.zig`). The shell scripts' `ssh` wrapper
            // ran `$GHOSTTY_BIN_DIR/ghostty +ssh`, a file this app does not
            // ship, so turning on `ssh-env` or `ssh-terminfo` broke every
            // `ssh` (task 1776). They use this now and keep the old name
            // only as a fallback.
            try env.put("GHOSTTY_EXE", exe_bin_path);

            // Append if we have a path. We want to append so that ghostty is
            // the last priority in the path. If we don't have a path set
            // then we just set it to the directory of the binary.
            if (env.get("PATH")) |path| {
                // Verify that our path doesn't already contain this entry
                var it = std.mem.tokenizeScalar(u8, path, std.fs.path.delimiter);
                while (it.next()) |entry| {
                    if (std.mem.eql(u8, entry, exe_dir)) break :ghostty_path;
                }

                try env.put(
                    "PATH",
                    try appendEnv(alloc, path, exe_dir),
                );
            } else {
                try env.put("PATH", exe_dir);
            }
        }

        // On macOS, export additional data directories from our
        // application bundle.
        if (comptime builtin.target.os.tag.isDarwin()) darwin: {
            const resources_dir = cfg.resources_dir orelse break :darwin;

            var buf: [std.fs.max_path_bytes]u8 = undefined;

            const xdg_data_dir_key = "XDG_DATA_DIRS";
            if (std.fmt.bufPrint(&buf, "{s}/..", .{resources_dir})) |data_dir| {
                try env.put(
                    xdg_data_dir_key,
                    try appendEnv(
                        alloc,
                        env.get(xdg_data_dir_key) orelse "/usr/local/share:/usr/share",
                        data_dir,
                    ),
                );
            } else |err| {
                log.warn("error building {s}; err={}", .{ xdg_data_dir_key, err });
            }

            const manpath_key = "MANPATH";
            if (std.fmt.bufPrint(&buf, "{s}/../man", .{resources_dir})) |man_dir| {
                // Always append with colon in front, as it mean that if
                // `MANPATH` is empty, then it should be treated as an extra
                // path instead of overriding all paths set by OS.
                try env.put(
                    manpath_key,
                    try appendEnvAlways(
                        alloc,
                        env.get(manpath_key) orelse "",
                        man_dir,
                    ),
                );
            } else |err| {
                log.warn("error building {s}; man pages may not be available; err={}", .{ manpath_key, err });
            }
        }

        // Set environment variables used by some programs (such as neovim) to detect
        // which terminal emulator and version they're running under.
        try env.put("TERM_PROGRAM", "ghostty");
        try env.put("TERM_PROGRAM_VERSION", build_config.version_string);

        // VTE_VERSION is set by gnome-terminal and other VTE-based terminals.
        // We don't want our child processes to think we're running under VTE.
        // This is not apprt-specific, so we do it here.
        _ = env.orderedRemove("VTE_VERSION");

        // Set from inside the `shell:` block below once (if) shell
        // integration actually identifies a shell. Declared out here
        // because the block's own `integration` binding doesn't survive
        // past it, and the history-restore expansion after the block
        // needs to know which shell it's writing an env var for.
        var detected_shell: ?shell_integration.Shell = null;

        // Setup our shell integration, if we can.
        const shell_command: configpkg.Command = if (managed_args) |args| .{ .direct = args } else shell: {
            // **The Windows arm below is unreachable today, and changed
            // anyway.**
            //
            // `Config.finalize` fills `command` in before this runs, so on
            // Windows the `orelse` never fires and that value never reaches a
            // process. Editing only this line would have looked exactly like
            // a fix that did not work.
            //
            // It is changed for two reasons. One rule written two ways reads
            // as a deliberate difference to whoever finds it next. And if
            // `finalize`'s branch is ever removed, this becomes the only
            // default there is -- at which point it had better not be the one
            // shell that shell integration cannot recognise.
            //
            // A bare name rather than the absolute path `finalize` resolves,
            // because there is no environment to resolve one from here.
            const default_shell_command: configpkg.Command =
                cfg.command orelse .{ .shell = switch (builtin.os.tag) {
                    .windows => "powershell.exe",
                    else => "sh",
                } };

            // Always set up shell features (GHOSTTY_SHELL_FEATURES). These are
            // used by both automatic and manual shell integrations.
            try shell_integration.setupFeatures(
                &env,
                cfg.shell_integration_features,
                cfg.cursor_blink orelse true,
            );

            const force: ?shell_integration.Shell = switch (cfg.shell_integration) {
                .none => {
                    // This is a source of confusion for users despite being
                    // opt-in since it results in some Ghostty features not
                    // working. We always want to log it.
                    log.info("shell integration disabled by configuration", .{});
                    break :shell default_shell_command;
                },

                .detect => null,
                .bash => .bash,
                .elvish => .elvish,
                .fish => .fish,
                .nushell => .nushell,
                .powershell => .powershell,
                .zsh => .zsh,
            };

            const dir = cfg.resources_dir orelse {
                log.warn("no resources dir set, shell integration disabled", .{});
                break :shell default_shell_command;
            };

            const integration = try shell_integration.setup(
                alloc,
                dir,
                default_shell_command,
                &env,
                force,
            ) orelse {
                // **The outcome, not a reason.** This line used to say
                // "shell could not be detected", which is one of at least
                // three ways `setup` returns null and was the wrong one for a
                // user whose own `-Command` had (correctly) suppressed the
                // injection: it sent them to check their shell configuration
                // for a fault that was not there. By the time the `null`
                // arrives here the reason is gone, so the reasons are logged
                // where they are known, inside `shell_integration`, and this
                // line reports only what happened.
                log.warn("no automatic shell integration was injected", .{});
                break :shell default_shell_command;
            };

            log.info(
                "shell integration automatically injected shell={}",
                .{integration.shell},
            );

            detected_shell = integration.shell;
            break :shell integration.command;
        };

        // **After the integration, because it depends on it**: PowerShell
        // switches to UTF-8 from inside the integration script, so whether
        // that script was injected decides what can be done (task 1778).
        const command: configpkg.Command = if (managed_args != null) shell_command else if (comptime builtin.os.tag == .windows) utf8: {
            const r = try console_utf8.apply(
                alloc,
                shell_command,
                &env,
                detected_shell,
                cfg.console_utf8,
            );
            // The code page the console would otherwise have had, so a log
            // from a Chinese machine says 936 and the mojibake it would have
            // shown is explained by the same line.
            const k32 = struct {
                extern "kernel32" fn GetOEMCP() callconv(.winapi) u32;
            };
            log.info("{s} (OEM code page {d})", .{ r.outcome.message(), k32.GetOEMCP() });
            break :utf8 r.command;
        } else shell_command;

        // Expand a saved project's opaque history handle into whatever
        // this shell actually uses to restore its own history -- can only
        // happen here, after shell detection above, because the same
        // string means a `HISTFILE` value for one shell and a session
        // name for another. See `configpkg.Config._history_restore`'s
        // doc comment and the windows-port group log (task 531, ~seq 20)
        // for why this can't live any earlier in the pipeline.
        if (cfg.history_restore) |restore| restore: {
            const dir = cfg.history_dir orelse {
                log.warn("history: restore handle given but no history dir, ignoring", .{});
                break :restore;
            };
            const shell = detected_shell orelse {
                log.warn("history: restore handle given but shell was not detected, ignoring", .{});
                break :restore;
            };

            switch (shell) {
                .bash => {
                    // No replay cap here, unlike fish below: bash loads
                    // `HISTFILE` itself, in its own C code, on its own
                    // schedule -- there is no point in this pipeline
                    // where core or a script reads the file and could
                    // choose to cap it. Whatever performance cost a huge
                    // history file has is the shell's own, same as it
                    // always was for a real `.bash_history`.
                    const histfile = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, restore });
                    try env.put("HISTFILE", histfile);
                },

                .zsh => {
                    // zsh gets the same `HISTFILE` as bash *and* a second,
                    // script-side path, because on macOS the environment
                    // variable alone does not survive startup: the
                    // system-wide `/etc/zshrc` Apple ships assigns
                    // `HISTFILE=${ZDOTDIR:-$HOME}/.zsh_history`
                    // unconditionally, before any user rc file and before
                    // zsh reads the history file. A restored pane then
                    // silently showed the user's *global* history on the up
                    // arrow -- the pane's own commands were never lost, they
                    // were never loaded. Verified on macOS 25.5:
                    // `HISTFILE=/tmp/x zsh -i -c 'print $HISTFILE'` prints
                    // `~/.zsh_history`.
                    //
                    // So the zsh integration re-applies it and calls `fc -R`
                    // from `precmd`, which runs after every rc file. That is
                    // the same shape as fish below (a script-side restore
                    // driven by an env var core sets) and for the same class
                    // of reason: the shell's own startup gets the last word
                    // over the environment.
                    //
                    // `HISTFILE` is still set here as well. On systems whose
                    // rc files leave it alone it is what actually restores
                    // the history, and where it is overwritten it costs
                    // nothing.
                    const histfile = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, restore });
                    try env.put("HISTFILE", histfile);
                    try env.put("GHOSTTY_HISTORY_RESTORE_FILE", histfile);
                },

                .fish => {
                    try env.put("fish_history", restore);
                    const restore_file = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, restore });
                    try env.put("GHOSTTY_HISTORY_RESTORE_FILE", restore_file);

                    // The file this points at is never truncated by core
                    // -- capture keeps appending everything, unbounded.
                    // Fish's shell integration script caps how much of it
                    // it *replays* into the named session (most recent
                    // 1000 lines, per W4's measurements: replay time is
                    // superlinear in line count, and a pane that takes a
                    // second to reach its first prompt is a cost every
                    // restore pays, for history depth almost nobody
                    // scrolls back to). If a restored fish pane's ↑ seems
                    // to stop short, that's the replay cap, not lost
                    // history -- the full record is still in this file.
                },

                // No restore mechanism for these yet (task 539 covers
                // PowerShell). Leaving the shell's history untouched is
                // the safe default -- not restoring is a visible gap, a
                // wrong env var could be a silent wrong one.
                .elvish, .nushell, .powershell => {
                    log.warn("history: no restore mechanism for shell={}, ignoring", .{shell});
                },
            }
        }

        // Add the environment variables that override any others.
        {
            var it = cfg.env_override.iterator();
            while (it.next()) |entry| try env.put(
                entry.key_ptr.*,
                entry.value_ptr.*,
            );
        }

        // Build our args list
        const args: []const [:0]const u8 = if (managed_args) |direct| direct else execCommand(
            alloc,
            command,
            internal_os.passwd,
        ) catch |err| switch (err) {
            // If we fail to allocate space for the command we want to
            // execute, we'd still like to try to run something so
            // Ghostty can launch (and maybe the user can debug this further).
            // Realistically, if you're getting OOM, I think other stuff is
            // about to crash, but we can try.
            error.OutOfMemory => oom: {
                log.warn("failed to allocate space for command args, falling back to basic shell", .{});

                // The comptime here is important to ensure the full slice
                // is put into the binary data and not the stack.
                break :oom comptime switch (builtin.os.tag) {
                    .windows => &.{"cmd.exe"},
                    else => &.{"/bin/sh"},
                };
            },

            // This logs on its own, this is a bad error.
            error.SystemError => return err,
        };

        // We have to copy the cwd because there is no guarantee that
        // pointers in full_config remain valid.
        const cwd: ?[:0]u8 = if (cfg.working_directory) |cwd|
            try alloc.dupeZ(u8, cwd)
        else
            null;

        // Propagate the current working directory (CWD) to the shell, enabling
        // the shell to display the current directory name rather than the
        // resolved path for symbolic links. This is important and based
        // on the same behavior in Konsole and Kitty (see the linked issues):
        // https://bugs.kde.org/show_bug.cgi?id=242114
        // https://github.com/kovidgoyal/kitty/issues/1595
        // https://github.com/ghostty-org/ghostty/discussions/7769
        if (cwd) |pwd| try env.put("PWD", pwd);

        return .{
            .arena = arena,
            .env = env,
            .cwd = cwd,
            .args = args,
            .managed_direct = managed_args != null,

            .rt_pre_exec_info = cfg.rt_pre_exec_info,
            .rt_post_fork_info = cfg.rt_post_fork_info,

            // Should be initialized with initTerminal call.
            .grid_size = .{},
            .screen_size = .{ .width = 1, .height = 1 },
        };
    }

    /// Clean up the subprocess. This will stop the subprocess if it is started.
    pub fn deinit(self: *Subprocess) void {
        self.stop();
        if (self.pty) |*pty| pty.deinit();
        if (self.env) |*env| env.deinit();
        self.arena.deinit();
        self.* = undefined;
    }

    fn managedSpawnDirectory(proposed: ?[:0]const u8) ![:0]const u8 {
        const cwd = proposed orelse return error.ManagedCliWorkingDirectoryRequired;
        if (!std.fs.path.isAbsolute(cwd) or std.mem.indexOfScalar(u8, cwd, 0) != null)
            return error.ManagedCliWorkingDirectoryRequired;
        // Check early so an invalid plan fails before allocating a PTY.
        // Command still enforces the final change in the child.
        const io = global.io();
        var dir = try std.Io.Dir.openDirAbsolute(io, cwd, .{});
        defer dir.close(io);
        var inside = try dir.openDir(io, ".", .{});
        inside.close(io);
        return cwd;
    }

    /// Start the subprocess. If the subprocess is already started this
    /// will crash.
    pub fn start(self: *Subprocess, alloc: Allocator, boundary: ?*Command.SpawnBoundary) !struct {
        read: Pty.Fd,
        write: Pty.Fd,
    } {
        assert(self.pty == null and self.process == null);
        const managed_cwd: ?[:0]const u8 = if (self.managed_direct) try managedSpawnDirectory(self.cwd) else null;

        // This function is funny because on POSIX systems it can
        // fail in the forked process. This is flipped to true if
        // we're in an error state in the forked process (child
        // process).
        var in_child: bool = false;

        // Create our pty
        var pty = try Pty.open(.{
            .ws_row = @intCast(self.grid_size.rows),
            .ws_col = @intCast(self.grid_size.columns),
            .ws_xpixel = @intCast(self.screen_size.width),
            .ws_ypixel = @intCast(self.screen_size.height),
        });
        self.pty = pty;
        errdefer if (!in_child) {
            pty.deinit();
            self.pty = null;
        };
        // One parent owner regardless of whether a post-fork hook failed
        // after publishing the child into self.process.
        defer if (comptime builtin.os.tag != .windows) {
            if (!in_child) _ = posix.system.close(pty.slave);
        };
        defer if (!in_child and self.process != null) {
            if (self.env) |*env| {
                env.deinit();
                self.env = null;
            }
        };

        log.debug("starting command command={f}", .{ArgsFormatter{ .args = self.args }});

        // Ordinary terminals may inherit the current directory if their
        // shell-provided OSC 7 directory has gone away.
        const cwd: ?[:0]const u8 = if (managed_cwd) |required| required else if (self.cwd) |proposed| cwd: {
            if ((comptime build_config.flatpak) and internal_os.isFlatpak()) {
                // Flatpak sandboxing prevents access to certain reserved paths
                // regardless of configured permissions. Perform a test spawn
                // to get around this problem
                //
                // https://docs.flatpak.org/en/latest/sandbox-permissions.html#reserved-paths
                log.info("flatpak detected, will use host command to verify cwd access", .{});
                const dev_null = try std.Io.Dir.cwd().openFile(
                    global.io(),
                    "/dev/null",
                    .{ .mode = .read_write },
                );
                defer dev_null.close(global.io());
                var cmd: internal_os.FlatpakHostCommand = .{
                    .argv = &[_][]const u8{
                        "/bin/sh",
                        "-c",
                        ":",
                    },
                    .cwd = proposed,
                    .stdin = dev_null.handle,
                    .stdout = dev_null.handle,
                    .stderr = dev_null.handle,
                };
                _ = cmd.spawn(alloc) catch |err| {
                    log.warn("cannot spawn command at cwd, ignoring: {}", .{err});
                    break :cwd null;
                };
                _ = try cmd.wait();

                break :cwd proposed;
            }

            if (std.Io.Dir.cwd().access(global.io(), proposed, .{})) {
                break :cwd proposed;
            } else |err| {
                log.warn("cannot access cwd, ignoring: {}", .{err});
                break :cwd null;
            }
        } else null;

        // In flatpak, we use the HostCommand to execute our shell.
        if (internal_os.isFlatpak()) flatpak: {
            if (comptime !build_config.flatpak) {
                log.warn("flatpak detected, but flatpak support not built-in", .{});
                break :flatpak;
            }

            // Flatpak command must have a stable pointer.
            self.process = .{ .flatpak = .{
                .argv = self.args,
                .cwd = cwd,
                .env = if (self.env) |*env| env else null,
                .stdin = pty.slave,
                .stdout = pty.slave,
                .stderr = pty.slave,
            } };
            var cmd = &self.process.?.flatpak;
            const pid = try cmd.spawn(alloc);
            errdefer killCommandFlatpak(cmd);

            log.info("started subcommand on host via flatpak API path={s} pid={}", .{
                self.args[0],
                pid,
            });

            return .{
                .read = pty.master,
                .write = pty.master,
            };
        }

        // Build our subcommand
        var cmd: Command = .{
            .path = self.args[0],
            .args = self.args,
            .exact_executable = self.managed_direct,
            .env = if (self.env) |*env| env else null,
            .cwd = cwd,
            .cwd_required = self.managed_direct,
            .spawn_boundary = boundary,
            .stdin = if (builtin.os.tag == .windows) null else .{
                .handle = pty.slave,
                .flags = .{ .nonblocking = false },
            },
            .stdout = if (builtin.os.tag == .windows) null else .{
                .handle = pty.slave,
                .flags = .{ .nonblocking = false },
            },
            .stderr = if (builtin.os.tag == .windows) null else .{
                .handle = pty.slave,
                .flags = .{ .nonblocking = false },
            },
            .pseudo_console = if (builtin.os.tag == .windows) pty.pseudo_console else {},
            .os_pre_exec = switch (comptime builtin.os.tag) {
                .windows => null,
                else => f: {
                    const f = struct {
                        fn callback(cmd: *Command) ?u8 {
                            const sp = cmd.getData(Subprocess) orelse unreachable;
                            sp.childPreExec() catch |err| log.err(
                                "error initializing child: {}",
                                .{err},
                            );
                            return null;
                        }
                    };
                    break :f f.callback;
                },
            },
            .rt_pre_exec = if (comptime @hasDecl(apprt.runtime, "pre_exec")) apprt.runtime.pre_exec.preExec else null,
            .rt_pre_exec_info = self.rt_pre_exec_info,
            .rt_post_fork = if (comptime @hasDecl(apprt.runtime, "post_fork")) apprt.runtime.post_fork.postFork else null,
            .rt_post_fork_info = self.rt_post_fork_info,
            .data = self,
        };

        cmd.start(alloc) catch |err| {
            // We have to do this because start on Windows can't
            // ever return ExecFailedInChild
            const StartError = error{ExecFailedInChild} || @TypeOf(err);
            switch (@as(StartError, err)) {
                // If we fail in our child we need to flag it so our
                // errdefers don't run.
                error.ExecFailedInChild => {
                    in_child = true;
                    return err;
                },

                else => {
                    // A parent post-fork hook may fail after Command has
                    // recorded its child. Keep exact ownership for the
                    // outer IO error cleanup.
                    if (boundary != null and cmd.pid != null) self.process = .{ .fork_exec = cmd };
                    return err;
                },
            }
        };
        errdefer killCommand(&cmd) catch |err| {
            log.warn("error killing command during cleanup err={}", .{err});
        };
        log.info("started subcommand path={s} pid={?}", .{ self.args[0], cmd.pid });

        self.process = .{ .fork_exec = cmd };
        return switch (builtin.os.tag) {
            .windows => .{
                .read = pty.out_pipe,
                .write = pty.in_pipe,
            },

            else => .{
                .read = pty.master,
                .write = pty.master,
            },
        };
    }

    /// This should be called after fork but before exec in the child process.
    /// To repeat: this function RUNS IN THE FORKED CHILD PROCESS before
    /// exec is called; it does NOT run in the main Ghostty process.
    fn childPreExec(self: *Subprocess) !void {
        // Setup our pty
        try self.pty.?.childPreExec();
    }

    /// Called to notify that we exited externally so we can unset our
    /// running state.
    pub fn externalExit(self: *Subprocess) void {
        self.process = null;
    }

    /// Stop and reap the subprocess on the owning thread. Does not close
    /// the PTY. After a managed launch, this runs on the IO worker.
    pub fn stop(self: *Subprocess) void {
        if (comptime builtin.os.tag.isDarwin()) {
            if (self.managed_reaper) |reaper| {
                self.managed_reaper = null;
                const pid = if (self.process) |process| switch (process) {
                    .fork_exec => |cmd| cmd.pid orelse 0,
                    .flatpak => unreachable,
                } else 0;
                self.process = null;
                const disposition = stopManagedDarwinChild(pid, ManagedChildSyscalls{});
                reaper.release(pid, disposition);
                return;
            }
        }
        switch (self.process orelse return) {
            .fork_exec => |*cmd| {
                // Note: this will also wait for the command to exit, so
                // DO NOT call cmd.wait
                killCommand(cmd) catch |err|
                    log.err("error sending SIGHUP to command, may hang: {}", .{err});
            },

            .flatpak => |*cmd| if (comptime build_config.flatpak) {
                killCommandFlatpak(cmd) catch |err|
                    log.err("error sending SIGHUP to command, may hang: {}", .{err});
                _ = cmd.wait() catch |err|
                    log.err("error waiting for command to exit: {}", .{err});
            },
        }

        self.process = null;
    }

    /// Resize the pty subprocess. This is safe to call anytime.
    pub fn resize(
        self: *Subprocess,
        grid_size: renderer.GridSize,
        screen_size: renderer.ScreenSize,
    ) !void {
        self.grid_size = grid_size;
        self.screen_size = screen_size;

        if (self.pty) |*pty| {
            // It is theoretically possible for the grid or screen size to
            // exceed u16, although the terminal in that case isn't very
            // usable. This should be protected upstream but we still clamp
            // in case there is a bad caller which has happened before.
            try pty.setSize(.{
                .ws_row = std.math.cast(u16, grid_size.rows) orelse std.math.maxInt(u16),
                .ws_col = std.math.cast(u16, grid_size.columns) orelse std.math.maxInt(u16),
                .ws_xpixel = std.math.cast(u16, screen_size.width) orelse std.math.maxInt(u16),
                .ws_ypixel = std.math.cast(u16, screen_size.height) orelse std.math.maxInt(u16),
            });
        }
    }

    /// Kill the underlying subprocess. This sends a SIGHUP to the child
    /// process. This also waits for the command to exit and will return the
    /// exit code.
    fn killCommand(command: *Command) !void {
        if (command.pid) |pid| {
            switch (builtin.os.tag) {
                .windows => {
                    // Its whole job, when it has one (task 1993): the shell
                    // and everything it started. Stopping the shell alone left
                    // the rest running after the tab was gone.
                    if (command.job) |job| {
                        defer {
                            internal_os.job.win.close(job);
                            command.job = null;
                        }
                        if (internal_os.job.win.terminate(job)) {
                            _ = try command.wait(false);
                            return;
                        }
                    }
                    if (windows.exp.kernel32.TerminateProcess(pid, 0) == windows.FALSE) {
                        return windows.unexpectedError(windows.GetLastError());
                    }

                    _ = try command.wait(false);
                },

                else => try killPid(pid),
            }
        }
    }

    fn killPid(pid: c.pid_t) !void {
        const pgid = getpgid(pid) orelse return;

        // It is possible to send a killpg between the time that
        // our child process calls setsid but before or simultaneous
        // to calling execve. In this case, the direct child dies
        // but grandchildren survive. To work around this, we loop
        // and repeatedly kill the process group until all
        // descendents are well and truly dead. We will not rest
        // until the entire family tree is obliterated.
        while (true) {
            switch (posix.errno(c.killpg(pgid, c.SIGHUP))) {
                .SUCCESS => log.debug("process group killed pgid={}", .{pgid}),
                else => |err| killpg: {
                    if ((comptime builtin.target.os.tag.isDarwin()) and
                        err == .PERM)
                    {
                        log.debug("killpg failed with EPERM, expected on Darwin and ignoring", .{});
                        break :killpg;
                    }

                    log.warn("error killing process group pgid={} err={}", .{ pgid, err });
                    return error.KillFailed;
                },
            }

            // See Command.zig wait for why we specify WNOHANG.
            // The gist is that it lets us detect when children
            // are still alive without blocking so that we can
            // kill them again.
            const res_pid = while (true) {
                const rc = posix.system.waitpid(pid, null, std.c.W.NOHANG);
                if (posix.errno(rc) == .INTR) continue;
                break rc;
            };
            log.debug("waitpid result={}", .{res_pid});
            if (res_pid != 0) break;
            try std.Io.sleep(global.io(), .fromMilliseconds(10), .awake);
        }
    }

    fn getpgid(pid: c.pid_t) ?c.pid_t {
        // Get our process group ID. Before the child pid calls setsid
        // the pgid will be ours because we forked it. Its possible that
        // we may be calling this before setsid if we are killing a surface
        // VERY quickly after starting it.
        const my_pgid = c.getpgid(0);

        // We loop while pgid == my_pgid. The expectation if we have a valid
        // pid is that setsid will eventually be called because it is the
        // FIRST thing the child process does and as far as I can tell,
        // setsid cannot fail. I'm sure that's not true, but I'd rather
        // have a bug reported than defensively program against it now.
        while (true) {
            const pgid = c.getpgid(pid);
            if (pgid == my_pgid) {
                log.warn("pgid is our own, retrying", .{});
                std.Io.sleep(global.io(), .fromMilliseconds(10), .awake) catch {};
                continue;
            }

            // Don't know why it would be zero but its not a valid pid
            if (pgid == 0) return null;

            // If the pid doesn't exist then... we're done!
            if (pgid == c.ESRCH) return null;

            // If we have an error we're done.
            if (pgid < 0) {
                log.warn("error getting pgid for kill", .{});
                return null;
            }

            return pgid;
        }
    }

    /// Kill the underlying process started via Flatpak host command.
    /// This sends a signal via the Flatpak API.
    fn killCommandFlatpak(command: *FlatpakHostCommand) !void {
        try command.signal(c.SIGHUP, true);
    }

    /// Get information about the process(es) running within the subprocess.
    /// Returns `null` if there was an error getting the information or the
    /// information is not available on a particular platform.
    pub fn getProcessInfo(self: *Subprocess, comptime info: ProcessInfo) ?ProcessInfo.Type(info) {
        const pty = &(self.pty orelse return null);
        return pty.getProcessInfo(info);
    }

    /// The pid of the process this terminal started (on macOS,
    /// `/usr/bin/login`), for accounting its tree (task 1993). Null before
    /// it is started, for a Flatpak host command, and on Windows, where a
    /// pane is accounted by its Job Object instead.
    /// Windows: what the terminal's job holds now (task 1993, `os/job.zig`).
    /// Null elsewhere -- macOS is read by `procscan` -- and before the shell
    /// is started.
    pub fn resourceReading(self: *const Subprocess, alloc: Allocator) ?internal_os.job.Reading {
        if (comptime builtin.os.tag != .windows) return null;
        const p = self.process orelse return null;
        const cmd = switch (p) {
            .fork_exec => |found| found,
            .flatpak => return null,
        };
        const job = cmd.job orelse return null;
        const shell: u32 = if (cmd.pid) |h| internal_os.job.win.pidOf(h) else 0;
        const members = internal_os.job.win.members(alloc, job) catch return null;
        defer alloc.free(members);
        return internal_os.job.summarise(members, shell);
    }

    /// Windows: stop everything in the terminal's job but the shell and the
    /// console host, for the kill line (task 1993). How many were stopped;
    /// null where this is not how a pane is stopped.
    pub fn stopAgent(self: *const Subprocess, alloc: Allocator) ?u32 {
        if (comptime builtin.os.tag != .windows) return null;
        const p = self.process orelse return null;
        const cmd = switch (p) {
            .fork_exec => |found| found,
            .flatpak => return null,
        };
        const job = cmd.job orelse return null;
        const shell = cmd.pid orelse return null;
        const members = internal_os.job.win.members(alloc, job) catch return null;
        defer alloc.free(members);
        const pids = internal_os.job.stoppable(alloc, members, internal_os.job.win.pidOf(shell)) catch return null;
        defer alloc.free(pids);
        return internal_os.job.win.stop(pids);
    }

    fn captureManagedChild(self: *const Subprocess) ?ManagedLaunch.ProcessRef {
        const proc = switch (self.process orelse return null) {
            .fork_exec => |cmd| cmd,
            .flatpak => return null,
        };
        const child = proc.pid orelse return null;
        if (comptime builtin.os.tag == .windows) {
            const k32 = struct {
                extern "kernel32" fn DuplicateHandle(
                    windows.HANDLE,
                    windows.HANDLE,
                    windows.HANDLE,
                    *windows.HANDLE,
                    windows.DWORD,
                    windows.BOOL,
                    windows.DWORD,
                ) callconv(.winapi) windows.BOOL;
            };
            const own_process = windows.exp.kernel32.GetCurrentProcess();
            var duplicate: windows.HANDLE = undefined;
            if (k32.DuplicateHandle(
                own_process,
                child,
                own_process,
                &duplicate,
                0,
                windows.FALSE,
                std.os.windows.DUPLICATE_SAME_ACCESS,
            ) == windows.FALSE) return null;
            var owned: ?windows.HANDLE = duplicate;
            defer if (owned) |handle| {
                _ = windows.exp.kernel32.CloseHandle(handle);
            };
            return ManagedLaunch.ProcessRef.takeWindowsChild(&owned);
        }
        return ManagedLaunch.ProcessRef.capturePosix(@intCast(child));
    }

    pub fn childPid(self: *const Subprocess) ?u64 {
        if (comptime builtin.os.tag == .windows) return null;
        const p = self.process orelse return null;
        return switch (p) {
            .fork_exec => |cmd| if (cmd.pid) |pid| @intCast(pid) else null,
            .flatpak => null,
        };
    }

    /// Whether the shell is running a command, where the shell cannot mark
    /// its prompt and this can be asked of its child processes instead
    /// (#991, `shell_busy`). Null everywhere else -- every POSIX platform,
    /// and every Windows program that is not PowerShell or cmd -- so the
    /// prompt marks answer as they always have.
    pub fn shellBusy(self: *Subprocess) ?bool {
        if (comptime builtin.os.tag != .windows) return null;
        if (self.args.len == 0 or !shell_busy.applies(self.args[0])) return null;
        const p = self.process orelse return null;
        return switch (p) {
            .fork_exec => |cmd| shell_busy.shellBusy(cmd.pid orelse return null),
            .flatpak => null,
        };
    }
};

/// The read thread works with a companion gather thread to form a two-stage
/// pipeline that moves pty output into the terminal:
///
///   io-gather:  read()/poll() the pty into one of a few rotating
///               buffers, batching bulk output.
///   io-reader:  hand each filled buffer to processOutput (terminal
///               lock, VT parse, state update, render scheduling).
///
/// This used to be a single serial loop (and still is on Windows):
///
///   while (true) { blocking_read(); exit_if_eof(); process(); }
///
/// I found on macOS that the kernel tty output queue caps every read
/// on the master at 1 KB no matter how large the read buffer is. This means
/// that producers (e.g. `cat`) stall with the above architecture because
/// there are windows in the `process()` part where we aren't draining
/// the kernel pty fd.
///
/// Instead, having a separate thread gather and drain the kernel pty
/// into a rotating set of preallocated buffers minimizes this stall
/// period to effectively zero: while the io-reader thread parses
/// one batch, the gather thread is draining the kernel queue. There is
/// still stalling (our VT parse is a bottleneck now), but we don't stall
/// between them.
///
/// Interactive latency is preserved: a batch is delivered on the
/// first EAGAIN unless the stream is saturated (>= 1 KiB gathered
/// means the writer filled the kernel queue), in which case we bridge
/// the producer's microsecond refill gaps with a short poll, bounded
/// by a small total budget per batch that is well under a display
/// frame. This means that small outputs that are more typical continue
/// to be interactive.
///
/// We use basic poll/read syscalls here because we are only
/// monitoring two fds and this is still much faster and lower
/// overhead than any async mechanism.
pub const ReadThread = struct {
    /// The number of buffers rotated between the gather and parse
    /// stages. The gather stage can run at most this many batches
    /// ahead of the parse stage before it blocks, which (via the
    /// kernel pty queue) is also what preserves flow control to the
    /// child. Empirically chosen through measurements on an M4 Max.
    /// Less than 4 there are minor slowdowns, above 4 there are no
    /// improvements.
    const buffer_count = 4;

    /// The capacity of each gather buffer. One batch is also the unit
    /// of work the parse stage does per terminal lock acquisition, so
    /// this bounds both gather latency and lock hold time.
    const buffer_capacity = 64 * 1024;

    /// How many gathered bytes mark a stream as saturated. The macOS
    /// kernel tty output queue hands the master at most about 1 KiB
    /// per read, so gathering a full 1 KiB means the writer filled
    /// the queue (a bulk stream worth briefly waiting on), while
    /// anything smaller is an interactive trickle that must be
    /// delivered with no added latency.
    const bridge_threshold = 1024;

    /// How many times an EAGAIN on a saturated stream is retried
    /// with an immediate read before we're willing to sleep in poll.
    /// Basically, a spin retry.
    ///
    /// The writer refills the drained kernel queue within a few
    /// microseconds, while a sleep and wakeup through poll costs
    /// several more. If the gather stage sleeps on every refill gap,
    /// the whole pipeline degenerates to lockstep with the writer at
    /// about 1 KiB per wakeup. A short burst of nonblocking reads
    /// bridges nearly all refill gaps without sleeping. Measured, 8
    /// to 16 retries catches over 90% of the gaps and nearly doubles
    /// the saturated drain rate, and larger values helped little.
    /// The cost is bounded to at most this many extra ~0.5us read
    /// syscalls per gap, and we only spin on streams that already
    /// gathered a full kernel queue, so an idle or interactive
    /// terminal never spins.
    const bridge_spin_max = 16;

    /// How long one bridge poll waits for the writer's next refill
    /// once the spin retries above have failed. If the stream is
    /// quiet for this long the burst is over and we deliver what we
    /// have.
    const bridge_poll_timeout_ms = 1;

    /// The longest one batch may spend bridging refill gaps before it
    /// is delivered regardless. This bounds output latency for
    /// streams that produce just enough to keep bridging. Three
    /// milliseconds is well under one display frame, so batching is
    /// invisible on screen.
    const gather_budget_ns = 3 * std.time.ns_per_ms;

    /// The state shared between the gather and parse stages. This is
    /// a fixed ring of buffers plus the metadata to rotate ownership
    /// between the two threads. A buffer is owned by exactly one
    /// stage at a time, so buffer contents need no locking. Only the
    /// ring metadata is guarded by the mutex.
    const Pipeline = struct {
        mutex: std.Io.Mutex = .init,

        /// Signaled when a batch is published or the gather stage is
        /// done. Waited on by the parse stage.
        batch_ready: std.Io.Condition = .init,

        /// Signaled when a batch has been consumed. Waited on by the
        /// gather stage when all buffers are in flight (backpressure).
        slot_free: std.Io.Condition = .init,

        /// The number of valid bytes in each buffer. Set at publish
        /// time by the gather stage, read by the parse stage.
        lens: [buffer_count]usize = @splat(0),

        /// Ring state: head is the next slot the gather stage fills,
        /// tail is the next slot the parse stage consumes, count is
        /// the number of published, unconsumed batches.
        head: usize = 0,
        tail: usize = 0,
        count: usize = 0,

        /// Set by the gather stage (under the mutex) while it sleeps
        /// in a bridge poll. The parse stage only writes to the idle
        /// pipe when this is set, so an interactive terminal never
        /// pays the pipe syscalls.
        bridging: bool = false,

        /// A self-pipe the parse stage uses to interrupt the gather
        /// stage's bridge poll the moment it runs out of batches.
        /// Bridging a refill gap is only free while the parse stage
        /// is busy; once it goes idle, every additional microsecond
        /// spent bridging is added straight to output latency. The
        /// write end is used by the parse stage, the read end is
        /// polled by the gather stage. -1 when unavailable, in which
        /// case bridge polls are bounded by their timeout only.
        idle_read_fd: posix.fd_t = -1,
        idle_write_fd: posix.fd_t = -1,

        /// Set by the gather stage when the stream is over (quit
        /// signal, EOF, or pty error). The parse stage drains any
        /// remaining batches and then exits.
        done: bool = false,

        /// The buffer storage itself.
        bufs: [buffer_count][buffer_capacity]u8 = undefined,
    };

    fn threadMainPosix(fd: posix.fd_t, io: *termio.Termio, quit: posix.fd_t) void {
        // Always close our end of the pipe when we exit.
        defer _ = posix.system.close(quit);

        // Right now, on Darwin, `std.Thread.setName` can only name the current
        // thread, and we have no way to get the current thread from within it,
        // so instead we use this code to name the thread instead.
        if (builtin.os.tag.isDarwin()) {
            internal_os.macos.pthread_setname_np(&"io-reader".*);
            setQosClass();
        }

        // Setup our crash metadata
        crash.sentry.thread_state = .{
            .type = .io,
            .surface = io.surface_mailbox.surface,
        };
        defer crash.sentry.thread_state = null;

        // Set the fd to non-blocking so the gather stage can drain it
        // in a tight loop and fall back to poll for readiness. The
        // pipeline can't run with a blocking fd (a blocking read
        // would hang the gather stage on a quiet pty), but this also
        // can't realistically fail on a valid pty master.
        if (!setNonblock(fd)) {
            log.err("read thread exiting, pty fd must be non-blocking", .{});
            return;
        }

        // Shared pipeline
        var pipeline: Pipeline = .{};

        // The idle self-pipe (see the Pipeline field docs). If we
        // can't create it we still run correctly, bridge polls are
        // just bounded by their timeout instead of being interrupted
        // when the parse stage goes idle.
        if (compat_fd.pipe2(.{
            .CLOEXEC = true,
            .NONBLOCK = true,
        })) |fds| {
            pipeline.idle_read_fd = fds[0];
            pipeline.idle_write_fd = fds[1];
        } else |err| {
            log.warn("read thread failed to create idle pipe err={}", .{err});
        }
        defer if (pipeline.idle_read_fd >= 0) {
            compat_fd.close(pipeline.idle_read_fd);
            compat_fd.close(pipeline.idle_write_fd);
        };

        const rollback = if (io.surface_mailbox.surface.managed_cli_key != null)
            &io.surface_mailbox.surface.managed_tab_rollback.closing
        else
            null;
        const gather_thread = std.Thread.spawn(
            .{},
            gatherMainPosix,
            .{ fd, quit, &pipeline, rollback },
        ) catch |err| {
            // If we can't spawn a thread the process is already
            // doomed (every surface spawns several), so don't try
            // to limp along.
            log.err("read thread exiting, failed to spawn gather thread err={}", .{err});
            return;
        };
        defer gather_thread.join();
        if (comptime !builtin.os.tag.isDarwin()) {
            gather_thread.setName(global.io(), "io-gather") catch {};
        }

        // This stage is the last thing that will ever hand this terminal
        // any output, so its exit is the moment the transcript's final
        // screenful belongs to -- the pty has hung up. Teardown is too
        // late: with `-e` the process ends at the same instant the window
        // does. See `Termio.finishTranscript`.
        defer io.finishTranscript();

        // This thread is the parse stage. We consume batches in ring
        // order until the gather stage reports the stream is over and
        // the ring is drained.
        while (true) {
            const batch: []const u8 = batch: {
                pipeline.mutex.lockUncancelable(global.io());
                defer pipeline.mutex.unlock(global.io());
                while (pipeline.count == 0) {
                    if (pipeline.done) return;
                    pipeline.batch_ready.waitUncancelable(global.io(), &pipeline.mutex);
                }
                const slot = pipeline.tail;
                break :batch pipeline.bufs[slot][0..pipeline.lens[slot]];
            };

            // The batch buffer is owned by this stage until we advance
            // the tail below, so it is safe to read outside the lock.
            io.processOutput(batch);

            const drained = drained: {
                pipeline.mutex.lockUncancelable(global.io());
                pipeline.tail = (pipeline.tail + 1) % buffer_count;
                pipeline.count -= 1;
                const empty = pipeline.count == 0;
                const wake = empty and
                    pipeline.bridging and
                    pipeline.idle_write_fd >= 0;
                pipeline.mutex.unlock(global.io());
                pipeline.slot_free.signal(global.io());

                // We ran out of batches while the gather stage is
                // bridging a refill gap: interrupt its poll so it
                // delivers what it has instead of sleeping out the
                // timeout while we sit idle.
                if (wake) {
                    _ = posix.system.write(pipeline.idle_write_fd, "i", 1);
                }

                break :drained empty;
            };

            // Batch boundary: hand the renderer state mutex off if
            // the renderer is waiting. See renderer.State.lockDemand.
            io.renderer_state.yieldToDemand(global.io());

            // Out of batches, so this is the end of a run of output: the
            // one moment at which the terminal transcript can be told that
            // there will be no further read to carry its held-back lines
            // to disk. See `Termio.flushTranscript`.
            if (drained) io.flushTranscript();
        }
    }

    /// The gather stage. This drains the pty into rotating buffers,
    /// bridging the kernel queue's refill gaps for saturated streams,
    /// and publishes each batch to the parse stage. This thread owns
    /// all fd monitoring, including the quit fd.
    fn gatherMainPosix(
        fd: posix.fd_t,
        quit: posix.fd_t,
        pipeline: *Pipeline,
        rollback: ?*const std.atomic.Value(bool),
    ) void {
        if (builtin.os.tag.isDarwin()) {
            internal_os.macos.pthread_setname_np(&"io-gather".*);
            setQosClass();
        }

        // However we exit, tell the parse stage the stream is over so
        // it drains the ring and joins us.
        defer {
            pipeline.mutex.lockUncancelable(global.io());
            pipeline.done = true;
            pipeline.mutex.unlock(global.io());
            pipeline.batch_ready.signal(global.io());
        }

        // The fds we poll: data on the pty, our quit notification,
        // and the parse stage's idle wake. The idle fd only
        // participates in bridge polls (the parse stage only writes
        // while we're bridging), so the outer poll slices it off.
        var pollfds: [3]posix.pollfd = .{
            .{ .fd = fd, .events = posix.POLL.IN, .revents = undefined },
            .{ .fd = quit, .events = posix.POLL.IN, .revents = undefined },
            .{ .fd = pipeline.idle_read_fd, .events = posix.POLL.IN, .revents = undefined },
        };

        const quit_events: @FieldType(posix.pollfd, "revents") = if (rollback != null)
            posix.POLL.IN | posix.POLL.HUP
        else
            posix.POLL.IN;

        while (true) {
            if (rollback) |requested| {
                if (requested.load(.acquire)) return;
            }
            // Claim the next free buffer. This blocks only when the
            // parse stage is a full ring behind, which is exactly when
            // we should stop reading and let the kernel queue exert
            // backpressure on the child.
            const buf: *[buffer_capacity]u8 = buf: {
                pipeline.mutex.lockUncancelable(global.io());
                defer pipeline.mutex.unlock(global.io());
                while (pipeline.count == buffer_count) {
                    pipeline.slot_free.waitUncancelable(global.io(), &pipeline.mutex);
                }
                break :buf &pipeline.bufs[pipeline.head];
            };

            var total: usize = 0;
            var bridge_start: ?std.Io.Timestamp = null;
            var spins: usize = 0;
            var fatal = false;

            // Fill the buffer from the pty. For a saturated stream the
            // kernel queue momentarily runs dry while the writer
            // refills it in parallel, so we bridge those gaps with
            // spin retries and a short poll instead of delivering a
            // tiny batch.
            gather: while (total < buffer_capacity) {
                const n = posix.read(
                    fd,
                    buf[total..],
                ) catch |err| switch (err) {
                    error.WouldBlock => {
                        // Anything below the threshold is interactive.
                        if (total < bridge_threshold) break :gather;

                        // The stream is saturated, so we bridge the
                        // gap. First retry the read directly a bounded
                        // number of times, since the refill usually
                        // lands within microseconds.
                        if (spins < bridge_spin_max) {
                            spins += 1;
                            continue :gather;
                        }

                        // Still dry, so we want to sleep in poll for
                        // the next refill, within our latency budget.
                        const now = std.Io.Timestamp.now(global.io(), .awake);
                        if (bridge_start) |start| {
                            if (start.durationTo(now).toNanoseconds() >= gather_budget_ns)
                                break :gather;
                        } else bridge_start = now;

                        // Bridging a refill gap is only free while the
                        // parse stage is busy, since the wait hides
                        // behind parse time. Once the parser is idle,
                        // every microsecond we hold this batch is
                        // added straight to output latency, and for a
                        // request/response producer (a burst ending
                        // in a query, e.g. frame + cursor position
                        // report) the writer is blocked on a reply to
                        // data sitting in this buffer, so a poll here
                        // would always sleep its full timeout. Deliver
                        // now if the parser is idle, and otherwise arm
                        // the idle wake so it can interrupt our poll
                        // the moment that changes.
                        {
                            pipeline.mutex.lockUncancelable(global.io());
                            defer pipeline.mutex.unlock(global.io());
                            if (pipeline.count == 0) break :gather;
                            pipeline.bridging = true;
                        }

                        const r = posix.poll(
                            &pollfds,
                            bridge_poll_timeout_ms,
                        ) catch |poll_err| {
                            clearBridging(pipeline);
                            log.warn("bridge poll failed err={}", .{poll_err});
                            break :gather;
                        };
                        clearBridging(pipeline);

                        // Quiet for a full timeout means the burst
                        // ended.
                        if (r == 0) break :gather;

                        // On a quit signal we deliver what we have
                        // and stop.
                        if (pollfds[1].revents & quit_events != 0) {
                            log.info("read thread got quit signal", .{});
                            fatal = true;
                            break :gather;
                        }

                        // The parse stage went idle: drain the wake
                        // and deliver what we have. The pty may have
                        // data as well, but the next batch can pick
                        // that up; an idle parser means delivery must
                        // not wait.
                        if (pollfds[2].revents & posix.POLL.IN != 0) {
                            var trash: [16]u8 = undefined;
                            while (true) {
                                const drained = posix.read(
                                    pipeline.idle_read_fd,
                                    &trash,
                                ) catch break;
                                if (drained < trash.len) break;
                            }
                            break :gather;
                        }

                        // HUP without IN means no more data is
                        // coming. Deliver and let the outer poll
                        // decide what to do.
                        if (pollfds[0].revents & posix.POLL.IN == 0)
                            break :gather;

                        continue :gather;
                    },

                    // The pty is closed. We're probably gracefully
                    // shutting down.
                    error.NotOpenForReading,
                    error.InputOutput,
                    => {
                        log.info("io gather exiting", .{});
                        fatal = true;
                        break :gather;
                    },

                    else => {
                        log.err("io gather error err={}", .{err});
                        unreachable;
                    },
                };

                // This happens on macOS instead of WouldBlock when the
                // child process dies. Deliver what we have and let the
                // outer poll detect HUP.
                if (n == 0) break :gather;

                total += n;

                // Each refill gap gets a fresh spin budget.
                spins = 0;
            }

            // Publish the batch (if any) to the parse stage and rotate
            // to the next buffer.
            if (total > 0) {
                pipeline.mutex.lockUncancelable(global.io());
                pipeline.lens[pipeline.head] = total;
                pipeline.head = (pipeline.head + 1) % buffer_count;
                pipeline.count += 1;
                pipeline.mutex.unlock(global.io());
                pipeline.batch_ready.signal(global.io());
            }

            if (fatal) return;

            // A full buffer means the stream is still hot, so go
            // claim the next buffer without an intervening poll.
            if (total == buffer_capacity) continue;

            // Wait for data. The idle fd is sliced off: the parse
            // stage only writes to it while we're bridging.
            // Observe managed rollback even if another fork temporarily
            // inherited the quit pipe before its close-on-exec took effect.
            _ = posix.poll(pollfds[0..2], if (rollback != null) 100 else -1) catch |err| {
                log.warn("poll failed on read thread, exiting early err={}", .{err});
                return;
            };

            // If our quit fd is set, we're done.
            if (pollfds[1].revents & quit_events != 0) {
                log.info("read thread got quit signal", .{});
                return;
            }

            // If our pty fd is closed, then we're also done with our
            // read thread.
            if (pollfds[0].revents & posix.POLL.HUP != 0) {
                log.info("pty fd closed, read thread exiting", .{});
                return;
            }
        }
    }

    /// Clears the bridging flag armed before a bridge poll, closing
    /// the window in which the parse stage writes idle wakes.
    fn clearBridging(pipeline: *Pipeline) void {
        pipeline.mutex.lockUncancelable(global.io());
        defer pipeline.mutex.unlock(global.io());
        pipeline.bridging = false;
    }

    /// Sets the QoS class of the calling thread for the read pipeline
    /// (macOS only). Both pipeline threads feed content the user is
    /// actively watching, and at default QoS the scheduler may place
    /// them on efficiency cores with wakeup latencies that are large
    /// compared to the ~10us cadence of the pty producer/consumer
    /// dance. Measured on an M4 Max, this results in a 15% throughput
    /// difference (on the change, not 15% total).
    fn setQosClass() void {
        internal_os.macos.setQosClass(.user_initiated) catch |err| {
            log.warn("error setting QoS class err={}", .{err});
        };
    }

    /// Sets the fd to non-blocking mode. Returns false on failure.
    fn setNonblock(fd: posix.fd_t) bool {
        const flags = posix.system.fcntl(fd, posix.F.GETFL);
        if (flags == -1) {
            log.warn("read thread failed to get flags err=E{s}", .{@tagName(posix.errno(-1))});
            return false;
        }

        switch (posix.errno(posix.system.fcntl(
            fd,
            posix.F.SETFL,
            flags | @as(u32, @bitCast(posix.O{ .NONBLOCK = true })),
        ))) {
            .SUCCESS => {},
            else => |e| {
                log.warn("read thread failed to set flags err=E{s}", .{@tagName(e)});
                return false;
            },
        }
        return true;
    }

    fn threadMainWindows(fd: posix.fd_t, io: *termio.Termio, quit: posix.fd_t) void {
        // Always close our end of the pipe when we exit. See `closePipeEnd`.
        defer closePipeEnd(quit);

        // Setup our crash metadata
        crash.sentry.thread_state = .{
            .type = .io,
            .surface = io.surface_mailbox.surface,
        };
        defer crash.sentry.thread_state = null;

        // The same as the posix stage: this loop ending is the pty hanging
        // up, and so the last moment the final screenful can be recorded.
        defer io.finishTranscript();

        // One loop, not two. The outer loop used to exist so that an aborted
        // read could fall through to a quit-pipe check and then resume
        // reading; that check could never see anything, and the resume is
        // exactly what turned a successful cancel into a permanent block.
        // #26 instrument: when the last read went in and came out, on the
        // same clock as the pty's and the spawns' lines. One line at exit,
        // not one per read -- the read that matters is the one that ended
        // the thread, and how it ended says whether a close would have hung.
        var reads: u64 = 0;
        var read_in: i64 = 0;
        var read_out: i64 = 0;
        // How the last read ended, on the same line: the line before this
        // one may belong to another thread.
        var ended: windows.Win32Error = .SUCCESS;
        defer log.info("io reader exit tid={} handle={} ended={} reads={} last_read_in={} last_read_out={} qpf={}", .{
            std.os.windows.GetCurrentThreadId(),
            @intFromPtr(fd),
            ended,
            reads,
            read_in,
            read_out,
            windows.qpfNow(),
        });

        var buf: [1024]u8 = undefined;
        while (true) {
            var n: windows.DWORD = 0;
            reads += 1;
            read_in = windows.qpcNow();
            const read_ok = windows.exp.kernel32.ReadFile(fd, &buf, buf.len, &n, null);
            read_out = windows.qpcNow();
            if (read_ok == windows.FALSE) {
                const err = windows.GetLastError();
                ended = err;
                switch (err) {
                    // Nothing cancels this read any more (see
                    // `threadExit`), so an abort can only mean somebody
                    // wants this thread gone.
                    .OPERATION_ABORTED => {
                        log.info("io reader aborted; exiting", .{});
                        return;
                    },

                    // **The normal end of a pty**, not an impossible
                    // event: the write ends are gone, because the console
                    // was closed (see `threadExit`) or the host went away.
                    // This arm used to be `unreachable`, which in a
                    // release build is undefined behaviour -- reached by
                    // nothing more exotic than a user typing `exit`.
                    .BROKEN_PIPE, .PIPE_NOT_CONNECTED, .INVALID_HANDLE => {
                        log.info("io reader closing, err={}", .{err});
                        return;
                    },

                    else => {
                        // Still unexpected, but a terminal that logs and
                        // stops is worth more than one with undefined
                        // behaviour in it.
                        log.err("io reader error err={}", .{err});
                        return;
                    },
                }
            }

            @call(.always_inline, termio.Termio.processOutput, .{ io, buf[0..n] });

            // No batch ring here, so every read is the end of a run as
            // far as this loop can tell. Less coalescing than the posix
            // stage gets; the alternative is the transcript recording
            // nothing at all, which is what it did before this existed.
            io.flushTranscript();

            // See threadMainPosix: hand the renderer state mutex
            // off if the renderer is waiting, since this loop
            // would otherwise starve it under heavy output.
            io.renderer_state.yieldToDemand(global.io());
        }
    }
};

/// Builds the argv array for the process we should exec for the
/// configured command. This isn't as straightforward as it seems since
/// we deal with shell-wrapping, macOS login shells, etc.
///
/// The passwdpkg comptime argument is expected to have a single function
/// `get(Allocator)` that returns a passwd entry. This is used by macOS
/// to determine the username and home directory for the login shell.
/// It is unused on other platforms.
///
/// Memory ownership:
///
/// The allocator should be an arena, since the returned value may or
/// may not be allocated and args may or may not be allocated (or copied).
/// Pointers in the return value may point to pointers in the command
/// struct.
/// Split a Windows command string into argv, honouring double quotes.
///
/// **A pure function on purpose.** The behaviour it implements is only
/// reachable on Windows, but the rule it implements -- where a token ends --
/// is not platform-specific in any way that a test needs a Windows machine to
/// observe. Keeping it separate is what lets the tests below run on the
/// machine the port is written on, which for this repository is the
/// difference between a check that runs on every build and one that runs when
/// somebody remembers to boot the test box.
///
/// The rules, deliberately the small subset rather than `CommandLineToArgvW`'s
/// full set:
///
///   - whitespace separates arguments;
///   - a double quote begins a run in which whitespace does not separate, and
///     the next double quote ends it;
///   - the quotes themselves are removed;
///   - a backslash is an ordinary character, **including before a quote**.
///
/// The last one is where this stops short of the Win32 rules, and it is a
/// deliberate stop rather than an oversight: `\\` and `\"` sequences are only
/// meaningful because `CommandLineToArgvW` has to undo what
/// `windowsCreateCommandLine` did, and nothing here is round-tripping through
/// that. Treating a backslash as ordinary is what makes `C:\path\to\x.exe`
/// mean itself. **The re-quoting on the way out is `windowsCreateCommandLine`'s
/// job**, and it does handle the full rules -- so a path with spaces that
/// arrives here as one token leaves `Command.startWindows` correctly quoted.
fn splitWindowsShell(
    alloc: Allocator,
    v: []const u8,
) Allocator.Error![]const [:0]const u8 {
    var args: std.ArrayList([:0]const u8) = .empty;
    defer args.deinit(alloc);

    var cur: std.ArrayList(u8) = .empty;
    defer cur.deinit(alloc);

    var quoted = false;
    var any = false;
    for (v) |ch| {
        switch (ch) {
            '"' => {
                quoted = !quoted;
                // **An empty quoted run is still an argument.** `""` means a
                // literal empty string, and dropping it would shift every
                // argument after it one place left.
                any = true;
            },
            ' ', '\t' => {
                if (quoted) {
                    try cur.append(alloc, ch);
                } else if (any) {
                    try args.append(alloc, try alloc.dupeZ(u8, cur.items));
                    cur.clearRetainingCapacity();
                    any = false;
                }
            },
            else => {
                try cur.append(alloc, ch);
                any = true;
            },
        }
    }
    if (any) try args.append(alloc, try alloc.dupeZ(u8, cur.items));

    return try args.toOwnedSlice(alloc);
}

/// The native managed entry checks this before reserving a surface. Exec
/// checks it again before taking a private copy of argv.
pub fn validateManagedDirect(argv: []const [:0]const u8) !void {
    if (argv.len == 0 or !managedExecutablePath(builtin.os.tag == .windows, argv[0]))
        return error.ManagedCliRequiresDirectCommand;
    for (argv) |arg| {
        if (std.mem.indexOfScalar(u8, arg, 0) != null) return error.ManagedCliRequiresDirectCommand;
    }
    if (internal_os.isFlatpak()) return error.ManagedCliUnavailableInFlatpak;
}

fn managedExecutablePath(is_windows: bool, path: []const u8) bool {
    if (!is_windows) return std.fs.path.isAbsolutePosix(path);
    // Only drive-qualified native .exe paths. In particular reject UNC,
    // device paths, current-drive roots, ADS and Win32-trimmed components.
    if (path.len < 8 or !std.ascii.isAlphabetic(path[0]) or path[1] != ':' or path[2] != '\\')
        return false;
    if (!std.ascii.endsWithIgnoreCase(path, ".exe") or
        std.mem.indexOfAny(u8, path[3..], "/:\"<>|?*") != null)
        return false;
    for (path) |byte| {
        if (byte < 0x20) return false;
    }
    var components = std.mem.splitScalar(u8, path[3..], '\\');
    while (components.next()) |component| {
        if (component.len == 0 or std.mem.endsWith(u8, component, " ") or
            std.mem.endsWith(u8, component, ".") or windowsDeviceComponent(component)) return false;
    }
    return true;
}

fn windowsDeviceComponent(component: []const u8) bool {
    const dot = std.mem.indexOfScalar(u8, component, '.') orelse component.len;
    const stem = std.mem.trimEnd(u8, component[0..dot], " ");
    for ([_][]const u8{ "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$" }) |reserved| {
        if (std.ascii.eqlIgnoreCase(stem, reserved)) return true;
    }
    if (stem.len < 4) return false;
    if (!std.ascii.eqlIgnoreCase(stem[0..3], "COM") and !std.ascii.eqlIgnoreCase(stem[0..3], "LPT")) return false;
    const suffix = stem[3..];
    return (suffix.len == 1 and suffix[0] >= '0' and suffix[0] <= '9') or
        std.mem.eql(u8, suffix, "¹") or std.mem.eql(u8, suffix, "²") or std.mem.eql(u8, suffix, "³");
}

fn managedDirectArgs(alloc: Allocator, command: ?configpkg.Command) ![]const [:0]const u8 {
    const direct = switch (command orelse return error.ManagedCliRequiresDirectCommand) {
        .direct => |args| args,
        .shell => return error.ManagedCliRequiresDirectCommand,
    };
    try validateManagedDirect(direct);
    const owned = try alloc.alloc([:0]const u8, direct.len);
    for (direct, owned) |arg, *out| out.* = try alloc.dupeZ(u8, arg);
    return owned;
}

fn execCommand(
    alloc: Allocator,
    command: configpkg.Command,
    comptime passwdpkg: type,
) (Allocator.Error || error{SystemError})![]const [:0]const u8 {
    // If we're on macOS, we have to use `login(1)` to get all of
    // the proper environment variables set, a login shell, and proper
    // hushlogin behavior.
    if (comptime builtin.target.os.tag.isDarwin()) darwin: {
        const passwd = passwdpkg.get(alloc) catch |err| {
            log.warn("failed to read passwd, not using a login shell err={}", .{err});
            break :darwin;
        };

        const username = passwd.name orelse {
            log.warn("failed to get username, not using a login shell", .{});
            break :darwin;
        };

        const hush = if (passwd.home) |home| hush: {
            var dir = std.Io.Dir.openDirAbsolute(global.io(), home, .{}) catch |err| {
                log.warn(
                    "failed to open home dir, not checking for hushlogin err={}",
                    .{err},
                );
                break :hush false;
            };
            defer dir.close(global.io());

            break :hush if (dir.access(global.io(), ".hushlogin", .{})) true else |_| false;
        } else false;

        // If we made it this far we're going to start building
        // the actual command.
        var args: std.ArrayList([:0]const u8) = try .initCapacity(
            alloc,

            // This capacity is chosen based on what we'd need to
            // execute a shell command (very common). We can/will
            // grow if necessary for a longer command (uncommon).
            9,
        );
        defer args.deinit(alloc);

        // The reason for executing login this way is unclear. This
        // comment will attempt to explain but prepare for a truly
        // unhinged reality.
        //
        // The first major issue is that on macOS, a lot of users
        // put shell configurations in ~/.bash_profile instead of
        // ~/.bashrc (or equivalent for another shell). This file is only
        // loaded for a login shell so macOS users expect all their terminals
        // to be login shells. No other platform behaves this way and its
        // totally braindead but somehow the entire dev community on
        // macOS has cargo culted their way to this reality so we have to
        // do it...
        //
        // To get a login shell, you COULD just prepend argv0 with a `-`
        // but that doesn't fully work because `getlogin()` C API will
        // return the wrong value, SHELL won't be set, and various
        // other login behaviors that macOS users expect.
        //
        // The proper way is to use `login(1)`. But login(1) forces
        // the working directory to change to the home directory,
        // which we may not want. If we specify "-l" then we can avoid
        // this behavior but now the shell isn't a login shell.
        //
        // There is another issue: `login(1)` on macOS 14.3 and earlier
        // checked for ".hushlogin" in the working directory. This means
        // that if we specify "-l" then we won't get hushlogin honored
        // if its in the home directory (which is standard). To get
        // around this, we check for hushlogin ourselves and if present
        // specify the "-q" flag to login(1).
        //
        // So to get all the behaviors we want, we specify "-l" but
        // execute "bash" (which is built-in to macOS). We then use
        // the bash builtin "exec" to replace the process with a login
        // shell ("-l" on exec) with the command we really want.
        //
        // We use "bash" instead of other shells that ship with macOS
        // because as of macOS Sonoma, we found with a microbenchmark
        // that bash can `exec` into the desired command ~2x faster
        // than zsh.
        //
        // To figure out a lot of this logic I read the login.c
        // source code in the OSS distribution Apple provides for
        // macOS.
        //
        // Awesome.
        try args.append(alloc, "/usr/bin/login");
        if (hush) try args.append(alloc, "-q");
        try args.append(alloc, "-flp");
        try args.append(alloc, username);

        switch (command) {
            // Direct args can be passed directly to login, since
            // login uses execvp we don't need to worry about PATH
            // searching.
            .direct => |v| try args.appendSlice(alloc, v),

            .shell => |v| {
                // Use "exec" to replace the bash process with
                // our intended command so we don't have a parent
                // process hanging around.
                const cmd = try std.fmt.allocPrintSentinel(
                    alloc,
                    "exec -l {s}",
                    .{v},
                    0,
                );

                // We execute bash with "--noprofile --norc" so that it doesn't
                // load startup files so that (1) our shell integration doesn't
                // break and (2) user configuration doesn't mess this process
                // up.
                try args.append(alloc, "/bin/bash");
                try args.append(alloc, "--noprofile");
                try args.append(alloc, "--norc");
                try args.append(alloc, "-c");
                try args.append(alloc, cmd);
            },
        }

        return try args.toOwnedSlice(alloc);
    }

    return switch (command) {
        // We need to clone the command since there's no guarantee the config remains valid.
        .direct => (try command.clone(alloc)).direct,

        .shell => |v| shell: {
            var args: std.ArrayList([:0]const u8) = try .initCapacity(alloc, 4);
            defer args.deinit(alloc);

            if (comptime builtin.os.tag == .windows) {
                // On Windows we run the shell value directly rather than
                // wrapping in `cmd.exe /C <shell>`. An intermediate cmd
                // process is wasteful for the common case (`wsl ~`,
                // `pwsh -NoLogo`, etc.) and has visible side effects
                // (extra process in the tree, per-process cmd AutoRun
                // state not reaching the user's actual shell).
                //
                // Values with arguments are split by `splitWindowsShell`,
                // **which honours double quotes**. The comment here used to
                // say they were split on whitespace and that quoting rules
                // were not honoured, and went on:
                //
                //   "So on Windows an argument containing whitespace cannot
                //    be expressed by either form."
                //
                // That was true and it was a wall. A host that wants to run
                // its own executable has no choice about the path: on
                // Windows programs live under `C:\\Program Files`, and the
                // only way to name one is to quote it. `polter-host.exe`
                // launching itself for `+chat` is exactly that case, and it
                // could not be written down at all.
                //
                // The `direct:` form is still split naively in
                // `config/Command.zig`'s `parseCLI`, so it is still not the
                // road the old comment pointed at. This one is.
                //
                // Note we don't free any of the memory below since it is
                // allocated in the arena.
                if (std.mem.indexOfAny(u8, v, " \t") == null) {
                    // No arguments. If the shell is literally "cmd.exe"
                    // (the default), resolve via %COMSPEC% which is the
                    // documented path to the current command processor.
                    // Other values are passed as-is and resolved by
                    // `internal_os.path.expand` in Command.startWindows.
                    const argv0 = if (std.ascii.eqlIgnoreCase(v, "cmd.exe"))
                        global.environ().getAlloc(alloc, "COMSPEC") catch
                            try alloc.dupe(u8, v)
                    else
                        try alloc.dupe(u8, v);
                    try args.append(alloc, try alloc.dupeZ(u8, argv0));
                } else {
                    break :shell try splitWindowsShell(alloc, v);
                }
                break :shell try args.toOwnedSlice(alloc);
            } else {
                // We run our shell wrapped in `/bin/sh` so that we don't have
                // to parse the command line ourselves if it has arguments.
                // Additionally, some environments (NixOS, I found) use /bin/sh
                // to setup some environment variables that are important to
                // have set.
                try args.append(alloc, "/bin/sh");
                if (internal_os.isFlatpak()) try args.append(alloc, "-l");
                try args.append(alloc, "-c");
            }

            try args.append(alloc, v);
            break :shell try args.toOwnedSlice(alloc);
        },
    };
}

/// Append a value to an environment variable such as PATH.
/// The returned value is always allocated so it must be freed.
fn appendEnv(
    alloc: Allocator,
    current: []const u8,
    value: []const u8,
) Allocator.Error![]u8 {
    // If there is no prior value, we return it as-is
    if (current.len == 0) return try alloc.dupe(u8, value);

    // Otherwise we must prefix.
    return try appendEnvAlways(alloc, current, value);
}

/// Always append value to environment, even when it is empty.
/// This is useful because some env vars (like MANPATH) want there
/// to be an empty prefix to preserve existing values.
///
/// The returned value is always allocated so it must be freed.
fn appendEnvAlways(
    alloc: Allocator,
    current: []const u8,
    value: []const u8,
) Allocator.Error![]u8 {
    return try std.fmt.allocPrint(alloc, "{s}{c}{s}", .{
        current,
        std.fs.path.delimiter,
        value,
    });
}

/// Get information about the process(es) running within the backend. Returns
/// `null` if there was an error getting the information or the information is
/// not available on a particular platform.
pub fn getProcessInfo(self: *Exec, comptime info: ProcessInfo) ?ProcessInfo.Type(info) {
    return self.subprocess.getProcessInfo(info);
}

/// See `Subprocess.childPid`.
pub fn childPid(self: *const Exec) ?u64 {
    return self.subprocess.childPid();
}

/// See `Subprocess.resourceReading`.
pub fn resourceReading(self: *const Exec, alloc: Allocator) ?internal_os.job.Reading {
    return self.subprocess.resourceReading(alloc);
}

/// See `Subprocess.stopAgent`.
pub fn stopAgent(self: *const Exec, alloc: Allocator) ?u32 {
    return self.subprocess.stopAgent(alloc);
}

/// See `Subprocess.shellBusy`.
pub fn shellBusy(self: *Exec) ?bool {
    return self.subprocess.shellBusy();
}

test "execCommand darwin: shell command" {
    if (comptime !builtin.os.tag.isDarwin()) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(alloc, .{ .shell = "foo bar baz" }, struct {
        fn get(_: Allocator) !PasswdEntry {
            return .{
                .name = "testuser",
            };
        }
    });

    try testing.expectEqual(8, result.len);
    try testing.expectEqualStrings(result[0], "/usr/bin/login");
    try testing.expectEqualStrings(result[1], "-flp");
    try testing.expectEqualStrings(result[2], "testuser");
    try testing.expectEqualStrings(result[3], "/bin/bash");
    try testing.expectEqualStrings(result[4], "--noprofile");
    try testing.expectEqualStrings(result[5], "--norc");
    try testing.expectEqualStrings(result[6], "-c");
    try testing.expectEqualStrings(result[7], "exec -l foo bar baz");
}

test "execCommand darwin: direct command" {
    if (comptime !builtin.os.tag.isDarwin()) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(alloc, .{ .direct = &.{
        "foo",
        "bar baz",
    } }, struct {
        fn get(_: Allocator) !PasswdEntry {
            return .{
                .name = "testuser",
            };
        }
    });

    try testing.expectEqual(5, result.len);
    try testing.expectEqualStrings(result[0], "/usr/bin/login");
    try testing.expectEqualStrings(result[1], "-flp");
    try testing.expectEqualStrings(result[2], "testuser");
    try testing.expectEqualStrings(result[3], "foo");
    try testing.expectEqualStrings(result[4], "bar baz");
}

test "execCommand: shell command, empty passwd" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(
        alloc,
        .{ .shell = "foo bar baz" },
        struct {
            fn get(_: Allocator) !PasswdEntry {
                // Empty passwd entry means we can't construct a macOS
                // login command and falls back to POSIX behavior.
                return .{};
            }
        },
    );

    try testing.expectEqual(3, result.len);
    try testing.expectEqualStrings(result[0], "/bin/sh");
    try testing.expectEqualStrings(result[1], "-c");
    try testing.expectEqualStrings(result[2], "foo bar baz");
}

test "execCommand: shell command, error passwd" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(
        alloc,
        .{ .shell = "foo bar baz" },
        struct {
            fn get(_: Allocator) !PasswdEntry {
                // Failed passwd entry means we can't construct a macOS
                // login command and falls back to POSIX behavior.
                return error.Fail;
            }
        },
    );

    try testing.expectEqual(3, result.len);
    try testing.expectEqualStrings(result[0], "/bin/sh");
    try testing.expectEqualStrings(result[1], "-c");
    try testing.expectEqualStrings(result[2], "foo bar baz");
}

test "execCommand: direct command, error passwd" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(alloc, .{
        .direct = &.{
            "foo",
            "bar baz",
        },
    }, struct {
        fn get(_: Allocator) !PasswdEntry {
            // Failed passwd entry means we can't construct a macOS
            // login command and falls back to POSIX behavior.
            return error.Fail;
        }
    });

    try testing.expectEqual(2, result.len);
    try testing.expectEqualStrings(result[0], "foo");
    try testing.expectEqualStrings(result[1], "bar baz");
}

test "execCommand: direct command, config freed" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var command_arena = ArenaAllocator.init(testing.allocator);
    const command_alloc = command_arena.allocator();
    const command = try (configpkg.Command{
        .direct = &.{
            "foo",
            "bar baz",
        },
    }).clone(command_alloc);

    const result = try execCommand(alloc, command, struct {
        fn get(_: Allocator) !PasswdEntry {
            // Failed passwd entry means we can't construct a macOS
            // login command and falls back to POSIX behavior.
            return error.Fail;
        }
    });

    command_arena.deinit();

    try testing.expectEqual(2, result.len);
    try testing.expectEqualStrings(result[0], "foo");
    try testing.expectEqualStrings(result[1], "bar baz");
}

test "execCommand windows: bare cmd.exe resolves via COMSPEC" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(alloc, .{ .shell = "cmd.exe" }, struct {
        fn get(_: Allocator) !PasswdEntry {
            return .{};
        }
    });

    try testing.expectEqual(1, result.len);

    // Expect COMSPEC if available, otherwise the documented fallback.
    const expected = testing.environ.getAlloc(alloc, "COMSPEC") catch
        try alloc.dupe(u8, "C:\\Windows\\System32\\cmd.exe");
    try testing.expectEqualStrings(expected, result[0]);
}

test "execCommand windows: bare non-cmd shell is passed through" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(alloc, .{ .shell = "pwsh.exe" }, struct {
        fn get(_: Allocator) !PasswdEntry {
            return .{};
        }
    });

    try testing.expectEqual(1, result.len);
    try testing.expectEqualStrings("pwsh.exe", result[0]);
}

test "execCommand windows: shell with args is split on whitespace" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(alloc, .{ .shell = "wsl ~" }, struct {
        fn get(_: Allocator) !PasswdEntry {
            return .{};
        }
    });

    try testing.expectEqual(2, result.len);
    try testing.expectEqualStrings("wsl", result[0]);
    try testing.expectEqualStrings("~", result[1]);
}

test "execCommand windows: direct command is passed through unchanged" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;

    const testing = std.testing;
    var arena = ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try execCommand(alloc, .{ .direct = &.{
        "C:\\tools\\foo.exe",
        "arg with spaces",
    } }, struct {
        fn get(_: Allocator) !PasswdEntry {
            return .{};
        }
    });

    try testing.expectEqual(2, result.len);
    try testing.expectEqualStrings("C:\\tools\\foo.exe", result[0]);
    try testing.expectEqualStrings("arg with spaces", result[1]);
}

test "splitWindowsShell: a quoted path with spaces is one argument" {
    // **Runs everywhere.** The behaviour is Windows-only; the rule is not,
    // and this repository has already learned what it costs when the only
    // check for a thing lives on the machine nobody has in front of them.
    //
    // This is the case the port actually needs: `polter-host.exe` launching
    // itself for `+chat` from a directory whose name has a space in it, which
    // on Windows is where programs live.
    var arena = ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const out = try splitWindowsShell(
        alloc,
        "\"C:\\Program Files\\Polter\\polter-host.exe\" +chat",
    );
    try std.testing.expectEqual(@as(usize, 2), out.len);
    try std.testing.expectEqualStrings("C:\\Program Files\\Polter\\polter-host.exe", out[0]);
    try std.testing.expectEqualStrings("+chat", out[1]);
}

test "splitWindowsShell: unquoted values still split on whitespace" {
    // The behaviour that was there before, kept. `wsl ~` and `pwsh -NoLogo`
    // are the common case and must not change -- a fix for the quoted path
    // that moved these would be a regression nobody asked for.
    var arena = ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const out = try splitWindowsShell(alloc, "wsl   ~");
    try std.testing.expectEqual(@as(usize, 2), out.len);
    try std.testing.expectEqualStrings("wsl", out[0]);
    try std.testing.expectEqualStrings("~", out[1]);
}

test "splitWindowsShell: backslashes are ordinary, including before a quote" {
    // The deliberate stop short of `CommandLineToArgvW`. A path is full of
    // backslashes and means itself; treating `\\` as an escape would turn
    // `C:\\dir\\` into `C:\dir\` and name a directory that is not there.
    var arena = ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const out = try splitWindowsShell(alloc, "C:\\a\\\\b\\c.exe arg");
    try std.testing.expectEqual(@as(usize, 2), out.len);
    try std.testing.expectEqualStrings("C:\\a\\\\b\\c.exe", out[0]);
    try std.testing.expectEqualStrings("arg", out[1]);
}

test "splitWindowsShell: an empty quoted run is still an argument" {
    // The negative control for the `any` flag. Without it `""` vanishes and
    // every argument after it shifts one place left -- a corruption that
    // looks like the caller passed the wrong thing.
    var arena = ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const out = try splitWindowsShell(alloc, "prog \"\" tail");
    try std.testing.expectEqual(@as(usize, 3), out.len);
    try std.testing.expectEqualStrings("prog", out[0]);
    try std.testing.expectEqualStrings("", out[1]);
    try std.testing.expectEqualStrings("tail", out[2]);
}

test "3928: managed direct spawn never uses a shell command or PATH lookup" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try t.expectError(error.ManagedCliRequiresDirectCommand, managedDirectArgs(alloc, .{ .shell = "claude arg" }));
    try t.expectError(error.ManagedCliRequiresDirectCommand, managedDirectArgs(alloc, .{ .direct = &.{"claude"} }));
    if (internal_os.isFlatpak()) return;
    const absolute: [:0]const u8 = if (builtin.os.tag == .windows) "C:\\tools\\claude.exe" else "/opt/tools/claude";
    const argv = try managedDirectArgs(alloc, .{ .direct = &.{ absolute, "single argument" } });
    try t.expectEqual(@as(usize, 2), argv.len);
    try t.expectEqualStrings(absolute, argv[0]);
    try t.expectEqualStrings("single argument", argv[1]);
}

test "3928: managed exec consumes environment on early and later startup errors" {
    const t = std.testing;
    const launch_key: ManagedLaunch.Key = .{
        .listener_id = @enumFromInt(1),
        .terminal_id = 42,
        .launch_id = @enumFromInt(1),
    };
    inline for (.{ false, true }) |direct| {
        var env = EnvMap.init(t.allocator);
        env.put("MANAGED_ENV_TEST", "owned") catch |err| {
            env.deinit();
            return err;
        };
        const absolute: [:0]const u8 = if (builtin.os.tag == .windows) "C:\\tools\\claude.exe" else "/opt/tools/claude";
        const long_resource_dir = "/" ++ ("x" ** (std.fs.max_path_bytes + 32)) ++ "/resources";
        // The second failure occurs after mutating env when TERMINFO no
        // longer fits. testing.allocator checks both consumed maps for leaks.
        const expected = if (!direct) error.ManagedCliRequiresDirectCommand else if (internal_os.isFlatpak())
            error.ManagedCliUnavailableInFlatpak
        else
            error.NoSpaceLeft;
        try t.expectError(expected, Exec.init(t.allocator, .{
            .command = if (direct) .{ .direct = &.{absolute} } else .{ .shell = "claude" },
            .managed_cli_key = launch_key,
            .env = env,
            .console_utf8 = false,
            .resources_dir = long_resource_dir,
            .term = "xterm-256color",
            .rt_pre_exec_info = undefined,
            .rt_post_fork_info = undefined,
        }));
    }
}

test "3928: managed Windows executable must be a drive-qualified native path" {
    const t = std.testing;
    try t.expect(managedExecutablePath(true, "C:\\Program Files\\Claude\\claude.EXE"));
    for ([_][]const u8{
        "\\tools\\claude.exe",
        "C:claude.exe",
        "\\\\host\\share\\claude.exe",
        "\\\\?\\C:\\claude.exe",
        "C:\\tools\\..\\claude.exe",
        "C:\\tools \\claude.exe",
        "C:\\tools\\claude:alt.exe",
        "C:\\tools\\claude.cmd",
        "C:\\tools\\NUL.exe",
        "C:\\tools\\COM¹.exe",
    }) |path| try t.expect(!managedExecutablePath(true, path));
}

test "3928: managed spawn rejects a missing or non-directory working directory" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", alloc);
    const missing = try std.fs.path.joinZ(alloc, &.{ root, "missing" });
    const regular_file = try std.fs.path.joinZ(alloc, &.{ root, "file" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "" });

    try t.expectError(error.ManagedCliWorkingDirectoryRequired, Subprocess.managedSpawnDirectory(null));
    try t.expectError(error.FileNotFound, Subprocess.managedSpawnDirectory(missing));
    // The system's error for opening a regular file as a directory can
    // vary, but the managed path must never accept it or inherit a cwd.
    if (Subprocess.managedSpawnDirectory(regular_file)) |_| return error.TestUnexpectedResult else |_| {}
}
