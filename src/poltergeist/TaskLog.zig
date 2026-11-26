//! The panel, written down so it is still there in the morning.
//!
//! Leaving the terminals to work overnight is the entire reason the panel
//! exists, and a blank panel at nine the next morning is the same as no
//! panel at all. So it is on disk.
//!
//! **The shape is `daylog.Tree`, which is the shape already here.** One
//! directory per group, one file per local day, one JSON object per line --
//! the same layout `ChatLog`'s record half and the terminal transcript use,
//! under `<state>/tasks` beside `<state>/chat` and `<state>/terminals`.
//! Inventing a third layout was the specific thing `dev-docs/poltergeist/gaps.md`
//! warns about: one state directory holding two rules that disagree about
//! where a given name's files go. The encoding of a group name into a
//! directory name is decided in exactly one place and this is not it.
//!
//! What a line holds is this file's own business, and it is an **event**,
//! not a row: created, assigned, progressed, closed, cancelled. Events
//! rather than snapshots because the record is append-only -- nothing in a
//! `daylog` tree is ever rewritten or moved aside -- so the way to say a
//! task changed is to write that it changed. Replaying them in order at
//! startup rebuilds the panel, and the file doubles as the answer to "what
//! actually happened last night", which a table of final states cannot give.
//!
//! Failure is a warning and nothing else, the same as the chat record: not
//! being able to write tonight's notes is not a reason to stop the
//! terminals working tonight.

const TaskLog = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

const daylog = @import("daylog.zig");
const Tasks = @import("Tasks.zig");

const log = std.log.scoped(.poltergeist);

/// The most one day file this will read back at startup.
///
/// A ceiling rather than a promise: a task event is under two hundred
/// bytes, so this is hundreds of thousands of them in one group on one day,
/// and past that the restore is the wrong tool anyway.
const max_replay_bytes: usize = 8 * 1024 * 1024;

alloc: Allocator,
io: std.Io,

/// Owned: the tree borrows it.
dir: []const u8,

tree: daylog.GroupTree,

/// What one line says happened.
///
/// Six, matching the six things the panel can be told.
///
/// **`edited` was added on 2026-09-09, and what stood here was the argument
/// against it**: "a title that was wrong is a task that gets cancelled and
/// one that gets made, which is also what the worker needs to hear." That is
/// true of a task whose *work* changed. It is not true of the case that
/// turned up: a title that described something correctly and then stopped
/// being true, on a task everybody has already been referring to by number.
/// Cancelling it renumbers the thing every earlier message named, and the
/// old sentence stays on the panel misleading each new reader until somebody
/// notices.
///
/// So it is recorded rather than forbidden. **That is what keeps the panel a
/// written record rather than a whiteboard**: the current title is what the
/// last line says, and what it used to say is still in the file above it.
pub const Op = enum {
    created,
    assigned,
    progressed,
    closed,
    cancelled,
    edited,
    /// Written by `compact`: the task as it stands, standing in for the
    /// days of its history that were cleared (task 1511).
    compacted,
    /// The owner came back after a restart as the same agent session in a
    /// terminal with a new id, and the task went with it (task 1978). The
    /// line says which terminal it came from and which session it went by:
    /// see `Reowned`.
    reowned,

    /// The task's instruction was actually typed into a seat (task 3499).
    /// **One line per attempt, success and failure alike**: a failed send
    /// that left no trace would read as one that never happened, and the
    /// retry after it would look like the first. See `DispatchNote`.
    dispatched,
};

/// The two squad lines (task 2439). **Not in `Op` on purpose**: `Op` is
/// switched over exhaustively by the readers of the record (`TaskPage`
/// words every one of them), and a value added there is a build error in
/// files that have no words for it yet. Replay never looks at the op, and a
/// reader that maps a line's op through `Op` skips these.
pub const MemberOp = enum {
    /// A terminal took a place in the task's squad.
    joined,
    /// A terminal's place became vacated: its terminal closed, or it left.
    left,
    /// The terminal in a place said its session (task 2470): the line
    /// carries the places as they now stand, session filled in.
    session,
};

/// What a `joined` or `left` line adds: whose it was. The whole squad is on
/// every line already; this is the one that moved.
pub const Who = struct {
    alias: []const u8,
    id: Tasks.Id,
    session: []const u8,
};

/// What a `reowned` line adds to the task: who had it, and the session
/// that says the new terminal is the same agent.
pub const Reowned = struct {
    from: Tasks.Id,
    cli: []const u8,
    session_id: []const u8,
};

/// What a `dispatched` line adds (task 3499): the instruction, the seat it
/// went to, the terminal and session that received it, and whether it
/// actually landed. **A failure is a line, not a silence.**
pub const DispatchNote = struct {
    seat: []const u8,
    terminal: Tasks.Id,
    session: []const u8,
    text: []const u8,
    sent: bool,
    why: []const u8 = "",
};

/// The one thing this line adds beyond the whole task. Every field is a
/// real answer; `null` is "this op has no such note".
pub const Extra = union(enum) {
    progress: []const u8,
    closed: []const u8,
    cancelled: []const u8,
    dispatch: DispatchNote,
};

/// How much of a session id a line keeps. Enough to find the session by,
/// not the whole string: the whole one is in the terminal's notes.
pub const session_prefix_len = 8;

/// Open the record under a state directory, making it if it is not there.
pub fn open(alloc: Allocator, io: std.Io, state_dir: []const u8) Allocator.Error!TaskLog {
    const dir = try std.fs.path.join(alloc, &.{ state_dir, "tasks" });
    return .{
        .alloc = alloc,
        .io = io,
        .dir = dir,
        .tree = .{
            .owner = .tasks,
            .alloc = alloc,
            .io = io,
            .dir = dir,
            .label = "task log",

            // Nothing here carries a sequence number: the task's own id is
            // the identity, and it is written on every line. Null is the
            // honest answer and `head` is never asked.
            .probe = null,
        },
    };
}

/// Compact the record to what the panel is now: every task's current state
/// written into today's file, and then every day file before today
/// deleted. **The panel is rebuilt by replaying the record**, so deleting
/// old days without this would lose a task whose last line was in one --
/// and hand out its number again. Afterwards the panel comes back exactly
/// as it is; what is gone is the history of how it got there (task 1511).
///
/// The compacted lines are written first. If they cannot all be written,
/// nothing is deleted. Returns how many files were deleted and their bytes.
///
/// **Each compacted line keeps the moment of that task's last event**, not
/// now: how long a task has gone untouched is read off its newest line
/// (`StatsLog.summarise`, the idle reminder), and a compaction is not
/// somebody touching it. The line is still filed in today's file, so it
/// outlives the days it replaces.
pub fn compact(self: *TaskLog, tasks: *const Tasks, at_ms: i64) struct { files: usize, bytes: u64 } {
    var last: std.AutoHashMapUnmanaged(Tasks.TaskId, i64) = .empty;
    defer last.deinit(self.alloc);
    self.lastTouched(&last) catch return .{ .files = 0, .bytes = 0 };

    for (tasks.list.items) |t| {
        var buf: std.Io.Writer.Allocating = .init(self.alloc);
        defer buf.deinit();
        var s: std.json.Stringify = .{ .writer = &buf.writer, .options = .{} };
        render(&s, last.get(t.id) orelse at_ms, @tagName(Op.compacted), t, null, null, null) catch return .{ .files = 0, .bytes = 0 };
        buf.writer.writeByte('\n') catch return .{ .files = 0, .bytes = 0 };
        self.tree.write(t.group, at_ms, buf.written());
    }
    // `append` warns rather than fails; whether every line landed is read
    // back off the disk.
    if (self.tree.warned) return .{ .files = 0, .bytes = 0 };
    self.tree.close();

    const today = daylog.dayOf(at_ms);
    var files: usize = 0;
    var bytes: u64 = 0;
    var d = std.Io.Dir.cwd().openDir(self.io, self.dir, .{ .iterate = true }) catch return .{ .files = 0, .bytes = 0 };
    defer d.close(self.io);
    var it = d.iterate();
    while (it.next(self.io) catch null) |entry| {
        if (entry.kind != .directory and entry.kind != .unknown) continue;
        var days = self.tree.daysIn(self.alloc, entry.name) catch continue;
        defer days.deinit(self.alloc);
        for (days.items) |day| {
            if (day.day >= today) continue;
            const path = self.tree.partPathIn(self.alloc, entry.name, day.day, day.part) catch continue;
            defer self.alloc.free(path);
            const st = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch continue;
            std.Io.Dir.cwd().deleteFile(self.io, path) catch continue;
            files += 1;
            bytes += st.size;
        }
    }
    return .{ .files = files, .bytes = bytes };
}

