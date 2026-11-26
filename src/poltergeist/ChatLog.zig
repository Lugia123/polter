//! What was said, written down.
//!
//! The chat itself lives in memory and is deliberately small: it trims as it
//! grows, and the supervisor compacts it on purpose to keep the agents'
//! context free. That is the right shape for a working set and the wrong
//! shape for a record. Unattended overnight is the case this whole feature
//! exists for, and the morning after has to have something to read.
//!
//! So this is append-only and **nothing removes anything**. A message
//! trimmed out of memory is still here; a range the supervisor compacted
//! away is still here, with the summary written after it rather than over
//! it. The file says what happened, not what the agents currently hold.
//!
//! One line of JSON per message. That makes it greppable with the tools
//! anybody already has, recoverable if the tail is torn off by a crash, and
//! writable without reading anything back.
//!
//! It is written twice, into two shapes with different jobs. `chat.jsonl`
//! is the **stream**: one flat file, rotated by size, which the archive
//! follows by seq and which therefore has to stay boring. `<group>/<date>
//! .jsonl` is the **record**: what a person greps the next morning and what
//! `group_history` pages through, never rotated and never trimmed. The
//! record is the fuller of the two, because the stream forgets. See the
//! section beginning "the record" below, and `dev-docs/poltergeist/storage.md`.
//!
//! Kept out of `Chat.zig` so that the model stays pure -- no allocation
//! beyond its registry, no clock, no filesystem. The host owns the side
//! effects, which is also why it can be turned off entirely.

const ChatLog = @This();

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const Bus = @import("Bus.zig");
const Chat = @import("Chat.zig");
const daylog = @import("daylog.zig");
pub const Range = @import("ChatRange.zig");

// The record's shape -- how a name becomes a directory, what a day is, and
// the day files themselves -- lives in `daylog.zig` rather than here,
// because the terminal transcript writes the same shape and there must be
// one rule about it rather than two. See that file's header.
const Tree = daylog.GroupTree;
const openAppend = daylog.openAppend;
const encodeGroup = daylog.encodeSegment;
const dayOf = daylog.dayOf;
const day_bytes = daylog.day_bytes;
const max_segment = daylog.max_segment;

const log = std.log.scoped(.poltergeist);

/// Rotate once the file passes this. Two generations are kept, so the disk
/// cost is bounded at roughly twice this.
///
/// Chat here is agents pasting code and logs at each other, so this is far
/// larger than the 512KB the ssh cache settles for. A night of it should
/// fit without rotating at all.
const rotate_bytes: u64 = 8 * 1024 * 1024;

/// Most messages one `history` call will ever hand back.
///
/// A wall against a caller that asks for the whole night in one go: the
/// page is built in memory, strings and all, before anybody sees it.
const max_history_limit: usize = 200;

/// How far back one `history` call will read before giving up.
///
/// A group that said little on a busy machine can sit behind megabytes of
/// other groups' traffic. Reading is quiet work happening while somebody
/// holds page-up, so it is bounded and allowed to come back short: the
/// caller simply asks again.
const history_scan_bytes: u64 = 2 * 1024 * 1024;

/// The window `history` walks backwards in, one step at a time.
///
/// Larger than the 64KB buffer `append` writes through, so a single line
/// can never be too long to fit in one chunk.
const scan_chunk_bytes: usize = 128 * 1024;

/// How much of the end of a file `recoverSeq` reads looking for a seq.
const tail_probe_bytes: usize = 64 * 1024;

/// The window a forward read pulls in at once.
///
/// Larger than the 64KB buffer `append` writes through, so a whole line
/// always fits and a window with no newline in it means bad data rather
/// than a line the reader is simply too small to see.
const tail_chunk_bytes: usize = 128 * 1024;

alloc: Allocator,
io: std.Io,

/// `<state>/chat`. Owned. Both shapes live under it.
dir: []const u8,

/// Where the current stream generation lives. Owned.
path: []const u8,

file: std.Io.File,
written: u64,

/// Whether `file` is open. False between `closeHandles` and
/// `reopenHandles`, and after a reopen that failed: `append` then writes
/// nothing, because a closed descriptor's number can be anybody's by then.
stream_open: bool = true,

/// The log's own sequence number: global, monotonic, shared by every
/// group, and recovered from the file rather than restarted.
///
/// `Chat.Message.seq` cannot serve here -- it counts from 1 per group
/// and per process, so two nights of one file hold two `build/seq=7`
/// and anything paging by it reads the wrong run.
next_seq: u64,

/// The record: `<group>/<YYYY-MM-DD>.jsonl` under `dir`.
tree: Tree,

pub const Error = Allocator.Error || error{
    XdgLookupFailed,
    OpenFailed,
};

/// A place in the log, as a reader that has to come back to it needs it.
///
/// `seq` is the only field that means anything: it survives rotation, it is
/// what the plugin confirms, and it is what a scan can always find again.
/// `offset` and `inode` are a shortcut and nothing more -- they are checked
/// before they are believed, and a mark whose shortcut does not check out
/// is still a perfectly good mark.
pub const Mark = struct {
    /// Everything up to and including this seq is behind the reader.
    seq: u64 = 0,

    /// A byte offset, in the file `inode` names, at or before the first
    /// unread line. Zero when there is no hint.
    ///
    /// At or *before*, deliberately. A plugin that confirms half a batch
    /// leaves the cursor in the middle of a window; recording the start of
    /// that window keeps the hint honest and costs one batch of skipping
    /// instead of a scan of the whole file.
    offset: u64 = 0,

    /// Which file `offset` was measured in. Zero when there is no hint.
    ///
    /// Without it an offset cannot be trusted at all: rotation renames the
    /// current generation aside and starts a new file at zero, so a bare
    /// offset afterwards points at an arbitrary byte of a different file
    /// while looking entirely legal.
    inode: u64 = 0,
};

/// Where the log lives under a state directory. Caller owns it.
///
/// Exported because the archive reads the same file from another thread and
/// must not learn the layout a second time.
pub fn defaultPath(alloc: Allocator, state_dir: []const u8) Allocator.Error![]const u8 {
    return std.fs.path.join(alloc, &.{ state_dir, "chat", "chat.jsonl" });
}

/// The highest seq the log has handed out, or 0 for a log nothing has been
/// written into.
///
/// What a member joining a group with no history has to be barred from.
/// The group in memory cannot answer that: after a restart it is empty
/// while the file still holds last night, so the only honest bound is
/// where the file has got to.
pub fn head(self: *const ChatLog) u64 {
    return self.next_seq - 1;
}

/// Open, or reopen, the log under the state directory.
pub fn open(alloc: Allocator, io: std.Io, state_dir: []const u8) Error!ChatLog {
    const dir = std.fs.path.join(alloc, &.{ state_dir, "chat" }) catch
        return error.OutOfMemory;
    errdefer alloc.free(dir);

    std.Io.Dir.cwd().createDirPath(io, dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => {
            log.warn("chat log: could not make {s} err={}", .{ dir, err });
            return error.OpenFailed;
        },
    };

    const path = defaultPath(alloc, state_dir) catch return error.OutOfMemory;
    errdefer alloc.free(path);

    const file = openAppend(io, path) catch return error.OpenFailed;

    // Where the end is. Tracked from here on rather than asked for again:
    // every write goes at this offset and advances it, so appending costs
    // no extra syscall and two Polters cannot interleave into one line.
    const written = if (file.stat(io)) |st| st.size else |_| 0;

    var self: ChatLog = .{
        .alloc = alloc,
        .io = io,
        .dir = dir,
        .path = path,
        .file = file,
        .written = written,
        .next_seq = 1,
        .tree = .{
            .owner = .chat,
            .alloc = alloc,
            .io = io,
            .dir = dir,
            .label = "chat log",
            // Only the chat record numbers its lines, so only the chat
            // record can say how far the record already goes.
            .probe = tailSeq,
        },
    };

    // In that order: the tail has to be whole before anything tries to
    // read a line out of it.
    self.patchTornTail();
    self.next_seq = self.recoverSeq() + 1;

    // Last, because it reads the stream back and writes into the record,
    // and both want the tail whole and the numbering settled first.
    self.backfill();
    return self;
}

/// Finish a line the last run died in the middle of.
///
/// A crash between two `writePositionalAll` calls leaves a half line with
/// no newline after it, and the next append would run straight into it --
/// one line holding the end of one message and all of another. Closing it
/// here costs one syscall at startup and lets every reader below assume
/// that a newline ends a line and nothing else does.
///
/// If the write fails there is nothing to be done: appending is about to
/// fail for the same reason.
fn patchTornTail(self: *ChatLog) void {
    if (self.written == 0) return;

    var last: [1]u8 = undefined;
    const n = self.file.readPositionalAll(self.io, &last, self.written - 1) catch return;
    if (n != 1 or last[0] == '\n') return;

    self.file.writePositionalAll(self.io, "\n", self.written) catch return;
    self.written += 1;
}

/// The highest seq the log already holds, or 0 for a log with none.
///
/// The rotated generation is the fallback rather than a nicety: a restart
/// just after a rotation finds the current file empty, and counting from 1
/// again would hand out numbers `.1` is already full of. Which generation
/// holds the larger numbers is never compared, because it never has to be
/// -- `rotateIfFull` clears `written` and leaves `next_seq` alone, so the
/// new file always continues where the old one stopped.
fn recoverSeq(self: *ChatLog) u64 {
    if (tailSeq(self.alloc, self.io, self.file, self.written)) |seq| return seq;

    const old = std.fmt.allocPrint(self.alloc, "{s}.1", .{self.path}) catch return 0;
    defer self.alloc.free(old);

    const file = std.Io.Dir.openFileAbsolute(self.io, old, .{}) catch return 0;
    defer file.close(self.io);

    const end = if (file.stat(self.io)) |st| st.size else |_| return 0;
    return tailSeq(self.alloc, self.io, file, end) orelse 0;
}

/// The seq of the last usable line in the first `tail_probe_bytes` back
/// from `end`, or null when there is none to be had.
fn tailSeq(alloc: Allocator, io: std.Io, file: std.Io.File, end: u64) ?u64 {
    if (end == 0) return null;

    var buf: [tail_probe_bytes]u8 = undefined;
    const want: usize = @intCast(@min(end, tail_probe_bytes));
    const n = file.readPositionalAll(io, buf[0..want], end - want) catch return null;

    // Anything after the last newline is not a line yet. The current file
    // has had its tail closed by now, but a rotated one is whatever it was
    // when it was renamed away.
    const complete = std.mem.lastIndexOfScalar(u8, buf[0..n], '\n') orelse return null;

    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();

    var rest = buf[0..complete];
    while (rest.len > 0) {
        const nl = std.mem.lastIndexOfScalar(u8, rest, '\n');
        const line = if (nl) |i| rest[i + 1 ..] else rest;
        rest = if (nl) |i| rest[0..i] else rest[0..0];

        _ = arena.reset(.retain_capacity);
        if (parseLine(arena.allocator(), line)) |parsed| {
            if (parsed.seq != 0) return parsed.seq;
        }
    }
    return null;
}

/// One line of the file, read back.
///
/// Every field has a default because lines written by an older Polter have
/// no `seq` at all, and a reader that refused them would turn one upgrade
/// into a hole in the record.
const Line = struct {
    seq: u64 = 0,
    at_ms: i64 = 0,
    group: []const u8 = "",
    from: []const u8 = "",
    author: []const u8 = "",
    summary: bool = false,
    text: []const u8 = "",

    /// Absent on every line written before squads: the public channel.
    channel: u64 = 0,

    /// A summary's start, as a log seq. Absent: not known (task 2494).
    covers_from_log: u64 = 0,

    /// The terminals this named, each with the title it had at the time
    /// (task 2669). **Null and not empty when the key is absent.**
    ///
    /// The two are different facts and this is the field that tells them
    /// apart: `[]` is "this message named nobody", and it is what every
    /// line written from now on says; absent is "the Polter that wrote this
    /// did not record names at all", which is every line already on disk.
    /// A reader that flattened them would draw a message from last week as
    /// having deliberately addressed nobody.
    mentions: ?[]const Mention = null,

    /// The role the speaker wore, as `PersonaStore` keys it. `""` is a real
    /// answer -- the terminal wore no role -- and is written out. Absent is
    /// "not recorded", on the same lines `mentions` is absent on.
    role: ?[]const u8 = null,
};

/// One line's mention, as it was written down (task 2669).
const Mention = struct {
    /// Written as the same `0x…` text `from` is, so a person reading the
    /// file by eye compares two ids the same way.
    id: []const u8 = "",

    /// What the terminal was called at that moment. Kept because a title
    /// moves with the terminal's work: without this the record could only
    /// say which id was named, which is nothing a person can read.
    title: []const u8 = "",
};

/// Read one line back, or null if it is not one.
///
/// Everything it hands back points into `arena` or into `bytes`; the
/// caller is expected to be holding a scratch arena it resets per line.
fn parseLine(arena: Allocator, bytes: []const u8) ?Line {
    return std.json.parseFromSliceLeaky(Line, arena, bytes, .{
        .ignore_unknown_fields = true,
    }) catch null;
}