/// The newest `at_ms` of every task in the record.
fn lastTouched(self: *TaskLog, out: *std.AutoHashMapUnmanaged(Tasks.TaskId, i64)) !void {
    var d = std.Io.Dir.cwd().openDir(self.io, self.dir, .{ .iterate = true }) catch return;
    defer d.close(self.io);
    var it = d.iterate();
    while (it.next(self.io) catch null) |entry| {
        if (entry.kind != .directory and entry.kind != .unknown) continue;
        var days = self.tree.daysIn(self.alloc, entry.name) catch continue;
        defer days.deinit(self.alloc);
        for (days.items) |day| {
            const path = self.tree.partPathIn(self.alloc, entry.name, day.day, day.part) catch continue;
            defer self.alloc.free(path);
            const bytes = std.Io.Dir.readFileAlloc(.cwd(), self.io, path, self.alloc, .limited(max_replay_bytes)) catch continue;
            defer self.alloc.free(bytes);
            var lines = std.mem.splitScalar(u8, bytes, '\n');
            while (lines.next()) |line| {
                var arena: std.heap.ArenaAllocator = .init(self.alloc);
                defer arena.deinit();
                const v = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), line, .{}) catch continue;
                const obj = switch (v) {
                    .object => |o| o,
                    else => continue,
                };
                const id: Tasks.TaskId = switch (obj.get("task") orelse continue) {
                    .integer => |n| if (n < 0) continue else @intCast(n),
                    else => continue,
                };
                const at: i64 = switch (obj.get("at_ms") orelse continue) {
                    .integer => |n| n,
                    else => continue,
                };
                const gop = try out.getOrPut(self.alloc, id);
                if (!gop.found_existing or at > gop.value_ptr.*) gop.value_ptr.* = at;
            }
        }
    }
}

/// Let go of the open day file. The next write opens what is then there.
pub fn closeHandles(self: *TaskLog) void {
    self.tree.close();
}

pub fn deinit(self: *TaskLog) void {
    self.tree.deinit();
    self.alloc.free(self.dir);
    self.* = undefined;
}

/// Record one thing that happened to one task.
///
/// Everything about the task goes on every line, not just the field that
/// moved. It costs a few dozen bytes and it buys a replay that cannot be
/// wrong: a line that lands in a file whose earlier lines were lost --
/// which the record explicitly tolerates, see `daylog` -- still says what
/// the task is called and who has it.
pub fn append(self: *TaskLog, at_ms: i64, op: Op, task: Tasks.Task) void {
    self.appendLine(at_ms, @tagName(op), task, null, null, null);
}

/// A `joined` or `left` line.
pub fn appendMember(self: *TaskLog, at_ms: i64, op: MemberOp, task: Tasks.Task, who: Who) void {
    self.appendLine(at_ms, @tagName(op), task, null, who, null);
}

/// A `reowned` line: the task, already under its new owner, and where it
/// came from.
pub fn appendReowned(self: *TaskLog, at_ms: i64, task: Tasks.Task, r: Reowned) void {
    self.appendLine(at_ms, @tagName(Op.reowned), task, r, null, null);
}

/// A `progressed` line, with the supervisor's or worker's reason when one
/// was given (task 3499).
pub fn appendProgress(self: *TaskLog, at_ms: i64, task: Tasks.Task, reason: []const u8) void {
    self.appendLine(at_ms, @tagName(Op.progressed), task, null, null, .{ .progress = reason });
}

/// A `closed` line, with the conclusion this close was decided on.
pub fn appendClosed(self: *TaskLog, at_ms: i64, task: Tasks.Task, conclusion: []const u8) void {
    self.appendLine(at_ms, @tagName(Op.closed), task, null, null, .{ .closed = conclusion });
}

/// A `cancelled` line, with the reason the supervisor gave.
pub fn appendCancelled(self: *TaskLog, at_ms: i64, task: Tasks.Task, reason: []const u8) void {
    self.appendLine(at_ms, @tagName(Op.cancelled), task, null, null, .{ .cancelled = reason });
}

/// A `dispatched` line: the attempt, whether it landed, and why not.
pub fn appendDispatch(self: *TaskLog, at_ms: i64, task: Tasks.Task, n: DispatchNote) void {
    self.appendLine(at_ms, @tagName(Op.dispatched), task, null, null, .{ .dispatch = n });
}

fn appendLine(
    self: *TaskLog,
    at_ms: i64,
    op: []const u8,
    task: Tasks.Task,
    r: ?Reowned,
    who: ?Who,
    extra: ?Extra,
) void {
    var buf: std.Io.Writer.Allocating = .init(self.alloc);
    defer buf.deinit();

    var s: std.json.Stringify = .{ .writer = &buf.writer, .options = .{} };
    render(&s, at_ms, op, task, r, who, extra) catch |err| {
        log.warn("task log: could not render err={}", .{err});
        return;
    };
    buf.writer.writeByte('\n') catch return;

    self.tree.write(task.group, at_ms, buf.written());
}

fn render(
    s: *std.json.Stringify,
    at_ms: i64,
    op: []const u8,
    task: Tasks.Task,
    reowned: ?Reowned,
    who: ?Who,
    extra: ?Extra,
) std.Io.Writer.Error!void {
    try s.beginObject();
    try s.objectField("at_ms");
    try s.write(at_ms);
    try s.objectField("op");
    try s.write(op);
    try s.objectField("task");
    try s.write(task.id);
    try s.objectField("group");
    try s.write(task.group);
    try s.objectField("title");
    try s.write(task.title);

    // As the same `0x…` text every other id in this system is written in,
    // so one reader parses them all.
    var idbuf: [18]u8 = undefined;
    try s.objectField("owner");
    try s.write(std.fmt.bufPrint(&idbuf, "0x{x:0>16}", .{task.owner}) catch unreachable);

    try s.objectField("state");
    try s.write(@tagName(task.state));
    try s.objectField("progress");
    try s.write(@tagName(task.progress));

    // Written on every line, not only on `created`, for the reason the
    // replay note below gives: a line carries the whole task, and a field
    // that is only on some lines is a field the replay has to guess at.
    try s.objectField("kind");
    try s.write(@tagName(task.kind));

    // The v2 record (task 3499). **Written only when they hold something**,
    // so a task from before the fields existed writes exactly the line it
    // always wrote -- which is what keeps its "no body" meaning "this task
    // predates the question" rather than "somebody cleared it".
    if (task.body.len > 0) {
        try s.objectField("body");
        try s.write(task.body);
    }
    if (task.acceptance.len > 0) {
        try s.objectField("acceptance");
        try s.write(task.acceptance);
    }
    if (task.creator != Tasks.nobody) {
        try s.objectField("creator");
        try s.write(std.fmt.bufPrint(&idbuf, "0x{x:0>16}", .{task.creator}) catch unreachable);
    }
    if (task.related.len > 0) {
        try s.objectField("related");
        try s.beginArray();
        for (task.related) |id| try s.write(id);
        try s.endArray();
    }
    if (task.owner_session.len > 0) {
        try s.objectField("owner_session");
        try s.write(task.owner_session);
    }
    // The close's conclusion and the cancellation's reason, on the task as
    // well as on their lines **so a compaction cannot lose them**
    // (task 3499). A `compacted` line is written from the task; a
    // conclusion stored only in the deleted days would be gone.
    //
    // ⚠️ **Not on the line that carries the extra of the same name**: that
    // would write the key twice, and a JSON object with a duplicate key is
    // not a document any parser promises to read -- the closed line failed
    // to parse and the task replayed as open.
    const carries_conclusion = if (extra) |e| switch (e) {
        .closed => true,
        else => false,
    } else false;
    const carries_cancel_reason = if (extra) |e| switch (e) {
        .cancelled => true,
        else => false,
    } else false;
    if (!carries_conclusion and task.conclusion.len > 0) {
        try s.objectField("conclusion");
        try s.write(task.conclusion);
    }
    if (!carries_cancel_reason and task.cancel_reason.len > 0) {
        try s.objectField("cancel_reason");
        try s.write(task.cancel_reason);
    }
    // Only live marks: a dead one is the panel's bookkeeping for a place
    // that lost its holder, and writing it would tell a replay somebody
    // was sent work nobody is holding (task 3499).
    var any_dispatched = false;
    for (task.dispatched) |d| if (d.live) {
        any_dispatched = true;
        break;
    };
    if (any_dispatched) {
        try s.objectField("dispatched");
        try s.beginArray();
        for (task.dispatched) |d| {
            if (!d.live) continue;
            try s.beginObject();
            try s.objectField("alias");
            try s.write(d.alias);
            try s.objectField("id");
            try s.write(std.fmt.bufPrint(&idbuf, "0x{x:0>16}", .{d.id}) catch unreachable);
            try s.objectField("session");
            try s.write(d.session);
            try s.objectField("at_ms");
            try s.write(d.at_ms);
            try s.endObject();
        }
        try s.endArray();
    }

    // Only a task that has a squad says so, so a task without one is
    // written exactly as it was before there were squads. A reader that
    // does not know the key skips it, and `owner` above is still the lead.
    if (task.squad.len > 0) {
        try s.objectField("squad");
        try s.write(task.squad);
    }
    // Likewise only when it was ever said (`unset` is a task that predates
    // the question), and on every line, so a replay need not guess.
    if (task.worktree != .unset) {
        try s.objectField("worktree");
        try s.write(@tagName(task.worktree));
    }
    if (task.members.len > 0) {
        try s.objectField("members");
        try s.beginArray();
        for (task.members) |m| {
            try s.beginObject();
            try s.objectField("alias");
            try s.write(m.alias);
            try s.objectField("role");
            try s.write(m.role);
            try s.objectField("id");
            try s.write(std.fmt.bufPrint(&idbuf, "0x{x:0>16}", .{m.id}) catch unreachable);
            try s.objectField("slot");
            try s.write(@tagName(m.slot));
            try s.objectField("session");
            try s.write(m.session);
            try s.endObject();
        }
        try s.endArray();
    }
    if (who) |w| {
        try s.objectField("alias");
        try s.write(w.alias);
        try s.objectField("member");
        try s.write(std.fmt.bufPrint(&idbuf, "0x{x:0>16}", .{w.id}) catch unreachable);
        try s.objectField("session");
        try s.write(w.session);
    }

    if (reowned) |r| {
        try s.objectField("from");
        try s.write(std.fmt.bufPrint(&idbuf, "0x{x:0>16}", .{r.from}) catch unreachable);
        var via: [96]u8 = undefined;
        try s.objectField("via");
        try s.write(viaText(&via, r.cli, r.session_id));
    }

    if (extra) |e| switch (e) {
        .progress => |reason| if (reason.len > 0) {
            try s.objectField("reason");
            try s.write(reason);
        },
        .closed => |conclusion| {
            try s.objectField("conclusion");
            try s.write(conclusion);
        },
        .cancelled => |reason| {
            try s.objectField("reason");
            try s.write(reason);
        },
        .dispatch => |d| {
            try s.objectField("dispatch");
            try s.beginObject();
            try s.objectField("seat");
            try s.write(d.seat);
            try s.objectField("terminal");
            try s.write(std.fmt.bufPrint(&idbuf, "0x{x:0>16}", .{d.terminal}) catch unreachable);
            try s.objectField("session");
            try s.write(d.session);
            try s.objectField("text");
            try s.write(d.text);
            try s.objectField("sent");
            try s.write(d.sent);
            try s.objectField("why");
            try s.write(d.why);
            try s.endObject();
        },
    };
    try s.endObject();
}

/// `<cli> <first eight of the session id>`, as a `reowned` line says it.
pub fn viaText(buf: []u8, cli: []const u8, session_id: []const u8) []const u8 {
    const sid = session_id[0..@min(session_id.len, session_prefix_len)];
    return std.fmt.bufPrint(buf, "{s} {s}", .{ cli, sid }) catch sid;
}

/// One line of the record, read back.
///
/// The words stay words for the same reason `Tasks` writes them as words:
/// a build that does not recognise `blocked` should still hand it over,
/// because the reader is a person and an unfamiliar word is readable while
/// a dropped field is not. Everything here belongs to the allocator passed
/// to `history`; free it with `freePage`.
pub const Event = struct {
    /// Where this line sits in the group's record, counted from one, in the
    /// order the lines were written.
    ///
    /// Made here rather than written down: nothing in a task line carries a
    /// sequence number, because the task's own id is its identity. But
    /// paging needs a cursor, and the record is append-only -- no file in a
    /// `daylog` tree is ever rewritten, trimmed or reordered -- so the
    /// position of a line is as stable as a number written into it would
    /// have been, and costs no new field.
    seq: u64,

    at_ms: i64,
    op: []const u8,
    task: Tasks.TaskId,
    title: []const u8,
    owner: Tasks.Id,
    state: []const u8,
    progress: []const u8,
    /// For `reowned`: the terminal that had it, and `<cli> <session>` the
    /// line went by. `nobody` and "" on every other line.
    from: Tasks.Id = Tasks.nobody,
    via: []const u8 = "",
    /// For `joined` and `left`: the place, the terminal in it, and its
    /// session. "" and `nobody` on every other line.
    alias: []const u8 = "",
    member: Tasks.Id = Tasks.nobody,
    session: []const u8 = "",

    // -- task records v2 (task 3499) --

    /// The terminal that made the task, from the line's whole-task fields.
    /// `nobody` for a line written before the field existed.
    creator: Tasks.Id = Tasks.nobody,

    /// A `progressed` line's reason ("" when none was given).
    reason: []const u8 = "",

    /// A `closed` line's conclusion ("" on a line from before the field).
    conclusion: []const u8 = "",

    /// A `dispatched` line's attempt. Null on every other line.
    dispatch: ?DispatchNote = null,
};

pub const Page = struct {
    /// Oldest first, the same direction `restore` replays and the same one
    /// `ChatLog.history` hands back.
    events: []const Event,

    /// Whether there is older still to ask for.
    more: bool,
};

/// The most one `history` call will hand back however much is asked for.
pub const max_history_limit: usize = 500;

/// Events in `group` older than `before_seq`, the newest end of that first.
///
/// `before_seq` of zero means the newest, which is what an opening call
/// wants; page back by passing the `seq` of the oldest event handed over.
///
/// **The whole group is read to answer this**, oldest day first, which is
/// what makes `seq` mean the same thing on every call. That is affordable
/// here in a way it would not be for the chat record: a night of work is a
/// few hundred lines of under two hundred bytes each, and `restore` already
/// reads exactly the same bytes at every startup. If a group ever grows
/// past that, the fix is a cursor written into the line, not a cleverer
/// walk over a record that has none.
///
/// Reading fails the way writing does -- quietly. A day file that will not
/// open is skipped; what is handed back is short rather than wrong.
pub fn history(
    self: *TaskLog,
    alloc: Allocator,
    group: []const u8,
    before_seq: u64,
    limit: usize,
) Allocator.Error!Page {
    if (limit == 0) return .{ .events = &.{}, .more = false };
    const want = @min(limit, max_history_limit);

    var found: std.ArrayListUnmanaged(Event) = .empty;
    errdefer {
        for (found.items) |e| freeEvent(alloc, e);
        found.deinit(alloc);
    }

    // True once something older than what is being handed back has been
    // read and let go of. Only older counts: events newer than the cursor
    // are not "more", they are what the caller already has.
    var dropped = false;

    var days = try self.tree.days(alloc, group);
    defer days.deinit(alloc);

    // `days` sorts newest first, which is the direction a chat log is
    // walked and the wrong one here: the numbering has to start at the
    // oldest line or it would move every time a new day began.
    std.mem.reverse(daylog.GroupTree.DayFile, days.items);

    var seq: u64 = 0;
    walk: for (days.items) |day| {
        const path = try self.tree.partPath(alloc, group, day.day, day.part);
        defer alloc.free(path);

        const bytes = std.Io.Dir.readFileAlloc(
            .cwd(),
            self.io,
            path,
            alloc,
            .limited(max_replay_bytes),
        ) catch continue;
        defer alloc.free(bytes);

        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;

            // Numbered after parsing, so a torn line -- which `daylog`
            // tolerates and this file skips -- does not consume a number
            // and shift everything after it.
            var ev = (parseEvent(alloc, line) catch continue) orelse continue;
            seq += 1;
            ev.seq = seq;

            // Everything from here on is newer than the cursor, because
            // the numbers only go up.
            if (before_seq != 0 and seq >= before_seq) {
                freeEvent(alloc, ev);
                break :walk;
            }

            try found.append(alloc, ev);
            if (found.items.len > want) {
                freeEvent(alloc, found.orderedRemove(0));
                dropped = true;
            }
        }
    }

    return .{ .events = try found.toOwnedSlice(alloc), .more = dropped };
}

pub fn freePage(alloc: Allocator, page: Page) void {
    for (page.events) |e| freeEvent(alloc, e);
    alloc.free(page.events);
}

fn freeEvent(alloc: Allocator, e: Event) void {
    alloc.free(e.op);
    alloc.free(e.title);
    alloc.free(e.state);
    alloc.free(e.progress);
    alloc.free(e.via);
    alloc.free(e.alias);
    alloc.free(e.session);
    alloc.free(e.reason);
    alloc.free(e.conclusion);
    if (e.dispatch) |d| {
        alloc.free(d.seat);
        alloc.free(d.session);
        alloc.free(d.text);
        alloc.free(d.why);
    }
}