/// The same, except that an allocator which failed is not a line that will
/// not parse.
///
/// The backwards walk can afford to conflate those two: it drops the line
/// out of a page somebody is scrolling, and the same page is asked for
/// again a moment later. A forward read cannot. It moves the cursor past
/// every line it decides is unusable, so a line called unreadable because
/// memory was short for an instant is a message no archive is ever handed
/// and nothing anywhere says so -- the one failure this whole design is
/// built to make impossible.
fn parseLineStrict(arena: Allocator, bytes: []const u8) Allocator.Error!?Line {
    return std.json.parseFromSliceLeaky(Line, arena, bytes, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

pub fn deinit(self: *ChatLog) void {
    self.tree.deinit();
    if (self.stream_open) self.file.close(self.io);
    self.alloc.free(self.path);
    self.alloc.free(self.dir);
    self.* = undefined;
}

/// Let go of every open file: the stream and the day file being appended to.
///
/// For a rename, which replaces the files these point at. A handle kept
/// across it follows the file it was opened on -- into the backup.
pub fn closeHandles(self: *ChatLog) void {
    self.tree.close();
    if (self.stream_open) self.file.close(self.io);
    self.stream_open = false;
}

/// Open the stream again, from whatever is now there. The numbering is the
/// log's own and does not move: a rename changes a field in a line, never
/// a seq. The day file reopens by itself at the next write.
pub fn reopenHandles(self: *ChatLog) void {
    if (self.stream_open) return;

    self.file = openAppend(self.io, self.path) catch |err| {
        log.warn("chat log: could not reopen the stream err={}", .{err});
        return;
    };
    self.stream_open = true;
    self.written = if (self.file.stat(self.io)) |st| st.size else |_| 0;
    self.patchTornTail();
}

/// Write one message down, and say where it landed.
///
/// Returns the seq it wrote, or 0 when nothing reached the disk. Zero
/// is the same answer the caller gets when there is no log at all, and
/// it means the same thing: this message cannot be paged back to.
///
/// Failure is logged once and otherwise swallowed: a full disk must not
/// stop the terminals talking to each other. The record is worth having,
/// and it is not worth more than the thing it records.
///
/// **No snapshot, so `null` goes down** (task 2669): the line this writes
/// has no `mentions` key and no `role` key, and reads back as "not
/// recorded" -- the same answer every line already on disk gives. A caller
/// that knows what the message named, even if what it knows is "nobody",
/// calls `appendAbout` and says so; the two are different facts and a
/// reader can tell them apart.
pub fn append(
    self: *ChatLog,
    group: []const u8,
    from: Bus.Id,
    author: []const u8,
    at_ms: i64,
    summary: bool,
    text: []const u8,
    channel: u64,
) u64 {
    return self.appendAll(group, from, author, at_ms, summary, text, channel, 0, null);
}

/// `append`, with what was true of the message when it was posted: who it
/// named and what each was called, and the speaker's role (`Chat.About`).
/// **This is the door the host writes through**, and `About.none` is how it
/// says "nobody, no role" -- which lands on disk as an empty list and an
/// empty string, a fact somebody stood behind, rather than as the absent
/// keys `append` leaves.
pub fn appendAbout(
    self: *ChatLog,
    group: []const u8,
    from: Bus.Id,
    author: []const u8,
    at_ms: i64,
    summary: bool,
    text: []const u8,
    channel: u64,
    about: Chat.About,
) u64 {
    return self.appendAll(group, from, author, at_ms, summary, text, channel, 0, about);
}

/// `append`, for a summary that says where it starts: `covers_log` is the
/// log seq of the first message it replaced (0: not known). A member kept
/// out of the history before that point is not given the summary by
/// `group_history` -- it recaps what they were barred from (`hiddenFrom`).
///
/// **No snapshot, so `null` goes down**: see `appendAll`, which writes the
/// two fields only when it is handed an `About`. A line this writes says
/// nothing at all about names or roles, which is a different fact from a
/// line that says there were none -- and the reader can tell them apart.
pub fn appendCovering(
    self: *ChatLog,
    group: []const u8,
    from: Bus.Id,
    author: []const u8,
    at_ms: i64,
    summary: bool,
    text: []const u8,
    channel: u64,
    covers_log: u64,
) u64 {
    return self.appendAll(group, from, author, at_ms, summary, text, channel, covers_log, null);
}

/// The one writer. Every other `append*` is a name for a particular
/// combination of the two things that vary: where a summary starts, and
/// what was true of the message when it was posted (`Chat.About`). Written
/// this way round so that a new caller cannot pick up the writing rules
/// without also being handed the snapshot fields -- leaving one out is a
/// value it has to say, not a thing it can forget.
///
/// **`about` is optional, and `null` is a third answer that is not a
/// state.** The wrappers above are called by code that has no snapshot to
/// give -- the id-only API, and the tests -- and for those the line is
/// written with the two keys simply absent. Absent reads back as `null`,
/// which is "this line does not record names or a role"; `About.none`
/// reads back as `[]` and `""`, which is "it does, and there were none".
/// Collapsing the two would draw a message from before any of this
/// existed as one that deliberately addressed nobody.
///
/// **`pub` because the host is a caller**: `App.logChatAbout` is the one
/// place a message that was actually said is written down, and it needs
/// both of the varying things at once. The named wrappers above exist for
/// the callers that have nothing of their own to add.
pub fn appendAll(
    self: *ChatLog,
    group: []const u8,
    from: Bus.Id,
    author: []const u8,
    at_ms: i64,
    summary: bool,
    text: []const u8,
    channel: u64,
    covers_log: u64,
    about: ?Chat.About,
) u64 {
    if (!self.stream_open) {
        self.reopenHandles();
        if (!self.stream_open) return 0;
    }
    self.rotateIfFull();

    // Taken before anything can go wrong, and never given back. A gap in
    // the numbering is harmless -- all anybody asks of it is that it only
    // goes up -- whereas handing the same number out twice would leave a
    // cursor pointing at two different lines.
    const seq = self.next_seq;
    self.next_seq += 1;

    var buf: [64 * 1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    var s: std.json.Stringify = .{ .writer = &w, .options = .{} };
    s.beginObject() catch return 0;

    // First, so that a walk backwards over the tail of the file finds it
    // without parsing much of anything else.
    s.objectField("seq") catch return 0;
    s.write(seq) catch return 0;

    s.objectField("at_ms") catch return 0;
    s.write(at_ms) catch return 0;
    s.objectField("group") catch return 0;
    s.write(group) catch return 0;
    s.objectField("from") catch return 0;
    s.print("\"0x{x:0>16}\"", .{from}) catch return 0;
    s.objectField("author") catch return 0;
    s.write(author) catch return 0;
    if (summary) {
        s.objectField("summary") catch return 0;
        s.write(true) catch return 0;
    }
    // Only when it is not the public channel, so a group that never has a
    // squad writes the lines it always wrote.
    if (channel != 0) {
        s.objectField("channel") catch return 0;
        s.write(channel) catch return 0;
    }
    if (summary and covers_log != 0) {
        s.objectField("covers_from_log") catch return 0;
        s.write(covers_log) catch return 0;
    }

    // **A caller that has no snapshot writes neither key**, and then the
    // line reads back exactly like one written before any of this existed:
    // null, "not recorded". That is the honest answer for the id-only
    // callers -- they were not told and they do not know -- and it is why
    // these two are inside the `if` rather than written empty. `About.none`
    // is the other answer, and a caller that knows the message named nobody
    // and had no role says that out loud by passing it.
    if (about) |a| {
        s.objectField("mentions") catch return 0;
        s.beginArray() catch return 0;
        for (a.mentions) |m| {
            s.beginObject() catch return 0;
            s.objectField("id") catch return 0;
            s.print("\"0x{x:0>16}\"", .{m.id}) catch return 0;
            // Skipped when empty rather than written as `""`: a missing title
            // and an empty one are the same fact here, and the line stays
            // shorter for the overwhelmingly common case.
            if (m.title.len > 0) {
                s.objectField("title") catch return 0;
                s.write(m.title) catch return 0;
            }
            s.endObject() catch return 0;
        }
        s.endArray() catch return 0;

        // Written even when empty, as the empty string: "this terminal wore no
        // role" is an answer, and leaving the key out would make the line look
        // like one written before roles were recorded at all.
        s.objectField("role") catch return 0;
        s.write(a.role) catch return 0;
    }

    s.objectField("text") catch return 0;

    // Truncated rather than dropped: a very long paste should leave a
    // record that it happened, even a partial one.
    const room = buf.len -| w.buffered().len -| 64;
    s.write(text[0..@min(text.len, room)]) catch return 0;
    s.endObject() catch return 0;
    w.writeByte('\n') catch return 0;

    const line = w.buffered();
    self.file.writePositionalAll(self.io, line, self.written) catch |err| {
        log.warn("chat log: could not write err={}", .{err});
        return 0;
    };
    self.written += line.len;

    // The record second, and only once the stream has taken it. The stream
    // is what hands out seq and what the archive follows; the record is
    // what people read. Writing it the other way round would let a full
    // disk under `chat/<group>/` cost a message rather than cost legibility.
    self.tree.write(group, at_ms, line);
    return seq;
}

/// Move the current log aside once it gets large, keeping one generation.
///
/// `written` restarts and `next_seq` deliberately does not: the numbering
/// spans both generations, which is what lets a reader walk out of the new
/// file and into the old one without the numbers going backwards.
fn rotateIfFull(self: *ChatLog) void {
    if (self.written < rotate_bytes) return;

    const old = std.fmt.allocPrint(self.alloc, "{s}.1", .{self.path}) catch return;
    defer self.alloc.free(old);

    self.file.close(self.io);

    std.Io.Dir.renameAbsolute(self.path, old, self.io) catch |err| {
        log.warn("chat log: could not rotate err={}", .{err});
    };

    self.file = openAppend(self.io, self.path) catch |err| {
        // Nothing left to write to. Say so once; `append` will keep
        // failing quietly rather than taking the app down.
        log.warn("chat log: could not reopen after rotating err={}", .{err});
        self.written = 0;
        return;
    };
    self.written = 0;
}

/// Where one record physically sits in the record: the file that holds it
/// and the bytes of its line.
///
/// **This is the identity of a line written before the log had a `seq`.**
/// Those lines are real messages and there is nothing to give them a number
/// with -- inventing one would put two different messages at the same
/// number across a restart, which is exactly what a cursor must never do.
/// What they do have is a place: the day file (and its part beside it), the
/// file's own identity, and the byte range of the line in it.
///
/// `inode` and `check` are what make the place **trustworthy** rather than
/// merely descriptive. A file replaced under the same name is a different
/// file even when its size matches, so the inode is compared; and a line
/// rewritten in place keeps the inode and the size, so the shot of its
/// exact bytes (`check`) is compared as well. Neither is the identity: the
/// identity is the place, and these two decide whether the place still
/// holds the record it did.
pub const Pos = struct {
    day: u32,
    part: u32,

    /// The file's inode, or 0 where the host cannot say. Zero is "not
    /// known", never "matches everything": a check written to conclude
    /// from it must not.
    inode: u64,

    /// The line's bytes as a half-open range `[start, end)`: `start` is
    /// its first byte and `end` is the byte after its last, so **the
    /// terminating newline is not part of the range** and `end - start`
    /// is the line's own length.
    start: u64,
    end: u64,

    /// A hash of the line's own bytes, without the terminating newline.
    ///
    /// **A checksum, not an identity.** Two different places never compare
    /// equal because of it, and a message is never looked up by it; it
    /// exists so that an in-place rewrite of the same length is caught
    /// instead of being read as the record that used to be there.
    check: u64,
};

/// One message as the log remembers it.
///
/// Everything here, strings included, belongs to the allocator passed
/// to `history`; free it with `freePage`.
pub const Entry = struct {
    seq: u64,
    at_ms: i64,
    group: []const u8,
    from: Bus.Id,
    author: []const u8,
    summary: bool,
    text: []const u8,

    /// 0 is the public channel, otherwise a task number.
    channel: u64,

    /// For a summary: the log seq of the first message it replaced, 0 when
    /// that is not known (older lines, or a message never written down).
    covers_from_log: u64,

    /// The terminals this named, each with the title it had then (task
    /// 2669). **Null means the line did not record them at all**, which is
    /// every line written before this existed; an empty slice is a message
    /// that named nobody, which is a fact about the message. Two different
    /// things, and this is where they are told apart -- a reader that
    /// collapsed them would draw last week's message as one that
    /// deliberately addressed nobody.
    ///
    /// Owned, like every other string here.
    mentions: ?[]const Chat.Mention = null,

    /// The role the speaker wore then, `""` for a terminal in no role.
    /// Null means the line did not record one, on the same terms as above.
    role: ?[]const u8 = null,

    /// Where this record sits in the record files, or null for a line that
    /// was read out of the **stream** rather than out of a day file.
    ///
    /// **No default.** Every constructor says, because "no place" and
    /// "the place at offset zero" must not be the same value: a fabricated
    /// zero position would read as the first line of the first day file,
    /// which is a real message.
    ///
    /// This is what lets a line with no `seq` be named at all -- see `Pos`.
    pos: ?Pos,
};

/// A line's mentions, copied into the shape `Entry` hands back.
///
/// **Null stays null.** A line with no `mentions` key is a message whose
/// names were never written down, and an empty array is a message that
/// named nobody; the caller gets `null` for the first and an empty slice
/// for the second, because collapsing them is exactly the reading this
/// field exists to prevent.
///
/// A mention whose id will not parse is dropped rather than turned into
/// zero: id zero is the person, and a line cannot name the person.
fn copyMentions(alloc: Allocator, line: ?[]const Mention) Allocator.Error!?[]const Chat.Mention {
    const given = line orelse return null;
    if (given.len == 0) return &.{};

    // Counted first, so that what is handed back is its own allocation and
    // the caller can free exactly what it was given. A slice into a longer
    // buffer is not a free the allocator can make sense of, and this is the
    // same trap `freePage` writes itself a note about.
    var n: usize = 0;
    for (given) |m| {
        const id = std.fmt.parseUnsigned(Bus.Id, m.id, 0) catch continue;
        if (id == Chat.user_id) continue;
        n += 1;
    }
    if (n == 0) return &.{};

    const out = try alloc.alloc(Chat.Mention, n);
    errdefer alloc.free(out);

    var done: usize = 0;
    // Titles are taken one at a time, so a failure partway frees exactly
    // the ones that were allocated and nothing else.
    errdefer for (out[0..done]) |m| if (m.title.len > 0) alloc.free(m.title);
    for (given) |m| {
        const id = std.fmt.parseUnsigned(Bus.Id, m.id, 0) catch continue;
        if (id == Chat.user_id) continue;
        out[done] = .{
            .id = id,
            .title = if (m.title.len == 0) "" else try alloc.dupe(u8, m.title),
        };
        done += 1;
    }
    return out;
}

/// One line's role, or null when the line did not record one.
///
/// The empty string is a real answer -- a terminal wearing no role -- and
/// comes back as an allocated `""` so that `Entry.role` being non-null
/// means only one thing: the record knows.
fn copyRole(alloc: Allocator, line: ?[]const u8) Allocator.Error!?[]const u8 {
    const s = line orelse return null;
    return try alloc.dupe(u8, s);
}

/// Let go of what `copyMentions` handed over. **The empty slice is static
/// and is never freed**, which is the other half of the rule that made it
/// empty in the first place -- one rule written twice, not two rules.
pub fn freeMentions(alloc: Allocator, mentions: ?[]const Chat.Mention) void {
    const m = mentions orelse return;
    if (m.len == 0) return;
    for (m) |one| if (one.title.len > 0) alloc.free(one.title);
    alloc.free(m);
}

/// The fingerprint a scan's continuation is bound to: which group, which
/// filter, and whose eyes. Exposed so that a caller combining scans (the
/// `around` walk) can hand each its own cursor under the same question.
pub fn questionFor(group: []const u8, filter: Filter, scope: Chat.Scope) u64 {
    return questionOf(group, filter, scope);
}

/// Whether `group_history` keeps `e` from a member whose bar sits at
/// `log_floor` (`Chat.Floor`). Below the bar, always. A summary besides,
/// when the member was kept out of history (`barred`) and the summary starts
/// at or below the bar, or does not say where it starts: it recaps what they
/// were kept out of, and the live read hides it for the same reason
/// (`Chat.beyondFloor`).
pub fn hiddenFrom(e: Entry, log_floor: u64, barred: bool) bool {
    if (e.seq <= log_floor) return true;
    if (!e.summary or !barred) return false;
    return e.covers_from_log == 0 or e.covers_from_log <= log_floor;
}

/// What a caller is looking for, when it is not simply "the page before
/// this one".
///
/// **This is what makes compaction a boundary rather than a suggestion.**
/// Once the group's own log stops carrying the messages a supervisor
/// compacted away, the only way back to them is here -- and paging back
/// through a night one screenful at a time to find one sentence spends
/// exactly the context the compaction was meant to save. With a date and a
/// word, an agent takes back the four lines it actually needs.
///
/// Every field is optional and they compose: a zero clock is no bound in
/// that direction, and an empty `match` matches everything.
pub const Filter = struct {
    /// Wall-clock milliseconds. `since_ms` includes its instant, `until_ms`
    /// excludes it, so two adjacent ranges neither overlap nor leave a gap.
    since_ms: i64 = 0,
    until_ms: i64 = 0,

    /// A substring of the message text. ASCII case is ignored; anything
    /// else is compared as written, which is the only thing that can be
    /// said about case without knowing the language.
    match: []const u8 = "",

    /// One channel only (task 3499): a task number, or 0 for the public
    /// one. Null keeps every channel. **This is what lets a task's detail
    /// read its own channel** without pulling the whole night in and
    /// filtering it in the open.
    channel: ?u64 = null,

    /// Whether this filter would let `text` said at `at_ms` in `channel`
    /// through.
    fn admits(self: Filter, at_ms: i64, channel: u64, text: []const u8) bool {
        if (self.since_ms != 0 and at_ms < self.since_ms) return false;
        if (self.until_ms != 0 and at_ms >= self.until_ms) return false;
        if (self.channel) |want| if (channel != want) return false;
        if (self.match.len == 0) return true;
        return std.ascii.indexOfIgnoreCase(text, self.match) != null;
    }

    /// Whether a day file could hold anything this filter wants.
    ///
    /// The cheap half of the same question: a day outside the range cannot
    /// hold a message inside it, and the file name already says which day
    /// it is. A week's search over a month of logs opens seven files
    /// instead of thirty.
    fn admitsDay(self: Filter, day: u32) bool {
        if (self.since_ms != 0 and day < daylog.dayOf(self.since_ms)) return false;
        if (self.until_ms != 0 and day > daylog.dayOf(self.until_ms)) return false;
        return true;
    }
};

pub const Page = struct {
    /// Oldest first, the same order as the file and the same order
    /// `group_read` uses. Read backwards, handed back forwards.
    entries: []const Entry,

    /// True when the walk ran out of log rather than out of room: the
    /// caller has reached the beginning and can stop asking.
    exhausted: bool,
};

/// Where a scan stopped, physically: the file, how far into it, and the
/// question it was asked under.
///
/// **A logical seq is not a resume point.** `history` walks a file
/// backwards from that file's end, so a caller that remembered only the
/// oldest seq it was given is handed the same bytes again -- and a search
/// that matches nothing spends its whole budget on that prefix on every
/// call and never reaches the older records. This is what lets such a
/// call make progress instead of asking forever.
///
/// It owns nothing, and it is only meaningful to the log that made it.
pub const ScanCursor = struct {
    /// The day file the next read starts in, by the name the record gave
    /// it.
    day: u32,
    part: u32,

    /// The top of what has been scanned: the next call reads only the
    /// part of the file **below** it. Everything from here up to `end`
    /// is already behind this round and is not read again.
    offset: u64,

    /// The upper bound of the round this cursor belongs to.
    ///
    /// **Fixed for the round, not taken from the file on every call.** A
    /// group that is still talking appends to its day file between calls;
    /// re-reading up to the new end each time would spend the whole byte
    /// budget on the same newer messages and never reach the older ones.
    /// What was appended after the round began is live traffic, read from
    /// the stream, and this scan does not look at it.
    end: u64,

    /// Which file `offset` was measured in. A file replaced under the
    /// same name is a different file, and an offset into the old one
    /// names nothing in the new one.
    ///
    /// Zero where the host has no such number: the size and the record's
    /// own listing still check the position, but a same-size replacement
    /// cannot be told apart there and this cursor is only as good as
    /// those two.
    inode: u64,

    /// A fingerprint of the question -- group, filter and scope.
    ///
    /// **A guard against mixing cursors up, never an authorization.** What
    /// a line may say is decided per line by `scope.sees` on every call;
    /// this only keeps one question's file position from being handed to
    /// another, by mistake or by a caller that changed its mind. A
    /// collision would let a mismatched cursor through and still read
    /// nothing the caller was not allowed to see.
    question: u64,
};

/// Why a walk stopped.
///
/// No field anywhere in this file defaults to one of these: a caller that
/// forgot to say would be claiming an answer it does not have.
pub const ScanStop = enum {
    /// The record ran out: there is nothing older to read.
    at_end,

    /// The page holds what was asked for. There may be more.
    full,

    /// The **first** record this page would have carried is larger than
    /// the whole output budget, so nothing was consumed. This is not
    /// `full`: there is no smaller page, and asking again with the same
    /// budget stops here again. `next` still names the record, so the
    /// caller can say which one is too big instead of showing an empty
    /// group or retrying forever.
    too_large,

    /// The byte budget ran out before the page filled. That is not the
    /// same answer as "nothing matches": the next call resumes at
    /// `ScanPage.next` and continues the search.
    budget,

    /// A file the record listed could not be opened or read, and the walk
    /// reached the end of the listing without filling the page. There is
    /// no position to continue from -- the next attempt starts from the
    /// cursor the caller already has.
    gap,
};

/// A flag a long read checks between bounded steps.
///
/// **Inside the loops, not around them.** A 2 MiB scan of a busy group is
/// tens of thousands of lines; a check only before and after it is a
/// cancellation that arrives when the work is already done. The flag is
/// atomic because the thread that sets it is the app's.
pub const Cancel = struct {
    flag: *const std.atomic.Value(bool),

    pub fn asked(self: Cancel) bool {
        return self.flag.load(.acquire);
    }
};

/// One page of a walk that can be continued.
pub const ScanPage = struct {
    /// Lowest numbered record physically examined, including filtered rows.
    scanned_seq_floor: ?u64,
    /// Oldest first, the same order as `Page.entries`.
    entries: []const Entry,

    /// The caller's flag asked to stop before the walk was done.
    ///
    /// **Not a claim about the record.** `stop` then says only "short of
    /// the page" (`budget`), `next` names the byte the walk was about to
    /// read, and nothing was consumed: the same call with that cursor
    /// continues from exactly there. A caller that is being cancelled
    /// must check this before treating the page as an answer.
    cancelled: bool,

    /// Where to continue, or null when the walk reached `at_end`. Handing
    /// it back to `historyScan` is what makes the next call read new
    /// bytes instead of the same ones.
    ///
    /// Null with `stop = .full` is the one combination that is not "the
    /// record ended": it is a caller that asked for no entries at all.
    /// Nothing was read, so there is no position to report.
    next: ?ScanCursor,

    /// Why the walk stopped. Never a default; see `ScanStop`.
    stop: ScanStop,

    /// True when the cursor named a file that is no longer the file it
    /// was: gone, truncated, or replaced. The walk did not trust the old
    /// offset -- it started again from the end of the file it could open
    /// -- because that offset may now name a different message.
    ///
    /// **A restart re-reads bytes the caller may already hold.** Staying
    /// duplicate-free is the caller's side of it: either move
    /// `before_seq` up to the oldest record already shown, or deduplicate
    /// by the record's stable identity. `before_seq` on its own only
    /// excludes what the caller chose to exclude.
    restarted: bool,

    /// True when something in the record could not be read: a file it listed
    /// that would not open, or a line in one that would not parse. Its
    /// messages are not in this page, and the walk went on past it. A caller
    /// that cares asks again from the cursor it passed rather than from the
    /// one returned.
    ///
    /// **A line the walk skipped is a gap too** (task 2793): it is cheap to
    /// step over an unreadable line, and dishonest to then call the page
    /// complete, because a message nobody can see is exactly what the reader
    /// is looking for.
    gap: bool,

    /// True when the record ran out. A gap is not the beginning: the walk
    /// cannot say what it could not read.
    pub fn exhausted(self: ScanPage) bool {
        return self.stop == .at_end and !self.gap and !self.restarted and !self.cancelled;
    }
};

pub fn freeScanPage(alloc: Allocator, page: ScanPage) void {
    for (page.entries) |e| freeEntry(alloc, e);
    alloc.free(page.entries);
}

/// Why a record could not be read back by its place.
pub const PosError = Allocator.Error || error{
    /// The place is no longer the record it was: the file is gone or is a
    /// different file, it was truncated below the place, or the bytes there
    /// changed. **Never resolved to another message.**
    Stale,

    /// There is nothing of this group at that place.
    NotFound,

    /// The record is there, and this reader may not see it.
    NotVisible,
};

/// Read the one record a `Pos` names, checking that the place still holds
/// the record it did when the position was taken.
///
/// **The check is the whole point.** A path and an offset name a byte
/// range, and a byte range is not an identity: the day file may have been
/// replaced under the same name, or a line rewritten in place at the same
/// length. The inode catches the replacement, the file's size catches a
/// truncation, and `pos.check` catches the rewrite. Any of those failing
/// is `Stale` -- the honest answer, and the one that makes the caller say
/// the target is unavailable rather than show a different message.
///
/// `pos.day`/`pos.part` are looked up in the record's own listing first:
/// an anchor naming a file this group does not have is `NotFound`, not a
/// read of some other group's file at the same path.
pub fn readPos(
    alloc: Allocator,
    io: std.Io,
    tree: *const Tree,
    group: []const u8,
    pos: Pos,
    scope: Chat.Scope,
) PosError!Entry {
    return readPosVerified(alloc, io, tree, group, pos, scope, null);
}

pub fn readPosVerified(
    alloc: Allocator,
    io: std.Io,
    tree: *const Tree,
    group: []const u8,
    pos: Pos,
    scope: Chat.Scope,
    verifier: ?*Range.Verifier,
) PosError!Entry {
    if (pos.end <= pos.start) return error.NotFound;
    const len = pos.end - pos.start;
    // `append` cannot write a line longer than the scan window, so a place
    // claiming one is not a place this log produced.
    if (len > scan_chunk_bytes) return error.NotFound;

    // The file must still be one the record lists for **this** group: a
    // day/part is a place inside one group's directory, and the name alone
    // does not establish which group's file sits there.
    var days = try tree.days(alloc, group);
    defer days.deinit(alloc);
    var listed = false;
    for (days.items) |d| {
        if (d.day == pos.day and d.part == pos.part) {
            listed = true;
            break;
        }
    }
    if (!listed) return error.NotFound;

    const path = try tree.partPath(alloc, group, pos.day, pos.part);
    defer alloc.free(path);

    const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return error.Stale;
    defer file.close(io);

    const st = file.stat(io) catch return error.Stale;

    // **Unknown is not a match.** Zero is what a host that cannot say an
    // inode writes down, and a check that treats it as agreement would
    // accept a file replaced under the same name -- including one replaced
    // with the very same bytes, where the checksum below would agree too.
    // Without this half of the identity there is nothing to verify the
    // place against, so the honest answer is `Stale`.
    const here: u64 = @intCast(st.inode);
    if (pos.inode == 0 or here == 0 or here != pos.inode) return error.Stale;
    if (st.size < pos.end) return error.Stale;

    const buf = try alloc.alloc(u8, @intCast(len));
    defer alloc.free(buf);
    const n = if (verifier) |v|
        v.read(file, pos.day, pos.part, buf, pos.start) catch return error.Stale
    else
        file.readPositionalAll(io, buf, pos.start) catch return error.Stale;
    if (n != len) return error.Stale;

    const body = if (buf.len > 0 and buf[buf.len - 1] == '\n') buf[0 .. buf.len - 1] else buf;
    if (std.hash.Wyhash.hash(0, body) != pos.check) return error.Stale;

    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const parsed = parseLine(arena.allocator(), body) orelse return error.NotFound;
    if (!std.mem.eql(u8, parsed.group, group)) return error.NotFound;
    if (!scope.sees(parsed.channel, @intCast(@max(parsed.at_ms, 0)))) return error.NotVisible;

    const from = std.fmt.parseUnsigned(Bus.Id, parsed.from, 0) catch return error.NotFound;

    const owned = try alloc.dupe(u8, parsed.group);
    errdefer alloc.free(owned);
    const author = try alloc.dupe(u8, parsed.author);
    errdefer alloc.free(author);
    const text = try alloc.dupe(u8, parsed.text);
    errdefer alloc.free(text);
    const mentions = try copyMentions(alloc, parsed.mentions);
    errdefer freeMentions(alloc, mentions);
    const role = try copyRole(alloc, parsed.role);
    errdefer if (role) |r| alloc.free(r);

    return .{
        .seq = parsed.seq,
        .at_ms = parsed.at_ms,
        .group = owned,
        .from = from,
        .author = author,
        .summary = parsed.summary,
        .text = text,
        .channel = parsed.channel,
        .covers_from_log = parsed.covers_from_log,
        .mentions = mentions,
        .role = role,
        .pos = pos,
    };
}

/// Where a **newer** walk resumes: the file, the byte below the next
/// record, the round's own upper bound, and the question it answers.
///
/// The mirror of `ScanCursor`, because a conversation is read in both
/// directions from a target and only one of them walks backwards.
pub const ForwardCursor = struct {
    day: u32,
    part: u32,
    offset: u64,
    end: u64,
    inode: u64,
    question: u64,
};

/// One page of a walk towards newer records.
pub const ForwardPage = struct {
    /// Oldest first, the order they were read.
    entries: []const Entry,

    /// Where to continue, or null when the captured range ran out.
    next: ?ForwardCursor,
    stop: ScanStop,
    gap: bool,

    /// The caller's flag stopped this walk. See `ScanPage.cancelled` for
    /// what that does and does not mean.
    cancelled: bool,
};

/// Messages newer than `from`, oldest first, stopping at `limit`, at the
/// captured end of the record, or at `upper_seq`.
///
/// **`upper_seq` is what keeps a moving group from being chased.** The
/// caller captured the persisted head when the question was asked; records
/// numbered above it were written afterwards and belong to the next
/// question, not this page (`contract, "History and direct around"`).
///
/// A cursor is trusted only while its file is still the one it was: a
/// replaced or truncated generation is `CursorStale`, never a read of some
/// other record at the same offset.
pub fn forwardScan(
    alloc: Allocator,
    io: std.Io,
    tree: *const Tree,
    group: []const u8,
    limit: usize,
    scope: Chat.Scope,
    upper_seq: u64,
    from: ForwardCursor,
    question: u64,
    output: ?OutputBudget,
) (Allocator.Error || error{ CursorMismatch, CursorStale, ShellExceedsBytes })!ForwardPage {
    return forwardScanCancel(alloc, io, tree, group, limit, scope, upper_seq, from, question, output, null);
}

/// `forwardScan`, with a flag checked between lines and windows.
pub fn forwardScanCancel(
    alloc: Allocator,
    io: std.Io,
    tree: *const Tree,
    group: []const u8,
    limit: usize,
    scope: Chat.Scope,
    upper_seq: u64,
    from: ForwardCursor,
    question: u64,
    output: ?OutputBudget,
    cancel: ?Cancel,
) (Allocator.Error || error{ CursorMismatch, CursorStale, ShellExceedsBytes })!ForwardPage {
    return forwardScanVerified(alloc, io, tree, group, limit, scope, upper_seq, from, question, output, cancel, null);
}

pub fn forwardScanVerified(
    alloc: Allocator,
    io: std.Io,
    tree: *const Tree,
    group: []const u8,
    limit: usize,
    scope: Chat.Scope,
    upper_seq: u64,
    from: ForwardCursor,
    question: u64,
    output: ?OutputBudget,
    cancel: ?Cancel,
    verifier: ?*Range.Verifier,
) (Allocator.Error || error{ CursorMismatch, CursorStale, ShellExceedsBytes })!ForwardPage {
    if (from.question != question) return error.CursorMismatch;
    if (output) |b| try b.validate();

    if (limit == 0) return .{ .entries = &.{}, .cancelled = false, .next = from, .stop = .full, .gap = false };

    var days = if (verifier) |v| try v.capture.days(alloc) else try tree.days(alloc, group);
    defer days.deinit(alloc);

    var idx: usize = days.items.len;
    for (days.items, 0..) |d, i| {
        if (d.day == from.day and d.part == from.part) {
            idx = i;
            break;
        }
    }
    if (idx == days.items.len) return error.CursorStale;

    var out: std.ArrayListUnmanaged(Entry) = .empty;
    errdefer {
        for (out.items) |e| freeEntry(alloc, e);
        out.deinit(alloc);
    }

    const scratch = try alloc.alloc(u8, scan_chunk_bytes);
    defer alloc.free(scratch);
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();

    var offset = from.offset;
    var end = from.end;
    const want_inode = from.inode;
    var gap = false;
    var cancelled = false;
    var scanned: u64 = 0;
    var used: usize = 0;
    var stop: ScanStop = .at_end;
    var next: ?ForwardCursor = null;

    var i = idx;
    files: while (true) {
        const d = days.items[i];
        const path = try tree.partPath(alloc, group, d.day, d.part);
        defer alloc.free(path);

        const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch {
            gap = true;
            stop = .gap;
            break :files;
        };
        defer file.close(io);

        const st = file.stat(io) catch {
            gap = true;
            stop = .gap;
            break :files;
        };
        const here: u64 = @intCast(st.inode);
        const first = i == idx;

        // **Only the file the cursor names is checked against it.** A file
        // reached during this walk was not part of that round and has no
        // identity to agree with; its own size is its bound.
        if (first) {
            if (want_inode == 0 or here == 0 or here != want_inode) return error.CursorStale;
            if (st.size < end) return error.CursorStale;

            // **The cursor must still stand on a line start.** The inode
            // catches a replaced file and the size a truncation; a
            // rewrite in place keeps both, so the one thing left to check
            // is that the byte before the cursor is still the newline
            // that ended the record before it. (A record already read is
            // never read again; only the record at the cursor matters,
            // and that one is parsed fresh.)
            if (offset > 0) {
                if (offset > st.size) return error.CursorStale;
                var b: [1]u8 = undefined;
                const got = if (verifier) |v| v.read(file, d.day, d.part, &b, offset - 1) catch return error.CursorStale else file.readPositionalAll(io, &b, offset - 1) catch return error.CursorStale;
                if (got != 1 or b[0] != '\n') return error.CursorStale;
            }
        } else end = if (verifier) |v| blk: {
            const captured = v.capture.find(d.day, d.part) orelse return error.CursorStale;
            if (here != captured.inode or st.size < captured.end) return error.CursorStale;
            break :blk captured.end;
        } else st.size;
        if (verifier) |v| {
            const captured = v.capture.find(d.day, d.part) orelse return error.CursorStale;
            if (here != captured.inode or end != captured.end) return error.CursorStale;
        }
        const file_inode: u64 = here;

        while (offset < end) {
            if (cancel) |c| if (c.asked()) {
                stop = .budget;
                cancelled = true;
                next = .{
                    .day = d.day,
                    .part = d.part,
                    .offset = offset,
                    .end = end,
                    .inode = file_inode,
                    .question = question,
                };
                break :files;
            };
            const take: usize = @intCast(@min(end - offset, scratch.len));
            const n = if (verifier) |v| v.read(file, d.day, d.part, scratch[0..take], offset) catch |err| switch (err) {
                error.CursorStale => return error.CursorStale,
                error.Cancelled => {
                    cancelled = true;
                    stop = .budget;
                    next = .{ .day = d.day, .part = d.part, .offset = offset, .end = end, .inode = file_inode, .question = question };
                    break :files;
                },
            } else file.readPositionalAll(io, scratch[0..take], offset) catch {
                gap = true;
                stop = .gap;
                break :files;
            };
            if (n != take) return error.CursorStale;
            const win = scratch[0..n];
            scanned += win.len;

            const nl = std.mem.lastIndexOfScalar(u8, win, '\n') orelse {
                // A captured partial/overlong line is unavailable, never clean EOF.
                gap = true;
                stop = .gap;
                break :files;
            };

            // **Bytes of this window already processed.** `rest` is the
            // *prefix* of complete lines, so `win.len - rest.len` would
            // count the trailing half-line as consumed -- exactly the
            // offset that made a straddling record unreadable. One counter,
            // advanced with the line.
            var consumed: usize = 0;
            var rest = win[0 .. nl + 1];
            while (rest.len > 0) {
                const e = std.mem.indexOfScalar(u8, rest, '\n').?;
                const line = rest[0..e];
                const line_start = offset + consumed;
                consumed += e + 1;
                rest = rest[e + 1 ..];

                if (cancel) |c| if (c.asked()) {
                    stop = .budget;
                    cancelled = true;
                    next = .{
                        .day = d.day,
                        .part = d.part,
                        .offset = line_start,
                        .end = end,
                        .inode = file_inode,
                        .question = question,
                    };
                    break :files;
                };

                _ = arena.reset(.retain_capacity);
                const parsed = parseLine(arena.allocator(), line) orelse {
                    if (line.len > 0) gap = true;
                    continue;
                };

                // Above the captured head: live traffic written after the
                // question was asked. The rest of the file is newer still.
                if ((upper_seq != 0 or verifier != null) and parsed.seq > upper_seq) {
                    stop = .at_end;
                    break :files;
                }
                if (!std.mem.eql(u8, parsed.group, group)) continue;
                if (!scope.sees(parsed.channel, @intCast(@max(parsed.at_ms, 0)))) continue;

                const from_id = std.fmt.parseUnsigned(Bus.Id, parsed.from, 0) catch {
                    gap = true;
                    continue;
                };
                const pos: Pos = .{
                    .day = d.day,
                    .part = d.part,
                    .inode = file_inode,
                    .start = line_start,
                    .end = line_start + @as(u64, @intCast(line.len)),
                    .check = std.hash.Wyhash.hash(0, line),
                };

                const owned = try ownEntry(alloc, parsed, pos, from_id);
                if (output) |b| {
                    const separator: usize = if (out.items.len == 0) 0 else 1;
                    const cost = outputCost(b, used, &owned, separator) orelse {
                        freeEntry(alloc, owned);
                        stop = if (out.items.len == 0) .too_large else .full;
                        next = .{
                            .day = d.day,
                            .part = d.part,
                            .offset = line_start,
                            .end = end,
                            .inode = file_inode,
                            .question = question,
                        };
                        break :files;
                    };
                    used += cost;
                }
                try out.append(alloc, owned);

                if (out.items.len >= limit) {
                    stop = .full;
                    // The cursor names the byte after this line's newline:
                    // `consumed` already moved past it.
                    next = .{
                        .day = d.day,
                        .part = d.part,
                        .offset = @min(offset + consumed, end),
                        .end = end,
                        .inode = file_inode,
                        .question = question,
                    };
                    break :files;
                }
            }
            // **Only the complete prefix is behind us.** A half-line at the
            // end of the window is re-read from its own start next time,
            // instead of being jumped over with the window's length.
            offset += @as(u64, @intCast(nl + 1));

            if (scanned >= history_scan_bytes) {
                stop = .budget;
                next = .{
                    .day = d.day,
                    .part = d.part,
                    .offset = offset,
                    .end = end,
                    .inode = file_inode,
                    .question = question,
                };
                break :files;
            }
        }

        // This file is behind the walk. A newer one is the next index down
        // (`days` is newest first); none means the captured range ended.
        if (i == 0) {
            stop = .at_end;
            break :files;
        }
        i -= 1;
        offset = 0;
    }

    if (stop == .at_end and gap) stop = .gap;
    return .{
        .entries = try out.toOwnedSlice(alloc),
        .next = next,
        .stop = stop,
        .gap = gap,
        .cancelled = cancelled,
    };
}

/// Why an `around` window is the size it is, from what each side said.
fn aroundStop(older: ScanPage, newer: ForwardPage, cancelled: bool) ScanStop {
    if (cancelled) return .budget;
    // Target already fit. An oversized neighbor remains behind its cursor.
    if (older.stop == .too_large or newer.stop == .too_large) return .full;
    if (older.stop == .gap or newer.stop == .gap) return .gap;
    if (older.stop == .budget or newer.stop == .budget) return .budget;
    if (older.stop == .full or newer.stop == .full) return .full;
    return .at_end;
}

/// One target and its neighbours, oldest first.
pub const AroundPage = struct {
    /// Older records, the target, newer records -- in conversation order.
    entries: []const Entry,

    /// Where the target is in `entries`.
    target_index: usize,

    /// Where to continue towards older records, and whether there are any.
    older: ?ScanCursor,
    older_at_end: bool,

    /// Where to continue towards newer records, and whether the captured
    /// range ended.
    newer: ?ForwardCursor,
    newer_at_end: bool,

    gap: bool,
    restarted: bool,

    /// The caller's flag stopped the neighbour walk. The target was read
    /// and is valid; one or both sides stopped early and their cursors
    /// re-read the record they did not consume.
    cancelled: bool,

    /// Why the neighbour window is the size it is: `at_end` when both
    /// sides ran out, `full` when a count stopped it, `budget`/`gap` when
    /// the walk did. **The two `*_at_end` flags are the per-side facts**;
    /// this is the page's own word, and a null cursor alone never means
    /// "there is nothing there" (see `PageEdges`).
    stop: ScanStop,
};

/// The two ends of a context page, as facts about each side.
///
/// **A null cursor and "this is the end" are different answers.** `older`
/// being null only says no cursor was issued; `older_at_end` says whether
/// that is because the record ended. An empty page keeps the boundary on
/// the side it did not walk, which the caller passes in.
pub const WalkFacts = struct {
    stop: ScanStop,
    gap: bool,
    restarted: bool,
    cancelled: bool,
    pub fn cleanEnd(self: WalkFacts) bool {
        return self.stop == .at_end and !self.gap and !self.restarted and !self.cancelled;
    }
};

pub const PageEdges = struct {
    older: ?ScanCursor,
    newer: ?ForwardCursor,
    older_at_end: bool,
    newer_at_end: bool,
};

/// Which way a context page was walked.
pub const WalkDirection = enum { older, newer };

/// The cursor that reads *below* `pos`, for a page walked towards older
/// records. `captured_end` is the round's fixed upper bound -- **never a
/// fresh `stat`**, which would grow the range after an append.
pub fn edgeBelow(pos: Pos, captured_end: u64, question: u64) ScanCursor {
    return .{
        .day = pos.day,
        .part = pos.part,
        .offset = pos.start,
        .end = captured_end,
        .inode = pos.inode,
        .question = question,
    };
}

/// The cursor that reads *above* `pos`, for a page walked towards newer
/// records. See `edgeBelow` for `captured_end`.
pub fn edgeAbove(pos: Pos, captured_end: u64, question: u64) ForwardCursor {
    return .{
        .day = pos.day,
        .part = pos.part,
        .offset = @min(pos.end +| 1, captured_end),
        .end = captured_end,
        .inode = pos.inode,
        .question = question,
    };
}

/// Why a boundary could not be built. **Never a null cursor**: a caller
/// that cannot tell "the record ended" from "I could not look" would show
/// an empty direction where it should say the place is unavailable.
pub const EdgeError = Allocator.Error || error{ NotFound, CursorStale };

/// A forward cursor at the start of a day file a page's newer side
/// continues into, under a **captured** bound.
///
/// The file is checked against the group's own listing first, its
/// generation is read from the file itself (an unknown inode is
/// `CursorStale`, not a match), and `captured_end` is used exactly as
/// given: `0` means "capture this file's end now", which is what a page
/// does the first time its walk reaches a file; any other value is a bound
/// from an earlier round and must still be inside what the file holds.
/// Every failure is an error, so no caller can mistake it for the end.
pub fn forwardAtFileStart(
    alloc: Allocator,
    io: std.Io,
    tree: *const Tree,
    group: []const u8,
    day: u32,
    part: u32,
    captured_end: u64,
    question: u64,
) EdgeError!ForwardCursor {
    var days = try tree.days(alloc, group);
    defer days.deinit(alloc);
    var listed = false;
    for (days.items) |d| {
        if (d.day == day and d.part == part) {
            listed = true;
            break;
        }
    }
    if (!listed) return error.NotFound;

    const path = try tree.partPath(alloc, group, day, part);
    defer alloc.free(path);
    const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return error.NotFound;
    defer file.close(io);
    const st = file.stat(io) catch return error.CursorStale;
    const inode: u64 = @intCast(st.inode);
    if (inode == 0) return error.CursorStale;

    const end: u64 = if (captured_end == 0) st.size else captured_end;
    if (st.size < end) return error.CursorStale;
    return .{
        .day = day,
        .part = part,
        .offset = 0,
        .end = end,
        .inode = inode,
        .question = question,
    };
}

/// The edges of a page that was walked towards **older** records.
///
/// The older side is the scan's own continuation; the newer side is
/// recomputed from the newest record returned. **An empty page has no
/// record to recompute from**, so the boundary on the side that was not
/// walked is kept exactly as the caller passed it (`incoming_newer` with
/// its own `incoming_newer_at_end` fact) rather than being reported as
/// the end of the record.
pub fn edgesWalkedOlder(
    entries: []const Entry,
    next_older: ?ScanCursor,
    incoming_newer: ?ForwardCursor,
    incoming_newer_at_end: bool,
    captured_end: u64,
    question: u64,
    facts: WalkFacts,
) PageEdges {
    if (entries.len == 0) return .{
        .older = next_older,
        .newer = incoming_newer,
        .older_at_end = facts.cleanEnd(),
        .newer_at_end = incoming_newer_at_end,
    };
    const newer = edgeAbove(entries[entries.len - 1].pos.?, captured_end, question);
    return .{
        .older = next_older,
        .newer = newer,
        .older_at_end = facts.cleanEnd(),
        .newer_at_end = false,
    };
}

/// The mirror of `edgesWalkedOlder` for a page walked towards newer
/// records.
pub fn edgesWalkedNewer(
    entries: []const Entry,
    next_newer: ?ForwardCursor,
    incoming_older: ?ScanCursor,
    incoming_older_at_end: bool,
    captured_end: u64,
    question: u64,
    facts: WalkFacts,
) PageEdges {
    if (entries.len == 0) return .{
        .older = incoming_older,
        .newer = next_newer,
        .older_at_end = incoming_older_at_end,
        .newer_at_end = facts.cleanEnd(),
    };
    const older = edgeBelow(entries[0].pos.?, captured_end, question);
    return .{
        .older = older,
        .newer = next_newer,
        .older_at_end = false,
        .newer_at_end = facts.cleanEnd(),
    };
}

/// The record at `target` and up to `before`/`after` visible neighbours on
/// each side, read straight from the place the anchor named.
///
/// **Nothing is paged until the target turns up.** The target is read by
/// its own bytes (`readPos`), and the neighbours are walked outward from
/// it; a hint that no longer holds its record is `Stale`, never a different
/// message that happens to sit at the same offset.
///
/// `seq` is the anchor's own number when it has one; a record found at the
/// place whose number is something else is a place that changed, and that
/// is `Stale` too. `upper_seq` bounds the newer side to the head captured
/// when the question was asked.
pub fn around(
    alloc: Allocator,
    io: std.Io,
    tree: *const Tree,
    group: []const u8,
    scope: Chat.Scope,
    target: Pos,
    seq: u64,
    before: usize,
    after: usize,
    upper_seq: u64,
    output: ?OutputBudget,
) (Allocator.Error || error{ CursorMismatch, CursorStale, ShellExceedsBytes, Stale, NotFound, NotVisible, TooLarge })!AroundPage {
    return aroundCancel(alloc, io, tree, group, scope, target, seq, before, after, upper_seq, output, null);
}

/// `around`, with a flag checked between lines and windows on both sides.
pub fn aroundCancel(
    alloc: Allocator,
    io: std.Io,
    tree: *const Tree,
    group: []const u8,
    scope: Chat.Scope,
    target: Pos,
    seq: u64,
    before: usize,
    after: usize,
    upper_seq: u64,
    output: ?OutputBudget,
    cancel: ?Cancel,
) (Allocator.Error || error{ CursorMismatch, CursorStale, ShellExceedsBytes, Stale, NotFound, NotVisible, TooLarge })!AroundPage {
    return aroundVerified(alloc, io, tree, group, scope, target, seq, before, after, upper_seq, output, cancel, null);
}

pub fn aroundVerified(
    alloc: Allocator,
    io: std.Io,
    tree: *const Tree,
    group: []const u8,
    scope: Chat.Scope,
    target: Pos,
    seq: u64,
    before: usize,
    after: usize,
    upper_seq: u64,
    output: ?OutputBudget,
    cancel: ?Cancel,
    verifier: ?*Range.Verifier,
) (Allocator.Error || error{ CursorMismatch, CursorStale, ShellExceedsBytes, Stale, NotFound, NotVisible, TooLarge })!AroundPage {
    const question = questionFor(group, .{}, scope);

    var entry = try readPosVerified(alloc, io, tree, group, target, scope, verifier);
    errdefer freeEntry(alloc, entry);
    if (seq != 0 and entry.seq != seq) return error.Stale;

    // The file's size now: the round's bound for both directions.
    const path = try tree.partPath(alloc, group, target.day, target.part);
    defer alloc.free(path);
    const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return error.Stale;
    defer file.close(io);
    const stat = file.stat(io) catch return error.Stale;
    const size: u64 = if (verifier) |v| blk: {
        const captured = v.capture.find(target.day, target.part) orelse return error.CursorStale;
        if (captured.inode != stat.inode or stat.size < captured.end) return error.CursorStale;
        break :blk captured.end;
    } else stat.size;

    var used: usize = 0;
    if (output) |b| {
        const cost = b.measure(b.context, &entry);
        if (cost == std.math.maxInt(usize) or cost > b.recordBytes()) return error.TooLarge;
        used = cost;
    }

    var older_page = try scanTreeOpts(alloc, io, tree, group, 0, before, .{}, scope, .{
        .day = target.day,
        .part = target.part,
        .offset = target.start,
        .end = size,
        .inode = target.inode,
        .question = question,
    }, if (output) |b| .{
        .bytes = b.bytes,
        .shell = @min(b.bytes, b.shell + used + @as(usize, if (before > 0) 1 else 0)),
        .measure = b.measure,
        .context = b.context,
    } else null, .keep, cancel, verifier);
    errdefer freeScanPage(alloc, older_page);

    if (output) |b| for (older_page.entries, 0..) |*e, k| {
        const cost = b.measure(b.context, e);
        if (cost != std.math.maxInt(usize)) {
            used += cost + @as(usize, if (k == 0 and used == 0) 0 else 1);
        }
    };

    const after_target: u64 = if (target.end < size) target.end + 1 else size;
    const newer_page = try forwardScanVerified(alloc, io, tree, group, after, scope, upper_seq, .{
        .day = target.day,
        .part = target.part,
        .offset = after_target,
        .end = size,
        .inode = target.inode,
        .question = question,
    }, question, if (output) |b| .{
        .bytes = b.bytes,
        .shell = @min(b.bytes, b.shell + used + @as(usize, if (after > 0) 1 else 0)),
        .measure = b.measure,
        .context = b.context,
    } else null, cancel, verifier);
    errdefer {
        for (newer_page.entries) |e| freeEntry(alloc, e);
        alloc.free(newer_page.entries);
    }

    const older_n = older_page.entries.len;
    const entries = try alloc.alloc(Entry, older_n + 1 + newer_page.entries.len);
    @memcpy(entries[0..older_n], older_page.entries);
    entries[older_n] = entry;
    @memcpy(entries[older_n + 1 ..], newer_page.entries);

    // The buffers only: the entries themselves were moved above.
    alloc.free(older_page.entries);
    alloc.free(newer_page.entries);

    return .{
        .entries = entries,
        .target_index = older_n,
        .older = older_page.next,
        .older_at_end = older_page.exhausted(),
        .newer = newer_page.next,
        .newer_at_end = newer_page.stop == .at_end and !newer_page.gap and !newer_page.cancelled,
        .gap = older_page.gap or newer_page.gap,
        .restarted = older_page.restarted,
        .cancelled = older_page.cancelled or newer_page.cancelled,
        .stop = aroundStop(older_page, newer_page, older_page.cancelled or newer_page.cancelled),
    };
}

/// A record read out of a file, owned by `alloc`.
pub fn ownEntry(alloc: Allocator, parsed: Line, pos: ?Pos, from: Bus.Id) Allocator.Error!Entry {
    const group = try alloc.dupe(u8, parsed.group);
    errdefer alloc.free(group);
    const author = try alloc.dupe(u8, parsed.author);
    errdefer alloc.free(author);
    const text = try alloc.dupe(u8, parsed.text);
    errdefer alloc.free(text);
    const mentions = try copyMentions(alloc, parsed.mentions);
    errdefer freeMentions(alloc, mentions);
    const role = try copyRole(alloc, parsed.role);
    errdefer if (role) |r| alloc.free(r);

    return .{
        .seq = parsed.seq,
        .at_ms = parsed.at_ms,
        .group = group,
        .from = from,
        .author = author,
        .summary = parsed.summary,
        .text = text,
        .channel = parsed.channel,
        .covers_from_log = parsed.covers_from_log,
        .mentions = mentions,
        .role = role,
        .pos = pos,
    };
}

/// What a scan may spend on the records it hands back, and how one record
/// is measured.
///
/// **The scan decides, and it decides before consuming.** Cutting a page
/// after the records were read leaves them consumed with nowhere to go:
/// the cursor has already moved past them, so the next page starts below
/// what was dropped and the caller never sees those messages. A record
/// that does not fit therefore stays unread, and `ScanStop.full` says so
/// with `ScanPage.next` pointing at it.
///
/// The measurement belongs to the caller because the bytes belong to the
/// serializer: it must be the same write run through a counting sink, so
/// that what the scan accepts is what the reply has room for. It is pure
/// -- it reads the entry and returns a number -- and must not consult
/// permission, the UI, or anything that changes while a scan runs.
pub const OutputBudget = struct {
    /// The whole page's ceiling in bytes, envelope included.
    bytes: usize,

    /// The part of `bytes` the batch envelope -- the wrapper object,
    /// `more`/`next`/error fields and the array's brackets -- is
    /// guaranteed. Records get `bytes - shell`; a shell at least as large
    /// as the ceiling leaves nothing and the first record is `too_large`.
    shell: usize,

    /// What one record costs on the wire, escaped exactly as it will be
    /// written. A serializer passes its own writer with a counting sink.
    ///
    /// Returning `maxInt(usize)` means "this record does not fit anywhere".
    /// It is refused before any arithmetic, even when the ceiling is
    /// `maxInt` too: a record that says it cannot be carried is never
    /// accepted because the addition happened to land on the limit.
    measure: *const fn (context: ?*const anyopaque, e: *const Entry) usize,

    /// Handed back to `measure` untouched, and immutable for the life of
    /// the scan. Null when the measurement needs nothing.
    context: ?*const anyopaque,

    /// Bytes the records may use, never negative.
    pub fn recordBytes(self: OutputBudget) usize {
        return self.bytes -| self.shell;
    }

    /// Refuse a shell larger than the whole ceiling.
    ///
    /// **Not the same as `shell == bytes`.** That one is a real budget:
    /// no record can fit, but the envelope of an empty page still does,
    /// so a group with nothing left answers `at_end` rather than an error
    /// about its own reply. A shell above the ceiling cannot even do
    /// that, and it is a caller's arithmetic mistake, not a page.
    pub fn validate(self: OutputBudget) error{ShellExceedsBytes}!void {
        if (self.shell > self.bytes) return error.ShellExceedsBytes;
    }
};

/// One record's cost on a page, or null when it must not be consumed.
///
/// **`maxInt` is never a number of bytes here.** It is how `measure` says
/// "this record does not fit anywhere", and a ceiling of `maxInt` must
/// not turn that into an acceptance. The separator is added checked for
/// the same reason: a count that wrapped would be a count that lies.
fn outputCost(
    budget: OutputBudget,
    used: usize,
    e: *const Entry,
    separator: usize,
) ?usize {
    const measured = budget.measure(budget.context, e);
    if (measured == std.math.maxInt(usize)) return null;
    const cost = std.math.add(usize, measured, separator) catch return null;
    return if (cost > budget.recordBytes() -| used) null else cost;
}

/// A fingerprint of the question a scan answers: which group, which
/// filter, and whose eyes.
fn questionOf(group: []const u8, filter: Filter, scope: Chat.Scope) u64 {
    var h = std.hash.Wyhash.init(0);
    h.update(group);

    var num: [8]u8 = undefined;
    std.mem.writeInt(i64, &num, filter.since_ms, .little);
    h.update(&num);
    std.mem.writeInt(i64, &num, filter.until_ms, .little);
    h.update(&num);
    h.update(filter.match);
    // The channel is part of the question (task 3499): a cursor made for
    // one task's channel must not be handed to another's.
    if (filter.channel) |c| {
        h.update(&[_]u8{1});
        std.mem.writeInt(u64, &num, c, .little);
        h.update(&num);
    } else h.update(&[_]u8{0});

    switch (scope) {
        .everything => h.update(&[_]u8{0}),
        .only => |seats| {
            h.update(&[_]u8{1});
            for (seats) |seat| {
                std.mem.writeInt(u64, &num, seat.task, .little);
                h.update(&num);
                if (seat.until_ms) |until| {
                    h.update(&[_]u8{1});
                    std.mem.writeInt(u64, &num, until, .little);
                    h.update(&num);
                } else h.update(&[_]u8{0});
            }
        },
    }
    return h.final();
}

/// Messages in `group` older than `before_seq`, newest end first.
///
/// Read out of the record rather than out of the stream, for two reasons.
/// One group's days are its own files, so a quiet group buried under
/// another one's traffic costs nothing to page through -- the old walk had
/// to read past everybody else's megabytes to find it. And the record goes
/// back further than the stream's two generations do, so paging up does
/// not hit a wall at whatever the last rotation happened to cut.
///
/// Reading fails the way writing does -- quietly. A page that stops short
/// says `exhausted = false`, and the caller asks again later.
///
/// This is the walk with the cursor dropped. `historyScan` is the same
/// page plus the physical place it stopped, for a caller that may be
/// interrupted and must not pay for the same bytes twice.
pub fn history(
    self: *ChatLog,
    alloc: Allocator,
    group: []const u8,
    before_seq: u64,
    limit: usize,
    filter: Filter,
    scope: Chat.Scope,
) Allocator.Error!Page {
    // Asked for nothing: an empty page that does not claim the record
    // ended. That is what this caller has always been told.
    if (limit == 0) return .{ .entries = &.{}, .exhausted = false };

    const page = self.historyScan(alloc, group, before_seq, limit, filter, scope, null) catch |err| switch (err) {
        // No cursor was handed in, so there is nothing to disagree about.
        error.CursorMismatch => unreachable,
        else => |e| return e,
    };
    return .{ .entries = page.entries, .exhausted = page.exhausted() };
}

/// The same walk as `history`, with a place to continue from.
///
/// **Growth is not a reason to start over.** A group that is still
/// talking appends to its day file between calls; those messages are live
/// traffic and are read from the stream. The round's upper bound therefore
/// stays where it was when the scan began (`ScanCursor.end`), and only a
/// file that was truncated, replaced or taken away is reported with
/// `restarted` -- an offset into a file that changed underneath it must
/// never be believed, because it would name a different message while
/// looking entirely legal.
///
/// Nothing here decides who may see what: every line still goes through
/// `scope.sees`, and the cursor's fingerprint only refuses a cursor made
/// for a different question.
///
/// This is the no-budget path, kept for every caller that has no page
/// bytes to promise. A caller that does passes `historyScanWithBudget`.
pub fn historyScan(
    self: *ChatLog,
    alloc: Allocator,
    group: []const u8,
    before_seq: u64,
    limit: usize,
    filter: Filter,
    scope: Chat.Scope,
    cursor: ?ScanCursor,
) (Allocator.Error || error{CursorMismatch})!ScanPage {
    return self.historyScanWithBudget(alloc, group, before_seq, limit, filter, scope, cursor, null) catch |err| switch (err) {
        // No budget was handed in, so there is no shell to be too large.
        error.ShellExceedsBytes => unreachable,
        else => |e| return e,
    };
}

/// `historyScan`, with an optional ceiling on what the page's records may
/// cost on the wire.
///
/// **The ceiling is applied per record, while reading.** The newest record
/// that would cross it is not consumed: the page stops short with
/// `ScanStop.full` and `next` names that record, so the next page returns
/// it and nothing is lost or returned twice. If the record is the very
/// first the page would carry, the stop is `too_large` instead -- there is
/// no smaller page to make, and the caller must not retry the same budget.
///
/// The budget is the caller's, because the record's bytes are the
/// serializer's; see `OutputBudget`.
pub fn historyScanWithBudget(
    self: *ChatLog,
    alloc: Allocator,
    group: []const u8,
    before_seq: u64,
    limit: usize,
    filter: Filter,
    scope: Chat.Scope,
    cursor: ?ScanCursor,
    output: ?OutputBudget,
) (Allocator.Error || error{ CursorMismatch, ShellExceedsBytes })!ScanPage {
    return scanTree(alloc, self.io, &self.tree, group, before_seq, limit, filter, scope, cursor, output);
}

/// `historyScanWithBudget`, against nothing but a read-only tree.
///
/// **This is what makes a background reader possible** (task 2835,
/// contract §8): the walk needs a directory, an io and a `Tree`, and it
/// opens each day file for itself. It needs no append handle, no torn-tail
/// repair and no sequence recovery -- the three things `ChatLog.open` does
/// because it is the writer. A reader that shared the writer's handle would
/// race its rotation; one that ran `open` would be "fixing" the user's log
/// before reading it.
pub fn scanTree(
    alloc: Allocator,
    io: std.Io,
    tree: *const Tree,
    group: []const u8,
    before_seq: u64,
    limit: usize,
    filter: Filter,
    scope: Chat.Scope,
    cursor: ?ScanCursor,
    output: ?OutputBudget,
) (Allocator.Error || error{ CursorMismatch, ShellExceedsBytes })!ScanPage {
    // **Legacy lines stay out of the old pages, for now.** The serializer
    // that answers the hosts builds an anchor from `log_seq`, and these
    // lines have none: handing one back today would name it `p:0`, which is
    // an identity that belongs to no message. The same walk with
    // `scanTreeUnsequenced` hands them back -- for the slice that also
    // teaches the serializer to name them by place, and only then.
    return scanTreeOpts(alloc, io, tree, group, before_seq, limit, filter, scope, cursor, output, .skip, null, null) catch |err| switch (err) {
        error.CursorStale => unreachable,
        else => |e| return e,
    };
}

/// `scanTree`, handing back lines written before the log numbered its
/// lines, each with the `Pos` that names it.
///
/// **Only for a caller that does not page by `before_seq`**: such a line
/// has no number to be asked from, so a seq-paged caller would ask for the
/// same stretch every time. A caller continuing by the physical cursor, or
/// locating a record by the anchor built from its place, can name one.
///
/// **Not wired to a reply yet.** The serializer must learn to write a
/// legacy anchor first; until it does, a page from here would hand the
/// hosts `p:0`.
pub fn scanTreeUnsequenced(
    alloc: Allocator,
    io: std.Io,
    tree: *const Tree,
    group: []const u8,
    before_seq: u64,
    limit: usize,
    filter: Filter,
    scope: Chat.Scope,
    cursor: ?ScanCursor,
    output: ?OutputBudget,
) (Allocator.Error || error{ CursorMismatch, ShellExceedsBytes })!ScanPage {
    return scanTreeOpts(alloc, io, tree, group, before_seq, limit, filter, scope, cursor, output, .keep, null, null) catch |err| switch (err) {
        error.CursorStale => unreachable,
        else => |e| return e,
    };
}

/// `scanTreeUnsequenced`, with a flag checked between lines and windows.
///
/// A cancelled walk stops at the record it was about to consume and says
/// so (`ScanPage.cancelled`); the cursor it returns re-reads that record
/// next time.
pub fn scanTreeCancel(
    alloc: Allocator,
    io: std.Io,
    tree: *const Tree,
    group: []const u8,
    before_seq: u64,
    limit: usize,
    filter: Filter,
    scope: Chat.Scope,
    cursor: ?ScanCursor,
    output: ?OutputBudget,
    cancel: ?Cancel,
) (Allocator.Error || error{ CursorMismatch, ShellExceedsBytes })!ScanPage {
    return scanTreeOpts(alloc, io, tree, group, before_seq, limit, filter, scope, cursor, output, .keep, cancel, null) catch |err| switch (err) {
        error.CursorStale => unreachable,
        else => |e| return e,
    };
}

fn scanTreeOpts(
    alloc: Allocator,
    io: std.Io,
    tree: *const Tree,
    group: []const u8,
    before_seq: u64,
    limit: usize,
    filter: Filter,
    scope: Chat.Scope,
    cursor: ?ScanCursor,
    output: ?OutputBudget,
    unsequenced: Unsequenced,
    cancel: ?Cancel,
    verifier: ?*Range.Verifier,
) (Allocator.Error || error{ CursorMismatch, CursorStale, ShellExceedsBytes })!ScanPage {
    // A budget that cannot describe a page is refused before anything is
    // read -- including the empty-request path below, whose envelope is
    // already assumed to fit.
    if (output) |b| try b.validate();

    // The cursor belongs to the question it was asked under, and that is
    // decided before anything else -- including the empty request below,
    // which must not become a way to carry a cursor past the check.
    // Nothing is read to answer it.
    const question = questionOf(group, filter, scope);
    if (cursor) |c| {
        if (c.question != question) return error.CursorMismatch;
    }

    // Asked for nothing: nothing was read and there is no position to
    // report. `stop` says so rather than claiming the record ended.
    if (limit == 0) return .{
        .scanned_seq_floor = null,
        .entries = &.{},
        .cancelled = false,
        .next = cursor,
        .stop = .full,
        .restarted = false,
        .gap = false,
    };

    var w: Walk = .{
        .alloc = alloc,
        .io = io,
        .group = group,
        .before_seq = before_seq,
        .filter = filter,
        .scope = scope,
        .want = @min(limit, max_history_limit),
        .cursor = cursor,
        .unsequenced = unsequenced,
        .cancel = cancel,
        .verifier = verifier,
        .cancelled = false,
        // Filled in as each day file is opened; zero here is never read.
        .cur_day = 0,
        .cur_part = 0,
        .cur_inode = 0,
        // Written out rather than defaulted: "not restarted, no gap, and
        // no stop recorded yet" is a state this walk has to say, not one
        // it can be assumed to be in.
        .round_end = 0,
        .resume_at = 0,
        .stopped = .at_end,
        .restarted = false,
        .gap = false,
        .output = output,
        .output_used = 0,
        .arena = .init(alloc),
        .scratch = try alloc.alloc(u8, scan_chunk_bytes),
    };
    defer w.arena.deinit();
    defer alloc.free(w.scratch);
    errdefer {
        // Not `freePage`: the list's buffer is longer than its contents,
        // and handing the allocator the short slice is not a free it can
        // make sense of.
        for (w.found.items) |e| freeEntry(alloc, e);
        w.found.deinit(alloc);
    }

    var days = if (verifier) |v| try v.capture.days(alloc) else try tree.days(alloc, group);
    defer days.deinit(alloc);

    // A cursor names the file the last call stopped in. Everything newer
    // than it was scanned then, and a file that appeared since is newer
    // still, so the walk starts exactly there. A file the record no
    // longer lists -- deleted between the calls -- is not guessed at: the
    // walk carries on at the next older one, and says the record changed.
    var start: usize = 0;
    if (cursor) |c| {
        start = days.items.len;
        for (days.items, 0..) |d, i| {
            if (d.day > c.day or (d.day == c.day and d.part > c.part)) continue;
            start = i;
            break;
        }
        if (start == days.items.len or
            days.items[start].day != c.day or
            days.items[start].part != c.part)
        {
            w.restarted = true;
        }
    }

    // Newest day first, and within a day its last part first: the same
    // direction the walk inside each file goes.
    var stop: ScanStop = .at_end;
    var next: ?ScanCursor = null;
    for (days.items[start..]) |d| {
        // A day the filter cannot want is not opened at all. Skipping it
        // does not make the page short of the beginning -- there was
        // nothing in it to hand over -- so `stop` stands.
        if (!filter.admitsDay(d.day)) continue;

        const path = try tree.partPath(alloc, group, d.day, d.part);
        defer alloc.free(path);

        // A file that was listed a moment ago and will not open now is a
        // gap in the middle of the range, and a gap is the one thing the
        // caller must not be told is the beginning.
        const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch {
            w.gap = true;
            continue;
        };
        defer file.close(io);

        const st = file.stat(io) catch {
            w.gap = true;
            continue;
        };

        // The file this window belongs to, so a line read out of it can be
        // named by place. Set before `generation` reads anything.
        w.cur_day = d.day;
        w.cur_part = d.part;
        w.cur_inode = @intCast(st.inode);

        switch (try w.generation(d.day, d.part, file, st.size, @intCast(st.inode))) {
            .enough => {
                stop = w.stopped;
                next = .{
                    .day = d.day,
                    .part = d.part,
                    .offset = w.resume_at,
                    .end = w.round_end,
                    .inode = @intCast(st.inode),
                    .question = question,
                };
                break;
            },
            .gave_up => w.gap = true,
            .start_of_file => {},
        }
    }
    if (stop == .at_end and w.gap) stop = .gap;

    // Collected newest first because backwards is the only direction a
    // file can be walked; handed back oldest first because that is the
    // order `group_read` uses and the order a conversation is read in.
    std.mem.reverse(Entry, w.found.items);
    return .{
        .scanned_seq_floor = w.scanned_seq_floor,
        .entries = try w.found.toOwnedSlice(alloc),
        .cancelled = w.cancelled,
        .next = next,
        .stop = stop,
        .restarted = w.restarted,
        .gap = w.gap,
    };
}

/// A **read-only** view of the record, for a background scan (task 2835,
/// contract §8).
///
/// It owns an `alloc`, an `io` and a `GroupTree`, and nothing else. It does
/// **not** create the directory, open the append stream, patch a torn tail
/// or recover the sequence: all of that is `ChatLog.open`, which is the
/// writer's, and a reader that ran it would be repairing the user's log
/// before reading it. A missing group directory is an empty record, which
/// the walk reports as `at_end` -- the honest answer, not an error.
/// Builds only the requested bounded anchor index while capture bytes are already in
/// memory. It never loops history pages or stores a second copy of conversation text.
pub fn captureRange(alloc: Allocator, io: std.Io, tree: *const Tree, group: []const u8, wanted: []const u64, work: *Range.Work) Range.Error!*Range.Capture {
    if (wanted.len > 1001) return error.TooLarge;
    var index = CaptureIndex{ .alloc = alloc, .group = group, .wanted = wanted, .arena = .init(alloc), .carry = try alloc.alloc(u8, scan_chunk_bytes) };
    defer index.arena.deinit();
    defer alloc.free(index.carry);
    defer index.locations.deinit(alloc);
    work.observer = .{ .ctx = &index, .visit = CaptureIndex.visit };
    defer work.observer = null;
    const captured = try Range.Capture.create(alloc, io, tree, group, work);
    errdefer captured.destroy();
    captured.locations = try index.locations.toOwnedSlice(alloc);
    return captured;
}

const CaptureIndex = struct {
    ordinal: u64 = 0,
    alloc: Allocator,
    group: []const u8,
    wanted: []const u64,
    arena: std.heap.ArenaAllocator,
    carry: []u8,
    used: usize = 0,
    start: u64 = 0,
    dropping: bool = false,
    locations: std.ArrayListUnmanaged(Range.Location) = .empty,

    fn visit(ctx: *anyopaque, file: Range.File, offset: u64, bytes: []const u8) Allocator.Error!void {
        const self: *CaptureIndex = @ptrCast(@alignCast(ctx));
        if (offset == 0) {
            self.used = 0;
            self.dropping = false;
        }
        var at: usize = 0;
        while (at < bytes.len) {
            const newline = std.mem.indexOfScalarPos(u8, bytes, at, '\n');
            const end = newline orelse bytes.len;
            const segment = bytes[at..end];
            if (self.used == 0 and !self.dropping) self.start = offset + at;
            if (self.used + segment.len > self.carry.len) {
                self.dropping = true;
                self.used = 0;
            }
            if (!self.dropping) {
                if (self.used == 0 and newline != null) {
                    try self.line(file, segment, self.start);
                } else {
                    @memcpy(self.carry[self.used..][0..segment.len], segment);
                    self.used += segment.len;
                    if (newline != null) try self.line(file, self.carry[0..self.used], self.start);
                }
            }
            if (newline != null) {
                self.used = 0;
                self.dropping = false;
                at = end + 1;
            } else break;
        }
    }
    fn line(self: *CaptureIndex, file: Range.File, bytes: []const u8, start: u64) Allocator.Error!void {
        if (bytes.len == 0) return;
        _ = self.arena.reset(.retain_capacity);
        const parsed = (try parseLineStrict(self.arena.allocator(), bytes)) orelse return;
        if (!std.mem.eql(u8, parsed.group, self.group)) return;
        self.ordinal += 1;
        if (parsed.seq == 0) return;
        for (self.wanted) |seq| if (seq == parsed.seq) {
            // At most two locations per wanted identity: two already mean ambiguous.
            var existing: usize = 0;
            for (self.locations.items) |location| if (location.seq == seq) {
                existing += 1;
            };
            if (existing < 2) try self.locations.append(self.alloc, .{ .seq = seq, .ordinal = self.ordinal, .day = file.day, .part = file.part, .inode = file.inode, .start = start, .end = start + bytes.len, .check = std.hash.Wyhash.hash(0, bytes) });
            break;
        };
    }
};

pub const Reader = struct {
    verifier: ?*Range.Verifier = null,
    alloc: Allocator,
    io: std.Io,
    dir: []u8,
    tree: Tree,

    pub fn open(alloc: Allocator, io: std.Io, state_dir: []const u8) Allocator.Error!Reader {
        const dir = try std.fs.path.join(alloc, &.{ state_dir, "chat" });
        return .{
            .alloc = alloc,
            .io = io,
            .dir = dir,
            .tree = .{
                .owner = .chat,
                .alloc = alloc,
                .io = io,
                .dir = dir,
                .label = "chat log",
            },
        };
    }

    pub fn deinit(self: *Reader) void {
        self.tree.deinit();
        self.alloc.free(self.dir);
        self.* = undefined;
    }

    pub fn scan(
        self: *Reader,
        alloc: Allocator,
        group: []const u8,
        before_seq: u64,
        limit: usize,
        filter: Filter,
        scope: Chat.Scope,
        cursor: ?ScanCursor,
        output: ?OutputBudget,
    ) (Allocator.Error || error{ CursorMismatch, ShellExceedsBytes })!ScanPage {
        return scanTree(alloc, self.io, &self.tree, group, before_seq, limit, filter, scope, cursor, output);
    }

    /// `scan`, with a flag checked between lines and windows.
    pub fn scanCancel(
        self: *Reader,
        alloc: Allocator,
        group: []const u8,
        before_seq: u64,
        limit: usize,
        filter: Filter,
        scope: Chat.Scope,
        cursor: ?ScanCursor,
        output: ?OutputBudget,
        cancel: ?Cancel,
    ) (Allocator.Error || error{ CursorMismatch, CursorStale, ShellExceedsBytes })!ScanPage {
        return scanTreeOpts(alloc, self.io, &self.tree, group, before_seq, limit, filter, scope, cursor, output, .keep, cancel, self.verifier);
    }

    /// `scan`, with the lines written before the log numbered its lines.
    /// See `scanTreeUnsequenced`: not wired to a reply until the serializer
    /// can name such a line by its place.
    pub fn scanUnsequenced(
        self: *Reader,
        alloc: Allocator,
        group: []const u8,
        before_seq: u64,
        limit: usize,
        filter: Filter,
        scope: Chat.Scope,
        cursor: ?ScanCursor,
        output: ?OutputBudget,
    ) (Allocator.Error || error{ CursorMismatch, ShellExceedsBytes })!ScanPage {
        return scanTreeUnsequenced(alloc, self.io, &self.tree, group, before_seq, limit, filter, scope, cursor, output);
    }
};

pub fn freePage(alloc: Allocator, page: Page) void {
    for (page.entries) |e| freeEntry(alloc, e);
    alloc.free(page.entries);
}

/// Let go of one entry's strings. **The one place that knows what an
/// `Entry` owns**, so that the three places which drop a half-built page
/// -- `history`'s and `Tail.next`'s `errdefer`s, and `freePage` -- cannot
/// disagree about it and leak the two fields added last.
pub fn freeEntry(alloc: Allocator, e: Entry) void {
    alloc.free(e.group);
    alloc.free(e.author);
    alloc.free(e.text);
    freeMentions(alloc, e.mentions);
    if (e.role) |r| alloc.free(r);
}

/// A forward read of the log, from a mark onwards.
///
/// **Its own file handle, deliberately.** The writer's handle is not safe
/// to share: `rotateIfFull` closes and replaces it, so a reader holding a
/// copy would read from a closed descriptor -- or, worse, from whatever the
/// kernel handed that number to next. The writer's `written` is not safe to
/// read either; it is a plain field on another thread. Neither is needed
/// here: positional reads carry their own offset, and the end of the file
/// is whatever the kernel says it is at the moment of the read.
///
/// What is shared is only the bytes, and POSIX makes a write on one
/// descriptor visible to a read on another. A line half written is still
/// possible, so nothing past the last newline is ever consumed -- the same
/// invariant `patchTornTail` keeps for the writer.
pub const Tail = struct {
    pub const Error = Allocator.Error || error{OpenFailed};

    alloc: Allocator,
    io: std.Io,

    /// The current generation's path -- `chat.jsonl`, never `.1`. Owned.
    path: []const u8,

    /// Open read-only on whichever generation is being drained.
    file: std.Io.File,

    /// `file`'s inode, so a rotation can be told from a quiet minute.
    inode: u64,

    /// Byte offset of the first unread line in `file`.
    offset: u64,

    /// The highest seq handed out, and by the same token the line below
    /// which nothing is handed out again.
    ///
    /// Every line whose seq is zero or is at or below this one is dropped
    /// while `offset` moves past it as usual. One rule doing three jobs:
    /// it skips the lines the mark had already been read past, it drops
    /// the lines an older Polter wrote with no seq at all, and -- the
    /// reason it is written as `<=` rather than as a separate cursor --
    /// it makes the numbers handed out strictly increasing. The archive
    /// needs that last one: `advance(before, through, ack)` treats an
    /// acknowledgement below `before` as a plugin claiming something it
    /// cannot know and kills the child for it, so a batch whose `through`
    /// came out lower than the last confirmed one would start a loop of
    /// killing and respawning that nothing breaks out of.
    ///
    /// The price is that a log whose numbering really does go backwards --
    /// hand-edited, or rebuilt from scratch under a cursor that outlived
    /// it -- has that stretch dropped in silence. That is the cheaper of
    /// the two, the other being a permanent spawn storm.
    seq: u64,

    /// One window of file, reused. Owned, `tail_chunk_bytes` long.
    buf: []u8,

    /// True once `file` is the current generation. False while draining the
    /// rotated one, which is the only time a switch is still ahead.
    current: bool,

    /// Reading fails the way writing does: once out loud, then quietly.
    warned: bool = false,

    /// Said at most once, because a reader that has fallen a whole
    /// generation behind will notice again on every batch.
    behind_warned: bool = false,

    /// The seq the first line of a freshly switched-into generation ought
    /// to carry. Set when a rotation is rolled through, cleared by the
    /// first line read out of the new file. Kept as a field rather than a
    /// local because the switch and the line that follows it can fall in
    /// two different `next` calls, whenever a batch fills up in between.
    behind_expect: ?u64 = null,

    pub fn deinit(self: *Tail) void {
        self.file.close(self.io);
        self.alloc.free(self.path);
        self.alloc.free(self.buf);
        self.* = undefined;
    }

    /// Where the read has got to, ready to be written down.
    pub fn mark(self: *const Tail) Mark {
        return .{
            .seq = self.seq,
            .offset = self.offset,
            .inode = self.inode,
        };
    }

    /// The next entries, oldest first.
    ///
    /// Stops at `limit` entries, at `max_bytes` of `text` accumulated, or
    /// at the end of what has been written -- whichever comes first. An
    /// empty page with `exhausted = true` is the ordinary answer for a
    /// quiet minute, not a failure.
    ///
    /// Entries belong to `alloc`; free the page with `ChatLog.freePage`.
    pub fn next(
        self: *Tail,
        alloc: Allocator,
        limit: usize,
        max_bytes: usize,
    ) Allocator.Error!Page {
        // The same answer `history` gives: a caller that asked for nothing
        // has been told nothing about where the end is.
        if (limit == 0) return .{ .entries = &.{}, .exhausted = false };

        var out: std.ArrayListUnmanaged(Entry) = .empty;
        errdefer {
            // Not `freePage`: the list's buffer is longer than its
            // contents, and handing the allocator the short slice is not a
            // free it can make sense of.
            for (out.items) |e| freeEntry(alloc, e);
            out.deinit(alloc);
        }

        var arena: std.heap.ArenaAllocator = .init(alloc);
        defer arena.deinit();

        var taken: usize = 0;

        while (true) {
            // Asked at the top of the loop rather than before each append,
            // so that every call consumes at least one line. Checking on
            // the way in would let one paste larger than `max_bytes` sit
            // there forever: empty page, cursor unmoved, no log line, and
            // an archive that is running and doing nothing.
            if (out.items.len >= limit or taken >= max_bytes)
                return .{ .entries = try out.toOwnedSlice(alloc), .exhausted = false };

            const n = self.file.readPositionalAll(self.io, self.buf, self.offset) catch |err| {
                // Reported as "nothing new" rather than as a failure, so a
                // transient error heals itself on the next poll. The warn
                // is the only sign a permanent one leaves, which is why it
                // names the file as well as the error.
                self.warnOnce(err);
                return .{ .entries = try out.toOwnedSlice(alloc), .exhausted = true };
            };

            if (n == 0) {
                if (!self.current) {
                    // Draining the generation rotation moved aside, and
                    // now drained. Roll into the one being appended to.
                    const f = std.Io.Dir.openFileAbsolute(self.io, self.path, .{}) catch |err| {
                        // `rotateIfFull` may not have managed to make the
                        // new file either. Leave every field where it is,
                        // which leaves the position where it is, and try
                        // again on the next call.
                        self.warnOnce(err);
                        return .{ .entries = try out.toOwnedSlice(alloc), .exhausted = true };
                    };
                    self.file.close(self.io);
                    self.file = f;
                    self.inode = inodeOf(self.io, f);
                    self.offset = 0;
                    self.current = true;
                    self.behind_expect = self.seq + 1;
                    continue;
                }

                const st = std.Io.Dir.cwd().statFile(self.io, self.path, .{}) catch
                    return .{ .entries = try out.toOwnedSlice(alloc), .exhausted = true };

                // A zero inode means we never managed to find out which
                // file we are reading. Every comparison then says "it
                // rotated", and that would re-read the whole generation
                // every time the end is reached -- the same messages sent
                // again twice a second. Not knowing means not concluding.
                if (self.inode == 0 or @as(u64, @intCast(st.inode)) == self.inode)
                    return .{ .entries = try out.toOwnedSlice(alloc), .exhausted = true };

                // It rotated. The handle we hold followed the bytes
                // through the rename, so it now names `.1`; finish it.
                self.current = false;
                continue;
            }

            const win = self.buf[0..n];
            const nl = std.mem.lastIndexOfScalar(u8, win, '\n') orelse {
                // A whole window and not one newline. `append` writes
                // through a buffer half this size, so it cannot have
                // written a line this long.
                if (n < self.buf.len) {
                    // Short of a window, so this is simply a line still
                    // being written. Wait for the rest of it.
                    return .{ .entries = try out.toOwnedSlice(alloc), .exhausted = true };
                }
                if (!self.warned) {
                    self.warned = true;
                    log.warn(
                        "chat log: {s} holds a line longer than a window; skipping past it",
                        .{self.path},
                    );
                }
                // Stepping over it rather than stopping: the next newline
                // in the file puts the read back on a line boundary by
                // itself, and stopping would wedge the archive for good.
                self.offset += n;
                continue;
            };

            // Everything after the last newline is left where it is, and
            // that single rule is what makes reading a file another thread
            // is appending to safe. A line's only bare '\n' is the one
            // that ends it, because `append` renders through
            // `std.json.Stringify` and so every newline inside a group, an
            // author or a message body has been escaped into two
            // characters. So a newline means that line was finished, and a
            // write torn in half can only ever leave a prefix behind. It
            // is the invariant `patchTornTail` keeps for the writer, and
            // it breaks the moment anybody puts unescaped bytes in a line.
            var rest = win[0 .. nl + 1];
            while (rest.len > 0) {
                const e = std.mem.indexOfScalar(u8, rest, '\n').?;
                const line = rest[0..e];
                rest = rest[e + 1 ..];
                const line_end = self.offset + e + 1;

                _ = arena.reset(.retain_capacity);
                const parsed = try parseLineStrict(arena.allocator(), line) orelse {
                    self.offset = line_end;
                    continue;
                };

                // No seq is no cursor, and a seq already handed out is a
                // message already sent. Either way the line is dropped and
                // the offset moves past it: standing still here is the one
                // failure that never recovers.
                if (parsed.seq == 0 or parsed.seq <= self.seq) {
                    self.offset = line_end;
                    continue;
                }

                if (self.behind_expect) |want| {
                    self.behind_expect = null;
                    if (parsed.seq > want and !self.behind_warned) {
                        self.behind_warned = true;
                        log.warn(
                            "chat log: the archive fell behind a rotation; " ++
                                "expected={d} got={d}",
                            .{ want, parsed.seq },
                        );
                    }
                }

                // A `from` that will not parse reads as zero rather than
                // dropping the line. `history` is right to drop it -- it
                // identifies a terminal by it -- but here dropping would
                // keep a real message out of the archive for good over a
                // field nothing downstream is even given.
                const from = std.fmt.parseUnsigned(Bus.Id, parsed.from, 0) catch 0;

                // Braced so that the three strings stop being this block's
                // business the moment the list has taken them on. Left in
                // the enclosing scope their `errdefer`s would still be
                // armed at the `toOwnedSlice` below, and an allocator that
                // failed there would free each string twice: once from
                // here, and once more from the page-wide `errdefer` that
                // by then owns the very same entry.
                {
                    const group = try alloc.dupe(u8, parsed.group);
                    errdefer alloc.free(group);
                    const author = try alloc.dupe(u8, parsed.author);
                    errdefer alloc.free(author);
                    const text = try alloc.dupe(u8, parsed.text);
                    errdefer alloc.free(text);
                    const mentions = try copyMentions(alloc, parsed.mentions);
                    errdefer freeMentions(alloc, mentions);
                    const role = try copyRole(alloc, parsed.role);
                    errdefer if (role) |r| alloc.free(r);

                    try out.append(alloc, .{
                        .seq = parsed.seq,
                        .at_ms = parsed.at_ms,
                        .group = group,
                        .from = from,
                        .author = author,
                        .summary = parsed.summary,
                        .text = text,
                        .channel = parsed.channel,
                        .covers_from_log = parsed.covers_from_log,
                        .mentions = mentions,
                        .role = role,
                        // A line read out of the **stream**, which is one
                        // flat file followed by offset and not the record
                        // the anchor's place describes.
                        .pos = null,
                    });
                }

                // The bytes are only counted as read once the whole entry
                // is in the page. Run out of memory at any step above and
                // the offset is still at the start of this line: the
                // errdefer clears the half-built page, the caller treats
                // it as a failure and comes back from the cursor, and not
                // one message is lost.
                self.offset = line_end;
                self.seq = @max(self.seq, parsed.seq);
                taken += parsed.text.len;

                if (out.items.len >= limit or taken >= max_bytes)
                    return .{ .entries = try out.toOwnedSlice(alloc), .exhausted = false };
            }
        }
    }

    /// Say it once. A quiet minute is asked about twice a second, and a
    /// line per attempt would be the only thing in the log.
    fn warnOnce(self: *Tail, err: anyerror) void {
        if (self.warned) return;
        self.warned = true;
        log.warn("chat log: could not follow {s} err={}", .{ self.path, err });
    }
};

/// A generation, opened and positioned, on its way into a `Tail`.
const Hit = struct {
    file: std.Io.File,
    inode: u64,
    offset: u64,
};

/// Which file this is, or zero for "we could not find out".
///
/// Zero is a real answer rather than a failure, and everything that
/// compares inodes is written to know it: an unknown inode must never let
/// a comparison conclude that a rotation happened.
fn inodeOf(io: std.Io, file: std.Io.File) u64 {
    return if (file.stat(io)) |st| @intCast(st.inode) else |_| 0;
}

/// Open `candidate` and check the hint against it, or nothing.
///
/// Opened first and asked about afterwards, rather than `statFile` then
/// open: two path lookups can have a rename between them, and then the
/// inode that was compared is not the inode that will be read.
fn openHinted(io: std.Io, candidate: []const u8, from: Mark) ?Hit {
    const file = std.Io.Dir.openFileAbsolute(io, candidate, .{}) catch return null;

    const st = file.stat(io) catch {
        file.close(io);
        return null;
    };
    if (@as(u64, @intCast(st.inode)) != from.inode or from.offset > st.size) {
        file.close(io);
        return null;
    }

    // The byte before the first unread line is the newline that ended the
    // one before it. Anything else means the offset was measured against
    // something this file no longer holds.
    var b: [1]u8 = undefined;
    const n = file.readPositionalAll(io, &b, from.offset - 1) catch {
        file.close(io);
        return null;
    };
    if (n != 1 or b[0] != '\n') {
        file.close(io);
        return null;
    }

    return .{ .file = file, .inode = from.inode, .offset = from.offset };
}

/// Open a forward read positioned just after `from`.
///
/// The hint in `from` is used only when it checks out: the file it names is
/// still one of the two generations, the offset is inside it, and the byte
/// before it ends a line. Otherwise the log is walked from the oldest
/// generation, skipping everything at or below `from.seq` -- always
/// correct, and paid once per start rather than once per batch.
pub fn tail(
    alloc: Allocator,
    io: std.Io,
    path: []const u8,
    from: Mark,
) Tail.Error!Tail {
    const owned = try alloc.dupe(u8, path);
    errdefer alloc.free(owned);

    const buf = try alloc.alloc(u8, tail_chunk_bytes);
    errdefer alloc.free(buf);

    const rotated = try std.fmt.allocPrint(alloc, "{s}.1", .{path});
    defer alloc.free(rotated);

    var hit: ?Hit = null;
    var current = true;

    // A hint, but only once it has been made to prove itself. Trying the
    // rotated generation as well is free and buys a real case: a Polter
    // that was down while the log rotated picks up where it left off
    // instead of walking the whole thing.
    if (from.inode != 0 and from.offset != 0) {
        if (openHinted(io, path, from)) |h| {
            hit = h;
            current = true;
        } else if (openHinted(io, rotated, from)) |h| {
            hit = h;
            current = false;
        }
    }

    // No hint worth having -- a first start, or one the log has moved on
    // from. Walk from the oldest generation there is and let `next` drop
    // everything at or below `from.seq` on the way past. Always right, and
    // paid once per start rather than once per batch.
    if (hit == null) {
        if (std.Io.Dir.openFileAbsolute(io, rotated, .{})) |f| {
            hit = .{ .file = f, .inode = inodeOf(io, f), .offset = 0 };
            current = false;
        } else |_| {}
    }
    if (hit == null) {
        if (std.Io.Dir.openFileAbsolute(io, path, .{})) |f| {
            hit = .{ .file = f, .inode = inodeOf(io, f), .offset = 0 };
            current = true;
        } else |err| {
            log.warn("chat log: could not follow {s} err={}", .{ path, err });
            return error.OpenFailed;
        }
    }

    const h = hit.?;
    return .{
        .alloc = alloc,
        .io = io,
        .path = owned,
        .file = h.file,
        .inode = h.inode,
        .offset = h.offset,
        .seq = from.seq,
        .buf = buf,
        .current = current,
        .behind_expect = null,
    };
}

/// Why a walk stopped, which is the same question as whether the caller
/// has anything left to ask for.
const Stop = enum {
    /// Off the front of this generation with room to spare. The older one
    /// is next, and if there is no older one the caller has reached the
    /// beginning of what was kept.
    start_of_file,

    /// This generation would not read, or holds a line longer than the
    /// window can see the ends of. Older generations are still worth
    /// trying; the caller has not reached the beginning.
    gave_up,

    /// Full, or out of scanning budget. Nothing older is looked at.
    enough,
};

/// What one `history` call carries from chunk to chunk and from one
/// generation into the next.
/// Whether a walk hands back lines that carry no `seq`.
///
/// **Two values, and a caller has to name one.** A `before_seq` page has
/// no number to ask from for such a line, so handing it back there would
/// make the next page start over -- the loop the scan cursor exists to
/// stop. A caller that continues by physical position or by anchor can
/// name one, and is the only caller for which `keep` is right.
pub const Unsequenced = enum { skip, keep };

const Walk = struct {
    scanned_seq_floor: ?u64 = null,
    verifier: ?*Range.Verifier,
    alloc: Allocator,
    io: std.Io,
    group: []const u8,
    before_seq: u64,
    filter: Filter = .{},

    /// No default: a walk that forgot it would hand a squad's channel to
    /// whoever asked.
    scope: Chat.Scope,
    want: usize,

    /// Where a continued walk resumes; null for a first page.
    ///
    /// **No default, like the result fields**: a walk that forgot it would
    /// silently read the newest bytes again instead of continuing, which
    /// is the whole thing this is here to stop.
    cursor: ?ScanCursor,

    /// Checked between lines and between windows; null for a caller that
    /// cannot be interrupted.
    cancel: ?Cancel,

    /// Set when `cancel` was what stopped the walk.
    cancelled: bool,

    /// Whether a line written before the log numbered its lines is handed
    /// back. **No default**: a walk that forgot to say would either keep
    /// out records a caller needs to show or hand one back without an
    /// identity it can be named by, and both are wrong in a way nobody
    /// reading the code would notice.
    unsequenced: Unsequenced,

    /// The day file the window being walked belongs to, and its identity,
    /// so every line read out of it can be described by `Pos`.
    cur_day: u32,
    cur_part: u32,
    cur_inode: u64,

    /// The upper bound of the round the file being read belongs to: fixed
    /// when that file was first reached, so messages appended between
    /// calls are live traffic rather than something this walk re-reads.
    /// Meaningful only for the file the cursor named.
    round_end: u64,

    /// Where the walk stopped inside the current file, for the cursor it
    /// hands back. Set by `chunk` together with `stopped`; zero when it
    /// stopped at the file's beginning.
    resume_at: u64,

    /// Why `chunk` asked to stop. Set by `chunk` whenever it returns true.
    stopped: ScanStop,

    /// The record was not what the cursor described: the file was
    /// truncated, replaced, or is gone.
    restarted: bool,

    /// A listed file could not be opened or read.
    gap: bool,

    /// What this page may spend on its records, or null for no ceiling.
    output: ?OutputBudget,

    /// What the records already on this page have taken, separators
    /// included. Reset with the page, so a continued scan is judged by
    /// what *this* reply will carry rather than by a previous one.
    output_used: usize,

    /// Newest first until the very last step of `history`.
    found: std.ArrayListUnmanaged(Entry) = .empty,

    /// Reset per line rather than freed: one line's worth of JSON is the
    /// most that is ever live at once.
    arena: std.heap.ArenaAllocator,

    /// One window of file, reused for every step back.
    scratch: []u8,

    scanned: u64 = 0,

    /// Reading fails the way writing does: once out loud, then quietly.
    warned: bool = false,

    /// Walk one file backwards from its end -- or from where the cursor
    /// stopped in it -- to 0, or until there is no reason to keep going.
    ///
    /// `size` and `inode` are what the file is now. A cursor taken from
    /// this file is followed only when the file is still the one it was
    /// (`inode`) and still holds every byte the round read up to
    /// (`size >= c.end`): growth is newer traffic this round does not
    /// look at, while a truncation or a replacement makes the offset name
    /// a different line, which is the one thing a cursor must never do.
    fn generation(w: *Walk, day: u32, part: u32, file: std.Io.File, size: u64, inode: u64) (Allocator.Error || error{CursorStale})!Stop {
        const bound = if (w.verifier) |v| blk: {
            const captured = v.capture.find(day, part) orelse return error.CursorStale;
            if (inode == 0 or inode != captured.inode or size < captured.end) return error.CursorStale;
            break :blk captured.end;
        } else size;
        var end = bound;
        var round_end = bound;
        if (w.cursor) |c| {
            if (c.day == day and c.part == part) {
                if (c.inode == inode and size >= c.end and c.offset <= c.end and (w.verifier == null or c.end == bound)) {
                    end = c.offset;
                    round_end = c.end;
                } else {
                    // Truncated or replaced under the same name. The old
                    // offset may now sit in a different message, so it is
                    // refused; the file is read again from its own end.
                    if (w.verifier != null) return error.CursorStale;
                    w.restarted = true;
                }
            }
        }
        w.round_end = round_end;

        while (end > 0) {
            if (w.cancel) |c| if (c.asked()) {
                w.stopped = .budget;
                w.cancelled = true;
                w.resume_at = end;
                return .enough;
            };
            const start = end -| scan_chunk_bytes;
            const len: usize = @intCast(end - start);

            const n = if (w.verifier) |v|
                v.read(file, day, part, w.scratch[0..len], start) catch |err| switch (err) {
                    error.CursorStale => return error.CursorStale,
                    error.Cancelled => {
                        w.cancelled = true;
                        w.stopped = .budget;
                        w.resume_at = end;
                        return .enough;
                    },
                }
            else
                file.readPositionalAll(w.io, w.scratch[0..len], start) catch |err| {
                    w.warnOnce(err);
                    return .gave_up;
                };
            // Short of what was asked for leaves a hole in the middle of
            // the range rather than at the end of it, and a hole is the one
            // thing a cursor cannot be walked across.
            if (n != len) return .gave_up;

            var bytes = w.scratch[0..len];
            if (start > 0) {
                // Whatever sits before the first newline began in the
                // window before this one. Give it back rather than parse
                // half of it: the next step reads it whole.
                const nl = std.mem.indexOfScalar(u8, bytes, '\n') orelse return .gave_up;
                const next_end = start + nl + 1;

                // A window that does not move is a window that never ends.
                // Both ways that happens -- no newline at all, or the only
                // one sitting on the last byte -- mean the same thing: a
                // line longer than the window, which `append` cannot even
                // write. Leave this generation to it.
                if (next_end >= end) return .gave_up;

                bytes = bytes[nl + 1 ..];
                end = next_end;
            } else {
                end = 0;
            }

            // `end` is the start of the whole lines just handed over, so
            // it is also the position a walk that stops before them
            // resumes from.
            if (try w.chunk(bytes, end)) return .enough;
        }
        return .start_of_file;
    }

    /// Walk the whole lines in one window, newest first. True when the
    /// walk should stop here.
    ///
    /// `base` is the file offset `bytes[0]` sits at. It is what turns a
    /// stop in the middle of the window into a position the next call can
    /// resume from: everything before `base + rest.len` is still
    /// unread.
    fn chunk(w: *Walk, bytes: []const u8, base: u64) Allocator.Error!bool {
        // Counted a window at a time rather than a line at a time: the
        // budget is a wall, not a measurement, and overshooting it by one
        // window is cheaper than checking it a thousand times.
        w.scanned += bytes.len;

        var rest = bytes;
        while (rest.len > 0) {
            const nl = std.mem.lastIndexOfScalar(u8, rest, '\n');
            const line = if (nl) |i| rest[i + 1 ..] else rest;
            // Where this line ends, taken before `rest` drops it. A page
            // that stops on this line without consuming it resumes from
            // here, so the next scan reads it again whole.
            const line_end = base + @as(u64, @intCast(rest.len));
            rest = if (nl) |i| rest[0..i] else rest[0..0];

            // **Between lines, so a cancel arrives while there is still
            // work to save.** The record below `line_end` is not consumed:
            // the cursor names it and the next call reads it whole.
            if (w.cancel) |c| if (c.asked()) {
                w.stopped = .budget;
                w.cancelled = true;
                w.resume_at = line_end;
                return true;
            };

            _ = w.arena.reset(.retain_capacity);
            const parsed = parseLine(w.arena.allocator(), line) orelse {
                if (line.len > 0) w.gap = true;
                continue;
            };

            // No seq is no cursor. An older Polter wrote lines without one
            // and they are still worth keeping on disk; handing one back to
            // a caller that pages by `before_seq` would break the rule it
            // pages by, because there is no number to ask from. A caller
            // that pages by the physical cursor or by an anchor says so,
            // and those lines go back with the `Pos` that names them.
            if (parsed.seq == 0 and w.unsequenced == .skip) continue;
            if (parsed.seq != 0 and w.before_seq != 0 and parsed.seq >= w.before_seq) continue;

            // Not redundant, even though the file being walked is one
            // group's own directory. A directory name is a filing decision
            // and `group` is what the line says about itself: two names
            // longer than `max_segment` share a directory when their
            // hashes collide, and a file put there by hand can say
            // anything at all. The line is what is believed.
            if (!std.mem.eql(u8, parsed.group, w.group)) continue;
            w.scanned_seq_floor = if (w.scanned_seq_floor) |floor| @min(floor, parsed.seq) else parsed.seq;

            // What this reader may not see is not in the page at all, and
            // not in `exhausted`'s way either: skipping it is the same as
            // the line never having been said.
            if (!w.scope.sees(parsed.channel, @intCast(@max(parsed.at_ms, 0)))) continue;

            // Asked after the group and the cursor, before anything is
            // copied: a line the caller did not ask for should cost a
            // comparison, not an allocation.
            if (!w.filter.admits(parsed.at_ms, parsed.channel, parsed.text)) continue;

            const from = std.fmt.parseUnsigned(Bus.Id, parsed.from, 0) catch {
                w.gap = true;
                continue;
            };

            const group = try w.alloc.dupe(u8, parsed.group);
            errdefer w.alloc.free(group);
            const author = try w.alloc.dupe(u8, parsed.author);
            errdefer w.alloc.free(author);
            const text = try w.alloc.dupe(u8, parsed.text);
            errdefer w.alloc.free(text);
            const mentions = try copyMentions(w.alloc, parsed.mentions);
            errdefer freeMentions(w.alloc, mentions);
            const role = try copyRole(w.alloc, parsed.role);
            errdefer if (role) |r| w.alloc.free(r);

            // The place the line occupies, for the anchor that will name
            // it later. `line` is the line without its newline, so the
            // start is the end less its length -- true both for a line in
            // the middle of a window and for the last one in it.
            const pos: Pos = .{
                .day = w.cur_day,
                .part = w.cur_part,
                .inode = w.cur_inode,
                .start = line_end - @as(u64, @intCast(line.len)),
                .end = line_end,
                .check = std.hash.Wyhash.hash(0, line),
            };

            const entry: Entry = .{
                .seq = parsed.seq,
                .at_ms = parsed.at_ms,
                .group = group,
                .from = from,
                .author = author,
                .summary = parsed.summary,
                .text = text,
                .channel = parsed.channel,
                .covers_from_log = parsed.covers_from_log,
                .mentions = mentions,
                .role = role,
                .pos = pos,
            };

            // **Before this record joins the page, not after.** A record
            // that cannot fit is left unread: `line_end` names the byte
            // after it, so the cursor the caller gets is the one that
            // reads it again. The separator is charged to every record
            // but the first, because that is what the reply will write.
            if (w.output) |b| {
                const separator: usize = if (w.found.items.len == 0) 0 else 1;
                const cost = outputCost(b, w.output_used, &entry, separator) orelse {
                    freeEntry(w.alloc, entry);
                    w.stopped = if (w.found.items.len == 0) .too_large else .full;
                    w.resume_at = line_end;
                    return true;
                };
                w.output_used += cost;
            }
            try w.found.append(w.alloc, entry);
            if (w.found.items.len >= w.want) {
                w.stopped = .full;
                // `rest` is the part of the window still unread, and it
                // is a prefix of `bytes`, so its length is exactly how
                // far the unread region reaches from `base`.
                w.resume_at = base + @as(u64, @intCast(rest.len));
                return true;
            }
        }

        // Out of budget stops the walk short on purpose. A quiet group
        // buried under megabytes of another one's traffic comes back as an
        // empty page with `exhausted = false`, the cursor where it was, and
        // the caller free to ask again -- which is the honest answer, and
        // the only one that does not either block or lie about the end.
        if (w.scanned >= history_scan_bytes) {
            w.stopped = .budget;
            // Every line in this window was read, so the unread region
            // ends where the window's whole lines began.
            w.resume_at = base;
            return true;
        }
        return false;
    }

    /// Say it once. A page that stops short is a page the caller will ask
    /// for again, and a log line per attempt would be the only thing in
    /// the log.
    fn warnOnce(w: *Walk, err: anyerror) void {
        if (w.warned) return;
        w.warned = true;
        log.warn("chat log: could not read back err={}", .{err});
    }
};

/// Fill the record in from the stream, if it has fallen behind.
///
/// The record can only ever lag by a suffix: both are written in one call,
/// stream first, in seq order. So everything the record is missing is above
/// the highest seq it holds, which makes `Tree.head` an exact starting
/// point rather than an estimate -- and that in turn is what makes this
/// safe to run on every start. A marker file saying "already done" can be
/// wrong; a number measured off the files themselves cannot be.
///
/// Steady state is one 64KB read per group directory and nothing written.
///
/// What it cannot fill in is what the stream has already forgotten: the
/// stream rotates at 8MB and keeps two generations. That is not a hole this
/// can close, and it is the reason the record rather than the stream is the
/// fuller of the two.
fn backfill(self: *ChatLog) void {
    const measured = self.tree.head() orelse {
        log.warn(
            "chat log: could not tell how far the record goes; not filling it in",
            .{},
        );
        return;
    };
    // The record's own head only ever says how far the record goes while
    // nothing has been taken out of it. Taking a group's directory away
    // (the control room's delete) or its old days (clearing the chat) can
    // take the highest numbers with them, and the stream still has those
    // lines: measured alone, the floor drops and the next start writes
    // the deleted group straight back, listed again (task 1665). So the
    // head is written down before anything is removed (`holdFloor`), and
    // the floor is whichever is higher.
    const held = readFloor(self.alloc, self.io, self.dir);
    const floor = @max(measured, held);
    if (floor >= self.head()) return;

    // **Only into a group directory that is there** (task 1763). The floor
    // above is only as good as what is written down, and `holdFloor` is
    // written by Polter's own deletes: a group's directory removed any other
    // way -- by hand, by a script tidying up after a test -- took its
    // numbers with it and wrote nothing down. On a test machine that put
    // two deleted groups back at the next start, listed and with their
    // members inferred. A directory a line would have to *make* is a group
    // that is not there to fill in: every group that exists has one from
    // the moment it is made (`GroupLog.note`), so the tail this is for --
    // the record short of the stream after a crash -- always lands in a
    // directory that is already there.
    //
    // The one exception is a record with no group directory at all and
    // nothing held: an install from before the record, whose whole history
    // is in the stream and whose directories were never made. That is what
    // this function was first written for, and it still fills everything
    // in. **Asked of the directories, not of `measured`**: a group made and
    // never spoken in has a directory and no numbers, and a record of only
    // those is not an install from before the record.
    const into: Into = if (held == 0 and !self.anyGroupDir()) .any_group else .existing_groups;

    var seen: std.StringHashMapUnmanaged(bool) = .empty;
    defer {
        var it = seen.keyIterator();
        while (it.next()) |k| self.alloc.free(k.*);
        seen.deinit(self.alloc);
    }

    const old = std.fmt.allocPrint(self.alloc, "{s}.1", .{self.path}) catch return;
    defer self.alloc.free(old);

    // Oldest generation first, so the record is written in the same order a
    // live run writes it.
    self.replay(old, floor, into, &seen);
    self.replay(self.path, floor, into, &seen);
}

/// Whether the record has any group directory in it. The stream files sit
/// in the same directory and are files, so a directory is a group's.
fn anyGroupDir(self: *ChatLog) bool {
    var d = std.Io.Dir.cwd().openDir(self.io, self.dir, .{ .iterate = true }) catch return false;
    defer d.close(self.io);
    var it = d.iterate();
    while (it.next(self.io) catch null) |entry| {
        const kind = if (entry.kind != .unknown) entry.kind else k: {
            const st = d.statFile(self.io, entry.name, .{ .follow_symlinks = false }) catch continue;
            break :k st.kind;
        };
        if (kind == .directory) return true;
    }
    return false;
}

/// Which groups `replay` may write into. Two values rather than a bool, so
/// the call says which case it is.
const Into = enum { any_group, existing_groups };

/// Whether `group`'s directory is in the record, asked once per group and
/// remembered in `seen`. A group without one is said once in the log, with
/// the reason: a line quietly not written is otherwise indistinguishable
/// from one that was lost.
fn groupThere(self: *ChatLog, group: []const u8, seen: *std.StringHashMapUnmanaged(bool)) bool {
    if (seen.get(group)) |there| return there;

    const there = there: {
        const seg = encodeGroup(self.alloc, group) catch break :there false;
        defer self.alloc.free(seg);
        const path = std.fs.path.join(self.alloc, &.{ self.dir, seg }) catch break :there false;
        defer self.alloc.free(path);
        const st = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch break :there false;
        break :there st.kind == .directory;
    };

    // Not remembered when the name cannot be kept: asked again next line,
    // which costs a stat and changes no answer.
    const key = self.alloc.dupe(u8, group) catch return there;
    seen.put(self.alloc, key, there) catch {
        self.alloc.free(key);
        return there;
    };
    if (!there) log.info(
        "chat log: not filling in {s} from the stream: it has no directory (deleted, or renamed away)",
        .{group},
    );
    return there;
}

/// Where the held floor is kept: `<state>/chat/record.floor`, one decimal
/// number. The dot is what keeps it out of the way of a group: a group's
/// name is lowercase letters, digits and dashes (`Chat.isValidName`), so no
/// group's directory can be called this.
pub const floor_name = "record.floor";

/// Write down how far the record goes, **before** removing anything from it
/// (task 1665). `backfill` fills the record in from the stream above the
/// highest seq the record holds; remove the files holding the highest
/// numbers and that floor drops, and the lines that were removed come back
/// from the stream at the next start -- a deleted group listed again, a
/// cleared chat refilled.
///
/// Why this rather than rewriting the stream: the stream is what the
/// archive plugin follows by seq and offset, and it is only ever appended
/// to (see the header). Rewriting it under a reader that has a mark into it
/// is the one thing that file is shaped to never need. And a tombstone per
/// deleted name would have to answer "the same name, made again" -- a
/// number does not: every line written after this is above it.
///
/// The value is the record's head as measured now, or the stream's when the
/// record cannot be measured, and never lower than what is already held.
/// While a run is going the two are the same number -- every message goes
/// to both in one call. Measuring the record rather than the stream keeps
/// the one thing `backfill` is for: a record left short by a crash is
/// still filled in next time.
///
/// An error is a reason not to remove anything: removing it anyway is
/// removing it until the next start.
pub fn holdFloor(alloc: Allocator, io: std.Io, state_dir: []const u8) !void {
    const dir = try std.fs.path.join(alloc, &.{ state_dir, "chat" });
    defer alloc.free(dir);

    var tree: Tree = .{
        .owner = .chat,
        .alloc = alloc,
        .io = io,
        .dir = dir,
        .label = "chat log",
        .probe = tailSeq,
    };
    const measured = tree.head() orelse try streamSeq(alloc, io, dir);
    const held = readFloor(alloc, io, dir);
    if (measured <= held) return;

    var d = std.Io.Dir.cwd().openDir(io, dir, .{}) catch |err| switch (err) {
        // No chat directory is no record to hold a floor for.
        error.FileNotFound => return,
        else => return err,
    };
    defer d.close(io);

    var buf: [24]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d}\n", .{measured}) catch unreachable;
    var atomic = try d.createFileAtomic(io, floor_name, .{ .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, text);
    try atomic.replace(io);
}

/// The held floor, or 0 when none has been written. A file that does not
/// read as a number is said once and counts as none: that is the floor
/// there was before this file existed.
fn readFloor(alloc: Allocator, io: std.Io, dir: []const u8) u64 {
    const path = std.fs.path.join(alloc, &.{ dir, floor_name }) catch return 0;
    defer alloc.free(path);
    var buf: [32]u8 = undefined;
    const bytes = std.Io.Dir.cwd().readFile(io, path, &buf) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => {
            log.warn("chat log: could not read {s} err={}", .{ path, err });
            return 0;
        },
    };
    return std.fmt.parseUnsigned(u64, std.mem.trim(u8, bytes, " \r\n"), 10) catch {
        log.warn("chat log: {s} is not a number; ignored", .{path});
        return 0;
    };
}

/// The highest seq the stream holds, current generation first -- the same
/// reading as `recoverSeq`, for a caller with no log open.
fn streamSeq(alloc: Allocator, io: std.Io, dir: []const u8) !u64 {
    inline for (.{ "chat.jsonl", "chat.jsonl.1" }) |name| {
        const path = try std.fs.path.join(alloc, &.{ dir, name });
        defer alloc.free(path);
        if (std.Io.Dir.openFileAbsolute(io, path, .{})) |file| {
            defer file.close(io);
            const end = (try file.stat(io)).size;
            if (tailSeq(alloc, io, file, end)) |seq| return seq;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
    }
    return 0;
}

/// Copy every line of one stream generation above `floor` into the record.
///
/// A file that is not there is the ordinary case, not a failure: most logs
/// never rotate.
fn replay(
    self: *ChatLog,
    path: []const u8,
    floor: u64,
    into: Into,
    seen: *std.StringHashMapUnmanaged(bool),
) void {
    const file = std.Io.Dir.openFileAbsolute(self.io, path, .{}) catch return;
    defer file.close(self.io);

    const buf = self.alloc.alloc(u8, tail_chunk_bytes) catch return;
    defer self.alloc.free(buf);

    var arena: std.heap.ArenaAllocator = .init(self.alloc);
    defer arena.deinit();

    var offset: u64 = 0;
    while (true) {
        const n = file.readPositionalAll(self.io, buf, offset) catch return;
        if (n == 0) return;

        const win = buf[0..n];
        const nl = std.mem.lastIndexOfScalar(u8, win, '\n') orelse {
            // Short of a window with no newline is a torn tail, which is
            // not a line yet. A full window with none is a line longer
            // than `append` can write; step over it rather than spin.
            if (n < buf.len) return;
            offset += n;
            continue;
        };

        var rest = win[0 .. nl + 1];
        while (rest.len > 0) {
            const e = std.mem.indexOfScalar(u8, rest, '\n').?;
            const line = rest[0 .. e + 1];
            rest = rest[e + 1 ..];

            _ = arena.reset(.retain_capacity);
            const parsed = parseLine(arena.allocator(), line[0..e]) orelse continue;
            if (parsed.seq == 0 or parsed.seq <= floor) continue;
            if (into == .existing_groups and !self.groupThere(parsed.group, seen)) continue;

            // The line goes across as it was written, not re-rendered:
            // the record then holds the stream's own bytes.
            self.tree.write(parsed.group, parsed.at_ms, line);
        }

        offset += nl + 1;
    }
}

const testing = std.testing;

/// A scratch state directory, laid out the way `open` expects one.
fn testDir(alloc: Allocator, io: std.Io) ![]const u8 {
    var raw: [6]u8 = undefined;
    io.random(&raw);
    const dir = try std.fmt.allocPrint(alloc, "/tmp/polter-chatlog-{x}", .{&raw});
    try std.Io.Dir.cwd().createDirPath(io, dir);
    return dir;
}

test "a fresh log starts counting at one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();

    try testing.expectEqual(@as(u64, 1), l.append("build", 7, "worker", 1000, false, "hi", 0));
    try testing.expectEqual(@as(u64, 2), l.append("build", 7, "worker", 1001, false, "again", 0));
}

test "reopening carries on from the file rather than from one" {
    // The whole point of the log's own numbering: a cursor handed out last
    // night has to still mean the same line this morning.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    {
        var l = try ChatLog.open(testing.allocator, io, dir);
        defer l.deinit();
        _ = l.append("build", 7, "worker", 1000, false, "one", 0);
        _ = l.append("build", 7, "worker", 1001, false, "two", 0);
        _ = l.append("build", 7, "worker", 1002, false, "three", 0);
    }

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();
    try testing.expectEqual(@as(u64, 4), l.next_seq);
    try testing.expectEqual(@as(u64, 4), l.append("build", 7, "worker", 1003, false, "four", 0));
}

test "a torn last line neither loses the count nor swallows the next message" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    const path = try std.fs.path.join(alloc, &.{ dir, "chat", "chat.jsonl" });
    const half = "{\"seq\":3,\"at_ms\":1002,\"gro";
    {
        var l = try ChatLog.open(testing.allocator, io, dir);
        defer l.deinit();
        _ = l.append("build", 7, "worker", 1000, false, "one", 0);
        _ = l.append("build", 7, "worker", 1001, false, "two", 0);

        // What a crash mid-write leaves behind.
        try l.file.writePositionalAll(io, half, l.written);
    }

    {
        var l = try ChatLog.open(testing.allocator, io, dir);
        defer l.deinit();

        // The wreckage is skipped, not counted.
        try testing.expectEqual(@as(u64, 3), l.next_seq);
        _ = l.append("build", 7, "worker", 1003, false, "three", 0);
    }

    // And the new message is a line of its own.
    const f = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer f.close(io);
    const size: usize = @intCast((try f.stat(io)).size);
    const body = try alloc.alloc(u8, size);
    _ = try f.readPositionalAll(io, body, 0);

    var lines = std.mem.splitScalar(u8, body[0 .. body.len - 1], '\n');
    var n: usize = 0;
    while (lines.next()) |line| : (n += 1) {
        // The wreckage stands alone; nothing was appended onto the end of
        // it, which is the failure the patch exists to prevent.
        if (n == 2) try testing.expectEqualStrings(half, line);
        if (n == 3) try testing.expect(std.mem.startsWith(u8, line, "{\"seq\":3,"));
    }
    try testing.expectEqual(@as(usize, 4), n);
}