/// One line into an `Event`, or null for a line that is not one.
///
/// Null rather than an error for anything the line itself is wrong about,
/// and an error only for running out of memory, so that the caller can tell
/// "skip this line" from "stop".
fn parseEvent(alloc: Allocator, line: []const u8) Allocator.Error!?Event {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();

    const parsed = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena.allocator(),
        line,
        .{},
    ) catch return null;

    const obj = switch (parsed) {
        .object => |o| o,
        else => return null,
    };

    const task: Tasks.TaskId = switch (obj.get("task") orelse return null) {
        .integer => |n| if (n < 0) return null else @intCast(n),
        else => return null,
    };

    const at_ms: i64 = switch (obj.get("at_ms") orelse std.json.Value{ .integer = 0 }) {
        .integer => |n| n,
        else => 0,
    };

    const owner: Tasks.Id = if (str(obj, "owner")) |t|
        std.fmt.parseUnsigned(Tasks.Id, t, 0) catch Tasks.nobody
    else
        Tasks.nobody;

    // Duplicated one at a time with an errdefer each, because a failure
    // halfway through leaves the ones before it to be given back.
    const op = try alloc.dupe(u8, str(obj, "op") orelse "");
    errdefer alloc.free(op);
    const title = try alloc.dupe(u8, str(obj, "title") orelse "");
    errdefer alloc.free(title);
    const state = try alloc.dupe(u8, str(obj, "state") orelse "");
    errdefer alloc.free(state);
    const progress = try alloc.dupe(u8, str(obj, "progress") orelse "");
    errdefer alloc.free(progress);
    const via = try alloc.dupe(u8, str(obj, "via") orelse "");
    errdefer alloc.free(via);
    const alias = try alloc.dupe(u8, str(obj, "alias") orelse "");
    errdefer alloc.free(alias);
    const session = try alloc.dupe(u8, str(obj, "session") orelse "");
    errdefer alloc.free(session);
    const reason = try alloc.dupe(u8, str(obj, "reason") orelse "");
    errdefer alloc.free(reason);
    const conclusion = try alloc.dupe(u8, str(obj, "conclusion") orelse "");
    errdefer alloc.free(conclusion);

    var dispatch: ?DispatchNote = null;
    if (obj.get("dispatch")) |v| switch (v) {
        .object => |o| {
            const seat = try alloc.dupe(u8, str(o, "seat") orelse "");
            errdefer alloc.free(seat);
            const dsession = try alloc.dupe(u8, str(o, "session") orelse "");
            errdefer alloc.free(dsession);
            const text = try alloc.dupe(u8, str(o, "text") orelse "");
            errdefer alloc.free(text);
            const why = try alloc.dupe(u8, str(o, "why") orelse "");
            dispatch = .{
                .seat = seat,
                .terminal = if (str(o, "terminal")) |t|
                    std.fmt.parseUnsigned(Tasks.Id, t, 0) catch Tasks.nobody
                else
                    Tasks.nobody,
                .session = dsession,
                .text = text,
                .sent = switch (o.get("sent") orelse std.json.Value{ .bool = false }) {
                    .bool => |b| b,
                    else => false,
                },
                .why = why,
            };
        },
        else => {},
    };

    const creator: Tasks.Id = if (str(obj, "creator")) |t|
        std.fmt.parseUnsigned(Tasks.Id, t, 0) catch Tasks.nobody
    else
        Tasks.nobody;

    const member: Tasks.Id = if (str(obj, "member")) |t|
        std.fmt.parseUnsigned(Tasks.Id, t, 0) catch Tasks.nobody
    else
        Tasks.nobody;

    const from: Tasks.Id = if (str(obj, "from")) |t|
        std.fmt.parseUnsigned(Tasks.Id, t, 0) catch Tasks.nobody
    else
        Tasks.nobody;

    return .{
        .seq = 0,
        .at_ms = at_ms,
        .op = op,
        .task = task,
        .title = title,
        .owner = owner,
        .state = state,
        .progress = progress,
        .from = from,
        .via = via,
        .alias = alias,
        .member = member,
        .session = session,
        .creator = creator,
        .reason = reason,
        .conclusion = conclusion,
        .dispatch = dispatch,
    };
}

/// Rebuild the panel out of the record.
///
/// Every group's directory, oldest day first, every line in order. A line
/// that will not parse is skipped rather than fatal: a torn tail is a
/// normal way for a record to end, and a panel short by one task beats no
/// panel at all.
pub fn restore(self: *TaskLog, tasks: *Tasks) void {
    var d = std.Io.Dir.cwd().openDir(self.io, self.dir, .{ .iterate = true }) catch return;
    defer d.close(self.io);

    var it = d.iterate();
    while (it.next(self.io) catch null) |entry| {
        // `readdir` reports `unknown` on some filesystems.
        const kind = if (entry.kind != .unknown) entry.kind else k: {
            const st = d.statFile(self.io, entry.name, .{
                .follow_symlinks = false,
            }) catch continue;
            break :k st.kind;
        };
        if (kind != .directory) continue;

        const seg = self.alloc.dupe(u8, entry.name) catch continue;
        defer self.alloc.free(seg);
        self.restoreGroup(tasks, seg);
    }
}

fn restoreGroup(self: *TaskLog, tasks: *Tasks, seg: []const u8) void {
    var days = self.tree.daysIn(self.alloc, seg) catch return;
    defer days.deinit(self.alloc);

    // `daysIn` sorts newest first, which is the direction paging back
    // wants and the wrong one for a replay: an event only means anything
    // after the ones before it.
    std.mem.reverse(daylog.GroupTree.DayFile, days.items);

    for (days.items) |day| {
        const path = self.tree.partPathIn(self.alloc, seg, day.day, day.part) catch continue;
        defer self.alloc.free(path);

        const bytes = std.Io.Dir.readFileAlloc(
            .cwd(),
            self.io,
            path,
            self.alloc,
            .limited(max_replay_bytes),
        ) catch continue;
        defer self.alloc.free(bytes);

        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            self.applyLine(tasks, line);
        }
    }
}

fn applyLine(self: *TaskLog, tasks: *Tasks, line: []const u8) void {
    var arena: std.heap.ArenaAllocator = .init(self.alloc);
    defer arena.deinit();

    const parsed = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena.allocator(),
        line,
        .{},
    ) catch return;

    const obj = switch (parsed) {
        .object => |o| o,
        else => return,
    };

    const id: Tasks.TaskId = switch (obj.get("task") orelse return) {
        .integer => |n| if (n < 0) return else @intCast(n),
        else => return,
    };

    const group = str(obj, "group") orelse return;
    const title = str(obj, "title") orelse return;

    const owner: Tasks.Id = if (str(obj, "owner")) |t|
        std.fmt.parseUnsigned(Tasks.Id, t, 0) catch Tasks.nobody
    else
        Tasks.nobody;

    const state = std.meta.stringToEnum(
        Tasks.State,
        str(obj, "state") orelse "open",
    ) orelse .open;

    const progress = std.meta.stringToEnum(
        Tasks.Progress,
        str(obj, "progress") orelse "queued",
    ) orelse .queued;

    const kind = std.meta.stringToEnum(
        Tasks.Kind,
        str(obj, "kind") orelse "unset",
    ) orelse .unset;

    // Every line carries the whole task, so applying one is the same
    // operation whichever `op` it was: put the task where this line says
    // it was. Later lines overwrite earlier ones, which is what "in order"
    // means when the state is carried rather than derived.
    if (tasks.get(id) != null) {
        // ⚠️ **The title and the kind are applied here, and until
        // 2026-09-09 they were not.** The comment above said a line carries
        // the whole task; this branch quietly applied four fields of it and
        // dropped the rest. Nothing depended on that while a title could
        // never change -- and the moment one could, the shape of the defect
        // was: the edit works, the panel shows it, the group sees it, and
        // **the old title comes back at the next restart**, far enough away
        // that nobody connects the two.
        tasks.setTitle(id, title) catch {};
        if (kind.choosable()) tasks.setKind(id, kind) catch {};
        tasks.assign(id, owner) catch {};
        // **`setProgressRecord`, not `setProgress`**: replay must not run
        // today's dispatch guard over a night's record written before it
        // existed, and a `working` line is the record saying what happened.
        tasks.setProgressRecord(id, progress) catch {};
        applyRecordLine(arena.allocator(), tasks, id, obj);
        applyMembers(arena.allocator(), tasks, id, obj);
        tasks.setStateRecord(id, state) catch {};
        return;
    }

    tasks.restore(.{
        .id = id,
        .group = group,
        .title = title,
        .owner = owner,
        .state = state,
        .progress = progress,
        // A record written before the field existed has no `kind`, and
        // `unset` is what that means. It is a value nothing may ask for, so
        // "everything older than the question" stays a query.
        .kind = kind,
    }) catch return;
    applyRecordLine(arena.allocator(), tasks, id, obj);
    applyMembers(arena.allocator(), tasks, id, obj);
}

/// The v2 record fields a line carries (task 3499), applied through
/// `Tasks.Record`. A key that is not there is `null` -- "the line says
/// nothing about it" -- and a key that is there is applied even when it is
/// empty, so an edit that cleared a body really clears it.
fn applyRecordLine(
    arena: Allocator,
    tasks: *Tasks,
    id: Tasks.TaskId,
    obj: std.json.ObjectMap,
) void {
    var rec: Tasks.Record = .{};
    if (str(obj, "body")) |v| rec.body = v;
    if (str(obj, "acceptance")) |v| rec.acceptance = v;
    if (str(obj, "creator")) |t| {
        rec.creator = std.fmt.parseUnsigned(Tasks.Id, t, 0) catch Tasks.nobody;
    }
    if (str(obj, "owner_session")) |v| rec.owner_session = v;
    if (str(obj, "conclusion")) |v| rec.conclusion = v;
    if (str(obj, "cancel_reason")) |v| rec.cancel_reason = v;

    if (obj.get("related")) |v| switch (v) {
        .array => |a| {
            const ids = arena.alloc(Tasks.TaskId, a.items.len) catch return;
            var n: usize = 0;
            for (a.items) |item| switch (item) {
                .integer => |i| if (i >= 0) {
                    ids[n] = @intCast(i);
                    n += 1;
                },
                else => {},
            };
            rec.related = ids[0..n];
        },
        else => {},
    };

    if (obj.get("dispatched")) |v| switch (v) {
        .array => |a| {
            const marks = arena.alloc(Tasks.Dispatch, a.items.len) catch return;
            var n: usize = 0;
            for (a.items) |item| {
                const d = switch (item) {
                    .object => |o| o,
                    else => continue,
                };
                marks[n] = .{
                    .alias = str(d, "alias") orelse "",
                    .id = if (str(d, "id")) |t|
                        std.fmt.parseUnsigned(Tasks.Id, t, 0) catch Tasks.nobody
                    else
                        Tasks.nobody,
                    .session = str(d, "session") orelse "",
                    .at_ms = switch (d.get("at_ms") orelse std.json.Value{ .integer = 0 }) {
                        .integer => |i| i,
                        else => 0,
                    },
                };
                n += 1;
            }
            rec.dispatched = marks[0..n];
        },
        else => {},
    };

    tasks.applyRecord(id, rec) catch {};
}