test "an empty file recovers nothing rather than guessing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();

    try testing.expectEqual(@as(u64, 0), l.written);
    try testing.expectEqual(@as(u64, 1), l.next_seq);
}

test "the count survives a rotation it did not see" {
    // Restarting just after a rotation finds an empty current file. Only
    // the generation moved aside knows how far the numbering had got.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    const path = try std.fs.path.join(alloc, &.{ dir, "chat", "chat.jsonl" });
    const rotated = try std.fmt.allocPrint(alloc, "{s}.1", .{path});

    {
        var l = try ChatLog.open(testing.allocator, io, dir);
        defer l.deinit();
        _ = l.append("build", 7, "worker", 1000, false, "one", 0);
        _ = l.append("build", 7, "worker", 1001, false, "two", 0);
    }

    // Rotation, done to the files rather than by filling 8MB.
    try std.Io.Dir.renameAbsolute(path, rotated, io);

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();
    try testing.expectEqual(@as(u64, 3), l.append("build", 7, "worker", 1002, false, "three", 0));
}

/// The five messages the paging tests below all read back, interleaved
/// with another group's so that filtering has something to fail at.
fn testSeed(l: *ChatLog) void {
    _ = l.append("build", 0xdeadbeef, "worker-core", 1000, false, "one", 0);
    _ = l.append("research", 0xdeadbeef, "worker-core", 1001, false, "x", 0);
    _ = l.append("build", 0xdeadbeef, "worker-core", 1002, false, "two", 0);
    _ = l.append("build", 0xdeadbeef, "worker-core", 1003, true, "three", 0);
    _ = l.append("research", 0xdeadbeef, "worker-core", 1004, false, "y", 0);
}

test "a word and a date take back only what was asked for" {
    // **What makes a compaction a boundary instead of a wall.** Once the
    // group's own log stops carrying what was compacted away, the only
    // road back is this one -- and paging a night back one screen at a
    // time to find one sentence spends exactly the context the compaction
    // was for.
    const alloc = testing.allocator;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer {
        std.Io.Dir.cwd().deleteTree(io, dir) catch {};
        alloc.free(dir);
    }

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();
    testSeed(&l);

    // By word. ASCII case is ignored, which is the only thing that can be
    // said about case without knowing the language.
    {
        const page = try l.history(alloc, "build", 0, 10, .{ .match = "TW" }, .everything);
        defer ChatLog.freePage(alloc, page);
        try testing.expectEqual(@as(usize, 1), page.entries.len);
        try testing.expectEqualStrings("two", page.entries[0].text);
    }

    // A word nobody said is an empty page, not an error.
    {
        const page = try l.history(alloc, "build", 0, 10, .{ .match = "nowhere" }, .everything);
        defer ChatLog.freePage(alloc, page);
        try testing.expectEqual(@as(usize, 0), page.entries.len);
    }

    // By clock: `since` includes its instant and `until` excludes it, so
    // two adjacent ranges neither overlap nor leave a gap.
    {
        const page = try l.history(alloc, "build", 0, 10, .{ .since_ms = 1002 }, .everything);
        defer ChatLog.freePage(alloc, page);
        try testing.expectEqual(@as(usize, 2), page.entries.len);
        try testing.expectEqualStrings("two", page.entries[0].text);
    }
    {
        const page = try l.history(alloc, "build", 0, 10, .{ .until_ms = 1002 }, .everything);
        defer ChatLog.freePage(alloc, page);
        try testing.expectEqual(@as(usize, 1), page.entries.len);
        try testing.expectEqualStrings("one", page.entries[0].text);
    }

    // And the two compose, along with the group the walk was already
    // filing by.
    {
        const page = try l.history(alloc, "build", 0, 10, .{
            .since_ms = 1001,
            .until_ms = 1003,
            .match = "o",
        }, .everything);
        defer ChatLog.freePage(alloc, page);
        try testing.expectEqual(@as(usize, 1), page.entries.len);
        try testing.expectEqualStrings("two", page.entries[0].text);
    }

    // An empty filter is what every existing caller passes, and it changes
    // nothing.
    {
        const page = try l.history(alloc, "build", 0, 10, .{}, .everything);
        defer ChatLog.freePage(alloc, page);
        try testing.expectEqual(@as(usize, 3), page.entries.len);
    }
}