/// The squad a line carries, if it carries one. The stretches are brought
/// into line by `Tasks.setMembers` at the moment the line was written.
fn applyMembers(
    arena: Allocator,
    tasks: *Tasks,
    id: Tasks.TaskId,
    obj: std.json.ObjectMap,
) void {
    if (str(obj, "squad")) |key| tasks.setSquad(id, key) catch {};
    if (str(obj, "worktree")) |w| if (std.meta.stringToEnum(Tasks.WorktreeState, w)) |state| {
        tasks.setWorktree(id, state) catch {};
    };
    const arr = switch (obj.get("members") orelse return) {
        .array => |a| a,
        else => return,
    };
    const at_ms: i64 = switch (obj.get("at_ms") orelse std.json.Value{ .integer = 0 }) {
        .integer => |n| n,
        else => 0,
    };

    var out: std.ArrayListUnmanaged(Tasks.Member) = .empty;
    for (arr.items) |item| {
        const m = switch (item) {
            .object => |o| o,
            else => continue,
        };
        out.append(arena, .{
            .alias = str(m, "alias") orelse continue,
            .role = str(m, "role") orelse "",
            .id = if (str(m, "id")) |t| std.fmt.parseUnsigned(Tasks.Id, t, 0) catch Tasks.nobody else Tasks.nobody,
            .slot = std.meta.stringToEnum(Tasks.Slot, str(m, "slot") orelse "empty") orelse .empty,
            .session = str(m, "session") orelse "",
        }) catch return;
    }
    tasks.setMembers(id, out.items, at_ms) catch {};
}

fn str(obj: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    return switch (obj.get(name) orelse return null) {
        .string => |v| v,
        else => null,
    };
}

// -- tests ------------------------------------------------------------------

const testing = std.testing;

/// Fixtures for the persistence tests, which are about what comes back
/// after a restart rather than about the v2 rules. A body that clears the
/// floor keeps them on the same path a real task takes.
const filler_body = "A body written for a test, long enough to clear the sixty character floor with room to spare.";

fn mk(tasks: *Tasks, group: []const u8, title: []const u8, kind: Tasks.Kind) Tasks.Error!Tasks.TaskId {
    return tasks.create(group, title, filler_body, "the tests pass", kind, 0x1111, &.{});
}

fn closeT(tasks: *Tasks, id: Tasks.TaskId) Tasks.Error!void {
    return tasks.close(id, "checked in the test");
}

fn cancelT(tasks: *Tasks, id: Tasks.TaskId) Tasks.Error!void {
    return tasks.cancel(id, "called off in the test");
}

fn progressT(tasks: *Tasks, id: Tasks.TaskId, by: Tasks.Id, p: Tasks.Progress) Tasks.Error!void {
    if (p == .working) tasks.markDispatched(id, "", by, "", 0) catch {};
    return tasks.setProgress(id, by, p, if (p == .blocked) "stuck in the test" else "", "");
}

fn testDir(alloc: Allocator, io: std.Io) ![]const u8 {
    var raw: [6]u8 = undefined;
    io.random(&raw);
    const dir = try std.fmt.allocPrint(alloc, "/tmp/polter-tasklog-{x}", .{&raw});
    try std.Io.Dir.cwd().createDirPath(io, dir);
    return dir;
}

test "the panel comes back after a restart" {
    const alloc = testing.allocator;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        alloc.free(dir);
    }

    const at: i64 = 1_700_000_000_000;

    {
        var tasks: Tasks = .init(alloc, .{});
        defer tasks.deinit();
        var l = try TaskLog.open(alloc, io, dir);
        defer l.deinit();

        const one = try mk(&tasks, "build", "get the core building", .bug);
        l.append(at, .created, tasks.get(one).?);
        try tasks.assign(one, 0x2222);
        l.append(at, .assigned, tasks.get(one).?);
        try progressT(&tasks, one, 0x2222, .working);
        l.append(at, .progressed, tasks.get(one).?);

        const two = try mk(&tasks, "build", "and the docs", .research);
        l.append(at, .created, tasks.get(two).?);
        try closeT(&tasks, two);
        l.append(at, .closed, tasks.get(two).?);

        const three = try mk(&tasks, "ops", "watch the deploy", .other);
        l.append(at, .created, tasks.get(three).?);
    }

    var tasks: Tasks = .init(alloc, .{});
    defer tasks.deinit();
    var l = try TaskLog.open(alloc, io, dir);
    defer l.deinit();
    l.restore(&tasks);

    const build = try tasks.inGroup(alloc, "build");
    defer alloc.free(build);
    try testing.expectEqual(@as(usize, 2), build.len);

    try testing.expectEqualStrings("get the core building", build[0].title);
    try testing.expectEqual(@as(Tasks.Id, 0x2222), build[0].owner);
    try testing.expectEqual(Tasks.Progress.working, build[0].progress);
    try testing.expectEqual(Tasks.State.open, build[0].state);

    try testing.expectEqual(Tasks.State.closed, build[1].state);

    const ops = try tasks.inGroup(alloc, "ops");
    defer alloc.free(ops);
    try testing.expectEqual(@as(usize, 1), ops.len);

    // And a fresh task does not land on a number the record already used.
    try testing.expect(try mk(&tasks, "build", "new", .feature) > 3);
}

test "an edited title and kind are what comes back after a restart" {
    // ⭐ **This is the reading, not the claim.** "Editable" is worth nothing
    // if the edit lives only in memory: the panel is read as the thing that
    // survives the night, so a correction that quietly reverts at the next
    // start is worse than no correction -- it is a sentence somebody
    // believed they had fixed.
    //
    // ⚠️ **And it is the cell that was failing until this change.** Replay's
    // branch for a task it has already seen applied the owner, the progress
    // and the state and **returned before the title**, so a later line
    // carrying a new one was read and dropped. The defect only showed up at
    // a restart, which is far enough from the edit that nobody would have
    // put the two together.
    const alloc = testing.allocator;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        alloc.free(dir);
    }

    const at: i64 = 1_700_000_000_000;
    var id: Tasks.TaskId = undefined;

    // Before the restart: made wrong, then corrected.
    {
        var tasks: Tasks = .init(alloc, .{});
        defer tasks.deinit();
        var l = try TaskLog.open(alloc, io, dir);
        defer l.deinit();

        id = try mk(&tasks, "build", "must be done by hand, no script can cover it", .research);
        l.append(at, .created, tasks.get(id).?);

        try tasks.setTitle(id, "a script covers this now");
        try tasks.setKind(id, .bug);
        l.append(at + 1, .edited, tasks.get(id).?);

        try testing.expectEqualStrings("a script covers this now", tasks.get(id).?.title);
    }

    // The restart: nothing but the file.
    var tasks: Tasks = .init(alloc, .{});
    defer tasks.deinit();
    var l = try TaskLog.open(alloc, io, dir);
    defer l.deinit();
    l.restore(&tasks);

    const back = tasks.get(id).?;
    try testing.expectEqualStrings("a script covers this now", back.title);
    try testing.expectEqual(Tasks.Kind.bug, back.kind);

    // And the number did not move, which is the whole reason this exists
    // rather than "cancel it and make another one".
    try testing.expectEqual(id, back.id);
}

test "a record written before the field existed comes back as unset" {
    // The other population, and ⚠️ folding it into `other` would make
    // "somebody chose other" and "this predates the question" the same fact,
    // after which they could never be separated again.
    //
    // **The line is handed straight to the parser** rather than written to a
    // file: what is being tested is what happens to a record this build
    // could not have produced -- one with no `kind` in it at all -- and the
    // shortest way to have one is to write it out here, where a reader can
    // see that the field is missing rather than take it on trust.
    const alloc = testing.allocator;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        alloc.free(dir);
    }

    var tasks: Tasks = .init(alloc, .{});
    defer tasks.deinit();
    var l = try TaskLog.open(alloc, io, dir);
    defer l.deinit();

    l.applyLine(&tasks,
        \\{"seq":1,"at_ms":1700000000000,"op":"created","task":7,"group":"build","title":"from before the field","owner":"0x0","state":"open","progress":"queued"}
    );

    const back = tasks.get(7).?;
    try testing.expectEqualStrings("from before the field", back.title);
    try testing.expectEqual(Tasks.Kind.unset, back.kind);

    // And nobody may ask for that value, which is what keeps it meaning only
    // the one thing.
    try testing.expectError(error.BadKind, mk(&tasks, "build", "new", .unset));
    try testing.expectError(error.BadKind, tasks.setKind(7, .unset));

    // A later line that *does* carry a kind corrects it, and one that says
    // `unset` again does not overwrite a real answer with the placeholder.
    l.applyLine(&tasks,
        \\{"seq":2,"at_ms":1700000000001,"op":"edited","task":7,"group":"build","title":"from before the field","owner":"0x0","state":"open","progress":"queued","kind":"bug"}
    );
    try testing.expectEqual(Tasks.Kind.bug, tasks.get(7).?.kind);

    l.applyLine(&tasks,
        \\{"seq":3,"at_ms":1700000000002,"op":"progressed","task":7,"group":"build","title":"from before the field","owner":"0x0","state":"open","progress":"working","kind":"unset"}
    );
    try testing.expectEqual(Tasks.Kind.bug, tasks.get(7).?.kind);
}