test "a day the filter cannot want is not opened" {
    // The cheap half of the same question. A day outside the range cannot
    // hold a message inside it, and the file name already says which day
    // it is -- so a week's search over a month of logs opens seven files,
    // not thirty.
    const day: u32 = daylog.dayOf(1_700_000_000_000);
    const f: Filter = .{ .since_ms = 1_700_000_000_000 };

    try testing.expect(f.admitsDay(day));
    try testing.expect(f.admitsDay(day + 1));
    try testing.expect(!f.admitsDay(day - 1));

    const until: Filter = .{ .until_ms = 1_700_000_000_000 };
    try testing.expect(until.admitsDay(day));
    try testing.expect(!until.admitsDay(day + 1));

    // No bounds admits every day, which is what an unfiltered page needs.
    const none: Filter = .{};
    try testing.expect(none.admitsDay(day));
    try testing.expect(none.admitsDay(0));
}

test "history hands back one group's messages, oldest first" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();
    testSeed(&l);

    // Read back through the same handle that just wrote it: what the log
    // holds is what is on the disk, not what is still in a buffer.
    const page = try l.history(testing.allocator, "build", 0, 10, .{}, .everything);
    defer ChatLog.freePage(testing.allocator, page);

    try testing.expectEqual(@as(usize, 3), page.entries.len);
    try testing.expect(page.exhausted);

    try testing.expectEqual(@as(u64, 1), page.entries[0].seq);
    try testing.expectEqual(@as(u64, 3), page.entries[1].seq);
    try testing.expectEqual(@as(u64, 4), page.entries[2].seq);

    try testing.expectEqualStrings("one", page.entries[0].text);
    try testing.expectEqualStrings("two", page.entries[1].text);
    try testing.expectEqualStrings("three", page.entries[2].text);

    try testing.expect(!page.entries[0].summary);
    try testing.expect(page.entries[2].summary);

    for (page.entries) |e| {
        try testing.expectEqualStrings("build", e.group);
        try testing.expectEqualStrings("worker-core", e.author);
        try testing.expectEqual(@as(Bus.Id, 0xdeadbeef), e.from);
    }
    try testing.expectEqual(@as(i64, 1000), page.entries[0].at_ms);
    try testing.expectEqual(@as(i64, 1003), page.entries[2].at_ms);
}

test "before_seq is a bound the page never touches" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();
    testSeed(&l);

    {
        const page = try l.history(testing.allocator, "build", 4, 10, .{}, .everything);
        defer ChatLog.freePage(testing.allocator, page);

        try testing.expectEqual(@as(usize, 2), page.entries.len);
        try testing.expectEqual(@as(u64, 1), page.entries[0].seq);
        try testing.expectEqual(@as(u64, 3), page.entries[1].seq);
    }

    // And the loop a caller actually runs: hand the oldest seq you were
    // given back as the next bound, and the two pages meet without an
    // overlap and without a gap.
    const first = try l.history(testing.allocator, "build", 0, 2, .{}, .everything);
    defer ChatLog.freePage(testing.allocator, first);
    try testing.expectEqual(@as(usize, 2), first.entries.len);
    try testing.expectEqual(@as(u64, 3), first.entries[0].seq);
    try testing.expectEqual(@as(u64, 4), first.entries[1].seq);

    const second = try l.history(testing.allocator, "build", first.entries[0].seq, 2, .{}, .everything);
    defer ChatLog.freePage(testing.allocator, second);
    try testing.expectEqual(@as(usize, 1), second.entries.len);
    try testing.expectEqual(@as(u64, 1), second.entries[0].seq);
    try testing.expect(second.exhausted);
}

test "a page that fills up says there may be more" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();
    for (0..5) |i| {
        _ = l.append("build", 1, "worker", @intCast(1000 + i), false, "hi", 0);
    }

    {
        const page = try l.history(testing.allocator, "build", 0, 2, .{}, .everything);
        defer ChatLog.freePage(testing.allocator, page);
        try testing.expectEqual(@as(usize, 2), page.entries.len);
        try testing.expect(!page.exhausted);
    }
    {
        const page = try l.history(testing.allocator, "build", 0, 100, .{}, .everything);
        defer ChatLog.freePage(testing.allocator, page);
        try testing.expectEqual(@as(usize, 5), page.entries.len);
        try testing.expect(page.exhausted);
    }
}

test "asking for nothing reads nothing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();
    testSeed(&l);

    // Not `exhausted`: a caller that asked for nothing has not been told
    // anything about where the beginning is.
    const page = try l.history(testing.allocator, "build", 0, 0, .{}, .everything);
    try testing.expectEqual(@as(usize, 0), page.entries.len);
    try testing.expect(!page.exhausted);
}

test "a line with no seq is not a line a cursor can point at" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();

    _ = l.append("build", 1, "worker", 1000, false, "one", 0);

    // What an older Polter left behind: a real message, in the right
    // group, with no number to page by.
    const legacy = "{\"at_ms\":1001,\"group\":\"build\",\"from\":\"0x0000000000000001\"," ++
        "\"author\":\"worker\",\"text\":\"legacy\"}\n";
    const day = try testDayPath(alloc, &l, "build", 1000);
    try testGraft(&l, io, day, legacy);

    _ = l.append("build", 1, "worker", 1002, false, "three", 0);

    const page = try l.history(testing.allocator, "build", 0, 10, .{}, .everything);
    defer ChatLog.freePage(testing.allocator, page);

    try testing.expectEqual(@as(usize, 2), page.entries.len);
    try testing.expectEqualStrings("one", page.entries[0].text);
    try testing.expectEqualStrings("three", page.entries[1].text);
    try testing.expect(page.exhausted);
}

test "a line with no seq is named by its place, and the place is checked" {
    // **The identity a line without a number has.** An older Polter wrote
    // real messages with no `seq`; a page that invents one puts two
    // different messages at the same number across a restart. What such a
    // line does have is a place -- file, generation, bytes -- and this is
    // that place being taken, read back, and refused when the file is no
    // longer the file it was taken from.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();

    _ = l.append("build", 1, "worker", 1000, false, "one", 0);

    const legacy = "{\"at_ms\":1001,\"group\":\"build\",\"from\":\"0x0000000000000001\"," ++
        "\"author\":\"worker\",\"text\":\"legacy\"}\n";
    const day = try testDayPath(alloc, &l, "build", 1000);
    try testGraft(&l, io, day, legacy);

    _ = l.append("build", 1, "worker", 1002, false, "three", 0);

    // The page an agent asks for by `before_seq` keeps its old answer:
    // there is no number for that line to be asked from.
    {
        const page = try l.history(testing.allocator, "build", 0, 10, .{}, .everything);
        defer ChatLog.freePage(testing.allocator, page);
        try testing.expectEqual(@as(usize, 2), page.entries.len);
    }

    // The scan that continues by physical position hands it back, with the
    // place that names it.
    var reader = try ChatLog.Reader.open(alloc, io, dir);
    defer reader.deinit();

    const pos: Pos = blk: {
        const page = try reader.scanUnsequenced(alloc, "build", 0, 10, .{}, .everything, null, null);
        defer ChatLog.freeScanPage(alloc, page);
        try testing.expectEqual(@as(usize, 3), page.entries.len);

        const e = page.entries[1];
        try testing.expectEqual(@as(u64, 0), e.seq);
        try testing.expectEqualStrings("legacy", e.text);
        const p = e.pos orelse return error.TestUnexpectedResult;
        try testing.expectEqual(dayOf(1001), p.day);
        try testing.expectEqual(@as(u32, 1), p.part);
        try testing.expect(p.inode != 0);
        // The line without its newline; `end` is the byte after it.
        try testing.expectEqual(@as(u64, legacy.len - 1), p.end - p.start);
        break :blk p;
    };

    // Read back by the place: one exact record, not a scan that hopes.
    {
        const back = try ChatLog.readPos(alloc, io, &reader.tree, "build", pos, .everything);
        defer ChatLog.freeEntry(alloc, back);
        try testing.expectEqual(@as(u64, 0), back.seq);
        try testing.expectEqualStrings("legacy", back.text);
        try testing.expectEqual(pos, back.pos.?);
    }

    // **Growth is not a reason to stop trusting the place.** The record is
    // append-only in normal use, so a later message does not move this one.
    _ = l.append("build", 1, "worker", 1003, false, "four", 0);
    {
        const back = try ChatLog.readPos(alloc, io, &reader.tree, "build", pos, .everything);
        defer ChatLog.freeEntry(alloc, back);
        try testing.expectEqualStrings("legacy", back.text);
    }

    // A line rewritten in place at the same length, **still valid JSON**:
    // `legacy` becomes `Legacy`. The inode and the size are unchanged and
    // the line parses, so without the checksum the read would hand back a
    // different message while looking entirely legal.
    l.tree.close();
    const text_at = pos.start + std.mem.indexOf(u8, legacy, "legacy").?;
    {
        const f = try std.Io.Dir.openFileAbsolute(io, day, .{ .mode = .read_write });
        defer f.close(io);
        try f.writePositionalAll(io, "L", text_at);
    }
    try testing.expectError(error.Stale, ChatLog.readPos(alloc, io, &reader.tree, "build", pos, .everything));

    // Put the byte back, so the next case starts from a real record.
    {
        const f = try std.Io.Dir.openFileAbsolute(io, day, .{ .mode = .read_write });
        defer f.close(io);
        try f.writePositionalAll(io, "l", text_at);
    }
    {
        const back = try ChatLog.readPos(alloc, io, &reader.tree, "build", pos, .everything);
        defer ChatLog.freeEntry(alloc, back);
        try testing.expectEqualStrings("legacy", back.text);
    }

    // **An unknown inode is not a matching one.** A position whose file
    // identity was never pinned cannot be verified against a file that was
    // replaced under the same name -- even one replaced with the same
    // bytes, which the checksum would agree with.
    var blind = pos;
    blind.inode = 0;
    try testing.expectError(error.Stale, ChatLog.readPos(alloc, io, &reader.tree, "build", blind, .everything));

    // Replaced under the same name with the same bytes: a different file,
    // and the inode is what says so.
    const whole = try std.Io.Dir.cwd().readFileAlloc(io, day, alloc, .limited(1 << 20));
    defer alloc.free(whole);
    const copy = try std.fmt.allocPrint(alloc, "{s}.copy", .{day});
    {
        const f = try std.Io.Dir.createFileAbsolute(io, copy, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, whole);
    }
    try std.Io.Dir.renameAbsolute(copy, day, io);
    try testing.expectError(error.Stale, ChatLog.readPos(alloc, io, &reader.tree, "build", pos, .everything));

    // A place in a file this group does not have is not found, rather than
    // read out of some other group's directory.
    var elsewhere = pos;
    // A day the record has no file for. The premise is asserted, not
    // assumed: `dayOf` takes milliseconds, and a value next to this test's
    // own 1970 clock would name the same day file the line is in.
    elsewhere.day = dayOf(1_800_000_000_000);
    try testing.expect(elsewhere.day != pos.day);
    try testing.expectError(error.NotFound, ChatLog.readPos(alloc, io, &reader.tree, "build", elsewhere, .everything));
}

test "a target and its neighbours are read around the place the anchor named" {
    // **What a search hit's click needs.** The target is read by its own
    // bytes, not found by paging the log until it turns up; the neighbours
    // walk outward from it, and each side reports where it can continue.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();

    const words = [_][]const u8{ "one", "two", "three", "four", "five" };
    for (words, 0..) |w, k| {
        _ = l.append("build", 1, "worker", 1000 + @as(i64, @intCast(k)), false, w, 0);
    }

    var reader = try ChatLog.Reader.open(alloc, io, dir);
    defer reader.deinit();

    const pos: Pos = blk: {
        const page = try reader.scan(alloc, "build", 0, 10, .{}, .everything, null, null);
        defer ChatLog.freeScanPage(alloc, page);
        for (page.entries) |e| {
            if (e.seq == 3) break :blk e.pos.?;
        }
        return error.TestUnexpectedResult;
    };

    const page = try ChatLog.around(alloc, io, &reader.tree, "build", .everything, pos, 3, 2, 1, 5, null);
    defer {
        for (page.entries) |e| ChatLog.freeEntry(alloc, e);
        alloc.free(page.entries);
    }

    try testing.expectEqual(@as(usize, 4), page.entries.len);
    try testing.expectEqual(@as(usize, 2), page.target_index);
    try testing.expectEqualStrings("one", page.entries[0].text);
    try testing.expectEqualStrings("two", page.entries[1].text);
    try testing.expectEqualStrings("three", page.entries[2].text);
    try testing.expectEqualStrings("four", page.entries[3].text);
    // Both sides continue from where the window stopped; the older one
    // reaches the beginning on the next page.
    try testing.expect(!page.older_at_end);
    try testing.expect(page.older != null);
    try testing.expect(!page.newer_at_end);
    {
        const rest = try reader.scan(alloc, "build", 0, 5, .{}, .everything, page.older, null);
        defer ChatLog.freeScanPage(alloc, rest);
        try testing.expectEqual(@as(usize, 0), rest.entries.len);
        try testing.expect(rest.exhausted());
    }

    // Towards newer, from the cursor the page handed back.
    const next = page.newer.?;
    const more = try ChatLog.forwardScan(alloc, io, &reader.tree, "build", 5, .everything, 5, next, next.question, null);
    defer {
        for (more.entries) |e| ChatLog.freeEntry(alloc, e);
        alloc.free(more.entries);
    }
    try testing.expectEqual(@as(usize, 1), more.entries.len);
    try testing.expectEqualStrings("five", more.entries[0].text);
    try testing.expectEqual(ScanStop.at_end, more.stop);

    // A message written after the question was asked is the next question's,
    // not this walk's.
    _ = l.append("build", 1, "worker", 1006, false, "six", 0);
    const day = try testDayPath(alloc, &l, "build", 1000);
    const size: u64 = blk: {
        const f = try std.Io.Dir.openFileAbsolute(io, day, .{});
        defer f.close(io);
        break :blk (try f.stat(io)).size;
    };
    const fresh: ForwardCursor = .{
        .day = pos.day,
        .part = pos.part,
        .offset = pos.end + 1,
        .end = size,
        .inode = pos.inode,
        .question = ChatLog.questionFor("build", .{}, .everything),
    };
    const bounded = try ChatLog.forwardScan(alloc, io, &reader.tree, "build", 10, .everything, 5, fresh, fresh.question, null);
    defer {
        for (bounded.entries) |e| ChatLog.freeEntry(alloc, e);
        alloc.free(bounded.entries);
    }
    try testing.expectEqual(@as(usize, 2), bounded.entries.len);
    try testing.expectEqualStrings("four", bounded.entries[0].text);
    try testing.expectEqualStrings("five", bounded.entries[1].text);
    try testing.expectEqual(ScanStop.at_end, bounded.stop);

    // A place that holds another number is stale, not a different message.
    try testing.expectError(
        error.Stale,
        ChatLog.around(alloc, io, &reader.tree, "build", .everything, pos, 4, 1, 1, 5, null),
    );

    // And a file replaced under the same name cannot be verified at all.
    const whole = try std.Io.Dir.cwd().readFileAlloc(io, day, alloc, .limited(1 << 20));
    defer alloc.free(whole);
    const copy = try std.fmt.allocPrint(alloc, "{s}.copy", .{day});
    {
        const f = try std.Io.Dir.createFileAbsolute(io, copy, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, whole);
    }
    try std.Io.Dir.renameAbsolute(copy, day, io);
    try testing.expectError(
        error.Stale,
        ChatLog.around(alloc, io, &reader.tree, "build", .everything, pos, 3, 1, 1, 5, null),
    );
}

test "page edges keep the captured end, and an empty page keeps its other boundary" {
    // **A boundary is a fact, not an absence.** A null cursor and "the
    // record ended" are two answers; the second is a flag. The end a page
    // was captured with is what its edges continue under -- a fresh stat
    // after an append would quietly widen the round.
    const q: u64 = 0x2793;
    const pos: Pos = .{ .day = 20261105, .part = 2, .inode = 77, .start = 100, .end = 150, .check = 9 };
    const cap: u64 = 4096;

    const one = [_]Entry{
        .{ .seq = 1, .at_ms = 0, .group = "g", .from = 1, .author = "", .summary = false, .text = "", .channel = 0, .covers_from_log = 0, .mentions = null, .role = null, .pos = pos },
    };
    const incoming_older: ScanCursor = .{ .day = 20261105, .part = 2, .offset = 40, .end = cap, .inode = 77, .question = q };

    // A page walked towards newer records: its older edge is the newest
    // returned record's own place, under the **captured** end.
    const edges = edgesWalkedNewer(&one, null, incoming_older, false, cap, q, .{ .stop = .at_end, .gap = false, .restarted = false, .cancelled = false });
    try testing.expect(edges.older != null);
    try testing.expectEqual(@as(u64, pos.start), edges.older.?.offset);
    try testing.expectEqual(cap, edges.older.?.end);
    try testing.expectEqual(@as(u64, 77), edges.older.?.inode);
    try testing.expect(edges.newer == null);
    try testing.expect(edges.newer_at_end);
    try testing.expect(!edges.older_at_end);

    // An empty page keeps the boundary on the side it did not walk, with
    // that side's own fact -- not "the end" by default.
    const incoming_newer: ForwardCursor = .{ .day = 20261105, .part = 2, .offset = 300, .end = cap, .inode = 77, .question = q };
    const empty = edgesWalkedOlder(&.{}, null, incoming_newer, false, cap, q, .{ .stop = .gap, .gap = true, .restarted = false, .cancelled = false });
    try testing.expect(empty.older == null);
    try testing.expect(!empty.older_at_end);
    try testing.expectEqual(incoming_newer, empty.newer.?);
    try testing.expect(!empty.newer_at_end);
}

test "a forward walk across a window boundary loses nothing and every place reads back" {
    // **The seam that a half-line makes.** A window ends in the middle of
    // a record; consuming the whole window would step over that record's
    // start, and computing a line's offset from the window's length would
    // shift every line by the half-line's size. Both are one counter.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();

    // Four hundred bytes a line: the 128 KiB window ends inside one of
    // them, not between two.
    const text = "x" ** 360;
    const lines: usize = 600;
    for (0..lines) |i| {
        _ = l.append("build", 1, "worker", 1000 + @as(i64, @intCast(i)), false, text, 0);
    }
    l.tree.close();

    var reader = try ChatLog.Reader.open(alloc, io, dir);
    defer reader.deinit();

    const day = try testDayPath(alloc, &l, "build", 1000);
    const size, const inode = blk: {
        const f = try std.Io.Dir.openFileAbsolute(io, day, .{});
        defer f.close(io);
        const st = try f.stat(io);
        break :blk .{ st.size, @as(u64, @intCast(st.inode)) };
    };
    try testing.expect(size > scan_chunk_bytes);

    const question = questionFor("build", .{}, .everything);
    var cursor = try forwardAtFileStart(alloc, io, &reader.tree, "build", dayOf(1000), 1, 0, question);
    // "Capture now" is the file's own size and its own identity.
    try testing.expectEqual(size, cursor.end);
    try testing.expectEqual(inode, cursor.inode);
    try testing.expectEqual(@as(u64, 0), cursor.offset);

    // Page by page, in a size that does not divide the record count.
    var seen: std.ArrayListUnmanaged(u64) = .empty;
    defer seen.deinit(alloc);
    var rounds: usize = 0;
    while (true) : (rounds += 1) {
        try testing.expect(rounds < 100);
        const page = try forwardScan(alloc, io, &reader.tree, "build", 137, .everything, 0, cursor, question, null);
        defer {
            for (page.entries) |e| freeEntry(alloc, e);
            alloc.free(page.entries);
        }
        for (page.entries) |e| try seen.append(alloc, e.seq);
        if (page.next) |c| {
            cursor = c;
        } else {
            try testing.expectEqual(ScanStop.at_end, page.stop);
            break;
        }
    }
    try testing.expectEqual(@as(usize, lines), seen.items.len);
    for (seen.items, 0..) |seq, i| try testing.expectEqual(@as(u64, i + 1), seq);

    // Every place names its own record when read back, and the offsets
    // are strictly increasing: a shifted start would fail both.
    const all = try forwardScan(alloc, io, &reader.tree, "build", 1000, .everything, 0, .{
        .day = dayOf(1000),
        .part = 1,
        .offset = 0,
        .end = size,
        .inode = inode,
        .question = question,
    }, question, null);
    defer {
        for (all.entries) |e| freeEntry(alloc, e);
        alloc.free(all.entries);
    }
    try testing.expectEqual(@as(usize, lines), all.entries.len);

    var previous: u64 = 0;
    for (all.entries, 0..) |e, i| {
        const pos = e.pos.?;
        try testing.expect(pos.start >= previous);
        try testing.expect(pos.start < pos.end);
        previous = pos.end;
        // Every record, not a sample: the read-back is what proves the
        // place is the place.
        if (i == 0 or i + 1 == lines or (i > 400 and i < 420)) {
            const back = try ChatLog.readPos(alloc, io, &reader.tree, "build", pos, .everything);
            defer ChatLog.freeEntry(alloc, back);
            try testing.expectEqual(e.seq, back.seq);
            try testing.expectEqualStrings(e.text, back.text);
        }
    }
}

test "a cancelled walk stops before consuming and resumes where it stood" {
    // **Cancellation is a flag checked between lines, not a kill.** A read
    // that is told to stop must not have consumed the record it was about
    // to hand over: the cursor it leaves names that record, and clearing
    // the flag continues from there with nothing lost or returned twice.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();
    const words = [_][]const u8{ "one", "two", "three", "four", "five" };
    for (words, 0..) |w, k| {
        _ = l.append("build", 1, "worker", 1000 + @as(i64, @intCast(k)), false, w, 0);
    }

    var reader = try ChatLog.Reader.open(alloc, io, dir);
    defer reader.deinit();

    var flag: std.atomic.Value(bool) = .init(true);
    const cancel: Cancel = .{ .flag = &flag };

    const stopped = try scanTreeCancel(
        alloc,
        io,
        &reader.tree,
        "build",
        0,
        10,
        .{},
        .everything,
        null,
        null,
        cancel,
    );
    defer freeScanPage(alloc, stopped);
    try testing.expect(stopped.cancelled);
    try testing.expectEqual(@as(usize, 0), stopped.entries.len);
    try testing.expectEqual(ScanStop.budget, stopped.stop);
    const next = stopped.next orelse return error.TestUnexpectedResult;

    // Towards newer, the same rule on the other walk.
    var fwd_flag: std.atomic.Value(bool) = .init(true);
    const fwd_cancel: Cancel = .{ .flag = &fwd_flag };
    const fresh: ForwardCursor = .{
        .day = next.day,
        .part = next.part,
        .offset = 0,
        .end = next.end,
        .inode = next.inode,
        .question = questionFor("build", .{}, .everything),
    };
    const fwd_stopped = try forwardScanCancel(
        alloc,
        io,
        &reader.tree,
        "build",
        10,
        .everything,
        0,
        fresh,
        fresh.question,
        null,
        fwd_cancel,
    );
    defer {
        for (fwd_stopped.entries) |e| freeEntry(alloc, e);
        alloc.free(fwd_stopped.entries);
    }
    try testing.expect(fwd_stopped.cancelled);
    try testing.expectEqual(@as(usize, 0), fwd_stopped.entries.len);
    try testing.expect(fwd_stopped.next != null);

    // Clearing the flag continues from where it stood: every message.
    flag.store(false, .release);
    const rest = try scanTreeCancel(
        alloc,
        io,
        &reader.tree,
        "build",
        0,
        10,
        .{},
        .everything,
        next,
        null,
        cancel,
    );
    defer freeScanPage(alloc, rest);
    try testing.expect(!rest.cancelled);
    try testing.expectEqual(@as(usize, 5), rest.entries.len);
}

test "a scan cursor walks past bytes it has already read" {
    // **The reason the cursor exists.** A query that matches nothing used
    // to be handed the newest two megabytes on every call and never reach
    // the older records. Each call here must read a new stretch, and the
    // last one must find the single message that matches at the bottom of
    // a file several times bigger than the budget.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();

    // The match is the oldest line. Everything above it is newer than the
    // answer, and there is enough of it to need more than one budget.
    _ = l.append("build", 1, "worker", 1000, false, "needle", 0);
    const filler = "x" ** (8 * 1024);
    for (1..701) |i| {
        const text = try std.fmt.allocPrint(alloc, "{d}-{s}", .{ i, filler });
        _ = l.append("build", 1, "worker", 1000 + @as(i64, @intCast(i)), false, text, 0);
    }

    var cursor: ?ScanCursor = null;
    var calls: usize = 0;
    var top: u64 = std.math.maxInt(u64);
    while (true) {
        const page = try l.historyScan(alloc, "build", 0, 1, .{ .match = "needle" }, .everything, cursor);
        defer ChatLog.freeScanPage(alloc, page);
        calls += 1;
        try testing.expect(calls < 20);

        if (page.entries.len > 0) {
            try testing.expectEqual(@as(usize, 1), page.entries.len);
            try testing.expectEqualStrings("needle", page.entries[0].text);
            try testing.expectEqual(@as(u64, 1), page.entries[0].seq);
            break;
        }

        // Nothing matched yet, and the honest answer is "keep asking from
        // here", not "no such message".
        try testing.expectEqual(ScanStop.budget, page.stop);
        try testing.expect(page.next != null);
        const next = page.next.?;
        // Every call reads bytes above the one before it: the walk moves
        // away from the file's end instead of starting there again.
        try testing.expect(next.offset < top);
        top = next.offset;
        cursor = next;
    }

    // More than one call: the budget really did run out before the
    // answer, which is the situation the old walk repeated forever.
    try testing.expect(calls >= 3);
}

test "a scan cursor keeps its question and walks past lines that are not records" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();

    _ = l.append("build", 1, "worker", 1000, false, "oldest", 0);

    // A foreign hand: one line that is not JSON at all, and one that is a
    // real message from before seq existed. Neither is a position a
    // cursor can point at, and neither may stop the walk getting past it.
    const legacy = "not json at all\n" ++
        "{\"at_ms\":1001,\"group\":\"build\",\"from\":\"0x0000000000000001\"," ++
        "\"author\":\"worker\",\"text\":\"legacy\"}\n";
    const day = try testDayPath(alloc, &l, "build", 1000);
    try testGraft(&l, io, day, legacy);

    _ = l.append("build", 1, "worker", 1002, false, "newest", 0);

    const first = try l.historyScan(alloc, "build", 0, 1, .{}, .everything, null);
    defer ChatLog.freeScanPage(alloc, first);
    try testing.expectEqual(@as(usize, 1), first.entries.len);
    try testing.expectEqualStrings("newest", first.entries[0].text);
    try testing.expectEqual(ScanStop.full, first.stop);
    const cursor = first.next orelse return error.TestUnexpectedResult;

    // The rest of the chain: the bad line and the line without a seq are
    // physically walked past, and the older real message still arrives.
    {
        const second = try l.historyScan(alloc, "build", 0, 1, .{}, .everything, cursor);
        defer ChatLog.freeScanPage(alloc, second);
        try testing.expectEqual(@as(usize, 1), second.entries.len);
        try testing.expectEqualStrings("oldest", second.entries[0].text);
        // **A line that cannot be read is a gap.** The walk gets past it, so
        // the older message still arrives, but the page cannot say the record
        // was read to its end: something was in it that nobody will see. The
        // flag used to mean only "a file could not be opened"; task 2793 gave
        // it the corrupt-line case as well, because a page that answers
        // `exhausted()` over a line it could not parse claims a completeness
        // it does not have.
        try testing.expect(second.gap);
    }

    // **The cursor belongs to one question.** A different group, filter
    // or reader is refused rather than walked from somebody else's
    // offset, and that is decided without reading anything.
    try testing.expectError(error.CursorMismatch, l.historyScan(alloc, "other", 0, 1, .{}, .everything, cursor));
    try testing.expectError(error.CursorMismatch, l.historyScan(alloc, "build", 0, 1, .{ .match = "x" }, .everything, cursor));
    try testing.expectError(error.CursorMismatch, l.historyScan(alloc, "build", 0, 1, .{}, Chat.Scope.public, cursor));

    // Asking for nothing is not a way around that check.
    try testing.expectError(error.CursorMismatch, l.historyScan(alloc, "build", 0, 0, .{}, Chat.Scope.public, cursor));
    {
        const empty = try l.historyScan(alloc, "build", 0, 0, .{}, .everything, cursor);
        defer ChatLog.freeScanPage(alloc, empty);
        try testing.expectEqual(@as(usize, 0), empty.entries.len);
        try testing.expectEqual(ScanStop.full, empty.stop);
        const again = empty.next orelse return error.TestUnexpectedResult;
        try testing.expectEqual(cursor.day, again.day);
        try testing.expectEqual(cursor.part, again.part);
        try testing.expectEqual(cursor.offset, again.offset);
        try testing.expectEqual(cursor.end, again.end);
        try testing.expectEqual(cursor.question, again.question);
    }

    // The old wrapper keeps its old answer for this caller.
    const none = try l.history(alloc, "build", 0, 0, .{}, .everything);
    defer ChatLog.freePage(alloc, none);
    try testing.expect(!none.exhausted);
}

test "a scan cursor is continued across growth and not believed across a rewrite" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();

    for (1..5) |i| {
        const text = try std.fmt.allocPrint(alloc, "m{d}", .{i});
        _ = l.append("build", 1, "worker", 1000 + @as(i64, @intCast(i)), false, text, 0);
    }

    const first = try l.historyScan(alloc, "build", 0, 1, .{}, .everything, null);
    defer ChatLog.freeScanPage(alloc, first);
    try testing.expectEqualStrings("m4", first.entries[0].text);
    try testing.expectEqual(ScanStop.full, first.stop);
    var cursor = first.next orelse return error.TestUnexpectedResult;

    // **Growth is live traffic.** Two more messages are said after the
    // cursor was taken; resuming must not start over at the new end and
    // must not hand them back as history.
    _ = l.append("build", 1, "worker", 1010, false, "m5", 0);
    _ = l.append("build", 1, "worker", 1011, false, "m6", 0);
    {
        const page = try l.historyScan(alloc, "build", 0, 1, .{}, .everything, cursor);
        defer ChatLog.freeScanPage(alloc, page);
        try testing.expectEqual(@as(usize, 1), page.entries.len);
        try testing.expectEqualStrings("m3", page.entries[0].text);
        try testing.expect(!page.restarted);
        cursor = page.next orelse return error.TestUnexpectedResult;
    }

    // The record shrinks under the cursor -- in place, so the file is
    // still the same file with fewer bytes. The offset may now name a
    // different line, so it is refused and the file is read from its end.
    const day = try testDayPath(alloc, &l, "build", 1001);
    l.tree.close();
    const two = "{\"seq\":1,\"at_ms\":1001,\"group\":\"build\",\"from\":\"0x1\",\"author\":\"w\",\"text\":\"m1\"}\n" ++
        "{\"seq\":2,\"at_ms\":1002,\"group\":\"build\",\"from\":\"0x1\",\"author\":\"w\",\"text\":\"m2\"}\n";
    {
        const f = try std.Io.Dir.createFileAbsolute(io, day, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, two);
    }
    {
        const page = try l.historyScan(alloc, "build", 0, 1, .{}, .everything, cursor);
        defer ChatLog.freeScanPage(alloc, page);
        try testing.expect(page.restarted);
        try testing.expectEqual(@as(usize, 1), page.entries.len);
        try testing.expectEqualStrings("m2", page.entries[0].text);
        cursor = page.next orelse return error.TestUnexpectedResult;
    }

    // Replaced under the same name: same bytes, same size, different
    // file. The inode is the only thing that can tell, and it does.
    const copy = try std.fmt.allocPrint(alloc, "{s}.copy", .{day});
    {
        const f = try std.Io.Dir.createFileAbsolute(io, copy, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, two);
    }
    try std.Io.Dir.renameAbsolute(copy, day, io);
    {
        const page = try l.historyScan(alloc, "build", 0, 1, .{}, .everything, cursor);
        defer ChatLog.freeScanPage(alloc, page);
        try testing.expect(page.restarted);
        try testing.expectEqual(@as(usize, 1), page.entries.len);
        try testing.expectEqualStrings("m2", page.entries[0].text);
        cursor = page.next orelse return error.TestUnexpectedResult;
    }

    // Taken away entirely: the cursor names a file nothing has, so the
    // walk neither guesses at it nor reads some other day as if it were.
    try std.Io.Dir.deleteFileAbsolute(io, day);
    {
        const page = try l.historyScan(alloc, "build", 0, 1, .{}, .everything, cursor);
        defer ChatLog.freeScanPage(alloc, page);
        try testing.expect(page.restarted);
        try testing.expectEqual(@as(usize, 0), page.entries.len);
        try testing.expectEqual(ScanStop.at_end, page.stop);
        // **Stopped at the end, and not finished.** The file the cursor named
        // is gone, so what the range held cannot be read; the walk is at its
        // end but the record was not read through. `exhausted()` said only
        // `stop == .at_end` until task 2793, which is why this used to pass:
        // a page that stopped at the end of what it could read called itself
        // complete over a missing file.
        try testing.expect(!page.exhausted());
    }
}

test "paging back over a file larger than one window loses nothing at the seams" {
    // The seam between two windows is where a backwards walk goes wrong,
    // and one window is 128KB, so the only way to test it is to write
    // more than that.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();

    const total: usize = 2500;
    const filler = "x" ** 200;
    for (1..total + 1) |i| {
        const text = try std.fmt.allocPrint(alloc, "{d}-{s}", .{ i, filler });
        try testing.expectEqual(@as(u64, i), l.append("build", 1, "worker", 1000, false, text, 0));
    }

    // Every seq exactly once, and the pages abut.
    const seen = try alloc.alloc(bool, total + 1);
    @memset(seen, false);

    var before: u64 = 0;
    var count: usize = 0;
    while (true) {
        const page = try l.history(testing.allocator, "build", before, 200, .{}, .everything);
        defer ChatLog.freePage(testing.allocator, page);

        for (page.entries, 0..) |e, i| {
            if (i > 0) try testing.expectEqual(page.entries[i - 1].seq + 1, e.seq);
            try testing.expect(!seen[@intCast(e.seq)]);
            seen[@intCast(e.seq)] = true;
            count += 1;
        }

        if (page.entries.len > 0) {
            const newest = page.entries[page.entries.len - 1].seq;
            if (before != 0) try testing.expectEqual(before, newest + 1);
            before = page.entries[0].seq;
        }
        if (page.exhausted) break;
        try testing.expect(page.entries.len > 0);
    }

    try testing.expectEqual(total, count);
    for (seen[1..]) |s| try testing.expect(s);

    // And the wall a caller cannot argue with.
    const greedy = try l.history(testing.allocator, "build", 0, 1000, .{}, .everything);
    defer ChatLog.freePage(testing.allocator, greedy);
    try testing.expectEqual(@as(usize, 200), greedy.entries.len);
    try testing.expect(!greedy.exhausted);
}

test "a log nothing was ever said into is already at its beginning" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();

    // Nothing to read is not the same as could not read: the caller has
    // seen everything there is and must be told to stop asking.
    const page = try l.history(testing.allocator, "build", 0, 10, .{}, .everything);
    defer ChatLog.freePage(testing.allocator, page);
    try testing.expectEqual(@as(usize, 0), page.entries.len);
    try testing.expect(page.exhausted);

    // Same answer for a group that was never spoken in at all.
    const other = try l.history(testing.allocator, "never-mentioned", 0, 10, .{}, .everything);
    defer ChatLog.freePage(testing.allocator, other);
    try testing.expectEqual(@as(usize, 0), other.entries.len);
    try testing.expect(other.exhausted);
}

test "a line longer than the window stops the walk instead of spinning on it" {
    // The seam is where a backwards walk can fail to move, and a walk that
    // does not move never returns. A line the window cannot see both ends
    // of is the one way that happens -- `append` cannot write one, but a
    // foreign hand editing the file can. It has to end the walk of that day
    // file, and it has to leave the caller told there is more rather than
    // told it has reached the beginning.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();

    _ = l.append("build", 1, "worker", 1000, false, "buried", 0);

    const giant = try alloc.alloc(u8, scan_chunk_bytes + 64 * 1024);
    @memset(giant, 'x');
    giant[giant.len - 1] = '\n';
    const day = try testDayPath(alloc, &l, "build", 1000);
    try testGraft(&l, io, day, giant);

    _ = l.append("build", 1, "worker", 1002, false, "reachable", 0);

    const page = try l.history(testing.allocator, "build", 0, 10, .{}, .everything);
    defer ChatLog.freePage(testing.allocator, page);

    // Everything on the near side of the wall, and nothing beyond it.
    try testing.expectEqual(@as(usize, 1), page.entries.len);
    try testing.expectEqualStrings("reachable", page.entries[0].text);
    try testing.expect(!page.exhausted);
}

test "a tail reads forward from nothing and hands back what was written" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();

    _ = l.append("build", 0xdeadbeef, "worker-core", 1000, false, "one", 0);
    _ = l.append("research", 0xdeadbeef, "other", 1001, false, "two", 0);
    _ = l.append("build", 0xdeadbeef, "worker-core", 1002, true, "three", 0);

    var t = try ChatLog.tail(testing.allocator, io, l.path, .{});
    defer t.deinit();

    const page = try t.next(testing.allocator, 10, 1 << 20);
    defer ChatLog.freePage(testing.allocator, page);

    try testing.expectEqual(@as(usize, 3), page.entries.len);
    try testing.expect(page.exhausted);

    try testing.expectEqual(@as(u64, 1), page.entries[0].seq);
    try testing.expectEqual(@as(u64, 2), page.entries[1].seq);
    try testing.expectEqual(@as(u64, 3), page.entries[2].seq);

    try testing.expectEqualStrings("one", page.entries[0].text);
    try testing.expectEqualStrings("two", page.entries[1].text);
    try testing.expectEqualStrings("three", page.entries[2].text);

    // Every group, unfiltered: deciding who may see what is the archive's
    // job, and it cannot make that decision about lines it never sees.
    try testing.expectEqualStrings("build", page.entries[0].group);
    try testing.expectEqualStrings("research", page.entries[1].group);
    try testing.expectEqualStrings("other", page.entries[1].author);

    try testing.expectEqual(@as(i64, 1002), page.entries[2].at_ms);
    try testing.expectEqual(@as(Bus.Id, 0xdeadbeef), page.entries[0].from);
    try testing.expect(!page.entries[0].summary);
    try testing.expect(page.entries[2].summary);

    try testing.expectEqual(@as(u64, 3), t.seq);
}

test "a tail that has caught up says so and picks up the next line later" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();

    _ = l.append("build", 1, "worker", 1000, false, "one", 0);
    _ = l.append("build", 1, "worker", 1001, false, "two", 0);

    var t = try ChatLog.tail(testing.allocator, io, l.path, .{});
    defer t.deinit();

    {
        const page = try t.next(testing.allocator, 10, 1 << 20);
        defer ChatLog.freePage(testing.allocator, page);
        try testing.expectEqual(@as(usize, 2), page.entries.len);
        try testing.expect(page.exhausted);
    }

    // A quiet minute is an ordinary answer, not a failure.
    {
        const page = try t.next(testing.allocator, 10, 1 << 20);
        defer ChatLog.freePage(testing.allocator, page);
        try testing.expectEqual(@as(usize, 0), page.entries.len);
        try testing.expect(page.exhausted);
    }

    // And a read-only handle sees bytes another handle wrote after it was
    // opened, which is the whole basis for not sharing the writer's.
    _ = l.append("build", 1, "worker", 1002, false, "three", 0);
    {
        const page = try t.next(testing.allocator, 10, 1 << 20);
        defer ChatLog.freePage(testing.allocator, page);
        try testing.expectEqual(@as(usize, 1), page.entries.len);
        try testing.expectEqual(@as(u64, 3), page.entries[0].seq);
        try testing.expectEqualStrings("three", page.entries[0].text);
    }
}

test "a tail stops at the limit and resumes exactly there" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();
    for (0..5) |i| {
        _ = l.append("build", 1, "worker", @intCast(1000 + i), false, "hi", 0);
    }

    var t = try ChatLog.tail(testing.allocator, io, l.path, .{});
    defer t.deinit();

    for ([_]u64{ 1, 3 }) |first| {
        const page = try t.next(testing.allocator, 2, 1 << 20);
        defer ChatLog.freePage(testing.allocator, page);
        try testing.expectEqual(@as(usize, 2), page.entries.len);
        try testing.expectEqual(first, page.entries[0].seq);
        try testing.expectEqual(first + 1, page.entries[1].seq);
        try testing.expect(!page.exhausted);
    }
    {
        const page = try t.next(testing.allocator, 2, 1 << 20);
        defer ChatLog.freePage(testing.allocator, page);
        try testing.expectEqual(@as(usize, 1), page.entries.len);
        try testing.expectEqual(@as(u64, 5), page.entries[0].seq);
        try testing.expect(page.exhausted);
    }

    // A budget smaller than a single message still buys one message. The
    // alternative is an archive that returns an empty page forever the
    // first time somebody pastes something large.
    var t2 = try ChatLog.tail(testing.allocator, io, l.path, .{});
    defer t2.deinit();
    const page = try t2.next(testing.allocator, 100, 1);
    defer ChatLog.freePage(testing.allocator, page);
    try testing.expectEqual(@as(usize, 1), page.entries.len);
    try testing.expectEqual(@as(u64, 1), page.entries[0].seq);
}

test "a half written line is not a line yet" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();

    _ = l.append("build", 1, "worker", 1000, false, "one", 0);
    _ = l.append("build", 1, "worker", 1001, false, "two", 0);

    var t = try ChatLog.tail(testing.allocator, io, l.path, .{});
    defer t.deinit();

    {
        const page = try t.next(testing.allocator, 10, 1 << 20);
        defer ChatLog.freePage(testing.allocator, page);
        try testing.expectEqual(@as(usize, 2), page.entries.len);
    }

    // What a write torn in half leaves on the disk. `written` is not moved
    // on, because the writer has not finished either.
    const whole = "{\"seq\":3,\"at_ms\":1002,\"group\":\"build\"," ++
        "\"from\":\"0x0000000000000001\",\"author\":\"worker\",\"text\":\"three\"}\n";
    const half = whole[0..30];
    try l.file.writePositionalAll(io, half, l.written);

    {
        const page = try t.next(testing.allocator, 10, 1 << 20);
        defer ChatLog.freePage(testing.allocator, page);
        try testing.expectEqual(@as(usize, 0), page.entries.len);
        try testing.expect(page.exhausted);
    }

    try l.file.writePositionalAll(io, whole[30..], l.written + half.len);
    l.written += whole.len;

    {
        const page = try t.next(testing.allocator, 10, 1 << 20);
        defer ChatLog.freePage(testing.allocator, page);
        try testing.expectEqual(@as(usize, 1), page.entries.len);
        try testing.expectEqual(@as(u64, 3), page.entries[0].seq);
        try testing.expectEqualStrings("three", page.entries[0].text);
    }
}

test "a tail rolls out of the rotated generation into the new one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    const path = try defaultPath(alloc, dir);
    const rotated = try std.fmt.allocPrint(alloc, "{s}.1", .{path});

    var t: Tail = undefined;
    var old_inode: u64 = 0;
    {
        var l = try ChatLog.open(testing.allocator, io, dir);
        defer l.deinit();
        _ = l.append("build", 1, "worker", 1000, false, "one", 0);
        _ = l.append("build", 1, "worker", 1001, false, "two", 0);

        t = try ChatLog.tail(testing.allocator, io, path, .{});
        old_inode = t.inode;

        const page = try t.next(testing.allocator, 10, 1 << 20);
        defer ChatLog.freePage(testing.allocator, page);
        try testing.expectEqual(@as(usize, 2), page.entries.len);

        // Written after the read caught up and before the rename: these
        // bytes are only reachable through the handle already open on
        // them, which is why the end of a generation has to be read before
        // anything is concluded from an inode.
        _ = l.append("build", 1, "worker", 1002, false, "three", 0);
    }
    defer t.deinit();

    try std.Io.Dir.renameAbsolute(path, rotated, io);

    var l2 = try ChatLog.open(testing.allocator, io, dir);
    defer l2.deinit();
    try testing.expectEqual(@as(u64, 4), l2.append("build", 1, "worker", 1003, false, "four", 0));

    const page = try t.next(testing.allocator, 10, 1 << 20);
    defer ChatLog.freePage(testing.allocator, page);

    try testing.expectEqual(@as(usize, 2), page.entries.len);
    try testing.expectEqual(@as(u64, 3), page.entries[0].seq);
    try testing.expectEqualStrings("three", page.entries[0].text);
    try testing.expectEqual(@as(u64, 4), page.entries[1].seq);
    try testing.expectEqualStrings("four", page.entries[1].text);

    // The numbering did not go backwards over the switch, and the mark now
    // names the generation being appended to.
    try testing.expectEqual(@as(u64, 4), t.seq);
    try testing.expect(t.current);
    try testing.expect(t.mark().inode != old_inode);
    try testing.expect(t.mark().inode != 0);
}

test "a mark taken and reopened lands on the same line" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();
    for (0..4) |i| {
        _ = l.append("build", 1, "worker", @intCast(1000 + i), false, "hi", 0);
    }

    var m: Mark = undefined;
    {
        var t = try ChatLog.tail(testing.allocator, io, l.path, .{});
        defer t.deinit();

        const page = try t.next(testing.allocator, 2, 1 << 20);
        defer ChatLog.freePage(testing.allocator, page);
        try testing.expectEqual(@as(u64, 2), page.entries[1].seq);
        m = t.mark();
    }
    try testing.expect(m.offset != 0);

    var t = try ChatLog.tail(testing.allocator, io, l.path, m);
    defer t.deinit();

    // The hint was believed, rather than a scan happening to land right.
    try testing.expectEqual(m.offset, t.offset);
    try testing.expectEqual(m.inode, t.inode);

    const page = try t.next(testing.allocator, 10, 1 << 20);
    defer ChatLog.freePage(testing.allocator, page);
    try testing.expectEqual(@as(usize, 2), page.entries.len);
    try testing.expectEqual(@as(u64, 3), page.entries[0].seq);
    try testing.expectEqual(@as(u64, 4), page.entries[1].seq);
}