test "the record pages back through what happened" {
    // What the statistics page is for: the panel says where things stand,
    // and only the events say when each one got there.
    const alloc = testing.allocator;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        alloc.free(dir);
    }

    const at: i64 = 1_700_000_000_000;

    var tasks: Tasks = .init(alloc, .{});
    defer tasks.deinit();
    var l = try TaskLog.open(alloc, io, dir);
    defer l.deinit();

    const one = try mk(&tasks, "build", "get the core building", .bug);
    l.append(at, .created, tasks.get(one).?);
    try tasks.assign(one, 0x2222);
    l.append(at + 1000, .assigned, tasks.get(one).?);
    try progressT(&tasks, one, 0x2222, .working);
    l.append(at + 2000, .progressed, tasks.get(one).?);
    try closeT(&tasks, one);
    l.append(at + 3000, .closed, tasks.get(one).?);

    // Another group's events must not turn up in this one's count.
    const other = try mk(&tasks, "ops", "watch the deploy", .research);
    l.append(at + 500, .created, tasks.get(other).?);

    {
        const page = try l.history(alloc, "build", 0, 100);
        defer TaskLog.freePage(alloc, page);

        try testing.expectEqual(@as(usize, 4), page.events.len);
        try testing.expect(!page.more);

        // Oldest first, numbered from one, with the words kept as words.
        try testing.expectEqual(@as(u64, 1), page.events[0].seq);
        try testing.expectEqualStrings("created", page.events[0].op);
        try testing.expectEqualStrings("closed", page.events[3].op);
        try testing.expectEqual(@as(u64, 4), page.events[3].seq);

        try testing.expectEqual(at + 1000, page.events[1].at_ms);
        try testing.expectEqual(@as(Tasks.Id, 0x2222), page.events[1].owner);
        try testing.expectEqualStrings("get the core building", page.events[1].title);
        try testing.expectEqualStrings("working", page.events[2].progress);
    }

    // A short page is the newest end, and says there is more behind it.
    const older: u64 = older: {
        const page = try l.history(alloc, "build", 0, 2);
        defer TaskLog.freePage(alloc, page);

        try testing.expectEqual(@as(usize, 2), page.events.len);
        try testing.expect(page.more);
        try testing.expectEqualStrings("progressed", page.events[0].op);
        break :older page.events[0].seq;
    };

    // And paging by that number hands over what was behind it, without
    // repeating the line the cursor names.
    {
        const page = try l.history(alloc, "build", older, 100);
        defer TaskLog.freePage(alloc, page);

        try testing.expectEqual(@as(usize, 2), page.events.len);
        try testing.expect(!page.more);
        try testing.expectEqualStrings("created", page.events[0].op);
        try testing.expectEqualStrings("assigned", page.events[1].op);
    }
}

test "a group with no record pages back to nothing" {
    const alloc = testing.allocator;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        alloc.free(dir);
    }

    var l = try TaskLog.open(alloc, io, dir);
    defer l.deinit();

    const page = try l.history(alloc, "never-said-anything", 0, 100);
    defer TaskLog.freePage(alloc, page);
    try testing.expectEqual(@as(usize, 0), page.events.len);
    try testing.expect(!page.more);

    // Asking for none is answered with none rather than with everything.
    const zero = try l.history(alloc, "never-said-anything", 0, 0);
    defer TaskLog.freePage(alloc, zero);
    try testing.expectEqual(@as(usize, 0), zero.events.len);
}

test "a torn line does not consume a number" {
    // The numbering is the cursor, so a line that cannot be parsed must
    // not shift every number after it -- a page read before the tear and
    // one read after it would disagree about what `seq` 5 is.
    const alloc = testing.allocator;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        alloc.free(dir);
    }

    var tasks: Tasks = .init(alloc, .{});
    defer tasks.deinit();
    var l = try TaskLog.open(alloc, io, dir);
    defer l.deinit();

    const at: i64 = 1_700_000_000_000;
    const one = try mk(&tasks, "build", "kept", .other);
    l.append(at, .created, tasks.get(one).?);
    l.tree.write("build", at, "{\"op\":\"crea\n");
    try closeT(&tasks, one);
    l.append(at + 1, .closed, tasks.get(one).?);

    const page = try l.history(alloc, "build", 0, 100);
    defer TaskLog.freePage(alloc, page);

    try testing.expectEqual(@as(usize, 2), page.events.len);
    try testing.expectEqual(@as(u64, 1), page.events[0].seq);
    try testing.expectEqual(@as(u64, 2), page.events[1].seq);
    try testing.expectEqualStrings("closed", page.events[1].op);
}

test "a cancelled task comes back cancelled, not open" {
    // The failure this guards is quiet and specific: a cancellation that
    // did not survive the restart would put the task back in front of the
    // worker in the morning, which is the silent state change the whole
    // cancel path exists to avoid, arriving by another road.
    const alloc = testing.allocator;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        alloc.free(dir);
    }

    {
        var tasks: Tasks = .init(alloc, .{});
        defer tasks.deinit();
        var l = try TaskLog.open(alloc, io, dir);
        defer l.deinit();

        const id = try mk(&tasks, "build", "never mind", .feature);
        l.append(1_700_000_000_000, .created, tasks.get(id).?);
        try tasks.assign(id, 0x2222);
        l.append(1_700_000_000_000, .assigned, tasks.get(id).?);
        try cancelT(&tasks, id);
        l.append(1_700_000_000_001, .cancelled, tasks.get(id).?);
    }

    var tasks: Tasks = .init(alloc, .{});
    defer tasks.deinit();
    var l = try TaskLog.open(alloc, io, dir);
    defer l.deinit();
    l.restore(&tasks);

    const build = try tasks.inGroup(alloc, "build");
    defer alloc.free(build);
    try testing.expectEqual(@as(usize, 1), build.len);
    try testing.expectEqual(Tasks.State.cancelled, build[0].state);

    // And it is not put back in front of its old worker.
    const worker = try tasks.forWorker(alloc, "build", 0x2222);
    defer alloc.free(worker);
    try testing.expectEqual(@as(usize, 0), worker.len);
}

test "a torn line is skipped rather than fatal" {
    const alloc = testing.allocator;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        alloc.free(dir);
    }

    {
        var tasks: Tasks = .init(alloc, .{});
        defer tasks.deinit();
        var l = try TaskLog.open(alloc, io, dir);
        defer l.deinit();

        const id = try mk(&tasks, "build", "kept", .bug);
        l.append(1_700_000_000_000, .created, tasks.get(id).?);

        // Half a line, the way a run that died mid-write leaves one.
        l.tree.write("build", 1_700_000_000_000, "{\"op\":\"crea\n");
    }

    var tasks: Tasks = .init(alloc, .{});
    defer tasks.deinit();
    var l = try TaskLog.open(alloc, io, dir);
    defer l.deinit();
    l.restore(&tasks);

    const build = try tasks.inGroup(alloc, "build");
    defer alloc.free(build);
    try testing.expectEqual(@as(usize, 1), build.len);
    try testing.expectEqualStrings("kept", build[0].title);
}

test "an empty record restores an empty panel" {
    const alloc = testing.allocator;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        alloc.free(dir);
    }

    var tasks: Tasks = .init(alloc, .{});
    defer tasks.deinit();
    var l = try TaskLog.open(alloc, io, dir);
    defer l.deinit();
    l.restore(&tasks);

    const build = try tasks.inGroup(alloc, "build");
    defer alloc.free(build);
    try testing.expectEqual(@as(usize, 0), build.len);
}

test "a group whose name is not a directory name still round-trips" {
    // The reason this borrows `daylog` rather than joining paths itself.
    const alloc = testing.allocator;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        alloc.free(dir);
    }

    {
        var tasks: Tasks = .init(alloc, .{});
        defer tasks.deinit();
        var l = try TaskLog.open(alloc, io, dir);
        defer l.deinit();

        const id = try mk(&tasks, "a/b", "awkward", .research);
        l.append(1_700_000_000_000, .created, tasks.get(id).?);
    }

    var tasks: Tasks = .init(alloc, .{});
    defer tasks.deinit();
    var l = try TaskLog.open(alloc, io, dir);
    defer l.deinit();
    l.restore(&tasks);

    const got = try tasks.inGroup(alloc, "a/b");
    defer alloc.free(got);
    try testing.expectEqual(@as(usize, 1), got.len);
}

test "compacting keeps the panel and drops the history before today" {
    const alloc = testing.allocator;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        alloc.free(dir);
    }

    // Yesterday, a task was made and assigned; another made and closed.
    const yesterday: i64 = 1_700_000_000_000;
    const today: i64 = yesterday + std.time.ms_per_day;
    var next_before: Tasks.TaskId = 0;
    {
        var tasks: Tasks = .init(alloc, .{});
        defer tasks.deinit();
        var l = try TaskLog.open(alloc, io, dir);
        defer l.deinit();
        const one = try mk(&tasks, "build", "keep me", .bug);
        l.append(yesterday, .created, tasks.get(one).?);
        try tasks.assign(one, 0x2222);
        l.append(yesterday, .assigned, tasks.get(one).?);
        const two = try mk(&tasks, "build", "done one", .research);
        l.append(yesterday, .created, tasks.get(two).?);
        try closeT(&tasks, two);
        l.append(yesterday, .closed, tasks.get(two).?);
        next_before = tasks.next_id;

        const got = l.compact(&tasks, today);
        try testing.expectEqual(@as(usize, 1), got.files);
    }

    // Only today's file is left, and the panel comes back the same.
    var tasks: Tasks = .init(alloc, .{});
    defer tasks.deinit();
    var l = try TaskLog.open(alloc, io, dir);
    defer l.deinit();
    l.restore(&tasks);
    const build = try tasks.inGroup(alloc, "build");
    defer alloc.free(build);
    try testing.expectEqual(@as(usize, 2), build.len);
    try testing.expectEqual(next_before, tasks.next_id);
    var days = try l.tree.days(alloc, "build");
    defer days.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), days.items.len);
    try testing.expectEqual(daylog.dayOf(today), days.items[0].day);
    // The compacted lines say when each task was last touched, not now.
    const page = try l.history(alloc, "build", 0, 10);
    defer freePage(alloc, page);
    for (page.events) |e| {
        try testing.expectEqualStrings("compacted", e.op);
        try testing.expectEqual(yesterday, e.at_ms);
    }
    for (build) |t| {
        if (std.mem.eql(u8, t.title, "keep me")) {
            try testing.expectEqual(@as(Tasks.Id, 0x2222), t.owner);
            try testing.expectEqual(Tasks.State.open, t.state);
        } else {
            try testing.expectEqual(Tasks.State.closed, t.state);
        }
    }
}

test "TaskLog: 重放含 joined/left 的记录得到同样的成员与 spans" {
    const alloc = testing.allocator;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        alloc.free(dir);
    }

    const at: i64 = 1_700_000_000_000;
    {
        var tasks: Tasks = .init(alloc, .{});
        defer tasks.deinit();
        var l = try TaskLog.open(alloc, io, dir);
        defer l.deinit();

        const id = try mk(&tasks, "build", "ship it", .other);
        l.append(at, .created, tasks.get(id).?);
        try tasks.join(id, "开发", "dev", 0x2222, "claude-code aaaa1111", at + 10, true);
        l.appendMember(at + 10, .joined, tasks.get(id).?, .{ .alias = "开发", .id = 0x2222, .session = "claude-code aaaa1111" });
        try tasks.join(id, "测试", "test", 0x3333, "claude-code bbbb2222", at + 20, false);
        l.appendMember(at + 20, .joined, tasks.get(id).?, .{ .alias = "测试", .id = 0x3333, .session = "claude-code bbbb2222" });
        tasks.forgetWithoutRecord(0x3333, at + 30);
        l.appendMember(at + 30, .left, tasks.get(id).?, .{ .alias = "测试", .id = 0x3333, .session = "claude-code bbbb2222" });

        const page = try l.history(alloc, "build", 0, 10);
        defer TaskLog.freePage(alloc, page);
        try testing.expectEqualStrings("joined", page.events[1].op);
        try testing.expectEqualStrings("开发", page.events[1].alias);
        try testing.expectEqual(@as(Tasks.Id, 0x2222), page.events[1].member);
        try testing.expectEqualStrings("left", page.events[3].op);
    }

    var again: Tasks = .init(alloc, .{});
    defer again.deinit();
    var l = try TaskLog.open(alloc, io, dir);
    defer l.deinit();
    l.restore(&again);

    const t = again.get(1).?;
    try testing.expectEqual(@as(Tasks.Id, 0x2222), t.owner);
    try testing.expectEqual(@as(usize, 2), t.members.len);
    try testing.expectEqualStrings("测试", t.members[1].alias);
    try testing.expectEqual(Tasks.Slot.vacated, t.members[1].slot);
    try testing.expectEqual(Tasks.Slot.filled, t.members[0].slot);

    try testing.expectEqual(@as(usize, 2), t.spans.len);
    try testing.expectEqualStrings("开发", t.spans[0].alias);
    try testing.expectEqual(at + 10, t.spans[0].from_ms);
    try testing.expectEqual(@as(?i64, null), t.spans[0].to_ms);
    try testing.expectEqualStrings("claude-code bbbb2222", t.spans[1].session);
    try testing.expectEqual(at + 20, t.spans[1].from_ms);
    try testing.expectEqual(@as(?i64, at + 30), t.spans[1].to_ms);
}

test "TaskLog: 只认旧 op 的重放读新记录，任务与 owner 仍在" {
    // The replay never read `op`, so there is no old-op allow-list to
    // shadow. This reads the new lines the way the pre-squad reader did:
    // only the old keys, ignoring the rest, and takes only the old ops.
    const alloc = testing.allocator;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        alloc.free(dir);
    }

    var tasks: Tasks = .init(alloc, .{});
    defer tasks.deinit();
    var l = try TaskLog.open(alloc, io, dir);
    defer l.deinit();

    const at: i64 = 1_700_000_000_000;
    const id = try mk(&tasks, "build", "ship it", .other);
    l.append(at, .created, tasks.get(id).?);
    try tasks.join(id, "开发", "dev", 0x2222, "claude-code aaaa1111", at + 10, true);
    l.appendMember(at + 10, .joined, tasks.get(id).?, .{ .alias = "开发", .id = 0x2222, .session = "x" });

    const page = try l.history(alloc, "build", 0, 10);
    defer TaskLog.freePage(alloc, page);
    try testing.expectEqualStrings("joined", page.events[1].op);

    // Read every day file of the group and replay it with the old rules.
    var old: Tasks = .init(alloc, .{});
    defer old.deinit();
    var days = try l.tree.daysIn(alloc, "build");
    defer days.deinit(alloc);
    for (days.items) |day| {
        const path = try l.tree.partPathIn(alloc, "build", day.day, day.part);
        defer alloc.free(path);
        const bytes = try std.Io.Dir.readFileAlloc(.cwd(), io, path, alloc, .limited(1 << 20));
        defer alloc.free(bytes);
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            var arena: std.heap.ArenaAllocator = .init(alloc);
            defer arena.deinit();
            const obj = (try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), line, .{})).object;
            const task: Tasks.TaskId = @intCast(obj.get("task").?.integer);
            const owner = try std.fmt.parseUnsigned(Tasks.Id, str(obj, "owner").?, 0);
            if (old.get(task) == null) {
                try old.restore(.{ .id = task, .group = str(obj, "group").?, .title = str(obj, "title").?, .owner = owner });
            } else {
                try old.assign(task, owner);
            }
        }
    }
    try testing.expectEqual(@as(Tasks.Id, 0x2222), old.get(id).?.owner);
    try testing.expectEqualStrings("ship it", old.get(id).?.title);
}

test "TaskLog: 没有成员的任务写出的行里没有 members" {
    const alloc = testing.allocator;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        alloc.free(dir);
    }

    var tasks: Tasks = .init(alloc, .{});
    defer tasks.deinit();
    var l = try TaskLog.open(alloc, io, dir);
    defer l.deinit();

    const id = try mk(&tasks, "build", "old", .other);
    try tasks.assign(id, 0x2222);
    // Reading it as a one-place squad must not change what is written.
    const ms = try Tasks.membersOf(alloc, tasks.get(id).?);
    alloc.free(ms);
    l.append(1_700_000_000_000, .assigned, tasks.get(id).?);

    var days = try l.tree.daysIn(alloc, "build");
    defer days.deinit(alloc);
    const path = try l.tree.partPathIn(alloc, "build", days.items[0].day, days.items[0].part);
    defer alloc.free(path);
    const bytes = try std.Io.Dir.readFileAlloc(.cwd(), io, path, alloc, .limited(1 << 20));
    defer alloc.free(bytes);
    try testing.expect(std.mem.indexOf(u8, bytes, "members") == null);
    try testing.expect(std.mem.indexOf(u8, bytes, "joined") == null);
}