test "a mark whose offset points at nonsense still finds the place" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();
    for (0..4) |i| {
        _ = l.append("build", 1, "worker", @intCast(1000 + i), false, "hi", 0);
    }

    var m: Mark = undefined;
    {
        var t = try ChatLog.tail(testing.allocator, io, l.path, .{});
        defer t.deinit();
        const page = try t.next(testing.allocator, 2, 1 << 20);
        defer ChatLog.freePage(testing.allocator, page);
        m = t.mark();
    }

    const spoiled = [_]Mark{
        // Inside a line rather than after one.
        .{ .seq = m.seq, .offset = m.offset - 3, .inode = m.inode },
        // Measured against some other file entirely.
        .{ .seq = m.seq, .offset = m.offset, .inode = 999_999 },
    };

    for (spoiled) |bad| {
        var t = try ChatLog.tail(testing.allocator, io, l.path, bad);
        defer t.deinit();

        // The hint was refused, so the walk starts at the front.
        try testing.expectEqual(@as(u64, 0), t.offset);

        // And being right never depended on the hint being right.
        const page = try t.next(testing.allocator, 10, 1 << 20);
        defer ChatLog.freePage(testing.allocator, page);
        try testing.expectEqual(@as(usize, 2), page.entries.len);
        try testing.expectEqual(@as(u64, 3), page.entries[0].seq);
        try testing.expectEqual(@as(u64, 4), page.entries[1].seq);
    }
}

test "a mark from a file that has since rotated is not believed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    const path = try defaultPath(alloc, dir);
    const rotated = try std.fmt.allocPrint(alloc, "{s}.1", .{path});

    var m: Mark = undefined;
    {
        var l = try ChatLog.open(testing.allocator, io, dir);
        defer l.deinit();
        _ = l.append("build", 1, "worker", 1000, false, "one", 0);
        _ = l.append("build", 1, "worker", 1001, false, "two", 0);
        _ = l.append("build", 1, "worker", 1002, false, "three", 0);

        var t = try ChatLog.tail(testing.allocator, io, path, .{});
        defer t.deinit();
        const page = try t.next(testing.allocator, 2, 1 << 20);
        defer ChatLog.freePage(testing.allocator, page);
        try testing.expectEqual(@as(u64, 2), page.entries[1].seq);
        m = t.mark();
    }

    // One rotation. The hint still names a file that is there, so it is
    // still worth having -- it just names the one moved aside.
    try std.Io.Dir.renameAbsolute(path, rotated, io);
    {
        var l = try ChatLog.open(testing.allocator, io, dir);
        defer l.deinit();
        _ = l.append("build", 1, "worker", 1003, false, "four", 0);
        _ = l.append("build", 1, "worker", 1004, false, "five", 0);

        var t = try ChatLog.tail(testing.allocator, io, path, m);
        defer t.deinit();
        try testing.expectEqual(m.offset, t.offset);
        try testing.expect(!t.current);

        const page = try t.next(testing.allocator, 10, 1 << 20);
        defer ChatLog.freePage(testing.allocator, page);
        try testing.expectEqual(@as(usize, 3), page.entries.len);
        try testing.expectEqual(@as(u64, 3), page.entries[0].seq);
        try testing.expectEqual(@as(u64, 4), page.entries[1].seq);
        try testing.expectEqual(@as(u64, 5), page.entries[2].seq);
    }

    // A second rotation writes over the generation the hint was measured
    // in. Now neither file matches, and the only honest thing left to do
    // is walk from the oldest generation there is.
    try std.Io.Dir.renameAbsolute(path, rotated, io);
    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();
    _ = l.append("build", 1, "worker", 1005, false, "six", 0);

    var t = try ChatLog.tail(testing.allocator, io, path, m);
    defer t.deinit();
    try testing.expectEqual(@as(u64, 0), t.offset);

    const page = try t.next(testing.allocator, 10, 1 << 20);
    defer ChatLog.freePage(testing.allocator, page);

    // Four and five out of the rotated generation, six out of the current
    // one, and nothing at or below the mark repeated.
    try testing.expectEqual(@as(usize, 3), page.entries.len);
    try testing.expectEqual(@as(u64, 4), page.entries[0].seq);
    try testing.expectEqual(@as(u64, 5), page.entries[1].seq);
    try testing.expectEqual(@as(u64, 6), page.entries[2].seq);
}

test "a line with no seq is skipped without stalling the read" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();

    _ = l.append("build", 1, "worker", 1000, false, "one", 0);

    // What an older Polter left behind, and what a stray editor might.
    const legacy = "{\"at_ms\":1001,\"group\":\"build\",\"from\":\"0x0000000000000001\"," ++
        "\"author\":\"worker\",\"text\":\"legacy\"}\n";
    try l.file.writePositionalAll(io, legacy, l.written);
    l.written += legacy.len;

    const junk = "not json at all\n";
    try l.file.writePositionalAll(io, junk, l.written);
    l.written += junk.len;

    _ = l.append("build", 1, "worker", 1002, false, "three", 0);

    var t = try ChatLog.tail(testing.allocator, io, l.path, .{});
    defer t.deinit();

    const page = try t.next(testing.allocator, 10, 1 << 20);
    defer ChatLog.freePage(testing.allocator, page);

    // Two, and the second of them is the proof that the offset moved past
    // the unusable lines rather than stopping on them.
    try testing.expectEqual(@as(usize, 2), page.entries.len);
    try testing.expectEqual(@as(u64, 1), page.entries[0].seq);
    try testing.expectEqual(@as(u64, 2), page.entries[1].seq);
    try testing.expectEqualStrings("three", page.entries[1].text);
    try testing.expect(page.exhausted);
}

test "defaultPath is where open puts the file" {
    // The archive works out the path itself, from another thread, so the
    // two ways of naming the file have to be the same one.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    const path = try defaultPath(alloc, dir);

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();
    try testing.expectEqualStrings(path, l.path);

    _ = l.append("build", 1, "worker", 1000, false, "one", 0);

    const st = try std.Io.Dir.cwd().statFile(io, path, .{});
    try testing.expect(st.size > 0);
}

test "a tail on a log that is not there says so" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    // An archive can be switched on before anybody has said anything. It
    // has to be told that plainly, because the answer is "come back in a
    // moment", not "there is nothing to archive" -- and the two look the
    // same from an empty page.
    const path = try defaultPath(alloc, dir);
    try testing.expectError(
        error.OpenFailed,
        ChatLog.tail(testing.allocator, io, path, .{}),
    );

    // And once there is a log, the same call finds it.
    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();
    var t = try ChatLog.tail(testing.allocator, io, path, .{});
    t.deinit();
}

/// One forward read, start to finish, on whatever allocator it is handed.
fn tailOnePage(alloc: Allocator, io: std.Io, path: []const u8) !void {
    var t = try ChatLog.tail(alloc, io, path, .{});
    defer t.deinit();

    // A limit below what is there, so the page is finished by
    // `toOwnedSlice` rather than by running out of file: that is the one
    // exit where a half-built page and its strings are both still live.
    const page = try t.next(alloc, 3, 1 << 20);
    ChatLog.freePage(alloc, page);
}

test "a forward read that runs out of memory leaves nothing behind" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();
    for (0..5) |i| {
        _ = l.append("build", 1, "worker", @intCast(1000 + i), false, "hi", 0);
    }

    // Every allocation in the path failed in turn. The page is built one
    // string at a time out of a file that is being appended to, so a leak
    // here would be a slow one that nothing else in the suite could see.
    try testing.checkAllAllocationFailures(
        testing.allocator,
        tailOnePage,
        .{ io, l.path },
    );
}

/// The record file a message written at `at_ms` into `group` lands in.
fn testDayPath(
    alloc: Allocator,
    l: *ChatLog,
    group: []const u8,
    at_ms: i64,
) ![]u8 {
    return l.tree.partPath(alloc, group, dayOf(at_ms), 1);
}

/// Append bytes to a record file behind the log's back, the way a foreign
/// hand or an older Polter would have left them.
///
/// The tree's open handle is closed first: it carries its own idea of
/// where the end is, and the next `append` would write over anything put
/// there without telling it.
fn testGraft(l: *ChatLog, io: std.Io, path: []const u8, bytes: []const u8) !void {
    l.tree.close();

    const f = try std.Io.Dir.openFileAbsolute(io, path, .{ .mode = .read_write });
    defer f.close(io);

    const end = (try f.stat(io)).size;
    try f.writePositionalAll(io, bytes, end);
}

test "a group name is one path segment and cannot be anything else" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Everything a group name could be that a path must not become.
    const nasty: []const []const u8 = &.{
        "..",
        ".",
        "../../etc/passwd",
        "a/b",
        "/absolute",
        "trailing/",
        "..\\windows",
        "with space",
        "with\nnewline",
        "with\x00nul",
        "",
        ".hidden",
    };

    for (nasty) |name| {
        const seg = try encodeGroup(alloc, name);

        // No separator of any kind, so it cannot be more than one segment.
        try testing.expect(std.mem.indexOfScalar(u8, seg, '/') == null);
        try testing.expect(std.mem.indexOfScalar(u8, seg, '\\') == null);

        // Not the two names that mean somewhere else, and never hidden.
        try testing.expect(!std.mem.eql(u8, seg, "."));
        try testing.expect(!std.mem.eql(u8, seg, ".."));
        try testing.expect(seg.len > 0 and seg[0] != '.');

        // Nothing a filesystem or a person has to guess at.
        for (seg) |c| try testing.expect(c > 0x20 and c < 0x7f);
    }

    // An ordinary name comes through untouched, which is the other half of
    // the requirement: the record is meant to be read by a person.
    const plain = try encodeGroup(alloc, "demo-15r");
    try testing.expectEqualStrings("demo-15r", plain);
}

test "two group names that differ end up in two directories" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // The reason the encoding is percent and not "replace the awkward
    // bytes with an underscore": these two would land in one directory
    // under that rule, and two groups' records would interleave with
    // nothing anywhere saying so.
    const a = try encodeGroup(alloc, "a/b");
    const b = try encodeGroup(alloc, "a_b");
    try testing.expect(!std.mem.eql(u8, a, b));

    // Same for the pair that a "strip the dots" rule would collapse.
    const c = try encodeGroup(alloc, "..");
    const d = try encodeGroup(alloc, ".");
    try testing.expect(!std.mem.eql(u8, c, d));
}

test "a group name that means somewhere else writes here anyway" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();

    const escape = "../../pwned";
    _ = l.append(escape, 1, "worker", 1000, false, "hello", 0);

    // The whole path, and it starts inside the record and stays there.
    const path = try testDayPath(alloc, &l, escape, 1000);
    const inside = try std.fs.path.join(alloc, &.{ dir, "chat" });
    try testing.expect(std.mem.startsWith(u8, path, inside));

    // Not one *component* below the record is `.` or `..`. Asked
    // component by component rather than by searching the whole string
    // for `..`: `../../pwned` encodes to `%2E.%2F..%2Fpwned`, which holds
    // two dots in a row and is nonetheless one perfectly ordinary
    // directory name. What matters is where the path goes, not what it
    // spells.
    var parts = std.mem.splitScalar(u8, path[inside.len..], '/');
    while (parts.next()) |part| {
        try testing.expect(!std.mem.eql(u8, part, "."));
        try testing.expect(!std.mem.eql(u8, part, ".."));
    }

    // And the message really went there rather than somewhere quieter.
    const st = try std.Io.Dir.cwd().statFile(io, path, .{});
    try testing.expect(st.size > 0);

    // Reading it back finds it under the name it was said in, not under
    // the mangled one: the directory is a filing decision, the `group`
    // field is what the message says about itself.
    const page = try l.history(testing.allocator, escape, 0, 10, .{}, .everything);
    defer ChatLog.freePage(testing.allocator, page);
    try testing.expectEqual(@as(usize, 1), page.entries.len);
    try testing.expectEqualStrings("hello", page.entries[0].text);
}

test "a day of its own gets a file of its own, and paging crosses the two" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();

    // Two days apart, so the boundary falls between them whatever the
    // machine's timezone happens to be.
    const day_ms: i64 = 24 * 60 * 60 * 1000;
    const first: i64 = 1_787_900_000_000;
    const second: i64 = first + 2 * day_ms;
    try testing.expect(dayOf(first) != dayOf(second));

    _ = l.append("build", 1, "worker", first, false, "yesterday", 0);
    _ = l.append("build", 1, "worker", second, false, "today one", 0);
    _ = l.append("build", 1, "worker", second, false, "today two", 0);

    // Two files, named for the two days.
    var days = try l.tree.days(alloc, "build");
    defer days.deinit(alloc);
    try testing.expectEqual(@as(usize, 2), days.items.len);
    try testing.expectEqual(dayOf(second), days.items[0].day);
    try testing.expectEqual(dayOf(first), days.items[1].day);

    // And a page walks out of the newer file and into the older one
    // without a seam: oldest first, nothing missing, nothing twice.
    const page = try l.history(testing.allocator, "build", 0, 10, .{}, .everything);
    defer ChatLog.freePage(testing.allocator, page);
    try testing.expectEqual(@as(usize, 3), page.entries.len);
    try testing.expectEqualStrings("yesterday", page.entries[0].text);
    try testing.expectEqualStrings("today one", page.entries[1].text);
    try testing.expectEqualStrings("today two", page.entries[2].text);
    try testing.expect(page.exhausted);

    // Paging by the cursor lands on the same seam from the other side.
    const older = try l.history(testing.allocator, "build", 2, 10, .{}, .everything);
    defer ChatLog.freePage(testing.allocator, older);
    try testing.expectEqual(@as(usize, 1), older.entries.len);
    try testing.expectEqualStrings("yesterday", older.entries[0].text);
    try testing.expect(older.exhausted);
}

test "compacting a group leaves the messages the summary stands for" {
    // The point of the record: the working set in memory is trimmed and
    // compacted on purpose, and none of that is allowed to reach here.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();

    _ = l.append("build", 1, "worker", 1000, false, "one", 0);
    _ = l.append("build", 1, "worker", 1001, false, "two", 0);
    _ = l.append("build", 1, "worker", 1002, false, "three", 0);

    // What `group_compact` writes: a summary standing in for the three
    // above, which memory now holds instead of them.
    _ = l.append("build", 1, "supervisor", 1003, true, "three things happened", 0);

    const page = try l.history(testing.allocator, "build", 0, 10, .{}, .everything);
    defer ChatLog.freePage(testing.allocator, page);

    // All four, in the order they were said. The summary was written
    // after the messages, not over them.
    try testing.expectEqual(@as(usize, 4), page.entries.len);
    try testing.expectEqualStrings("one", page.entries[0].text);
    try testing.expectEqualStrings("two", page.entries[1].text);
    try testing.expectEqualStrings("three", page.entries[2].text);
    try testing.expectEqualStrings("three things happened", page.entries[3].text);
    try testing.expect(!page.entries[2].summary);
    try testing.expect(page.entries[3].summary);
}

test "a record that has fallen behind the stream is filled in on the next start" {
    // The upgrade case, and the recovery case, are the same case: a stream
    // holding messages the record does not.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    {
        var l = try ChatLog.open(testing.allocator, io, dir);
        defer l.deinit();
        testSeed(&l);
    }

    // Everything the previous Polter wrote is in the stream, and the
    // record is not there at all -- which is exactly what an install that
    // predates the record looks like.
    const build_dir = try std.fs.path.join(alloc, &.{ dir, "chat", "build" });
    const research_dir = try std.fs.path.join(alloc, &.{ dir, "chat", "research" });
    try std.Io.Dir.cwd().deleteTree(io, build_dir);
    try std.Io.Dir.cwd().deleteTree(io, research_dir);

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();

    const page = try l.history(testing.allocator, "build", 0, 10, .{}, .everything);
    defer ChatLog.freePage(testing.allocator, page);
    try testing.expectEqual(@as(usize, 3), page.entries.len);
    try testing.expectEqualStrings("one", page.entries[0].text);
    try testing.expectEqualStrings("three", page.entries[2].text);
    try testing.expect(page.exhausted);

    // The other group came across too, and into its own directory.
    const other = try l.history(testing.allocator, "research", 0, 10, .{}, .everything);
    defer ChatLog.freePage(testing.allocator, other);
    try testing.expectEqual(@as(usize, 2), other.entries.len);
    try testing.expectEqualStrings("x", other.entries[0].text);
}

test "filling in twice does not write anything twice" {
    // The reason `backfill` measures rather than remembers: it runs on
    // every start, so running it against a record that is already up to
    // date has to be free of consequence.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    {
        var l = try ChatLog.open(testing.allocator, io, dir);
        defer l.deinit();
        testSeed(&l);
    }

    // Three more opens, each of which runs the fill-in against a record
    // that has nothing missing.
    for (0..3) |_| {
        var l = try ChatLog.open(testing.allocator, io, dir);
        defer l.deinit();

        const page = try l.history(testing.allocator, "build", 0, 20, .{}, .everything);
        defer ChatLog.freePage(testing.allocator, page);
        try testing.expectEqual(@as(usize, 3), page.entries.len);
    }
}

test "a day past the cap carries on in a part beside it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();

    const big = try alloc.alloc(u8, 60 * 1024);
    @memset(big, 'x');

    _ = l.append("build", 1, "worker", 1000, false, "first", 0);

    // Past the day's cap, all inside one day.
    var written: u64 = 0;
    while (written < day_bytes + 64 * 1024) : (written += big.len) {
        _ = l.append("build", 1, "worker", 1000, false, big, 0);
    }

    _ = l.append("build", 1, "worker", 1000, false, "last", 0);

    // The day did not end and nothing was moved aside: it carried on in
    // the part beside it.
    var days = try l.tree.days(alloc, "build");
    defer days.deinit(alloc);
    try testing.expectEqual(@as(usize, 2), days.items.len);
    try testing.expectEqual(dayOf(1000), days.items[0].day);
    try testing.expectEqual(@as(u32, 2), days.items[0].part);
    try testing.expectEqual(@as(u32, 1), days.items[1].part);

    // The newest part is read first, so the last thing said comes back
    // even though it is not in the file the day is named for.
    const page = try l.history(testing.allocator, "build", 0, 1, .{}, .everything);
    defer ChatLog.freePage(testing.allocator, page);
    try testing.expectEqual(@as(usize, 1), page.entries.len);
    try testing.expectEqualStrings("last", page.entries[0].text);

    // Paging back past the part boundary comes back empty and says there
    // is more, which is the honest answer rather than a loss: the first
    // part is four times one page's scanning budget, so reaching its
    // front takes several calls.
    const oldest = try l.history(testing.allocator, "build", 2, 1, .{}, .everything);
    defer ChatLog.freePage(testing.allocator, oldest);
    try testing.expectEqual(@as(usize, 0), oldest.entries.len);
    try testing.expect(!oldest.exhausted);

    // And the first thing said is still at the front of the first part.
    // Read off the file rather than through `history` for the reason
    // above -- what is being asserted here is that nothing was dropped to
    // make room, and the file is where that is visible.
    const first_path = try l.tree.partPath(alloc, "build", dayOf(1000), 1);
    const f = try std.Io.Dir.openFileAbsolute(io, first_path, .{});
    defer f.close(io);

    var head_buf: [512]u8 = undefined;
    const n = try f.readPositionalAll(io, &head_buf, 0);
    try testing.expect(std.mem.indexOf(u8, head_buf[0..n], "\"first\"") != null);
}

test "the record is not disturbed by the stream rotating" {
    // The two shapes are bounded differently on purpose: the stream keeps
    // two generations, the record keeps everything. A rotation must not
    // take anything out of the record's reach.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    const path = try std.fs.path.join(alloc, &.{ dir, "chat", "chat.jsonl" });
    const rotated = try std.fmt.allocPrint(alloc, "{s}.1", .{path});

    {
        var l = try ChatLog.open(testing.allocator, io, dir);
        defer l.deinit();
        testSeed(&l);
    }
    try std.Io.Dir.renameAbsolute(path, rotated, io);

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();

    // The stream's current generation is empty, and the record does not
    // care: it was never reading the stream.
    try testing.expectEqual(@as(u64, 0), l.written);

    const page = try l.history(testing.allocator, "build", 0, 10, .{}, .everything);
    defer ChatLog.freePage(testing.allocator, page);
    try testing.expectEqual(@as(usize, 3), page.entries.len);
    try testing.expectEqualStrings("one", page.entries[0].text);
    try testing.expectEqualStrings("three", page.entries[2].text);
    try testing.expect(page.exhausted);
}

/// Whether `<dir>/chat/<group>` is there.
fn groupDirIn(io: std.Io, alloc: Allocator, dir: []const u8, group: []const u8) bool {
    const path = std.fs.path.join(alloc, &.{ dir, "chat", group }) catch return false;
    defer alloc.free(path);
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

/// Whether `GroupLog.restore` -- the start's own list of groups -- names it.
fn listedAtStart(io: std.Io, dir: []const u8, group: []const u8) !bool {
    const GroupLog = @import("GroupLog.zig");
    var gl = try GroupLog.open(testing.allocator, io, dir);
    defer gl.deinit();
    const shells = try gl.restore(testing.allocator);
    defer GroupLog.free(testing.allocator, shells);
    for (shells) |s| if (std.mem.eql(u8, s.name, group)) return true;
    return false;
}

test "a group deleted from the control room is not written back at the next start (task 1665)" {
    // What the test instance showed: the deleted group held the highest
    // seq, its directory went, and the next start filled the record in from
    // the stream above the new, lower head -- the group's directory back,
    // and the group back in the list.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    {
        var l = try ChatLog.open(testing.allocator, io, dir);
        defer l.deinit();
        _ = l.append("keep", 7, "worker", 1000, false, "one", 0);
        _ = l.append("doomed", 0, "you", 1001, false, "group renamed: t-none -> doomed.", 0);
        _ = l.append("doomed", 7, "worker", 1002, false, "three", 0);
    }
    try testing.expect(try listedAtStart(io, dir, "doomed"));

    const group_stores = @import("group_stores.zig");
    try group_stores.deleteGroupDirs(alloc, io, dir, "doomed");
    try testing.expect(!groupDirIn(io, alloc, dir, "doomed"));

    // The restart.
    {
        var l = try ChatLog.open(testing.allocator, io, dir);
        defer l.deinit();
    }
    const back = groupDirIn(io, alloc, dir, "doomed");
    try testing.expect(!back);
    const listed = try listedAtStart(io, dir, "doomed");
    try testing.expect(!listed);
    try testing.expect(groupDirIn(io, alloc, dir, "keep"));
}

test "a group made again under a deleted name starts from nothing, and is still filled in (task 1665)" {
    // The reason the held floor is a number and not a list of names: the
    // same name made again is a new group, and its own lines are above it.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    {
        var l = try ChatLog.open(testing.allocator, io, dir);
        defer l.deinit();
        _ = l.append("doomed", 7, "worker", 1000, false, "old one", 0);
        _ = l.append("doomed", 7, "worker", 1001, false, "old two", 0);
    }
    const group_stores = @import("group_stores.zig");
    try group_stores.deleteGroupDirs(alloc, io, dir, "doomed");

    var new_seq: u64 = 0;
    {
        var l = try ChatLog.open(testing.allocator, io, dir);
        defer l.deinit();
        new_seq = l.append("doomed", 9, "worker", 2000, false, "new", 0);
    }
    try testing.expectEqual(@as(u64, 3), new_seq);

    // The record of the new group loses its file, as a crash between the
    // two writes would leave it; the stream still has the line. **The
    // file, not the directory**: a group that exists has its directory from
    // the moment it is made (`GroupLog.note`), and since task 1763 a group
    // with no directory is not filled in at all -- that is a group taken
    // away, not a record left short.
    const group_dir = try std.fs.path.join(alloc, &.{ dir, "chat", "doomed" });
    {
        var d = try std.Io.Dir.cwd().openDir(io, group_dir, .{ .iterate = true });
        defer d.close(io);
        var names: std.ArrayListUnmanaged([]const u8) = .empty;
        var it = d.iterate();
        while (try it.next(io)) |e| try names.append(alloc, try alloc.dupe(u8, e.name));
        for (names.items) |n| try d.deleteFile(io, n);
    }

    {
        var l = try ChatLog.open(testing.allocator, io, dir);
        defer l.deinit();
        const page = try l.history(alloc, "doomed", 0, 10, .{}, .everything);
        try testing.expectEqual(@as(usize, 1), page.entries.len);
        try testing.expectEqualStrings("new", page.entries[0].text);
    }
}

test "a group whose directory was removed outside Polter is not written back (task 1763)" {
    // What a test machine showed: a clean-up script removed two groups'
    // directories by hand. Nothing held the floor -- only Polter's own
    // deletes do -- the two held the highest numbers, and the next start
    // wrote both back from the stream, listed, with members inferred.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    {
        var l = try ChatLog.open(testing.allocator, io, dir);
        defer l.deinit();
        _ = l.append("anchor", 7, "worker", 1000, false, "one", 0);
        _ = l.append("kept", 7, "worker", 1001, false, "two", 0);
        _ = l.append("gone", 7, "worker", 1002, false, "three", 0);
    }

    // `gone` is taken away by hand: no floor is held.
    const gone_dir = try std.fs.path.join(alloc, &.{ dir, "chat", "gone" });
    try std.Io.Dir.cwd().deleteTree(io, gone_dir);
    // `kept` loses its file but keeps its directory, which is what a crash
    // between the stream and the record leaves.
    const kept_dir = try std.fs.path.join(alloc, &.{ dir, "chat", "kept" });
    {
        var d = try std.Io.Dir.cwd().openDir(io, kept_dir, .{ .iterate = true });
        defer d.close(io);
        var names: std.ArrayListUnmanaged([]const u8) = .empty;
        var it = d.iterate();
        while (try it.next(io)) |e| try names.append(alloc, try alloc.dupe(u8, e.name));
        for (names.items) |n| try d.deleteFile(io, n);
    }

    // The restart.
    {
        var l = try ChatLog.open(testing.allocator, io, dir);
        defer l.deinit();
        const page = try l.history(alloc, "kept", 0, 10, .{}, .everything);
        try testing.expectEqual(@as(usize, 1), page.entries.len);
        try testing.expectEqualStrings("two", page.entries[0].text);
    }
    const back = groupDirIn(io, alloc, dir, "gone");
    try testing.expect(!back);
    const listed = try listedAtStart(io, dir, "gone");
    try testing.expect(!listed);
}

test "groups that were made and never spoken in do not make the record look new (task 1763)" {
    // Their directories hold only `group.json`, so the record measures
    // nothing -- which must not be read as an install from before the
    // record, or a removed group comes back through that door instead.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    {
        var l = try ChatLog.open(testing.allocator, io, dir);
        defer l.deinit();
        _ = l.append("gone", 7, "worker", 1000, false, "said", 0);
    }
    const gone_dir = try std.fs.path.join(alloc, &.{ dir, "chat", "gone" });
    try std.Io.Dir.cwd().deleteTree(io, gone_dir);
    const quiet = try std.fs.path.join(alloc, &.{ dir, "chat", "quiet" });
    try std.Io.Dir.cwd().createDirPath(io, quiet);
    const meta = try std.fs.path.join(alloc, &.{ quiet, "group.json" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = meta, .data = "{\"brief\":\"\"}" });

    {
        var l = try ChatLog.open(testing.allocator, io, dir);
        defer l.deinit();
    }
    const back = groupDirIn(io, alloc, dir, "gone");
    try testing.expect(!back);
}

test "a record from before there was one is still filled in whole (task 1763)" {
    // The case `backfill` was first written for, kept by the one exception
    // in it: nothing in the record and nothing held means the history is
    // all in the stream, and every group's directory is made from it.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    {
        var l = try ChatLog.open(testing.allocator, io, dir);
        defer l.deinit();
        _ = l.append("old-a", 7, "worker", 1000, false, "one", 0);
        _ = l.append("old-b", 7, "worker", 1001, false, "two", 0);
    }
    for ([_][]const u8{ "old-a", "old-b" }) |g| {
        const p = try std.fs.path.join(alloc, &.{ dir, "chat", g });
        try std.Io.Dir.cwd().deleteTree(io, p);
    }

    {
        var l = try ChatLog.open(testing.allocator, io, dir);
        defer l.deinit();
    }
    try testing.expect(groupDirIn(io, alloc, dir, "old-a"));
    try testing.expect(groupDirIn(io, alloc, dir, "old-b"));
}

test "a group still running whose directory is removed under it: the next line makes it again (task 1763)" {
    // Locked as it is, not changed. The record is written as each message
    // is, so a directory removed from under a group still in memory is made
    // again by that group's next line, holding that line only. What was said
    // before it is not put back, then or at the next start: its number is
    // below the record's head, which is the new line's.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    {
        var l = try ChatLog.open(testing.allocator, io, dir);
        defer l.deinit();
        _ = l.append("live", 7, "worker", 1000, false, "before", 0);

        const live_dir = try std.fs.path.join(alloc, &.{ dir, "chat", "live" });
        l.closeHandles();
        try std.Io.Dir.cwd().deleteTree(io, live_dir);
        l.reopenHandles();
        try testing.expect(!groupDirIn(io, alloc, dir, "live"));

        _ = l.append("live", 7, "worker", 1001, false, "after", 0);
        try testing.expect(groupDirIn(io, alloc, dir, "live"));
        const page = try l.history(alloc, "live", 0, 10, .{}, .everything);
        try testing.expectEqual(@as(usize, 1), page.entries.len);
        try testing.expectEqualStrings("after", page.entries[0].text);
    }

    // The restart.
    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();
    const page = try l.history(alloc, "live", 0, 10, .{}, .everything);
    try testing.expectEqual(@as(usize, 1), page.entries.len);
    try testing.expectEqualStrings("after", page.entries[0].text);
}