test "TaskLog: 2470 回填的 session 重放后不丢，换 session 的两段 span 也一样" {
    const alloc = testing.allocator;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        alloc.free(dir);
    }

    const at: i64 = 1_700_000_000_000;
    {
        var tasks: Tasks = .init(alloc, .{});
        defer tasks.deinit();
        var l = try TaskLog.open(alloc, io, dir);
        defer l.deinit();

        const id = try mk(&tasks, "build", "ship it", .other);
        l.append(at, .created, tasks.get(id).?);
        try tasks.join(id, "开发", "dev", 0x2222, "", at + 10, true);
        l.appendMember(at + 10, .joined, tasks.get(id).?, .{ .alias = "开发", .id = 0x2222, .session = "" });

        var changed: std.ArrayListUnmanaged(Tasks.TaskId) = .empty;
        defer changed.deinit(alloc);
        try tasks.noteSession(alloc, 0x2222, "claude-code aaaa1111", at + 20, &changed);
        l.appendMember(at + 20, .session, tasks.get(id).?, .{ .alias = "开发", .id = 0x2222, .session = "claude-code aaaa1111" });
        try tasks.noteSession(alloc, 0x2222, "claude-code bbbb2222", at + 30, &changed);
        l.appendMember(at + 30, .session, tasks.get(id).?, .{ .alias = "开发", .id = 0x2222, .session = "claude-code bbbb2222" });
    }

    var again: Tasks = .init(alloc, .{});
    defer again.deinit();
    var l = try TaskLog.open(alloc, io, dir);
    defer l.deinit();
    l.restore(&again);

    const t = again.get(1).?;
    try testing.expectEqualStrings("claude-code bbbb2222", t.members[0].session);
    try testing.expectEqual(@as(usize, 2), t.spans.len);
    try testing.expectEqualStrings("claude-code aaaa1111", t.spans[0].session);
    try testing.expectEqual(at + 10, t.spans[0].from_ms);
    try testing.expectEqual(@as(?i64, at + 30), t.spans[0].to_ms);
    try testing.expectEqualStrings("claude-code bbbb2222", t.spans[1].session);
    try testing.expectEqual(at + 30, t.spans[1].from_ms);
    try testing.expectEqual(@as(?i64, null), t.spans[1].to_ms);
}

test "3499: the v2 record -- body, acceptance, maker, related, dispatch, reason, conclusion -- survives a restart" {
    const alloc = testing.allocator;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        alloc.free(dir);
    }

    const at: i64 = 1_700_000_000_000;
    var body_buf: [180]u8 = undefined;
    const body = b: {
        var i: usize = 0;
        while (i < 60) : (i += 1) @memcpy(body_buf[i * 3 ..][0..3], "任");
        break :b body_buf[0..180];
    };
    var id: Tasks.TaskId = 0;

    {
        var tasks: Tasks = .init(alloc, .{});
        defer tasks.deinit();
        var l = try TaskLog.open(alloc, io, dir);
        defer l.deinit();

        id = try tasks.create("build", "ship it", body, "点名测试带基线通过", .feature, 0x1111, &.{});
        l.append(at, .created, tasks.get(id).?);

        // A failed attempt, then one that landed. Both are lines.
        l.appendDispatch(at + 1, tasks.get(id).?, .{
            .seat = "",
            .terminal = 0x2222,
            .session = "",
            .text = "the instruction",
            .sent = false,
            .why = "DraftInLine",
        });
        try tasks.assign(id, 0x2222);
        try tasks.markDispatched(id, "", 0x2222, "", at + 2);
        l.appendDispatch(at + 2, tasks.get(id).?, .{
            .seat = "",
            .terminal = 0x2222,
            .session = "claude-code s1",
            .text = "the instruction",
            .sent = true,
        });
        try tasks.setProgress(id, 0x2222, .blocked, "waiting on a review", "");
        l.appendProgress(at + 3, tasks.get(id).?, "waiting on a review");
        try tasks.close(id, "checked by hand");
        l.appendClosed(at + 4, tasks.get(id).?, "checked by hand");
    }

    var tasks: Tasks = .init(alloc, .{});
    defer tasks.deinit();
    var l = try TaskLog.open(alloc, io, dir);
    defer l.deinit();
    l.restore(&tasks);

    const back = tasks.get(id).?;
    try testing.expectEqualStrings(body, back.body);
    try testing.expectEqualStrings("点名测试带基线通过", back.acceptance);
    try testing.expectEqual(@as(Tasks.Id, 0x1111), back.creator);
    try testing.expectEqual(Tasks.State.closed, back.state);
    try testing.expectEqual(Tasks.Progress.blocked, back.progress);
    // On the task, not only on the closing line: a compaction writes the
    // task and would otherwise lose it.
    try testing.expectEqualStrings("checked by hand", back.conclusion);
    // The successful dispatch's mark came back: the guard still knows.
    try testing.expectEqual(@as(usize, 1), back.dispatched.len);
    try testing.expectEqual(@as(Tasks.Id, 0x2222), back.dispatched[0].id);

    const page = try l.history(alloc, "build", 0, 20);
    defer freePage(alloc, page);
    var saw_failed = false;
    var saw_sent = false;
    var saw_reason = false;
    var saw_conclusion = false;
    for (page.events) |e| {
        if (std.mem.eql(u8, e.op, "dispatched")) {
            const d = e.dispatch orelse continue;
            try testing.expectEqualStrings("the instruction", d.text);
            // **The historical recipient is on the line**, so a later
            // reassignment cannot change who history says was sent it.
            try testing.expectEqual(@as(Tasks.Id, 0x2222), d.terminal);
            if (!d.sent) {
                saw_failed = true;
                try testing.expectEqualStrings("DraftInLine", d.why);
            } else {
                saw_sent = true;
                try testing.expectEqualStrings("claude-code s1", d.session);
            }
        }
        if (std.mem.eql(u8, e.op, "progressed")) {
            try testing.expectEqualStrings("waiting on a review", e.reason);
            saw_reason = true;
        }
        if (std.mem.eql(u8, e.op, "closed")) {
            try testing.expectEqualStrings("checked by hand", e.conclusion);
            saw_conclusion = true;
        }
    }
    try testing.expect(saw_failed and saw_sent);
    try testing.expect(saw_reason);
    try testing.expect(saw_conclusion);
}

test "3499: compaction does not lose a close conclusion or a cancellation reason" {
    const alloc = testing.allocator;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        alloc.free(dir);
    }

    const yesterday: i64 = 1_700_000_000_000;
    const today: i64 = yesterday + std.time.ms_per_day;
    var id_closed: Tasks.TaskId = 0;
    var id_cancelled: Tasks.TaskId = 0;
    {
        var tasks: Tasks = .init(alloc, .{});
        defer tasks.deinit();
        var l = try TaskLog.open(alloc, io, dir);
        defer l.deinit();

        id_closed = try mk(&tasks, "build", "closed", .bug);
        l.append(yesterday, .created, tasks.get(id_closed).?);
        // The task and its line say the same thing, as they do in the app:
        // the task carries it so a compaction cannot lose it.
        try tasks.close(id_closed, "checked, and it holds");
        l.appendClosed(yesterday, tasks.get(id_closed).?, "checked, and it holds");

        id_cancelled = try mk(&tasks, "build", "cancelled", .feature);
        l.append(yesterday, .created, tasks.get(id_cancelled).?);
        try tasks.cancel(id_cancelled, "no longer wanted");
        l.appendCancelled(yesterday, tasks.get(id_cancelled).?, "no longer wanted");

        const got = l.compact(&tasks, today);
        try testing.expectEqual(@as(usize, 1), got.files);
    }

    var tasks: Tasks = .init(alloc, .{});
    defer tasks.deinit();
    var l = try TaskLog.open(alloc, io, dir);
    defer l.deinit();
    l.restore(&tasks);

    try testing.expectEqualStrings("checked, and it holds", tasks.get(id_closed).?.conclusion);
    try testing.expectEqualStrings("no longer wanted", tasks.get(id_cancelled).?.cancel_reason);
}

test "3499: a closed line from before the conclusion existed still comes back closed" {
    const alloc = testing.allocator;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        alloc.free(dir);
    }

    var tasks: Tasks = .init(alloc, .{});
    defer tasks.deinit();
    var l = try TaskLog.open(alloc, io, dir);
    defer l.deinit();

    // No `body`, no `conclusion`: what a line from before v2 looks like.
    l.applyLine(&tasks,
        \\{"seq":1,"at_ms":1700000000000,"op":"created","task":7,"group":"build","title":"from before","owner":"0x0","state":"open","progress":"queued"}
    );
    l.applyLine(&tasks,
        \\{"seq":2,"at_ms":1700000000001,"op":"closed","task":7,"group":"build","title":"from before","owner":"0x0","state":"closed","progress":"done"}
    );
    const t = tasks.get(7).?;
    try testing.expectEqual(Tasks.State.closed, t.state);
    try testing.expectEqualStrings("", t.body);
    try testing.expectEqual(@as(Tasks.Id, Tasks.nobody), t.creator);
}

test "TaskLog: 任务的 worktree 状态重启后还在；没写过的旧记录读出来是 unset" {
    const alloc = testing.allocator;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        alloc.free(dir);
    }
    const at: i64 = 1_700_000_000_000;
    {
        var tasks: Tasks = .init(alloc, .{});
        defer tasks.deinit();
        var l = try TaskLog.open(alloc, io, dir);
        defer l.deinit();
        const one = try mk(&tasks, "build", "planned", .bug);
        l.append(at, .created, tasks.get(one).?);
        try tasks.setWorktree(one, .planned);
        l.append(at + 1, .edited, tasks.get(one).?);
        try tasks.setWorktree(one, .made);
        l.append(at + 2, .edited, tasks.get(one).?);
        // One that was never asked: its lines say nothing of a tree.
        const two = try mk(&tasks, "build", "old", .other);
        l.append(at, .created, tasks.get(two).?);
    }

    var again: Tasks = .init(alloc, .{});
    defer again.deinit();
    var l = try TaskLog.open(alloc, io, dir);
    defer l.deinit();
    l.restore(&again);
    try testing.expectEqual(Tasks.WorktreeState.made, again.get(1).?.worktree);
    try testing.expectEqual(Tasks.WorktreeState.unset, again.get(2).?.worktree);
}