test "the held floor never goes down, and a broken one counts as none (task 1665)" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    const chat = try std.fs.path.join(alloc, &.{ dir, "chat" });

    {
        var l = try ChatLog.open(testing.allocator, io, dir);
        defer l.deinit();
        _ = l.append("a", 7, "worker", 1000, false, "one", 0);
        _ = l.append("a", 7, "worker", 1001, false, "two", 0);
    }
    try holdFloor(alloc, io, dir);
    try testing.expectEqual(@as(u64, 2), readFloor(alloc, io, chat));

    // Lower than what is held: the held one stays.
    const a_dir = try std.fs.path.join(alloc, &.{ chat, "a" });
    try std.Io.Dir.cwd().deleteTree(io, a_dir);
    try holdFloor(alloc, io, dir);
    try testing.expectEqual(@as(u64, 2), readFloor(alloc, io, chat));

    const path = try std.fs.path.join(alloc, &.{ chat, floor_name });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "not a number" });
    try testing.expectEqual(@as(u64, 0), readFloor(alloc, io, chat));
}

// -- channels (squads S2) ---------------------------------------------------

test "channel: group_history 同样过滤" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();

    _ = l.append("build", 1, "boss", 1000, false, "public one", 0);
    _ = l.append("build", 2, "a", 1001, false, "seven only", 7);
    _ = l.append("build", 3, "c", 1002, false, "eight only", 8);

    // A member of task 7 reads the public channel and 7, not 8.
    const seven: Chat.Scope = .{ .only = &.{.{ .task = 7 }} };
    const mine = try l.history(testing.allocator, "build", 0, 10, .{}, seven);
    defer ChatLog.freePage(testing.allocator, mine);
    try testing.expectEqual(@as(usize, 2), mine.entries.len);
    try testing.expectEqualStrings("public one", mine.entries[0].text);
    try testing.expectEqualStrings("seven only", mine.entries[1].text);
    try testing.expectEqual(@as(u64, 7), mine.entries[1].channel);

    // Negative control: `.everything` finds all three, so the log really
    // holds the channel messages the filter kept out.
    const all = try l.history(testing.allocator, "build", 0, 10, .{}, .everything);
    defer ChatLog.freePage(testing.allocator, all);
    try testing.expectEqual(@as(usize, 3), all.entries.len);
    try testing.expectEqual(@as(u64, 8), all.entries[2].channel);

    // A search for words only task 8 said finds nothing for task 7's reader.
    const found = try l.history(testing.allocator, "build", 0, 10, .{ .match = "eight" }, seven);
    defer ChatLog.freePage(testing.allocator, found);
    try testing.expectEqual(@as(usize, 0), found.entries.len);
    const control = try l.history(testing.allocator, "build", 0, 10, .{ .match = "eight" }, .everything);
    defer ChatLog.freePage(testing.allocator, control);
    try testing.expectEqual(@as(usize, 1), control.entries.len);

    // A reader who left task 7 at 1000 reads nothing of it said after.
    const left: Chat.Scope = .{ .only = &.{.{ .task = 7, .until_ms = 1000 }} };
    const gone = try l.history(testing.allocator, "build", 0, 10, .{}, left);
    defer ChatLog.freePage(testing.allocator, gone);
    try testing.expectEqual(@as(usize, 1), gone.entries.len);
}

test "3499: the channel filter reads one task's channel, paged, under the reader's scope" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();

    _ = l.append("build", 1, "boss", 1000, false, "public one", 0);
    _ = l.append("build", 2, "a", 1001, false, "seven first", 7);
    _ = l.append("build", 3, "c", 1002, false, "eight only", 8);
    _ = l.append("build", 4, "a", 1003, false, "seven second", 7);

    const seven: Chat.Scope = .{ .only = &.{.{ .task = 7 }} };

    // **The task's own channel only**, and under the reader's scope.
    const mine = try l.history(testing.allocator, "build", 0, 10, .{ .channel = 7 }, seven);
    defer ChatLog.freePage(testing.allocator, mine);
    try testing.expectEqual(@as(usize, 2), mine.entries.len);
    try testing.expectEqualStrings("seven first", mine.entries[0].text);
    try testing.expectEqualStrings("seven second", mine.entries[1].text);

    // The public channel is a different question, not a wider one.
    const public_only = try l.history(testing.allocator, "build", 0, 10, .{ .channel = 0 }, seven);
    defer ChatLog.freePage(testing.allocator, public_only);
    try testing.expectEqual(@as(usize, 1), public_only.entries.len);
    try testing.expectEqualStrings("public one", public_only.entries[0].text);

    // A reader with no seat in task 7 cannot ask its channel into view.
    const none = try l.history(testing.allocator, "build", 0, 10, .{ .channel = 7 }, .public);
    defer ChatLog.freePage(testing.allocator, none);
    try testing.expectEqual(@as(usize, 0), none.entries.len);

    // Negative control: the lines are there, so the filter is what kept
    // them out.
    const all = try l.history(testing.allocator, "build", 0, 10, .{ .channel = 7 }, .everything);
    defer ChatLog.freePage(testing.allocator, all);
    try testing.expectEqual(@as(usize, 2), all.entries.len);

    // Paged by the log `seq`: what is older than the second one.
    const older = try l.history(testing.allocator, "build", mine.entries[1].seq, 10, .{ .channel = 7 }, seven);
    defer ChatLog.freePage(testing.allocator, older);
    try testing.expectEqual(@as(usize, 1), older.entries.len);
    try testing.expectEqualStrings("seven first", older.entries[0].text);
}

test "ChatLog: 旧记录（无 channel）读出来都是公共；新记录被忽略未知键的读取器读过不崩" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // A line an older Polter wrote: no `channel`. It is the public channel,
    // so even the reader with no task sees it.
    const old = parseLine(alloc, "{\"seq\":4,\"at_ms\":5,\"group\":\"build\",\"from\":\"0x1\",\"author\":\"w\",\"text\":\"old\"}").?;
    try testing.expectEqual(@as(u64, 0), old.channel);
    try testing.expect(Chat.Scope.public.sees(old.channel, 5));

    // A line with one, read by a reader that has never heard of it -- what
    // a downgraded Polter is. It parses, and the message simply reads as
    // public there (the one thing a downgrade cannot keep).
    const Older = struct { seq: u64 = 0, text: []const u8 = "" };
    const new_line = "{\"seq\":5,\"at_ms\":6,\"group\":\"build\",\"from\":\"0x1\",\"author\":\"w\",\"channel\":7,\"text\":\"new\"}";
    const back = try std.json.parseFromSliceLeaky(Older, alloc, new_line, .{ .ignore_unknown_fields = true });
    try testing.expectEqual(@as(u64, 5), back.seq);
    try testing.expectEqualStrings("new", back.text);
    const ours = parseLine(alloc, new_line).?;
    try testing.expectEqual(@as(u64, 7), ours.channel);
    try testing.expect(!Chat.Scope.public.sees(ours.channel, 6));

    // And the writer leaves the key out for a public message.
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();
    _ = l.append("build", 1, "w", 1000, false, "public", 0);
    _ = l.append("build", 1, "w", 1001, false, "squad", 9);
    var buf: [1024]u8 = undefined;
    const n = try l.file.readPositionalAll(io, &buf, 0);
    const text = buf[0..n];
    const first_end = std.mem.indexOfScalar(u8, text, '\n').?;
    try testing.expect(std.mem.indexOf(u8, text[0..first_end], "\"channel\"") == null);
    try testing.expect(std.mem.indexOf(u8, text[first_end..], "\"channel\":9") != null);
}

test "channel: group_history 压缩后，不带历史的成员读不到摘要，入群后的公共帖仍在；带历史的成员两样都读得到" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();
    var chat: Chat = .init(testing.allocator, .{});
    defer chat.deinit();

    const boss: Bus.Id = 0x1111;
    const old_hand: Bus.Id = 0x2222;
    const newcomer: Bus.Id = 0x3333;
    try chat.create("g", boss);
    try chat.add("g", old_hand, .all, .{});

    // What the host does for each post: the group's own log, then the record.
    const before = try chat.post("g", boss, "before the join", 1000);
    chat.setLogSeq("g", before.seq, l.append("g", boss, "boss", 1000, false, "before the join", 0));
    try chat.add("g", newcomer, .none, .{});
    const after = try chat.post("g", boss, "after the join", 1001);
    chat.setLogSeq("g", after.seq, l.append("g", boss, "boss", 1001, false, "after the join", 0));

    // The supervisor compacts both; the summary is written beside them.
    const done = try chat.compact("g", after.seq, 0, "SUMMARY", boss, 1002);
    try testing.expect(done.covers_log != 0);
    chat.setLogSeq("g", done.seq, l.appendCovering("g", boss, "boss", 1002, true, "SUMMARY", 0, done.covers_log));

    const page = try l.history(testing.allocator, "g", 0, 10, .{}, .everything);
    defer ChatLog.freePage(testing.allocator, page);
    try testing.expectEqual(@as(usize, 3), page.entries.len);
    try testing.expectEqual(done.covers_log, page.entries[2].covers_from_log);

    // The newcomer was kept out of "before the join", which the summary recaps.
    const fl = try chat.floorOf("g", newcomer);
    try testing.expect(fl.barred);
    var seen: [3][]const u8 = undefined;
    var n: usize = 0;
    for (page.entries) |e| {
        if (hiddenFrom(e, fl.log_seq, fl.barred)) continue;
        seen[n] = e.text;
        n += 1;
    }
    try testing.expectEqual(@as(usize, 1), n);
    try testing.expectEqualStrings("after the join", seen[0]);

    // Negative control: a member who was given the history sees all three.
    const ol = try chat.floorOf("g", old_hand);
    n = 0;
    for (page.entries) |e| {
        if (!hiddenFrom(e, ol.log_seq, ol.barred)) n += 1;
    }
    try testing.expectEqual(@as(usize, 3), n);

    // A summary line from before this field existed does not say where it
    // starts: kept from a barred member, as the bar cannot be proved.
    const legacy: Entry = .{ .seq = fl.log_seq + 5, .at_ms = 0, .group = "g", .from = boss, .author = "", .summary = true, .text = "", .channel = 0, .covers_from_log = 0, .pos = null };
    try testing.expect(hiddenFrom(legacy, fl.log_seq, true));
    try testing.expect(!hiddenFrom(legacy, 0, false));
}

test "2669: names and titles go to disk and come back whole" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    {
        var l = try ChatLog.open(testing.allocator, io, dir);
        defer l.deinit();

        _ = l.appendAbout("build", 0xdeadbeef, "worker-core", 1000, false, "look", 0, .{
            .mentions = &.{
                .{ .id = 0x2222, .title = "✳ retry.py" },
                .{ .id = 0x3333, .title = "✳ tests" },
            },
            .role = "reviewer",
        });
        // Nothing named and no role, which is not the same as an old line:
        // the two keys are there, saying so.
        _ = l.appendAbout("build", 0xdeadbeef, "worker-core", 1001, false, "plain", 0, .none);
    }

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();

    const page = try l.history(testing.allocator, "build", 0, 10, .{}, .everything);
    defer ChatLog.freePage(testing.allocator, page);

    try testing.expectEqual(@as(usize, 2), page.entries.len);

    const named = page.entries[0].mentions orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 2), named.len);
    try testing.expectEqual(@as(Bus.Id, 0x2222), named[0].id);
    try testing.expectEqualStrings("✳ retry.py", named[0].title);
    try testing.expectEqual(@as(Bus.Id, 0x3333), named[1].id);
    try testing.expectEqualStrings("✳ tests", named[1].title);
    try testing.expectEqualStrings("reviewer", page.entries[0].role.?);

    // Recorded and empty: a message that named nobody, written by a
    // terminal wearing no role.
    const none = page.entries[1].mentions orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 0), none.len);
    try testing.expectEqualStrings("", page.entries[1].role.?);
}

test "2669: a line from before any of this reads back as not recorded, not as named nobody" {
    // **The negative control, and the point of the two optional fields.**
    // The line below is byte-for-byte what this program wrote until today:
    // no `mentions` key and no `role` key. It must come back null, because
    // an empty list would say the message deliberately addressed nobody --
    // which is a claim about a message from last week that nobody can make.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    // Written by hand rather than through `append`, so that the thing under
    // test is the reader and not the writer's agreement with itself.
    const legacy =
        \\{"seq":1,"at_ms":1000,"group":"build","from":"0x000000000000dead","author":"w","text":"old"}
        \\
    ;
    const path = try std.fs.path.join(alloc, &.{ dir, "chat", "build", "1970-01-01.jsonl" });
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
    {
        const f = try std.Io.Dir.createFileAbsolute(io, path, .{});
        defer f.close(io);
        try f.writePositionalAll(io, legacy, 0);
    }

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();

    const page = try l.history(testing.allocator, "build", 0, 10, .{}, .everything);
    defer ChatLog.freePage(testing.allocator, page);

    try testing.expectEqual(@as(usize, 1), page.entries.len);
    try testing.expectEqualStrings("old", page.entries[0].text);
    try testing.expect(page.entries[0].mentions == null);
    try testing.expect(page.entries[0].role == null);
}

/// One record exactly as the native history reply writes it, through
/// whatever writer it is given.
///
/// **The measurement under test is this same write.** That is what "the
/// budget counts the wire bytes" means: `std.json.Stringify` does the
/// escaping, `author`/`mentions`/`role` are in the count, and `from` goes
/// out in the `0x…` form the reply uses rather than as a number.
fn testWriteRecord(s: *std.json.Stringify, e: *const Entry) std.Io.Writer.Error!void {
    try s.beginObject();
    try s.objectField("seq");
    try s.write(@as(u64, 0));
    try s.objectField("log_seq");
    try s.write(e.seq);
    try s.objectField("from");
    try s.print("\"0x{x:0>16}\"", .{e.from});
    try s.objectField("from_self");
    try s.write(e.from == Chat.user_id);
    try s.objectField("author");
    try s.write(e.author);
    try s.objectField("at_ms");
    try s.write(e.at_ms);
    try s.objectField("summary");
    try s.write(e.summary);
    try s.objectField("channel");
    try s.write(e.channel);
    try s.objectField("text");
    try s.write(e.text);
    try s.objectField("mentions");
    if (e.mentions) |ms| {
        try s.beginArray();
        for (ms) |m| {
            try s.beginObject();
            try s.objectField("id");
            try s.print("\"0x{x:0>16}\"", .{m.id});
            try s.objectField("title");
            try s.write(m.title);
            try s.endObject();
        }
        try s.endArray();
    } else try s.write(null);
    try s.objectField("role");
    try s.write(e.role);
    try s.endObject();
}

fn testMeasureRecord(context: ?*const anyopaque, e: *const Entry) usize {
    _ = context;
    var counter: std.Io.Writer.Discarding = .init(&.{});
    var s: std.json.Stringify = .{ .writer = &counter.writer };
    testWriteRecord(&s, e) catch unreachable;
    return std.math.cast(usize, counter.fullCount()) orelse std.math.maxInt(usize);
}

/// A measurement that is over the whole ceiling, whatever the record.
fn testMeasureOverflow(_: ?*const anyopaque, _: *const Entry) usize {
    return std.math.maxInt(usize);
}

test "output budget: the measure is the reply's own escaped JSON, metadata included" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();

    _ = l.append("build", 1, "worker", 1000, false, "plain", 0);
    // Quotes, a backslash, a newline and CJK: the things `Stringify`
    // rewrites, so a measurement that counted `text.len` would be short.
    const awkward = "a\"b\\c\nd 汉字";
    _ = l.appendAbout("build", 1, "worker", 1001, false, awkward, 0, .{
        .mentions = &.{
            .{ .id = 0x2222, .title = "✳ retry.py" },
            .{ .id = 0x3333, .title = "✳ tests" },
        },
        .role = "reviewer",
    });

    const page = try l.historyScanWithBudget(alloc, "build", 0, 10, .{}, .everything, null, null);
    defer ChatLog.freeScanPage(alloc, page);
    try testing.expectEqual(@as(usize, 2), page.entries.len);

    var saw_escaped = false;
    for (page.entries) |e| {
        const measured = testMeasureRecord(null, &e);

        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var s: std.json.Stringify = .{ .writer = &out.writer };
        try testWriteRecord(&s, &e);
        const json = out.written();

        // The counting sink saw exactly the bytes the reply would carry.
        try testing.expectEqual(json.len, measured);

        if (std.mem.eql(u8, e.text, awkward)) {
            saw_escaped = true;
            // Escaped, not raw: these sequences exist only if the count
            // went through the JSON writer.
            try testing.expect(std.mem.indexOf(u8, json, "\\\"") != null);
            try testing.expect(std.mem.indexOf(u8, json, "\\\\") != null);
            try testing.expect(std.mem.indexOf(u8, json, "\\n") != null);
            try testing.expect(measured > e.text.len + e.author.len);

            // Every mention and the role are in the record's bytes, and
            // out of it when they are not written.
            var bare = e;
            bare.mentions = null;
            bare.role = null;
            try testing.expect(measured > testMeasureRecord(null, &bare));
        }
    }
    try testing.expect(saw_escaped);

    // The old entry points still answer the same way, byte for byte: the
    // no-budget path is what they call now.
    {
        const by_scan = try l.historyScan(alloc, "build", 0, 10, .{}, .everything, null);
        defer ChatLog.freeScanPage(alloc, by_scan);
        const by_budget = try l.historyScanWithBudget(alloc, "build", 0, 10, .{}, .everything, null, null);
        defer ChatLog.freeScanPage(alloc, by_budget);
        try testing.expectEqual(by_scan.entries.len, by_budget.entries.len);
        try testing.expectEqual(by_scan.stop, by_budget.stop);
        for (by_scan.entries, by_budget.entries) |a, b| {
            try testing.expectEqual(a.seq, b.seq);
            try testing.expectEqualStrings(a.text, b.text);
        }
        try testing.expectEqual(ScanStop.at_end, by_scan.stop);
    }
}

test "output budget: the exact boundary fits, one byte less does not, and the next page loses nothing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();

    // Four records, deliberately different sizes. Oldest first on disk.
    const texts = [_][]const u8{ "m1", "m2 is a little longer", "m3", "m4 is the newest and longest of them all" };
    for (texts, 0..) |text, i| {
        _ = l.append("build", 1, "worker", 1000 + @as(i64, @intCast(i)), false, text, 0);
    }

    // What the reply would write: the two newest, and the separator
    // between them. This is the boundary to the byte.
    const whole = try l.historyScanWithBudget(alloc, "build", 0, 10, .{}, .everything, null, null);
    defer ChatLog.freeScanPage(alloc, whole);
    try testing.expectEqual(@as(usize, 4), whole.entries.len);
    const c3 = testMeasureRecord(null, &whole.entries[2]);
    const c4 = testMeasureRecord(null, &whole.entries[3]);
    const two = c4 + 1 + c3;

    const budget: OutputBudget = .{
        .bytes = two,
        .shell = 0,
        .measure = testMeasureRecord,
        .context = null,
    };
    const first = try l.historyScanWithBudget(alloc, "build", 0, 10, .{}, .everything, null, budget);
    defer ChatLog.freeScanPage(alloc, first);
    // The two newest, oldest first, exactly filling the ceiling.
    try testing.expectEqual(@as(usize, 2), first.entries.len);
    try testing.expectEqualStrings(texts[2], first.entries[0].text);
    try testing.expectEqualStrings(texts[3], first.entries[1].text);
    try testing.expectEqual(ScanStop.full, first.stop);
    const cursor = first.next orelse return error.TestUnexpectedResult;

    // The second page continues below it, with no overlap and nothing
    // missing.
    const second = try l.historyScanWithBudget(alloc, "build", 0, 10, .{}, .everything, cursor, budget);
    defer ChatLog.freeScanPage(alloc, second);
    try testing.expectEqual(@as(usize, 2), second.entries.len);
    try testing.expectEqualStrings(texts[0], second.entries[0].text);
    try testing.expectEqualStrings(texts[1], second.entries[1].text);
    try testing.expectEqual(ScanStop.at_end, second.stop);

    // One byte under the boundary: the second-newest record no longer
    // fits, so the page holds only the newest and the cursor names the
    // one that did not fit. It is not skipped.
    const tight = try l.historyScanWithBudget(alloc, "build", 0, 10, .{}, .everything, null, .{
        .bytes = two - 1,
        .shell = 0,
        .measure = testMeasureRecord,
        .context = null,
    });
    defer ChatLog.freeScanPage(alloc, tight);
    try testing.expectEqual(@as(usize, 1), tight.entries.len);
    try testing.expectEqualStrings(texts[3], tight.entries[0].text);
    try testing.expectEqual(ScanStop.full, tight.stop);
    const tight_cursor = tight.next orelse return error.TestUnexpectedResult;

    // The next page starts at the record that did not fit and runs down
    // through the older ones -- oldest first, the order every page comes
    // back in. m3 is that record, so it is the last entry here, not the
    // first.
    const rest = try l.historyScanWithBudget(alloc, "build", 0, 10, .{}, .everything, tight_cursor, budget);
    defer ChatLog.freeScanPage(alloc, rest);
    try testing.expectEqual(@as(usize, 2), rest.entries.len);
    try testing.expectEqualStrings(texts[1], rest.entries[0].text);
    try testing.expectEqualStrings(texts[2], rest.entries[1].text);
}

test "output budget: the first record too large says why, keeps its place, and does not loop" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();

    _ = l.append("build", 1, "worker", 1000, false, "older", 0);
    const huge = "H" ** (4 * 1024);
    _ = l.append("build", 1, "worker", 1001, false, huge, 0);

    const whole = try l.historyScanWithBudget(alloc, "build", 0, 10, .{}, .everything, null, null);
    defer ChatLog.freeScanPage(alloc, whole);
    const need = testMeasureRecord(null, &whole.entries[1]);

    // One byte short of the largest record: nothing can be handed back,
    // and that is said as `too_large` rather than as an empty page.
    const too_small: OutputBudget = .{
        .bytes = need - 1,
        .shell = 0,
        .measure = testMeasureRecord,
        .context = null,
    };
    const stopped = try l.historyScanWithBudget(alloc, "build", 0, 10, .{}, .everything, null, too_small);
    defer ChatLog.freeScanPage(alloc, stopped);
    try testing.expectEqual(@as(usize, 0), stopped.entries.len);
    try testing.expectEqual(ScanStop.too_large, stopped.stop);
    try testing.expect(!stopped.exhausted());
    const place = stopped.next orelse return error.TestUnexpectedResult;

    // The same budget from the same place stops in the same place: the
    // caller can say which record is too big instead of retrying into a
    // loop or drawing an empty group.
    const again = try l.historyScanWithBudget(alloc, "build", 0, 10, .{}, .everything, place, too_small);
    defer ChatLog.freeScanPage(alloc, again);
    try testing.expectEqual(ScanStop.too_large, again.stop);
    try testing.expectEqual(@as(usize, 0), again.entries.len);

    // A budget that can hold it reads the same record: the cursor was
    // kept before it, not moved past it.
    const roomy: OutputBudget = .{
        .bytes = need,
        .shell = 0,
        .measure = testMeasureRecord,
        .context = null,
    };
    const found = try l.historyScanWithBudget(alloc, "build", 0, 10, .{}, .everything, place, roomy);
    defer ChatLog.freeScanPage(alloc, found);
    try testing.expectEqual(@as(usize, 1), found.entries.len);
    try testing.expectEqualStrings(huge, found.entries[0].text);

    // Zero bytes for records, and a measurement that overflows `usize`,
    // are both "no record fits" -- never a wrapped small number that
    // slips one in.
    for ([_]OutputBudget{
        .{ .bytes = 0, .shell = 0, .measure = testMeasureRecord, .context = null },
        .{ .bytes = 0, .shell = 0, .measure = testMeasureOverflow, .context = null },
        // The shell alone eats the ceiling.
        .{ .bytes = 8, .shell = 8, .measure = testMeasureRecord, .context = null },
    }) |none| {
        const page = try l.historyScanWithBudget(alloc, "build", 0, 10, .{}, .everything, null, none);
        defer ChatLog.freeScanPage(alloc, page);
        try testing.expectEqual(@as(usize, 0), page.entries.len);
        try testing.expectEqual(ScanStop.too_large, page.stop);
        try testing.expect(page.next != null);
    }
}

test "output budget: maxInt, an over-large shell and a zero-space page are told apart" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir = try testDir(alloc, io);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var l = try ChatLog.open(testing.allocator, io, dir);
    defer l.deinit();

    _ = l.append("build", 1, "worker", 1000, false, "one", 0);

    // A ceiling of `maxInt` must not turn the measurement's own "nowhere"
    // into an acceptance: `maxInt` is a sentinel, not a byte count.
    {
        const page = try l.historyScanWithBudget(alloc, "build", 0, 10, .{}, .everything, null, .{
            .bytes = std.math.maxInt(usize),
            .shell = 0,
            .measure = testMeasureOverflow,
            .context = null,
        });
        defer ChatLog.freeScanPage(alloc, page);
        try testing.expectEqual(@as(usize, 0), page.entries.len);
        try testing.expectEqual(ScanStop.too_large, page.stop);
        try testing.expect(page.next != null);
    }

    // A shell above the ceiling is not a page at all: refused before any
    // record is read, and named, rather than becoming a silent empty one.
    try testing.expectError(error.ShellExceedsBytes, l.historyScanWithBudget(
        alloc,
        "build",
        0,
        10,
        .{},
        .everything,
        null,
        .{ .bytes = 8, .shell = 9, .measure = testMeasureRecord, .context = null },
    ));

    // `shell == bytes` is legal: no record fits, but the empty page's
    // envelope does. A group with nothing left answers `at_end`, not an
    // error about a reply the caller never made too large.
    {
        const empty = try l.historyScanWithBudget(alloc, "quiet", 0, 10, .{}, .everything, null, .{
            .bytes = 8,
            .shell = 8,
            .measure = testMeasureRecord,
            .context = null,
        });
        defer ChatLog.freeScanPage(alloc, empty);
        try testing.expectEqual(@as(usize, 0), empty.entries.len);
        try testing.expectEqual(ScanStop.at_end, empty.stop);
        try testing.expect(empty.next == null);
    }

    // The same zero record space on a group that has a record: the
    // envelope fits, the record does not, and that is `too_large`.
    {
        const page = try l.historyScanWithBudget(alloc, "build", 0, 10, .{}, .everything, null, .{
            .bytes = 8,
            .shell = 8,
            .measure = testMeasureRecord,
            .context = null,
        });
        defer ChatLog.freeScanPage(alloc, page);
        try testing.expectEqual(@as(usize, 0), page.entries.len);
        try testing.expectEqual(ScanStop.too_large, page.stop);
    }
}

test "2976 clean EOF is explicit and an oversized neighbor never discards a fitting target" {
    const t = std.testing;
    const incoming: ForwardCursor = .{ .day = 1, .part = 1, .offset = 10, .end = 20, .inode = 3, .question = 4 };
    inline for (.{
        WalkFacts{ .stop = .gap, .gap = true, .restarted = false, .cancelled = false },
        WalkFacts{ .stop = .budget, .gap = false, .restarted = false, .cancelled = false },
        WalkFacts{ .stop = .at_end, .gap = false, .restarted = true, .cancelled = false },
        WalkFacts{ .stop = .at_end, .gap = false, .restarted = false, .cancelled = true },
    }) |facts| {
        const edges = edgesWalkedOlder(&.{}, null, incoming, false, 20, 4, facts);
        try t.expect(!edges.older_at_end);
        try t.expect(!edges.newer_at_end);
        try t.expectEqual(incoming, edges.newer.?);
    }
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    var log_file = try ChatLog.open(t.allocator, t.io, root);
    defer log_file.deinit();
    _ = log_file.append("build", 1, "author", 1, false, "x" ** 100, 0);
    _ = log_file.append("build", 1, "author", 2, false, "T", 0);
    var reader = try Reader.open(t.allocator, t.io, root);
    defer reader.deinit();
    const page = try reader.scan(t.allocator, "build", 0, 2, .{}, .everything, null, null);
    defer freeScanPage(t.allocator, page);
    const measure = struct {
        fn cost(_: ?*const anyopaque, entry: *const Entry) usize {
            return entry.text.len;
        }
    }.cost;
    const window = try around(t.allocator, t.io, &reader.tree, "build", .everything, page.entries[1].pos.?, 2, 1, 0, 2, .{ .bytes = 16, .shell = 4, .measure = measure, .context = null });
    defer {
        for (window.entries) |entry| freeEntry(t.allocator, entry);
        t.allocator.free(window.entries);
    }
    try t.expectEqual(ScanStop.full, window.stop);
    try t.expectEqual(@as(usize, 1), window.entries.len);
    try t.expectEqualStrings("T", window.entries[window.target_index].text);
    try t.expect(window.older != null);
    try t.expect(!window.older_at_end);
}

test "2976 verified forward captured half line is gap rather than clean EOF" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    var log_file = try ChatLog.open(t.allocator, t.io, root);
    defer log_file.deinit();
    _ = log_file.append("build", 1, "author", 1, false, "whole", 0);
    var reader = try Reader.open(t.allocator, t.io, root);
    defer reader.deinit();
    var days = try reader.tree.days(t.allocator, "build");
    defer days.deinit(t.allocator);
    const day = days.items[0];
    const path = try reader.tree.partPath(t.allocator, "build", day.day, day.part);
    defer t.allocator.free(path);
    const file = try std.Io.Dir.openFileAbsolute(t.io, path, .{ .mode = .read_write });
    defer file.close(t.io);
    const size = (try file.stat(t.io)).size;
    try file.writePositionalAll(t.io, "{\"group\":\"build\",\"text\":\"half", size);
    var work: Range.Work = .{ .cancel = null };
    const capture = try Range.Capture.create(t.allocator, t.io, &reader.tree, "build", &work);
    defer capture.destroy();
    var verifier = try Range.Verifier.init(t.allocator, t.io, capture, null);
    defer verifier.deinit();
    const question = questionFor("build", .{}, .everything);
    const from = try forwardAtFileStart(t.allocator, t.io, &reader.tree, "build", day.day, day.part, 0, question);
    const page = try forwardScanVerified(t.allocator, t.io, &reader.tree, "build", 10, .everything, 1, from, question, null, null, &verifier);
    defer {
        for (page.entries) |entry| freeEntry(t.allocator, entry);
        t.allocator.free(page.entries);
    }
    try t.expectEqual(ScanStop.gap, page.stop);
    try t.expect(page.gap);
    try t.expectEqual(@as(usize, 1), page.entries.len);
    try t.expectEqualStrings("whole", page.entries[0].text);
}
